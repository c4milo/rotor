//! Questions 3 to 6 of tools/xdp_probe.zig: datagrams into and out of the AF_XDP socket, with
//! the socket's wakes on an io_uring ring set up with the flags a loop's ring has.
//!
//! The peer sends two datagrams: one to the port the program redirects and one to another port. The
//! first must arrive on the RX ring and wake a multishot poll, and the second must reach a kernel
//! socket. The probe makes the first frame into its reply in place and sends it back from the same
//! frame of the UMEM, then sends a burst of copies, then closes the link.
const std = @import("std");
const probe = @import("xdp_probe.zig");
const socket = @import("xdp_probe_socket.zig");
const frame = @import("xdp_probe_frame.zig");
const peer = @import("xdp_probe_peer.zig");
const loop_part = @import("xdp_probe_loop.zig");

const linux = std.os.linux;
const IoUring = linux.IoUring;
const assert = std.debug.assert;

/// Submission entries of the probe's ring. No question has more than two operations in flight.
const ring_entries = 8;

/// The flags of a loop's ring (decision 2): completions run only when the owning thread asks.
const loop_ring_flags = linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN;

/// Seconds one wait for completions may last, and how often a signal may cut one short.
const wait_seconds = 2;
const wait_attempts_max = 8;

/// Waits for one operation's completion, at most this many times, while other completions come.
const reap_rounds_max = 8;

/// How long a kernel socket waits for a datagram that should come, and for one that should not.
const arrival_timeout_ms = 1000;
const silence_timeout_ms = 200;

const user_data_poll = 1;
const user_data_start = 2;

/// Frames of the burst. It is more than the 32 frames Linux sends in one call by copy, which is
/// what the burst measures, and fewer than the TX ring's 64 entries.
const burst_frames = 48;

/// Sends of no bytes the burst may take to empty the TX ring.
const starts_max = 8;

/// Bytes of a buffer one datagram is read into.
const datagram_buffer_bytes = 2048;

const redirected_payload = "rotor xdp probe: redirected";
const passed_payload = "rotor xdp probe: passed";
const detached_payload = "rotor xdp probe: detached";

const Feature = probe.Feature;
const poll_wake: Feature = .{ .name = "a multishot io_uring poll wakes on the RX ring" };
const arrival: Feature = .{ .name = "the redirected datagram on the RX ring" };
const passed: Feature = .{ .name = "the other port's datagram at the kernel's socket" };
const taken: Feature = .{ .name = "the redirected port kept from the kernel's socket" };
const transmit_start: Feature = .{ .name = "an io_uring send of no bytes starts the TX ring" };
const completion: Feature = .{ .name = "the sent frame back on the completion ring" };
const reply: Feature = .{ .name = "the reply at the peer" };
const burst: Feature = .{ .name = "a burst of 48 frames at the peer" };
const detach: Feature = .{ .name = "closing the link gives the port back to the kernel" };

pub const parse_address = peer.parse_address;

/// The three kernel sockets, and the address the redirected and passed ports are on.
const Ends = struct {
    peer: linux.fd_t,
    redirected: linux.fd_t,
    passed: linux.fd_t,
    local_address: u32,

    fn to(ends: Ends, port: u16) peer.Endpoint {
        return .{ .address = ends.local_address, .port = port };
    }
};

pub fn run(
    report: *probe.Report,
    setup: probe.Setup,
    xsk: *socket.Socket,
    link: *?linux.fd_t,
) !void {
    give_frames(xsk);
    const peer_end: peer.Endpoint = .{ .address = setup.peer_address, .port = probe.peer_port };
    const local = setup.local_address;
    const ends: Ends = .{
        .peer = try peer.open_udp_in(setup.namespace, peer_end),
        .redirected = try peer.open_udp(.{ .address = local, .port = probe.redirected_port }),
        .passed = try peer.open_udp(.{ .address = local, .port = probe.passed_port }),
        .local_address = local,
    };
    defer for ([_]linux.fd_t{ ends.peer, ends.redirected, ends.passed }) |fd| probe.close(fd);

    var ring = try IoUring.init(ring_entries, loop_ring_flags);
    defer ring.deinit();
    const poll = try ring.poll_add(user_data_poll, xsk.fd, linux.POLL.IN);
    poll.len |= linux.IORING_POLL_ADD_MULTI;
    _ = try ring.submit();

    try peer.send(ends.peer, ends.to(probe.redirected_port), redirected_payload);
    try peer.send(ends.peer, ends.to(probe.passed_port), passed_payload);
    try check_poll(report, &ring);
    const received = try check_arrival(report, xsk) orelse return;
    try check_kernel_sockets(report, ends);
    var template: [socket.frame_bytes]u8 = undefined;
    const reply_frame = try check_reply(report, &ring, xsk, ends, received, &template);
    try check_burst(report, &ring, xsk, ends, reply_frame);
    try report_statistics(report, xsk);
    try loop_part.run(report, .{ .peer = ends.peer, .local_address = local }, xsk);
    try check_detach(report, link, ends, xsk);
}

/// Hands the kernel the first half of the UMEM on the fill ring. The second half is for sending.
fn give_frames(xsk: *socket.Socket) void {
    const count = socket.ring_entries;
    comptime assert(count * 2 == socket.frame_count);
    for (0..count) |index| xsk.fill.put(@intCast(index), index * socket.frame_bytes);
    xsk.fill.publish(count);
}

fn check_poll(report: *probe.Report, ring: *IoUring) !void {
    const cqe = reap_for(ring, user_data_poll) catch |err| switch (err) {
        error.Timeout => {
            return report.verdict(poll_wake, false, ", none in {d} s", .{wait_seconds});
        },
        else => return err,
    };
    const armed = cqe.flags & linux.IORING_CQE_F_MORE != 0;
    const readable = cqe.res > 0 and cqe.res & linux.POLL.IN != 0;
    try report.verdict(poll_wake, readable, ", result 0x{x}, still armed: {}", .{ cqe.res, armed });
}

fn check_arrival(report: *probe.Report, xsk: *socket.Socket) !?linux.xdp_desc {
    const ready = xsk.receive.ready();
    if (ready == 0) {
        try report.verdict(arrival, false, ", the RX ring is empty", .{});
        return null;
    }
    const descriptor = xsk.receive.peek(0);
    xsk.receive.release(1);
    const bytes = xsk.frame(descriptor.addr, descriptor.len);
    const got = frame.payload(bytes);
    const matches = if (got) |text| std.mem.eql(u8, text, redirected_payload) else false;
    try report.verdict(arrival, matches, ", {d} ready, {d} bytes at offset {d} of frame {d}", .{
        ready,
        descriptor.len,
        descriptor.addr % socket.frame_bytes,
        descriptor.addr / socket.frame_bytes,
    });
    if (!matches) return null;
    // A sender with checksum offload on the same host leaves the UDP checksum partial.
    try report.line("the received frame's checksums hold: {}", .{frame.checksums_hold(bytes)});
    return descriptor;
}

fn check_kernel_sockets(report: *probe.Report, ends: Ends) !void {
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    const other = try peer.receive(ends.passed, &buffer, arrival_timeout_ms);
    const other_matches = if (other) |got| std.mem.eql(u8, got, passed_payload) else false;
    try report.verdict(passed, other_matches, " on port {d}", .{probe.passed_port});
    const stolen = try peer.receive(ends.redirected, &buffer, silence_timeout_ms);
    const what = if (stolen == null) "nothing" else "the datagram";
    try report.verdict(taken, stolen == null, ", the kernel's socket on port {d} got {s}", .{
        probe.redirected_port,
        what,
    });
}

/// Makes the received frame into its reply, computes its UDP checksum again, and sends it from the
/// frame it arrived in. Returns the reply's bytes, copied into `template`, for the burst.
fn check_reply(
    report: *probe.Report,
    ring: *IoUring,
    xsk: *socket.Socket,
    ends: Ends,
    received: linux.xdp_desc,
    template: *[socket.frame_bytes]u8,
) ![]const u8 {
    const bytes = xsk.frame(received.addr, received.len);
    frame.make_reply(bytes);
    frame.seal(bytes);
    @memcpy(template[0..bytes.len], bytes);
    xsk.transmit.put(0, received);
    xsk.transmit.publish(1);
    const asked = xsk.transmit.wants_wakeup();
    const result = try start_transmit(ring, xsk.fd);
    const detail = ", it answered {d}; the ring asked for it: {}";
    try report.verdict(transmit_start, result >= 0, detail, .{ result, asked });
    const at_send = xsk.completion.ready();
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    const answer = try peer.receive(ends.peer, &buffer, arrival_timeout_ms);
    const after_read = xsk.completion.ready();
    const returned = after_read == 1 and xsk.completion.peek(0) == received.addr;
    try report.verdict(completion, returned, ", {d} after the send, {d} after the peer read", .{
        at_send,
        after_read,
    });
    if (after_read > 0) xsk.completion.release(after_read);
    const answered = if (answer) |got| std.mem.eql(u8, got, redirected_payload) else false;
    try report.verdict(reply, answered, "", .{});
    return template[0..bytes.len];
}

/// Puts `burst_frames` copies of the reply on the TX ring at once, and counts what each send of
/// no bytes moves.
fn check_burst(
    report: *probe.Report,
    ring: *IoUring,
    xsk: *socket.Socket,
    ends: Ends,
    reply_frame: []const u8,
) !void {
    const len: u32 = @intCast(reply_frame.len);
    for (0..burst_frames) |index| {
        const address = (socket.ring_entries + index) * socket.frame_bytes;
        @memcpy(xsk.frame(address, len), reply_frame);
        xsk.transmit.put(@intCast(index), .{ .addr = address, .len = len, .options = 0 });
    }
    xsk.transmit.publish(burst_frames);
    const free_before = xsk.transmit.free();
    var sends: u32 = 0;
    var taken_first: u32 = 0;
    var answer_first: i32 = 0;
    var taken_total: u32 = 0;
    while (taken_total < burst_frames and sends < starts_max) : (sends += 1) {
        const result = try start_transmit(ring, xsk.fd);
        taken_total = xsk.transmit.free() - free_before;
        if (sends == 0) {
            taken_first = taken_total;
            answer_first = result;
        }
    }
    const read = try drain(ends.peer, burst_frames);
    const completed = xsk.completion.ready();
    xsk.completion.release(completed);
    try report.line("burst: the first send took {d} of {d} frames and answered {d}", .{
        taken_first,
        burst_frames,
        answer_first,
    });
    const sent = taken_total == burst_frames and completed == burst_frames;
    const whole = sent and read == burst_frames;
    try report.verdict(burst, whole, ", {d} sends took {d}, {d} completed, the peer read {d}", .{
        sends,
        taken_total,
        completed,
        read,
    });
}

fn report_statistics(report: *probe.Report, xsk: *socket.Socket) !void {
    var refusal: socket.Refusal = .{};
    const counts = xsk.statistics(&refusal) catch {
        const errno = @tagName(refusal.errno);
        return report.line("XDP_STATISTICS: {s} answered {s}", .{ refusal.call, errno });
    };
    try report.line("statistics: rx_dropped {d}, rx_ring_full {d}, " ++
        "rx_fill_ring_empty_descs {d}, tx_invalid_descs {d}, tx_ring_empty_descs {d}", .{
        counts.rx_dropped,
        counts.rx_ring_full,
        counts.rx_fill_ring_empty_descs,
        counts.tx_invalid_descs,
        counts.tx_ring_empty_descs,
    });
}

/// Closes the link, then requires the kernel's socket to get the redirected port's next datagram.
fn check_detach(report: *probe.Report, link: *?linux.fd_t, ends: Ends, xsk: *socket.Socket) !void {
    probe.close(link.*.?);
    link.* = null;
    try peer.send(ends.peer, ends.to(probe.redirected_port), detached_payload);
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    const got = try peer.receive(ends.redirected, &buffer, arrival_timeout_ms);
    const matches = if (got) |bytes| std.mem.eql(u8, bytes, detached_payload) else false;
    const ring_holds = xsk.receive.ready();
    const returned = matches and ring_holds == 0;
    try report.verdict(detach, returned, ", the RX ring holds {d}", .{ring_holds});
}

/// Reads datagrams at `fd` until `count` came or one wait runs out, and returns how many came.
fn drain(fd: linux.fd_t, count: u32) !u32 {
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    var read: u32 = 0;
    while (read < count) : (read += 1) {
        if (try peer.receive(fd, &buffer, silence_timeout_ms) == null) break;
    }
    return read;
}

/// The buffer a send of no bytes names. io_uring checks the address of a send's buffer even when
/// its length is 0, and an empty slice's address is not one the process maps: the send then
/// answers EFAULT. This buffer is real, and the send names none of its bytes.
var empty_send_buffer: [1]u8 = .{0};

/// Sends no bytes on the AF_XDP socket through the ring, which is how a program asks the kernel
/// to go on with the TX ring, and returns the completion's result.
fn start_transmit(ring: *IoUring, fd: linux.fd_t) !i32 {
    _ = try ring.send(user_data_start, fd, empty_send_buffer[0..0], linux.MSG.DONTWAIT);
    const cqe = try reap_for(ring, user_data_start);
    return cqe.res;
}

/// Waits for the completion of the operation `user_data`, and drops the others that come first.
fn reap_for(ring: *IoUring, user_data: u64) !linux.io_uring_cqe {
    var round: u32 = 0;
    while (round < reap_rounds_max) : (round += 1) {
        var cqes: [ring_entries]linux.io_uring_cqe = undefined;
        const count = try wait(ring, &cqes);
        for (cqes[0..count]) |cqe| {
            if (cqe.user_data == user_data) return cqe;
        }
    }
    return error.Timeout;
}

/// Submits what `ring` has queued, waits for one completion or for `wait_seconds`, and copies out
/// what arrived. A DEFER_TASKRUN ring runs its completions in this wait. std's io_uring_enter
/// passes the size of a signal set, so the probe makes the call itself, as tools/uring_probe.zig
/// does.
fn wait(ring: *IoUring, cqes: []linux.io_uring_cqe) !u32 {
    var timeout: linux.kernel_timespec = .{ .sec = wait_seconds, .nsec = 0 };
    var argument = std.mem.zeroes(linux.io_uring_getevents_arg);
    argument.ts = @intFromPtr(&timeout);
    const flags = linux.IORING_ENTER_GETEVENTS | linux.IORING_ENTER_EXT_ARG;
    var attempt: u32 = 0;
    while (attempt < wait_attempts_max) : (attempt += 1) {
        const result = linux.syscall6(
            .io_uring_enter,
            @intCast(ring.fd),
            ring.flush_sq(),
            1,
            flags,
            @intFromPtr(&argument),
            @sizeOf(linux.io_uring_getevents_arg),
        );
        switch (linux.errno(result)) {
            .SUCCESS, .TIME => break,
            .INTR => continue,
            else => return error.EnterFailed,
        }
    }
    return ring.copy_cqes(cqes, 0);
}

test {
    _ = frame;
    _ = peer;
}

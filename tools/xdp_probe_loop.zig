//! Question 7 of tools/xdp_probe.zig: rotor's own loop drives the AF_XDP socket with the two kinds
//! of decision 36. `readable` ends once the RX ring holds a frame, and `transmit` starts the kernel
//! on the TX ring. The script runs the probe once for each Linux backend, which the command line
//! names and `rotor.require_backend` takes before the loop starts.
const std = @import("std");
const rotor = @import("rotor");
const probe = @import("xdp_probe.zig");
const socket = @import("xdp_probe_socket.zig");
const frame = @import("xdp_probe_frame.zig");
const peer = @import("xdp_probe_peer.zig");

const linux = std.os.linux;
const assert = std.debug.assert;

/// The loop holds at most one operation at a time, and the table takes four.
const options: rotor.Loop.Options = .{ .operations = 4 };
var memory: [rotor.Loop.memory_bytes(&options)]u8 align(rotor.memory_alignment) = undefined;

/// How long a tick waits where no event is due, and how many ticks of `arrival_wait_ns` an event
/// that is due may take.
const quiet_wait_ns = 20 * rotor.constants.ns_per_ms;
const arrival_wait_ns = 10 * rotor.constants.ns_per_ms;
const arrival_ticks_max = 100;

/// Frames of the burst: more than the 32 Linux sends in one call by copy.
const burst_frames = 48;

/// Bytes of a buffer one datagram is read into, and how long the peer waits for one.
const datagram_buffer_bytes = 2048;
const receive_timeout_ms = 1000;
const drain_timeout_ms = 200;

const payload = "rotor xdp probe: through the loop";

const user_data_readable = 1;
const user_data_transmit = 2;

const Feature = probe.Feature;
const wait: Feature = .{ .name = "rotor's readable ends once the RX ring holds a frame" };
const reply: Feature = .{ .name = "rotor's transmit sends the reply to the peer" };
const burst: Feature = .{ .name = "rotor's transmit answers would_block after 32, and sends the rest" };

/// The ends of the exchange the probe already opened.
pub const Ends = struct {
    peer: linux.fd_t,
    local_address: u32,
};

pub fn run(report: *probe.Report, ends: Ends, xsk: *socket.Socket) !void {
    var loop: rotor.Loop = undefined;
    try loop.init(&memory, &options);
    defer loop.deinit();
    try report.line("the loop runs on {t}", .{rotor.backend()});
    const received = try check_wait(report, &loop, ends, xsk) orelse return;
    const reply_frame = try check_reply(report, &loop, ends, xsk, received);
    try check_burst(report, &loop, ends, xsk, reply_frame);
    assert(loop.in_flight() == 0);
}

/// Submits a `readable` before any frame arrives, requires a quiet tick, then has the peer send.
fn check_wait(
    report: *probe.Report,
    loop: *rotor.Loop,
    ends: Ends,
    xsk: *socket.Socket,
) !?linux.xdp_desc {
    try submit(loop, rotor.Operation.readable(user_data_readable, xsk.fd));
    var events: [1]rotor.Event = undefined;
    const early = try loop.tick(&events, quiet_wait_ns);
    const to: peer.Endpoint = .{ .address = ends.local_address, .port = probe.redirected_port };
    try peer.send(ends.peer, to, payload);
    const event = try next_event(loop);
    const result = event.outcome() catch |err| {
        try report.verdict(wait, false, ", it ended with {t}", .{err});
        return null;
    };
    const ready = xsk.receive.ready();
    const present = early == 0 and result == 0 and ready == 1;
    try report.verdict(wait, present, ", {d} events before the frame, {d} on the ring after", .{
        early,
        ready,
    });
    if (ready == 0) return null;
    const descriptor = xsk.receive.peek(0);
    xsk.receive.release(1);
    return descriptor;
}

/// Makes the frame into its reply in place and sends it with one `transmit`.
fn check_reply(
    report: *probe.Report,
    loop: *rotor.Loop,
    ends: Ends,
    xsk: *socket.Socket,
    received: linux.xdp_desc,
) ![]const u8 {
    const bytes = xsk.frame(received.addr, received.len);
    frame.make_reply(bytes);
    frame.seal(bytes);
    xsk.transmit.put(0, received);
    xsk.transmit.publish(1);
    try submit(loop, rotor.Operation.transmit(user_data_transmit, xsk.fd));
    const outcome = (try next_event(loop)).outcome();
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    const answer = try peer.receive(ends.peer, &buffer, receive_timeout_ms);
    const answered = if (answer) |got| std.mem.eql(u8, got, payload) else false;
    const sent = if (outcome) |count| count == 0 else |_| false;
    try report.verdict(reply, sent and answered, ", transmit answered {any}", .{outcome});
    xsk.completion.release(xsk.completion.ready());
    return bytes;
}

/// Puts `burst_frames` copies of the reply on the TX ring and sends them with two `transmit`s:
/// the first must stop at 32 frames with `would_block`, and the second must send the rest.
fn check_burst(
    report: *probe.Report,
    loop: *rotor.Loop,
    ends: Ends,
    xsk: *socket.Socket,
    reply_frame: []const u8,
) !void {
    const len: u32 = @intCast(reply_frame.len);
    for (0..burst_frames) |index| {
        const address = (socket.ring_entries + index) * socket.frame_bytes;
        @memcpy(xsk.frame(address, len), reply_frame);
        xsk.transmit.put(@intCast(index), .{ .addr = address, .len = len, .options = 0 });
    }
    xsk.transmit.publish(burst_frames);
    try submit(loop, rotor.Operation.transmit(user_data_transmit, xsk.fd));
    const first = (try next_event(loop)).outcome();
    try submit(loop, rotor.Operation.transmit(user_data_transmit, xsk.fd));
    const second = (try next_event(loop)).outcome();
    var read: u32 = 0;
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    while (read < burst_frames) : (read += 1) {
        if (try peer.receive(ends.peer, &buffer, drain_timeout_ms) == null) break;
    }
    xsk.completion.release(xsk.completion.ready());
    const stopped = if (first) |_| false else |err| err == error.WouldBlock;
    const finished = if (second) |count| count == 0 else |_| false;
    const present = stopped and finished and read == burst_frames;
    try report.verdict(burst, present, ", first {any}, second {any}, the peer read {d}", .{
        first,
        second,
        read,
    });
}

fn submit(loop: *rotor.Loop, operation: rotor.Operation) !void {
    if (loop.submit(&.{operation}, &.{}) != 1) return error.TableFull;
}

/// The next event, within `arrival_ticks_max` ticks.
fn next_event(loop: *rotor.Loop) !rotor.Event {
    var events: [1]rotor.Event = undefined;
    var tick: u32 = 0;
    while (tick < arrival_ticks_max) : (tick += 1) {
        if (try loop.tick(&events, arrival_wait_ns) == 1) return events[0];
    }
    return error.EventMissing;
}

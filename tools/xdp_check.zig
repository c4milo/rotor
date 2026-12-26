//! xdp_check: runs `rotor.xdp`, decision 36's module, on a real device, through rotor's own loop,
//! with nothing but rotor's public API, as a program would. `tools/xdp_check.sh` runs it as root
//! over a veth pair, once for each Linux backend, and it prints one line per check.
//!
//! 1. A zero-copy bind on veth answers `Unsupported`, and a copy bind takes the queue.
//! 2. A datagram from the peer ends a `readable`, comes out of `Queue.receive`, and `read` gives its
//!    addresses, its ports and its payload.
//! 3. Its reply, written over it with `Path.reply_to` and `write`, goes out with one `transmit`.
//! 4. A burst of 48 frames goes out with two: the first ends with `would_block` after 32.
//! 5. A datagram too long for one frame arrives as fragments, which the program passes, and the
//!    kernel's socket on the port gets it whole.
//! 6. After `Queue.deinit` and `Device.deinit`, the kernel's socket gets the port back.
//!
//! The peer's end of the pair sends with its checksum offload off, which the script sets: a sender
//! on the same host leaves the UDP checksum partial, and `read` refuses it (decision 36,
//! "Checksums"). Exit status 0 when every check passes, 1 otherwise, 2 for a wrong command line.
const std = @import("std");
const rotor = @import("rotor");
const peer = @import("xdp_probe_peer.zig");

const xdp = rotor.xdp;
const linux = std.os.linux;

const port = 4433;
const peer_port = 5000;
const exit_failed = 1;
const exit_usage = 2;
const line_buffer_bytes = 512;

const queue_options: xdp.Queue.Options = .{ .queue_id = 0, .mode = .copy, .frames = 128, .ring_entries = 64 };
var queue_memory: [xdp.Queue.memory_bytes(&queue_options)]u8 align(xdp.Queue.memory_alignment) = undefined;
const loop_options: rotor.Loop.Options = .{ .operations = 8 };
var loop_memory: [rotor.Loop.memory_bytes(&loop_options)]u8 align(rotor.memory_alignment) = undefined;

/// Ticks of `tick_wait_ns` an event may take, and how long the peer and the kernel's socket wait.
const ticks_max = 100;
const tick_wait_ns = 10 * rotor.constants.ns_per_ms;
const receive_timeout_ms = 1000;
const quiet_ns = 50 * rotor.constants.ns_per_ms;

/// Frames of the burst: more than the 32 Linux sends in one call by copy.
const burst_frames = 48;
/// Bytes of the datagram that must be cut into fragments: twice the veth pair's MTU of 1,500.
const fragmented_bytes = 3000;
const datagram_buffer_bytes = 4096;

const question = "rotor xdp check: question";
const answer = "rotor xdp check: an answer of another length";

const Report = struct {
    out: *std.Io.Writer,
    failed: u32 = 0,

    fn line(report: *Report, comptime format: []const u8, arguments: anytype) !void {
        try report.out.print("xdp_check: " ++ format ++ "\n", arguments);
        try report.out.flush();
    }

    fn check(report: *Report, passed: bool, comptime what: []const u8, comptime detail: []const u8, arguments: anytype) !void {
        try report.line("{s}: {s}" ++ detail, .{ what, if (passed) "pass" else "FAIL" } ++ arguments);
        if (!passed) report.failed += 1;
    }
};

const Setup = struct {
    ifindex: u32,
    namespace: [*:0]const u8,
    local: [rotor.Address.ipv4_bytes]u8,
    peer: [rotor.Address.ipv4_bytes]u8,
    backend: rotor.Backend,

    fn parse(arguments: []const [:0]const u8) !Setup {
        if (arguments.len != 6) return error.Usage;
        return .{
            .ifindex = try std.fmt.parseInt(u32, arguments[1], 10),
            .namespace = arguments[2].ptr,
            .local = @bitCast(try peer.parse_address(arguments[3])),
            .peer = @bitCast(try peer.parse_address(arguments[4])),
            .backend = std.meta.stringToEnum(rotor.Backend, arguments[5]) orelse return error.Usage,
        };
    }

    fn to_port(setup: *const Setup) peer.Endpoint {
        return .{ .address = @bitCast(setup.local), .port = port };
    }
};

pub fn main(init: std.process.Init) !void {
    var line_buffer: [line_buffer_bytes]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &line_buffer);
    var report: Report = .{ .out = &stdout.interface };
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const setup = Setup.parse(arguments) catch {
        try report.line("usage: xdp_check IFINDEX NAMESPACE LOCAL PEER io_uring|epoll", .{});
        std.process.exit(exit_usage);
    };
    try rotor.require_backend(setup.backend);
    try report.line("the loop runs on {t}", .{rotor.backend()});
    try run(&report, &setup);
    if (report.failed != 0) {
        try report.line("{d} checks failed", .{report.failed});
        std.process.exit(exit_failed);
    }
    try report.line("every check passed", .{});
}

/// The descriptors the checks share.
const Ends = struct {
    loop: *rotor.Loop,
    queue: *xdp.Queue,
    kernel: rotor.Descriptor,
    peer: rotor.Descriptor,
};

fn run(report: *Report, setup: *const Setup) !void {
    const local = rotor.Address.ipv4(setup.local, port);
    const kernel = try rotor.sync.open_datagram(.ipv4, &local, .{});
    defer rotor.sync.close_now(kernel);
    var device: xdp.Device = undefined;
    try device.init(&.{ .ifindex = setup.ifindex, .ports = &.{port}, .attach = .driver });
    var device_open = true;
    defer if (device_open) device.deinit();
    var queue: xdp.Queue = undefined;
    try check_binds(report, &queue, &device);
    var queue_open = true;
    defer if (queue_open) queue.deinit();
    var loop: rotor.Loop = undefined;
    try loop.init(&loop_memory, &loop_options);
    defer loop.deinit();
    const peer_end: peer.Endpoint = .{ .address = @bitCast(setup.peer), .port = peer_port };
    const peer_socket = try peer.open_udp_in(setup.namespace, peer_end);
    defer _ = linux.close(peer_socket);
    const ends: Ends = .{ .loop = &loop, .queue = &queue, .kernel = kernel, .peer = peer_socket };

    const path = try check_question(report, ends, setup) orelse return;
    try check_burst(report, ends, &path);
    try check_fragments(report, ends, setup);
    const counts = try queue.statistics();
    try report.line("statistics: {any}", .{counts});
    queue.deinit();
    queue_open = false;
    device.deinit();
    device_open = false;
    try check_port_back(report, ends, setup);
}

fn check_binds(report: *Report, queue: *xdp.Queue, device: *xdp.Device) !void {
    var zero_copy = queue_options;
    zero_copy.mode = .zero_copy;
    const refused = if (queue.init(&queue_memory, device, &zero_copy)) |_| blk: {
        queue.deinit();
        break :blk false;
    } else |err| err == error.Unsupported;
    try report.check(refused, "a zero-copy bind on veth answers Unsupported", "", .{});
    try queue.init(&queue_memory, device, &queue_options);
    try report.check(queue.pool_count() == queue_options.frames - queue_options.ring_entries, "a copy bind takes the queue and fills the fill ring", ", the pool holds {d}", .{queue.pool_count()});
}

fn submit(loop: *rotor.Loop, operation: rotor.Operation) !void {
    if (loop.submit(&.{operation}, &.{}) != 1) return error.TableFull;
}

fn next_event(loop: *rotor.Loop) !rotor.Event {
    var events: [1]rotor.Event = undefined;
    var tick: u32 = 0;
    while (tick < ticks_max) : (tick += 1) {
        if (try loop.tick(&events, tick_wait_ns) == 1) return events[0];
    }
    return error.EventMissing;
}

/// Checks 2 and 3, and returns the path of the reply for the burst.
fn check_question(report: *Report, ends: Ends, setup: *const Setup) !?xdp.Path {
    try submit(ends.loop, rotor.Operation.readable(1, ends.queue.descriptor()));
    try peer.send(ends.peer, setup.to_port(), question);
    _ = try (try next_event(ends.loop)).outcome();
    var frames: [1]xdp.Frame = undefined;
    if (ends.queue.receive(&frames) != 1) {
        try report.check(false, "a datagram arrives and reads back", ", the RX ring was empty", .{});
        return null;
    }
    const bytes = ends.queue.bytes(frames[0]);
    const datagram = switch (xdp.read(bytes)) {
        .datagram => |datagram| datagram,
        .refused => |refusal| {
            try report.check(false, "a datagram arrives and reads back", ", refused: {t}", .{refusal});
            return null;
        },
    };
    const expected_peer = rotor.Address.ipv4(setup.peer, peer_port);
    const expected_local = rotor.Address.ipv4(setup.local, port);
    const read_back = std.meta.eql(datagram.received.peer, expected_peer) and
        std.meta.eql(datagram.received.local, expected_local) and
        std.mem.eql(u8, datagram.payload(bytes), question);
    try report.check(read_back, "a datagram arrives and reads back", ", {d} bytes of payload", .{datagram.payload_len});
    const path = xdp.Path.reply_to(&datagram);
    try check_reply(report, ends, frames[0], &datagram, &path);
    return path;
}

fn check_reply(report: *Report, ends: Ends, frame: xdp.Frame, datagram: *const xdp.Datagram, path: *const xdp.Path) !void {
    const frame_buffer = ends.queue.buffer(frame.address);
    @memcpy(frame_buffer[datagram.payload_offset..][0..answer.len], answer);
    const len = xdp.write(frame_buffer, path, answer.len);
    _ = ends.queue.send(&.{.{ .address = frame.address, .len = len }});
    try submit(ends.loop, rotor.Operation.transmit(2, ends.queue.descriptor()));
    const sent = (try next_event(ends.loop)).outcome();
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    const got = try peer.receive(ends.peer, &buffer, receive_timeout_ms);
    const reclaimed = ends.queue.reclaim();
    const refilled = ends.queue.refill(1);
    const passed = if (sent) |count| count == 0 else |_| false;
    const answered = if (got) |bytes| std.mem.eql(u8, bytes, answer) else false;
    try report.check(passed and answered and reclaimed == 1 and refilled == 1, "the reply goes out with one transmit", ", reclaimed {d}", .{reclaimed});
}

fn check_burst(report: *Report, ends: Ends, path: *const xdp.Path) !void {
    var frames: [burst_frames]xdp.Frame = undefined;
    const acquired = ends.queue.acquire(&frames);
    for (frames[0..acquired]) |*frame| {
        const frame_buffer = ends.queue.buffer(frame.address);
        @memcpy(frame_buffer[xdp.payload_offset(.ipv4)..][0..answer.len], answer);
        frame.len = xdp.write(frame_buffer, path, answer.len);
    }
    const queued = ends.queue.send(frames[0..acquired]);
    try submit(ends.loop, rotor.Operation.transmit(3, ends.queue.descriptor()));
    const first = (try next_event(ends.loop)).outcome();
    try submit(ends.loop, rotor.Operation.transmit(4, ends.queue.descriptor()));
    const second = (try next_event(ends.loop)).outcome();
    var read: u32 = 0;
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    while (read < burst_frames) : (read += 1) {
        if (try peer.receive(ends.peer, &buffer, receive_timeout_ms) == null) break;
    }
    const reclaimed = ends.queue.reclaim();
    const stopped = if (first) |_| false else |err| err == error.WouldBlock;
    const finished = if (second) |count| count == 0 else |_| false;
    const passed = acquired == burst_frames and queued == burst_frames and stopped and finished and read == burst_frames and reclaimed == burst_frames;
    try report.check(passed, "a burst of 48 goes out, the first transmit ending with would_block", ", queued {d}, first {any}, second {any}, the peer read {d}, reclaimed {d}", .{ queued, first, second, read, reclaimed });
}

fn check_fragments(report: *Report, ends: Ends, setup: *const Setup) !void {
    const long: [fragmented_bytes]u8 = @splat('f');
    try peer.send(ends.peer, setup.to_port(), &long);
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    const got = try peer.receive(ends.kernel, &buffer, receive_timeout_ms);
    var operation = rotor.Operation.readable(5, ends.queue.descriptor());
    operation.timeout_ns = quiet_ns;
    try submit(ends.loop, operation);
    const quiet = if ((try next_event(ends.loop)).outcome()) |_| false else |err| err == error.Timeout;
    const whole = if (got) |bytes| bytes.len == fragmented_bytes else false;
    try report.check(whole and quiet, "fragments go to the kernel's socket, whole, and none to the queue", "", .{});
}

fn check_port_back(report: *Report, ends: Ends, setup: *const Setup) !void {
    try peer.send(ends.peer, setup.to_port(), question);
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    const got = try peer.receive(ends.kernel, &buffer, receive_timeout_ms);
    const back = if (got) |bytes| std.mem.eql(u8, bytes, question) else false;
    try report.check(back, "after deinit the kernel's socket gets the port back", "", .{});
}

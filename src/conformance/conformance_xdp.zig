//! `rotor.xdp` through each Linux backend's loop (decision 36, step 3): the module of step 2 and the
//! two kinds of step 1, on a veth pair in copy mode, over the network `conformance_xdp_network.zig`
//! makes. Every name starts `xdp:`, which the Linux gate's privileged executables filter on.
//!
//! A scenario needs `CAP_SYS_ADMIN` for the namespaces, `CAP_NET_ADMIN` and `CAP_BPF` for the
//! device, and `CAP_NET_RAW` for the socket, and skips where the process may not make a namespace.
//! macOS has no AF_XDP, so the kqueue suite skips them all.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const core = @import("core");
const backend = @import("backend");
const xdp = @import("xdp");
const conformance = @import("conformance.zig");
const network_module = @import("conformance_xdp_network.zig");

/// Whether the scenarios compile. Off Linux each one skips before it names a type of `xdp`, so the
/// kqueue suite compiles none of the module's calls.
const linux = builtin.os.tag == .linux;

const Harness = conformance.Harness;
const Network = network_module.Network;
const Operation = core.Operation;
const Event = core.Event;

const port = 4433;
const other_port = 4434;
const peer_port = 5000;
const receive_timeout_ms = 1000;
/// How long a scenario waits for a datagram at the queue before it fails.
const receive_timeout_ns = receive_timeout_ms * core.constants.ns_per_ms;
const quiet_ns = 50 * core.constants.ns_per_ms;
/// More than the 32 frames Linux sends for each send by copy.
const burst_frames = 48;
/// Twice the MTU of a veth device, so the peer's kernel cuts the datagram into fragments.
const fragmented_bytes = 3000;
const datagram_buffer_bytes = 4096;

const question = "rotor xdp conformance: question";
const answer = "rotor xdp conformance: an answer of another length";

const queue_options: xdp.Queue.Options = .{ .queue_id = 0, .mode = .copy, .frames = 128, .ring_entries = 64 };
var queue_memory: [if (linux) xdp.Queue.memory_bytes(&queue_options) else 0]u8 align(memory_alignment) = undefined;
const memory_alignment = if (linux) xdp.Queue.memory_alignment else 1;

/// What every scenario starts with: the network, a loop, the kernel's socket on the port, and the
/// device. A scenario opens the queue itself, and ends it before `deinit` ends the device.
const Fixture = struct {
    network: Network,
    harness: Harness,
    kernel: core.Descriptor,
    device: xdp.Device,
    device_open: bool,

    fn init(fixture: *Fixture, offload: bool) !void {
        try fixture.network.open(.{ .peer_port = peer_port, .offload = offload });
        errdefer fixture.network.close();
        try fixture.harness.init(0, null);
        errdefer fixture.harness.deinit();
        const local = Network.local(port);
        fixture.kernel = try backend.sync.open_datagram(.ipv4, &local, .{});
        errdefer backend.sync.close_now(fixture.kernel);
        try fixture.device.init(&.{ .ifindex = fixture.network.ifindex, .ports = &.{port}, .attach = .driver });
        fixture.device_open = true;
    }

    fn deinit(fixture: *Fixture) void {
        if (fixture.device_open) fixture.device.deinit();
        backend.sync.close_now(fixture.kernel);
        fixture.harness.deinit();
        fixture.network.close();
    }

    fn open_queue(fixture: *Fixture, queue: *xdp.Queue) !void {
        try queue.init(&queue_memory, &fixture.device, &queue_options);
    }

    /// Submits `operation` and returns its one event.
    fn run(fixture: *Fixture, operation: Operation) !Event {
        try fixture.harness.submit(&.{operation}, &.{});
        var events: [1]Event = undefined;
        try fixture.harness.collect(&events);
        return events[0];
    }

    /// Has the peer send `question` to the port, waits with `readable`, and returns the frame.
    fn receive_question(fixture: *Fixture, queue: *xdp.Queue) !xdp.Frame {
        try fixture.network.send(port, question);
        var waited = Operation.readable(1, queue.descriptor());
        waited.timeout_ns = receive_timeout_ns;
        try testing.expectEqual(@as(u32, 0), try (try fixture.run(waited)).outcome());
        var frames: [1]xdp.Frame = undefined;
        try testing.expectEqual(@as(u32, 1), queue.receive(&frames));
        return frames[0];
    }
};

fn read(queue: *xdp.Queue, frame: xdp.Frame) !xdp.Datagram {
    return switch (xdp.read(queue.bytes(frame))) {
        .datagram => |datagram| datagram,
        .refused => |refusal| {
            std.debug.print("refused: {t}\n", .{refusal});
            return error.Refused;
        },
    };
}

/// The bytes `socket` receives within the timeout. Fails when none came.
fn receive(socket: core.Descriptor, buffer: []u8) ![]u8 {
    return try network_module.receive(socket, buffer, receive_timeout_ms) orelse error.NothingReceived;
}

test "xdp: a zero-copy bind on veth answers Unsupported, and a copy bind takes the queue" {
    if (!linux or conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var queue: xdp.Queue = undefined;
    var zero_copy = queue_options;
    zero_copy.mode = .zero_copy;
    if (queue.init(&queue_memory, &fixture.device, &zero_copy)) |_| {
        queue.deinit();
        return error.ZeroCopyBound;
    } else |refusal| try testing.expectEqual(@as(xdp.Queue.InitError, error.Unsupported), refusal);
    try fixture.open_queue(&queue);
    defer queue.deinit();
    try testing.expectEqual(queue_options.frames - queue_options.ring_entries, queue.pool_count());
}

test "xdp: a datagram ends a readable, reads back, and its reply goes out with one transmit" {
    if (!linux or conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var queue: xdp.Queue = undefined;
    try fixture.open_queue(&queue);
    defer queue.deinit();

    const frame = try fixture.receive_question(&queue);
    const datagram = try read(&queue, frame);
    try testing.expectEqual(Network.remote(peer_port), datagram.received.peer);
    try testing.expectEqual(Network.local(port), datagram.received.local);
    try testing.expectEqualStrings(question, datagram.payload(queue.bytes(frame)));

    const frame_buffer = queue.buffer(frame.address);
    @memcpy(frame_buffer[datagram.payload_offset..][0..answer.len], answer);
    const len = xdp.write(frame_buffer, &xdp.Path.reply_to(&datagram), answer.len);
    try testing.expectEqual(@as(u32, 1), queue.send(&.{.{ .address = frame.address, .len = len }}));
    try testing.expectEqual(@as(u32, 0), try (try fixture.run(Operation.transmit(2, queue.descriptor()))).outcome());
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    try testing.expectEqualStrings(answer, try receive(fixture.network.peer, &buffer));
    try testing.expectEqual(@as(u32, 1), queue.reclaim());
}

test "xdp: a burst past 32 frames goes out with two transmits, the first ending with would_block" {
    if (!linux or conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var queue: xdp.Queue = undefined;
    try fixture.open_queue(&queue);
    defer queue.deinit();
    const request = try fixture.receive_question(&queue);
    const path = xdp.Path.reply_to(&(try read(&queue, request)));
    queue.release(&.{request});

    var frames: [burst_frames]xdp.Frame = undefined;
    try testing.expectEqual(@as(u32, burst_frames), queue.acquire(&frames));
    for (&frames) |*frame| {
        const frame_buffer = queue.buffer(frame.address);
        @memcpy(frame_buffer[xdp.payload_offset(.ipv4)..][0..answer.len], answer);
        frame.len = xdp.write(frame_buffer, &path, answer.len);
    }
    try testing.expectEqual(@as(u32, burst_frames), queue.send(&frames));
    try testing.expectError(error.WouldBlock, (try fixture.run(Operation.transmit(2, queue.descriptor()))).outcome());
    try testing.expectEqual(@as(u32, 0), try (try fixture.run(Operation.transmit(3, queue.descriptor()))).outcome());
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    for (0..burst_frames) |_| try testing.expectEqualStrings(answer, try receive(fixture.network.peer, &buffer));
    try testing.expectEqual(@as(u32, burst_frames), queue.reclaim());
}

test "xdp: a datagram whose sender left its checksum partial is refused" {
    if (!linux or conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    // The peer keeps its checksum offload, as a sender on the same host over veth does.
    try fixture.init(true);
    defer fixture.deinit();
    var queue: xdp.Queue = undefined;
    try fixture.open_queue(&queue);
    defer queue.deinit();
    const frame = try fixture.receive_question(&queue);
    try testing.expectEqual(xdp.Read{ .refused = .udp_checksum }, xdp.read(queue.bytes(frame)));
    queue.release(&.{frame});
}

test "xdp: a datagram too long for one frame reaches the kernel's socket whole, and the queue nothing" {
    if (!linux or conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var queue: xdp.Queue = undefined;
    try fixture.open_queue(&queue);
    defer queue.deinit();
    const long: [fragmented_bytes]u8 = @splat('f');
    try fixture.network.send(port, &long);
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    try testing.expectEqual(@as(usize, fragmented_bytes), (try receive(fixture.kernel, &buffer)).len);
    var waited = Operation.readable(1, queue.descriptor());
    waited.timeout_ns = quiet_ns;
    try testing.expectError(error.Timeout, (try fixture.run(waited)).outcome());
}

test "xdp: a datagram to a port the device does not name reaches the kernel's stack" {
    if (!linux or conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var queue: xdp.Queue = undefined;
    try fixture.open_queue(&queue);
    defer queue.deinit();
    const local = Network.local(other_port);
    const other = try backend.sync.open_datagram(.ipv4, &local, .{});
    defer backend.sync.close_now(other);
    try fixture.network.send(other_port, question);
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    try testing.expectEqualStrings(question, try receive(other, &buffer));
}

test "xdp: after the queue and the device end, the kernel's socket gets the port back, and the device takes a program again" {
    if (!linux or conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(false);
    defer fixture.deinit();
    var queue: xdp.Queue = undefined;
    try fixture.open_queue(&queue);
    queue.deinit();
    fixture.device.deinit();
    fixture.device_open = false;
    try fixture.network.send(port, question);
    var buffer: [datagram_buffer_bytes]u8 = undefined;
    try testing.expectEqualStrings(question, try receive(fixture.kernel, &buffer));
    // A device holds one program in the driver's hook, so this fails while the first link holds it.
    try fixture.device.init(&.{ .ifindex = fixture.network.ifindex, .ports = &.{port}, .attach = .driver });
    fixture.device_open = true;
}

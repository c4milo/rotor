//! The loop against the real kernel (decision 10, point 2). Every test here enters io_uring, so
//! each runs under Linux alone: `tools/linux_test.sh` runs them in Docker. The sockets are a
//! connected pair from `socketpair(2)`, so these tests need nothing the module's other files
//! provide; TCP, O_DIRECT files and both backends' agreement are the conformance suite's. A
//! scenario that suite runs on every backend is not repeated here: what is left is what only a
//! ring has, such as more operations than it has submission entries.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const linux = std.os.linux;
const core = @import("core");
const uring = @import("uring.zig");

const Loop = uring.Loop;
const sync_module = uring.sync;
const buffers_module = uring.buffers;
const Event = core.Event;
const Handle = core.Handle;
const Operation = core.Operation;

const operations = 16;
const memory_alignment = core.layout.memory_alignment;
const memory_bytes = Loop.memory_bytes(&.{ .operations = operations, .entries = 8 });

/// The most rounds `Fixture.collect` ticks before it gives up: with a 10 ms wait each, a second.
const collect_rounds_max = 100;
const collect_wait_ns = 10 * core.constants.ns_per_ms;

const Fixture = struct {
    memory: [memory_bytes]u8 align(core.layout.memory_alignment),
    loop: Loop,

    fn init(fixture: *Fixture, options: Loop.Options) !void {
        try fixture.loop.init(&fixture.memory, &options);
    }

    /// Ticks until `events` is full, and fails when it is not full within a second.
    fn collect(fixture: *Fixture, events: []Event) !void {
        var filled: usize = 0;
        var round: u32 = 0;
        while (filled < events.len and round < collect_rounds_max) : (round += 1) {
            filled += try fixture.loop.tick(events[filled..], collect_wait_ns);
        }
        if (filled < events.len) return error.EventsMissing;
    }
};

fn socket_pair() ![2]i32 {
    var descriptors: [2]i32 = undefined;
    const kind = linux.SOCK.STREAM | linux.SOCK.CLOEXEC;
    const rc = linux.socketpair(linux.AF.UNIX, kind, 0, &descriptors);
    if (linux.errno(rc) != .SUCCESS) return error.SocketPairFailed;
    return descriptors;
}

fn close_pair(descriptors: [2]i32) void {
    for (descriptors) |descriptor| _ = linux.close(descriptor);
}

fn receive(user_data: u64, socket: i32, buffer: []u8, timeout_ns: u64) Operation {
    return .{ .user_data = user_data, .timeout_ns = timeout_ns, .kind = .{ .receive = .{
        .socket = socket,
        .target = .{ .buffer = .{ .bytes = buffer } },
    } } };
}

fn send(user_data: u64, socket: i32, bytes: []const u8) Operation {
    return .{ .user_data = user_data, .kind = .{ .send = .{
        .socket = socket,
        .buffer = .{ .bytes = bytes },
    } } };
}

test "more operations than submission entries all complete, a ring's worth per tick" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{ .operations = operations, .entries = 2 });
    defer fixture.loop.deinit();
    const pair = try socket_pair();
    defer close_pair(pair);
    var batch: [8]Operation = undefined;
    for (&batch, 0..) |*operation, index| operation.* = send(index, pair[1], "x");
    try testing.expectEqual(@as(u32, 8), fixture.loop.submit(&batch, &.{}));
    var events: [8]Event = undefined;
    try fixture.collect(&events);
    for (events) |event| try testing.expectEqual(@as(u32, 1), try event.outcome());
}

/// Ticks without waiting, at most `poll_rounds_max` times, until one event arrives.
const poll_rounds_max = 100_000;

fn poll_one(fixture: *Fixture) !Event {
    var events: [1]Event = undefined;
    var round: u32 = 0;
    while (round < poll_rounds_max) : (round += 1) {
        if (try fixture.loop.tick(&events, 0) == 1) return events[0];
    }
    return error.EventsMissing;
}

test "a loop that polls and never waits still sees a completion and a posted message" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var registry: uring.Registry = undefined;
    var registry_memory: [uring.Registry.memory_bytes(2)]u8 align(memory_alignment) = undefined;
    registry.init(&registry_memory, 2);
    // Runs after every loop's `deinit`: the registry keeps each loop's wake until then.
    defer uring.wake_module.close_kept(&registry);
    var sender: Fixture = undefined;
    try sender.init(.{ .operations = operations, .entries = 8, .id = 0, .registry = &registry });
    defer sender.loop.deinit();
    var poller: Fixture = undefined;
    try poller.init(.{ .operations = operations, .entries = 8, .id = 1, .registry = &registry });
    defer poller.loop.deinit();
    const pair = try socket_pair();
    defer close_pair(pair);

    // A receive whose bytes arrive later, written outside any loop: the kernel defers the
    // completion until the polling loop enters it, and nothing else tells the loop to.
    var buffer: [8]u8 = undefined;
    _ = poller.loop.submit(&.{receive(1, pair[0], &buffer, 0)}, &.{});
    var none: [1]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try poller.loop.tick(&none, 0));
    try testing.expectEqual(@as(usize, 2), linux.write(pair[1], "hi", 2));
    const received = try poll_one(&poller);
    try testing.expectEqual(@as(u32, 2), try received.outcome());

    _ = sender.loop.submit(&.{.{ .user_data = 9, .kind = .{ .post = .{
        .target = 1,
        .message = .{ .payload = 5, .tag = 6 },
    } } }}, &.{});
    var sent: [1]Event = undefined;
    try sender.collect(&sent);
    const message = try poll_one(&poller);
    try testing.expect(message.flags.message);
    try testing.expectEqual(@as(u64, 5), message.user_data);
}

test "a batch of no-ops completes in one tick, each with its own user data" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{ .operations = operations, .entries = 8 });
    defer fixture.loop.deinit();
    var batch: [8]Operation = undefined;
    for (&batch, 0..) |*operation, index| operation.* = .{ .user_data = index, .kind = .nop };
    try testing.expectEqual(@as(u32, 8), fixture.loop.submit(&batch, &.{}));
    var events: [8]Event = undefined;
    const produced = try fixture.loop.tick(&events, core.constants.ns_per_s);
    try testing.expectEqual(@as(u32, 8), produced);
    var seen: u64 = 0;
    for (events) |event| {
        try testing.expectEqual(@as(u32, 0), try event.outcome());
        seen |= @as(u64, 1) << @intCast(event.user_data);
    }
    try testing.expectEqual(@as(u64, 0xFF), seen);
}

test "a post reaches the other loop with its payload and tag, and a missing loop is an error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var registry: uring.Registry = undefined;
    var registry_memory: [uring.Registry.memory_bytes(2)]u8 align(memory_alignment) = undefined;
    registry.init(&registry_memory, 2);
    // Runs after every loop's `deinit`: the registry keeps each loop's wake until then.
    defer uring.wake_module.close_kept(&registry);
    var sender: Fixture = undefined;
    try sender.init(.{ .operations = operations, .entries = 8, .id = 0, .registry = &registry });
    defer sender.loop.deinit();
    var receiver: Fixture = undefined;
    try receiver.init(.{ .operations = operations, .entries = 8, .id = 1, .registry = &registry });
    defer receiver.loop.deinit();

    const message: core.Message = .{ .payload = 0xFEED_FACE_CAFE_BEEF, .tag = 77 };
    _ = sender.loop.submit(&.{
        .{ .user_data = 1, .kind = .{ .post = .{ .target = 1, .message = message } } },
        .{ .user_data = 2, .kind = .{ .post = .{ .target = 9, .message = message } } },
    }, &.{});
    var sent: [2]Event = undefined;
    try sender.collect(&sent);
    for (sent) |event| {
        if (event.user_data == 1) try testing.expectEqual(@as(u32, 0), try event.outcome());
        if (event.user_data == 2) try testing.expectError(error.LoopNotFound, event.outcome());
    }

    var received: [1]Event = undefined;
    try receiver.collect(&received);
    try testing.expect(received[0].flags.message);
    try testing.expectEqual(message.payload, received[0].user_data);
    try testing.expectEqual(@as(i32, 77), received[0].result);
    try testing.expectEqual(@as(u32, 0), receiver.loop.in_flight());
}

const group_buffers = 2;
const group_buffer_bytes = 8;

/// Datagram operations sent, which must exceed the ring's `entries` so that the per-entry
/// message scratch has to be reused. Three times over is enough to catch a counter that only
/// rises.
const datagram_rounds = 3 * 8;

const datagram_buffers = 4;
const datagram_buffer_bytes = core.datagram.prefix_bytes(.{}) + 64;

test "more datagrams than the ring has entries reuse the message scratch" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{ .operations = operations, .entries = 8 });
    defer fixture.loop.deinit();

    const group_bytes = comptime buffers_module.group_bytes(datagram_buffers, datagram_buffer_bytes);
    var group_memory: [group_bytes]u8 align(buffers_module.group_alignment) = undefined;
    const datagram_group = try fixture.loop.reserve_buffer_group();
    try fixture.loop.provide_datagram_buffers(
        datagram_group,
        &group_memory,
        datagram_buffers,
        datagram_buffer_bytes,
        .{},
    );

    const any_port = core.Address.ipv4(.{ 127, 0, 0, 1 }, 0);
    const receiver = try sync_module.open_datagram(.ipv4, &any_port, .{});
    defer sync_module.close_now(receiver);
    const sender = try sync_module.open_datagram(.ipv4, null, .{});
    defer sync_module.close_now(sender);
    var out: core.datagram.Outbound = .{
        .peer = try sync_module.local_address(receiver),
        .local = undefined,
        .segment_bytes = 0,
        .ecn = .not_ect,
        .flags = .{ .peer = true },
    };

    var handles: [1]core.Handle = undefined;
    _ = fixture.loop.submit(&.{.{ .user_data = 1, .kind = .{ .receive_from = .{
        .socket = receiver,
        .group = datagram_group,
    } } }}, &handles);

    // One send per round, each taking one entry and one message scratch. The scratch is one per
    // entry and is reused from the start each tick, so a counter that only rose would stop the
    // loop on the ninth round here.
    var events: [8]Event = undefined;
    var round: u32 = 0;
    while (round < datagram_rounds) : (round += 1) {
        _ = fixture.loop.submit(&.{.{ .user_data = 2, .kind = .{ .send_to = .{
            .socket = sender,
            .buffer = .{ .bytes = "scratch" },
            .to = &out,
        } } }}, &.{});
        const count = try fixture.loop.tick(&events, collect_wait_ns);
        for (events[0..count]) |event| {
            if (event.user_data == 1) fixture.loop.give_back_buffer(
                datagram_group,
                event.flags.buffer_id,
            );
        }
    }

    fixture.loop.cancel_all();
    try fixture.loop.drain(&events);
}

test "a wake that finds no room in the submission ring waits for it, and the loop does not block" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var registry: uring.Registry = undefined;
    var registry_memory: [uring.Registry.memory_bytes(2)]u8 align(memory_alignment) = undefined;
    registry.init(&registry_memory, 2);
    // Runs after every loop's `deinit`: the registry keeps each loop's wake until then.
    defer uring.wake_module.close_kept(&registry);
    var sender: Fixture = undefined;
    try sender.init(.{ .operations = operations, .entries = 2, .id = 0, .registry = &registry });
    defer sender.loop.deinit();
    // Whatever fails below, the receives end before `deinit`, which halts on one in flight.
    var scratch: [4]Event = undefined;
    defer {
        sender.loop.cancel_all();
        sender.loop.drain(&scratch) catch {};
    }
    // A ring stands in for loop 1 and says it sleeps, so a post to it needs a wake.
    var target = try uring.ring_module.Ring.init(4);
    defer target.deinit();
    registry.set(1, target.descriptor());
    defer registry.clear(1);
    registry.begin_sleep(1);
    defer registry.end_sleep(1);
    const pair = try socket_pair();
    defer close_pair(pair);
    var buffers: [4][8]u8 = undefined;
    var handles: [3]Handle = undefined;
    var events: [4]Event = undefined;

    // Two receives take the ring's two entries, so the post's wake finds no room.
    const post: Operation = .{ .user_data = 9, .kind = .{ .post = .{
        .target = 1,
        .message = .{ .payload = 5, .tag = 6 },
    } } };
    const first = receive(1, pair[0], &buffers[0], 0);
    const second = receive(2, pair[0], &buffers[1], 0);
    _ = sender.loop.submit(&.{ first, second, post }, &handles);
    try testing.expectEqual(@as(u32, 1), try sender.loop.tick(&events, 0));
    try testing.expectEqual(@as(u64, 9), events[0].user_data);
    try testing.expect(sender.loop.wakes.targets.isSet(1));

    // Two more receives take the entries the enter freed, so the wake still finds none. The tick has
    // nothing to hand over, and it must not block while the wake waits.
    const third = receive(3, pair[0], &buffers[2], 0);
    const fourth = receive(4, pair[0], &buffers[3], 0);
    _ = sender.loop.submit(&.{ third, fourth }, handles[0..2]);
    const before = uring.testing.monotonic_ns();
    try testing.expectEqual(@as(u32, 0), try sender.loop.tick(&events, core.constants.ns_per_s));
    try testing.expect(uring.testing.monotonic_ns() - before < core.constants.ns_per_s / 2);

    // Now there is room: the wake goes out, and reaches the target's ring.
    _ = try sender.loop.tick(&events, 0);
    try testing.expect(!sender.loop.wakes.targets.isSet(1));
    _ = try target.enter(null);
    try testing.expectEqual(@as(u32, 1), target.cq_ready());
    try testing.expectEqual(uring.constants.user_data_wake, target.cqe_at(0).user_data);
    target.cq_advance(1);
}

test "deinit sends every wake its posts noted, more than the submission ring holds at once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const loops = 4;
    var registry: uring.Registry = undefined;
    var registry_memory: [uring.Registry.memory_bytes(loops)]u8 align(memory_alignment) =
        undefined;
    registry.init(&registry_memory, loops);
    // Runs after the sender's `deinit`: the registry keeps its wake until then.
    defer uring.wake_module.close_kept(&registry);
    // Rings stand in for loops 1 to 3, and each says it sleeps, so each post notes a wake.
    var targets: [loops - 1]uring.ring_module.Ring = undefined;
    for (&targets, 1..) |*target, id| {
        target.* = try uring.ring_module.Ring.init(4);
        registry.set(@intCast(id), target.descriptor());
        registry.begin_sleep(@intCast(id));
    }
    defer for (&targets, 1..) |*target, id| {
        registry.end_sleep(@intCast(id));
        registry.clear(@intCast(id));
        target.deinit();
    };

    // The sender's ring has two entries, so `deinit` needs a second pass, and a second enter, for the
    // third wake (decision 4, amended 2026-11-06). No tick runs between the posts and `deinit`.
    var sender: Fixture = undefined;
    try sender.init(.{ .operations = operations, .entries = 2, .id = 0, .registry = &registry });
    for (1..loops) |id| try sender.loop.post(@intCast(id), .{ .payload = id, .tag = 1 });
    try testing.expectEqual(@as(usize, loops - 1), sender.loop.wakes.targets.count());
    sender.loop.deinit();

    for (&targets) |*target| {
        _ = try target.enter(null);
        try testing.expectEqual(@as(u32, 1), target.cq_ready());
        try testing.expectEqual(uring.constants.user_data_wake, target.cqe_at(0).user_data);
        target.cq_advance(1);
    }
}

/// Buffers of the refused group below: two, each big enough for a datagram's prefix and a payload.
const refused_group_buffers = 2;
const refused_group_payload_bytes = 64;
const refused_group_buffer_bytes = core.datagram.prefix_bytes(.{}) + refused_group_payload_bytes;

/// A shape whose prefix differs from the default's, so a shape written too early shows.
const refused_group_shape: core.datagram.GroupOptions = .{ .control_reserve = 0 };

test "a datagram group the kernel refuses leaves the loop's datagram shape as it was" {
    if (!uring.supported) return error.SkipZigTest;
    const options: Loop.Options = .{ .operations = 4, .entries = 4 };
    var memory: [Loop.memory_bytes(&options)]u8 align(core.layout.memory_alignment) = undefined;
    var loop: Loop = undefined;
    try loop.init(&memory, &options);
    defer loop.deinit();

    // The test registers a ring for the group the loop reserves first, 0, itself. The loop does not
    // know of it, so the loop's own registration of that group reaches the kernel and is refused
    // there.
    const group_bytes = comptime buffers_module.group_bytes(refused_group_buffers, refused_group_buffer_bytes);
    var taken_memory: [group_bytes]u8 align(buffers_module.group_alignment) = undefined;
    var refused_memory: [group_bytes]u8 align(buffers_module.group_alignment) = undefined;
    var registration = std.mem.zeroInit(linux.io_uring_buf_reg, .{
        .ring_addr = @intFromPtr(&taken_memory),
        .ring_entries = refused_group_buffers,
        .bgid = 0,
    });
    const rc = linux.io_uring_register(loop.ring.io.fd, .REGISTER_PBUF_RING, &registration, 1);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));

    const group = try loop.reserve_buffer_group();
    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(group));
    const prefix_before = loop.datagram_prefix;
    try std.testing.expectError(error.Unexpected, loop.provide_datagram_buffers(
        group,
        &refused_memory,
        refused_group_buffers,
        refused_group_buffer_bytes,
        refused_group_shape,
    ));
    try std.testing.expectEqual(prefix_before, loop.datagram_prefix);
    try std.testing.expectEqual(core.datagram.Shape{}, loop.datagram_shape);
}

// Moved here from `uring.zig` on 2026-11-06 for the 500-line limit. It enters no kernel.
test "entries default to the operations rounded up to a power of two, within the ring's bounds" {
    const least = uring.constants.entries_min;
    try std.testing.expectEqual(least, Loop.entries_of(&.{ .operations = 1 }));
    try std.testing.expectEqual(@as(u16, 1024), Loop.entries_of(&.{ .operations = 1000 }));
    try std.testing.expectEqual(@as(u16, 1024), Loop.entries_of(&.{ .operations = 1024 }));
    const most = uring.constants.entries_max;
    try std.testing.expectEqual(most, Loop.entries_of(&.{ .operations = 1 << 20 }));
    // A caller that names a count keeps it, but never a ring that a close does not fit.
    try std.testing.expectEqual(least, Loop.entries_of(&.{ .operations = 1000, .entries = 1 }));
    try std.testing.expectEqual(@as(u16, 8), Loop.entries_of(&.{ .operations = 1000, .entries = 8 }));
}

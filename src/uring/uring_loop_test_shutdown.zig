//! The shutdown of a plain descriptor against the real kernel (issue 19). The flush runs it with a
//! system call of its own, so it ends before a close behind it can free its number. Each test
//! enters io_uring, so each runs under Linux alone, as `uring_loop_test.zig` says.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const linux = std.os.linux;
const core = @import("core");
const uring = @import("uring.zig");

const Loop = uring.Loop;
const Event = core.Event;
const Operation = core.Operation;

const operations = 8;
const memory_bytes = Loop.memory_bytes(&.{ .operations = operations, .entries = 8 });

/// The most rounds `collect` ticks before it gives up: with a 10 ms wait each, a second.
const collect_rounds_max = 100;
const collect_wait_ns = 10 * core.constants.ns_per_ms;

const Fixture = struct {
    memory: [memory_bytes]u8 align(core.layout.memory_alignment),
    loop: Loop,

    fn init(fixture: *Fixture) !void {
        try fixture.loop.init(&fixture.memory, &.{ .operations = operations, .entries = 8 });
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

/// What a receive that does not wait reads from `socket`: a count, 0 at the end of the stream,
/// or null when no byte and no end is there yet.
fn read_now(socket: i32, buffer: []u8) ?usize {
    const rc = linux.recvfrom(socket, buffer.ptr, buffer.len, linux.MSG.DONTWAIT, null, null);
    if (linux.errno(rc) == .AGAIN) return null;
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return rc;
}

test "a shutdown of a plain descriptor ends at the flush, before any enter" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.loop.deinit();
    const pair = try socket_pair();
    defer close_pair(pair);

    _ = fixture.loop.submit(&.{Operation.shutdown(1, pair[0], .send)}, &.{});
    uring.submit_module.flush(&fixture.loop);
    // The kernel took no entry, and the peer already reads the end of the stream.
    try testing.expectEqual(@as(u32, 0), fixture.loop.ring.sq_ready());
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(?usize, 0), read_now(pair[1], &buffer));
    var events: [1]Event = undefined;
    try fixture.collect(&events);
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectEqual(@as(u32, 0), try events[0].outcome());
}

test "a shutdown waits for the next flush behind a send on its descriptor" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.loop.deinit();
    const pair = try socket_pair();
    defer close_pair(pair);

    const batch = [_]Operation{
        .{ .user_data = 1, .kind = .{ .send = .{ .socket = pair[0], .buffer = .{ .bytes = "hi" } } } },
        Operation.shutdown(2, pair[0], .send),
    };
    try testing.expectEqual(@as(u32, 2), fixture.loop.submit(&batch, &.{}));
    uring.submit_module.flush(&fixture.loop);
    // The send's entry waits for the kernel, and the shutdown waits for the next flush.
    try testing.expectEqual(@as(u32, 1), fixture.loop.ring.sq_ready());
    try testing.expectEqual(@as(u32, 1), fixture.loop.tables.pending.count);
    var events: [2]Event = undefined;
    try fixture.collect(&events);
    for (events) |event| {
        const expected: u32 = if (event.user_data == 1) 2 else 0;
        try testing.expectEqual(expected, try event.outcome());
    }
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(?usize, 2), read_now(pair[1], &buffer));
    try testing.expectEqualStrings("hi", buffer[0..2]);
    try testing.expectEqual(@as(?usize, 0), read_now(pair[1], &buffer));
}

test "a close behind a shutdown leaves the socket that takes its number open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.loop.deinit();
    const first = try socket_pair();
    defer _ = linux.close(first[1]);

    const batch = [_]Operation{ Operation.shutdown(1, first[0], .send), Operation.close(2, first[0]) };
    try testing.expectEqual(@as(u32, 2), fixture.loop.submit(&batch, &.{}));
    var events: [2]Event = undefined;
    try fixture.collect(&events);
    // The shutdown's final event comes before the close's (decision 5, rule 6).
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectEqual(@as(u64, 2), events[1].user_data);
    for (events) |event| try testing.expectEqual(@as(u32, 0), try event.outcome());

    // The lowest free number is the one the close freed, so the next pair takes it.
    const second = try socket_pair();
    defer close_pair(second);
    try testing.expectEqual(first[0], second[0]);
    try testing.expectEqual(@as(usize, 2), linux.write(second[0], "ok", 2));
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(?usize, 2), read_now(second[1], &buffer));
}

/// Room for the registered descriptors of the test below: one more than the descriptor number it
/// reuses as an index. A test process holds far fewer descriptors open.
const registered_max = 64;

test "a registered entry whose index equals the descriptor does not hold the shutdown back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.loop.deinit();
    const pair = try socket_pair();
    defer close_pair(pair);

    // Index `pair[0]` of the registered table names `pair[1]`, so the receive's entry holds the
    // shutdown's descriptor number in `fd`, as an index.
    const index: usize = @intCast(pair[0]);
    try testing.expect(index < registered_max);
    var table: [registered_max]i32 = @splat(pair[1]);
    try fixture.loop.register_descriptors(table[0 .. index + 1]);
    var buffer: [4]u8 = undefined;
    var receive: Operation = .{ .user_data = 1, .kind = .{ .receive = .{
        .socket = pair[0],
        .target = .{ .buffer = .{ .bytes = &buffer } },
    } } };
    receive.descriptor_registered = true;
    const batch = [_]Operation{ receive, Operation.shutdown(2, pair[0], .send) };
    try testing.expectEqual(@as(u32, 2), fixture.loop.submit(&batch, &.{}));
    uring.submit_module.flush(&fixture.loop);
    try testing.expectEqual(@as(u32, 0), fixture.loop.tables.pending.count);
    // The receive on `pair[1]` reads the end of the stream that the shutdown sent.
    var events: [2]Event = undefined;
    try fixture.collect(&events);
    for (events) |event| try testing.expectEqual(@as(u32, 0), try event.outcome());
}

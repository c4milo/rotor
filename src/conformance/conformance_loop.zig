//! Loop scenarios: timers, deadlines, cancellation, close, and what a tick does with more work
//! than it has room for. None of them is about one kind of descriptor; where one needs a
//! connected pair, it gets a TCP pair over loopback.
const std = @import("std");
const testing = std.testing;
const core = @import("core");
const backend = @import("backend");
const conformance = @import("conformance.zig");
const fair = @import("conformance_fair.zig");
const tcp = @import("conformance_tcp.zig");
const timers = @import("conformance_timers.zig");

const Harness = conformance.Harness;
const Event = core.Event;
const Handle = core.Handle;
const Operation = core.Operation;
const sync = backend.sync;

const ms = core.constants.ns_per_ms;

/// A receive into `buffer` with a deadline, which the constructor leaves to its caller.
fn receive(user_data: u64, socket: core.Descriptor, buffer: []u8, timeout_ns: u64) Operation {
    var operation = Operation.receive(user_data, socket, buffer);
    operation.timeout_ns = timeout_ns;
    return operation;
}

test "timers fire in deadline order, and equal deadlines in the order they were submitted" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    try harness.submit(&.{
        Operation.timer(30, 3 * ms, 0),
        Operation.timer(10, 1 * ms, 0),
        Operation.timer(20, 2 * ms, 0),
        Operation.timer(21, 2 * ms, 0),
    }, &.{});
    try testing.expectEqual(@as(u32, 4), harness.loop.in_flight());
    var events: [4]Event = undefined;
    try harness.collect(&events);
    const order = [_]u64{ 10, 20, 21, 30 };
    for (events, order) |event, user_data| {
        try testing.expectEqual(user_data, event.user_data);
        try testing.expectEqual(@as(u32, 0), try event.outcome());
    }
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
}

test "a timer does not fire before its delay, and a waiting tick wakes for it and not later" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const delay_ns = 20 * ms;
    try harness.submit(&.{Operation.timer(1, delay_ns, 0)}, &.{});
    var events: [1]Event = undefined;
    // The first tick arms the timer from a clock reading it takes after this one, so the deadline
    // is at least `delay_ns` after `armed_ns`. The two short ticks are usually early. A busy
    // machine can hold this process off the processor past the deadline, and then a short tick
    // hands the timer over on time. So the test reads the clock and does not assume they are early.
    const armed_ns = backend.testing.monotonic_ns();
    var produced = try harness.loop.tick(&events, 0);
    if (produced == 0) produced = try harness.loop.tick(&events, ms);
    if (produced == 0) {
        // The wait asked for is a second. The tick must come back for the deadline, long before.
        const before = backend.testing.monotonic_ns();
        produced = try harness.loop.tick(&events, core.constants.ns_per_s);
        const waited = backend.testing.monotonic_ns() - before;
        try testing.expect(waited < core.constants.ns_per_s / 2);
    }
    try testing.expect(backend.testing.monotonic_ns() - armed_ns >= delay_ns);
    try testing.expectEqual(@as(u32, 1), produced);
    try testing.expectEqual(@as(u32, 0), try events[0].outcome());
}

test "a cancelled timer ends with canceled at the next tick, never inside cancel" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    var handles: [1]Handle = undefined;
    try harness.submit(&.{Operation.timer(5, core.constants.ns_per_s, 0)}, &handles);
    var events: [1]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try harness.loop.tick(&events, 0));
    harness.loop.cancel(handles[0]);
    try testing.expectEqual(@as(u32, 1), harness.loop.in_flight());
    try testing.expectEqual(@as(u32, 1), try harness.loop.tick(&events, 0));
    try testing.expectError(error.Canceled, events[0].outcome());
    // The handle names nothing now, and cancelling it again is legal.
    harness.loop.cancel(handles[0]);
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
}

test "a receive whose deadline passes ends with timeout, and a cancelled one with canceled" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var first: [8]u8 = undefined;
    var second: [8]u8 = undefined;
    var handles: [2]Handle = undefined;
    try harness.submit(&.{
        receive(1, pair[0], &first, 2 * ms),
        receive(2, pair[1], &second, 0),
    }, &handles);
    var events: [1]Event = undefined;
    try harness.collect(&events);
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectError(error.Timeout, events[0].outcome());

    harness.loop.cancel(handles[1]);
    try harness.collect(&events);
    try testing.expectEqual(@as(u64, 2), events[0].user_data);
    try testing.expectError(error.Canceled, events[0].outcome());
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
}

test "a close ends the receive in flight for its descriptor with canceled, then closes" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer sync.close_now(pair[1]);

    var buffer: [8]u8 = undefined;
    try harness.submit(&.{receive(1, pair[0], &buffer, 0)}, &.{});
    var events: [2]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try harness.loop.tick(&events, 0));
    const close: Operation = Operation.close(2, pair[0]);
    try harness.submit(&.{close}, &.{});
    try harness.collect(&events);
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectError(error.Canceled, events[0].outcome());
    try testing.expectEqual(@as(u64, 2), events[1].user_data);
    try testing.expectEqual(@as(u32, 0), try events[1].outcome());
}

/// The most rounds the test below ticks before it gives up: with a 10 ms wait each, half a second.
const small_loop_rounds_max = 50;

/// Closes a socket on a loop of `options`, then runs a no-op on the same loop.
fn close_on_small_loop(comptime options: conformance.Loop.Options) !void {
    var memory: [conformance.Loop.memory_bytes(&options)]u8 align(core.layout.memory_alignment) = undefined;
    var loop: conformance.Loop = undefined;
    try loop.init(&memory, &options);
    defer loop.deinit();
    defer conformance.end_in_flight(&loop);
    const listener = try tcp.Listener.open();

    const work = [_]Operation{ Operation.close(1, listener.descriptor), .{ .user_data = 2, .kind = .nop } };
    for (work) |operation| {
        try testing.expectEqual(@as(usize, 1), loop.submit(&.{operation}, &.{}));
        var events: [1]Event = undefined;
        var round: u32 = 0;
        while (round < small_loop_rounds_max) : (round += 1) {
            if (try loop.tick(&events, conformance.collect_wait_ns) == 1) break;
        } else return error.EventsMissing;
        try testing.expectEqual(operation.user_data, events[0].user_data);
        try testing.expectEqual(@as(u32, 0), try events[0].outcome());
    }
}

test "a close ends on the smallest loop, and on the smallest submission ring" {
    if (conformance.unsupported()) return error.SkipZigTest;
    try close_on_small_loop(.{ .operations = 1 });
    try close_on_small_loop(.{ .operations = 4, .entries = 1 });
}

test "two receives waiting on one socket both complete, and between them get every byte once" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var first: [4]u8 = undefined;
    var second: [4]u8 = undefined;
    try harness.submit(&.{ receive(1, pair[1], &first, 0), receive(2, pair[1], &second, 0) }, &.{});
    var none: [1]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try harness.loop.tick(&none, 0));
    // Eight bytes fill both buffers. Which receive gets which half is not promised
    // (`Operation.Receive`): io_uring wakes two receives on one socket in an order of its own.
    try harness.submit(&.{Operation.send(3, pair[0], "onetwo!!")}, &.{});
    var events: [3]Event = undefined;
    try harness.collect(&events);
    try testing.expectEqual(@as(u32, 4), try (try Harness.find(&events, 1)).outcome());
    try testing.expectEqual(@as(u32, 4), try (try Harness.find(&events, 2)).outcome());
    const in_order = std.mem.eql(u8, &first, "onet") and std.mem.eql(u8, &second, "wo!!");
    const swapped = std.mem.eql(u8, &first, "wo!!") and std.mem.eql(u8, &second, "onet");
    try testing.expect(in_order or swapped);
}

test "an operation cancelled before any tick ends with canceled and leaves nothing behind" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var buffer: [8]u8 = undefined;
    var handles: [1]Handle = undefined;
    try harness.submit(&.{receive(1, pair[1], &buffer, 0)}, &handles);
    harness.loop.cancel(handles[0]);
    var events: [1]Event = undefined;
    try harness.collect(&events);
    try testing.expectError(error.Canceled, events[0].outcome());
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
    // The socket is as it was: a receive after the cancelled one gets the next bytes.
    const batch = [_]Operation{
        receive(2, pair[1], &buffer, 0),
        Operation.send(3, pair[0], "after"),
    };
    try harness.submit(&batch, &.{});
    var two: [2]Event = undefined;
    try harness.collect(&two);
    try testing.expectEqual(@as(u32, 5), try (try Harness.find(&two, 2)).outcome());
}

/// Longer than a drain can take, so an operation that `cancel_all` missed fails the drain and
/// does not pass by ending on its own.
const outlasts_drain_ns = 2 * core.constants.drain_rounds_max * core.constants.drain_wait_ns;

test "cancel_all and drain leave the loop empty, whatever was in flight" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var first: [8]u8 = undefined;
    var second: [8]u8 = undefined;
    try harness.submit(&.{
        receive(1, pair[0], &first, 0),
        receive(2, pair[1], &second, outlasts_drain_ns),
        Operation.timer(3, outlasts_drain_ns, 0),
        Operation.accept_multishot(4, listener.descriptor),
    }, &.{});
    var scratch: [4]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try harness.loop.tick(&scratch, 0));
    // One more is still queued when the cancel comes: it never reaches the kernel.
    try harness.submit(&.{Operation.timer(5, outlasts_drain_ns, 0)}, &.{});
    try testing.expectEqual(@as(u32, 5), harness.loop.in_flight());
    harness.loop.cancel_all();
    try harness.loop.drain(&scratch);
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
    harness.loop.assert_empty();
}

const batch_operations = 2 * conformance.entries;

test "more operations than a tick has room for all complete, and each no-op keeps its user data" {
    if (conformance.unsupported()) return error.SkipZigTest;
    comptime std.debug.assert(batch_operations <= conformance.operations);
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    var batch: [batch_operations]Operation = undefined;
    for (&batch, 0..) |*operation, index| operation.* = .{ .user_data = index, .kind = .nop };
    try harness.submit(&batch, &.{});
    var events: [batch_operations]Event = undefined;
    try harness.collect(&events);
    var seen: [batch_operations]bool = @splat(false);
    for (events) |event| {
        try testing.expectEqual(@as(u32, 0), try event.outcome());
        try testing.expect(!seen[event.user_data]);
        seen[event.user_data] = true;
    }
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
}

test "submit takes as many operations as the table has slots and no more" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    var batch: [conformance.operations + 2]Operation = undefined;
    for (&batch, 0..) |*operation, index| operation.* = Operation.timer(index, 0, 0);
    const slots = conformance.operations;
    try testing.expectEqual(@as(u32, slots), harness.loop.submit(batch[0..slots], &.{}));
    try testing.expectEqual(@as(u32, 0), harness.loop.submit(batch[slots..], &.{}));
    var events: [slots]Event = undefined;
    try harness.collect(&events);
    try testing.expectEqual(@as(u32, 2), harness.loop.submit(batch[slots..], &.{}));
    try harness.collect(events[0..2]);
}

/// Ticks without waiting, at most `poll_rounds_max` times, until one event arrives.
const poll_rounds_max = 1_000_000;

fn poll_one(harness: *Harness) !Event {
    var events: [1]Event = undefined;
    var round: u32 = 0;
    while (round < poll_rounds_max) : (round += 1) {
        if (try harness.loop.tick(&events, 0) == 1) return events[0];
    }
    return error.EventsMissing;
}

test "a loop that polls and never waits still sees bytes that arrive later" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    var sender: Harness = undefined;
    try sender.init(1, null);
    defer sender.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var buffer: [8]u8 = undefined;
    try harness.submit(&.{receive(1, pair[1], &buffer, 0)}, &.{});
    var none: [1]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try harness.loop.tick(&none, 0));
    // The bytes are sent by another loop, so nothing tells the polling loop they are coming.
    try sender.submit(&.{Operation.send(9, pair[0], "hi")}, &.{});
    var sent: [1]Event = undefined;
    try sender.collect(&sent);
    const received = try poll_one(&harness);
    try testing.expectEqual(@as(u32, 2), try received.outcome());
}

test "a receive whose bytes came before its deadline ends with them when the loop ticks late" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    var sender: Harness = undefined;
    try sender.init(1, null);
    defer sender.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var buffer: [8]u8 = undefined;
    try harness.submit(&.{receive(1, pair[1], &buffer, 5 * ms)}, &.{});
    var events: [1]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try harness.loop.tick(&events, 0));
    try sender.submit(&.{Operation.send(9, pair[0], "hi")}, &.{});
    try sender.collect(&events);
    // A turn of the caller's own runs past the deadline, with the bytes already in the socket. The
    // next tick reaps before it expires, so the receive ends with the bytes (issue 10).
    timers.hold_off(20 * ms);
    try testing.expectEqual(@as(u32, 1), try harness.loop.tick(&events, 0));
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectEqual(@as(u32, 2), try events[0].outcome());
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
}

/// The deadline of the probe of decision 34, question 19. Before a pool lends an idle connection,
/// it sends the connection a receive with this deadline. When the socket holds bytes or the end of
/// the stream, the receive must end with them and not with `Timeout`. So the probe tells a live
/// connection from a dead one.
const probe_timeout_ns = 1;

/// Submits the probe's receive on `socket`, and returns its one event.
fn probe(harness: *Harness, socket: core.Descriptor, buffer: []u8) !Event {
    try harness.submit(&.{receive(1, socket, buffer, probe_timeout_ns)}, &.{});
    var events: [1]Event = undefined;
    try harness.collect(&events);
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
    return events[0];
}

test "a receive with a deadline of 1 ns ends with the bytes that the socket already holds" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    // The bytes are in the socket before the receive is submitted.
    try harness.submit(&.{Operation.send(9, pair[0], "hi")}, &.{});
    var sent: [1]Event = undefined;
    try harness.collect(&sent);
    try testing.expectEqual(@as(u32, 2), try sent[0].outcome());
    try fair.wait_readable(pair[1]);
    var buffer: [8]u8 = undefined;
    const received = try probe(&harness, pair[1], &buffer);
    try testing.expectEqual(@as(u32, 2), try received.outcome());
    try testing.expectEqualStrings("hi", buffer[0..2]);
}

test "a receive with a deadline of 1 ns ends with 0 when the peer closed the connection" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer sync.close_now(pair[1]);

    // The peer closes its end, as a server that stopped does. The end of the stream is in the
    // socket before the receive is submitted.
    sync.close_now(pair[0]);
    try fair.wait_readable(pair[1]);
    var buffer: [8]u8 = undefined;
    const received = try probe(&harness, pair[1], &buffer);
    try testing.expectEqual(@as(u32, 0), try received.outcome());
}

test "a receive with a deadline of 1 ns on an idle connection ends with timeout" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    // The peer is open and sends nothing, as a live server with no work does.
    var buffer: [8]u8 = undefined;
    const received = try probe(&harness, pair[1], &buffer);
    try testing.expectError(error.Timeout, received.outcome());
}

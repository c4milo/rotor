//! A multishot operation that starts on a descriptor after an operation on it was canceled, or ended
//! at its deadline. The descriptor stays open between the two. The multishot operation must give an
//! event each time something arrives, and not only the first time.
//!
//! On kqueue the operation that ended leaves its one-shot filter in the kernel, and the multishot
//! operation starts on that filter (decision 12, point 3).
const std = @import("std");
const testing = std.testing;
const core = @import("core");
const backend = @import("backend");
const conformance = @import("conformance.zig");
const tcp = @import("conformance_tcp.zig");

const Harness = conformance.Harness;
const Address = core.Address;
const Event = core.Event;
const Handle = core.Handle;
const Operation = core.Operation;
const Outbound = core.datagram.Outbound;
const sync = backend.sync;

const group_buffers = 8;
const buffer_bytes = 512;
const group_bytes = backend.buffers.group_bytes(group_buffers, buffer_bytes);
var group_memory: [group_bytes]u8 align(backend.buffers.group_alignment) = undefined;

const loopback = Address.ipv4(.{ 127, 0, 0, 1 }, 0);
const message = "m";

/// The user data of each operation: the one that ends first, the multishot one, and what makes
/// something arrive.
const ended = 1;
const multishot = 2;
const arrival = 3;

/// How many times something arrives. Two show the fault, and the third shows that it stays fixed.
const arrivals = 3;

/// The deadline of an operation that ends with `timeout`.
const deadline_ns = 5 * core.constants.ns_per_ms;

const End = enum { cancel, deadline };

/// Starts `operation`, which nothing completes, and ends it as `end` says.
fn start_and_end(harness: *Harness, operation: Operation, end: End) !void {
    var waiting = operation;
    if (end == .deadline) waiting.timeout_ns = deadline_ns;
    var handles: [1]Handle = undefined;
    try harness.submit(&.{waiting}, &handles);
    var events: [1]Event = undefined;
    // The first tick hands the operation to the kernel.
    try testing.expectEqual(@as(u32, 0), try harness.tick(&events, 0));
    if (end == .cancel) harness.loop.cancel(handles[0]);
    try harness.collect(&events);
    try testing.expectEqual(@as(u64, ended), events[0].user_data);
    switch (end) {
        .cancel => try testing.expectError(error.Canceled, events[0].outcome()),
        .deadline => try testing.expectError(error.Timeout, events[0].outcome()),
    }
}

/// Starts the multishot `operation`, and hands it to the kernel before anything arrives.
fn start_multishot(harness: *Harness, operation: Operation) !Handle {
    var handles: [1]Handle = undefined;
    try harness.submit(&.{operation}, &handles);
    var events: [1]Event = undefined;
    try testing.expectEqual(@as(u32, 0), try harness.tick(&events, 0));
    return handles[0];
}

/// Submits `operation`, which makes one thing arrive, and returns the multishot operation's event.
fn event_after(harness: *Harness, operation: Operation) !Event {
    try harness.submit(&.{operation}, &.{});
    var events: [2]Event = undefined;
    try harness.collect(&events);
    _ = try (try Harness.find(&events, arrival)).outcome();
    const event = try Harness.find(&events, multishot);
    try testing.expect(event.flags.more);
    return event;
}

/// Cancels the multishot operation and takes its last event.
fn end_multishot(harness: *Harness, handle: Handle) !void {
    harness.loop.cancel(handle);
    var events: [1]Event = undefined;
    try harness.collect(&events);
    try testing.expectError(error.Canceled, events[0].outcome());
    try testing.expect(!events[0].flags.more);
    try testing.expectEqual(@as(u32, 0), harness.loop.in_flight());
}

/// Receives on a connected socket with one operation, ends it, and then receives with a multishot.
fn check_stream(end: End) !void {
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const group = try harness.loop.reserve_buffer_group();
    try harness.loop.provide_buffers(group, &group_memory, group_buffers, buffer_bytes);
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);
    const pair = try tcp.connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var unused: [message.len]u8 = undefined;
    try start_and_end(&harness, Operation.receive(ended, pair[1], &unused), end);
    const handle = try start_multishot(&harness, Operation.receive_group(multishot, pair[1], group));
    for (0..arrivals) |_| {
        const event = try event_after(&harness, Operation.send(arrival, pair[0], message));
        try testing.expectEqual(@as(u32, message.len), try event.outcome());
        harness.loop.give_back_buffer(group, event.flags.buffer_id);
    }
    try end_multishot(&harness, handle);
}

test "a multishot receive after a canceled receive gives an event for each arrival" {
    if (conformance.unsupported()) return error.SkipZigTest;
    try check_stream(.cancel);
}

test "a multishot receive after a receive whose deadline passed gives an event for each arrival" {
    if (conformance.unsupported()) return error.SkipZigTest;
    try check_stream(.deadline);
}

test "a multishot accept after a canceled accept gives an event for each connection" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try tcp.Listener.open();
    defer sync.close_now(listener.descriptor);

    try start_and_end(&harness, Operation.accept(ended, listener.descriptor), .cancel);
    const handle = try start_multishot(&harness, Operation.accept_multishot(multishot, listener.descriptor));
    for (0..arrivals) |_| {
        const client = try sync.open_socket(listener.address.family);
        defer sync.close_now(client);
        const event = try event_after(&harness, Operation.connect(arrival, client, &listener.address));
        sync.close_now(@intCast(try event.outcome()));
    }
    try end_multishot(&harness, handle);
}

test "a multishot receive of datagrams after a canceled readable gives an event for each one" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const group = try harness.loop.reserve_buffer_group();
    try harness.loop.provide_datagram_buffers(group, &group_memory, group_buffers, buffer_bytes, .{});
    const receiver = try sync.open_datagram(.ipv4, &loopback, .{});
    defer sync.close_now(receiver);
    const sender = try sync.open_datagram(.ipv4, null, .{});
    defer sync.close_now(sender);
    const to: Outbound = .{
        .peer = try sync.local_address(receiver),
        .local = undefined,
        .segment_bytes = 0,
        .ecn = .not_ect,
        .flags = .{ .peer = true },
    };

    try start_and_end(&harness, Operation.readable(ended, receiver), .cancel);
    const handle = try start_multishot(&harness, Operation.receive_from(multishot, receiver, group));
    for (0..arrivals) |_| {
        const event = try event_after(&harness, Operation.send_to(arrival, sender, message, &to));
        try testing.expectEqualStrings(message, harness.loop.datagram(group, event).bytes);
        harness.loop.give_back_buffer(group, event.flags.buffer_id);
    }
    try end_multishot(&harness, handle);
}

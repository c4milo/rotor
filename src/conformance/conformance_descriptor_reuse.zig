//! A socket that takes the descriptor number of a closed socket, whose receive was canceled just
//! before. The kernel removes what the loop registered for the closed socket, and the number then
//! names the new one. So nothing the loop still holds for the old receive may reach the new one.
//!
//! Each tick here has room for one event. The `canceled` event takes that place, so on kqueue the
//! tick's `kevent` call has no room for a change the kernel refuses, and it fails (decision 12,
//! point 10).
const std = @import("std");
const testing = std.testing;
const core = @import("core");
const backend = @import("backend");
const conformance = @import("conformance.zig");

const Harness = conformance.Harness;
const Event = core.Event;
const Operation = core.Operation;
const Address = core.Address;
const Outbound = core.datagram.Outbound;
const sync = backend.sync;

const group_buffers = 8;
const buffer_bytes = 512;
const group_bytes = backend.buffers.group_bytes(group_buffers, buffer_bytes);
var group_memory: [group_bytes]u8 align(backend.buffers.group_alignment) = undefined;

const loopback = Address.ipv4(.{ 127, 0, 0, 1 }, 0);
const message = "for the new socket";

/// The user data of each operation.
const old_receive = 1;
const new_receive = 2;
const send = 3;

/// The most ticks the scenario waits for one event, and how long each may wait.
const rounds_max = 8;
const wait_ns = core.constants.ns_per_s / 4;

/// The next event of `harness`, from ticks with room for one event.
fn next_event(harness: *Harness) !Event {
    var one: [1]Event = undefined;
    for (0..rounds_max) |_| {
        if (try harness.tick(&one, wait_ns) == 1) return one[0];
    }
    return error.NoEvent;
}

/// Sends `message` to `to` from a loop of its own, so the receiver's loop makes no tick for it.
fn send_message(to: Address) !void {
    var harness: Harness = undefined;
    try harness.init(1, null);
    defer harness.deinit();
    const sender = try sync.open_datagram(.ipv4, null, .{});
    defer sync.close_now(sender);
    var out: Outbound = .{
        .peer = to,
        .local = undefined,
        .segment_bytes = 0,
        .ecn = .not_ect,
        .flags = .{ .peer = true },
    };
    try harness.submit(&.{Operation.send_to(send, sender, message, &out)}, &.{});
    const sent = try next_event(&harness);
    try testing.expectEqual(@as(u32, message.len), try sent.outcome());
}

test "a socket that takes a closed socket's number receives, with room for one event a tick" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const group = try harness.loop.reserve_buffer_group();
    try harness.loop.provide_datagram_buffers(group, &group_memory, group_buffers, buffer_bytes, .{});

    // The first receive is active: a tick has handed it to the kernel.
    const old = try sync.open_datagram(.ipv4, &loopback, .{});
    var handles: [1]core.Handle = undefined;
    harness.submit(&.{Operation.receive_from(old_receive, old, group)}, &handles) catch |err| {
        sync.close_now(old);
        return err;
    };
    var one: [1]Event = undefined;
    const started = harness.tick(&one, 0);
    harness.loop.cancel(handles[0]);
    sync.close_now(old);
    try testing.expectEqual(@as(u32, 0), try started);

    // The kernel gives the lowest free number, which is the one just closed.
    const new = try sync.open_datagram(.ipv4, &loopback, .{});
    defer sync.close_now(new);
    try testing.expectEqual(old, new);
    try harness.submit(&.{Operation.receive_from(new_receive, new, group)}, &handles);

    const canceled = try next_event(&harness);
    try testing.expectEqual(@as(u64, old_receive), canceled.user_data);
    try testing.expectError(error.Canceled, canceled.outcome());
    // One more tick, so a change that the tick before left on its list reaches the kernel.
    try testing.expectEqual(@as(u32, 0), try harness.tick(&one, 0));

    try send_message(try sync.local_address(new));
    const received = try next_event(&harness);
    try testing.expectEqual(@as(u64, new_receive), received.user_data);
    try testing.expectEqualStrings(message, harness.loop.datagram(group, received).bytes);
    harness.loop.give_back_buffer(group, received.flags.buffer_id);

    harness.loop.cancel(handles[0]);
    var events: [conformance.operations]Event = undefined;
    try harness.loop.drain(&events);
}

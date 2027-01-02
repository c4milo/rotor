//! A socket that takes the descriptor number of a closed socket, whose receive was canceled just
//! before. The kernel removes what the loop registered for the closed socket, and the number then
//! names the new one. So nothing the loop still holds for the old receive may reach the new one.
//!
//! The tick after the cancel has room for one event, and the `canceled` event takes that place. On
//! kqueue, the tick's `kevent` call then has no room for the answer to a refused change, and the
//! call fails (decision 12, point 10).
const std = @import("std");
const testing = std.testing;
const core = @import("core");
const backend = @import("backend");
const conformance = @import("conformance.zig");

const Harness = conformance.Harness;
const Event = core.Event;
const Operation = core.Operation;
const Outbound = core.datagram.Outbound;
const sync = backend.sync;

const group_buffers = 8;
const buffer_bytes = 512;
const group_bytes = backend.buffers.group_bytes(group_buffers, buffer_bytes);
var group_memory: [group_bytes]u8 align(backend.buffers.group_alignment) = undefined;

const loopback = core.Address.ipv4(.{ 127, 0, 0, 1 }, 0);
const message = "for the new socket";

const old_receive_user_data = 1;
const new_receive_user_data = 2;
const send_user_data = 3;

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
    var one: [1]Event = undefined;
    {
        errdefer sync.close_now(old);
        try harness.submit(&.{Operation.receive_from(old_receive_user_data, old, group)}, &handles);
        try testing.expectEqual(@as(u32, 0), try harness.tick(&one, 0));
    }
    harness.loop.cancel(handles[0]);
    sync.close_now(old);

    // The kernel gives the lowest free number, which is the one just closed.
    const new = try sync.open_datagram(.ipv4, &loopback, .{});
    defer sync.close_now(new);
    try testing.expectEqual(old, new);
    try harness.submit(&.{Operation.receive_from(new_receive_user_data, new, group)}, &handles);

    try harness.collect(&one);
    try testing.expectEqual(@as(u64, old_receive_user_data), one[0].user_data);
    try testing.expectError(error.Canceled, one[0].outcome());
    // One more tick, so a change that the tick before left on its list reaches the kernel.
    try testing.expectEqual(@as(u32, 0), try harness.tick(&one, 0));

    const sender = try sync.open_datagram(.ipv4, null, .{});
    defer sync.close_now(sender);
    var out: Outbound = .{
        .peer = try sync.local_address(new),
        .local = undefined,
        .segment_bytes = 0,
        .ecn = .not_ect,
        .flags = .{ .peer = true },
    };
    try harness.submit(&.{Operation.send_to(send_user_data, sender, message, &out)}, &.{});
    var arrived: [2]Event = undefined;
    try harness.collect(&arrived);
    const sent = try Harness.find(&arrived, send_user_data);
    try testing.expectEqual(@as(u32, message.len), try sent.outcome());
    const received = try Harness.find(&arrived, new_receive_user_data);
    try testing.expectEqualStrings(message, harness.loop.datagram(group, received).bytes);
    harness.loop.give_back_buffer(group, received.flags.buffer_id);

    harness.loop.cancel(handles[0]);
    var events: [conformance.operations]Event = undefined;
    try harness.loop.drain(&events);
}

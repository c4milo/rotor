//! The flush: what `tick` does with the slots `core.Tables.submit` queued. An operation is tried
//! at once, and only one that would block is registered with the kernel and left to wait
//! (decision 12, point 1). Whatever ends here ends on the tables' finished list, so its event is
//! handed over by the same tick, and never by `submit` or `cancel` (decision 5, rule 2).
//!
//! One of the six hot files decision 7 names. This is the plain version.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const constants = @import("constants.zig");
const descriptors_module = @import("kqueue_descriptors.zig");
const group_module = @import("kqueue_group.zig");
const offload_module = @import("kqueue_offload.zig");
const perform = @import("kqueue_perform.zig");
const queue_module = @import("kqueue_queue.zig");
const sync = @import("kqueue_sync.zig");
const kqueue = @import("kqueue.zig");

const Loop = kqueue.Loop;
const Slot = core.Slot;
const Filter = core.waiters.Filter;
const Kevent = queue_module.Kevent;

/// Handles queued slots, oldest first, until none is left or the tick's changes are full. The file
/// operations held for the offload's room go first, so a later one never passes them (decision 18,
/// amendment of 2026-11-06).
pub fn flush(loop: *Loop) void {
    const tables = &loop.tables;
    const in_flight = &loop.inbox.offload_in_flight;
    if (in_flight.held.count != 0) in_flight.flush(tables, loop, offload_module.hand_out);
    const queued = tables.pending.count;
    // Each loop the posts of this flush must wake is woken once, after the flush (decision 12,
    // point 6).
    var wakes: core.remote.Wakes = .{};
    var visited: u32 = 0;
    while (visited < queued) : (visited += 1) {
        const index = tables.next_pending() orelse break;
        // An operation that has to wait needs room for its registration.
        if (loop.changes_used == constants.changes_max) break;
        tables.take_pending(index);
        flush_one(loop, index, tables.table.at(index), &wakes);
    }
    if (loop.inbox.registry) |registry| {
        const dropped = &loop.dropped_wake_count;
        if (registry.group) {
            wakes.send(registry, group_module.wake_sent, dropped);
        } else {
            wakes.send(registry, queue_module.Queue.wake_sent, dropped);
        }
    }
    assert(tables.pending.count <= queued);
}

/// Sends the one wake a `post` asked for, and counts it in `loop.dropped_wake_count` when the
/// kernel refused it (decision 4, fourth amendment of 2026-11-06).
pub fn wake_one(loop: *Loop, group: bool, descriptor: core.Descriptor) void {
    const sent = if (group)
        group_module.wake_sent(descriptor)
    else
        queue_module.Queue.wake_sent(descriptor);
    if (!sent) loop.dropped_wake_count += 1;
}

fn flush_one(loop: *Loop, index: u32, slot: *Slot, wakes: *core.remote.Wakes) void {
    assert(slot.state == .queued);
    const tables = &loop.tables;
    switch (slot.tag) {
        .post => {
            const result = core.remote.post(loop.inbox.registry, tables.id, slot, wakes);
            tables.finish_local(index, result);
        },
        .close => close(loop, index, slot),
        else => start(loop, index, slot),
    }
}

/// Tries the operation now. Two kinds are not tried and go straight to waiting, so that the reap
/// produces their events: a multishot operation, whose events are many, and a receive from a
/// group, whose event names a buffer, which the finished list has no room to carry.
fn start(loop: *Loop, index: u32, slot: *Slot) void {
    if (slot.flags.descriptor_registered) descriptors_module.resolve(loop, slot);
    if (slot.flags.multishot or slot.flags.buffer_group) {
        return wait(loop, index, slot, perform.filter_of(slot.tag));
    }
    const attempt = perform.attempt(loop, slot);
    // The caller's offload has it now, and a worker's ring carries the result back (decision 18).
    // The slot stays the loop's until then, which is decision 5, rule 3 for its buffer.
    if (attempt.outcome == .offloaded) return offload_module.hand_out(loop, index, slot);
    if (attempt.outcome != .done) return wait(loop, index, slot, attempt.filter());
    assert(attempt.buffer_id == null);
    loop.tables.finish_local(index, attempt.result);
}

/// Puts the slot on the list of its descriptor and filter, and registers the filter when the
/// slot is the first there. A multishot operation keeps its filter; every other is one-shot.
///
/// A canceled operation can have left a one-shot filter in the kernel. EV_ADD does not make that
/// filter a kept one, so the reap registers it anew once it fires (decision 12, point 3).
pub fn wait(loop: *Loop, index: u32, slot: *Slot, filter: Filter) void {
    const tables = &loop.tables;
    if (slot.flags.multishot) assert(loop.waiters.count(slot.descriptor, filter) == 0);
    const first = loop.waiters.add(tables.table.slots, slot.descriptor, filter, index);
    if (first) register(loop, slot.descriptor, filter, slot.flags.multishot);
    tables.hand_over(index, slot);
}

/// Adds the change that asks the kernel to report `descriptor` ready on `filter`: once, or for
/// as long as the filter stays when `keep` is set.
pub fn register(loop: *Loop, descriptor: core.Descriptor, filter: Filter, keep: bool) void {
    const once: u16 = if (keep) 0 else std.c.EV.ONESHOT;
    push_change(loop, queue_module.descriptor_event(
        descriptor,
        kernel_filter(filter),
        std.c.EV.ADD | once,
    ));
}

/// Adds the change that removes a filter a multishot operation kept.
pub fn unregister(loop: *Loop, descriptor: core.Descriptor, filter: Filter) void {
    push_change(loop, queue_module.descriptor_event(
        descriptor,
        kernel_filter(filter),
        std.c.EV.DELETE,
    ));
}

/// What `descriptor` needs registered on `filter` once an operation has left its list. When
/// another operation waits there, it needs a one-shot filter. The one that left had either a
/// one-shot filter, which has fired, or a kept filter, which the operation behind it relied on.
/// A kept filter is deleted and a one-shot filter added in its place: macOS keeps a filter kept
/// when EV_ONESHOT is added to it, measured on 2026-09-23. With nobody waiting, a kept filter is
/// deleted too, because it would report for ever with nobody to serve.
pub fn after_leaving(loop: *Loop, descriptor: core.Descriptor, filter: Filter, kept: bool) void {
    if (kept) unregister(loop, descriptor, filter);
    if (loop.waiters.count(descriptor, filter) != 0) register(loop, descriptor, filter, false);
}

/// Adds `change` to the tick's changelist, and applies the list first when it is full.
fn push_change(loop: *Loop, change: Kevent) void {
    if (loop.changes_used == constants.changes_max) apply_early(loop);
    assert(loop.changes_used < constants.changes_max);
    loop.changes[loop.changes_used] = change;
    loop.changes_used += 1;
}

/// Hands a full changelist to the kernel before the tick's own call. A reap, or a run of cancels
/// between two ticks, can add more than `changes_max` changes. That costs one more system call
/// here, where it used to halt. Every change carries EV_RECEIPT, so the kernel answers each one, in
/// order, into a list that holds exactly those answers, and drains no readiness: measured on
/// macOS 26.6.2 on 2026-09-23. An EV_ADD the kernel refused goes back on the list, so the
/// tick's own call reports the refusal as it reports every other. A call that fails as a whole
/// drops the changes, as `Queue.wake` drops a wake: `exchange` has already made the call again
/// after EINTR. The list is full, so it has no room to keep them and take the new change too.
fn apply_early(loop: *Loop) void {
    apply_with_receipts(loop) catch {
        loop.changes_used = 0;
    };
}

/// Applies the changelist in a call of its own, with EV_RECEIPT on every change, and leaves on the
/// list only each EV_ADD the kernel refused. With a receipt and room for every answer, the
/// kernel answers each change and does not fail the call on one it refused (decision 12, point 10).
/// A call that fails as a whole leaves the list as it was, without the receipts, and returns the
/// error.
///
/// An EV_DELETE always leaves the list. A refused one has no filter to remove, and the changes
/// behind it are applied now. If it stayed, the next call would apply it after them. A new socket
/// can have the number of a closed one, and that call would then delete the new socket's filter
/// (decision 12, point 10, amendment of 2027-01-01).
pub fn apply_with_receipts(loop: *Loop) queue_module.ExchangeError!void {
    comptime assert(constants.changes_max <= constants.readiness_max);
    const changes = loop.changes[0..loop.changes_used];
    assert(changes.len >= 1);
    for (changes) |*change| change.flags |= std.c.EV.RECEIPT;
    var receipts: [constants.changes_max]Kevent = undefined;
    const answered = loop.queue.exchange(changes, receipts[0..changes.len], null) catch |failure| {
        for (changes) |*change| change.flags &= ~@as(u16, std.c.EV.RECEIPT);
        return failure;
    };
    assert(answered <= changes.len);
    loop.changes_used = 0;
    for (receipts[0..answered], changes[0..answered]) |receipt, change| {
        assert(receipt.ident == change.ident and receipt.filter == change.filter);
        if (change.flags & std.c.EV.DELETE != 0) {
            drop_refused_adds(loop, change);
            continue;
        }
        if (receipt.data == 0) continue;
        var again = change;
        again.flags &= ~@as(u16, std.c.EV.RECEIPT);
        loop.changes[loop.changes_used] = again;
        loop.changes_used += 1;
    }
}

/// Removes the changes of `descriptor` from the changelist, before the descriptor closes. No
/// operation waits for them. A socket that takes the number in the same flush would otherwise get
/// their filters, and a kept one would end every wait of the loop with no operation to serve
/// (decision 12, point 3). Each change on the list names a descriptor here: the tick adds its trigger
/// and its timer after the flush, and takes them off after the call.
fn drop_changes(loop: *Loop, descriptor: core.Descriptor) void {
    var left: u32 = 0;
    for (loop.changes[0..loop.changes_used]) |change| {
        if (change.ident == @as(usize, @intCast(descriptor))) continue;
        loop.changes[left] = change;
        left += 1;
    }
    assert(left <= loop.changes_used);
    loop.changes_used = left;
}

/// Removes from the list each refused EV_ADD of the filter that `delete` names. The operation that
/// asked for it has ended. If the EV_ADD stayed without its EV_DELETE, a new socket with the same
/// number would get a filter that no operation waits for, and each wait would end at once.
fn drop_refused_adds(loop: *Loop, delete: Kevent) void {
    var kept: u32 = 0;
    for (loop.changes[0..loop.changes_used]) |change| {
        if (change.ident == delete.ident and change.filter == delete.filter) continue;
        loop.changes[kept] = change;
        kept += 1;
    }
    loop.changes_used = kept;
}

pub fn kernel_filter(filter: Filter) i16 {
    return switch (filter) {
        .read => std.c.EVFILT.READ,
        .write => std.c.EVFILT.WRITE,
    };
}

/// Ends with `canceled` every operation that waits on the descriptor, and every file operation
/// held for the offload's room, then closes it. The finished list keeps their order, so the caller
/// sees each of them before the close (decision 5, rule 6). Closing the descriptor removes its
/// filters from the kqueue.
///
/// An operation out on a worker is the worker's until its result comes back. While one is out on
/// the descriptor, the loop keeps the close and does not close the descriptor. The drain that takes
/// the last such result calls this again, and it closes then (decision 18, ruling (d) of
/// 2026-11-06). So the worker's call never runs on a closed descriptor, or on a file that took its
/// number, and its event comes before the close's event.
pub fn close(loop: *Loop, index: u32, slot: *Slot) void {
    const tables = &loop.tables;
    const in_flight = &loop.inbox.offload_in_flight;
    tables.end_waiters(&loop.waiters, slot.descriptor);
    in_flight.end_descriptor(tables, slot.descriptor);
    if (in_flight.keep_close(tables, index)) return;
    drop_changes(loop, slot.descriptor);
    sync.close_now(slot.descriptor);
    tables.finish_local(index, 0);
}

const testing = std.testing;

test "a full changelist is applied early, and only a refused EV_ADD waits for the tick" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    const options: Loop.Options = .{ .operations = 4, .entries = 4 };
    var memory: [Loop.memory_bytes(&options)]u8 align(core.layout.memory_alignment) = undefined;
    var loop: Loop = undefined;
    try loop.init(&memory, &options);
    defer loop.deinit();
    const pair = try @import("kqueue_testing.zig").nonblocking_pair();
    defer for (pair) |descriptor| {
        _ = std.c.close(descriptor);
    };

    const closed = std.c.dup(pair[0]);
    try testing.expect(closed >= 0);
    _ = std.c.close(closed);

    // The kernel refuses the last two changes: an add for a closed descriptor, and a delete of a
    // filter that was never added. It accepts the others.
    for (0..constants.changes_max - 2) |_| register(&loop, pair[0], .read, false);
    register(&loop, closed, .read, true);
    unregister(&loop, pair[1], .read);
    try testing.expectEqual(constants.changes_max, loop.changes_used);

    // One more change applies the list first. The refused add is put back for the tick, as it was,
    // and the new change follows it. The refused delete is dropped.
    register(&loop, pair[0], .write, false);
    try testing.expectEqual(@as(u32, 2), loop.changes_used);
    try testing.expectEqual(@as(usize, @intCast(closed)), loop.changes[0].ident);
    try testing.expectEqual(@as(u16, std.c.EV.ADD), loop.changes[0].flags);
    try testing.expectEqual(@as(usize, @intCast(pair[0])), loop.changes[1].ident);
    try testing.expectEqual(std.c.EVFILT.WRITE, loop.changes[1].filter);
    loop.changes_used = 0;
}

test "the changes of one descriptor are dropped, and the others keep their order" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    const options: Loop.Options = .{ .operations = 4, .entries = 4 };
    var memory: [Loop.memory_bytes(&options)]u8 align(core.layout.memory_alignment) = undefined;
    var loop: Loop = undefined;
    try loop.init(&memory, &options);
    defer loop.deinit();
    const closing = 10;
    register(&loop, closing, .read, true);
    register(&loop, 11, .read, false);
    register(&loop, closing, .write, false);
    register(&loop, 12, .write, false);
    drop_changes(&loop, closing);
    try testing.expectEqual(@as(u32, 2), loop.changes_used);
    try testing.expectEqual(@as(usize, 11), loop.changes[0].ident);
    try testing.expectEqual(@as(usize, 12), loop.changes[1].ident);
    loop.changes_used = 0;
}

test "a close drops the registration of its descriptor, so a socket that takes the number has none" {
    if (!@import("builtin").os.tag.isDarwin()) return error.SkipZigTest;
    const options: Loop.Options = .{ .operations = 4, .entries = 4 };
    var memory: [Loop.memory_bytes(&options)]u8 align(core.layout.memory_alignment) = undefined;
    var loop: Loop = undefined;
    try loop.init(&memory, &options);
    defer loop.deinit();
    const listener = try sync.listen(&core.Address.ipv4(.{ 127, 0, 0, 1 }, 0), .{ .backlog = 1, .reuse_port = false });
    defer sync.close_now(listener);
    const address = try sync.local_address(listener);
    const client = try sync.open_socket(.ipv4);
    defer sync.close_now(client);
    const pair = try @import("kqueue_testing.zig").nonblocking_pair();
    defer sync.close_now(pair[1]);

    // The client's connection waits at the listener.
    var events: [4]core.Event = undefined;
    for ([_]core.Operation{
        core.Operation.connect(0, client, &address),
        core.Operation.readable(1, listener),
    }) |operation| {
        try testing.expectEqual(@as(u32, 1), loop.submit(&.{operation}, &.{}));
        try testing.expectEqual(@as(u32, 1), try loop.tick(&events, core.constants.ns_per_s));
    }

    // A kept filter of the first end waits on the changelist, as the reap leaves one. One flush then
    // closes that end and accepts the connection, which takes its number.
    register(&loop, pair[0], .read, true);
    const close_and_accept = [_]core.Operation{
        core.Operation.close(2, pair[0]),
        core.Operation.accept(3, listener),
    };
    try testing.expectEqual(@as(u32, 2), loop.submit(&close_and_accept, &.{}));
    try testing.expectEqual(@as(u32, 2), try loop.tick(&events, 0));
    const accepted: core.Descriptor = @intCast(try events[1].outcome());
    defer sync.close_now(accepted);
    try testing.expectEqual(pair[0], accepted);

    // No operation waits on the accepted socket, so its bytes must not end a tick's wait.
    try testing.expectEqual(@as(isize, 1), std.c.write(client, "x", 1));
    const wait_ns = 20 * core.constants.ns_per_ms;
    const before_ns = loop.now_ns();
    try testing.expectEqual(@as(u32, 0), try loop.tick(&events, wait_ns));
    try testing.expect(loop.now_ns() - before_ns >= wait_ns);
}

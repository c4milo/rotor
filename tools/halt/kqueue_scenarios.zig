//! Halt scenarios for the `kqueue` module: the assertions a caller's mistake can reach. Each runs
//! on a loop with tables and no kqueue, because every one of them halts before the loop would
//! enter the kernel, so the check runs on every host. The owner checks, one per entry point, are in
//! `kqueue_scenarios_owner.zig`, and the checks of the descriptor a registry keeps for a loop are in
//! `kqueue_scenarios_wake.zig`.
const std = @import("std");
const core = @import("core");
const kqueue = @import("kqueue");
const owner = @import("kqueue_scenarios_owner.zig");
const wake = @import("kqueue_scenarios_wake.zig");
const scenario = @import("scenario.zig");

const Loop = kqueue.Loop;
const datagram_shapes = @import("datagram_shapes.zig").Scenario(Loop, kqueue.buffers);
const buffer_release = @import("buffer_release.zig").Scenario(Loop, kqueue.buffers);

const options: Loop.Options = .{ .operations = 4, .entries = 4, .id = 2 };

var memory: [Loop.memory_bytes(&options)]u8 align(core.layout.memory_alignment) = undefined;
var loop: Loop align(@alignOf(Loop)) = undefined;

const one_timer = [_]core.Operation{
    .{ .user_data = 1, .kind = .{ .timer = .{ .after_ns = 1 } } },
};

/// `deinit` checks this first. The scenario calls the check itself, because its loop has no ring
/// for `deinit` to close, and a halt inside the ring's own close would pass for the wrong reason.
fn end_a_loop_with_an_operation_in_flight() void {
    loop.init_tables(&memory, &options);
    _ = loop.submit(&one_timer, &.{});
    scenario.reached_violation();
    loop.assert_empty();
}

/// A watch that still reads the heartbeat when the loop ends (decision 28). With the check
/// deleted, `deinit` closes the loop's kqueue and returns.
fn end_a_loop_that_a_watch_reads() void {
    loop.init(&memory, &options) catch return;
    var watch = loop.heartbeat().watch();
    _ = &watch;
    scenario.reached_violation();
    loop.deinit();
}

fn post_to_the_loop_itself() void {
    loop.init_tables(&memory, &options);
    const post = [_]core.Operation{.{ .user_data = 1, .kind = .{ .post = .{
        .target = options.id,
        .message = .{ .payload = 0, .tag = 0 },
    } } }};
    scenario.reached_violation();
    _ = loop.submit(&post, &.{});
}

fn submit_more_handles_than_operations() void {
    loop.init_tables(&memory, &options);
    var handles: [2]core.Handle = undefined;
    scenario.reached_violation();
    _ = loop.submit(&one_timer, &handles);
}

/// A loop that has ended holds no kqueue, so it has nothing for a host to wait on (decision 23).
/// `deinit` leaves the queue's descriptor at -1, which this loop is given: it has tables and no
/// kqueue. With the check deleted the call answers -1 and returns.
fn ask_an_ended_loop_for_its_wait_descriptor() void {
    loop.init_tables(&memory, &options);
    loop.queue = .{ .descriptor = -1 };
    scenario.reached_violation();
    _ = loop.wait_descriptor();
}

// The offload's assertions (decision 18). Each is a mistake only the caller can make, and each
// halts before the loop would enter the kernel, so these run on every host like the rest.

/// One worker, so ring 0 is the only ring there is.
const offload_workers: u16 = 1;

const offload_options: Loop.Options = .{
    .operations = 4,
    .entries = 4,
    .id = 2,
    .file_policy = .offload,
    .offload = .{ .context = null, .submit = capture, .workers = offload_workers },
};

const alignment = core.layout.memory_alignment;
var offload_memory: [Loop.memory_bytes(&offload_options)]u8 align(alignment) = undefined;
const ring_bytes = kqueue.offload_module.memory_bytes(offload_workers);
var ring_memory: [ring_bytes]u8 align(alignment) = undefined;

/// Ring memory with room to spare, for the scenario that asks for more workers than the limit. With
/// a small block, `init_rings` would refuse the memory before the worker count was ever judged, and
/// the scenario would halt for the wrong reason: deleting the bound it tests would still halt.
var ample_ring_memory: [1 << 20]u8 align(alignment) = undefined;

/// The work the loop handed out, kept so a scenario can answer with it.
var captured: ?*core.offload.Work = null;

fn capture(context: ?*anyopaque, work: *core.offload.Work) void {
    _ = context;
    captured = work;
}

/// A descriptor no process has open. `Operation.assert_valid` refuses a negative one, so the read
/// below needs a real number, and the check under test fires before the system call is made. It is
/// deliberately high rather than 0: if a mutation moved that check after the call, this answers
/// `EBADF` at once, where a `pread` of descriptor 0 could block on standard input and hang the
/// check instead of reporting that it did not halt.
const closed_descriptor: core.Descriptor = 4096;

var read_buffer: [64]u8 = undefined;

const one_read = [_]core.Operation{
    .{ .user_data = 1, .kind = .{ .read = .{
        .file = closed_descriptor,
        .buffer = .{ .bytes = &read_buffer },
        .offset = 0,
    } } },
};

/// Hands one file read to the offload without entering the kernel: under the `offload` policy the
/// flush calls the caller's `submit` and makes no system call.
fn hand_out_one() *core.offload.Work {
    var options_with_rings = offload_options;
    options_with_rings.offload_memory = &ring_memory;
    loop.init_tables(&offload_memory, &options_with_rings);
    _ = loop.submit(&one_read, &.{});
    kqueue.submit_module.flush(&loop);
    return captured.?;
}

/// A worker index the loop holds no ring for. With one worker there is one ring, index 0, so a
/// caller that answers as worker 1 is answering a loop that never gave it a ring. `run` halts on
/// the bounds check of its ring lookup, which comes before the system call. This scenario cannot
/// show that order: with the lookup moved after the call, it still halts, one system call later.
fn answer_as_a_worker_the_loop_has_no_ring_for() void {
    const work = hand_out_one();
    scenario.reached_violation();
    work.run(offload_workers);
}

/// A worker's push into a full ring. The loop hands out at most `offload_in_flight_max` operations,
/// so only rotor's own count can break this (decision 18, amendment of 2026-11-06). The scenario
/// fills the ring itself, and `run` makes its system call and then pushes. With the check deleted,
/// the result is dropped, no wake is due, and `run` returns.
fn push_a_result_into_a_full_ring() void {
    const work = hand_out_one();
    const ring = &loop.inbox.completions[0];
    for (0..core.constants.mailbox_messages) |_| {
        if (!ring.push(.{ .tag = 0, .payload = work.index })) return;
    }
    scenario.reached_violation();
    work.run(0);
}

/// The `offload` policy with no offload: nothing would ever answer, so every file operation would
/// wait for a final event that cannot come (decision 5, rule 1).
fn choose_the_offload_policy_without_an_offload() void {
    var options_without: Loop.Options = offload_options;
    options_without.offload = null;
    scenario.reached_violation();
    loop.init_tables(&offload_memory, &options_without);
}

/// An offload with no worker: `submit` would be called and no thread would ever run the work.
fn give_an_offload_no_workers() void {
    var options_empty: Loop.Options = offload_options;
    options_empty.offload = .{ .context = null, .submit = capture, .workers = 0 };
    options_empty.offload_memory = &ring_memory;
    scenario.reached_violation();
    loop.init_tables(&offload_memory, &options_empty);
}

/// An offload under a policy that never hands it work. The options refuse it, and until 2026-09-23
/// nothing enforced that: the loop kept the offload and never called it.
fn name_an_offload_under_another_policy() void {
    var options_blocking: Loop.Options = offload_options;
    options_blocking.file_policy = .blocking;
    options_blocking.offload_memory = &ring_memory;
    scenario.reached_violation();
    loop.init_tables(&offload_memory, &options_blocking);
}

/// An offload with more workers than a loop holds rings for.
fn give_an_offload_more_workers_than_the_limit() void {
    var options_many: Loop.Options = offload_options;
    options_many.offload = .{
        .context = null,
        .submit = capture,
        .workers = core.constants.offload_workers_max + 1,
    };
    options_many.offload_memory = &ample_ring_memory;
    scenario.reached_violation();
    loop.init_tables(&offload_memory, &options_many);
}

// The Remote's assertions (decision 4). Each is a mistake only the caller can make, and each halts
// before anything would enter the kernel: on kqueue a Remote's `init` and `post` reach the
// registry and its rings before any system call, so a remote here is set up as a caller sets one
// up.

/// A registry of two slots, which the scenarios claim as a loop and a remote would.
const remote_ids: u16 = 2;
const remote_registry_bytes = kqueue.Registry.memory_bytes(remote_ids);
var remote_registry_memory: [remote_registry_bytes]u8 align(core.layout.memory_alignment) =
    undefined;
var remote_registry: kqueue.Registry align(@alignOf(kqueue.Registry)) = undefined;
var remote_one: kqueue.Remote align(@alignOf(kqueue.Remote)) = undefined;

/// Two remotes claiming one id would put two producers on a single-producer ring.
fn claim_one_id_with_two_remotes() void {
    remote_registry.init(&remote_registry_memory, remote_ids);
    var remote_two: kqueue.Remote = undefined;
    remote_one.init(&remote_registry, 1) catch return;
    scenario.reached_violation();
    remote_two.init(&remote_registry, 1) catch return;
}

/// A remote claiming an id a loop already holds: the loop published a queue there, and the remote
/// would overwrite it.
fn claim_a_loops_id_with_a_remote() void {
    remote_registry.init(&remote_registry_memory, remote_ids);
    remote_registry.set(0, 3);
    scenario.reached_violation();
    remote_one.init(&remote_registry, 0) catch return;
}

/// A remote posting to its own id. It has no queue to receive with, so a message to oneself is a
/// programmer error, as a loop posting to itself is.
fn post_from_a_remote_to_itself() void {
    remote_registry.init(&remote_registry_memory, remote_ids);
    remote_one.init(&remote_registry, 1) catch return;
    scenario.reached_violation();
    _ = remote_one.post(1, .{ .payload = 0, .tag = 0 }) catch {};
}

/// A tag above `message_tag_wake`, which the receiving loop could not fit in an event's result.
fn post_a_tag_above_the_limit() void {
    remote_registry.init(&remote_registry_memory, remote_ids);
    remote_one.init(&remote_registry, 1) catch return;
    scenario.reached_violation();
    _ = remote_one.post(0, .{ .payload = 0, .tag = core.constants.message_tag_wake + 1 }) catch {};
}

/// Memory for one small group, with two alignments of slack: the scenario aligns a pointer forward
/// inside this array and then spoils it, so it needs room for both steps.
const group_scenario_buffers = 2;
const group_scenario_buffer_bytes = 64;
const group_scenario_alignment = kqueue.buffers.group_alignment;
const group_scenario_bytes =
    kqueue.buffers.group_bytes(group_scenario_buffers, group_scenario_buffer_bytes);
const group_scenario_slack = group_scenario_bytes + 2 * group_scenario_alignment;
var group_memory: [group_scenario_slack]u8 align(group_scenario_alignment) = undefined;

/// A group whose memory is one byte past the alignment the call requires, which on this backend is
/// u16: the free list is read through a `[*]u16`.
///
/// The address is aligned forward first and spoiled after, rather than taken from the array as
/// declared. This platform does not always give a static the alignment it asks for: a
/// `[N]u8 align(64 KiB)` came back 16 KiB aligned under `zig run` on macOS on 2026-09-22, which is
/// why relying on the declaration would make this scenario halt whether or not the offset was there.
///
/// The slice is built with safety checks off, which is what makes this test rotor's own assertion
/// and not the compiler's: an `@alignCast` in a checked build refuses the cast at the call site, and
/// a caller built without checks does not. rotor's assertions stay on either way (CLAUDE.md
/// non-negotiable 1), and that is the gap this covers.
fn provide_a_group_that_is_not_aligned() void {
    loop.init_tables(&memory, &options);
    const group = loop.reserve_buffer_group() catch return;
    const base = std.mem.alignForward(usize, @intFromPtr(&group_memory), group_scenario_alignment);
    const misaligned = blk: {
        @setRuntimeSafety(false);
        const start: [*]align(group_scenario_alignment) u8 = @ptrFromInt(base + 1);
        break :blk start[0..group_scenario_bytes];
    };
    scenario.reached_violation();
    loop.provide_buffers(
        group,
        misaligned,
        group_scenario_buffers,
        group_scenario_buffer_bytes,
    ) catch {};
}

// The tick's entry checks (decision 8, class B), which `core.Tables.begin_tick` makes for every
// backend. The queue holds a descriptor no process has open, so with a check deleted
// the tick's `kevent` call fails and `tick` returns the error.

var no_events: [0]core.Event align(@alignOf(core.Event)) = .{};
var too_many_events: [core.constants.batch_max + 1]core.Event align(@alignOf(core.Event)) =
    undefined;
var one_event: [1]core.Event align(@alignOf(core.Event)) = undefined;

fn init_with_a_closed_queue() void {
    loop.init_tables(&memory, &options);
    loop.queue = .{ .descriptor = closed_descriptor };
}

fn tick_with_no_space_for_an_event() void {
    init_with_a_closed_queue();
    scenario.reached_violation();
    _ = loop.tick(&no_events, 0) catch {};
}

fn tick_with_more_events_than_a_batch() void {
    init_with_a_closed_queue();
    scenario.reached_violation();
    _ = loop.tick(&too_many_events, 0) catch {};
}

/// A wait above `wait_ns_max`, in a tick that has an event to hand over: a timer cancelled while it
/// was still queued, which the flush ends without the kernel. Such a tick never asks `wait_bound`
/// how long to wait, and until 2026-09-23 that was the only place kqueue and epoll checked the
/// wait.
fn tick_with_a_wait_above_the_limit() void {
    init_with_a_closed_queue();
    var handle: [1]core.Handle = undefined;
    _ = loop.submit(&one_timer, &handle);
    loop.cancel(handle[0]);
    scenario.reached_violation();
    _ = loop.tick(&one_event, core.constants.wait_ns_max + 1) catch {};
}

/// The wait timer bounds a tick's wait (decision 12, point 7), so it never fires at once and never
/// later than a tick may wait. Only the tick arms it, and a scenario reaches its bounds through the
/// change's own parameter.
fn arm_a_wait_timer_of_nothing() void {
    scenario.reached_violation();
    _ = kqueue.queue_module.wait_timer(0);
}

fn arm_a_wait_timer_above_the_wait_limit() void {
    scenario.reached_violation();
    _ = kqueue.queue_module.wait_timer(core.constants.wait_ns_max + 1);
}

/// The group's memory, aligned forward at run time for the reason the scenario above gives.
fn aligned_group_memory() []align(group_scenario_alignment) u8 {
    const base = std.mem.alignForward(usize, @intFromPtr(&group_memory), group_scenario_alignment);
    const start: [*]align(group_scenario_alignment) u8 = @ptrFromInt(base);
    return start[0..group_scenario_bytes];
}

fn provide_the_group(group: core.BufferGroup) kqueue.buffers.ProvideError!void {
    return loop.provide_buffers(
        group,
        aligned_group_memory(),
        group_scenario_buffers,
        group_scenario_buffer_bytes,
    );
}

/// Aligned memory, so the group is made, and then the same group id again: the second call would
/// leave the first group's buffers with the caller and no way to give them back.
fn provide_one_group_id_twice() void {
    loop.init_tables(&memory, &options);
    const group = loop.reserve_buffer_group() catch return;
    provide_the_group(group) catch return;
    scenario.reached_violation();
    provide_the_group(group) catch {};
}

/// The buffers are registered once per loop. A second call would replace what the first recorded
/// while the kernel still held the first set, on the backend where registering means something.
fn register_buffers_twice() void {
    loop.init_tables(&memory, &options);
    var block: [64]u8 = undefined;
    const registered = [_][]u8{&block};
    loop.register_buffers(&registered) catch return;
    scenario.reached_violation();
    loop.register_buffers(&registered) catch {};
}

/// A buffer id the group does not have: giving it back would put a buffer past the group's memory
/// on the free list. One buffer is taken out first, as a receive would take it, so the free list has
/// room and the id check is the only assertion this call can reach.
fn give_back_a_buffer_the_group_does_not_hold() void {
    loop.init_tables(&memory, &options);
    const group = loop.reserve_buffer_group() catch return;
    provide_the_group(group) catch return;
    _ = loop.groups[@intFromEnum(group)].take() orelse return;
    scenario.reached_violation();
    loop.give_back_buffer(group, group_scenario_buffers);
}

/// Two datagram groups of different shapes on one loop (`datagram_shapes.zig`).
fn provide_datagram_groups_of_two_shapes() void {
    loop.init_tables(&memory, &options);
    datagram_shapes.provide_two_shapes(&loop);
}

/// A group taken back while a receive from it is in flight (`buffer_release.zig`).
fn release_a_group_in_use() void {
    loop.init_tables(&memory, &options);
    buffer_release.release_a_group_in_use(&loop);
}

/// A group taken back that was never provided (`buffer_release.zig`).
fn release_a_group_never_provided() void {
    loop.init_tables(&memory, &options);
    buffer_release.release_a_group_never_provided(&loop);
}

/// A group provided that no caller reserved (`buffer_release.zig`).
fn provide_a_group_never_reserved() void {
    loop.init_tables(&memory, &options);
    buffer_release.provide_a_group_never_reserved(&loop);
}

/// A tick keeps the registrations of a failed call (decision 12, point 10, proposed on
/// 2026-11-06). Only the tick calls `recover`, and a scenario reaches its bound through the count
/// of registrations it passes: no more than the list holds.
fn recover_more_registrations_than_the_list_holds() void {
    init_with_a_closed_queue();
    scenario.reached_violation();
    _ = kqueue.tick_module.recover_module.recover(&loop, 1, error.Unexpected) catch {};
}

/// Only a list with a change in it is sent again with receipts.
fn apply_an_empty_list_with_receipts() void {
    init_with_a_closed_queue();
    scenario.reached_violation();
    kqueue.submit_module.apply_with_receipts(&loop) catch {};
}

const scenarios = [_]scenario.Scenario{
    .{ .name = "loop: end a loop that a watch reads", .run = end_a_loop_that_a_watch_reads },
    .{ .name = "buffers: release a group in use", .run = release_a_group_in_use },
    .{ .name = "buffers: release a group never provided", .run = release_a_group_never_provided },
    .{ .name = "buffers: provide a group never reserved", .run = provide_a_group_never_reserved },
    .{
        .name = "loop: end a loop with an operation in flight",
        .run = end_a_loop_with_an_operation_in_flight,
    },
    .{ .name = "loop: post to the loop itself", .run = post_to_the_loop_itself },
    .{
        .name = "loop: submit with more handles than operations",
        .run = submit_more_handles_than_operations,
    },
    .{
        .name = "loop: ask an ended loop for its wait descriptor",
        .run = ask_an_ended_loop_for_its_wait_descriptor,
    },
    .{
        .name = "offload: answer as a worker the loop has no ring for",
        .run = answer_as_a_worker_the_loop_has_no_ring_for,
    },
    .{ .name = "offload: push a result into a full ring", .run = push_a_result_into_a_full_ring },
    .{
        .name = "offload: choose the offload policy without an offload",
        .run = choose_the_offload_policy_without_an_offload,
    },
    .{ .name = "offload: give an offload no workers", .run = give_an_offload_no_workers },
    .{
        .name = "offload: give an offload more workers than the limit",
        .run = give_an_offload_more_workers_than_the_limit,
    },
    .{
        .name = "offload: name an offload under another policy",
        .run = name_an_offload_under_another_policy,
    },
    .{ .name = "remote: claim one id with two remotes", .run = claim_one_id_with_two_remotes },
    .{ .name = "remote: claim a loop's id with a remote", .run = claim_a_loops_id_with_a_remote },
    .{ .name = "remote: post from a remote to itself", .run = post_from_a_remote_to_itself },
    .{ .name = "remote: post a tag above the limit", .run = post_a_tag_above_the_limit },
    .{
        .name = "buffers: provide a group that is not aligned",
        .run = provide_a_group_that_is_not_aligned,
    },
    .{ .name = "tick: tick with no room for an event", .run = tick_with_no_space_for_an_event },
    .{
        .name = "tick: tick with more events than a batch",
        .run = tick_with_more_events_than_a_batch,
    },
    .{ .name = "tick: tick with a wait above the limit", .run = tick_with_a_wait_above_the_limit },
    .{ .name = "tick: arm a wait timer of 0 ns", .run = arm_a_wait_timer_of_nothing },
    .{
        .name = "tick: arm a wait timer above the wait limit",
        .run = arm_a_wait_timer_above_the_wait_limit,
    },
    .{
        .name = "tick: recover more registrations than the list holds",
        .run = recover_more_registrations_than_the_list_holds,
    },
    .{ .name = "tick: apply an empty list with receipts", .run = apply_an_empty_list_with_receipts },
    .{ .name = "buffers: provide one group id twice", .run = provide_one_group_id_twice },
    .{
        .name = "datagrams: provide groups of two shapes",
        .run = provide_datagram_groups_of_two_shapes,
    },
    .{ .name = "buffers: register the buffers twice", .run = register_buffers_twice },
    .{
        .name = "buffers: give back a buffer the group does not hold",
        .run = give_back_a_buffer_the_group_does_not_hold,
    },
} ++ owner.scenarios ++ wake.scenarios;

pub fn main(init: std.process.Init) !void {
    return scenario.main(init, &scenarios);
}

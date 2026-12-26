//! Every named limit of the `uring` module. A limit `core` also reads lives in `core`.
const std = @import("std");

/// Submission ring entries a loop may be initialised with: a power of two in [1, entries_max],
/// which is io_uring's own bound. The ring holds at least `entries_min` of them.
pub const entries_max: u16 = 32768;

/// Submission entries a `close` takes: the cancel of everything in flight for its descriptor, and the
/// close itself, hard-linked so the close runs whatever the cancel found (decision 5, rule 6).
pub const entries_per_close: u16 = 2;

/// The fewest submission ring entries a loop's ring holds, whatever its options ask for. The two
/// entries of a `close` go into the ring together, so on a ring of one entry a close waited for
/// ever, and so did each operation behind it (decision 11, amendment of 2026-12-23).
pub const entries_min: u16 = entries_per_close;

/// Times one `tick` re-enters the ring after a signal (EINTR) or a transient EAGAIN interrupts
/// `io_uring_enter`. The submission tail and every pending completion survive the interruption,
/// so re-entering is safe; past this bound `tick` fails with `SystemResources` (decision 6, kept
/// from stompy).
pub const enter_retries_max: u32 = 64;

/// Times an enter that waits for one completion enters again when the kernel returned with none
/// posted (decision 6, amendment of 2026-11-06). The likely cause, read from the kernel's source and
/// not traced, is that a fired timeout ends the wait before its completion is posted. In the stress
/// runs the next enter always posted it and returned at once. Past this bound the enter returns
/// with none ready, and the tick ends its wait early. An enter with a bound uses it too, and enters
/// again only while time is left before its deadline (amendment of 2026-11-07).
pub const empty_wakes_max: u32 = 8;

/// The most kernel worker threads of each kind, bounded and unbounded, the ring may start
/// (`IORING_REGISTER_IOWQ_MAX_WORKERS`). Version one is built to need them rarely, and the cap
/// keeps a hidden pool from growing without bound (decision 4, How cores talk).
pub const kernel_workers_max: u32 = 2;

/// The `user_data` of a completion the backend consumes itself and turns into no event: the
/// kernel's answer to a cancel request. Its generation half is 0, which no `Handle` has.
pub const user_data_cancel: u64 = 1;

/// The `user_data` of the cancel a `close` issues for every operation of its descriptor before
/// the close itself (decision 5, rule 6). Consumed like `user_data_cancel`.
pub const user_data_close_cancel: u64 = 2;

/// The `user_data` of a wake: the `IORING_OP_MSG_RING` a post sends a target that sleeps, which
/// carries no message (decision 4, amended 2026-09-25). The target's completion and the sender's
/// answer both carry it, and both reaps drop it, as they drop `user_data_cancel`.
pub const user_data_wake: u64 = 3;

/// The `user_data` of the poll a loop of a group keeps of its eventfd (decision 21, point 3). The
/// reap notes that it completed, so the next flush queues it again, and turns it into no event.
pub const user_data_group_wake: u64 = 4;

/// The `user_data` of the loop's wait timer: one `IORING_OP_TIMEOUT` that bounds a tick's wait, so
/// the enter that waits carries no timeout (decision 6, amended 2026-09-27). The reap turns its
/// completion into no event, and notes that the timer is no longer armed.
pub const user_data_wait_timer: u64 = 5;

/// The `user_data` of the entry that moves the wait timer earlier (`TIMEOUT_REMOVE` with
/// `IORING_TIMEOUT_UPDATE`). Its completion is consumed like `user_data_cancel`.
pub const user_data_wait_timer_update: u64 = 6;

/// The most times one tick arms its wait timer again after it fired, or moved, before the tick's
/// own deadline: kqueue's `wait_timer_rearms_max`, for the same reason. A tick that uses them all
/// hands over no event.
pub const wait_timer_rearms_max: u32 = 4;

/// Submission entries the ring a `Remote` creates holds: it submits only wakes, one at a time, in
/// an enter of its own, so one is enough, and the kernel's completion ring of two holds the answers
/// the next wake drops before it is submitted.
pub const remote_entries: u16 = 1;

/// The most passes `Loop.deinit` makes to send the wakes its posts noted and no tick sent
/// (decision 4, amended 2026-11-06). Each pass fills the submission ring with wakes and enters it
/// once. A loop notes at most one wake per loop of the registry, and a pass whose enter the kernel
/// takes sends at least one, so one pass per loop is enough. The extra pass is for entries an
/// earlier tick left in the ring. An enter that answers EBUSY takes no entry and sends none, so a
/// run of them can end the passes with wakes left. A wake left after the last pass is dropped, as
/// a `Remote` drops a wake the kernel refuses, and `Loop.dropped_wakes` counts it.
pub const deinit_wake_passes_max: u32 = @import("core").constants.loops_max + 1;

/// The largest errno Linux returns, `core`'s, as the signed result a completion carries. A
/// completion's result in [-errno_max, -1] is an operation that failed.
pub const errno_max: i32 = @import("core").constants.errno_max;

/// The completions of one reap that name no operation and take an event place. A completion that
/// names no operation, such as the group wake or the wait timer, writes no event and takes no
/// place, so the kernel's reserve of a tick adds none (W3, ruled 2026-11-07).
pub const own_entries_max: u32 = 0;

/// The most places one kernel answer takes in a tick, which caps the kernel's reserve of W3. The
/// reap has no array of its own and writes into the tick's events, so it is the most events of a
/// tick.
pub const kernel_events_max: u32 = @import("core").constants.batch_max;

comptime {
    const assert = std.debug.assert;
    assert(std.math.isPowerOfTwo(entries_max));
    assert(std.math.isPowerOfTwo(entries_min));
    assert(entries_min >= entries_per_close);
    assert(entries_min <= entries_max);
    assert(own_entries_max <= @import("core").constants.kernel_own_max);
    assert(remote_entries >= 1);
    assert(remote_entries <= entries_max);
    assert(std.math.isPowerOfTwo(remote_entries));
    assert(enter_retries_max >= 1);
    assert(empty_wakes_max >= 1);
    assert(kernel_workers_max >= 1);
    assert(user_data_cancel >> 32 == 0);
    assert(user_data_close_cancel >> 32 == 0);
    assert(user_data_cancel != user_data_close_cancel);
    assert(user_data_wake >> 32 == 0);
    assert(user_data_wake != user_data_cancel and user_data_wake != user_data_close_cancel);
    assert(user_data_group_wake >> 32 == 0);
    assert(user_data_group_wake != user_data_wake);
    assert(user_data_group_wake != user_data_cancel);
    assert(user_data_group_wake != user_data_close_cancel);
    assert(user_data_wait_timer >> 32 == 0);
    assert(user_data_wait_timer_update >> 32 == 0);
    assert(user_data_wait_timer > user_data_group_wake);
    assert(user_data_wait_timer_update > user_data_wait_timer);
    assert(wait_timer_rearms_max >= 1);
}

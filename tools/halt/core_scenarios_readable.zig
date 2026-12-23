//! Halt scenarios for `readable` and `transmit` (decision 36). Each kind names a descriptor, and
//! `Operation.assert_valid` halts on a negative one, as it does for every kind. The readiness
//! backends' attempt at a `readable`, `core.attempt.readable`, takes its slot as a parameter, so a
//! scenario reaches its two checks too. Split from `core_scenarios.zig` for the 500-line limit.
const std = @import("std");
const core = @import("core");
const scenario = @import("scenario.zig");
const unix = @import("core_scenarios_unix.zig");

fn wait_on_a_negative_descriptor() void {
    const operation = core.Operation.readable(1, -1);
    scenario.reached_violation();
    operation.assert_valid();
}

fn transmit_on_a_negative_socket() void {
    const operation = core.Operation.transmit(1, -1);
    scenario.reached_violation();
    operation.assert_valid();
}

/// A backend that sent another kind to the attempt of a `readable` would wait where it should
/// transfer.
fn attempt_a_readable_on_a_slot_of_another_kind() void {
    var slot = std.mem.zeroes(core.Slot);
    slot.tag = .receive;
    scenario.reached_violation();
    _ = core.attempt.readable(&slot);
}

/// A `readable`'s attempts count to 1 and no further. A slot that counts 2 was counted by another
/// path, which reads `Slot.retries` with a meaning of its own, as io_uring's requeue does.
fn attempt_a_readable_whose_slot_counts_two_retries() void {
    var slot = std.mem.zeroes(core.Slot);
    slot.tag = .readable;
    slot.retries = 2;
    scenario.reached_violation();
    _ = core.attempt.readable(&slot);
}

pub const scenarios = [_]scenario.Scenario{
    .{ .name = "operation: wait on a negative descriptor", .run = wait_on_a_negative_descriptor },
    .{ .name = "operation: transmit on a negative socket", .run = transmit_on_a_negative_socket },
    .{
        .name = "attempt: try a readable on a slot of another kind",
        .run = attempt_a_readable_on_a_slot_of_another_kind,
    },
    .{
        .name = "attempt: try a readable whose slot counts two retries",
        .run = attempt_a_readable_whose_slot_counts_two_retries,
    },
} ++ unix.scenarios;

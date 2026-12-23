//! Halt scenarios for a connect to a Unix socket (decision 37): the operation names a socket, and
//! its address holds a path that `UnixAddress.init` made. Split from `core_scenarios.zig` for the
//! 500-line limit.
const std = @import("std");
const core = @import("core");
const scenario = @import("scenario.zig");

const UnixAddress = core.UnixAddress;

fn connect_a_negative_unix_socket() void {
    const address = UnixAddress.init("/run/server.sock") catch return;
    const operation = core.Operation.connect_unix(1, -1, &address);
    scenario.reached_violation();
    operation.assert_valid();
}

/// An address that `init` did not make. Linux gives an empty path another meaning.
fn read_the_path_of_an_empty_address() void {
    const address: UnixAddress = .{ .bytes = @splat(0), .len = 0 };
    scenario.reached_violation();
    _ = address.path();
}

/// A slot of another kind holds a buffer's address where a `connect_unix` holds its path's.
fn read_the_unix_address_of_another_kind() void {
    var slot = std.mem.zeroes(core.Slot);
    slot.tag = .send;
    slot.buffer = @alignOf(UnixAddress);
    scenario.reached_violation();
    _ = slot.unix_address();
}

pub const scenarios = [_]scenario.Scenario{
    .{ .name = "operation: connect a negative Unix socket", .run = connect_a_negative_unix_socket },
    .{ .name = "unix_address: read an empty path", .run = read_the_path_of_an_empty_address },
    .{
        .name = "slot: read the Unix address of another kind",
        .run = read_the_unix_address_of_another_kind,
    },
};

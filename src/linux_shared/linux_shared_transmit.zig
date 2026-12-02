//! What both Linux backends need for a `transmit` (decision 36): the flags of its send of no bytes,
//! and a byte whose address the send names.
const std = @import("std");
const linux = std.os.linux;

/// `MSG_DONTWAIT`: the kernel answers EAGAIN when it stops before the TX ring is empty, and
/// io_uring then hands the EAGAIN over instead of waiting for the socket and sending again
/// (decision 36, ruling 5). An AF_XDP socket refuses a send without it. `MSG_NOSIGNAL`: a stream
/// socket whose peer closed raises no SIGPIPE, as for a `send`.
pub const flags: u32 = linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL;

/// The address a send of no bytes names. The kernel reads none of it, but it checks that the
/// address is one the process maps: a send that named another answered EFAULT in
/// `tools/xdp_probe.zig`, though its length was 0.
pub const byte: [1]u8 = .{0};

const testing = std.testing;

test "a transmit does not wait, and raises no SIGPIPE" {
    try testing.expect(flags & linux.MSG.DONTWAIT != 0);
    try testing.expect(flags & linux.MSG.NOSIGNAL != 0);
}

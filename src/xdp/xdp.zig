//! The `xdp` module: AF_XDP for datagrams on Linux (decision 36). A program names it as `rotor.xdp`,
//! which names `Device`, `Queue`, `Frame`, the headers and the constants. The other declarations
//! here serve the module's own files, its tests and the halt scenarios: they are not API.
//!
//! A `Device` loads rotor's XDP program on a network device for a set of UDP ports. Each `Queue`
//! is one AF_XDP socket on one of the device's receive queues, which one loop owns. A loop waits on
//! it with `readable` and starts its TX ring with `transmit`, the two kinds of decision 36's step 1.
//! `read` and `write` turn a frame into a datagram and back.
pub const constants = @import("constants.zig");

const device = @import("xdp_device.zig");
const queue = @import("xdp_queue.zig");
pub const headers = @import("xdp_headers.zig");
pub const headers_write = @import("xdp_headers_write.zig");
pub const checksum = @import("xdp_checksum.zig");
pub const frames = @import("xdp_frames.zig");
pub const program = @import("xdp_program.zig");
pub const bpf = @import("xdp_bpf.zig");
pub const ring = @import("xdp_ring.zig");

pub const Device = device.Device;
pub const Queue = queue.Queue;
pub const Statistics = queue.Statistics;
pub const Frame = frames.Frame;
pub const Datagram = headers.Datagram;
pub const Refusal = headers.Refusal;
pub const Read = headers.Read;
pub const read = headers.read;
pub const Path = headers_write.Path;
pub const write = headers_write.write;
pub const payload_offset = headers_write.payload_offset;
pub const payload_len_max = headers_write.payload_len_max;

const std = @import("std");

test "every call of the types a program holds compiles" {
    // Zig analyses a function only when something names it, and no test can run these without
    // a device and root. `tools/xdp_check.zig` runs them.
    std.testing.refAllDecls(Device);
    std.testing.refAllDecls(Queue);
    std.testing.refAllDecls(Path);
    std.testing.refAllDecls(Datagram);
}

test {
    _ = constants;
    _ = device;
    _ = queue;
    _ = headers;
    _ = headers_write;
    _ = checksum;
    _ = frames;
    _ = program;
    _ = bpf;
    _ = ring;
    _ = @import("xdp_queue_open.zig");
}

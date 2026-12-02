//! Every named limit of the `xdp` module (decision 36). A limit `core` also reads lives in `core`.
const std = @import("std");

/// Bytes of one frame of a UMEM: the chunk size of `XDP_UMEM_REG`. 2,048 holds an Ethernet frame
/// of MTU 1,500 with the 256 bytes the kernel keeps in front of a received frame, and it is the
/// smallest chunk the kernel takes. A power of two, so a frame's base is its address with the low
/// bits cleared.
pub const frame_bytes: u32 = 2048;

/// Bytes the kernel keeps in front of a frame it receives by copy: `XDP_PACKET_HEADROOM`. A
/// received frame starts this far into its chunk (`tools/xdp_probe.zig`, answer 5).
pub const kernel_headroom_bytes: u32 = 256;

/// Frames a `Queue` may hold, the fewest and the most. The fewest fills one ring of the fewest
/// entries twice. The most keeps a frame's index in a `u16`, and its UMEM at 8 MiB.
pub const frames_min: u32 = 8;
pub const frames_max: u32 = 4096;

/// Entries of each of a `Queue`'s four rings, the fewest and the most. The kernel takes a power of
/// two, and the fill ring is never offered more frames than it has entries.
pub const ring_entries_min: u32 = 4;
pub const ring_entries_max: u32 = 2048;

/// UDP ports one `Device` redirects: the entries of its map of ports. A server listens on one or
/// two, so eight is room to spare, and the map's memory in the kernel stays small.
pub const ports_max: u32 = 8;

/// Receive queues one `Device` can give a socket: the entries of its XSKMAP. A queue at or past it
/// keeps its frames in the kernel's stack.
pub const queues_max: u32 = 64;

/// The hop limit of each datagram a `Queue` writes: the IPv4 TTL and the IPv6 hop limit. 64 is
/// the default Linux gives a socket's datagrams (recalled).
pub const hop_limit: u8 = 64;

/// The alignment of the memory a `Queue` takes: `XDP_UMEM_REG` refuses a UMEM that does not start
/// on a page. A page is 4, 16 or 64 KiB depending on how the kernel was built, so rotor asks for
/// the largest and is right on all three, as `core.constants.buffer_ring_alignment` does.
pub const memory_alignment: u29 = 64 * 1024;

/// The alignment `mmap` gives a ring: a page, which is at least 4 KiB on every kernel.
pub const page_bytes_min: u29 = 4 * 1024;

/// Frames of a `Queue` for each entry of a ring: the fill ring takes half the frames at most, and
/// the other half stays for sending.
pub const frames_per_ring_entry: u32 = 2;

/// Bytes of an Ethernet hardware address.
pub const hardware_address_bytes: u32 = 6;

comptime {
    std.debug.assert(std.math.isPowerOfTwo(frame_bytes));
    std.debug.assert(kernel_headroom_bytes < frame_bytes);
    std.debug.assert(std.math.isPowerOfTwo(frames_min) and std.math.isPowerOfTwo(frames_max));
    std.debug.assert(frames_max - 1 <= std.math.maxInt(u16));
    std.debug.assert(std.math.isPowerOfTwo(ring_entries_min));
    std.debug.assert(std.math.isPowerOfTwo(ring_entries_max));
    std.debug.assert(frames_min >= frames_per_ring_entry * ring_entries_min);
    std.debug.assert(frames_max * frame_bytes % memory_alignment == 0);
}

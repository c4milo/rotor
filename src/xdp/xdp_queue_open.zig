//! The kernel's part of `Queue.init`: the AF_XDP socket, the UMEM it registers, its four rings and
//! the bind to one receive queue (decision 36). Split from `xdp_queue.zig` for the 500-line limit.
//! `tools/xdp_probe.zig` made each of these calls first, and its answers are the record's.
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const core = @import("core");
const constants = @import("constants.zig");
const ring_module = @import("xdp_ring.zig");

const Ring = ring_module.Ring;
const Mapping = ring_module.Mapping;

/// How the socket moves frames, which the caller names (decision 36, ruling 3): `zero_copy` where
/// the driver writes into the UMEM and sends from it, `copy` on every device.
pub const Mode = enum { zero_copy, copy };

/// What `Queue.init` comes to.
///
/// - `PermissionDenied`: the process lacks `CAP_NET_RAW` for the socket, or `CAP_BPF` and
///   `CAP_NET_ADMIN` for the XSKMAP.
/// - `Unsupported`: the kernel has no AF_XDP, or the device has no zero-copy driver.
/// - `QueueBusy`: another socket holds the queue. The kernel frees a closed socket's hold some time
///   after the close, so a queue bound again at once may answer this for a while
///   (`tools/xdp_probe.zig`, question 7).
/// - `QueueNotFound`: the device has no receive queue of that index.
/// - `DeviceNotFound`: the device is gone.
/// - `SystemResources`: the kernel had no memory, or the process's locked memory is used up.
pub const InitError = error{
    PermissionDenied,
    Unsupported,
    QueueBusy,
    QueueNotFound,
    DeviceNotFound,
    SystemResources,
    Unexpected,
};

/// `struct xdp_umem_reg` as Linux 6.8 declares it. std's lacks `tx_metadata_len`, and without it
/// the kernel would read the struct's padding as that field.
const UmemRegistration = extern struct {
    address: u64,
    len: u64,
    chunk_size: u32,
    headroom: u32,
    flags: u32,
    tx_metadata_len: u32,
};

/// The four rings of a socket and the mappings that hold them.
pub const Rings = struct {
    fill: Ring(u64),
    completion: Ring(u64),
    receive: Ring(linux.xdp_desc),
    transmit: Ring(linux.xdp_desc),
    mappings: [ring_count]Mapping,

    const ring_count = 4;
    const fill_mapping = 0;
    const completion_mapping = 1;
    const receive_mapping = 2;
    const transmit_mapping = 3;

    pub fn unmap(rings: *Rings) void {
        for (&rings.mappings) |*mapping| mapping.unmap();
        rings.* = undefined;
    }
};

fn failed(errno: linux.E) InitError {
    return switch (errno) {
        .PERM, .ACCES => error.PermissionDenied,
        .AFNOSUPPORT, .OPNOTSUPP => error.Unsupported,
        .NOMEM, .NOBUFS => error.SystemResources,
        .NODEV => error.DeviceNotFound,
        else => error.Unexpected,
    };
}

/// Opens an AF_XDP socket.
pub fn open_socket() InitError!core.Descriptor {
    const result = linux.socket(linux.AF.XDP, linux.SOCK.RAW | linux.SOCK.CLOEXEC, 0);
    const errno = linux.errno(result);
    if (errno != .SUCCESS) return failed(errno);
    return @intCast(result);
}

pub fn close(socket: core.Descriptor) void {
    assert(socket >= 0);
    const result = linux.close(socket);
    assert(linux.errno(result) == .SUCCESS);
}

fn set_option(socket: core.Descriptor, option: u32, value: []const u8) InitError!void {
    const result = linux.setsockopt(socket, linux.SOL.XDP, option, value.ptr, @intCast(value.len));
    const errno = linux.errno(result);
    if (errno != .SUCCESS) return failed(errno);
}

/// Registers `umem` as the socket's UMEM, in chunks of `constants.frame_bytes`, and sizes its four
/// rings. The kernel needs all four before a bind that receives and sends.
pub fn register(socket: core.Descriptor, umem: []u8, ring_entries: u32) InitError!void {
    assert(std.mem.isAligned(@intFromPtr(umem.ptr), constants.memory_alignment));
    assert(std.math.isPowerOfTwo(ring_entries));
    const registration: UmemRegistration = .{
        .address = @intFromPtr(umem.ptr),
        .len = umem.len,
        .chunk_size = constants.frame_bytes,
        .headroom = 0,
        .flags = 0,
        .tx_metadata_len = 0,
    };
    try set_option(socket, linux.XDP.UMEM_REG, std.mem.asBytes(&registration));
    const options = [_]u32{
        linux.XDP.UMEM_FILL_RING,
        linux.XDP.UMEM_COMPLETION_RING,
        linux.XDP.RX_RING,
        linux.XDP.TX_RING,
    };
    for (options) |option| try set_option(socket, option, std.mem.asBytes(&ring_entries));
}

/// Maps the four rings of `socket`, each of `ring_entries` entries.
pub fn map_rings(socket: core.Descriptor, ring_entries: u32, rings: *Rings) InitError!void {
    var offsets = std.mem.zeroes(linux.xdp_mmap_offsets);
    var len: linux.socklen_t = @sizeOf(linux.xdp_mmap_offsets);
    const result = linux.getsockopt(socket, linux.SOL.XDP, linux.XDP.MMAP_OFFSETS, std.mem.asBytes(&offsets), &len);
    const errno = linux.errno(result);
    if (errno != .SUCCESS) return failed(errno);
    // A kernel older than 5.4 answers without the `flags` offsets, which the rings read.
    if (len != @sizeOf(linux.xdp_mmap_offsets)) return error.Unsupported;
    const XDP = linux.XDP;
    const Descriptor = linux.xdp_desc;
    const fill = &rings.mappings[Rings.fill_mapping];
    rings.fill = try ring_module.map(u64, socket, offsets.fr, XDP.UMEM_PGOFF_FILL_RING, ring_entries, fill);
    errdefer fill.unmap();
    const completion = &rings.mappings[Rings.completion_mapping];
    rings.completion = try ring_module.map(u64, socket, offsets.cr, XDP.UMEM_PGOFF_COMPLETION_RING, ring_entries, completion);
    errdefer completion.unmap();
    const receive = &rings.mappings[Rings.receive_mapping];
    rings.receive = try ring_module.map(Descriptor, socket, offsets.rx, XDP.PGOFF_RX_RING, ring_entries, receive);
    errdefer receive.unmap();
    const transmit = &rings.mappings[Rings.transmit_mapping];
    rings.transmit = try ring_module.map(Descriptor, socket, offsets.tx, XDP.PGOFF_TX_RING, ring_entries, transmit);
}

/// Binds `socket` to receive queue `queue_id` of the device `ifindex`, in `mode`. Each mode asks
/// the kernel to say through the rings' flags when it needs a system call to go on.
pub fn bind(socket: core.Descriptor, ifindex: u32, queue_id: u32, mode: Mode) InitError!void {
    assert(ifindex >= 1);
    const mode_flag: u16 = switch (mode) {
        .zero_copy => linux.XDP.ZEROCOPY,
        .copy => linux.XDP.COPY,
    };
    const address: linux.sockaddr.xdp = .{
        .flags = mode_flag | linux.XDP.USE_NEED_WAKEUP,
        .ifindex = ifindex,
        .queue_id = queue_id,
        .shared_umem_fd = 0,
    };
    const result = linux.bind(socket, @ptrCast(&address), @sizeOf(linux.sockaddr.xdp));
    return switch (linux.errno(result)) {
        .SUCCESS => {},
        .BUSY => error.QueueBusy,
        // The kernel answers EINVAL for a queue the device does not have.
        .INVAL => error.QueueNotFound,
        else => |errno| failed(errno),
    };
}

const testing = std.testing;

test "the registration is the 32 bytes Linux 6.8 reads, with tx_metadata_len last" {
    try testing.expectEqual(32, @sizeOf(UmemRegistration));
    try testing.expectEqual(24, @offsetOf(UmemRegistration, "flags"));
    try testing.expectEqual(28, @offsetOf(UmemRegistration, "tx_metadata_len"));
}

test "a refusal of the kernel maps to the error a caller can act on" {
    try testing.expectEqual(error.PermissionDenied, failed(.PERM));
    try testing.expectEqual(error.Unsupported, failed(.OPNOTSUPP));
    try testing.expectEqual(error.Unsupported, failed(.AFNOSUPPORT));
    try testing.expectEqual(error.SystemResources, failed(.NOBUFS));
    try testing.expectEqual(error.DeviceNotFound, failed(.NODEV));
    try testing.expectEqual(error.Unexpected, failed(.BADF));
}

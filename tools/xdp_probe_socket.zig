//! The AF_XDP socket of tools/xdp_probe.zig: a UMEM in memory the caller owns, its four rings, and
//! the bind to one queue of a device.
//!
//! The UMEM is the frames the kernel and the program share. The program hands the kernel empty
//! frames on the fill ring, the kernel writes each received frame into one and names it on the
//! RX ring, the program names frames to send on the TX ring, and the kernel gives each sent frame
//! back on the completion ring. Each ring is a single-producer, single-consumer queue the kernel
//! maps into the process, as io_uring's rings are.
const std = @import("std");
const linux = std.os.linux;
const assert = std.debug.assert;

/// Bytes of one frame. 2048 holds an Ethernet frame of MTU 1500 with room to spare, and it is
/// the smallest chunk size `XDP_UMEM_REG` takes.
pub const frame_bytes = 2048;

/// Frames of the UMEM: half for the fill ring and half for sending.
pub const frame_count = 128;

/// Entries of each of the four rings. A power of two, as the kernel requires.
pub const ring_entries = 64;

/// The alignment `XDP_UMEM_REG` requires of the UMEM: a page, at the largest page size a kernel
/// of this architecture may run with.
const umem_alignment = std.heap.page_size_max;

/// The memory a UMEM takes. The caller owns it and keeps it for the socket's life.
pub const Umem = struct {
    bytes: [frame_bytes * frame_count]u8 align(umem_alignment),
};

/// `struct xdp_umem_reg` as Linux 6.8 declares it. std's lacks `tx_metadata_len`.
const UmemRegistration = extern struct {
    address: u64,
    len: u64,
    chunk_size: u32,
    headroom: u32,
    flags: u32,
    tx_metadata_len: u32,
};

/// The flag a ring's `flags` word holds when the kernel waits for a system call to go on
/// (`XDP_RING_NEED_WAKEUP`, uapi linux/if_xdp.h).
pub const need_wakeup: u32 = 1 << 0;

/// Why a call failed: its name and the errno, for the report.
pub const Refusal = struct {
    call: []const u8 = "",
    errno: linux.E = .SUCCESS,
};

fn refuse(refusal: *Refusal, call: []const u8, errno: linux.E) error{Refused} {
    refusal.* = .{ .call = call, .errno = errno };
    return error.Refused;
}

fn check(refusal: *Refusal, call: []const u8, result: usize) error{Refused}!usize {
    const errno = linux.errno(result);
    if (errno != .SUCCESS) return refuse(refusal, call, errno);
    return result;
}

/// One ring as the kernel maps it. `Entry` is a frame's address for the fill and completion
/// rings, and a descriptor for the RX and TX rings.
pub fn Ring(comptime Entry: type) type {
    return struct {
        const RingType = @This();

        producer: *u32,
        consumer: *u32,
        flags: *u32,
        entries: [*]Entry,
        mapped: []align(std.heap.page_size_min) u8,

        fn map(
            fd: linux.fd_t,
            offsets: linux.xdp_ring_offset,
            page_offset: u64,
            refusal: *Refusal,
        ) error{Refused}!RingType {
            const len: usize = @intCast(offsets.desc + ring_entries * @sizeOf(Entry));
            const protection: linux.PROT = .{ .READ = true, .WRITE = true };
            const flags: linux.MAP = .{ .TYPE = .SHARED, .POPULATE = true };
            const address = try check(refusal, "mmap", linux.mmap(
                null,
                len,
                protection,
                flags,
                fd,
                @intCast(page_offset),
            ));
            const base: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(address);
            return .{
                .producer = @ptrCast(@alignCast(base + offsets.producer)),
                .consumer = @ptrCast(@alignCast(base + offsets.consumer)),
                .flags = @ptrCast(@alignCast(base + offsets.flags)),
                .entries = @ptrCast(@alignCast(base + offsets.desc)),
                .mapped = base[0..len],
            };
        }

        fn unmap(ring: *RingType) void {
            const result = linux.munmap(ring.mapped.ptr, ring.mapped.len);
            assert(linux.errno(result) == .SUCCESS);
        }

        /// The entries the consumer may read now.
        pub fn ready(ring: *const RingType) u32 {
            const producer = @atomicLoad(u32, ring.producer, .acquire);
            return producer -% ring.consumer.*;
        }

        /// The entry `index` places past the consumer.
        pub fn peek(ring: *const RingType, index: u32) Entry {
            return ring.entries[(ring.consumer.* +% index) & (ring_entries - 1)];
        }

        /// Gives `count` read entries back to the producer.
        pub fn release(ring: *RingType, count: u32) void {
            assert(count <= ring.ready());
            @atomicStore(u32, ring.consumer, ring.consumer.* +% count, .release);
        }

        /// The entries the producer may write now.
        pub fn free(ring: *const RingType) u32 {
            const consumer = @atomicLoad(u32, ring.consumer, .acquire);
            return ring_entries - (ring.producer.* -% consumer);
        }

        /// Writes `entry` at `index` places past the producer. `publish` makes it visible.
        pub fn put(ring: *RingType, index: u32, entry: Entry) void {
            assert(index < ring.free());
            ring.entries[(ring.producer.* +% index) & (ring_entries - 1)] = entry;
        }

        /// Makes `count` written entries visible to the consumer.
        pub fn publish(ring: *RingType, count: u32) void {
            assert(count <= ring.free());
            @atomicStore(u32, ring.producer, ring.producer.* +% count, .release);
        }

        /// Whether the kernel asks for a system call before it goes on.
        pub fn wants_wakeup(ring: *const RingType) bool {
            return @atomicLoad(u32, ring.flags, .acquire) & need_wakeup != 0;
        }
    };
}

/// An AF_XDP socket bound to one queue, with its UMEM and its four rings.
pub const Socket = struct {
    fd: linux.fd_t,
    umem: *Umem,
    fill: Ring(u64),
    completion: Ring(u64),
    receive: Ring(linux.xdp_desc),
    transmit: Ring(linux.xdp_desc),

    /// Opens a socket over `umem`, maps its rings and binds it to `queue` of the device
    /// `ifindex` with the `XDP_*` flags `bind_flags`.
    pub fn open(
        umem: *Umem,
        ifindex: u32,
        queue: u32,
        bind_flags: u16,
        refusal: *Refusal,
    ) error{Refused}!Socket {
        const socket_type = linux.SOCK.RAW | linux.SOCK.CLOEXEC;
        const created = try check(refusal, "socket", linux.socket(linux.AF.XDP, socket_type, 0));
        const fd: linux.fd_t = @intCast(created);
        errdefer _ = linux.close(fd);
        try register(fd, umem, refusal);
        const offsets = try ring_offsets(fd, refusal);
        var socket: Socket = undefined;
        socket.fd = fd;
        socket.umem = umem;
        const XDP = linux.XDP;
        const Descriptors = Ring(linux.xdp_desc);
        socket.fill = try Ring(u64).map(fd, offsets.fr, XDP.UMEM_PGOFF_FILL_RING, refusal);
        errdefer socket.fill.unmap();
        const completion_offset = XDP.UMEM_PGOFF_COMPLETION_RING;
        socket.completion = try Ring(u64).map(fd, offsets.cr, completion_offset, refusal);
        errdefer socket.completion.unmap();
        socket.receive = try Descriptors.map(fd, offsets.rx, XDP.PGOFF_RX_RING, refusal);
        errdefer socket.receive.unmap();
        socket.transmit = try Descriptors.map(fd, offsets.tx, XDP.PGOFF_TX_RING, refusal);
        errdefer socket.transmit.unmap();
        const address: linux.sockaddr.xdp = .{
            .flags = bind_flags,
            .ifindex = ifindex,
            .queue_id = queue,
            .shared_umem_fd = 0,
        };
        const address_len = @sizeOf(linux.sockaddr.xdp);
        _ = try check(refusal, "bind", linux.bind(fd, @ptrCast(&address), address_len));
        return socket;
    }

    pub fn close(socket: *Socket) void {
        socket.transmit.unmap();
        socket.receive.unmap();
        socket.completion.unmap();
        socket.fill.unmap();
        const result = linux.close(socket.fd);
        assert(linux.errno(result) == .SUCCESS);
        socket.* = undefined;
    }

    /// The bytes of the frame at the UMEM offset `address`.
    pub fn frame(socket: *Socket, address: u64, len: u32) []u8 {
        assert(address + len <= socket.umem.bytes.len);
        const start: usize = @intCast(address);
        return socket.umem.bytes[start..][0..len];
    }

    /// The kernel's counts of what it dropped and refused on this socket.
    pub fn statistics(socket: *Socket, refusal: *Refusal) error{Refused}!linux.xdp_statistics {
        var counts = std.mem.zeroes(linux.xdp_statistics);
        var len: linux.socklen_t = @sizeOf(linux.xdp_statistics);
        _ = try check(refusal, "getsockopt", linux.getsockopt(
            socket.fd,
            linux.SOL.XDP,
            linux.XDP.STATISTICS,
            @ptrCast(&counts),
            &len,
        ));
        return counts;
    }
};

/// Registers the UMEM, then sizes the four rings. The kernel needs all four before a bind that
/// receives and sends.
fn register(fd: linux.fd_t, umem: *Umem, refusal: *Refusal) error{Refused}!void {
    const registration: UmemRegistration = .{
        .address = @intFromPtr(&umem.bytes),
        .len = umem.bytes.len,
        .chunk_size = frame_bytes,
        .headroom = 0,
        .flags = 0,
        .tx_metadata_len = 0,
    };
    _ = try check(refusal, "XDP_UMEM_REG", linux.setsockopt(
        fd,
        linux.SOL.XDP,
        linux.XDP.UMEM_REG,
        @ptrCast(&registration),
        @sizeOf(UmemRegistration),
    ));
    const rings = [_]struct { name: []const u8, option: u32 }{
        .{ .name = "XDP_UMEM_FILL_RING", .option = linux.XDP.UMEM_FILL_RING },
        .{ .name = "XDP_UMEM_COMPLETION_RING", .option = linux.XDP.UMEM_COMPLETION_RING },
        .{ .name = "XDP_RX_RING", .option = linux.XDP.RX_RING },
        .{ .name = "XDP_TX_RING", .option = linux.XDP.TX_RING },
    };
    const entries: u32 = ring_entries;
    for (rings) |ring| {
        _ = try check(refusal, ring.name, linux.setsockopt(
            fd,
            linux.SOL.XDP,
            ring.option,
            @ptrCast(&entries),
            @sizeOf(u32),
        ));
    }
}

fn ring_offsets(fd: linux.fd_t, refusal: *Refusal) error{Refused}!linux.xdp_mmap_offsets {
    var offsets = std.mem.zeroes(linux.xdp_mmap_offsets);
    var len: linux.socklen_t = @sizeOf(linux.xdp_mmap_offsets);
    _ = try check(refusal, "XDP_MMAP_OFFSETS", linux.getsockopt(
        fd,
        linux.SOL.XDP,
        linux.XDP.MMAP_OFFSETS,
        @ptrCast(&offsets),
        &len,
    ));
    // A kernel older than 5.4 answers without the `flags` offsets, and the probe reads them.
    if (len != @sizeOf(linux.xdp_mmap_offsets)) return refuse(refusal, "XDP_MMAP_OFFSETS", .INVAL);
    return offsets;
}

const testing = std.testing;

test "the registration is the 32 bytes Linux 6.8 reads" {
    try testing.expectEqual(32, @sizeOf(UmemRegistration));
    try testing.expectEqual(24, @offsetOf(UmemRegistration, "flags"));
    // Without this field the struct still pads to 32 bytes, and the kernel reads the padding.
    try testing.expectEqual(28, @offsetOf(UmemRegistration, "tx_metadata_len"));
}

test "the UMEM is a whole number of frames, on a page" {
    try testing.expectEqual(0, @sizeOf(Umem) % frame_bytes);
    try testing.expect(@alignOf(Umem) >= std.heap.page_size_min);
}

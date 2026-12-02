//! One of an AF_XDP socket's four rings: a queue of one producer and one consumer, which the kernel
//! maps into the process as it maps io_uring's. Of the fill and TX rings the `Queue` is the
//! producer and the kernel the consumer. Of the RX and completion rings it is the other way round.
//!
//! Each side reads the other's index with an acquire load and writes its own with a release store,
//! so the entries a side wrote are in memory before the index that hands them over. A side reads
//! its own index with a plain load: it is the only one that writes it.
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const core = @import("core");
const constants = @import("constants.zig");

/// The flag a ring's `flags` word holds when the kernel waits for a system call to go on with the
/// ring: `XDP_RING_NEED_WAKEUP` (uapi linux/if_xdp.h). Copy mode sets it on the TX ring always
/// (`tools/xdp_probe.zig`, answer 8).
pub const need_wakeup: u32 = 1;

pub const MapError = error{ SystemResources, Unexpected };

/// A ring of `Entry`: a frame's address on the fill and completion rings, and a descriptor on the
/// RX and TX rings.
pub fn Ring(comptime Entry: type) type {
    return struct {
        const RingType = @This();

        producer: *u32,
        consumer: *u32,
        flags: *const u32,
        entries: [*]Entry,
        /// The entries less one: a power of two less one, so an index masked with it wraps.
        mask: u32,

        /// The ring over the memory its fields point at, which `map` or a test gives.
        pub fn over(
            producer: *u32,
            consumer: *u32,
            flags: *const u32,
            entries: []Entry,
        ) RingType {
            assert(std.math.isPowerOfTwo(entries.len));
            assert(entries.len <= constants.ring_entries_max);
            return .{
                .producer = producer,
                .consumer = consumer,
                .flags = flags,
                .entries = entries.ptr,
                .mask = @intCast(entries.len - 1),
            };
        }

        fn capacity(ring: *const RingType) u32 {
            return ring.mask + 1;
        }

        /// The entries the consumer may read now.
        pub fn ready(ring: *const RingType) u32 {
            const producer = @atomicLoad(u32, ring.producer, .acquire);
            const count = producer -% ring.consumer.*;
            assert(count <= ring.capacity());
            return count;
        }

        /// The entry `index` places past the consumer, which `ready` counted.
        pub fn peek(ring: *const RingType, index: u32) Entry {
            return ring.entries[(ring.consumer.* +% index) & ring.mask];
        }

        /// Gives `count` read entries back to the producer.
        pub fn release(ring: *RingType, count: u32) void {
            assert(count <= ring.ready());
            @atomicStore(u32, ring.consumer, ring.consumer.* +% count, .release);
        }

        /// The entries the producer may write now.
        pub fn free(ring: *const RingType) u32 {
            const consumer = @atomicLoad(u32, ring.consumer, .acquire);
            const used = ring.producer.* -% consumer;
            assert(used <= ring.capacity());
            return ring.capacity() - used;
        }

        /// Writes `entry` `index` places past the producer. `publish` hands it over.
        pub fn put(ring: *RingType, index: u32, entry: Entry) void {
            assert(index < ring.capacity());
            ring.entries[(ring.producer.* +% index) & ring.mask] = entry;
        }

        /// Hands `count` written entries to the consumer.
        pub fn publish(ring: *RingType, count: u32) void {
            assert(count <= ring.free());
            @atomicStore(u32, ring.producer, ring.producer.* +% count, .release);
        }

        /// Whether the kernel waits for a system call before it goes on with this ring.
        pub fn wants_wakeup(ring: *const RingType) bool {
            return @atomicLoad(u32, ring.flags, .acquire) & need_wakeup != 0;
        }
    };
}

/// A ring's memory as the kernel mapped it, which `unmap` gives back.
pub const Mapping = struct {
    bytes: []align(constants.page_bytes_min) u8,

    pub fn unmap(mapping: *Mapping) void {
        const result = linux.munmap(mapping.bytes.ptr, mapping.bytes.len);
        assert(linux.errno(result) == .SUCCESS);
        mapping.* = undefined;
    }
};

/// Maps the ring of `entries` entries of `Entry` that `offsets` describes, at `page_offset` of the
/// socket `socket`, and returns it with its mapping.
pub fn map(
    comptime Entry: type,
    socket: core.Descriptor,
    offsets: linux.xdp_ring_offset,
    page_offset: u64,
    entries: u32,
    mapping: *Mapping,
) MapError!Ring(Entry) {
    assert(socket >= 0);
    assert(std.math.isPowerOfTwo(entries));
    const len: usize = @intCast(offsets.desc + entries * @sizeOf(Entry));
    const result = linux.mmap(
        null,
        len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED, .POPULATE = true },
        socket,
        @intCast(page_offset),
    );
    switch (linux.errno(result)) {
        .SUCCESS => {},
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
    const base: [*]align(constants.page_bytes_min) u8 = @ptrFromInt(result);
    mapping.* = .{ .bytes = base[0..len] };
    const entry_pointer: [*]Entry = @ptrCast(@alignCast(base + offsets.desc));
    return Ring(Entry).over(
        @ptrCast(@alignCast(base + offsets.producer)),
        @ptrCast(@alignCast(base + offsets.consumer)),
        @ptrCast(@alignCast(base + offsets.flags)),
        entry_pointer[0..entries],
    );
}

const testing = std.testing;

/// The entries of the ring the tests build.
const fixture_entries = 8;

/// A ring of eight frame addresses over plain variables, whose other side a test plays by hand.
const Fixture = struct {
    producer: u32 = 0,
    consumer: u32 = 0,
    flags: u32 = 0,
    entries: [fixture_entries]u64 = @splat(0),

    fn ring(fixture: *Fixture) Ring(u64) {
        return Ring(u64).over(&fixture.producer, &fixture.consumer, &fixture.flags, &fixture.entries);
    }
};

test "a producer writes, publishes, and the consumer reads what was published" {
    var fixture: Fixture = .{};
    var ring = fixture.ring();
    try testing.expectEqual(@as(u32, 8), ring.free());
    ring.put(0, 100);
    ring.put(1, 200);
    // Written and not yet published: the consumer sees nothing.
    try testing.expectEqual(@as(u32, 0), ring.ready());
    ring.publish(2);
    try testing.expectEqual(@as(u32, 2), ring.ready());
    try testing.expectEqual(@as(u32, 6), ring.free());
    try testing.expectEqual(@as(u64, 100), ring.peek(0));
    try testing.expectEqual(@as(u64, 200), ring.peek(1));
    ring.release(1);
    try testing.expectEqual(@as(u32, 1), ring.ready());
    try testing.expectEqual(@as(u64, 200), ring.peek(0));
    try testing.expectEqual(@as(u32, 7), ring.free());
}

test "the indexes wrap past the entries and past the 32-bit counter" {
    var fixture: Fixture = .{ .producer = std.math.maxInt(u32) - 2, .consumer = std.math.maxInt(u32) - 2 };
    var ring = fixture.ring();
    for (0..6) |index| ring.put(@intCast(index), index);
    ring.publish(6);
    try testing.expectEqual(@as(u32, 6), ring.ready());
    for (0..6) |index| try testing.expectEqual(@as(u64, index), ring.peek(@intCast(index)));
    ring.release(6);
    try testing.expectEqual(@as(u32, 0), ring.ready());
    try testing.expectEqual(@as(u32, 8), ring.free());
    try testing.expectEqual(@as(u32, 3), fixture.producer);
}

test "the wakeup flag is read from the kernel's word" {
    var fixture: Fixture = .{};
    const ring = fixture.ring();
    try testing.expect(!ring.wants_wakeup());
    fixture.flags = need_wakeup;
    try testing.expect(ring.wants_wakeup());
}

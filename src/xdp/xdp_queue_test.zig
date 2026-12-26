//! Tests of `Queue`'s bookkeeping over a fake kernel: four rings of plain variables, whose kernel
//! side each test plays by hand. No socket is opened, so `init` and `deinit` are not called;
//! `tools/xdp_check.zig` runs them on a device.
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const constants = @import("constants.zig");
const frames_module = @import("xdp_frames.zig");
const ring_module = @import("xdp_ring.zig");
const Queue = @import("xdp_queue.zig").Queue;

const Frame = frames_module.Frame;
const Ring = ring_module.Ring;

const frame_count = 8;
const ring_entries = 4;

/// One ring's memory: what the kernel would map.
fn Side(comptime Entry: type) type {
    return struct {
        producer: u32 = 0,
        consumer: u32 = 0,
        flags: u32 = 0,
        entries: [ring_entries]Entry = undefined,

        fn ring(side: *@This()) Ring(Entry) {
            return Ring(Entry).over(&side.producer, &side.consumer, &side.flags, &side.entries);
        }
    };
}

const Fixture = struct {
    memory: [frames_module.Layout.of(frame_count).total_bytes]u8 align(constants.memory_alignment) = undefined,
    fill: Side(u64) = .{},
    completion: Side(u64) = .{},
    receive: Side(linux.xdp_desc) = .{},
    transmit: Side(linux.xdp_desc) = .{},
    queue: Queue = undefined,

    fn init(fixture: *Fixture) void {
        fixture.queue.frames.init(&fixture.memory, frame_count);
        fixture.queue.rings = .{
            .fill = fixture.fill.ring(),
            .completion = fixture.completion.ring(),
            .receive = fixture.receive.ring(),
            .transmit = fixture.transmit.ring(),
            .mappings = undefined,
        };
    }

    /// The kernel takes the oldest frame of the fill ring and hands it back on the RX ring, with
    /// `len` bytes after its headroom.
    fn kernel_receives(fixture: *Fixture, len: u32) u64 {
        const fill = fixture.fill.entries[fixture.fill.consumer % ring_entries];
        fixture.fill.consumer += 1;
        const address = fill + constants.kernel_headroom_bytes;
        fixture.receive.entries[fixture.receive.producer % ring_entries] = .{ .addr = address, .len = len, .options = 0 };
        fixture.receive.producer += 1;
        return address;
    }

    /// The kernel sends the oldest `count` frames of the TX ring and hands them back on the
    /// completion ring.
    fn kernel_sends(fixture: *Fixture, count: u32) void {
        for (0..count) |_| {
            const sent = fixture.transmit.entries[fixture.transmit.consumer % ring_entries];
            fixture.transmit.consumer += 1;
            fixture.completion.entries[fixture.completion.producer % ring_entries] = sent.addr;
            fixture.completion.producer += 1;
        }
    }
};

test "refill hands the kernel no more frames than the fill ring, the pool and the caller allow" {
    var fixture: Fixture = .{};
    fixture.init();
    try testing.expectEqual(@as(u32, 1), fixture.queue.refill(1));
    try testing.expectEqual(@as(u32, 3), fixture.queue.refill(8));
    try testing.expectEqual(@as(u32, 0), fixture.queue.refill(8));
    try testing.expectEqual(@as(u32, ring_entries), fixture.fill.producer);
    try testing.expectEqual(@as(u32, frame_count - ring_entries), fixture.queue.pool_count());
}

test "receive hands over what the RX ring holds, at most what the caller has room for" {
    var fixture: Fixture = .{};
    fixture.init();
    _ = fixture.queue.refill(ring_entries);
    const first = fixture.kernel_receives(60);
    _ = fixture.kernel_receives(70);
    var out: [1]Frame = undefined;
    try testing.expectEqual(@as(u32, 1), fixture.queue.receive(&out));
    try testing.expectEqual(first, out[0].address);
    try testing.expectEqual(@as(u32, 60), out[0].len);
    try testing.expectEqual(@as(usize, 60), fixture.queue.bytes(out[0]).len);
    try testing.expectEqual(@as(u32, 1), fixture.receive.consumer);
    var more: [4]Frame = undefined;
    try testing.expectEqual(@as(u32, 1), fixture.queue.receive(&more));
    try testing.expectEqual(@as(u32, 70), more[0].len);
    try testing.expectEqual(@as(u32, 0), fixture.queue.receive(&more));
    fixture.queue.release(&.{ out[0], more[0] });
    try testing.expectEqual(@as(u32, frame_count - ring_entries + 2), fixture.queue.pool_count());
}

test "send puts no more frames on the TX ring than it has room for, and reclaim takes them back" {
    var fixture: Fixture = .{};
    fixture.init();
    var frames: [frame_count]Frame = undefined;
    try testing.expectEqual(@as(u32, frame_count), fixture.queue.acquire(&frames));
    try testing.expectEqual(@as(u32, 0), fixture.queue.pool_count());
    for (&frames) |*frame| frame.len = 64;
    try testing.expectEqual(@as(u32, ring_entries), fixture.queue.send(&frames));
    try testing.expectEqual(@as(u32, ring_entries), fixture.transmit.producer);
    try testing.expectEqual(frames[1].address, fixture.transmit.entries[1].addr);
    try testing.expectEqual(@as(u32, 64), fixture.transmit.entries[1].len);
    try testing.expectEqual(@as(u32, 0), fixture.queue.send(frames[ring_entries..]));
    fixture.kernel_sends(3);
    try testing.expectEqual(@as(u32, 3), fixture.queue.reclaim());
    try testing.expectEqual(@as(u32, 3), fixture.queue.pool_count());
    try testing.expectEqual(@as(u32, 0), fixture.queue.reclaim());
    try testing.expectEqual(@as(u32, 3), fixture.queue.send(frames[ring_entries..][0..3]));
}

test "acquire hands out empty frames at the start of their chunk, and stops when the pool is empty" {
    var fixture: Fixture = .{};
    fixture.init();
    var frames: [frame_count + 2]Frame = undefined;
    try testing.expectEqual(@as(u32, frame_count), fixture.queue.acquire(&frames));
    for (frames[0..frame_count]) |frame| {
        try testing.expectEqual(@as(u32, 0), frame.len);
        try testing.expectEqual(@as(u64, 0), frame.address % constants.frame_bytes);
        try testing.expectEqual(@as(usize, constants.frame_bytes), fixture.queue.buffer(frame.address).len);
    }
}

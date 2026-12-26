//! The frames of a `Queue`'s UMEM, and the pool of those no ring and no caller holds (decision 36).
//!
//! A frame is in one place at a time: the pool, the fill ring, the kernel, the RX ring, the caller,
//! the TX ring, or the completion ring. The pool is a stack of frame indexes, and one bit for each
//! frame says whether the pool holds it, so a frame given back twice halts rather than reaching
//! the kernel's rings twice. Both live in the memory the caller hands the `Queue`, after the UMEM.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");

/// A frame of the UMEM.
pub const Frame = struct {
    /// Where the frame's bytes start: an offset into the UMEM, inside the frame's chunk.
    address: u64,
    /// The frame's bytes.
    len: u32,
};

const bits_per_word = @bitSizeOf(u64);

/// Where each part of a `Queue`'s memory sits.
pub const Layout = struct {
    umem_bytes: usize,
    free_offset: usize,
    held_offset: usize,
    held_words: usize,
    total_bytes: usize,

    pub fn of(frames: u32) Layout {
        assert(frames >= constants.frames_min and frames <= constants.frames_max);
        assert(std.math.isPowerOfTwo(frames));
        const umem_bytes = @as(usize, frames) * constants.frame_bytes;
        const free_offset = umem_bytes;
        const held_offset = std.mem.alignForward(usize, free_offset + frames * @sizeOf(u16), @alignOf(u64));
        const held_words = std.math.divCeil(usize, frames, bits_per_word) catch unreachable;
        return .{
            .umem_bytes = umem_bytes,
            .free_offset = free_offset,
            .held_offset = held_offset,
            .held_words = held_words,
            .total_bytes = held_offset + held_words * @sizeOf(u64),
        };
    }
};

pub const Frames = struct {
    umem: []u8,
    /// The indexes of the frames the pool holds, in `free[0..count]`.
    free: []u16,
    count: u32,
    /// One bit for each frame, set while the pool holds it.
    held: []u64,

    /// Lays the UMEM and the pool out over `memory`, with every frame in the pool.
    pub fn init(frames: *Frames, memory: []align(constants.memory_alignment) u8, frame_count: u32) void {
        const layout = Layout.of(frame_count);
        assert(memory.len >= layout.total_bytes);
        frames.* = .{
            .umem = memory[0..layout.umem_bytes],
            .free = @alignCast(std.mem.bytesAsSlice(u16, memory[layout.free_offset..][0 .. frame_count * @sizeOf(u16)])),
            .count = 0,
            .held = @alignCast(std.mem.bytesAsSlice(u64, memory[layout.held_offset..][0 .. layout.held_words * @sizeOf(u64)])),
        };
        @memset(frames.held, 0);
        // Pushed highest first, so `take` hands out the lowest frames first.
        var index = frame_count;
        while (index > 0) : (index -= 1) frames.give(frame_base(index - 1));
        assert(frames.count == frame_count);
    }

    /// How many frames the UMEM holds.
    pub fn total(frames: *const Frames) u32 {
        return @intCast(frames.free.len);
    }

    /// The address of a frame the pool held, which the pool no longer holds, or null when it holds
    /// none.
    pub fn take(frames: *Frames) ?u64 {
        if (frames.count == 0) return null;
        frames.count -= 1;
        const index = frames.free[frames.count];
        const bit = held_bit(index);
        assert(frames.held[bit.word] & bit.mask != 0);
        frames.held[bit.word] &= ~bit.mask;
        return frame_base(index);
    }

    /// Gives the pool the frame that holds `address`. Halts on a frame the pool already holds,
    /// which is a frame given back twice.
    pub fn give(frames: *Frames, address: u64) void {
        const index = frames.index_of(address);
        const bit = held_bit(index);
        assert(frames.held[bit.word] & bit.mask == 0);
        assert(frames.count < frames.total());
        frames.held[bit.word] |= bit.mask;
        frames.free[frames.count] = index;
        frames.count += 1;
    }

    /// The index of the frame that holds `address`. Halts on an address outside the UMEM.
    pub fn index_of(frames: *const Frames, address: u64) u16 {
        assert(address < frames.umem.len);
        return @intCast(address / constants.frame_bytes);
    }

    /// The bytes of `frame`. Halts on a frame that runs past the end of its chunk.
    pub fn bytes(frames: *const Frames, frame: Frame) []u8 {
        const index = frames.index_of(frame.address);
        assert(frame.address + frame.len <= frame_base(index) + constants.frame_bytes);
        const start: usize = @intCast(frame.address);
        return frames.umem[start..][0..frame.len];
    }

    /// The bytes from `address` to the end of its chunk: the room a frame written there has.
    pub fn buffer(frames: *const Frames, address: u64) []u8 {
        const index = frames.index_of(address);
        const end = frame_base(index) + constants.frame_bytes;
        const start: usize = @intCast(address);
        return frames.umem[start..@intCast(end)];
    }
};

fn frame_base(index: u64) u64 {
    return index * constants.frame_bytes;
}

const HeldBit = struct { word: usize, mask: u64 };

fn held_bit(index: u16) HeldBit {
    return .{ .word = index / bits_per_word, .mask = @as(u64, 1) << @intCast(index % bits_per_word) };
}

const testing = std.testing;

test "the layout puts the pool after the UMEM, each part aligned" {
    const layout = Layout.of(8);
    try testing.expectEqual(@as(usize, 8 * 2048), layout.umem_bytes);
    try testing.expectEqual(@as(usize, 8 * 2048), layout.free_offset);
    try testing.expectEqual(@as(usize, 8 * 2048 + 16), layout.held_offset);
    try testing.expectEqual(@as(usize, 1), layout.held_words);
    try testing.expectEqual(@as(usize, 8 * 2048 + 16 + 8), layout.total_bytes);
    try testing.expectEqual(@as(usize, 64), Layout.of(4096).held_words);
}

test "the pool hands out the lowest frames first, each once, and takes them back" {
    var test_memory: [Layout.of(8).total_bytes]u8 align(constants.memory_alignment) = undefined;
    var frames: Frames = undefined;
    frames.init(&test_memory, 8);
    try testing.expectEqual(@as(u32, 8), frames.count);
    try testing.expectEqual(@as(?u64, 0), frames.take());
    try testing.expectEqual(@as(?u64, 2048), frames.take());
    for (2..8) |_| _ = frames.take().?;
    try testing.expectEqual(@as(?u64, null), frames.take());
    // A received frame's address is inside its chunk, past the kernel's headroom.
    frames.give(3 * 2048 + 256);
    try testing.expectEqual(@as(?u64, 3 * 2048), frames.take());
}

test "a frame's bytes and its room stay inside its chunk" {
    var test_memory: [Layout.of(8).total_bytes]u8 align(constants.memory_alignment) = undefined;
    var frames: Frames = undefined;
    frames.init(&test_memory, 8);
    const frame: Frame = .{ .address = 2048 + 256, .len = 100 };
    const bytes = frames.bytes(frame);
    try testing.expectEqual(@as(usize, 100), bytes.len);
    try testing.expectEqual(@intFromPtr(&test_memory) + 2048 + 256, @intFromPtr(bytes.ptr));
    try testing.expectEqual(@as(usize, 2048 - 256), frames.buffer(frame.address).len);
    try testing.expectEqual(@as(usize, 2048), frames.buffer(7 * 2048).len);
}

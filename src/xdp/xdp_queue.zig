//! `Queue`: one AF_XDP socket bound to one receive queue of a `Device`, over memory the caller
//! hands it (decision 36). One loop owns each `Queue`, and frames never cross between loops.
//!
//! A loop drives it with the two kinds of step 1: `readable` on `descriptor()` ends once the RX
//! ring holds a frame, and `transmit` on it starts the kernel on the TX ring. Every call of this
//! file moves frames between the rings, the pool and the caller, and none makes a system call:
//!
//! - `receive` hands the caller the frames the RX ring holds.
//! - `release` gives frames back to the pool; `acquire` takes empty ones from it.
//! - `send` puts frames on the TX ring, and `reclaim` gives the ones the kernel sent back to the
//!   pool.
//! - `refill` hands the kernel empty frames on the fill ring, for frames to come.
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const core = @import("core");
const constants = @import("constants.zig");
const open = @import("xdp_queue_open.zig");
const frames_module = @import("xdp_frames.zig");
const Device = @import("xdp_device.zig").Device;

const Frame = frames_module.Frame;
const Frames = frames_module.Frames;

pub const Queue = struct {
    socket: core.Descriptor,
    device: *Device,
    queue_id: u32,
    mode: Mode,
    frames: Frames,
    rings: open.Rings,

    pub const Mode = open.Mode;
    pub const InitError = open.InitError || Device.InitError;
    pub const StatisticsError = error{Unexpected};

    pub const Options = struct {
        /// The device's receive queue the socket binds to: below `queues_max`, and one the device
        /// has.
        queue_id: u32,
        /// Zero-copy or copy, which the caller names (decision 36, ruling 3).
        mode: Mode,
        /// Frames of the UMEM: a power of two from `frames_min` to `frames_max`.
        frames: u32,
        /// Entries of each ring: a power of two from `ring_entries_min` to `ring_entries_max`, and at
        /// most half the frames, so the fill ring takes half and the other half stays for sending.
        ring_entries: u32,
    };

    /// The alignment of the memory `init` takes: the UMEM must start on a page.
    pub const memory_alignment = constants.memory_alignment;

    /// The bytes of the memory `init` takes: the UMEM, then the pool's stack and its bits.
    pub fn memory_bytes(options: *const Options) usize {
        assert_options(options);
        return frames_module.Layout.of(options.frames).total_bytes;
    }

    /// Opens the socket over `memory`, binds it to `options.queue_id` of `device`, puts it in the
    /// device's XSKMAP, and hands the kernel half the frames on the fill ring.
    pub fn init(
        queue: *Queue,
        memory: []align(memory_alignment) u8,
        device: *Device,
        options: *const Options,
    ) InitError!void {
        assert_options(options);
        assert(memory.len >= memory_bytes(options));
        queue.frames.init(memory, options.frames);
        const socket = try open.open_socket();
        errdefer open.close(socket);
        try open.register(socket, queue.frames.umem, options.ring_entries);
        try open.map_rings(socket, options.ring_entries, &queue.rings);
        errdefer queue.rings.unmap();
        try open.bind(socket, device.ifindex, options.queue_id, options.mode);
        try device.add_socket(options.queue_id, socket);
        queue.socket = socket;
        queue.device = device;
        queue.queue_id = options.queue_id;
        queue.mode = options.mode;
        const filled = queue.refill(options.ring_entries);
        assert(filled == options.ring_entries);
    }

    /// Takes the socket out of the device's XSKMAP and closes it. Every frame is the queue's again:
    /// the caller holds none, and the kernel's are freed with the socket.
    pub fn deinit(queue: *Queue) void {
        queue.device.remove_socket(queue.queue_id);
        queue.rings.unmap();
        open.close(queue.socket);
        queue.* = undefined;
    }

    /// The descriptor a loop's `readable` and `transmit` name.
    pub fn descriptor(queue: *const Queue) core.Descriptor {
        return queue.socket;
    }

    /// Hands the caller up to `out.len` frames the RX ring holds, oldest first, and returns how
    /// many. The caller owns each until it releases it or sends it.
    pub fn receive(queue: *Queue, out: []Frame) u32 {
        const count: u32 = @intCast(@min(queue.rings.receive.ready(), out.len));
        for (out[0..count], 0..) |*frame, index| {
            const entry = queue.rings.receive.peek(@intCast(index));
            frame.* = .{ .address = entry.addr, .len = entry.len };
            // The kernel names only frames the fill ring gave it, inside the UMEM.
            assert(queue.frames.bytes(frame.*).len == entry.len);
        }
        queue.rings.receive.release(count);
        return count;
    }

    /// Gives `frames` back to the pool.
    pub fn release(queue: *Queue, frames: []const Frame) void {
        for (frames) |frame| queue.frames.give(frame.address);
    }

    /// Takes up to `out.len` empty frames from the pool, each at the start of its chunk with a
    /// length of 0, and returns how many. `buffer` says how much each can hold.
    pub fn acquire(queue: *Queue, out: []Frame) u32 {
        var count: u32 = 0;
        for (out) |*frame| {
            const address = queue.frames.take() orelse break;
            frame.* = .{ .address = address, .len = 0 };
            count += 1;
        }
        return count;
    }

    /// Puts as many of `frames` on the TX ring as it has room for, in order, and returns how many.
    /// The kernel sends them at the next `transmit`, and `reclaim` gives each back to the pool.
    pub fn send(queue: *Queue, frames: []const Frame) u32 {
        const count: u32 = @intCast(@min(queue.rings.transmit.free(), frames.len));
        for (frames[0..count], 0..) |frame, index| {
            assert(frame.len >= 1);
            assert(queue.frames.bytes(frame).len == frame.len);
            queue.rings.transmit.put(@intCast(index), .{ .addr = frame.address, .len = frame.len, .options = 0 });
        }
        queue.rings.transmit.publish(count);
        return count;
    }

    /// Gives the frames the kernel sent back to the pool, and returns how many.
    pub fn reclaim(queue: *Queue) u32 {
        const count = queue.rings.completion.ready();
        for (0..count) |index| queue.frames.give(queue.rings.completion.peek(@intCast(index)));
        queue.rings.completion.release(count);
        return count;
    }

    /// Hands the kernel up to `count_max` empty frames from the pool on the fill ring, as many as
    /// the pool and the ring allow, and returns how many. A frame that arrives when the ring is
    /// empty is dropped and counted in `statistics().fill_ring_empty`.
    pub fn refill(queue: *Queue, count_max: u32) u32 {
        const count = @min(count_max, queue.rings.fill.free(), queue.frames.count);
        for (0..count) |index| queue.rings.fill.put(@intCast(index), queue.frames.take().?);
        queue.rings.fill.publish(count);
        return count;
    }

    /// The bytes of `frame`.
    pub fn bytes(queue: *const Queue, frame: Frame) []u8 {
        return queue.frames.bytes(frame);
    }

    /// The bytes from `address` to the end of its chunk: what a frame written there can hold.
    pub fn buffer(queue: *const Queue, address: u64) []u8 {
        return queue.frames.buffer(address);
    }

    /// Whether the kernel waits for a `transmit` to send what the TX ring holds. Copy mode always
    /// does; a zero-copy driver that is already sending does not.
    pub fn needs_transmit(queue: *const Queue) bool {
        return queue.rings.transmit.wants_wakeup();
    }

    /// The frames the pool holds, which neither a ring nor the caller has.
    pub fn pool_count(queue: *const Queue) u32 {
        return queue.frames.count;
    }

    /// The kernel's counts of what it dropped or refused on this socket, read with one system call.
    pub fn statistics(queue: *const Queue) StatisticsError!Statistics {
        var counts = std.mem.zeroes(linux.xdp_statistics);
        var len: linux.socklen_t = @sizeOf(linux.xdp_statistics);
        const result = linux.getsockopt(queue.socket, linux.SOL.XDP, linux.XDP.STATISTICS, std.mem.asBytes(&counts), &len);
        if (linux.errno(result) != .SUCCESS) return error.Unexpected;
        return .{
            .dropped = counts.rx_dropped,
            .invalid_received = counts.rx_invalid_descs,
            .invalid_sent = counts.tx_invalid_descs,
            .receive_ring_full = counts.rx_ring_full,
            .fill_ring_empty = counts.rx_fill_ring_empty_descs,
            .transmit_ring_empty = counts.tx_ring_empty_descs,
        };
    }
};

/// What the kernel counted on one socket, in rotor's own names (`XDP_STATISTICS`).
pub const Statistics = struct {
    /// Frames the kernel dropped for a reason the others do not name.
    dropped: u64,
    /// Descriptors on the fill ring the kernel refused.
    invalid_received: u64,
    /// Descriptors on the TX ring the kernel refused.
    invalid_sent: u64,
    /// Frames dropped because the RX ring was full.
    receive_ring_full: u64,
    /// Frames dropped because the fill ring held no empty frame.
    fill_ring_empty: u64,
    /// Times a `transmit` found the TX ring empty.
    transmit_ring_empty: u64,
};

fn assert_options(options: *const Queue.Options) void {
    assert(options.queue_id < constants.queues_max);
    assert(options.frames >= constants.frames_min and options.frames <= constants.frames_max);
    assert(std.math.isPowerOfTwo(options.frames));
    assert(options.ring_entries >= constants.ring_entries_min);
    assert(options.ring_entries <= constants.ring_entries_max);
    assert(std.math.isPowerOfTwo(options.ring_entries));
    assert(options.ring_entries * constants.frames_per_ring_entry <= options.frames);
}

test {
    _ = @import("xdp_queue_test.zig");
}

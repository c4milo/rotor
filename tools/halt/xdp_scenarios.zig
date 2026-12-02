//! Halt scenarios for the `xdp` module (decision 36): one per assertion a caller's mistake can
//! reach, and one per assertion that only rotor's own code can break where a scenario reaches it
//! through a function's own parameters. None needs a device: each assertion stands before the
//! first system call of its function, or in a function that makes none.
const std = @import("std");
const xdp = @import("xdp");
const scenario = @import("scenario.zig");

const Frames = xdp.frames.Frames;
const Layout = xdp.frames.Layout;
const frame_bytes = xdp.constants.frame_bytes;
const frames_count = 8;

var memory: [Layout.of(frames_count).total_bytes]u8 align(xdp.constants.memory_alignment) = undefined;

fn pool() Frames {
    var frames: Frames = undefined;
    frames.init(&memory, frames_count);
    return frames;
}

/// Two frames are taken, so the pool has room for the second give and only the frame's own bit can
/// refuse it.
fn give_a_frame_back_twice() void {
    var frames = pool();
    const address = frames.take().?;
    _ = frames.take().?;
    frames.give(address);
    scenario.reached_violation();
    frames.give(address);
}

fn name_an_address_outside_the_umem() void {
    var frames = pool();
    _ = frames.take().?;
    scenario.reached_violation();
    frames.give(frames_count * frame_bytes);
}

fn read_a_frame_that_runs_past_its_chunk() void {
    const frames = pool();
    scenario.reached_violation();
    _ = frames.bytes(.{ .address = frame_bytes - 10, .len = 20 });
}

fn init_device(ports: []const u16) void {
    var device: xdp.Device = undefined;
    scenario.reached_violation();
    device.init(&.{ .ifindex = 1, .ports = ports, .attach = .driver }) catch {};
}

fn redirect_port_zero() void {
    init_device(&.{0});
}

fn redirect_one_port_twice() void {
    init_device(&.{ 4433, 4433 });
}

fn redirect_more_ports_than_the_map_holds() void {
    init_device(&.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 });
}

fn redirect_no_port() void {
    init_device(&.{});
}

/// A device whose queue has not ended still has a socket in its XSKMAP. Its `deinit` halts before
/// it closes anything, so the descriptors it would close are never named.
fn end_a_device_whose_queue_has_not_ended() void {
    var device: xdp.Device = undefined;
    device.queues = 1;
    scenario.reached_violation();
    device.deinit();
}

fn size_a_queue_whose_ring_takes_more_than_half_its_frames() void {
    scenario.reached_violation();
    _ = xdp.Queue.memory_bytes(&.{ .queue_id = 0, .mode = .copy, .frames = 8, .ring_entries = 8 });
}

fn size_a_queue_of_frames_that_are_no_power_of_two() void {
    scenario.reached_violation();
    _ = xdp.Queue.memory_bytes(&.{ .queue_id = 0, .mode = .copy, .frames = 12, .ring_entries = 4 });
}

fn size_a_queue_past_the_xskmap() void {
    scenario.reached_violation();
    _ = xdp.Queue.memory_bytes(&.{ .queue_id = xdp.constants.queues_max, .mode = .copy, .frames = 8, .ring_entries = 4 });
}

const peer = xdp.headers_write.Path{
    .destination_hardware = .{ 2, 0, 0, 0, 0, 2 },
    .source_hardware = .{ 2, 0, 0, 0, 0, 1 },
    .outbound = .{
        .peer = .{ .family = .ipv4, .port = 5000, .bytes = .{ 10, 0, 0, 2 } ++ [_]u8{0} ** 12 },
        .local = .{ .family = .ipv4, .port = 4433, .bytes = .{ 10, 0, 0, 1 } ++ [_]u8{0} ** 12 },
        .segment_bytes = 0,
        .ecn = .not_ect,
        .flags = .{ .peer = true, .local = true },
    },
};

fn write_a_payload_past_the_frame() void {
    var frame: [64]u8 = undefined;
    scenario.reached_violation();
    _ = xdp.write(&frame, &peer, 64);
}

fn write_a_path_of_two_families() void {
    var frame: [256]u8 = undefined;
    var mixed = peer;
    mixed.outbound.local.family = .ipv6;
    scenario.reached_violation();
    _ = xdp.write(&frame, &mixed, 8);
}

fn write_a_path_with_no_peer() void {
    var frame: [256]u8 = undefined;
    var unnamed = peer;
    unnamed.outbound.flags.peer = false;
    scenario.reached_violation();
    _ = xdp.write(&frame, &unnamed, 8);
}

fn assemble_over_one_map_for_both() void {
    scenario.reached_violation();
    _ = xdp.program.assemble(3, 3);
}

const Ring = xdp.ring.Ring(u64);
var producer: u32 = 0;
var consumer: u32 = 0;
var flags: u32 = 0;
var entries: [4]u64 = @splat(0);

fn release_more_than_the_ring_holds() void {
    var ring = Ring.over(&producer, &consumer, &flags, &entries);
    ring.put(0, 1);
    ring.publish(1);
    scenario.reached_violation();
    ring.release(2);
}

fn publish_more_than_the_ring_has_room_for() void {
    var ring = Ring.over(&producer, &consumer, &flags, &entries);
    scenario.reached_violation();
    ring.publish(5);
}

/// A kernel that moved its index past the other side's would hand over entries nobody wrote.
fn read_a_ring_whose_producer_ran_past_its_entries() void {
    var ring = Ring.over(&producer, &consumer, &flags, &entries);
    producer = consumer + 5;
    scenario.reached_violation();
    _ = ring.ready();
}

pub const scenarios = [_]scenario.Scenario{
    .{ .name = "frames: give a frame back twice", .run = give_a_frame_back_twice },
    .{ .name = "frames: name an address outside the UMEM", .run = name_an_address_outside_the_umem },
    .{ .name = "frames: read a frame that runs past its chunk", .run = read_a_frame_that_runs_past_its_chunk },
    .{ .name = "device: redirect port 0", .run = redirect_port_zero },
    .{ .name = "device: redirect one port twice", .run = redirect_one_port_twice },
    .{ .name = "device: redirect more ports than the map holds", .run = redirect_more_ports_than_the_map_holds },
    .{ .name = "device: redirect no port", .run = redirect_no_port },
    .{ .name = "device: end a device whose queue has not ended", .run = end_a_device_whose_queue_has_not_ended },
    .{
        .name = "queue: size a queue whose ring takes more than half its frames",
        .run = size_a_queue_whose_ring_takes_more_than_half_its_frames,
    },
    .{
        .name = "queue: size a queue of frames that are no power of two",
        .run = size_a_queue_of_frames_that_are_no_power_of_two,
    },
    .{ .name = "queue: size a queue past the XSKMAP", .run = size_a_queue_past_the_xskmap },
    .{ .name = "headers: write a payload past the frame", .run = write_a_payload_past_the_frame },
    .{ .name = "headers: write a path of two families", .run = write_a_path_of_two_families },
    .{ .name = "headers: write a path with no peer", .run = write_a_path_with_no_peer },
    .{ .name = "program: assemble over one map for both", .run = assemble_over_one_map_for_both },
    .{ .name = "ring: release more than the ring holds", .run = release_more_than_the_ring_holds },
    .{ .name = "ring: publish more than the ring has room for", .run = publish_more_than_the_ring_has_room_for },
    .{
        .name = "ring: read a ring whose producer ran past its entries",
        .run = read_a_ring_whose_producer_ran_past_its_entries,
    },
};

pub fn main(init: std.process.Init) !void {
    return scenario.main(init, &scenarios);
}

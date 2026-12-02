//! `Device`: rotor's XDP program on one network device, for a set of UDP ports (decision 36). It
//! holds the program, its map of ports, its XSKMAP and the link that attaches it. Each `Queue` of
//! the device puts its socket in the XSKMAP at its receive queue.
//!
//! The caller opens a kernel datagram socket on each port, with `rotor.sync.open_datagram`, as for
//! any datagram socket of decision 15. That socket keeps the port from another process, and it gets
//! each datagram the program passes to the kernel: a fragment, a frame with a VLAN tag, or a frame
//! on a queue with no `Queue`. `Device` does not open it, because its blocking follows the backend
//! the process runs, which the public module knows and this module does not (decision 36,
//! amendment of 2026-12-02).
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const core = @import("core");
const constants = @import("constants.zig");
const bpf = @import("xdp_bpf.zig");
const program_module = @import("xdp_program.zig");

pub const Device = struct {
    ifindex: u32,
    ports_map: core.Descriptor,
    sockets_map: core.Descriptor,
    program: core.Descriptor,
    link: core.Descriptor,
    /// The `Queue`s whose socket is in the XSKMAP. `deinit` halts while one is.
    queues: u32,

    pub const Attach = bpf.Attach;
    pub const InitError = bpf.Error;

    pub const Options = struct {
        /// The network device's index, as `if_nametoindex(3)` gives it.
        ifindex: u32,
        /// The UDP ports whose datagrams the program redirects: from 1 to `ports_max`, none of
        /// them 0, and none twice.
        ports: []const u16,
        /// Where the program runs, which the caller names (decision 36, ruling 3 asks the same of
        /// a queue's mode).
        attach: Attach,
    };

    /// Loads the program for `options.ports` and attaches it to the device. The kernel detaches it
    /// when `deinit` closes the link, or when the process ends.
    pub fn init(device: *Device, options: *const Options) InitError!void {
        assert(options.ifindex >= 1);
        assert_ports(options.ports);
        const ports_map = try bpf.create_map(.hash, @sizeOf(u16), @sizeOf(u8), constants.ports_max);
        errdefer bpf.close(ports_map);
        const present = [_]u8{1};
        for (options.ports) |port| try bpf.update(ports_map, &program_module.port_key(port), &present);
        const sockets_map = try bpf.create_map(.xskmap, @sizeOf(u32), @sizeOf(u32), constants.queues_max);
        errdefer bpf.close(sockets_map);
        const instructions = program_module.assemble(ports_map, sockets_map);
        const program = try bpf.load(&instructions);
        errdefer bpf.close(program);
        const link = try bpf.attach(program, options.ifindex, options.attach);
        device.* = .{
            .ifindex = options.ifindex,
            .ports_map = ports_map,
            .sockets_map = sockets_map,
            .program = program,
            .link = link,
            .queues = 0,
        };
    }

    /// Detaches the program and closes its maps. Every `Queue` of the device has ended.
    pub fn deinit(device: *Device) void {
        assert(device.queues == 0);
        bpf.close(device.link);
        bpf.close(device.program);
        bpf.close(device.sockets_map);
        bpf.close(device.ports_map);
        device.* = undefined;
    }

    /// Puts `socket` in the XSKMAP at `queue_id`, so the program redirects that queue's frames to
    /// it. `Queue.init` calls it.
    pub fn add_socket(device: *Device, queue_id: u32, socket: core.Descriptor) InitError!void {
        assert(queue_id < constants.queues_max);
        assert(socket >= 0);
        const value: u32 = @intCast(socket);
        try bpf.update(device.sockets_map, std.mem.asBytes(&queue_id), std.mem.asBytes(&value));
        device.queues += 1;
    }

    /// Takes the socket at `queue_id` out of the XSKMAP, so the queue's frames go to the kernel's
    /// stack. `Queue.deinit` calls it.
    pub fn remove_socket(device: *Device, queue_id: u32) void {
        assert(queue_id < constants.queues_max);
        assert(device.queues >= 1);
        bpf.delete(device.sockets_map, std.mem.asBytes(&queue_id));
        device.queues -= 1;
    }
};

/// Halts on a list of ports the program cannot hold: empty, longer than its map, with port 0, or
/// with a port twice.
fn assert_ports(ports: []const u16) void {
    assert(ports.len >= 1);
    assert(ports.len <= constants.ports_max);
    for (ports, 0..) |port, index| {
        assert(port != 0);
        for (ports[0..index]) |earlier| assert(earlier != port);
    }
}

const testing = std.testing;

test "the device's options take one port and up to the map's entries" {
    assert_ports(&.{4433});
    assert_ports(&.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    try testing.expectEqual(@as(u32, 8), constants.ports_max);
}

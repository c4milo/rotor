//! The `bpf(2)` calls of a `Device`: its two maps, the load of its program, and the link that
//! attaches the program to the device. Each enters the kernel, so each is tested through a
//! `Device` on a real device (`tools/xdp_check.zig`), and the conformance suite of decision 36's
//! step 3.
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const BPF = linux.BPF;
const core = @import("core");

/// What a call of this file comes to.
///
/// - `PermissionDenied`: the process lacks `CAP_BPF` or `CAP_NET_ADMIN` (EPERM, EACCES on a link).
/// - `Unsupported`: the kernel or the device refuses what was asked: XDP in the driver, on a device
///   whose driver has none (EOPNOTSUPP), or a map type the kernel lacks (EINVAL on a map).
/// - `DeviceBusy`: the device runs another XDP program in that mode (EBUSY, EEXIST).
/// - `DeviceNotFound`: no device has that index (ENODEV).
/// - `ProgramRefused`: the verifier refused rotor's own program (EACCES or EINVAL on the load),
///   which is a fault of rotor's or a kernel older than decision 2's floor.
/// - `SystemResources`: the kernel had no memory, or the process's locked memory is used up.
pub const Error = error{
    PermissionDenied,
    Unsupported,
    DeviceBusy,
    DeviceNotFound,
    ProgramRefused,
    SystemResources,
    Unexpected,
};

/// `BPF_XDP`, the attach type of a link to a device's XDP hook (uapi linux/bpf.h).
const attach_type_xdp: u32 = @intFromEnum(BPF.AttachType.xdp);

/// Where the program runs: in the driver, or after the kernel made a socket buffer, which every
/// device offers. The caller names it, and nothing moves from one to the other by itself
/// (decision 2, "Minimum kernel"). The values are `XDP_FLAGS_DRV_MODE` and `XDP_FLAGS_SKB_MODE`
/// (uapi linux/if_link.h).
pub const Attach = enum(u32) {
    driver = 4,
    generic = 2,
};

/// The license the program declares. Its helpers are not GPL-only, so any string loads it.
const license = "Apache-2.0";

fn common_error(errno: linux.E) Error {
    return switch (errno) {
        .PERM => error.PermissionDenied,
        .NOMEM, .NOSPC => error.SystemResources,
        .NODEV => error.DeviceNotFound,
        else => error.Unexpected,
    };
}

fn descriptor_of(result: usize) core.Descriptor {
    assert(linux.errno(result) == .SUCCESS);
    return @intCast(result);
}

/// Makes a map of `entries` entries of the type and sizes given.
pub fn create_map(map_type: BPF.MapType, key_bytes: u32, value_bytes: u32, entries: u32) Error!core.Descriptor {
    assert(entries >= 1);
    var attribute = BPF.Attr{ .map_create = std.mem.zeroes(BPF.MapCreateAttr) };
    attribute.map_create.map_type = @intFromEnum(map_type);
    attribute.map_create.key_size = key_bytes;
    attribute.map_create.value_size = value_bytes;
    attribute.map_create.max_entries = entries;
    const result = linux.bpf(.map_create, &attribute, @sizeOf(BPF.MapCreateAttr));
    return switch (linux.errno(result)) {
        .SUCCESS => descriptor_of(result),
        .INVAL => error.Unsupported,
        else => |errno| common_error(errno),
    };
}

/// Sets the entry of `key` in `map` to `value`.
pub fn update(map: core.Descriptor, key: []const u8, value: []const u8) Error!void {
    assert(map >= 0);
    var attribute = BPF.Attr{ .map_elem = std.mem.zeroes(BPF.MapElemAttr) };
    attribute.map_elem.map_fd = map;
    attribute.map_elem.key = @intFromPtr(key.ptr);
    attribute.map_elem.result = .{ .value = @intFromPtr(value.ptr) };
    const result = linux.bpf(.map_update_elem, &attribute, @sizeOf(BPF.MapElemAttr));
    return switch (linux.errno(result)) {
        .SUCCESS => {},
        else => |errno| common_error(errno),
    };
}

/// Removes the entry of `key` from `map`. An entry that is not there is no failure: the kernel
/// removes an AF_XDP socket from its XSKMAP itself when the socket closes.
pub fn delete(map: core.Descriptor, key: []const u8) void {
    assert(map >= 0);
    var attribute = BPF.Attr{ .map_elem = std.mem.zeroes(BPF.MapElemAttr) };
    attribute.map_elem.map_fd = map;
    attribute.map_elem.key = @intFromPtr(key.ptr);
    const result = linux.bpf(.map_delete_elem, &attribute, @sizeOf(BPF.MapElemAttr));
    const errno = linux.errno(result);
    assert(errno == .SUCCESS or errno == .NOENT);
}

/// Loads `instructions` as an XDP program.
pub fn load(instructions: []const BPF.Insn) Error!core.Descriptor {
    assert(instructions.len >= 1);
    var attribute = BPF.Attr{ .prog_load = std.mem.zeroes(BPF.ProgLoadAttr) };
    attribute.prog_load.prog_type = @intFromEnum(BPF.ProgType.xdp);
    attribute.prog_load.insns = @intFromPtr(instructions.ptr);
    attribute.prog_load.insn_cnt = @intCast(instructions.len);
    attribute.prog_load.license = @intFromPtr(license.ptr);
    attribute.prog_load.expected_attach_type = attach_type_xdp;
    const result = linux.bpf(.prog_load, &attribute, @sizeOf(BPF.ProgLoadAttr));
    return switch (linux.errno(result)) {
        .SUCCESS => descriptor_of(result),
        .ACCES, .INVAL => error.ProgramRefused,
        else => |errno| common_error(errno),
    };
}

/// Attaches `program` to the device `ifindex` through a link. The kernel detaches it when the link's
/// last descriptor closes, so a process that ends leaves no program on the device
/// (`tools/xdp_probe.zig`, answer 10).
pub fn attach(program: core.Descriptor, ifindex: u32, mode: Attach) Error!core.Descriptor {
    assert(program >= 0);
    assert(ifindex >= 1);
    var attribute = BPF.Attr{ .link_create = std.mem.zeroes(BPF.LinkCreateAttr) };
    attribute.link_create.prog_fd = program;
    attribute.link_create.target_fd = @intCast(ifindex);
    attribute.link_create.attach_type = attach_type_xdp;
    attribute.link_create.flags = @intFromEnum(mode);
    const result = linux.bpf(.link_create, &attribute, @sizeOf(BPF.LinkCreateAttr));
    return switch (linux.errno(result)) {
        .SUCCESS => descriptor_of(result),
        .OPNOTSUPP => error.Unsupported,
        .BUSY, .EXIST => error.DeviceBusy,
        else => |errno| common_error(errno),
    };
}

/// Closes a descriptor this module opened.
pub fn close(descriptor: core.Descriptor) void {
    assert(descriptor >= 0);
    const result = linux.close(descriptor);
    assert(linux.errno(result) == .SUCCESS);
}

const testing = std.testing;

test "each failure maps to the error a caller can act on" {
    try testing.expectEqual(error.PermissionDenied, common_error(.PERM));
    try testing.expectEqual(error.SystemResources, common_error(.NOMEM));
    try testing.expectEqual(error.DeviceNotFound, common_error(.NODEV));
    try testing.expectEqual(error.Unexpected, common_error(.BADF));
    try testing.expectEqual(@as(u32, 4), @intFromEnum(Attach.driver));
    try testing.expectEqual(@as(u32, 2), @intFromEnum(Attach.generic));
    try testing.expectEqual(@as(u32, 37), attach_type_xdp);
}

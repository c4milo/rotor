//! The XDP program of tools/xdp_probe.zig, written as BPF instructions with no compiler and no
//! library, and the three bpf(2) calls that make it run: the XSKMAP, the load and the link.
//!
//! The program sends one UDP port to the AF_XDP socket of the queue a frame arrived on, and passes
//! every other frame to the kernel's stack. The kernel's stack keeps ARP, ICMP and every other
//! port, so the device stays usable while the program runs. It reads IPv4 with no options and
//! IPv6 with no extension header. A frame of another shape goes to the kernel's stack.
const std = @import("std");
const linux = std.os.linux;
const BPF = linux.BPF;
const Insn = BPF.Insn;
const assert = std.debug.assert;

/// `XDP_PASS`, the action that hands a frame to the kernel's stack (uapi linux/bpf.h).
const xdp_pass = 2;

/// The attach type of a link to a device's XDP hook, `BPF_XDP` (uapi linux/bpf.h).
const attach_type_xdp: u32 = @intFromEnum(BPF.AttachType.xdp);
comptime {
    assert(attach_type_xdp == 37);
}

/// How the program attaches: `XDP_FLAGS_DRV_MODE` runs it in the driver, `XDP_FLAGS_SKB_MODE`
/// after the kernel built a socket buffer (uapi linux/if_link.h).
pub const Mode = enum(u32) {
    generic = 1 << 1,
    native = 1 << 2,
};

/// Entries of the XSKMAP: one for each receive queue a device may have. The probe uses entry 0.
pub const map_entries = 64;

/// The offsets of `struct xdp_md`, the program's context (uapi linux/bpf.h).
const context_data = 0;
const context_data_end = 4;
const context_rx_queue_index = 16;

/// The offsets the program reads in a frame: Ethernet, then IPv4 with no options or IPv6 with no
/// extension header, then UDP.
const ethertype_offset = 12;
const ipv4_version_offset = 14;
const ipv4_protocol_offset = 23;
const ipv4_destination_port_offset = 36;
const ipv4_frame_bytes_min = 42;
const ipv6_next_header_offset = 20;
const ipv6_destination_port_offset = 56;
const ipv6_frame_bytes_min = 62;

/// Version 4 and a header of 5 words, the first byte of an IPv4 header with no options.
const ipv4_version_and_length = 0x45;
const protocol_udp = 17;
const ethertype_ipv4 = 0x0800;
const ethertype_ipv6 = 0x86DD;

/// Instructions in the program. `assemble` fills each one, and its labels below name indexes.
pub const instruction_count = 32;
const label_ipv4 = 10;
const label_ipv6 = 17;
const label_redirect = 24;
const label_pass = 30;

/// Bytes of the verifier's log, which the probe asks for only after a refusal.
pub const log_bytes = 64 * 1024;

/// The license the program declares. bpf_redirect_map is not GPL-only, so any string loads.
const license = "MIT";

/// A 16-bit field as `ldxh` reads it from the wire on this host: the network-order value.
fn wire(value: u16) i32 {
    return std.mem.nativeToBig(u16, value);
}

/// The jump offset from the instruction at `from` to the one at `to`.
fn jump(from: usize, to: usize) i16 {
    assert(to > from);
    return @intCast(to - from - 1);
}

/// Writes the program for the UDP port `port` and the XSKMAP `map`.
pub fn assemble(port: u16, map: linux.fd_t) [instruction_count]Insn {
    const port_wire = wire(port);
    return .{
        // 0: keep the context, and load the frame's start and end.
        Insn.mov(.r6, .r1),
        Insn.ldx(.word, .r2, .r6, context_data),
        Insn.ldx(.word, .r3, .r6, context_data_end),
        Insn.mov(.r4, .r2),
        Insn.add(.r4, ipv4_frame_bytes_min),
        Insn.jgt(.r4, .r3, jump(5, label_pass)),
        Insn.ldx(.half_word, .r5, .r2, ethertype_offset),
        Insn.jeq(.r5, wire(ethertype_ipv4), jump(7, label_ipv4)),
        Insn.jeq(.r5, wire(ethertype_ipv6), jump(8, label_ipv6)),
        Insn.ja(jump(9, label_pass)),
        // 10: IPv4.
        Insn.ldx(.byte, .r5, .r2, ipv4_version_offset),
        Insn.jne(.r5, ipv4_version_and_length, jump(11, label_pass)),
        Insn.ldx(.byte, .r5, .r2, ipv4_protocol_offset),
        Insn.jne(.r5, protocol_udp, jump(13, label_pass)),
        Insn.ldx(.half_word, .r5, .r2, ipv4_destination_port_offset),
        Insn.jne(.r5, port_wire, jump(15, label_pass)),
        Insn.ja(jump(16, label_redirect)),
        // 17: IPv6, whose header is longer, so the bound is checked again.
        Insn.mov(.r4, .r2),
        Insn.add(.r4, ipv6_frame_bytes_min),
        Insn.jgt(.r4, .r3, jump(19, label_pass)),
        Insn.ldx(.byte, .r5, .r2, ipv6_next_header_offset),
        Insn.jne(.r5, protocol_udp, jump(21, label_pass)),
        Insn.ldx(.half_word, .r5, .r2, ipv6_destination_port_offset),
        Insn.jne(.r5, port_wire, jump(23, label_pass)),
        // 24: bpf_redirect_map(map, rx_queue_index, XDP_PASS). The low bits of the flags are the
        // action when the queue has no socket in the map.
        Insn.ldx(.word, .r2, .r6, context_rx_queue_index),
        Insn.ld_map_fd1(.r1, map),
        Insn.ld_map_fd2(map),
        Insn.mov(.r3, xdp_pass),
        Insn.call(.redirect_map),
        Insn.exit(),
        // 30: pass the frame to the kernel's stack.
        Insn.mov(.r0, xdp_pass),
        Insn.exit(),
    };
}

/// Why a bpf(2) call failed: the command and the errno, for the report.
pub const Refusal = struct {
    call: []const u8 = "",
    errno: linux.E = .SUCCESS,
};

fn refuse(refusal: *Refusal, call: []const u8, errno: linux.E) error{Refused} {
    refusal.* = .{ .call = call, .errno = errno };
    return error.Refused;
}

/// Makes the XSKMAP, whose key is a queue and whose value an AF_XDP socket.
pub fn create_map(refusal: *Refusal) error{Refused}!linux.fd_t {
    var attribute = BPF.Attr{ .map_create = std.mem.zeroes(BPF.MapCreateAttr) };
    attribute.map_create.map_type = @intFromEnum(BPF.MapType.xskmap);
    attribute.map_create.key_size = @sizeOf(u32);
    attribute.map_create.value_size = @sizeOf(u32);
    attribute.map_create.max_entries = map_entries;
    const result = linux.bpf(.map_create, &attribute, @sizeOf(BPF.MapCreateAttr));
    const errno = linux.errno(result);
    if (errno != .SUCCESS) return refuse(refusal, "BPF_MAP_CREATE", errno);
    return @intCast(result);
}

/// Loads `instructions` as an XDP program. On a refusal the verifier's log, when it wrote one,
/// is in `log`.
pub fn load(
    instructions: []const Insn,
    log: *[log_bytes]u8,
    refusal: *Refusal,
) error{Refused}!linux.fd_t {
    const first = load_with_log(instructions, null);
    if (linux.errno(first) == .SUCCESS) return @intCast(first);
    // Load once more with the log on, so the report can say what the verifier refused.
    log[0] = 0;
    const second = load_with_log(instructions, log);
    const errno = linux.errno(second);
    if (errno == .SUCCESS) return @intCast(second);
    return refuse(refusal, "BPF_PROG_LOAD", errno);
}

fn load_with_log(instructions: []const Insn, log: ?*[log_bytes]u8) usize {
    var attribute = BPF.Attr{ .prog_load = std.mem.zeroes(BPF.ProgLoadAttr) };
    attribute.prog_load.prog_type = @intFromEnum(BPF.ProgType.xdp);
    attribute.prog_load.insns = @intFromPtr(instructions.ptr);
    attribute.prog_load.insn_cnt = @intCast(instructions.len);
    attribute.prog_load.license = @intFromPtr(license.ptr);
    attribute.prog_load.expected_attach_type = attach_type_xdp;
    if (log) |buffer| {
        attribute.prog_load.log_level = 1;
        attribute.prog_load.log_size = log_bytes;
        attribute.prog_load.log_buf = @intFromPtr(buffer);
    }
    return linux.bpf(.prog_load, &attribute, @sizeOf(BPF.ProgLoadAttr));
}

/// Attaches `program` to the device `ifindex` through a link. The kernel detaches it when the
/// last descriptor of the link closes, so a process that dies leaves no program on the device.
pub fn attach(
    program: linux.fd_t,
    ifindex: u32,
    mode: Mode,
    refusal: *Refusal,
) error{Refused}!linux.fd_t {
    var attribute = BPF.Attr{ .link_create = std.mem.zeroes(BPF.LinkCreateAttr) };
    attribute.link_create.prog_fd = program;
    attribute.link_create.target_fd = @intCast(ifindex);
    attribute.link_create.attach_type = attach_type_xdp;
    attribute.link_create.flags = @intFromEnum(mode);
    const result = linux.bpf(.link_create, &attribute, @sizeOf(BPF.LinkCreateAttr));
    const errno = linux.errno(result);
    if (errno != .SUCCESS) return refuse(refusal, "BPF_LINK_CREATE", errno);
    return @intCast(result);
}

/// Puts the socket `socket` in the map at `queue`, so the program redirects that queue's frames.
pub fn insert(map: linux.fd_t, queue: u32, socket: linux.fd_t, refusal: *Refusal) !void {
    const value: u32 = @intCast(socket);
    var attribute = BPF.Attr{ .map_elem = std.mem.zeroes(BPF.MapElemAttr) };
    attribute.map_elem.map_fd = map;
    attribute.map_elem.key = @intFromPtr(&queue);
    attribute.map_elem.result = .{ .value = @intFromPtr(&value) };
    const result = linux.bpf(.map_update_elem, &attribute, @sizeOf(BPF.MapElemAttr));
    const errno = linux.errno(result);
    if (errno != .SUCCESS) return refuse(refusal, "BPF_MAP_UPDATE_ELEM", errno);
}

const testing = std.testing;

test "every jump of the program lands on its label" {
    const program = assemble(4433, 3);
    const jumps = [_]struct { at: usize, to: usize }{
        .{ .at = 5, .to = label_pass },      .{ .at = 7, .to = label_ipv4 },
        .{ .at = 8, .to = label_ipv6 },      .{ .at = 9, .to = label_pass },
        .{ .at = 16, .to = label_redirect }, .{ .at = 19, .to = label_pass },
        .{ .at = 23, .to = label_pass },
    };
    for (jumps) |entry| {
        const target = @as(isize, @intCast(entry.at)) + 1 + program[entry.at].off;
        try testing.expectEqual(@as(isize, @intCast(entry.to)), target);
    }
    try testing.expectEqual(@as(u8, BPF.EXIT | BPF.JMP), program[label_pass + 1].code);
}

test "the port is compared as it is on the wire, high byte first" {
    const program = assemble(0x1151, 3);
    for ([_]usize{ label_ipv4 + 5, label_redirect - 1 }) |index| {
        // `ldxh` reads two bytes in the host's order, so the constant's bytes in memory must be
        // the port's bytes as the frame holds them.
        const value: u16 = @intCast(program[index].imm);
        try testing.expectEqualSlices(u8, &.{ 0x11, 0x51 }, std.mem.asBytes(&value));
    }
}

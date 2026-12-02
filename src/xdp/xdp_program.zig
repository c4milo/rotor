//! The XDP program of a `Device`, written as BPF instructions with no compiler and no library
//! (decision 36, alternative 5). For each frame it reads the UDP destination port of IPv4 with no
//! options and no fragment, or of IPv6 with no extension header, and looks the port up in the
//! device's map of ports. A frame of a port in the map goes to the AF_XDP socket of the receive
//! queue it came in on, through the XSKMAP. Every other frame, and a frame of a queue with no
//! socket, goes to the kernel's stack, which keeps ARP and every other port working.
//!
//! It is the program of `tools/xdp_probe_program.zig`, which the verifier took on 2026-12-02, with
//! two changes: the map of ports in place of one constant, and the check of the IPv4 fragment
//! bits, without which a later fragment's payload would be read as a port.
const std = @import("std");
const assert = std.debug.assert;
const BPF = std.os.linux.BPF;
const Insn = BPF.Insn;
const headers = @import("xdp_headers.zig");

/// `XDP_PASS`, the action that hands a frame to the kernel's stack (uapi linux/bpf.h).
pub const xdp_pass = 2;

/// The offsets of `struct xdp_md`, the program's context (uapi linux/bpf.h).
const context_data = 0;
const context_data_end = 4;
const context_rx_queue_index = 16;

/// The bytes of the shortest frame each family can carry UDP in.
const ipv4_frame_bytes_min = headers.ethernet_bytes + headers.ipv4_bytes + headers.udp_bytes;
const ipv6_frame_bytes_min = headers.ethernet_bytes + headers.ipv6_bytes + headers.udp_bytes;

/// The offsets the program reads, from the start of the frame.
const ipv4_first_byte = headers.ethernet_bytes;
const ipv4_flags = headers.ethernet_bytes + headers.ipv4_flags;
const ipv4_protocol = headers.ethernet_bytes + headers.ipv4_protocol;
const ipv4_destination_port = headers.ethernet_bytes + headers.ipv4_bytes + headers.udp_destination_port;
const ipv6_next_header = headers.ethernet_bytes + headers.ipv6_next_header;
const ipv6_destination_port = headers.ethernet_bytes + headers.ipv6_bytes + headers.udp_destination_port;

/// Bytes below the frame pointer where the program puts the port it looks up: a `u16`, in a slot
/// of 8 bytes, so the key is aligned.
const key_stack_bytes = 8;

/// Instructions in the program, and the indexes its jumps land on.
pub const instruction_count = 40;
const label_ipv4: i16 = 10;
const label_ipv6: i16 = 19;
const label_lookup: i16 = 25;
const label_pass: i16 = 38;

/// The parts of an instruction's code byte: its class, and within the jump class, its operation.
const class_mask = 0x07;
const operation_mask = 0xf0;

/// A 16-bit field as `ldxh` reads it from the frame on this host: the field's value in network
/// order, which is what the program compares with.
fn wire(value: u16) i32 {
    return std.mem.nativeToBig(u16, value);
}

/// Whether `instruction` jumps: of the jump class, and neither a call nor an exit.
fn is_jump(instruction: Insn) bool {
    if (instruction.code & class_mask != BPF.JMP) return false;
    const operation = instruction.code & operation_mask;
    return operation != BPF.CALL and operation != BPF.EXIT;
}

/// Each jump of `program` holds the index of the instruction it lands on in `off` while the program
/// is written. This turns it into the offset the kernel reads: from the instruction after the jump.
fn resolve(program: []Insn) void {
    for (program, 0..) |*instruction, index| {
        if (!is_jump(instruction.*)) continue;
        const target: usize = @intCast(instruction.off);
        assert(target > index);
        assert(target < program.len);
        instruction.off = @intCast(target - index - 1);
    }
}

/// Writes the program over the map of ports `ports` and the XSKMAP `sockets`.
pub fn assemble(ports: std.os.linux.fd_t, sockets: std.os.linux.fd_t) [instruction_count]Insn {
    assert(ports >= 0 and sockets >= 0);
    assert(ports != sockets);
    var program: [instruction_count]Insn = .{
        // 0: keep the context, and load the frame's start and end.
        Insn.mov(.r6, .r1),
        Insn.ldx(.word, .r2, .r6, context_data),
        Insn.ldx(.word, .r3, .r6, context_data_end),
        Insn.mov(.r4, .r2),
        Insn.add(.r4, ipv4_frame_bytes_min),
        Insn.jgt(.r4, .r3, label_pass),
        Insn.ldx(.half_word, .r5, .r2, headers.ethertype_offset),
        Insn.jeq(.r5, wire(headers.ethertype_ipv4), label_ipv4),
        Insn.jeq(.r5, wire(headers.ethertype_ipv6), label_ipv6),
        Insn.ja(label_pass),
        // 10: IPv4 with no options, no fragment, and UDP.
        Insn.ldx(.byte, .r5, .r2, ipv4_first_byte),
        Insn.jne(.r5, headers.ipv4_version_and_length, label_pass),
        Insn.ldx(.half_word, .r5, .r2, ipv4_flags),
        Insn.alu_and(.r5, wire(headers.ipv4_fragment_bits)),
        Insn.jne(.r5, 0, label_pass),
        Insn.ldx(.byte, .r5, .r2, ipv4_protocol),
        Insn.jne(.r5, headers.protocol_udp, label_pass),
        Insn.ldx(.half_word, .r5, .r2, ipv4_destination_port),
        Insn.ja(label_lookup),
        // 19: IPv6, whose header is longer, so the bound is checked again.
        Insn.mov(.r4, .r2),
        Insn.add(.r4, ipv6_frame_bytes_min),
        Insn.jgt(.r4, .r3, label_pass),
        Insn.ldx(.byte, .r5, .r2, ipv6_next_header),
        Insn.jne(.r5, headers.protocol_udp, label_pass),
        Insn.ldx(.half_word, .r5, .r2, ipv6_destination_port),
        // 25: look the port up, as the frame holds it, in the map of ports.
        Insn.stx(.half_word, .r10, -key_stack_bytes, .r5),
        Insn.ld_map_fd1(.r1, ports),
        Insn.ld_map_fd2(ports),
        Insn.mov(.r2, .r10),
        Insn.add(.r2, -key_stack_bytes),
        Insn.call(.map_lookup_elem),
        Insn.jeq(.r0, 0, label_pass),
        // 32: bpf_redirect_map(sockets, rx_queue_index, XDP_PASS). The low bits of the flags are the
        // action when the queue has no socket in the map.
        Insn.ldx(.word, .r2, .r6, context_rx_queue_index),
        Insn.ld_map_fd1(.r1, sockets),
        Insn.ld_map_fd2(sockets),
        Insn.mov(.r3, xdp_pass),
        Insn.call(.redirect_map),
        Insn.exit(),
        // 38: pass the frame to the kernel's stack.
        Insn.mov(.r0, xdp_pass),
        Insn.exit(),
    };
    resolve(&program);
    return program;
}

/// The key of `port` in the map of ports: its two bytes as a frame holds them.
pub fn port_key(port: u16) [@sizeOf(u16)]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(u16, port));
}

const testing = std.testing;

test "every jump of the program lands on its label" {
    const program = assemble(3, 4);
    const jumps = [_]struct { at: usize, to: i16 }{
        .{ .at = 5, .to = label_pass },  .{ .at = 7, .to = label_ipv4 },
        .{ .at = 8, .to = label_ipv6 },  .{ .at = 9, .to = label_pass },
        .{ .at = 11, .to = label_pass }, .{ .at = 14, .to = label_pass },
        .{ .at = 16, .to = label_pass }, .{ .at = 18, .to = label_lookup },
        .{ .at = 21, .to = label_pass }, .{ .at = 23, .to = label_pass },
        .{ .at = 31, .to = label_pass },
    };
    for (jumps) |entry| {
        try testing.expect(is_jump(program[entry.at]));
        const target = @as(isize, @intCast(entry.at)) + 1 + program[entry.at].off;
        try testing.expectEqual(@as(isize, entry.to), target);
    }
    // The calls and the exits are left as they were.
    try testing.expect(!is_jump(program[30]) and !is_jump(program[36]) and !is_jump(program[37]));
    try testing.expectEqual(@as(i16, 0), program[30].off);
    // Both paths end with an exit, and each label's instruction is the one its comment names.
    try testing.expectEqual(@as(u8, BPF.JMP | BPF.EXIT), program[label_pass - 1].code);
    try testing.expectEqual(@as(u8, BPF.JMP | BPF.EXIT), program[label_pass + 1].code);
    try testing.expectEqual(@as(i32, headers.ipv4_version_and_length), program[label_ipv4 + 1].imm);
}

test "the program compares the frame's fields as they are on the wire, high byte first" {
    const program = assemble(3, 4);
    // ethertypes, then the fragment mask.
    const fields = [_]struct { index: usize, bytes: [2]u8 }{
        .{ .index = 7, .bytes = .{ 0x08, 0x00 } },
        .{ .index = 8, .bytes = .{ 0x86, 0xdd } },
        .{ .index = 13, .bytes = .{ 0x3f, 0xff } },
    };
    for (fields) |field| {
        const value: u16 = @intCast(program[field.index].imm);
        try testing.expectEqualSlices(u8, &field.bytes, std.mem.asBytes(&value));
    }
    try testing.expectEqualSlices(u8, &.{ 0x11, 0x51 }, &port_key(4433));
}

test "the program reads the offsets of each header" {
    const program = assemble(3, 4);
    try testing.expectEqual(@as(i16, 20), program[12].off);
    try testing.expectEqual(@as(i16, 23), program[15].off);
    try testing.expectEqual(@as(i16, 36), program[17].off);
    try testing.expectEqual(@as(i16, 20), program[22].off);
    try testing.expectEqual(@as(i16, 56), program[24].off);
    try testing.expectEqual(@as(i32, 42), program[4].imm);
    try testing.expectEqual(@as(i32, 62), program[20].imm);
    try testing.expectEqual(@as(i32, 16), program[32].off);
}

test "the lookup names the map of ports, and the redirect names the XSKMAP" {
    const program = assemble(3, 4);
    try testing.expectEqual(@as(i32, 3), program[26].imm);
    try testing.expectEqual(@as(i32, 4), program[33].imm);
}

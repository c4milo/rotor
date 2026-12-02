//! Tests of `xdp_headers.zig` and `xdp_headers_write.zig`: each family written and read back, the
//! reply path, every codepoint, and each refusal of `read` from one frame changed in one place.
const std = @import("std");
const testing = std.testing;
const core = @import("core");
const headers = @import("xdp_headers.zig");
const write_module = @import("xdp_headers_write.zig");
const checksum = @import("xdp_checksum.zig");

const Address = core.Address;
const Path = write_module.Path;

const client_hardware = [_]u8{ 0x02, 0, 0, 0, 0, 0x22 };
const server_hardware = [_]u8{ 0x02, 0, 0, 0, 0, 0x11 };
const client_v4 = Address.ipv4(.{ 10, 77, 0, 2 }, 5000);
const server_v4 = Address.ipv4(.{ 10, 77, 0, 1 }, 4433);
const client_v6 = Address.ipv6(.{ 0xfd, 0x77 } ++ [_]u8{0} ** 13 ++ .{2}, 5000, 0);
const server_v6 = Address.ipv6(.{ 0xfd, 0x77 } ++ [_]u8{0} ** 13 ++ .{1}, 4433, 0);
const payload = "rotor xdp headers";

/// A frame from `client` to `server` carrying `payload`, marked with `ecn`.
fn frame_from_client(buffer: []u8, family: Address.Family, ecn: core.datagram.Ecn) []u8 {
    const client = if (family == .ipv4) client_v4 else client_v6;
    const server = if (family == .ipv4) server_v4 else server_v6;
    const path: Path = .{
        .destination_hardware = server_hardware,
        .source_hardware = client_hardware,
        .outbound = .{
            .peer = server,
            .local = client,
            .segment_bytes = 0,
            .ecn = ecn,
            .flags = .{ .peer = true, .local = true, .ecn = true },
        },
    };
    const offset = write_module.payload_offset(family);
    @memcpy(buffer[offset..][0..payload.len], payload);
    const len = write_module.write(buffer, &path, payload.len);
    return buffer[0..len];
}

fn expect_datagram(frame: []const u8) !headers.Datagram {
    return switch (headers.read(frame)) {
        .datagram => |datagram| datagram,
        .refused => |refusal| {
            std.debug.print("refused: {t}\n", .{refusal});
            return error.Refused;
        },
    };
}

fn expect_refused(expected: headers.Refusal, frame: []const u8) !void {
    switch (headers.read(frame)) {
        .datagram => return error.NotRefused,
        .refused => |refusal| try testing.expectEqual(expected, refusal),
    }
}

test "a frame written for each family reads back with its addresses, ports and payload" {
    for ([_]Address.Family{ .ipv4, .ipv6 }) |family| {
        var buffer: [256]u8 = undefined;
        const frame = frame_from_client(&buffer, family, .ect0);
        try testing.expectEqual(@as(usize, write_module.payload_offset(family) + payload.len), frame.len);
        const datagram = try expect_datagram(frame);
        const client = if (family == .ipv4) client_v4 else client_v6;
        const server = if (family == .ipv4) server_v4 else server_v6;
        try testing.expectEqual(client, datagram.received.peer);
        try testing.expectEqual(server, datagram.received.local);
        try testing.expect(datagram.received.flags.local and datagram.received.flags.ecn);
        try testing.expectEqual(core.datagram.Ecn.ect0, datagram.received.ecn);
        try testing.expectEqualSlices(u8, &client_hardware, &datagram.source_hardware);
        try testing.expectEqualSlices(u8, &server_hardware, &datagram.destination_hardware);
        try testing.expectEqualStrings(payload, datagram.payload(frame));
    }
}

test "every codepoint survives a write and a read, in both families" {
    for ([_]Address.Family{ .ipv4, .ipv6 }) |family| {
        for ([_]core.datagram.Ecn{ .not_ect, .ect1, .ect0, .ce }) |ecn| {
            var buffer: [256]u8 = undefined;
            const datagram = try expect_datagram(frame_from_client(&buffer, family, ecn));
            try testing.expectEqual(ecn, datagram.received.ecn);
        }
    }
}

test "a reply goes back to the sender, from the address and port it was sent to" {
    for ([_]Address.Family{ .ipv4, .ipv6 }) |family| {
        var buffer: [256]u8 = undefined;
        const frame = frame_from_client(&buffer, family, .ce);
        const request = try expect_datagram(frame);
        const path = Path.reply_to(&request);
        // The reply writes over the request, with a payload of another length.
        const answer = "ok";
        @memcpy(buffer[request.payload_offset..][0..answer.len], answer);
        const len = write_module.write(&buffer, &path, answer.len);
        const reply = try expect_datagram(buffer[0..len]);
        try testing.expectEqual(request.received.local, reply.received.peer);
        try testing.expectEqual(request.received.peer, reply.received.local);
        try testing.expectEqualSlices(u8, &request.source_hardware, &reply.destination_hardware);
        try testing.expectEqualSlices(u8, &request.destination_hardware, &reply.source_hardware);
        // `reply_to` sends unmarked, whatever the request carried.
        try testing.expectEqual(core.datagram.Ecn.not_ect, reply.received.ecn);
        try testing.expectEqualStrings(answer, reply.payload(buffer[0..len]));
    }
}

test "an IPv4 datagram carries no fragment, the hop limit, and checksums that hold" {
    var buffer: [256]u8 = undefined;
    const frame = frame_from_client(&buffer, .ipv4, .not_ect);
    const ip = frame[headers.ethernet_bytes..];
    try testing.expectEqual(@as(u16, headers.ipv4_dont_fragment), headers.read16(ip, headers.ipv4_flags));
    try testing.expectEqual(@as(u8, 64), ip[headers.ipv4_time_to_live]);
    try testing.expectEqual(checksum.all_ones, checksum.sum(0, ip[0..headers.ipv4_bytes]));
}

test "padding after the datagram is not part of it" {
    var buffer: [256]u8 = @splat(0xee);
    const frame = frame_from_client(&buffer, .ipv4, .not_ect);
    const padded = buffer[0 .. frame.len + 9];
    const datagram = try expect_datagram(padded);
    try testing.expectEqualStrings(payload, datagram.payload(padded));
}

test "an IPv4 datagram with no UDP checksum is taken, and an IPv6 one is refused" {
    var buffer: [256]u8 = undefined;
    const frame = frame_from_client(&buffer, .ipv4, .not_ect);
    std.mem.writeInt(u16, frame[headers.ethernet_bytes + headers.ipv4_bytes + headers.udp_checksum ..][0..2], 0, .big);
    _ = try expect_datagram(frame);
    var buffer6: [256]u8 = undefined;
    const frame6 = frame_from_client(&buffer6, .ipv6, .not_ect);
    std.mem.writeInt(u16, frame6[headers.ethernet_bytes + headers.ipv6_bytes + headers.udp_checksum ..][0..2], 0, .big);
    try expect_refused(.no_udp_checksum, frame6);
}

test "read refuses what is not IP, or too short for its headers" {
    var buffer: [256]u8 = undefined;
    const frame = frame_from_client(&buffer, .ipv4, .not_ect);
    try expect_refused(.not_ip, frame[0 .. headers.ethernet_bytes - 1]);
    try expect_refused(.truncated, frame[0 .. headers.ethernet_bytes + headers.ipv4_bytes - 1]);
    // ARP.
    std.mem.writeInt(u16, frame[headers.ethertype_offset..][0..2], 0x0806, .big);
    try expect_refused(.not_ip, frame);
    // An IPv4 type over a header whose version is 6.
    _ = frame_from_client(&buffer, .ipv4, .not_ect);
    frame[headers.ethernet_bytes] = 0x65;
    try expect_refused(.not_ip, frame);
    const frame6 = frame_from_client(&buffer, .ipv6, .not_ect);
    try expect_refused(.truncated, frame6[0 .. headers.ethernet_bytes + headers.ipv6_bytes - 1]);
    frame6[headers.ethernet_bytes] = 0x45;
    try expect_refused(.not_ip, frame6);
}

test "read refuses IPv4 options and fragments" {
    var buffer: [256]u8 = undefined;
    var frame = frame_from_client(&buffer, .ipv4, .not_ect);
    frame[headers.ethernet_bytes] = 0x46;
    try expect_refused(.ipv4_options, frame);
    for ([_]u16{ 0x2000, 0x0001, 0x1fff }) |bits| {
        frame = frame_from_client(&buffer, .ipv4, .not_ect);
        std.mem.writeInt(u16, frame[headers.ethernet_bytes + headers.ipv4_flags ..][0..2], bits, .big);
        try expect_refused(.fragment, frame);
    }
}

test "read refuses a protocol other than UDP, and UDP behind an IPv6 extension header" {
    var buffer: [256]u8 = undefined;
    const frame = frame_from_client(&buffer, .ipv4, .not_ect);
    frame[headers.ethernet_bytes + headers.ipv4_protocol] = 6;
    try expect_refused(.not_udp, frame);
    const frame6 = frame_from_client(&buffer, .ipv6, .not_ect);
    // A hop-by-hop options header.
    frame6[headers.ethernet_bytes + headers.ipv6_next_header] = 0;
    try expect_refused(.not_udp, frame6);
}

test "read refuses lengths that do not fit the frame or each other" {
    var buffer: [256]u8 = undefined;
    var frame = frame_from_client(&buffer, .ipv4, .not_ect);
    // The frame ends before the IPv4 total length does.
    try expect_refused(.truncated, frame[0 .. frame.len - 1]);
    // A UDP length one byte short of the datagram.
    frame = frame_from_client(&buffer, .ipv4, .not_ect);
    const udp_length = headers.ethernet_bytes + headers.ipv4_bytes + headers.udp_length;
    std.mem.writeInt(u16, frame[udp_length..][0..2], headers.udp_bytes + payload.len - 1, .big);
    try expect_refused(.truncated, frame);
    // An IPv4 total length too short to hold UDP's header.
    frame = frame_from_client(&buffer, .ipv4, .not_ect);
    std.mem.writeInt(u16, frame[headers.ethernet_bytes + headers.ipv4_total_length ..][0..2], headers.ipv4_bytes + 4, .big);
    try expect_refused(.truncated, frame);
    const frame6 = frame_from_client(&buffer, .ipv6, .not_ect);
    try expect_refused(.truncated, frame6[0 .. frame6.len - 1]);
}

test "read refuses a header checksum and a UDP checksum that do not hold" {
    var buffer: [256]u8 = undefined;
    var frame = frame_from_client(&buffer, .ipv4, .not_ect);
    frame[headers.ethernet_bytes + headers.ipv4_time_to_live] -= 1;
    try expect_refused(.header_checksum, frame);
    for ([_]Address.Family{ .ipv4, .ipv6 }) |family| {
        frame = frame_from_client(&buffer, family, .not_ect);
        frame[frame.len - 1] ^= 1;
        try expect_refused(.udp_checksum, frame);
    }
}

test "a checksum that sums to 0 is written as all ones" {
    var buffer: [256]u8 = undefined;
    _ = frame_from_client(&buffer, .ipv4, .not_ect);
    const offset = write_module.payload_offset(.ipv4);
    const udp_checksum = offset - headers.udp_bytes + headers.udp_checksum;
    // Set the first payload word so that the datagram sums to all ones with its checksum at 0.
    std.mem.writeInt(u16, buffer[offset..][0..2], 0, .big);
    const path: Path = .{
        .destination_hardware = server_hardware,
        .source_hardware = client_hardware,
        .outbound = .{ .peer = server_v4, .local = client_v4, .segment_bytes = 0, .ecn = .not_ect, .flags = .{ .peer = true, .local = true } },
    };
    _ = write_module.write(&buffer, &path, payload.len);
    const stated = std.mem.readInt(u16, buffer[udp_checksum..][0..2], .big);
    // Undo the checksum's share: the sum with the field at 0, then make the payload cancel it.
    const sum_with_field_zero = checksum.complement(stated);
    std.mem.writeInt(u16, buffer[offset..][0..2], checksum.complement(sum_with_field_zero), .big);
    const len = write_module.write(&buffer, &path, payload.len);
    try testing.expectEqual(checksum.all_ones, std.mem.readInt(u16, buffer[udp_checksum..][0..2], .big));
    _ = try expect_datagram(buffer[0..len]);
}

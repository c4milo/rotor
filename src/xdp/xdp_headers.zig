//! The headers of a frame an AF_XDP socket received: Ethernet, then IPv4 with no options or IPv6
//! with no extension header, then UDP (decision 36, ruling 2). `read` checks each and hands over
//! what the datagram carries, in decision 15's `Received`, so a caller reads one type from both
//! paths. `xdp_headers_write.zig` writes them.
//!
//! The XDP program redirects the frames of a port whose shape it can see. It reads no length and
//! no checksum, so a frame that reaches here may still be cut short or corrupt: `read` refuses it
//! with the reason, and the caller drops it and counts the reason.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const constants = @import("constants.zig");
const checksum = @import("xdp_checksum.zig");

const Address = core.Address;
const Received = core.datagram.Received;
const Ecn = core.datagram.Ecn;

pub const HardwareAddress = [constants.hardware_address_bytes]u8;

// Ethernet (IEEE 802.3): two hardware addresses, then the type of what follows.
pub const ethernet_bytes = 14;
pub const destination_hardware_offset = 0;
pub const source_hardware_offset = 6;
pub const ethertype_offset = 12;
pub const ethertype_ipv4 = 0x0800;
pub const ethertype_ipv6 = 0x86DD;

// IPv4 (RFC 791, section 3.1), each offset from the start of the IP header.
pub const ipv4_bytes = 20;
pub const ipv4_version = 4;
/// Version 4 and a header of five 32-bit words: an IPv4 header with no options.
pub const ipv4_version_and_length = 0x45;
pub const ipv4_type_of_service = 1;
pub const ipv4_total_length = 2;
pub const ipv4_identification = 4;
pub const ipv4_flags = 6;
pub const ipv4_time_to_live = 8;
pub const ipv4_protocol = 9;
pub const ipv4_checksum = 10;
pub const ipv4_source = 12;
pub const ipv4_destination = 16;
/// The "more fragments" flag and the fragment offset: a datagram with either set is a fragment.
pub const ipv4_fragment_bits = 0x3FFF;
/// The "don't fragment" flag, which every datagram a `Queue` writes carries (decision 15 asks the
/// kernel the same of a datagram socket).
pub const ipv4_dont_fragment = 0x4000;

// IPv6 (RFC 8200, section 3), each offset from the start of the IP header.
pub const ipv6_bytes = 40;
pub const ipv6_version = 6;
/// The low 16 bits of the flow label, after the version, the traffic class and its first 4 bits.
pub const ipv6_flow_label_low = 2;
pub const ipv6_payload_length = 4;
pub const ipv6_next_header = 6;
pub const ipv6_hop_limit = 7;
pub const ipv6_source = 8;
pub const ipv6_destination = 24;
/// The shift that brings the version down from the high four bits of an IP header's first byte,
/// in IPv4 and in IPv6.
pub const ipv6_version_shift = 4;
/// The traffic class spans the first two bytes, four bits each side of the boundary.
pub const ipv6_traffic_class_shift = 4;

// UDP (RFC 768), each offset from the start of the UDP header.
pub const udp_bytes = 8;
pub const udp_source_port = 0;
pub const udp_destination_port = 2;
pub const udp_length = 4;
pub const udp_checksum = 6;
pub const protocol_udp = 17;

/// The two low bits of the IPv4 type of service and the IPv6 traffic class (RFC 3168, section 5).
pub const ecn_mask = 0x3;

/// Why `read` refused a frame.
pub const Refusal = enum {
    /// Neither IPv4 nor IPv6, or a frame too short for its Ethernet header.
    not_ip,
    /// An IPv4 header with options, which the XDP program passes and a forged frame may carry.
    ipv4_options,
    /// An IPv4 fragment: only the kernel reassembles.
    fragment,
    /// Not UDP, or UDP behind an IPv6 extension header.
    not_udp,
    /// A length that does not fit the frame or the header around it.
    truncated,
    /// An IPv4 header checksum that does not hold (RFC 791, section 3.1).
    header_checksum,
    /// A UDP checksum that is not 0 and does not hold: RFC 1122, section 4.1.3.4, asks a host to
    /// discard the datagram (recalled; rotor holds no copy of the RFC).
    udp_checksum,
    /// A UDP datagram over IPv6 with no checksum, which RFC 8200, section 8.1, refuses.
    no_udp_checksum,
};

/// A datagram a frame carries.
pub const Datagram = struct {
    /// Where it came from, the address it was sent to, and its codepoint. Unlike a socket's,
    /// `local.port` is the port it was sent to, which a reply sends from.
    received: Received,
    /// The frame's hardware addresses: its sender's and the device's.
    source_hardware: HardwareAddress,
    destination_hardware: HardwareAddress,
    /// Where the datagram's bytes start in the frame, and how many there are.
    payload_offset: u16,
    payload_len: u16,

    /// The datagram's bytes in `frame`, the frame `read` was given.
    pub fn payload(datagram: *const Datagram, frame: []const u8) []const u8 {
        assert(datagram.payload_offset + datagram.payload_len <= frame.len);
        return frame[datagram.payload_offset..][0..datagram.payload_len];
    }
};

pub const Read = union(enum) { datagram: Datagram, refused: Refusal };

pub fn read16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..@sizeOf(u16)], .big);
}

/// Reads the headers of `frame`.
pub fn read(frame: []const u8) Read {
    if (frame.len < ethernet_bytes) return .{ .refused = .not_ip };
    const ip = frame[ethernet_bytes..];
    const shape = switch (read16(frame, ethertype_offset)) {
        ethertype_ipv4 => read_ipv4(ip),
        ethertype_ipv6 => read_ipv6(ip),
        else => return .{ .refused = .not_ip },
    };
    const found = switch (shape) {
        .found => |found| found,
        .refused => |refusal| return .{ .refused = refusal },
    };
    var datagram: Datagram = .{
        .received = found.received,
        .source_hardware = frame[source_hardware_offset..][0..constants.hardware_address_bytes].*,
        .destination_hardware = frame[destination_hardware_offset..][0..constants.hardware_address_bytes].*,
        .payload_offset = @intCast(ethernet_bytes + found.udp_offset + udp_bytes),
        .payload_len = found.payload_len,
    };
    assert(datagram.payload_offset + datagram.payload_len <= frame.len);
    datagram.received.flags = .{ .local = true, .ecn = true };
    return .{ .datagram = datagram };
}

/// What the IP layer found: the addresses and the codepoint, where UDP starts, and its payload.
const Found = struct { received: Received, udp_offset: u16, payload_len: u16 };
const Shape = union(enum) { found: Found, refused: Refusal };

fn read_ipv4(ip: []const u8) Shape {
    if (ip.len < ipv4_bytes) return .{ .refused = .truncated };
    if (ip[0] >> ipv6_version_shift != ipv4_version) return .{ .refused = .not_ip };
    if (ip[0] != ipv4_version_and_length) return .{ .refused = .ipv4_options };
    if (read16(ip, ipv4_flags) & ipv4_fragment_bits != 0) return .{ .refused = .fragment };
    if (ip[ipv4_protocol] != protocol_udp) return .{ .refused = .not_udp };
    const total = read16(ip, ipv4_total_length);
    // The total length covers the IP header, and the frame may carry padding after it.
    if (total < ipv4_bytes + udp_bytes or total > ip.len) return .{ .refused = .truncated };
    if (checksum.sum(0, ip[0..ipv4_bytes]) != checksum.all_ones) return .{ .refused = .header_checksum };
    const udp = ip[ipv4_bytes..total];
    const pseudo = pseudo_sum(ip[ipv4_source..][0..Address.ipv4_bytes], ip[ipv4_destination..][0..Address.ipv4_bytes], udp);
    const payload_len = switch (read_udp(udp, pseudo, .ipv4)) {
        .payload_len => |len| len,
        .refused => |refusal| return .{ .refused = refusal },
    };
    const received: Received = .{
        .peer = Address.ipv4(ip[ipv4_source..][0..Address.ipv4_bytes].*, read16(udp, udp_source_port)),
        .local = Address.ipv4(ip[ipv4_destination..][0..Address.ipv4_bytes].*, read16(udp, udp_destination_port)),
        .segment_bytes = 0,
        .ecn = @enumFromInt(ip[ipv4_type_of_service] & ecn_mask),
        .flags = .{},
    };
    return .{ .found = .{ .received = received, .udp_offset = ipv4_bytes, .payload_len = payload_len } };
}

fn read_ipv6(ip: []const u8) Shape {
    if (ip.len < ipv6_bytes) return .{ .refused = .truncated };
    if (ip[0] >> ipv6_version_shift != ipv6_version) return .{ .refused = .not_ip };
    // An extension header, a fragment's among them, comes before UDP and is not read.
    if (ip[ipv6_next_header] != protocol_udp) return .{ .refused = .not_udp };
    const payload = read16(ip, ipv6_payload_length);
    if (payload < udp_bytes or ipv6_bytes + payload > ip.len) return .{ .refused = .truncated };
    const udp = ip[ipv6_bytes..][0..payload];
    const pseudo = pseudo_sum(ip[ipv6_source..][0..Address.ipv6_bytes], ip[ipv6_destination..][0..Address.ipv6_bytes], udp);
    const payload_len = switch (read_udp(udp, pseudo, .ipv6)) {
        .payload_len => |len| len,
        .refused => |refusal| return .{ .refused = refusal },
    };
    // The traffic class is the low four bits of the first byte and the high four of the second.
    const traffic_class = (ip[0] << ipv6_traffic_class_shift) | (ip[1] >> ipv6_traffic_class_shift);
    const received: Received = .{
        .peer = Address.ipv6(ip[ipv6_source..][0..Address.ipv6_bytes].*, read16(udp, udp_source_port), 0),
        .local = Address.ipv6(ip[ipv6_destination..][0..Address.ipv6_bytes].*, read16(udp, udp_destination_port), 0),
        .segment_bytes = 0,
        .ecn = @enumFromInt(traffic_class & ecn_mask),
        .flags = .{},
    };
    return .{ .found = .{ .received = received, .udp_offset = ipv6_bytes, .payload_len = payload_len } };
}

/// The sum of the pseudo-header the UDP checksum covers: the two addresses, the protocol and the
/// UDP length (RFC 768 for IPv4, RFC 8200, section 8.1, for IPv6). The protocol and the length are
/// words of the sum in either family, so their order does not change it.
pub fn pseudo_sum(source: []const u8, destination: []const u8, udp: []const u8) u16 {
    assert(source.len == destination.len);
    const start: u32 = protocol_udp + @as(u32, @intCast(udp.len));
    return checksum.sum(checksum.sum(start, source), destination);
}

const Udp = union(enum) { payload_len: u16, refused: Refusal };

/// Checks the UDP header of `udp`, which holds the datagram and nothing after it, and returns the
/// bytes of its payload.
fn read_udp(udp: []const u8, pseudo: u16, family: Address.Family) Udp {
    if (udp.len < udp_bytes) return .{ .refused = .truncated };
    const len = read16(udp, udp_length);
    // The UDP length must be the datagram's: shorter than the IP payload leaves bytes that belong
    // to neither, and longer reads past it (RFC 768).
    if (len != udp.len) return .{ .refused = .truncated };
    const stated = read16(udp, udp_checksum);
    if (stated == 0) {
        // IPv4 lets a sender compute no checksum (RFC 768); IPv6 does not (RFC 8200, section 8.1).
        return if (family == .ipv4) .{ .payload_len = len - udp_bytes } else .{ .refused = .no_udp_checksum };
    }
    if (checksum.sum(pseudo, udp) != checksum.all_ones) return .{ .refused = .udp_checksum };
    return .{ .payload_len = len - udp_bytes };
}

test {
    _ = @import("xdp_headers_test.zig");
}

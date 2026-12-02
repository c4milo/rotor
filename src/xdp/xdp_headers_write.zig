//! Writes the headers of a frame an AF_XDP socket sends: Ethernet, then IPv4 or IPv6, then UDP,
//! in front of a payload the caller already put in the frame (decision 36, ruling 2). rotor looks
//! up no neighbour and no route: `Path` names each layer's addresses, and `Path.reply_to` takes
//! them from a datagram that arrived, which is all a server's answer needs.
//!
//! Every field is written, and both checksums are computed here (decision 36, "Checksums"): a
//! frame that reaches the device carries whatever its bytes say.
const std = @import("std");
const assert = std.debug.assert;
const core = @import("core");
const constants = @import("constants.zig");
const checksum = @import("xdp_checksum.zig");
const headers = @import("xdp_headers.zig");

const Address = core.Address;
const Outbound = core.datagram.Outbound;
const Datagram = headers.Datagram;
const HardwareAddress = headers.HardwareAddress;

/// Where a frame goes at each layer.
pub const Path = struct {
    /// The next hop's hardware address, and the device's own.
    destination_hardware: HardwareAddress,
    source_hardware: HardwareAddress,
    /// Where the datagram goes and the address it comes from, each with its port, and its
    /// codepoint, as decision 15's `Outbound` names them. `flags.peer` and `flags.local` are set;
    /// without `flags.ecn` the datagram is not marked.
    outbound: Outbound,

    /// The path of the reply to `datagram`: back to its sender's hardware address and port, from
    /// the address and the port it was sent to, unmarked.
    pub fn reply_to(datagram: *const Datagram) Path {
        assert(datagram.received.flags.local);
        return .{
            .destination_hardware = datagram.source_hardware,
            .source_hardware = datagram.destination_hardware,
            .outbound = Outbound.reply_to(&datagram.received),
        };
    }
};

/// Where a datagram's payload starts in a frame of `family`.
pub fn payload_offset(family: Address.Family) u16 {
    const ip_bytes: u16 = switch (family) {
        .ipv4 => headers.ipv4_bytes,
        .ipv6 => headers.ipv6_bytes,
    };
    return headers.ethernet_bytes + ip_bytes + headers.udp_bytes;
}

/// The most payload bytes a frame of `constants.frame_bytes` holds after its headers.
pub fn payload_len_max(family: Address.Family) u16 {
    return @intCast(constants.frame_bytes - payload_offset(family));
}

fn write16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..@sizeOf(u16)], value, .big);
}

/// Writes the headers in front of a payload of `payload_len` bytes, which already sits at
/// `payload_offset` of `frame`, and returns the frame's length.
pub fn write(frame: []u8, path: *const Path, payload_len: u16) u16 {
    const family = path.outbound.peer.family;
    assert(path.outbound.flags.peer and path.outbound.flags.local);
    assert(path.outbound.local.family == family);
    const offset = payload_offset(family);
    assert(payload_len <= payload_len_max(family));
    assert(offset + payload_len <= frame.len);

    frame[headers.destination_hardware_offset..][0..constants.hardware_address_bytes].* = path.destination_hardware;
    frame[headers.source_hardware_offset..][0..constants.hardware_address_bytes].* = path.source_hardware;
    const ecn: u8 = if (path.outbound.flags.ecn) @intFromEnum(path.outbound.ecn) else 0;
    const ip = frame[headers.ethernet_bytes..];
    const udp_len: u16 = headers.udp_bytes + payload_len;
    const pseudo = switch (family) {
        .ipv4 => write_ipv4(frame, ip, &path.outbound, ecn, udp_len),
        .ipv6 => write_ipv6(frame, ip, &path.outbound, ecn, udp_len),
    };
    const udp = frame[offset - headers.udp_bytes ..][0..udp_len];
    write16(udp, headers.udp_source_port, path.outbound.local.port);
    write16(udp, headers.udp_destination_port, path.outbound.peer.port);
    write16(udp, headers.udp_length, udp_len);
    write16(udp, headers.udp_checksum, 0);
    const sum = checksum.complement(checksum.sum(pseudo, udp));
    // A sum of 0 is sent as all ones, because a checksum of 0 says that there is none (RFC 768).
    write16(udp, headers.udp_checksum, if (sum == 0) checksum.all_ones else sum);
    return offset + payload_len;
}

/// Writes an IPv4 header with no options, which may not be fragmented (RFC 791, section 3.1), and
/// returns the sum of its pseudo-header.
fn write_ipv4(frame: []u8, ip: []u8, outbound: *const Outbound, ecn: u8, udp_len: u16) u16 {
    write16(frame, headers.ethertype_offset, headers.ethertype_ipv4);
    ip[0] = headers.ipv4_version_and_length;
    ip[headers.ipv4_type_of_service] = ecn;
    write16(ip, headers.ipv4_total_length, headers.ipv4_bytes + udp_len);
    // A datagram that may not be fragmented needs no identification (RFC 6864, section 4.1).
    write16(ip, headers.ipv4_identification, 0);
    write16(ip, headers.ipv4_flags, headers.ipv4_dont_fragment);
    ip[headers.ipv4_time_to_live] = constants.hop_limit;
    ip[headers.ipv4_protocol] = headers.protocol_udp;
    write16(ip, headers.ipv4_checksum, 0);
    const source = ip[headers.ipv4_source..][0..Address.ipv4_bytes];
    const destination = ip[headers.ipv4_destination..][0..Address.ipv4_bytes];
    source.* = outbound.local.bytes[0..Address.ipv4_bytes].*;
    destination.* = outbound.peer.bytes[0..Address.ipv4_bytes].*;
    write16(ip, headers.ipv4_checksum, checksum.complement(checksum.sum(0, ip[0..headers.ipv4_bytes])));
    return headers.pseudo_sum(source, destination, ip[headers.ipv4_bytes..][0..udp_len]);
}

/// Writes an IPv6 header with no extension header and a flow label of 0 (RFC 8200, section 3),
/// and returns the sum of its pseudo-header.
fn write_ipv6(frame: []u8, ip: []u8, outbound: *const Outbound, ecn: u8, udp_len: u16) u16 {
    write16(frame, headers.ethertype_offset, headers.ethertype_ipv6);
    // The traffic class holds the codepoint alone, so its high four bits, in the first byte, are 0.
    ip[0] = headers.ipv6_version << headers.ipv6_version_shift;
    ip[1] = ecn << headers.ipv6_traffic_class_shift;
    write16(ip, headers.ipv6_flow_label_low, 0);
    write16(ip, headers.ipv6_payload_length, udp_len);
    ip[headers.ipv6_next_header] = headers.protocol_udp;
    ip[headers.ipv6_hop_limit] = constants.hop_limit;
    const source = ip[headers.ipv6_source..][0..Address.ipv6_bytes];
    const destination = ip[headers.ipv6_destination..][0..Address.ipv6_bytes];
    source.* = outbound.local.bytes;
    destination.* = outbound.peer.bytes;
    return headers.pseudo_sum(source, destination, ip[headers.ipv6_bytes..][0..udp_len]);
}

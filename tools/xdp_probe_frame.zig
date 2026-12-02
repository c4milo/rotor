//! The frames tools/xdp_probe.zig reads and writes: Ethernet, IPv4 with no options, and UDP.
//!
//! A reply is the received frame changed in place: the two hardware addresses, the two IP
//! addresses and the two ports change places. That needs no table of neighbours and no route,
//! because the received frame already names the peer at every layer. The exchange keeps both
//! checksums: each is a one's complement sum, and a sum does not depend on the order of its terms.
//!
//! The reply's UDP checksum is computed again all the same. A sender on the same host leaves it
//! partial when its device offers checksum offload, as a veth device does: the kernel's stack
//! trusts such a frame, and AF_XDP hands over its bytes as they are. The probe found it on
//! 2026-12-02, when the peer's stack counted each reply under InCsumErrors and read none.
const std = @import("std");
const assert = std.debug.assert;

const hardware_address_bytes = 6;
const ip_address_bytes = 4;
const port_bytes = 2;

const destination_hardware_offset = 0;
const source_hardware_offset = 6;
const ethertype_offset = 12;
const ipv4_version_offset = 14;
const ipv4_protocol_offset = 23;
const ipv4_checksum_offset = 24;
const ipv4_source_offset = 26;
const ipv4_destination_offset = 30;
const udp_source_port_offset = 34;
const udp_destination_port_offset = 36;
const udp_length_offset = 38;
const udp_checksum_offset = 40;

/// The bytes of the three headers in front of the payload.
pub const headers_bytes = 42;

const ipv4_header_bytes = 20;
const udp_header_bytes = 8;
const ethertype_ipv4 = 0x0800;
const ipv4_version_and_length = 0x45;
const protocol_udp = 17;

/// A one's complement sum with every bit set: what a sum that covers its own checksum gives.
const all_ones: u16 = 0xffff;

fn read16(frame: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, frame[offset..][0..port_bytes], .big);
}

fn write16(frame: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, frame[offset..][0..port_bytes], value, .big);
}

/// The UDP payload of `frame`, or null when the frame is not Ethernet, IPv4 with no options and
/// UDP, or when the UDP length does not fit in the frame.
pub fn payload(frame: []const u8) ?[]const u8 {
    if (frame.len < headers_bytes) return null;
    if (read16(frame, ethertype_offset) != ethertype_ipv4) return null;
    if (frame[ipv4_version_offset] != ipv4_version_and_length) return null;
    if (frame[ipv4_protocol_offset] != protocol_udp) return null;
    const udp_len = read16(frame, udp_length_offset);
    if (udp_len < udp_header_bytes) return null;
    const payload_len = udp_len - udp_header_bytes;
    if (headers_bytes + payload_len > frame.len) return null;
    return frame[headers_bytes..][0..payload_len];
}

/// The destination port of a frame `payload` accepted.
pub fn destination_port(frame: []const u8) u16 {
    assert(payload(frame) != null);
    return read16(frame, udp_destination_port_offset);
}

fn exchange(frame: []u8, first: usize, second: usize, comptime len: usize) void {
    var held: [len]u8 = undefined;
    @memcpy(&held, frame[first..][0..len]);
    @memcpy(frame[first..][0..len], frame[second..][0..len]);
    @memcpy(frame[second..][0..len], &held);
}

/// Makes a frame `payload` accepted into its reply, in place. The checksums keep their values.
pub fn make_reply(frame: []u8) void {
    assert(payload(frame) != null);
    exchange(frame, destination_hardware_offset, source_hardware_offset, hardware_address_bytes);
    exchange(frame, ipv4_source_offset, ipv4_destination_offset, ip_address_bytes);
    exchange(frame, udp_source_port_offset, udp_destination_port_offset, port_bytes);
}

/// The one's complement sum of `bytes` as 16-bit words, added to `start`, folded to 16 bits
/// (RFC 1071). An odd last byte counts as the high byte of a word.
fn sum(start: u32, bytes: []const u8) u16 {
    var total: u64 = start;
    var index: usize = 0;
    while (index < bytes.len) : (index += port_bytes) {
        const high: u64 = bytes[index];
        const low: u64 = if (index + 1 < bytes.len) bytes[index + 1] else 0;
        total += high << 8 | low;
    }
    while (total > all_ones) total = (total & all_ones) + (total >> 16);
    return @intCast(total);
}

/// The sum the UDP checksum covers: RFC 768's pseudo-header and the datagram, as long as its
/// length field says, so padding after it does not count.
fn udp_sum(frame: []const u8) u16 {
    const udp_len = read16(frame, udp_length_offset);
    const addresses = frame[ipv4_source_offset..][0 .. 2 * ip_address_bytes];
    const pseudo = sum(protocol_udp + @as(u32, udp_len), addresses);
    return sum(pseudo, frame[udp_source_port_offset..][0..udp_len]);
}

fn header_sum(frame: []const u8) u16 {
    return sum(0, frame[ipv4_version_offset..][0..ipv4_header_bytes]);
}

/// Whether both checksums of a frame `payload` accepted hold: each sum, its checksum included,
/// is all ones. A UDP checksum of 0 means that the sender computed none, which IPv4 allows.
pub fn checksums_hold(frame: []const u8) bool {
    assert(payload(frame) != null);
    if (header_sum(frame) != all_ones) return false;
    return read16(frame, udp_checksum_offset) == 0 or udp_sum(frame) == all_ones;
}

/// Computes the UDP checksum of a frame `payload` accepted, in place. A sum of 0 goes on the wire
/// as all ones, because 0 says that there is no checksum (RFC 768).
pub fn seal(frame: []u8) void {
    assert(payload(frame) != null);
    write16(frame, udp_checksum_offset, 0);
    const checksum = ~udp_sum(frame);
    write16(frame, udp_checksum_offset, if (checksum == 0) all_ones else checksum);
}

const testing = std.testing;

/// A frame from 10.77.0.2:5000 to 10.77.0.1:4433 with the payload "hi". Both checksums are 0
/// here, and `with_checksums` writes them.
const sample = [_]u8{
    0x02, 0, 0, 0, 0, 1, 0x02, 0, 0, 0, 0, 2, 0x08, 0x00, // Ethernet
    0x45, 0, 0, 30, 0, 0, 0x40, 0, 64, 17, 0, 0, // IPv4, first 12 bytes
    10, 77, 0, 2, 10, 77, 0, 1, // IPv4 addresses
    0x13, 0x88, 0x11, 0x51, 0, 10, 0, 0, // UDP
    'h',  'i',
};

fn with_checksums(frame: []u8) void {
    write16(frame, ipv4_checksum_offset, ~header_sum(frame));
    seal(frame);
}

test "the payload of a frame, and none of a frame that is not UDP" {
    try testing.expectEqualStrings("hi", payload(&sample).?);
    try testing.expectEqual(@as(u16, 4433), destination_port(&sample));
    var other = sample;
    other[ipv4_protocol_offset] = 6;
    try testing.expectEqual(null, payload(&other));
    other = sample;
    other[udp_length_offset + 1] = 200;
    try testing.expectEqual(null, payload(&other));
}

test "a reply frame goes back to its sender, and its checksums still hold" {
    var original = sample;
    with_checksums(&original);
    try testing.expect(checksums_hold(&original));
    var frame = original;
    make_reply(&frame);
    try testing.expectEqualSlices(u8, original[6..12], frame[0..6]);
    try testing.expectEqualSlices(u8, original[30..34], frame[26..30]);
    try testing.expectEqual(@as(u16, 5000), destination_port(&frame));
    try testing.expect(checksums_hold(&frame));
    make_reply(&frame);
    try testing.expectEqualSlices(u8, &original, &frame);
}

test "a checksum that does not hold is seen, and seal makes it hold" {
    var frame = sample;
    with_checksums(&frame);
    frame[headers_bytes] ^= 1;
    try testing.expect(!checksums_hold(&frame));
    seal(&frame);
    try testing.expect(checksums_hold(&frame));
}

test "a partial checksum, as a sender with offload leaves it, does not hold" {
    var frame = sample;
    with_checksums(&frame);
    // An offloading sender writes the sum of the pseudo-header alone, and the device the rest.
    const addresses = frame[ipv4_source_offset..][0 .. 2 * ip_address_bytes];
    const pseudo = protocol_udp + @as(u32, read16(&frame, udp_length_offset));
    write16(&frame, udp_checksum_offset, sum(pseudo, addresses));
    try testing.expect(!checksums_hold(&frame));
}

test "a checksum that computes to 0 goes out as all ones" {
    var frame = sample;
    with_checksums(&frame);
    // Choose the payload so that the datagram sums to all ones, whose checksum is 0.
    write16(&frame, headers_bytes, 0);
    write16(&frame, udp_checksum_offset, 0);
    write16(&frame, headers_bytes, ~udp_sum(&frame));
    seal(&frame);
    try testing.expectEqual(all_ones, read16(&frame, udp_checksum_offset));
}

test "padding after the datagram does not count in the UDP checksum" {
    var padded: [sample.len + 4]u8 = @splat(0xee);
    @memcpy(padded[0..sample.len], &sample);
    with_checksums(&padded);
    var plain = sample;
    with_checksums(&plain);
    try testing.expectEqualSlices(u8, &plain, padded[0..sample.len]);
}

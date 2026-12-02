//! The Internet checksum of RFC 1071: the one's complement of the one's complement sum of 16-bit
//! words. IPv4's header carries one (RFC 791), and UDP's covers a pseudo-header of the IP addresses
//! and the datagram (RFC 768 for IPv4, RFC 8200, section 8.1, for IPv6).
//!
//! This is the plain version, a word at a time. Row C31 of `docs/costs.md` measures it before any
//! faster form is written (decision 36, "What it costs").
const std = @import("std");
const assert = std.debug.assert;

/// A sum with every bit set: what a sum that covers its own checksum gives when the checksum holds.
pub const all_ones: u16 = 0xffff;

/// Bytes of one word of the sum.
const word_bytes = 2;
const bits_per_byte = 8;
const word_bits = 16;

/// The most bytes one call sums: an IP datagram's longest length. Their words sum to less than
/// 2^32, so a `u32` holds the sum before it is folded.
pub const bytes_max: usize = std.math.maxInt(u16);

/// Adds the bytes of `bytes`, read as big-endian 16-bit words, to `start`, and folds the carries
/// back in (RFC 1071, section 2). An odd last byte is the high byte of a word whose low byte is 0.
/// The result is the sum, not its complement.
pub fn sum(start: u32, bytes: []const u8) u16 {
    assert(bytes.len <= bytes_max);
    assert(start <= std.math.maxInt(u16) * word_bytes);
    var total: u32 = start;
    var index: usize = 0;
    while (index + word_bytes <= bytes.len) : (index += word_bytes) {
        total += std.mem.readInt(u16, bytes[index..][0..word_bytes], .big);
    }
    if (index < bytes.len) total += @as(u32, bytes[index]) << bits_per_byte;
    // Two folds suffice: the first leaves at most 0x1fffe, and the second at most 0xffff.
    total = (total & all_ones) + (total >> word_bits);
    total = (total & all_ones) + (total >> word_bits);
    return @intCast(total);
}

/// The value a checksum field holds for data that sums to `total` with the field at 0.
pub fn complement(total: u16) u16 {
    return ~total;
}

const testing = std.testing;

test "the sum of RFC 1071's example" {
    // RFC 1071, section 3: the words 0001, f203, f4f5 and f6f7 sum to ddf2, whose complement is
    // the checksum 220d.
    const bytes = [_]u8{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 };
    try testing.expectEqual(@as(u16, 0xddf2), sum(0, &bytes));
    try testing.expectEqual(@as(u16, 0x220d), complement(sum(0, &bytes)));
}

test "an odd last byte counts as a high byte, and a start is added" {
    try testing.expectEqual(@as(u16, 0xab00), sum(0, &.{0xab}));
    try testing.expectEqual(@as(u16, 0x0102 + 0x0300 + 5), sum(5, &.{ 0x01, 0x02, 0x03 }));
}

test "data that holds its own checksum sums to all ones" {
    var bytes = [_]u8{ 0x45, 0x00, 0x00, 0x1e, 0x12, 0x34, 0x40, 0x00, 0x40, 0x11, 0, 0 };
    const checksum = complement(sum(0, &bytes));
    std.mem.writeInt(u16, bytes[10..12], checksum, .big);
    try testing.expectEqual(all_ones, sum(0, &bytes));
}

test "the carries fold back in, twice when the first fold carries" {
    // 0xffff + 0xffff = 0x1fffe, which folds once to 0xffff.
    try testing.expectEqual(all_ones, sum(0, &.{ 0xff, 0xff, 0xff, 0xff }));
    // 0xffff + 0x0002 = 0x10001, which folds once to 0x0002.
    try testing.expectEqual(@as(u16, 0x0002), sum(0xffff, &.{ 0x00, 0x02 }));
    // 0x10000 + 0xffff = 0x1ffff. The first fold gives 0x10000, and only the second gives 1.
    try testing.expectEqual(@as(u16, 1), sum(0x10000, &.{ 0xff, 0xff }));
}

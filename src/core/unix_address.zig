//! `UnixAddress`, the path of a Unix stream socket (decision 37). It is a type of its own, apart
//! from `Address`: a path takes more than 100 bytes, and two `Address`es are part of each datagram's
//! metadata, which stays small.
//!
//! It names no kernel type (decision 1). Each backend writes the kernel's form from it.
const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");

pub const UnixAddress = struct {
    /// The path, then zeros. The last byte is always 0.
    bytes: [constants.unix_path_bytes_max + 1]u8,
    /// The bytes of the path, at least 1 and at most `constants.unix_path_bytes_max`.
    len: u8,

    /// `PathTooLong`: more than `constants.unix_path_bytes_max` bytes, which is the kernel's limit.
    /// `PathInvalid`: no bytes, or a zero byte. Linux gives a path that starts with a zero byte
    /// another meaning, a name in no filesystem, which macOS lacks and rotor does not carry.
    pub const InitError = error{ PathTooLong, PathInvalid };

    /// Copies `socket_path`, so the caller's bytes are free again at the return.
    pub fn init(socket_path: []const u8) InitError!UnixAddress {
        if (socket_path.len > constants.unix_path_bytes_max) return error.PathTooLong;
        if (socket_path.len == 0) return error.PathInvalid;
        if (std.mem.findScalar(u8, socket_path, 0) != null) return error.PathInvalid;
        var address: UnixAddress = .{ .bytes = @splat(0), .len = @intCast(socket_path.len) };
        @memcpy(address.bytes[0..socket_path.len], socket_path);
        assert(address.bytes[address.len] == 0);
        return address;
    }

    pub fn path(address: *const UnixAddress) [:0]const u8 {
        assert(address.len >= 1);
        assert(address.len <= constants.unix_path_bytes_max);
        return address.bytes[0..address.len :0];
    }
};

comptime {
    assert(constants.unix_path_bytes_max <= std.math.maxInt(u8));
}

const testing = std.testing;

test "a path comes back as it was given, up to the longest one" {
    const longest: [constants.unix_path_bytes_max]u8 = @splat('p');
    for ([_][]const u8{ "s", "/run/server.sock", &longest }) |given| {
        const address = try UnixAddress.init(given);
        try testing.expectEqualStrings(given, address.path());
        try testing.expect(std.mem.allEqual(u8, address.bytes[given.len..], 0));
    }
}

test "a path that is too long, empty or holds a zero byte is refused" {
    const too_long: [constants.unix_path_bytes_max + 1]u8 = @splat('p');
    try testing.expectError(error.PathTooLong, UnixAddress.init(&too_long));
    for ([_][]const u8{ "", "\x00name", "/run/a\x00b", "/run/a\x00" }) |given| {
        try testing.expectError(error.PathInvalid, UnixAddress.init(given));
    }
}

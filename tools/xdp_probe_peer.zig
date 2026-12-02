//! The kernel UDP sockets of tools/xdp_probe.zig: the peer, which lives in another network
//! namespace at the far end of the veth pair, and the two sockets on the probe's own side.
//!
//! The peer must be in another namespace. A datagram from one address of a host to another of the
//! same host goes over the loopback device and never crosses the veth pair, so no XDP program
//! would see it. A socket keeps the namespace it was made in, so the probe enters the peer's
//! namespace, makes the socket, and goes back.
const std = @import("std");
const linux = std.os.linux;
const assert = std.debug.assert;

/// The namespace the probe started in, under /proc.
const own_namespace = "/proc/self/ns/net";

/// Opens `path` and returns its descriptor.
fn open(path: [*:0]const u8) !linux.fd_t {
    const result = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(result) != .SUCCESS) return error.OpenFailed;
    return @intCast(result);
}

fn enter(namespace: linux.fd_t) !void {
    const result = linux.setns(namespace, linux.CLONE.NEWNET);
    if (linux.errno(result) != .SUCCESS) return error.SetnsFailed;
}

/// An IPv4 address and port, in network order, as `sockaddr.in` holds them.
pub const Endpoint = struct {
    address: u32,
    port: u16,

    fn socket_address(endpoint: Endpoint) linux.sockaddr.in {
        return .{ .port = std.mem.nativeToBig(u16, endpoint.port), .addr = endpoint.address };
    }
};

/// Opens a UDP socket bound to `endpoint` in the current namespace.
pub fn open_udp(endpoint: Endpoint) !linux.fd_t {
    const created = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(created) != .SUCCESS) return error.SocketFailed;
    const fd: linux.fd_t = @intCast(created);
    errdefer _ = linux.close(fd);
    const address = endpoint.socket_address();
    const bound = linux.bind(fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
    if (linux.errno(bound) != .SUCCESS) return error.BindFailed;
    return fd;
}

/// Opens a UDP socket bound to `endpoint` in the namespace at `namespace_path`, and comes back to
/// the probe's own namespace.
pub fn open_udp_in(namespace_path: [*:0]const u8, endpoint: Endpoint) !linux.fd_t {
    const own = try open(own_namespace);
    defer _ = linux.close(own);
    const peer = try open(namespace_path);
    defer _ = linux.close(peer);
    try enter(peer);
    const opened = open_udp(endpoint);
    try enter(own);
    return opened;
}

/// Sends `bytes` as one datagram to `to`.
pub fn send(fd: linux.fd_t, to: Endpoint, bytes: []const u8) !void {
    const address = to.socket_address();
    const address_len = @sizeOf(linux.sockaddr.in);
    const result = linux.sendto(fd, bytes.ptr, bytes.len, 0, @ptrCast(&address), address_len);
    if (linux.errno(result) != .SUCCESS) return error.SendFailed;
    assert(result == bytes.len);
}

/// Receives one datagram into `buffer` within `timeout_ms`, or returns null when none came.
pub fn receive(fd: linux.fd_t, buffer: []u8, timeout_ms: i32) !?[]u8 {
    var watched = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const polled = linux.poll(&watched, watched.len, timeout_ms);
    if (linux.errno(polled) != .SUCCESS) return error.PollFailed;
    if (polled == 0) return null;
    const result = linux.recvfrom(fd, buffer.ptr, buffer.len, linux.MSG.DONTWAIT, null, null);
    if (linux.errno(result) != .SUCCESS) return error.ReceiveFailed;
    return buffer[0..result];
}

/// Parses dotted IPv4 text into network order.
pub fn parse_address(text: []const u8) !u32 {
    var bytes: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&bytes) |*byte| {
        const part = parts.next() orelse return error.BadAddress;
        byte.* = try std.fmt.parseInt(u8, part, 10);
    }
    if (parts.next() != null) return error.BadAddress;
    return @bitCast(bytes);
}

const testing = std.testing;

test "an address parses into network order" {
    const address = try parse_address("10.77.0.2");
    try testing.expectEqualSlices(u8, &.{ 10, 77, 0, 2 }, std.mem.asBytes(&address));
    try testing.expectError(error.BadAddress, parse_address("10.77.0"));
    try testing.expectError(error.BadAddress, parse_address("10.77.0.2.1"));
}

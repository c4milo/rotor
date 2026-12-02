//! The network the AF_XDP scenarios of `conformance_xdp.zig` run on, which each scenario makes for
//! itself (decision 36, step 3). The scenario's thread moves to a network namespace of its own, the
//! near one, and a second namespace holds the peer, so a datagram the peer sends crosses a veth
//! pair and is not delivered over the loopback device. Nothing comes from the container's image,
//! as for every executable of the Linux gate: the pair, its addresses and its links are made with
//! rtnetlink, and the checksum offload with the ethtool ioctl.
//!
//! `close` moves the thread back to the namespace it started in. Each namespace then has no
//! reference left, and the kernel removes it and the pair with it.
//!
//! The first `unshare` answers EPERM without `CAP_SYS_ADMIN`, and the scenario then skips: that is
//! `zig build test` as a user, and every container of the Linux gate but the privileged one. That
//! container sets `required_variable`, and there the refusal fails the scenario, so a run that lost
//! its capabilities cannot pass by skipping all of them.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const core = @import("core");

pub const near_name = "rxdn0";
pub const far_name = "rxdn1";
pub const near_address = [_]u8{ 10, 79, 0, 1 };
pub const far_address = [_]u8{ 10, 79, 0, 2 };
const prefix_bits = 24;

/// The environment variable that turns a refused namespace into a failure (`tools/linux_test.sh`).
pub const required_variable = "ROTOR_CONFORMANCE_XDP";

/// The bytes of the longest rtnetlink message a scenario sends: the request that makes the pair.
const message_bytes_max = 256;
const answer_bytes_max = 1024;

// rtnetlink's numbers, which std does not name (uapi linux/if_link.h, linux/veth.h, linux/if_addr.h).
const ifla_ifname = 3;
const ifla_linkinfo = 18;
const ifla_net_ns_fd = 28;
const ifla_info_kind = 1;
const ifla_info_data = 2;
const veth_info_peer = 1;
const ifa_address = 1;
const ifa_local = 2;
const nlmsg_error = 2;
/// The fixed part of an address request, which std does not declare (uapi linux/if_addr.h).
const ifaddrmsg = extern struct { family: u8, prefixlen: u8, flags: u8, scope: u8, index: u32 };
/// `ETHTOOL_STXCSUM`, which turns a device's transmit checksum offload on or off (uapi
/// linux/ethtool.h).
const ethtool_set_transmit_checksum = 0x17;

/// What a scenario's network holds.
pub const Network = struct {
    /// The namespace the thread started in, and the two it made.
    original: core.Descriptor,
    near: core.Descriptor,
    far: core.Descriptor,
    /// The near end's device index, in the near namespace.
    ifindex: u32,
    /// A UDP socket of the far namespace, bound to `far_address` and `port`.
    peer: core.Descriptor,

    pub const Options = struct {
        /// The peer's port.
        peer_port: u16,
        /// Whether the far end keeps its transmit checksum offload, under which a sender on the
        /// same host leaves the UDP checksum partial (decision 36, "Checksums").
        offload: bool = false,
    };

    /// Makes the namespaces and the pair, and leaves the thread in the near namespace. Fails with
    /// `error.SkipZigTest` where the process may not make a namespace.
    pub fn open(network: *Network, options: Options) !void {
        if (builtin.os.tag != .linux) return error.SkipZigTest;
        const original = try open_namespace();
        errdefer close_descriptor(original);
        switch (linux.errno(linux.unshare(linux.CLONE.NEWNET))) {
            .SUCCESS => {},
            .PERM => return if (std.testing.environ.getPosix(required_variable) == null)
                error.SkipZigTest
            else
                error.NamespaceRefused,
            else => return error.UnshareFailed,
        }
        errdefer enter(original) catch unreachable;
        const near = try open_namespace();
        errdefer close_descriptor(near);
        try check(linux.unshare(linux.CLONE.NEWNET));
        const far = try open_namespace();
        errdefer close_descriptor(far);
        try enter(near);
        // The near namespace makes both ends, and the request moves the far end to `far`.
        try make_pair(far);
        const ifindex = try index_of(near_name);
        try set_up(near_name, &near_address);
        try enter(far);
        try set_transmit_checksum(far_name, options.offload);
        try set_up(far_name, &far_address);
        const peer = try open_udp(&far_address, options.peer_port);
        errdefer close_descriptor(peer);
        try enter(near);
        network.* = .{ .original = original, .near = near, .far = far, .ifindex = ifindex, .peer = peer };
    }

    /// Closes the peer and moves the thread back to the namespace it started in.
    pub fn close(network: *Network) void {
        close_descriptor(network.peer);
        enter(network.original) catch unreachable;
        close_descriptor(network.near);
        close_descriptor(network.far);
        close_descriptor(network.original);
        network.* = undefined;
    }

    /// The near address with `port`, in rotor's type.
    pub fn local(port: u16) core.Address {
        return core.Address.ipv4(near_address, port);
    }

    /// The peer's address with its port, in rotor's type.
    pub fn remote(port: u16) core.Address {
        return core.Address.ipv4(far_address, port);
    }

    /// Sends `bytes` from the peer to the near address and `port`.
    pub fn send(network: *const Network, port: u16, bytes: []const u8) !void {
        const to: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(near_address) };
        const sent = linux.sendto(network.peer, bytes.ptr, bytes.len, 0, @ptrCast(&to), @sizeOf(linux.sockaddr.in));
        try check(sent);
        assert(sent == bytes.len);
    }
};

/// Receives one datagram at `socket` within `timeout_ms`, or returns null when none came.
pub fn receive(socket: core.Descriptor, buffer: []u8, timeout_ms: i32) !?[]u8 {
    var watched = [_]linux.pollfd{.{ .fd = socket, .events = linux.POLL.IN, .revents = 0 }};
    const polled = linux.poll(&watched, watched.len, timeout_ms);
    try check(polled);
    if (polled == 0) return null;
    const result = linux.recvfrom(socket, buffer.ptr, buffer.len, linux.MSG.DONTWAIT, null, null);
    try check(result);
    return buffer[0..result];
}

fn check(result: usize) !void {
    if (linux.errno(result) != .SUCCESS) return error.SystemCallFailed;
}

fn close_descriptor(descriptor: core.Descriptor) void {
    _ = linux.close(descriptor);
}

/// The network namespace of the calling thread.
fn open_namespace() !core.Descriptor {
    const result = linux.open("/proc/thread-self/ns/net", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    try check(result);
    return @intCast(result);
}

fn enter(namespace: core.Descriptor) !void {
    try check(linux.setns(namespace, linux.CLONE.NEWNET));
}

fn open_udp(address: *const [4]u8, port: u16) !core.Descriptor {
    const created = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    try check(created);
    const socket: core.Descriptor = @intCast(created);
    errdefer close_descriptor(socket);
    const bound_to: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(address.*) };
    try check(linux.bind(socket, @ptrCast(&bound_to), @sizeOf(linux.sockaddr.in)));
    return socket;
}

/// One rtnetlink request, built in place: its header, its fixed part and its attributes, each
/// padded to 4 bytes.
const Message = struct {
    bytes: [message_bytes_max]u8 align(4) = @splat(0),
    len: usize = @sizeOf(linux.nlmsghdr),

    fn init(kind: linux.NetlinkMessageType, flags: u16) Message {
        var message: Message = .{};
        const header: *linux.nlmsghdr = @ptrCast(&message.bytes);
        header.* = .{ .len = 0, .type = kind, .flags = linux.NLM_F_REQUEST | linux.NLM_F_ACK | flags, .seq = 1, .pid = 0 };
        return message;
    }

    fn put(message: *Message, bytes: []const u8) void {
        assert(message.len + bytes.len <= message.bytes.len);
        @memcpy(message.bytes[message.len..][0..bytes.len], bytes);
        message.len = std.mem.alignForward(usize, message.len + bytes.len, linux.rtattr.ALIGNTO);
    }

    /// An attribute: its 4-byte header, whose length counts the payload and not the padding, then
    /// the payload.
    fn attribute(message: *Message, kind: u16, payload: []const u8) void {
        const header: [2]u16 = .{ @intCast(@sizeOf(linux.rtattr) + payload.len), kind };
        message.put(std.mem.asBytes(&header));
        message.put(payload);
    }

    /// Opens a nested attribute, which `end` closes.
    fn begin(message: *Message, kind: u16) usize {
        const start = message.len;
        const header: [2]u16 = .{ 0, kind };
        message.put(std.mem.asBytes(&header));
        return start;
    }

    fn end(message: *Message, start: usize) void {
        const len: u16 = @intCast(message.len - start);
        std.mem.writeInt(u16, message.bytes[start..][0..2], len, builtin.cpu.arch.endian());
    }

    fn finish(message: *Message) []const u8 {
        const header: *linux.nlmsghdr = @ptrCast(&message.bytes);
        header.len = @intCast(message.len);
        return message.bytes[0..message.len];
    }
};

/// Sends `message` on a new rtnetlink socket of the current namespace, and requires the kernel's
/// acknowledgement to carry no error.
fn request(message: *Message) !void {
    const created = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.ROUTE);
    try check(created);
    const socket: core.Descriptor = @intCast(created);
    defer close_descriptor(socket);
    const bytes = message.finish();
    const kernel: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
    try check(linux.sendto(socket, bytes.ptr, bytes.len, 0, @ptrCast(&kernel), @sizeOf(linux.sockaddr.nl)));
    var answer: [answer_bytes_max]u8 align(4) = undefined;
    const received = linux.recvfrom(socket, &answer, answer.len, 0, null, null);
    try check(received);
    if (received < @sizeOf(linux.nlmsghdr) + @sizeOf(i32)) return error.ShortAnswer;
    const header: *const linux.nlmsghdr = @ptrCast(&answer);
    if (@intFromEnum(header.type) != nlmsg_error) return error.NoAcknowledgement;
    const code = std.mem.readInt(i32, answer[@sizeOf(linux.nlmsghdr)..][0..4], builtin.cpu.arch.endian());
    if (code != 0) return error.RequestRefused;
}

fn name_bytes(comptime name: []const u8) []const u8 {
    return name ++ "\x00";
}

/// Makes the veth pair in the current namespace, with its far end in `far`.
fn make_pair(far: core.Descriptor) !void {
    var message = Message.init(.RTM_NEWLINK, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
    const link: linux.ifinfomsg = .{ .family = linux.AF.UNSPEC, .type = 0, .index = 0, .flags = 0, .change = 0 };
    message.put(std.mem.asBytes(&link));
    message.attribute(ifla_ifname, name_bytes(near_name));
    const info = message.begin(ifla_linkinfo);
    message.attribute(ifla_info_kind, name_bytes("veth"));
    const data = message.begin(ifla_info_data);
    const peer = message.begin(veth_info_peer);
    message.put(std.mem.asBytes(&link));
    message.attribute(ifla_ifname, name_bytes(far_name));
    const namespace: u32 = @intCast(far);
    message.attribute(ifla_net_ns_fd, std.mem.asBytes(&namespace));
    message.end(peer);
    message.end(data);
    message.end(info);
    try request(&message);
}

/// The index of the device `name` in the current namespace.
fn index_of(comptime name: []const u8) !u32 {
    const created = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    try check(created);
    const socket: core.Descriptor = @intCast(created);
    defer close_descriptor(socket);
    var request_block = std.mem.zeroes(linux.ifreq);
    @memcpy(request_block.ifrn.name[0..name.len], name);
    try check(linux.ioctl(socket, linux.SIOCGIFINDEX, @intFromPtr(&request_block)));
    return @intCast(request_block.ifru.ivalue);
}

/// Gives the device `name` of the current namespace its address, and sets it up.
fn set_up(comptime name: []const u8, address: *const [4]u8) !void {
    const index = try index_of(name);
    var addressed = Message.init(.RTM_NEWADDR, linux.NLM_F_CREATE | linux.NLM_F_REPLACE);
    const assignment: ifaddrmsg = .{ .family = linux.AF.INET, .prefixlen = prefix_bits, .flags = 0, .scope = 0, .index = index };
    addressed.put(std.mem.asBytes(&assignment));
    addressed.attribute(ifa_local, address);
    addressed.attribute(ifa_address, address);
    try request(&addressed);
    var raised = Message.init(.RTM_NEWLINK, 0);
    const up: u32 = @as(u16, @bitCast(linux.IFF{ .UP = true }));
    const link: linux.ifinfomsg = .{ .family = linux.AF.UNSPEC, .type = 0, .index = @intCast(index), .flags = up, .change = up };
    raised.put(std.mem.asBytes(&link));
    try request(&raised);
}

fn set_transmit_checksum(comptime name: []const u8, on: bool) !void {
    const created = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    try check(created);
    const socket: core.Descriptor = @intCast(created);
    defer close_descriptor(socket);
    var value: extern struct { command: u32, data: u32 } = .{ .command = ethtool_set_transmit_checksum, .data = @intFromBool(on) };
    var request_block = std.mem.zeroes(linux.ifreq);
    @memcpy(request_block.ifrn.name[0..name.len], name);
    request_block.ifru.data = @ptrCast(&value);
    try check(linux.ioctl(socket, linux.SIOCETHTOOL, @intFromPtr(&request_block)));
}

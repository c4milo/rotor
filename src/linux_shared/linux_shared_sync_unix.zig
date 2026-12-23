//! The synchronous calls for a Unix stream socket (decision 37): one opened for a connect, and a
//! listener on a path. Both Linux backends make them. The rest of a Unix socket's life is a TCP
//! socket's: `accept`, `receive`, `send`, `shutdown` and `close` take either.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const core = @import("core");
const address_module = @import("linux_shared_address.zig");
const sync_socket = @import("linux_shared_sync_socket.zig");

const Descriptor = core.Descriptor;
const UnixAddress = core.UnixAddress;
const UnixListenError = core.sync.UnixListenError;
const UnixListenOptions = core.sync.UnixListenOptions;

/// A Unix stream socket to connect, closed on exec. It does not block on either backend. On a socket
/// that blocks, a connect to a listener whose queue is full holds an io_uring worker thread until
/// the listener accepts. On this one it ends at once with `would_block`, as on epoll.
pub fn open_unix_socket() core.sync.SocketError!Descriptor {
    return open(linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK);
}

fn open(flags: u32) core.sync.SocketError!Descriptor {
    assert(flags & linux.SOCK.CLOEXEC != 0);
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | flags, 0);
    const errno = linux.errno(rc);
    if (errno != .SUCCESS) return sync_socket.socket_error(errno);
    return sync_socket.descriptor_of(rc);
}

/// socket, bind, listen. The bind creates a socket file at the path, with the permissions the
/// process's umask leaves. Nothing here removes a file: a file already at the path is
/// `AddressInUse`, and the file stays after the listener closes. The caller removes both. `flags`
/// are `sync_socket.open_socket`'s.
pub fn listen_unix(
    address: *const UnixAddress,
    options: UnixListenOptions,
    flags: u32,
) UnixListenError!Descriptor {
    assert(options.backlog >= 1);
    const socket = try open(flags);
    errdefer sync_socket.close_now(socket);
    var storage: address_module.UnixStorage = undefined;
    const len = address_module.unix_to_kernel(address, &storage);
    const bind_errno = linux.errno(linux.bind(socket, @ptrCast(&storage), len));
    if (bind_errno != .SUCCESS) return bind_error(bind_errno);
    // A Unix socket that this function just bound can listen, so a refusal here has no name.
    if (linux.errno(linux.listen(socket, options.backlog)) != .SUCCESS) return error.Unexpected;
    return socket;
}

fn bind_error(errno: linux.E) UnixListenError {
    assert(errno != .SUCCESS);
    return switch (errno) {
        .ADDRINUSE => error.AddressInUse,
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        else => error.Unexpected,
    };
}

const testing = std.testing;

test "every bind errno maps to its named error, any other to Unexpected, on every host" {
    for ([_]struct { linux.E, UnixListenError }{
        .{ .ADDRINUSE, error.AddressInUse }, .{ .NOENT, error.FileNotFound },
        .{ .ACCES, error.AccessDenied },     .{ .NOTDIR, error.Unexpected },
    }) |case| try testing.expectEqual(case[1], bind_error(case[0]));
}

test "a socket to connect closes on exec and does not block" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const socket = try open_unix_socket();
    defer sync_socket.close_now(socket);
    const descriptor_flags = linux.fcntl(socket, linux.F.GETFD, 0);
    try testing.expect(descriptor_flags & linux.FD_CLOEXEC != 0);
    const status: linux.O = @bitCast(@as(u32, @intCast(linux.fcntl(socket, linux.F.GETFL, 0))));
    try testing.expect(status.NONBLOCK);
}

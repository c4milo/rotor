//! The synchronous calls for a Unix stream socket (decision 37): one opened for a connect, and a
//! listener on a path. The rest of a Unix socket's life is a TCP socket's: `accept`, `receive`,
//! `send`, `shutdown` and `close` take either.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const c = std.c;
const posix = std.posix;
const core = @import("core");
const kqueue_address = @import("kqueue_address.zig");
const sync_socket = @import("kqueue_sync_socket.zig");

const Descriptor = core.Descriptor;
const UnixAddress = core.UnixAddress;
const UnixListenError = core.sync.UnixListenError;
const UnixListenOptions = core.sync.UnixListenOptions;

/// A Unix stream socket with the three settings of `sync_socket.prepare_accepted`, as a TCP socket
/// has them.
pub fn open_unix_socket() core.sync.SocketError!Descriptor {
    const rc = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    const errno = posix.errno(rc);
    if (errno != .SUCCESS) return sync_socket.socket_error(errno);
    assert(rc >= 0);
    errdefer sync_socket.close_now(rc);
    // A socket this function just opened takes all three settings, so a refusal has no name.
    sync_socket.prepare_accepted(rc) catch return error.Unexpected;
    return rc;
}

/// socket with its three settings, bind, listen. The bind creates a socket file at the path, with
/// the permissions the process's umask leaves. Nothing here removes a file: a file already at the
/// path is `AddressInUse`, and the file stays after the listener closes. The caller removes both.
pub fn listen_unix(
    address: *const UnixAddress,
    options: UnixListenOptions,
) UnixListenError!Descriptor {
    assert(options.backlog >= 1);
    const socket = try open_unix_socket();
    errdefer sync_socket.close_now(socket);
    var storage: kqueue_address.UnixStorage = undefined;
    const len = kqueue_address.unix_to_kernel(address, &storage);
    const bind_errno = posix.errno(c.bind(socket, @ptrCast(&storage), len));
    if (bind_errno != .SUCCESS) return bind_error(bind_errno);
    // A Unix socket that this function just bound can listen, so a refusal here has no name.
    if (posix.errno(c.listen(socket, options.backlog)) != .SUCCESS) return error.Unexpected;
    return socket;
}

fn bind_error(errno: posix.E) UnixListenError {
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
    for ([_]struct { posix.E, UnixListenError }{
        .{ .ADDRINUSE, error.AddressInUse }, .{ .NOENT, error.FileNotFound },
        .{ .ACCES, error.AccessDenied },     .{ .NOTDIR, error.Unexpected },
    }) |case| try testing.expectEqual(case[1], bind_error(case[0]));
}

test "an accepted socket whose client is gone takes its settings, though macOS refuses an option" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const path = "/tmp/rotor_kqueue_orphan.sock";
    _ = c.unlink(path);
    defer _ = c.unlink(path);
    const address = try UnixAddress.init(path);
    const listener = try listen_unix(&address, .{ .backlog = 1 });
    defer sync_socket.close_now(listener);
    var storage: kqueue_address.UnixStorage = undefined;
    const len = kqueue_address.unix_to_kernel(&address, &storage);
    const client = try open_unix_socket();
    const connect_errno = posix.errno(c.connect(client, @ptrCast(&storage), len));
    sync_socket.close_now(client);
    try testing.expectEqual(posix.E.SUCCESS, connect_errno);

    const accepted = c.accept(listener, null, null);
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(accepted));
    defer sync_socket.close_now(accepted);
    // The refusal `prepare_accepted` has to live with. Without it this test shows nothing.
    const refusal = sync_socket.set_option(accepted, c.SOL.SOCKET, c.SO.NOSIGPIPE, true);
    try testing.expectError(error.Unexpected, refusal);
    try sync_socket.prepare_accepted(accepted);
    const flags = c.fcntl(accepted, c.F.GETFD, @as(c_int, 0));
    try testing.expect(flags & c.FD_CLOEXEC != 0);
}

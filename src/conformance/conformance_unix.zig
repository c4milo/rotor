//! Unix stream sockets on every backend (decision 37): a connect by path, a listener on a path, and
//! the operations of a TCP socket on both ends. A connect that cannot succeed says why, and one to a
//! listener whose queue is full ends at once.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const core = @import("core");
const backend = @import("backend");
const conformance = @import("conformance.zig");

const Harness = conformance.Harness;
const Event = core.Event;
const Operation = core.Operation;
const UnixAddress = core.UnixAddress;
const sync = backend.sync;

const backlog = 16;
const path_format = "{s}/rotor_conformance_unix_{d}_{d}";

/// The path of a scenario's socket, with a file a killed run left there removed. `which` tells the
/// sockets of one scenario apart.
fn scratch(which: u32) !UnixAddress {
    var buffer: [96]u8 = undefined;
    const arguments = .{ backend.testing.directory, backend.testing.process_id(), which };
    return UnixAddress.init(try conformance.scratch_path(&buffer, path_format, arguments));
}

/// A listener on a path of its own. `close` removes the file too, which a listener's close leaves.
pub const Listener = struct {
    descriptor: core.Descriptor,
    address: UnixAddress,

    pub fn open(which: u32, queue: u31) !Listener {
        return open_on(try scratch(which), queue);
    }

    fn open_on(address: UnixAddress, queue: u31) !Listener {
        const descriptor = try sync.listen_unix(&address, .{ .backlog = queue });
        return .{ .descriptor = descriptor, .address = address };
    }

    pub fn close(listener: *const Listener) void {
        sync.close_now(listener.descriptor);
        backend.testing.remove_file(listener.address.path());
    }
};

/// Connects one client to `listener` through the loop, and returns both ends, the client first.
/// `harness` is a `*Harness` or a `*conformance.ReactorHarness`, which declare the same calls.
pub fn connected_pair(harness: anytype, listener: *const Listener) ![2]core.Descriptor {
    const client = try sync.open_unix_socket();
    errdefer sync.close_now(client);
    try harness.submit(&.{
        Operation.accept(100, listener.descriptor),
        Operation.connect_unix(101, client, &listener.address),
    }, &.{});
    var events: [2]Event = undefined;
    try harness.collect(&events);
    const accepted = try (try Harness.find(&events, 100)).outcome();
    try testing.expectEqual(@as(u32, 0), try (try Harness.find(&events, 101)).outcome());
    return .{ client, @intCast(accepted) };
}

/// Connects a new client to `address`, and returns what the connect ended with.
fn connect_once(harness: *Harness, address: *const UnixAddress) !core.Error!u32 {
    const client = try sync.open_unix_socket();
    defer sync.close_now(client);
    try harness.submit(&.{Operation.connect_unix(1, client, address)}, &.{});
    var events: [1]Event = undefined;
    try harness.collect(&events);
    try testing.expect(events[0].is_final());
    return events[0].outcome();
}

test "a Unix socket: connect, accept, bytes both ways, and the end of the stream" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try Listener.open(0, backlog);
    defer listener.close();
    const pair = try connected_pair(&harness, &listener);
    defer sync.close_now(pair[1]);
    for (pair) |descriptor| try testing.expect(backend.testing.closes_on_exec(descriptor));

    var to_server: [16]u8 = @splat(0);
    var to_client: [16]u8 = @splat(0);
    try harness.submit(&.{
        Operation.receive(1, pair[1], &to_server), Operation.send(2, pair[0], "ping"),
        Operation.receive(3, pair[0], &to_client), Operation.send(4, pair[1], "pong!"),
    }, &.{});
    var events: [4]Event = undefined;
    try harness.collect(&events);
    const at_server = try (try Harness.find(&events, 1)).outcome();
    const at_client = try (try Harness.find(&events, 3)).outcome();
    try testing.expectEqualStrings("ping", to_server[0..at_server]);
    try testing.expectEqualStrings("pong!", to_client[0..at_client]);

    try harness.submit(&.{
        Operation.receive(5, pair[1], &to_server),
        Operation.close(6, pair[0]),
    }, &.{});
    try harness.collect(events[0..2]);
    try testing.expectEqual(@as(u32, 0), try (try Harness.find(events[0..2], 5)).outcome());
    try testing.expectEqual(@as(u32, 0), try (try Harness.find(events[0..2], 6)).outcome());
}

test "an accept takes a client that sent its bytes and closed first, and those bytes arrive" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try Listener.open(0, backlog);
    defer listener.close();
    const client = try sync.open_unix_socket();
    var events: [1]Event = undefined;
    for ([_]Operation{
        Operation.connect_unix(1, client, &listener.address), Operation.send(2, client, "bye"),
        Operation.close(3, client),
    }) |operation| {
        try harness.submit(&.{operation}, &.{});
        try harness.collect(&events);
        _ = try events[0].outcome();
    }

    try harness.submit(&.{Operation.accept(4, listener.descriptor)}, &.{});
    try harness.collect(&events);
    const server: core.Descriptor = @intCast(try events[0].outcome());
    defer sync.close_now(server);
    var bytes: [8]u8 = undefined;
    for ([_][]const u8{ "bye", "" }) |expected| {
        try harness.submit(&.{Operation.receive(5, server, &bytes)}, &.{});
        try harness.collect(&events);
        try testing.expectEqualStrings(expected, bytes[0..try events[0].outcome()]);
    }
    // A SIGPIPE here would end the process.
    try harness.submit(&.{Operation.send(6, server, "late")}, &.{});
    try harness.collect(&events);
    try testing.expectError(error.BrokenPipe, events[0].outcome());
}

/// More bytes than the buffers of a socket hold on any host of the suite, so the sender waits for
/// the receiver many times. It is static because a thread's stack is no place for it.
const stream_bytes = 4 * 1024 * 1024;
var stream_sent: [stream_bytes]u8 = undefined;
var stream_received: [stream_bytes]u8 = undefined;

test "a stream longer than the sockets' buffers crosses a Unix socket whole and in order" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try Listener.open(0, backlog);
    defer listener.close();
    const pair = try connected_pair(&harness, &listener);
    defer for (pair) |descriptor| sync.close_now(descriptor);

    var random = core.random.Random.init(0x5EED_0037);
    for (std.mem.bytesAsSlice(u64, &stream_sent)) |*word| word.* = random.next();
    // The socket that connected does not block and the accepted one may, so each one is the sender once.
    for ([_][2]core.Descriptor{ pair, .{ pair[1], pair[0] } }) |way| {
        @memset(&stream_received, 0);
        try cross(&harness, way[0], way[1]);
        try testing.expect(std.mem.eql(u8, &stream_sent, &stream_received));
    }
}

/// Moves `stream_sent` from `from` to `to`, with one send and one receive in flight at a time.
fn cross(harness: *Harness, from: core.Descriptor, to: core.Descriptor) !void {
    var sent: usize = 0;
    var received: usize = 0;
    try harness.submit(&.{Operation.send(1, from, &stream_sent)}, &.{});
    try harness.submit(&.{Operation.receive(2, to, &stream_received)}, &.{});
    // Each event moves at least one byte.
    for (0..2 * stream_bytes) |_| {
        var events: [1]Event = undefined;
        try harness.collect(&events);
        const count = try events[0].outcome();
        try testing.expect(count >= 1);
        if (events[0].user_data == 1) {
            sent += count;
            if (sent < stream_bytes) try harness.submit(&.{Operation.send(1, from, stream_sent[sent..])}, &.{});
        } else {
            received += count;
            if (received == stream_bytes) break;
            try harness.submit(&.{Operation.receive(2, to, stream_received[received..])}, &.{});
        }
    }
    try testing.expectEqual(@as(usize, stream_bytes), received);
    // The last send's event can come after the last receive's.
    if (sent == stream_bytes) return;
    var events: [1]Event = undefined;
    try harness.collect(&events);
    try testing.expectEqual(@as(usize, stream_bytes), sent + try events[0].outcome());
}

test "a connect to a path with no file, and one to a file nobody listens on, say which" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try Listener.open(0, backlog);
    // The close leaves the file, as a server that was killed does.
    sync.close_now(listener.descriptor);
    try testing.expectError(error.ConnectionRefused, try connect_once(&harness, &listener.address));
    try testing.expectError(error.AddressInUse, sync.listen_unix(&listener.address, .{ .backlog = 1 }));
    backend.testing.remove_file(listener.address.path());
    try testing.expectError(error.FileNotFound, try connect_once(&harness, &listener.address));

    const nowhere = try UnixAddress.init(backend.testing.directory ++ "/rotor_no_such_directory/s");
    try testing.expectError(error.FileNotFound, sync.listen_unix(&nowhere, .{ .backlog = 1 }));
}

/// More clients than a queue of one connection holds: Linux takes one more than the backlog, and
/// macOS takes half as many again (recalled).
const clients_max = 8;

test "a connect to a listener whose queue is full ends at once, and one after an accept succeeds" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const listener = try Listener.open(0, 1);
    defer listener.close();

    var clients: [clients_max]core.Descriptor = undefined;
    var opened: usize = 0;
    defer for (clients[0..opened]) |client| sync.close_now(client);
    const refused = for (&clients) |*client| {
        client.* = try sync.open_unix_socket();
        opened += 1;
        try harness.submit(&.{Operation.connect_unix(1, client.*, &listener.address)}, &.{});
        var events: [1]Event = undefined;
        try harness.collect(&events);
        _ = events[0].outcome() catch |err| break err;
    } else return error.QueueNeverFull;
    const expected = if (builtin.os.tag == .linux) error.WouldBlock else error.ConnectionRefused;
    try testing.expectEqual(@as(core.Error, expected), refused);
    try testing.expect(opened >= 2);

    try harness.submit(&.{Operation.accept(2, listener.descriptor)}, &.{});
    var events: [1]Event = undefined;
    try harness.collect(&events);
    sync.close_now(@intCast(try events[0].outcome()));
    try testing.expectEqual(@as(u32, 0), try try connect_once(&harness, &listener.address));
}

/// The listeners of the scenario below, each on a path of its own. The paths go to the kernel in one
/// batch, so two that shared one place in the loop's memory would reach one listener.
const listeners_count = 4;

test "connects in one batch each reach the listener of their own path" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    var listeners: [listeners_count]Listener = undefined;
    var opened: usize = 0;
    defer for (listeners[0..opened]) |*listener| listener.close();
    for (&listeners, 0..) |*listener, which| {
        listener.* = try Listener.open(@intCast(which), backlog);
        opened += 1;
    }
    var clients: [listeners_count]core.Descriptor = undefined;
    var connects: [listeners_count]Operation = undefined;
    for (&clients, &connects, &listeners, 0..) |*client, *connect, *listener, which| {
        client.* = try sync.open_unix_socket();
        connect.* = Operation.connect_unix(which, client.*, &listener.address);
    }
    defer for (clients) |client| sync.close_now(client);
    try harness.submit(&connects, &.{});
    var events: [listeners_count]Event = undefined;
    try harness.collect(&events);
    for (events) |event| try testing.expectEqual(@as(u32, 0), try event.outcome());

    // Each listener has one connection, so each accept ends.
    for (&listeners) |*listener| {
        try harness.submit(&.{Operation.accept(9, listener.descriptor)}, &.{});
        try harness.collect(events[0..1]);
        sync.close_now(@intCast(try events[0].outcome()));
    }
}

test "the longest path is one a listener takes and a client connects to" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var harness: Harness = undefined;
    try harness.init(0, null);
    defer harness.deinit();
    const short = try scratch(0);
    var longest: [core.constants.unix_path_bytes_max:0]u8 = @splat('p');
    @memcpy(longest[0..short.len], short.path());
    backend.testing.remove_file(&longest);
    const listener = try Listener.open_on(try UnixAddress.init(&longest), backlog);
    defer listener.close();
    const pair = try connected_pair(&harness, &listener);
    for (pair) |descriptor| sync.close_now(descriptor);
}

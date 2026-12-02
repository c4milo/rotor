//! `readable` and `transmit` on every backend (decision 36). A `readable` ends with 0 once its
//! descriptor is readable, at once when it already is, and takes nothing from it. It ends with one
//! event, which a cancel or a deadline can make, and a peer that closed counts as readable. A
//! `transmit` is a send of no bytes: on Linux it answers 0 on a connected socket and the peer gets
//! nothing, and on macOS it is refused. Its AF_XDP path needs root and a device, and
//! `tools/xdp_probe.sh` runs it.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const core = @import("core");
const backend = @import("backend");
const conformance = @import("conformance.zig");
const tcp = @import("conformance_tcp.zig");

const Harness = conformance.Harness;
const Event = core.Event;
const Handle = core.Handle;
const Operation = core.Operation;
const sync = backend.sync;

const ms = core.constants.ns_per_ms;

/// How long a tick waits where no event is due: long enough that an event the kernel had would be
/// in it, and short enough that the scenario stays fast.
const quiet_wait_ns = 20 * ms;

/// The deadline of the `readable` that waits on a socket nothing writes to.
const deadline_ns = 20 * ms;

const byte = "r";

/// A loop and a connected pair of sockets, the pair's second socket the one a scenario waits on.
const Fixture = struct {
    harness: Harness,
    listener: tcp.Listener,
    pair: [2]core.Descriptor,

    fn init(fixture: *Fixture) !void {
        try fixture.harness.init(0, null);
        errdefer fixture.harness.deinit();
        fixture.listener = try tcp.Listener.open();
        errdefer sync.close_now(fixture.listener.descriptor);
        fixture.pair = try tcp.connected_pair(&fixture.harness, &fixture.listener);
    }

    fn deinit(fixture: *Fixture) void {
        for (fixture.pair) |descriptor| sync.close_now(descriptor);
        sync.close_now(fixture.listener.descriptor);
        fixture.harness.deinit();
    }

    /// Sends one byte from the first socket to the second, through the loop.
    fn send_byte(fixture: *Fixture) !void {
        try fixture.harness.submit(&.{Operation.send(9, fixture.pair[0], byte)}, &.{});
        var events: [1]Event = undefined;
        try fixture.harness.collect(&events);
        try testing.expectEqual(@as(u32, byte.len), try events[0].outcome());
    }

    /// Fails when a tick of `quiet_wait_ns` hands over any event.
    fn expect_quiet(fixture: *Fixture) !void {
        var events: [1]Event = undefined;
        try testing.expectEqual(@as(u32, 0), try fixture.harness.tick(&events, quiet_wait_ns));
    }
};

test "a readable ends with 0 when its socket becomes readable, and takes nothing from it" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.harness.submit(&.{Operation.readable(1, fixture.pair[1])}, &.{});
    try fixture.expect_quiet();
    try fixture.send_byte();
    var events: [1]Event = undefined;
    try fixture.harness.collect(&events);
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectEqual(@as(u32, 0), try events[0].outcome());
    try testing.expect(!events[0].flags.more);

    // The byte is still there for a receive.
    var bytes: [4]u8 = undefined;
    try fixture.harness.submit(&.{Operation.receive(2, fixture.pair[1], &bytes)}, &.{});
    try fixture.harness.collect(&events);
    try testing.expectEqual(@as(u32, byte.len), try events[0].outcome());
    try testing.expectEqual(@as(u32, 0), fixture.harness.loop.in_flight());
}

test "a readable on a socket that is already readable ends in the first tick" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.send_byte();
    try fixture.harness.submit(&.{Operation.readable(1, fixture.pair[1])}, &.{});
    var events: [1]Event = undefined;
    try testing.expectEqual(@as(u32, 1), try fixture.harness.tick(&events, conformance.collect_wait_ns));
    try testing.expectEqual(@as(u32, 0), try events[0].outcome());
}

test "a cancelled readable ends with canceled, and no event follows when the socket is read" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var handles: [1]Handle = undefined;
    try fixture.harness.submit(&.{Operation.readable(1, fixture.pair[1])}, &handles);
    try fixture.expect_quiet();
    fixture.harness.loop.cancel(handles[0]);
    var events: [1]Event = undefined;
    try fixture.harness.collect(&events);
    try testing.expectError(error.Canceled, events[0].outcome());

    try fixture.send_byte();
    try fixture.expect_quiet();
    try testing.expectEqual(@as(u32, 0), fixture.harness.loop.in_flight());
}

test "a readable whose deadline passes ends with timeout" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var operation = Operation.readable(1, fixture.pair[1]);
    operation.timeout_ns = deadline_ns;
    try fixture.harness.submit(&.{operation}, &.{});
    var events: [1]Event = undefined;
    try fixture.harness.collect(&events);
    try testing.expectError(error.Timeout, events[0].outcome());
}

test "a readable on a socket whose peer closed ends, as a read would report the close" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.harness.submit(&.{Operation.shutdown(2, fixture.pair[0], .send)}, &.{});
    var events: [1]Event = undefined;
    try fixture.harness.collect(&events);
    try testing.expectEqual(@as(u32, 0), try events[0].outcome());
    try fixture.harness.submit(&.{Operation.readable(1, fixture.pair[1])}, &.{});
    try fixture.harness.collect(&events);
    try testing.expectEqual(@as(u64, 1), events[0].user_data);
    try testing.expectEqual(@as(u32, 0), try events[0].outcome());
}

test "a transmit on a connected socket answers 0 and sends nothing, and macOS refuses it" {
    if (conformance.unsupported()) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.harness.submit(&.{Operation.transmit(1, fixture.pair[0])}, &.{});
    var events: [1]Event = undefined;
    try fixture.harness.collect(&events);
    // Both arms assert, as the segmentation scenario of `conformance_udp.zig` does: a scenario
    // that compiled away on one side would let the backends drift unseen (decision 10).
    if (builtin.os.tag == .linux) {
        try testing.expectEqual(@as(u32, 0), try events[0].outcome());
    } else {
        try testing.expectError(error.Unsupported, events[0].outcome());
    }

    // The peer got no byte: a readable on it waits until its deadline.
    var operation = Operation.readable(2, fixture.pair[1]);
    operation.timeout_ns = deadline_ns;
    try fixture.harness.submit(&.{operation}, &.{});
    try fixture.harness.collect(&events);
    try testing.expectError(error.Timeout, events[0].outcome());
}

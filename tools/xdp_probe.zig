//! xdp_probe: asks the running Linux kernel whether rotor could drive an AF_XDP socket on rotor's
//! own terms, and prints one line per question. Decision 36 rests on these answers.
//!
//! Build: zig build xdp-probe, which installs zig-out/bin/xdp_probe.
//! Run:   bash tools/xdp_probe.sh, as root. The script makes a veth pair whose far end is in a
//!        network namespace of its own, runs the probe on the near end, and removes both.
//!
//! The questions, in the order they run:
//!
//!   1. Does the kernel load an XDP program that rotor writes as BPF instructions, with no
//!      compiler and no library, and attach it through a link: in the driver, or generically?
//!   2. Does an AF_XDP socket take a UMEM in memory the caller owns, and bind? In zero-copy mode,
//!      or only by copy?
//!   3. Does a multishot io_uring poll on the socket complete when a frame arrives, on a ring set
//!      up as a loop's ring is?
//!   4. Does a datagram for the program's port arrive on the RX ring, while a datagram for another
//!      port still reaches the kernel's socket?
//!   5. Does an io_uring send of no bytes start the kernel on the TX ring, and does a reply made
//!      from the received frame reach the peer? How many frames does one such send move?
//!   6. Does closing the link detach the program, so the kernel's socket gets its port back?
//!   7. Does rotor's own loop drive the socket with the two kinds of decision 36: `readable` until
//!      a frame arrives, and `transmit` for the reply and for a burst? The command line names the
//!      loop's backend, and the script runs the probe once for each. Question 7 runs before the
//!      link closes.
//!
//! Exit status: 0 when every required answer is yes. 1 when one is not, after a last line that
//! names the first of them. 2 for a wrong command line.
//!
//! This is developer tooling, and it is never linked into the library. It needs root, or
//! CAP_BPF, CAP_NET_ADMIN, CAP_NET_RAW and CAP_SYS_ADMIN for the namespace.
const std = @import("std");
const builtin = @import("builtin");
const program = @import("xdp_probe_program.zig");
const socket = @import("xdp_probe_socket.zig");
const exchange = @import("xdp_probe_exchange.zig");
const rotor = @import("rotor");

const linux = std.os.linux;
const assert = std.debug.assert;

comptime {
    if (builtin.os.tag != .linux) {
        @compileError("xdp_probe runs on Linux alone");
    }
}

/// Every line the probe prints starts with this.
const line_prefix = "xdp_probe: ";

/// Bytes of the buffer a report line is formatted into. The longest line is under 300 bytes, but
/// the verifier's log is printed through it in lines of its own.
const line_buffer_bytes = 512;

const exit_missing = 1;
const exit_usage = 2;

/// The queue of the device the socket binds to. A veth pair has one by default.
pub const queue = 0;

/// The UDP port the program redirects to the socket, the port it passes, and the peer's port.
pub const redirected_port = 4433;
pub const passed_port = 4434;
pub const peer_port = 5000;

pub const Need = enum { required, optional };
pub const Feature = struct { name: []const u8, need: Need = .required };

const xskmap: Feature = .{ .name = "BPF_MAP_TYPE_XSKMAP" };
const xdp_program: Feature = .{ .name = "an XDP program of rotor's own instructions" };
const native_link: Feature = .{ .name = "a link in driver mode", .need = .optional };
const generic_link: Feature = .{ .name = "a link in generic mode" };
const zero_copy: Feature = .{ .name = "a zero-copy bind", .need = .optional };
const copy_bind: Feature = .{ .name = "a bind with a UMEM the caller owns" };
const map_entry: Feature = .{ .name = "the socket in the XSKMAP" };

pub const Report = struct {
    out: *std.Io.Writer,
    /// The first required feature that was not shown present, in the order the checks ran.
    first_missing: ?[]const u8 = null,

    /// Prints one line and flushes it, so the lines before a fault are already out.
    pub fn line(report: *Report, comptime format: []const u8, arguments: anytype) !void {
        try report.out.print(line_prefix ++ format ++ "\n", arguments);
        try report.out.flush();
    }

    /// Prints one feature's line. A required feature that is not present is what the last line
    /// names, and what makes the exit status 1.
    pub fn verdict(
        report: *Report,
        feature: Feature,
        present: bool,
        comptime detail: []const u8,
        arguments: anytype,
    ) !void {
        const state = if (present) "present" else "missing";
        try report.out.print(line_prefix ++ "{s}: {s}", .{ feature.name, state });
        try report.out.print(detail ++ "\n", arguments);
        try report.out.flush();
        if (present or feature.need == .optional) return;
        if (report.first_missing == null) report.first_missing = feature.name;
    }

    /// Prints a feature as missing because `call` answered `errno`.
    pub fn refused(report: *Report, feature: Feature, call: []const u8, errno: linux.E) !void {
        try report.verdict(feature, false, ", {s} answered {s}", .{ call, @tagName(errno) });
    }
};

/// What the command line names: the device, the peer's namespace, the two addresses and the
/// backend of rotor's loop.
pub const Setup = struct {
    ifindex: u32,
    namespace: [*:0]const u8,
    local_address: u32,
    peer_address: u32,
    backend: rotor.Backend,

    fn parse(arguments: []const [:0]const u8) !Setup {
        if (arguments.len != 6) return error.Usage;
        return .{
            .ifindex = try std.fmt.parseInt(u32, arguments[1], 10),
            .namespace = arguments[2].ptr,
            .local_address = try exchange.parse_address(arguments[3]),
            .peer_address = try exchange.parse_address(arguments[4]),
            .backend = std.meta.stringToEnum(rotor.Backend, arguments[5]) orelse return error.Usage,
        };
    }
};

/// The UMEM: memory the program owns, which the kernel reads and writes for the socket's life.
var umem: socket.Umem align(@alignOf(socket.Umem)) = undefined;

/// The verifier's log, which is printed when the kernel refuses the program.
var verifier_log: [program.log_bytes]u8 = undefined;

pub fn main(init: std.process.Init) !void {
    var line_buffer: [line_buffer_bytes]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &line_buffer);
    var report: Report = .{ .out = &stdout.interface };

    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const setup = Setup.parse(arguments) catch {
        try report.line("usage: xdp_probe IFINDEX NAMESPACE LOCAL PEER io_uring|epoll", .{});
        std.process.exit(exit_usage);
    };
    var names: linux.utsname = undefined;
    assert(linux.errno(linux.uname(&names)) == .SUCCESS);
    const release = std.mem.sliceTo(&names.release, 0);
    try report.line("kernel {s} {s}", .{ release, std.mem.sliceTo(&names.machine, 0) });
    // Before anything else asks, so the loop of question 7 runs the backend the script named.
    try rotor.require_backend(setup.backend);

    try run(&report, setup);

    const missing = report.first_missing orelse {
        return report.line("every required answer is yes", .{});
    };
    try report.line("missing: {s}", .{missing});
    std.process.exit(exit_missing);
}

pub fn close(fd: linux.fd_t) void {
    const result = linux.close(fd);
    assert(linux.errno(result) == .SUCCESS);
}

/// Questions 1 and 2, then the exchange of frames for questions 3 to 6.
fn run(report: *Report, setup: Setup) !void {
    var refusal: program.Refusal = .{};
    const map = program.create_map(&refusal) catch {
        return report.refused(xskmap, refusal.call, refusal.errno);
    };
    defer close(map);
    try report.verdict(xskmap, true, ", {d} entries", .{program.map_entries});

    const instructions = program.assemble(redirected_port, map);
    const loaded = program.load(&instructions, &verifier_log, &refusal) catch {
        try report.refused(xdp_program, refusal.call, refusal.errno);
        return report.line("verifier: {s}", .{std.mem.sliceTo(&verifier_log, 0)});
    };
    defer close(loaded);
    try report.verdict(xdp_program, true, ", {d} instructions", .{instructions.len});

    var link: ?linux.fd_t = try attach(report, loaded, setup.ifindex) orelse return;
    defer if (link) |fd| close(fd);

    var xsk = try bind(report, setup.ifindex) orelse return;
    defer xsk.close();
    program.insert(map, queue, xsk.fd, &refusal) catch {
        return report.refused(map_entry, refusal.call, refusal.errno);
    };
    try report.verdict(map_entry, true, " at queue {d}", .{queue});

    try exchange.run(report, setup, &xsk, &link);
}

/// Attaches in driver mode, and generically when the driver refuses.
fn attach(report: *Report, loaded: linux.fd_t, ifindex: u32) !?linux.fd_t {
    var refusal: program.Refusal = .{};
    if (program.attach(loaded, ifindex, .native, &refusal)) |link| {
        try report.verdict(native_link, true, " on device {d}", .{ifindex});
        return link;
    } else |_| {
        try report.refused(native_link, refusal.call, refusal.errno);
    }
    const link = program.attach(loaded, ifindex, .generic, &refusal) catch {
        try report.refused(generic_link, refusal.call, refusal.errno);
        return null;
    };
    try report.verdict(generic_link, true, " on device {d}", .{ifindex});
    return link;
}

/// Binds in zero-copy mode, and by copy when the device refuses. Every bind asks the kernel to
/// say through the rings' flags when it needs a system call to go on.
fn bind(report: *Report, ifindex: u32) !?socket.Socket {
    var refusal: socket.Refusal = .{};
    const zero_copy_flags = linux.XDP.ZEROCOPY | linux.XDP.USE_NEED_WAKEUP;
    if (socket.Socket.open(&umem, ifindex, queue, zero_copy_flags, &refusal)) |opened| {
        try report.verdict(zero_copy, true, " on queue {d}", .{queue});
        try report.verdict(copy_bind, true, ", in zero-copy mode", .{});
        return opened;
    } else |_| {
        try report.refused(zero_copy, refusal.call, refusal.errno);
    }
    const copy_flags = linux.XDP.COPY | linux.XDP.USE_NEED_WAKEUP;
    const opened = socket.Socket.open(&umem, ifindex, queue, copy_flags, &refusal) catch {
        try report.refused(copy_bind, refusal.call, refusal.errno);
        return null;
    };
    try report.verdict(copy_bind, true, ", by copy, {d} frames of {d} bytes", .{
        socket.frame_count,
        socket.frame_bytes,
    });
    return opened;
}

test {
    _ = program;
    _ = socket;
    _ = exchange;
}

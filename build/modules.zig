//! The module graph: one module per directory of `src/`, wired in dependency order. A module can
//! `@import` only what this file gives it, so the dependency direction is enforced by the build
//! and not by review (CLAUDE.md, Layout).
//!
//! One module is registered with `addModule` and the rest are created with `createModule`: only
//! `rotor`, the public API of `src/rotor/rotor.zig`, can be named by a dependent package. It picks this
//! host's backend and re-exports the loop, the types and the socket and buffer helpers. The
//! backends themselves stay private, because how one performs an operation is nobody else's
//! business, and a consumer that needs a backend of its own carries the surface rather than
//! reaching into these (decision 10).
//!
//! `core` imports nothing but `assertion_options`, the switch of decision 8's class A assertions,
//! which this file generates and which is true in every graph but one benchmark's. Camilo
//! approved that edge on 2026-09-24. The same import carries the seed of the shuffle of each
//! reaped batch, which only the shuffled conformance suites set (decision 10, amendment of
//! 2026-11-06). `linux_shared` imports `core`. `uring` and `epoll` import `core` and
//! `linux_shared`, and `kqueue` imports `core`. `reactor` imports `core`, and no backend imports
//! `reactor` (decision 33). `xdp` imports `core` and `linux_shared`, and the public module imports
//! it, for `rotor.xdp` on Linux (decision 36). `conformance` imports `core`, `reactor` and one
//! backend, which this file hands it as its `backend` import, so one suite tests every backend
//! (decision 10). docs/decisions/0001-interface.md named an `adapter` module to follow version one;
//! decision 22 built a std.Io adapter and removed it on 2026-11-05. `bench/` is outside `src/` and
//! outside this graph; build/bench.zig wires it.
const std = @import("std");

/// Each module's root is the file named after its directory (`src/core/core.zig`), which lists
/// the module's API as `pub const` declarations and runs every file's tests.
pub const Modules = struct {
    /// The public API: what a dependent package imports, and the only module it can name.
    rotor: *std.Build.Module,
    /// The types the caller sees, the slot table, the timer heap and the named limits.
    core: *std.Build.Module,
    /// What both Linux backends need and do the same way: address conversion, the sync calls, the
    /// clock and the datagram control blocks. Its pure parts are tested on every host.
    linux_shared: *std.Build.Module,
    /// The Linux backend, over io_uring. Its pure parts are tested on every host.
    uring: *std.Build.Module,
    /// The conformance suite with `uring` as the backend under test. It skips off Linux.
    conformance_uring: *std.Build.Module,
    /// The macOS backend, over kqueue. Its pure parts are tested on every host.
    kqueue: *std.Build.Module,
    /// The conformance suite with `kqueue` as the backend under test. It skips off macOS.
    conformance_kqueue: *std.Build.Module,
    /// The second Linux backend, over epoll, for a host that refuses io_uring (decision 20). Its
    /// pure parts are tested on every host.
    epoll: *std.Build.Module,
    /// The conformance suite with `epoll` as the backend under test. It skips off Linux, and unlike
    /// the `uring` suite it runs under Docker's default seccomp profile, which is the point of it.
    conformance_epoll: *std.Build.Module,
    /// The optional layer over a loop: records with callbacks, pollers, tasks, scheduling groups,
    /// cross-core calls and the shared loop (decision 33). It imports `core` alone.
    reactor: *std.Build.Module,
    /// AF_XDP for datagrams on Linux: the XDP program, `Device`, `Queue` and the headers (decision
    /// 36). It imports `core` and `linux_shared`. Its pure parts are tested on every host.
    xdp: *std.Build.Module,
};

/// Which of decision 8's assertion classes a graph compiles, and whether it shuffles each reaped
/// batch. Every graph compiles all of the classes except the graphs of `uring_nop_no_class_a` and
/// of the class-A-off `rotor_echo` servers that `build/bench_class_a.zig` builds, which measure
/// what class A costs (decision 8, The experiment, step 2). build.zig offers no option for the
/// classes, so a consumer cannot turn an assertion off. `-Dshuffle-seed` sets only the seed of the
/// shuffled conformance suites, and no graph that a consumer reaches.
pub const Assertions = struct {
    /// The assertions `src/core/assertion_class.zig` names class A.
    class_a: bool = true,
    /// The seed of the shuffle of each reaped batch, or null for none (decision 10, amendment of
    /// 2026-11-06). Only the shuffled conformance suites set it. It rides in `assertion_options`,
    /// so it adds no edge to the graph.
    shuffle_seed: ?u64 = null,
};

/// The graph every build but those benchmarks uses.
pub fn add(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) Modules {
    return add_with(b, target, optimize, .{});
}

/// The graph, with the assertion classes `assertions` names.
pub fn add_with(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    assertions: Assertions,
) Modules {
    const core = create(b, "src/core/core.zig", target, optimize);
    const assertion_options = b.addOptions();
    assertion_options.addOption(bool, "class_a", assertions.class_a);
    assertion_options.addOption(?u64, "shuffle_seed", assertions.shuffle_seed);
    core.addOptions("assertion_options", assertion_options);
    const linux_shared = create(b, "src/linux_shared/linux_shared.zig", target, optimize);
    linux_shared.addImport("core", core);
    // The three edges of decision 33, which Camilo confirmed on 2026-11-10: `reactor` to `core`,
    // `rotor` to `reactor`, and `conformance` to `reactor`.
    const reactor = create(b, "src/reactor/reactor.zig", target, optimize);
    reactor.addImport("core", core);
    const uring = create(b, "src/uring/uring.zig", target, optimize);
    uring.addImport("core", core);
    uring.addImport("linux_shared", linux_shared);
    // The two edges of decision 36, which Camilo ruled on 2026-12-02 with the third, `rotor` to
    // `xdp`: `xdp` to `core` and `xdp` to `linux_shared`. Each conformance suite imports it for
    // the scenarios of `conformance_xdp.zig` (decision 36, step 3), which skip off Linux.
    const xdp = create(b, "src/xdp/xdp.zig", target, optimize);
    xdp.addImport("core", core);
    xdp.addImport("linux_shared", linux_shared);
    const conformance_uring = create(b, "src/conformance/conformance.zig", target, optimize);
    conformance_uring.addImport("core", core);
    conformance_uring.addImport("reactor", reactor);
    conformance_uring.addImport("backend", uring);
    conformance_uring.addImport("xdp", xdp);
    const kqueue = create(b, "src/kqueue/kqueue.zig", target, optimize);
    kqueue.addImport("core", core);
    const epoll = create(b, "src/epoll/epoll.zig", target, optimize);
    epoll.addImport("core", core);
    epoll.addImport("linux_shared", linux_shared);
    const conformance_epoll = create(b, "src/conformance/conformance.zig", target, optimize);
    conformance_epoll.addImport("core", core);
    conformance_epoll.addImport("reactor", reactor);
    conformance_epoll.addImport("backend", epoll);
    conformance_epoll.addImport("xdp", xdp);
    const conformance_kqueue = create(b, "src/conformance/conformance.zig", target, optimize);
    conformance_kqueue.addImport("core", core);
    conformance_kqueue.addImport("reactor", reactor);
    conformance_kqueue.addImport("backend", kqueue);
    conformance_kqueue.addImport("xdp", xdp);
    // The public module sees both backends and chooses one by host. Nothing else imports both.
    const rotor = public(b, "rotor", "src/rotor/rotor.zig", target, optimize);
    rotor.addImport("core", core);
    rotor.addImport("reactor", reactor);
    rotor.addImport("uring", uring);
    // On Linux the public module falls back to epoll where the kernel refuses io_uring (decision 20,
    // open question 5, ruled by Camilo on 2026-09-22), so it needs both Linux backends.
    rotor.addImport("epoll", epoll);
    rotor.addImport("kqueue", kqueue);
    rotor.addImport("xdp", xdp);
    return .{
        .reactor = reactor,
        .xdp = xdp,
        .rotor = rotor,
        .core = core,
        .linux_shared = linux_shared,
        .uring = uring,
        .conformance_uring = conformance_uring,
        .kqueue = kqueue,
        .conformance_kqueue = conformance_kqueue,
        .epoll = epoll,
        .conformance_epoll = conformance_epoll,
    };
}

/// A module of this tree alone.
fn create(
    b: *std.Build,
    root_source_file: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root_source_file),
        .target = target,
        .optimize = optimize,
    });
}

/// The module a dependent package can name. The target and the optimize mode are the ones this
/// build resolved, which for a dependency are the consumer's: it passes them to `b.dependency`
/// and `standardTargetOptions` reads them back here.
fn public(
    b: *std.Build,
    name: []const u8,
    root_source_file: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    return b.addModule(name, .{
        .root_source_file = b.path(root_source_file),
        .target = target,
        .optimize = optimize,
    });
}

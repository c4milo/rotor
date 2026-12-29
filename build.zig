//! Build graph for rotor: `zig build` compiles every module, `zig build lint` scores every
//! function's cognitive complexity and runs the rules of tools/lint over the tree, `zig build
//! test` runs the lint and then every module's unit tests, and `zig build test-<module>` runs one
//! module's tests with nothing else in the graph, which is what a mutation is measured against.
//!
//! `zig build lint-commits` checks the commit messages this branch adds and `zig build hooks`
//! points this clone's core.hooksPath at .githooks; neither is part of `zig build test`, because
//! commit shape is a property of the history, not of the code.
//!
//! `zig build test` also runs each conformance suite this host runs with each reaped batch shuffled
//! from the seed `-Dshuffle-seed=N` names (build/shuffle.zig).
//!
//! `zig build test-compile-fail` requires each refused call of `rotor.SharedLoop` to fail to
//! compile with the message that states the rule (build/compile_fail.zig).
//!
//! `zig build test-linux` builds the test executables, the io_uring probe and the halt check with
//! the scenarios only Linux can prove, for Linux under zig-out/linux/, and runs none of them;
//! tools/linux_test.sh runs them in Docker (build/linux.zig).
//!
//! `zig build tla` checks the TLA+ models under spec/tla/ with TLC, and `zig build proofs` the Lean
//! proofs; each needs a toolchain `zig build test` does not (build/tla.zig, build/proofs.zig).
//!
//! `zig build guide` installs pepegrillo's performance method to zig-out/docs/ (build/guide.zig).
//!
//! The library has no dependencies. The tools take one: pepegrillo, a lazy package in
//! build.zig.zon that only the root build requests, so a project depending on rotor never fetches
//! it. The module graph is build/modules.zig.
const std = @import("std");
const assert = std.debug.assert;
const modules = @import("build/modules.zig");
const lint = @import("build/lint.zig");
const bench = @import("build/bench.zig");
const bench_work = @import("build/bench_work.zig");
const halt = @import("build/halt.zig");
const bench_linux = @import("build/bench_linux.zig");
const linux = @import("build/linux.zig");
const race = @import("build/race.zig");
const proofs = @import("build/proofs.zig");
const tla = @import("build/tla.zig");
const guide = @import("build/guide.zig");
const examples = @import("build/examples.zig");
const shuffle = @import("build/shuffle.zig");
const compile_fail = @import("build/compile_fail.zig");
const xdp_probe = @import("build/xdp_probe.zig");

/// Every directory `zig build lint` scores and `zig build fmt` checks, beside build.zig itself.
const source_directories = [_][]const u8{ "bench", "build", "src", "tools" };

/// Every directory the tools/lint rules read: the sources above plus the documents, which the
/// markdown rule covers.
const lint_rule_directories = [_][]const u8{ "bench", "build", "src", "tools", "docs" };

/// The Markdown files at the top of the tree, which the markdown rule reads beside `docs`.
const lint_rule_files = [_][]const u8{
    "CLAUDE.md",
    "CONTRIBUTING.md",
    "README.md",
    "REVIEW.md",
    "SECURITY.md",
    "proofs/README.md",
} ++ examples.sources;

/// Every tool built on pepegrillo whose own tests `zig build test` runs. A build that does not
/// run the checkers' own tests lets a rule lose its own test without the build reporting it.
const tool_test_roots = [_][]const u8{
    "tools/lint/main.zig",
    "tools/cognitive_complexity.zig",
    "tools/commit_lint.zig",
};

/// The git revision range `zig build lint-commits` checks.
const commit_lint_range = "origin/main..HEAD";

/// The directory `zig build hooks` points this clone's core.hooksPath at.
const hooks_directory = ".githooks";

/// The pre-push hook: a copy of pepegrillo's, which `zig build test` compares byte for byte.
const pre_push_hook = hooks_directory ++ "/pre-push";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Assertions stay on in production (CLAUDE.md non-negotiable 1), so the build offers Debug
    // and ReleaseSafe only: `-Drelease` selects ReleaseSafe, and the `-Doptimize` option that
    // would admit ReleaseFast or ReleaseSmall is never declared.
    // docs/decisions/0008-hot-path-assertions.md states which assertions the hot path carries.
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseSafe });
    assert(optimize == .Debug or optimize == .ReleaseSafe);

    const graph = modules.add(b, target, optimize);

    // Everything below is rotor's own build: the tests, the checks and the tools. A project that
    // depends on rotor stops here, before the tools request pepegrillo.
    if (b.pkg_hash.len != 0) return;
    const pepegrillo_dependency = b.lazyDependency("pepegrillo", .{}) orelse return;
    const pepegrillo = pepegrillo_dependency.module("pepegrillo");
    guide.add(b, pepegrillo_dependency);

    const install_step = b.getInstallStep();
    const test_step = b.step("test", "Run the lint, then every module's unit tests");
    const lint_step = lint.add(b, .{
        .source_directories = &source_directories,
        .source_files = &examples.sources,
        .rule_directories = &lint_rule_directories,
        .rule_files = &lint_rule_files,
        .complexity = b.addExecutable(.{
            .name = "cognitive_complexity",
            .root_module = tool_module(b, pepegrillo, "tools/cognitive_complexity.zig"),
        }),
        .rules = b.addExecutable(.{
            .name = "lint",
            .root_module = tool_module(b, pepegrillo, "tools/lint/main.zig"),
        }),
    });
    test_step.dependOn(lint_step);

    const unit_test_modules = [_]struct {
        name: []const u8,
        module: *std.Build.Module,
        darwin_only: bool = false,
    }{
        // The public module compiles on every host, and compiling it is the check that its
        // promises still hold.
        .{ .name = "rotor", .module = graph.rotor },
        .{ .name = "core", .module = graph.core },
        // The optional layer over a loop (decision 33). Its tests run over a twin and need no
        // kernel.
        .{ .name = "reactor", .module = graph.reactor },
        // Named `linux-shared`, because `test-linux` is the Linux gate's build step.
        .{ .name = "linux-shared", .module = graph.linux_shared },
        .{ .name = "uring", .module = graph.uring },
        .{ .name = "conformance-uring", .module = graph.conformance_uring },
        .{ .name = "kqueue", .module = graph.kqueue },
        // Built only on a Mac: the kqueue backend names libc's kevent types, which Linux does not
        // have. The kqueue module's own tests compile on any host and skip off a Mac.
        .{ .name = "conformance-kqueue", .module = graph.conformance_kqueue, .darwin_only = true },
        .{ .name = "epoll", .module = graph.epoll },
        // It skips off Linux like `conformance-uring`, so on a Mac this proves it compiles, and the
        // Linux gate is where it runs.
        .{ .name = "conformance-epoll", .module = graph.conformance_epoll },
        // AF_XDP for datagrams (decision 36). Its pure parts run on every host.
        .{ .name = "xdp", .module = graph.xdp },
    };
    for (unit_test_modules) |entry| {
        if (entry.darwin_only and !target.result.os.tag.isDarwin()) continue;
        const unit_tests = b.addTest(.{ .name = entry.name, .root_module = entry.module });
        install_step.dependOn(&unit_tests.step);
        const run = &b.addRunArtifact(unit_tests).step;
        test_step.dependOn(run);
        const narrow = add_narrow_test_step(b, entry.name);
        narrow.dependOn(run);
        // A conformance suite runs a second time with every harness loop polling before it blocks,
        // and has to hand over the same events (decision 13). tools/linux_test.sh does the same.
        if (std.mem.startsWith(u8, entry.name, "conformance-")) {
            const spinning = b.addRunArtifact(unit_tests);
            spinning.setEnvironmentVariable("ROTOR_CONFORMANCE_SPIN_NS", conformance_spin_ns);
            test_step.dependOn(&spinning.step);
            narrow.dependOn(&spinning.step);
        }
    }

    // Each suite this host runs, once more with each reaped batch shuffled from a seed (decision 10,
    // amendment of 2026-11-06). The Linux gate runs the two Linux suites the same way.
    const shuffle_seed = shuffle.seed(b);
    shuffle.add(b, target, optimize, shuffle_seed, test_step);

    // The tools verify the tree, so they run on the host in Debug: a tool never ships.
    const tool_test_step = add_narrow_test_step(b, "tools");
    for (tool_test_roots) |root| {
        const tool_tests = b.addTest(.{
            .name = std.fs.path.stem(root),
            .root_module = tool_module(b, pepegrillo, root),
        });
        const run = &b.addRunArtifact(tool_tests).step;
        test_step.dependOn(run);
        tool_test_step.dependOn(run);
    }

    test_step.dependOn(halt.add(b, graph, target, optimize));
    // A library's refused calls on a shared loop fail to compile, with the rule (decision 28).
    test_step.dependOn(compile_fail.add(b, graph, target, optimize));
    if (target.result.os.tag.isDarwin()) test_step.dependOn(add_macos_probe(b, pepegrillo));

    const bench_steps = bench.add(b, target);
    test_step.dependOn(bench_steps.compile);
    test_step.dependOn(bench_steps.harness_tests);
    test_step.dependOn(bench_steps.program_tests);
    test_step.dependOn(bench_steps.echo_smoke);
    // rotor's own instructions per operation, held to bench/baseline/work.txt where this machine
    // can count them.
    test_step.dependOn(bench_work.add(b, target).gate);
    // The examples compile against the public module, so the README cannot show a program that no
    // longer builds.
    test_step.dependOn(examples.add(b, graph, target, optimize));

    linux.add(b, optimize, shuffle_seed);
    // The AF_XDP probe of decision 36: its unit tests run here, and the probe runs by hand as root.
    if (xdp_probe.add(b, target, graph.rotor)) |probe_tests| test_step.dependOn(probe_tests);
    // The race gate's compile, and not its install: it is the only step that builds the kqueue
    // module for Linux, and a Darwin-only symbol reached CI once because nothing else did.
    // Compiling it needs no Docker and costs about three seconds.
    test_step.dependOn(race.add(b).compile);
    bench_linux.add(b);
    proofs.add(b);
    test_step.dependOn(tla.add(b, b.addExecutable(.{
        .name = "tla",
        .root_module = tool_module(b, pepegrillo, "tools/tla.zig"),
    })));

    test_step.dependOn(add_hook_check_step(b, pepegrillo_dependency));
    add_commit_lint_step(b, pepegrillo, install_step);
    add_hooks_step(b);

    const fmt_step = b.step("fmt", "Check formatting of every Zig source");
    fmt_step.dependOn(&b.addFmt(.{
        .paths = &(.{"build.zig"} ++ source_directories ++ examples.sources),
        .check = true,
    }).step);
    test_step.dependOn(fmt_step);

    const pre_push_step = b.step("pre-push", "Run the quick checks that .githooks/pre-push runs");
    pre_push_step.dependOn(fmt_step);
    pre_push_step.dependOn(lint_step);
}

/// The macOS probe (decision 15). Unlike the io_uring probe it needs no container, because the
/// kernel it asks about is the one running the build, so `zig build test` runs it on a Mac and
/// skips it everywhere else.
fn add_macos_probe(b: *std.Build, pepegrillo: *std.Build.Module) *std.Build.Step {
    const probe = b.addExecutable(.{
        .name = "macos_probe",
        .root_module = tool_module(b, pepegrillo, "tools/macos_probe.zig"),
    });
    const step = b.step("macos-probe", "Ask this kernel what its datagram options do");
    step.dependOn(&b.addRunArtifact(probe).step);
    return step;
}

/// `zig build test-<name>`: the tests of one module, or of the tools, with nothing else in the
/// graph. `zig build test` is the check that must pass; these steps are the inner loop of a
/// mutation, which is run against the narrowest target that can catch it.
/// The spin budget the second run of each conformance suite gives its loops, in nanoseconds: the
/// 50 µs decision 13 measured.
const conformance_spin_ns = "50000";

fn add_narrow_test_step(b: *std.Build, name: []const u8) *std.Build.Step {
    return b.step(
        b.fmt("test-{s}", .{name}),
        b.fmt("Run the {s} tests alone, with nothing else in the graph", .{name}),
    );
}

/// A host module that imports `pepegrillo`, compiled in Debug: every tool, and nothing else.
fn tool_module(
    b: *std.Build,
    pepegrillo: *std.Build.Module,
    root_source_file: []const u8,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(root_source_file),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    module.addImport("pepegrillo", pepegrillo);
    return module;
}

/// `zig build hook-check`: .githooks/pre-push must be byte-identical to the hook of the pinned
/// pepegrillo. After a pepegrillo bump, copy the new hook over it.
fn add_hook_check_step(b: *std.Build, pepegrillo: *std.Build.Dependency) *std.Build.Step {
    const compare = b.addSystemCommand(&.{"cmp"});
    compare.addFileArg(pepegrillo.path("hooks/pre-push"));
    compare.addFileArg(b.path(pre_push_hook));
    const step = b.step(
        "hook-check",
        "Require " ++ pre_push_hook ++ " to match pepegrillo's hooks/pre-push; copy it when not",
    );
    step.dependOn(&compare.step);
    return step;
}

/// `zig build lint-commits`: the Conventional Commit rules of CLAUDE.md over the commits this
/// branch adds. `zig build install-commit-lint` installs the linter alone, which
/// .githooks/pre-push runs when zig-out/bin/commit_lint is missing.
fn add_commit_lint_step(
    b: *std.Build,
    pepegrillo: *std.Build.Module,
    install_step: *std.Build.Step,
) void {
    const tool = b.addExecutable(.{
        .name = "commit_lint",
        .root_module = tool_module(b, pepegrillo, "tools/commit_lint.zig"),
    });
    const install_tool = b.addInstallArtifact(tool, .{});
    install_step.dependOn(&install_tool.step);
    const install_tool_step = b.step(
        "install-commit-lint",
        "Install the commit-message linter alone",
    );
    install_tool_step.dependOn(&install_tool.step);
    const run = b.addRunArtifact(tool);
    run.addArgs(&.{ "--range", commit_lint_range });
    const step = b.step("lint-commits", "Check the commit messages this branch adds");
    step.dependOn(&run.step);
}

fn add_hooks_step(b: *std.Build) void {
    const run = b.addSystemCommand(&.{ "git", "config", "core.hooksPath", hooks_directory });
    const step = b.step("hooks", "Point this clone's core.hooksPath at " ++ hooks_directory);
    step.dependOn(&run.step);
}

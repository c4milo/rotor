//! `zig build lint`: the cognitive-complexity score, then the tools/lint rules over the tree, then
//! the same rules over a canary tree. build.zig stays short (CLAUDE.md, Layout), so the wiring
//! is in this file.
//!
//! The rules run with no `--rule` argument, so every rule tools/lint/main.zig registers checks the
//! build. A clean tree cannot show that: a run that dropped a rule passes a tree that rule would
//! have passed anyway. The canary tree shows it. It is a tree written into the build cache holding
//! one violation of every rule, and the lint must exit 1 over it and print each rule of
//! `canary_rules` on stdout. The complexity score has a canary of its own: a function scoring one
//! over the threshold, which the scorer must refuse.
const std = @import("std");

/// The cognitive-complexity threshold of CLAUDE.md (Conventions). Never raised: a function over
/// it is split.
const cognitive_complexity_max = "15";

/// Every rule the canary must see reported: every rule tools/lint/main.zig registers.
const canary_rules = [_][]const u8{
    "heap",
    "determinism",
    "unbounded-loop",
    "relative-import",
    "markdown",
    "file-length",
    "magic-numbers",
    "defer-order",
    "unreleased-acquire",
    "static-alignment",
    "global-state",
    "undefined-fill",
    "standard-terms",
};

/// The most lines a hand-written file may hold (tools/lint/file_length.zig).
const file_length_lines_max = 500;

/// One violation of each Zig rule under `src/`, then enough comment lines to pass the file-length
/// limit.
const canary_source =
    \\const std = @import("std");
    \\const other = @import("/canary/other.zig");
    \\var canary_allocator: std.mem.Allocator = undefined;
    \\var shared: u32 = 0;
    \\const silence_ns = shared;
    \\pub fn canary(allocator: std.mem.Allocator) !void {
    \\    _ = allocator;
    \\    _ = std.time;
    \\    while (true) {}
    \\    var buffer: [4096]u8 = undefined;
    \\    _ = &buffer;
    \\    try connect_all(&client);
    \\    defer close_all();
    \\}
    \\
++ "//\n" ** file_length_lines_max;

/// A function that scores exactly one over `cognitive_complexity_max`: five nested `if`s score
/// 1 + 2 + 3 + 4 + 5 and the sixth scores 1. The complexity run over it must exit 1, so raising
/// the threshold by even one fails the build.
const canary_complex_source =
    \\pub fn canary(a: bool, b: bool, c: bool, d: bool, e: bool, f: bool) u32 {
    \\    if (a) {
    \\        if (b) {
    \\            if (c) {
    \\                if (d) {
    \\                    if (e) return 5;
    \\                }
    \\            }
    \\        }
    \\    }
    \\    if (f) return 1;
    \\    return 0;
    \\}
    \\
;

/// A fence with no language, which the markdown rule refuses.
const canary_markdown =
    \\# canary
    \\
    \\```
    \\code
    \\```
    \\
;

pub const Options = struct {
    /// Every directory the complexity score reads, beside build.zig itself.
    source_directories: []const []const u8,
    /// Every single file the complexity score reads beside those directories.
    source_files: []const []const u8 = &.{},
    /// Every directory the tools/lint rules read.
    rule_directories: []const []const u8,
    /// Every single file the tools/lint rules read beside those directories.
    rule_files: []const []const u8,
    /// The complexity tool, built on pepegrillo.
    complexity: *std.Build.Step.Compile,
    /// The tools/lint driver, built on pepegrillo.
    rules: *std.Build.Step.Compile,
};

pub fn add(b: *std.Build, options: Options) *std.Build.Step {
    const complexity_run = b.addRunArtifact(options.complexity);
    complexity_run.addArgs(&.{ "--max", cognitive_complexity_max });
    complexity_run.addFileArg(b.path("build.zig"));
    for (options.source_directories) |directory| {
        complexity_run.addDirectoryArg(b.path(directory));
    }
    for (options.source_files) |file| complexity_run.addFileArg(b.path(file));

    const complexity_canary = b.addWriteFiles();
    const complexity_canary_run = b.addRunArtifact(options.complexity);
    complexity_canary_run.addArgs(&.{ "--max", cognitive_complexity_max });
    complexity_canary_run.addFileArg(complexity_canary.add("canary.zig", canary_complex_source));
    complexity_canary_run.expectExitCode(1);
    complexity_canary_run.addCheck(.{ .expect_stdout_match = "scored 16 (max 15)" });
    complexity_canary_run.step.dependOn(&complexity_run.step);

    const tree_run = b.addRunArtifact(options.rules);
    for (options.rule_directories) |directory| tree_run.addDirectoryArg(b.path(directory));
    for (options.rule_files) |file| tree_run.addFileArg(b.path(file));
    tree_run.step.dependOn(&complexity_canary_run.step);

    const canary_run = b.addRunArtifact(options.rules);
    canary_run.addDirectoryArg(add_canary_tree(b));
    canary_run.expectExitCode(1);
    for (canary_rules) |rule| {
        canary_run.addCheck(.{ .expect_stdout_match = b.fmt("[{s}]", .{rule}) });
    }
    canary_run.step.dependOn(&tree_run.step);

    const lint_step = b.step("lint", "Score cognitive complexity, then run the tools/lint rules");
    lint_step.dependOn(&canary_run.step);
    return lint_step;
}

/// One violation of `unreleased-acquire`, which reads `bench` alone
/// (`tools/lint/unreleased_acquire.zig` says why), so the src canary cannot carry it. It violates
/// that rule and no other: `canary_source` already carries the file-length one.
const canary_bench_source =
    \\pub fn canary() !void {
    \\    const socket = try open_socket(.ipv4);
    \\    try connect_now(socket);
    \\}
;

fn add_canary_tree(b: *std.Build) std.Build.LazyPath {
    const tree = b.addWriteFiles();
    _ = tree.add("src/core/canary.zig", canary_source);
    _ = tree.add("bench/echo/canary.zig", canary_bench_source);
    _ = tree.add("docs/canary.md", canary_markdown);
    return tree.getDirectory();
}

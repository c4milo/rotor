//! standard-terms: a name uses the term that programmers already know (CLAUDE.md, Conventions).
//!
//! The rule is pepegrillo's `standard_terms`, with its own list of made-up words. This file holds
//! rotor's configuration of it: every Zig file that the lint walks.

const std = @import("std");
const pepegrillo = @import("pepegrillo");
const lint = pepegrillo.lint;

const Rule = lint.rules.standard_terms.Rule(.{ .scope = .{ .extensions = &.{".zig"} } });
pub const name = Rule.name;
pub const check = Rule.check;

// Tests.

const testing = std.testing;
const harness = lint.harness;

test "standard-terms refuses a made-up word in every directory that the lint walks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "src/core/core.zig", "bench/echo/echo.zig", "tools/probe.zig" }) |path| {
        const findings = try harness.run(arena_state.allocator(), Rule, path, "const silence_ns = 1;");
        try harness.expect_messages(findings, &.{
            "\"silence_ns\" holds \"silence\": use the standard term, such as timeout or idle",
        });
    }
}

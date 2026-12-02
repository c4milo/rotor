//! `zig build xdp-probe`: builds tools/xdp_probe.zig, the AF_XDP probe of decision 36, for this
//! host and installs it as zig-out/bin/xdp_probe. tools/xdp_probe.sh runs it as root over a veth
//! pair. `zig build test` runs only the probe's unit tests, and only on a Linux host: the probe
//! itself needs root and adds a device to the host, so no gate runs it. build.zig stays short
//! (CLAUDE.md, Layout), so the wiring is in this file.
const std = @import("std");

const probe_source = "tools/xdp_probe.zig";
const probe_name = "xdp_probe";
const check_source = "tools/xdp_check.zig";
const check_name = "xdp_check";

/// Adds the `xdp-probe` step, and returns the step that runs the probe's unit tests, or null on a
/// host that is not Linux. Like the other tools, the probe builds in Debug: it never ships. It
/// imports `rotor`, the public module, as a program does, for its question 7 (decision 36).
pub fn add(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    rotor: *std.Build.Module,
) ?*std.Build.Step {
    const step = b.step("xdp-probe", "Build the AF_XDP probe of decision 36 into zig-out/bin");
    if (target.result.os.tag != .linux) {
        step.dependOn(&b.addFail("xdp_probe runs on Linux alone").step);
        return null;
    }
    const module = b.createModule(.{
        .root_source_file = b.path(probe_source),
        .target = target,
        .optimize = .Debug,
    });
    module.addImport("rotor", rotor);
    const probe = b.addExecutable(.{ .name = probe_name, .root_module = module });
    step.dependOn(&b.addInstallArtifact(probe, .{}).step);
    const tests = b.addTest(.{ .name = probe_name, .root_module = module });
    add_check(b, target, rotor);
    return &b.addRunArtifact(tests).step;
}

/// Adds the `xdp-check` step: `tools/xdp_check.zig`, which runs `rotor.xdp` on a real device with
/// rotor's public API alone (decision 36, step 2). `tools/xdp_check.sh` runs it as root.
fn add_check(b: *std.Build, target: std.Build.ResolvedTarget, rotor: *std.Build.Module) void {
    const step = b.step("xdp-check", "Build the check of rotor.xdp, decision 36, into zig-out/bin");
    const module = b.createModule(.{
        .root_source_file = b.path(check_source),
        .target = target,
        .optimize = .Debug,
    });
    module.addImport("rotor", rotor);
    const check = b.addExecutable(.{ .name = check_name, .root_module = module });
    step.dependOn(&b.addInstallArtifact(check, .{}).step);
}

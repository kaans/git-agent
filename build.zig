//! Build script for git-agents.
//!
//! Produces a single executable named `git-agents` so that git picks it up
//! as the `git agents` subcommand when it is on PATH. No libc is linked, so
//! Linux builds are fully static (no runtime dependencies).
//!
//!   zig build                        debug build -> zig-out/bin/git-agents
//!   zig build -Doptimize=ReleaseSmall
//!   zig build -Dtarget=x86_64-linux-musl
//!   zig build run -- list
//!   zig build test                   unit tests
//!   zig build test-integration       tests against a local bare repo (needs git)

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Library module: everything except the process entry point.
    // Shared by the executable and the test binaries.
    const lib_mod = b.addModule("git_agents", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "git-agents",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "git_agents", .module = lib_mod }},
        }),
    });
    b.installArtifact(exe);

    // zig build run -- <args>
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run git-agents");
    run_step.dependOn(&run_cmd.step);

    // zig build test
    const unit_tests = b.addTest(.{ .root_module = lib_mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);

    // zig build test-integration
    // Uses a local bare repository as remote and two simulated agents.
    // The tests drive the real binary; its path comes in as build option
    // `build_options.git_agents_bin`.
    const integ_options = b.addOptions();
    integ_options.addOptionPath("git_agents_bin", exe.getEmittedBin());
    const integ_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "git_agents", .module = lib_mod },
                .{ .name = "build_options", .module = integ_options.createModule() },
            },
        }),
    });
    const run_integ = b.addRunArtifact(integ_tests);
    const integ_step = b.step("test-integration", "Run integration tests (needs git)");
    integ_step.dependOn(&run_integ.step);
}

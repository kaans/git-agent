//! Build script for git-agents.
//!
//! Produces a single executable named `git-agents` so that git picks it up
//! as the `git agents` subcommand when it is on PATH. No libc is linked, so
//! Linux builds are fully static (no runtime dependencies).
//!
//!   zig build                        debug build -> zig-out/bin/git-agents
//!   zig build -Doptimize=ReleaseSmall
//!   zig build -Dtarget=x86_64-linux-musl
//!   zig build -Dtui=false            without the terminal UI (no libvaxis)
//!   zig build run -- list
//!   zig build test                   unit tests (library and TUI)
//!   zig build test-integration       tests against a local bare repo (needs git)
//!   zig build release                archives for every release target and
//!                                    SHA256SUMS in zig-out/release/

const std = @import("std");

/// The one place the version is written down: build.zig.zon.
const zon_version: []const u8 = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const want_tui = b.option(bool, "tui", "Build the terminal UI, `git agents tui` (default: true)") orelse true;

    const parts = addParts(b, target, optimize, want_tui);
    const lib_mod = parts.lib;
    const exe = parts.exe;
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
    if (parts.tui) |m| {
        const tui_tests = b.addTest(.{ .name = "tui", .root_module = m });
        test_step.dependOn(&b.addRunArtifact(tui_tests).step);
    }

    // zig build test-integration
    // Uses a local bare repository as remote and two simulated agents.
    // The tests drive the real binary; its path comes in as build option
    // `build_options.git_agents_bin`.
    const integ_options = b.addOptions();
    integ_options.addOptionPath("git_agents_bin", exe.getEmittedBin());
    integ_options.addOption([]const u8, "version", zon_version);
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

    // zig build release
    const release_step = b.step("release", "Archives for every release target, and SHA256SUMS");
    if (want_tui) {
        addRelease(b, release_step);
    } else {
        const fail = b.addFail("zig build release builds with the TUI: drop -Dtui=false");
        release_step.dependOn(&fail.step);
    }
}

const Parts = struct {
    /// Everything except the process entry point and the TUI. Shared by the
    /// executable and the test binaries.
    lib: *std.Build.Module,
    /// Null without the TUI, or while libvaxis is still being fetched.
    tui: ?*std.Build.Module,
    exe: *std.Build.Step.Compile,
};

/// The modules and the executable for one target.
fn addParts(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    want_tui: bool,
) Parts {
    const info = b.addOptions();
    info.addOption([]const u8, "version", zon_version);

    const lib_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "build_info", .module = info.createModule() }},
    });

    // The TUI is its own module so that libvaxis is only fetched and
    // compiled when it is wanted.
    const tui_mod: ?*std.Build.Module = if (!want_tui) null else blk: {
        const vaxis = b.lazyDependency("vaxis", .{ .target = target, .optimize = optimize }) orelse break :blk null;
        break :blk b.createModule(.{
            .root_source_file = b.path("src/tui/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "git_agents", .module = lib_mod },
                .{ .name = "vaxis", .module = vaxis.module("vaxis") },
            },
        });
    };

    const exe_options = b.addOptions();
    exe_options.addOption(bool, "tui", tui_mod != null);

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "git_agents", .module = lib_mod },
            .{ .name = "build_options", .module = exe_options.createModule() },
        },
    });
    if (tui_mod) |m| exe_mod.addImport("tui", m);

    return .{
        .lib = lib_mod,
        .tui = tui_mod,
        .exe = b.addExecutable(.{ .name = "git-agents", .root_module = exe_mod }),
    };
}

/// In the order the release page lists them: by name.
const release_targets = [_]std.Target.Query{
    .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .aarch64, .os_tag = .macos },
    .{ .cpu_arch = .aarch64, .os_tag = .windows },
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .x86_64, .os_tag = .macos },
    .{ .cpu_arch = .x86_64, .os_tag = .windows },
};

const release_dir: std.Build.InstallDir = .{ .custom = "release" };

/// `git-agents-<version>-<arch>-<os>`, one per target, cross-compiled
/// (ReleaseSafe, stripped, with the TUI). A `.tar.gz` with `bin/git-agents`,
/// and LICENSE, README.md and THIRD_PARTY_LICENSES in `share/doc/git-agents/`,
/// which install.sh unpacks into a prefix; for Windows a `.zip` with
/// `bin/git-agents.exe` and the documents at its top. All in
/// `zig-out/release/` with their `SHA256SUMS`. Needs `sh`, `tar` and `zip`.
fn addRelease(b: *std.Build, step: *std.Build.Step) void {
    const sums = b.addSystemCommand(&.{ "sh", "-c", sums_script, "sh" });
    const sums_file = sums.addOutputFileArg("SHA256SUMS");
    step.dependOn(&b.addInstallFileWithDir(sums_file, release_dir, "SHA256SUMS").step);

    for (release_targets) |query| {
        const exe = addParts(b, b.resolveTargetQuery(query), .safe, true).exe;
        // Debug info would make the binaries several times larger. Stack
        // traces show addresses instead.
        exe.root_module.strip = true;

        const t = exe.rootModuleTarget();
        const windows = t.os.tag == .windows;
        const name = b.fmt("git-agents-{s}-{t}-{t}", .{ zon_version, t.cpu.arch, t.os.tag });
        const archive_name = b.fmt("{s}.{s}", .{ name, if (windows) "zip" else "tar.gz" });

        const pack = b.addSystemCommand(&.{ "sh", "-c", pack_script, "sh" });
        // Keeps macOS's tar from adding ._ files with extended attributes.
        pack.setEnvironmentVariable("COPYFILE_DISABLE", "1");
        const archive = pack.addOutputFileArg(archive_name);
        _ = pack.addOutputDirectoryArg("stage");
        pack.addArg(name);
        pack.addArgs(&.{ "x", if (windows) "bin/git-agents.exe" else "bin/git-agents" });
        pack.addFileArg(exe.getEmittedBin());
        // Windows has no share/: the documents go next to bin\.
        const doc_dir = if (windows) "" else "share/doc/git-agents/";
        for ([_][]const u8{ "LICENSE", "README.md", "THIRD_PARTY_LICENSES" }) |doc| {
            pack.addArgs(&.{ "f", b.fmt("{s}{s}", .{ doc_dir, doc }) });
            pack.addFileArg(b.path(doc));
        }

        sums.addFileArg(archive);
        step.dependOn(&b.addInstallFileWithDir(archive, release_dir, archive_name).step);
    }
}

/// `sh -c pack_script sh <archive> <stage dir> <name> [<kind> <path> <source>]...`
/// puts each source at `<name>/<path>` in the stage directory, then
/// archives `<name>` by the archive's extension. Kinds: `f` a file, `x` an
/// executable.
const pack_script =
    \\set -eu
    \\archive="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
    \\stage=$2 name=$3
    \\shift 3
    \\rm -rf "${stage:?}/$name"
    \\while [ $# -gt 0 ]; do
    \\  dest="$stage/$name/$2"
    \\  mkdir -p "$(dirname "$dest")"
    \\  case $1 in
    \\    f) cp "$3" "$dest" && chmod 644 "$dest" ;;
    \\    x) cp "$3" "$dest" && chmod 755 "$dest" ;;
    \\  esac
    \\  shift 3
    \\done
    \\cd "$stage"
    \\rm -f "$archive"
    \\case $archive in
    \\  *.zip) zip -qrX "$archive" "$name" ;;
    \\  *) tar -czf "$archive" "$name" ;;
    \\esac
;

/// `sh -c sums_script sh <output> <file>...`: `sha256sum`'s format, by
/// file name.
const sums_script =
    \\set -eu
    \\out=$1
    \\shift
    \\if command -v sha256sum >/dev/null; then sum="sha256sum"; else sum="shasum -a 256"; fi
    \\: > "$out"
    \\for f; do (cd "$(dirname "$f")" && $sum "$(basename "$f")") >> "$out"; done
;

//! Entry point of the `git-agents` binary (invoked by git as `git agents`).

const std = @import("std");
const git_agents = @import("git_agents");
const build_options = @import("build_options");

const tui = if (build_options.tui) @import("tui") else struct {};

pub const std_options: std.Options = .{
    // libvaxis logs debug output (e.g. on every resize) that must not leak
    // into the user's terminal.
    .log_scope_levels = &.{.{ .scope = .vaxis, .level = .warn }},
};

/// With the TUI, a panic first gives the terminal back: cooked mode, the
/// main screen, no mouse reports.
pub const panic = std.debug.FullPanic(
    if (build_options.tui) tui.panic else std.debug.defaultPanic,
);

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // The tool runs unattended (agents, watch loop): let git fail instead of
    // waiting for a username/password prompt, unless the user says otherwise.
    if (!init.environ_map.contains("GIT_TERMINAL_PROMPT")) {
        try init.environ_map.put("GIT_TERMINAL_PROMPT", "0");
    }

    const code = git_agents.cli.run(.{
        .arena = arena,
        .gpa = init.gpa,
        .io = init.io,
        .environ_map = init.environ_map,
        .tui = if (build_options.tui) tui.run else null,
    }, args[1..]);
    std.process.exit(code);
}

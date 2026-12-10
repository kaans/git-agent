//! Subcommand dispatch for `git agents <command>`.

const std = @import("std");
const Io = std.Io;
const args_mod = @import("args.zig");
const common = @import("common.zig");

pub const args = args_mod;
pub const Context = common.Context;
pub const commands = struct {
    pub const status = @import("commands/status.zig");
    pub const list = @import("commands/list.zig");
    pub const check = @import("commands/check.zig");
    pub const watch = @import("commands/watch.zig");
};

/// Environment variable that provides the default for --agent.
pub const agent_env_var = "GIT_AGENTS_ID";

pub const exit_usage: u8 = 2;
pub const exit_failure: u8 = 3;

pub const usage =
    \\usage: git agents <command> [options]
    \\
    \\commands:
    \\  status --agent <id> --state <working|idle|blocked>
    \\         [--plan <plan-id>] [--files <p1,p2>] [--msg "<text>"] [--push]
    \\      Publish what this agent is working on (refs/agents/<id>).
    \\  list   [--active-only] [--fetch]
    \\      Show the latest status of all agents.
    \\  check  --files <p1,p2> [--agent <id>] [--fetch]
    \\      Exit 1 if another active agent works on the same files/directories.
    \\  watch  [--interval <seconds>] [--all] [--count <n>]
    \\      Live monitor; fetches refs/agents/* with backoff.
    \\
    \\common options:
    \\  --agent <id>             own agent id (default: $GIT_AGENTS_ID)
    \\  --remote <name>          remote to sync with (default: origin)
    \\  --stale-after <seconds>  ignore claims older than this (default: 1800)
    \\
    \\exit codes: 0 ok, 1 conflict (check), 2 usage error, 3 git failure
    \\
;

/// Runs the CLI and returns the process exit code. `arena` must live until
/// the process exits.
pub fn run(
    arena: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    argv: []const []const u8,
) u8 {
    var out_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    const out = &out_file.interface;

    var diag: args_mod.Diagnostic = .{};
    const command = args_mod.parse(arena, argv, environ_map.get(agent_env_var), &diag) catch |err| {
        if (err == error.OutOfMemory) {
            std.debug.print("git-agents: out of memory\n", .{});
            return exit_failure;
        }
        std.debug.print("git-agents: {s}\n\n{s}", .{ diag.message, usage });
        return exit_usage;
    };

    var ctx: Context = .{
        .arena = arena,
        .io = io,
        .out = out,
        .git = .{ .arena = arena, .io = io, .environ_map = environ_map },
    };

    const result = switch (command) {
        .help => blk: {
            out.writeAll(usage) catch {};
            break :blk @as(anyerror!u8, 0);
        },
        .status => |o| commands.status.run(&ctx, o),
        .list => |o| commands.list.run(&ctx, o),
        .check => |o| commands.check.run(&ctx, o),
        .watch => |o| commands.watch.run(&ctx, o),
    };
    const code = result catch |err| blk: {
        switch (err) {
            error.GitFailed => std.debug.print("git-agents: git failed:\n{s}\n", .{ctx.git.last_error}),
            error.FileNotFound => std.debug.print("git-agents: git executable not found in PATH\n", .{}),
            // Output was closed by the reader (e.g. `| head`): not an error.
            error.WriteFailed => return 0,
            else => std.debug.print("git-agents: {t}\n", .{err}),
        }
        break :blk exit_failure;
    };
    out.flush() catch {};
    return code;
}

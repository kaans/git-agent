//! Subcommand dispatch for `git agents <command>`.

const std = @import("std");
const Io = std.Io;
const args_mod = @import("args.zig");
const common = @import("common.zig");

pub const args = args_mod;
pub const Context = common.Context;
pub const sanitize = common.sanitize;
pub const fmtAge = common.fmtAge;
pub const commands = struct {
    pub const status = @import("commands/status.zig");
    pub const list = @import("commands/list.zig");
    pub const check = @import("commands/check.zig");
    pub const watch = @import("commands/watch.zig");
    pub const hook = @import("commands/hook.zig");
    pub const mcp = @import("commands/mcp.zig");
};

/// Environment variable that provides the default for --agent.
pub const agent_env_var = "GIT_AGENTS_ID";

/// The version of this build, from build.zig.zon.
pub const version: []const u8 = @import("build_info").version;

pub const exit_usage: u8 = 2;
pub const exit_failure: u8 = 3;

/// What the process hands to the CLI.
pub const Env = struct {
    /// Lives until the process exits.
    arena: std.mem.Allocator,
    /// For long-running parts (the TUI) that free what they allocate.
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *std.process.Environ.Map,
    /// The terminal UI, if it was built in (`-Dtui`). It lives in its own
    /// module, which depends on this one, so it is passed in.
    tui: ?*const fn (env: Env, opts: args_mod.TuiArgs) anyerror!u8 = null,
};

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
    \\  tui    [--interval <seconds>] [--all]
    \\      Interactive terminal UI: agents, claimed files and conflicts.
    \\  hook   <session-start|user-prompt-submit|pre-tool-use|post-tool-use|session-end>
    \\         [--on-conflict <allow|ask|deny>] [--fetch-interval <seconds>]
    \\         [--refresh-after <seconds>] [--no-push]
    \\      Claude Code hook (event JSON on stdin): claims edited files for this
    \\      agent; warns about (or asks, denies) edits of files others claim.
    \\  mcp    [--repo <dir>]
    \\      MCP server on stdio with the tools list_agents, check_files, set_status.
    \\  version
    \\      Print the version.
    \\
    \\common options:
    \\  --agent <id>             own agent id (default: $GIT_AGENTS_ID)
    \\  --remote <name>          remote to sync with (default: origin)
    \\  --stale-after <seconds>  ignore claims older than this (default: 1800)
    \\
    \\exit codes: 0 ok, 1 conflict (check), 2 usage error, 3 git failure
    \\
;

/// Runs the CLI and returns the process exit code.
pub fn run(env: Env, argv: []const []const u8) u8 {
    var out_buffer: [4096]u8 = undefined;
    var out_file = Io.File.stdout().writer(env.io, &out_buffer);
    const out = &out_file.interface;

    var diag: args_mod.Diagnostic = .{};
    const command = args_mod.parse(env.arena, argv, env.environ_map.get(agent_env_var), &diag) catch |err| {
        if (err == error.OutOfMemory) {
            std.debug.print("git-agents: out of memory\n", .{});
            return exit_failure;
        }
        // A Claude Code hook must not fail with 2: that blocks the prompt
        // or the tool. A plugin newer than this binary may use events or
        // options it does not know yet.
        if (argv.len > 0 and std.mem.eql(u8, argv[0], "hook")) {
            std.debug.print("git-agents hook: {s} (ignored; update git-agents)\n", .{diag.message});
            return 0;
        }
        std.debug.print("git-agents: {s}\n\n{s}", .{ diag.message, usage });
        return exit_usage;
    };

    var ctx: Context = .{
        .arena = env.arena,
        .io = env.io,
        .out = out,
        .git = .{ .arena = env.arena, .io = env.io, .environ_map = env.environ_map },
    };

    const result = switch (command) {
        .help => blk: {
            out.writeAll(usage) catch {};
            break :blk @as(anyerror!u8, 0);
        },
        .version => blk: {
            out.print("git-agents version {s}\n", .{version}) catch {};
            break :blk @as(anyerror!u8, 0);
        },
        .status => |o| commands.status.run(&ctx, o),
        .list => |o| commands.list.run(&ctx, o),
        .check => |o| commands.check.run(&ctx, o),
        .watch => |o| commands.watch.run(&ctx, o),
        .hook => |o| commands.hook.run(&ctx, env.environ_map, o),
        .mcp => |o| blk: {
            var server: commands.mcp.Server = .{ .io = env.io, .environ_map = env.environ_map, .opts = o, .version = version };
            break :blk server.serve(env.gpa);
        },
        .tui => |o| if (env.tui) |tui| tui(env, o) else blk: {
            std.debug.print("git-agents: this build has no terminal UI (built with -Dtui=false)\n", .{});
            break :blk @as(anyerror!u8, exit_usage);
        },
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

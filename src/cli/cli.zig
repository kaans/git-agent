//! Subcommand dispatch for `git agents <command>`.

const std = @import("std");
const args_mod = @import("args.zig");

pub const args = args_mod;
pub const commands = struct {
    pub const status = @import("commands/status.zig");
    pub const list = @import("commands/list.zig");
    pub const check = @import("commands/check.zig");
    pub const watch = @import("commands/watch.zig");
};

pub const usage =
    \\usage: git agents <command> [options]
    \\
    \\commands:
    \\  status --agent <id> --state <working|idle|blocked>
    \\         [--plan <plan-id>] [--files <p1,p2>] [--msg "<text>"] [--push]
    \\  list   [--active-only]
    \\  check  --files <p1,p2>
    \\  watch  [--interval <seconds>]
    \\
;

/// Runs the CLI and returns the process exit code.
pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) u8 {
    _ = allocator;
    _ = io;
    if (argv.len == 0) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    // TODO: parse argv with args.parse() and dispatch to commands.*.run().
    std.debug.print("git-agents: '{s}' is not implemented yet\n", .{argv[0]});
    return 1;
}

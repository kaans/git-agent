//! `git agents status`: write a status commit to refs/agents/<agent-id>, optionally push it.

const std = @import("std");
const args = @import("../args.zig");
const Context = @import("../common.zig").Context;
const codec = @import("../../protocol/codec.zig");
const status_mod = @import("../../protocol/status.zig");

pub fn run(ctx: *Context, opts: args.StatusArgs) !u8 {
    try write(ctx, opts);
    if (!opts.push) {
        try ctx.out.print("{s}: {t} (local only, not pushed)\n", .{ opts.agent, opts.state });
        return 0;
    }
    ctx.git.pushAgent(opts.remote, opts.agent) catch |err| switch (err) {
        error.GitFailed => {
            std.debug.print("git-agents: status saved locally, but push to '{s}' failed:\n{s}\n", .{ opts.remote, ctx.git.last_error });
            return 3;
        },
        else => return err,
    };
    try ctx.out.print("{s}: {t} (pushed to {s})\n", .{ opts.agent, opts.state, opts.remote });
    return 0;
}

/// Writes the local ref only; `opts.push` is ignored.
pub fn write(ctx: *Context, opts: args.StatusArgs) !void {
    // Store paths normalized so that every reader compares the same form.
    const files = try ctx.arena.alloc([]const u8, opts.files.len);
    for (opts.files, files) |raw, *f| {
        const p = status_mod.normalizePath(raw);
        f.* = if (p.len == 0) "." else p;
    }

    const payload = try codec.encode(ctx.arena, .{
        .agent_id = opts.agent,
        .state = opts.state,
        .timestamp = ctx.now(),
        .plan_id = opts.plan,
        .files = files,
        .msg = opts.msg,
    });
    try ctx.git.writeStatus(opts.agent, payload);
}

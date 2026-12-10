//! `git agents list`: show the latest status of every refs/agents/* ref.

const std = @import("std");
const args = @import("../args.zig");
const common = @import("../common.zig");

pub fn run(ctx: *common.Context, opts: args.ListArgs) !u8 {
    if (opts.fetch) try ctx.git.fetchAgents(opts.remote, opts.agent);
    const statuses = try ctx.loadStatuses();
    _ = try common.renderTable(ctx.arena, ctx.out, statuses, .{
        .now = ctx.now(),
        .stale_after_s = opts.stale_after_s,
        .active_only = opts.active_only,
    });
    return 0;
}

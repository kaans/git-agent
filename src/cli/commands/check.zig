//! `git agents check`: exit non-zero if other active agents touch the given paths.

const std = @import("std");
const args = @import("../args.zig");
const common = @import("../common.zig");

/// Exit code when another active agent works on an overlapping path.
pub const exit_conflict: u8 = 1;

pub fn run(ctx: *common.Context, opts: args.CheckArgs) !u8 {
    if (opts.fetch) try ctx.git.fetchAgents(opts.remote, opts.agent);
    const statuses = try ctx.loadStatuses();
    const now = ctx.now();

    const conflicts = try common.findConflicts(ctx.arena, statuses, opts.agent, opts.files, now, opts.stale_after_s);
    for (conflicts) |c| {
        try ctx.out.writeAll("conflict: ");
        try common.writeConflict(ctx.arena, ctx.out, c, now);
        try ctx.out.writeByte('\n');
    }
    if (conflicts.len == 0) {
        try ctx.out.writeAll("ok: no other active agent works on these paths\n");
        return 0;
    }
    return exit_conflict;
}

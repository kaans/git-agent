//! `git agents check`: exit non-zero if other active agents touch the given paths.

const std = @import("std");
const args = @import("../args.zig");
const common = @import("../common.zig");
const status_mod = @import("../../protocol/status.zig");

/// Exit code when another active agent works on an overlapping path.
pub const exit_conflict: u8 = 1;

pub fn run(ctx: *common.Context, opts: args.CheckArgs) !u8 {
    if (opts.fetch) try ctx.git.fetchAgents(opts.remote, opts.agent);
    const statuses = try ctx.loadStatuses();
    const now = ctx.now();

    var conflicts: usize = 0;
    for (statuses) |s| {
        if (opts.agent) |own| if (std.mem.eql(u8, own, s.agent_id)) continue;
        if (!s.isActive(now, opts.stale_after_s)) continue;
        for (s.files) |theirs| {
            for (opts.files) |mine| {
                if (!status_mod.pathsOverlap(mine, theirs)) continue;
                conflicts += 1;
                try ctx.out.print("conflict: {s} overlaps {s} of agent {s} ({t}, {s} ago", .{
                    mine,
                    try common.sanitize(ctx.arena, theirs),
                    s.agent_id,
                    s.state,
                    try common.fmtAge(ctx.arena, s.ageSeconds(now)),
                });
                if (s.plan_id) |p| try ctx.out.print(", plan {s}", .{try common.sanitize(ctx.arena, p)});
                if (s.msg) |m| try ctx.out.print(", \"{s}\"", .{try common.sanitize(ctx.arena, m)});
                try ctx.out.writeAll(")\n");
            }
        }
    }

    if (conflicts == 0) {
        try ctx.out.writeAll("ok: no other active agent works on these paths\n");
        return 0;
    }
    return exit_conflict;
}

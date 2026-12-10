//! `git agents watch`: live monitor that fetches refs/agents/* with backoff.
//!
//! On a terminal the screen is redrawn after every fetch. When stdout is a
//! pipe (e.g. an orchestrator agent reads it), the table is printed only
//! when something changed.

const std = @import("std");
const Io = std.Io;
const args = @import("../args.zig");
const common = @import("../common.zig");
const Backoff = @import("../../sync/backoff.zig").Backoff;

pub fn run(ctx: *common.Context, opts: args.WatchArgs) !u8 {
    const tty = Io.File.stdout().isTty(ctx.io) catch false;
    // The redraw uses escape sequences; older Windows consoles need them
    // turned on.
    if (tty) Io.File.stdout().enableAnsiEscapeCodes(ctx.io) catch {};
    var backoff: Backoff = .init(opts.interval_s);
    var last_snapshot: ?[]const u8 = null;
    var cycle: u32 = 0;

    while (true) {
        var fetch_error: ?[]const u8 = null;
        ctx.git.fetchAgents(opts.remote, opts.agent) catch |err| switch (err) {
            error.GitFailed => fetch_error = ctx.git.last_error,
            else => return err,
        };

        const snapshot = try ctx.git.snapshot();
        const changed = last_snapshot == null or !std.mem.eql(u8, last_snapshot.?, snapshot);
        last_snapshot = snapshot;

        if (fetch_error != null) {
            backoff.onError();
        } else if (changed) {
            backoff.onChange();
        } else {
            backoff.onUnchanged();
        }

        var random: [4]u8 = undefined;
        ctx.io.random(&random);
        const delay_ms = backoff.nextDelayMs(std.mem.readInt(u32, &random, .little));

        cycle += 1;
        const last = if (opts.count) |n| cycle >= n else false;

        if (tty or changed) {
            if (tty) try ctx.out.writeAll("\x1b[H\x1b[2J");
            const statuses = try ctx.loadStatuses();
            _ = try common.renderTable(ctx.arena, ctx.out, statuses, .{
                .now = ctx.now(),
                .stale_after_s = opts.stale_after_s,
                .active_only = !opts.all,
            });
            if (tty and !last) {
                try ctx.out.print("\nremote {s}, next fetch in {d}s (Ctrl-C to quit)\n", .{ opts.remote, (delay_ms + 500) / 1000 });
            } else if (!tty) {
                try ctx.out.writeByte('\n');
            }
        }
        if (fetch_error) |msg| {
            try ctx.out.flush();
            std.debug.print("git-agents: fetch from '{s}' failed, retrying in {d}s:\n{s}\n", .{ opts.remote, (delay_ms + 500) / 1000, msg });
        }
        try ctx.out.flush();

        if (last) return if (fetch_error == null) 0 else 3;
        try ctx.io.sleep(.fromMilliseconds(@intCast(delay_ms)), .awake);
    }
}

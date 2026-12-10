//! Shared by the subcommands: execution context, loading of agent statuses
//! and the table rendering used by `list` and `watch`.

const std = @import("std");
const Io = std.Io;
const Git = @import("../git/plumbing.zig").Git;
const store = @import("../store.zig");
const status_mod = @import("../protocol/status.zig");
const AgentStatus = status_mod.AgentStatus;

pub const Context = struct {
    /// Lives until the process exits; nothing is freed individually.
    arena: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    git: Git,

    /// Current unix time in seconds.
    pub fn now(ctx: *const Context) i64 {
        return Io.Timestamp.now(ctx.io, .real).toSeconds();
    }

    /// Latest status of every agent ref, sorted by agent id. Payloads that
    /// cannot be decoded (e.g. written by a newer version) are skipped with
    /// a warning on stderr.
    pub fn loadStatuses(ctx: *Context) ![]AgentStatus {
        return store.loadStatuses(&ctx.git, false);
    }
};

/// One of `paths` overlaps a path claimed by another active agent.
pub const Conflict = struct {
    path: []const u8,
    theirs: []const u8,
    status: AgentStatus,
};

/// Every overlap between `paths` and the claims of active agents other than
/// `own_agent`, in agent order.
pub fn findConflicts(
    arena: std.mem.Allocator,
    statuses: []const AgentStatus,
    own_agent: ?[]const u8,
    paths: []const []const u8,
    now: i64,
    stale_after_s: i64,
) ![]Conflict {
    var list: std.ArrayList(Conflict) = .empty;
    for (statuses) |s| {
        if (own_agent) |own| if (std.mem.eql(u8, own, s.agent_id)) continue;
        if (!s.isActive(now, stale_after_s)) continue;
        for (s.files) |theirs| {
            for (paths) |mine| {
                if (!status_mod.pathsOverlap(mine, theirs)) continue;
                try list.append(arena, .{ .path = mine, .theirs = theirs, .status = s });
            }
        }
    }
    return list.items;
}

/// "src/a.zig overlaps src of agent bob (working, 5m ago, plan P1, "msg")".
pub fn writeConflict(arena: std.mem.Allocator, out: *Io.Writer, c: Conflict, now: i64) !void {
    const s = c.status;
    try out.print("{s} overlaps {s} of agent {s} ({t}, {s} ago", .{
        try sanitize(arena, c.path),
        try sanitize(arena, c.theirs),
        s.agent_id,
        s.state,
        try fmtAge(arena, s.ageSeconds(now)),
    });
    if (s.plan_id) |p| try out.print(", plan {s}", .{try sanitize(arena, p)});
    if (s.msg) |m| try out.print(", \"{s}\"", .{try sanitize(arena, m)});
    try out.writeAll(")");
}

pub const TableOptions = struct {
    now: i64,
    stale_after_s: i64,
    active_only: bool = false,
};

/// Writes one aligned row per agent. Returns the number of rows shown.
pub fn renderTable(
    arena: std.mem.Allocator,
    out: *Io.Writer,
    statuses: []const AgentStatus,
    opts: TableOptions,
) !usize {
    const headers = [_][]const u8{ "AGENT", "STATE", "AGE", "PLAN", "FILES", "MESSAGE" };
    const Row = [headers.len][]const u8;
    var rows: std.ArrayList(Row) = .empty;

    for (statuses) |s| {
        if (opts.active_only and !s.isActive(opts.now, opts.stale_after_s)) continue;
        const stale = s.isStale(opts.now, opts.stale_after_s);
        try rows.append(arena, .{
            try sanitize(arena, s.agent_id),
            if (stale) try std.fmt.allocPrint(arena, "{t} (stale)", .{s.state}) else @tagName(s.state),
            try fmtAge(arena, s.ageSeconds(opts.now)),
            try sanitize(arena, s.plan_id orelse "-"),
            if (s.files.len == 0) "-" else try sanitize(arena, try std.mem.join(arena, ",", s.files)),
            try sanitize(arena, s.msg orelse "-"),
        });
    }

    if (rows.items.len == 0) {
        try out.writeAll(if (opts.active_only) "no active agents\n" else "no agents\n");
        return 0;
    }

    var widths: [headers.len]usize = undefined;
    for (headers, &widths) |h, *w| w.* = h.len;
    for (rows.items) |row| {
        for (row, &widths) |cell, *w| w.* = @max(w.*, displayWidth(cell));
    }

    try writeRow(out, &headers, &widths);
    for (rows.items) |*row| try writeRow(out, row, &widths);
    return rows.items.len;
}

fn writeRow(out: *Io.Writer, cells: []const []const u8, widths: []const usize) !void {
    for (cells, widths, 0..) |cell, width, i| {
        try out.writeAll(cell);
        if (i + 1 == cells.len) break;
        try out.splatByteAll(' ', width - displayWidth(cell) + 2);
    }
    try out.writeByte('\n');
}

fn displayWidth(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Statuses come from other machines: replace control characters so that a
/// message can neither break the table nor inject terminal escape sequences.
pub fn sanitize(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    for (s) |c| {
        if (std.ascii.isControl(c)) break;
    } else return s;
    const copy = try arena.dupe(u8, s);
    for (copy) |*c| {
        if (std.ascii.isControl(c.*)) c.* = ' ';
    }
    return copy;
}

/// "42s", "5m", "3h", "2d".
pub fn fmtAge(arena: std.mem.Allocator, seconds: i64) ![]const u8 {
    const s: u64 = @intCast(@max(0, seconds));
    if (s < 60) return std.fmt.allocPrint(arena, "{d}s", .{s});
    if (s < 60 * 60) return std.fmt.allocPrint(arena, "{d}m", .{s / 60});
    if (s < 48 * 60 * 60) return std.fmt.allocPrint(arena, "{d}h", .{s / 3600});
    return std.fmt.allocPrint(arena, "{d}d", .{s / 86400});
}

test renderTable {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const statuses = [_]AgentStatus{
        .{ .agent_id = "alice", .state = .working, .timestamp = 940, .plan_id = "P1", .files = &.{ "src/a.zig", "src/lib" }, .msg = "refactor\x1b[2J" },
        .{ .agent_id = "bob", .state = .idle, .timestamp = 990 },
        .{ .agent_id = "carol", .state = .blocked, .timestamp = 100 },
    };

    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    const n = try renderTable(arena, &w, &statuses, .{ .now = 1000, .stale_after_s = 600 });
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqualStrings(
        \\AGENT  STATE            AGE  PLAN  FILES              MESSAGE
        \\alice  working          1m   P1    src/a.zig,src/lib  refactor [2J
        \\bob    idle             10s  -     -                  -
        \\carol  blocked (stale)  15m  -     -                  -
        \\
    , w.buffered());

    w = .fixed(&buf);
    try t.expectEqual(@as(usize, 1), try renderTable(arena, &w, &statuses, .{ .now = 1000, .stale_after_s = 600, .active_only = true }));
    try t.expect(std.mem.indexOf(u8, w.buffered(), "bob") == null);
    try t.expect(std.mem.indexOf(u8, w.buffered(), "carol") == null);

    w = .fixed(&buf);
    try t.expectEqual(@as(usize, 0), try renderTable(arena, &w, &.{}, .{ .now = 1000, .stale_after_s = 600 }));
    try t.expectEqualStrings("no agents\n", w.buffered());
}

test fmtAge {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expectEqualStrings("0s", try fmtAge(arena, -5));
    try t.expectEqualStrings("59s", try fmtAge(arena, 59));
    try t.expectEqualStrings("59m", try fmtAge(arena, 3599));
    try t.expectEqualStrings("47h", try fmtAge(arena, 47 * 3600 + 5));
    try t.expectEqualStrings("2d", try fmtAge(arena, 48 * 3600));
}

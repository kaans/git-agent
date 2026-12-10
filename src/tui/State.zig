//! What the TUI shows and what input does to it. No terminal in here: the
//! state is derived from the agent statuses and changed by actions, so all
//! of it is testable without one. `view.zig` draws it.

const std = @import("std");
const git_agents = @import("git_agents");
const status_mod = git_agents.protocol.status;
const AgentStatus = status_mod.AgentStatus;

const State = @This();

pub const View = enum { agents, files };

pub const Sort = enum {
    agent,
    state,
    age,

    pub fn label(s: Sort) []const u8 {
        return switch (s) {
            .agent => "name",
            .state => "state",
            .age => "newest",
        };
    }
};

/// What a click means. Whatever a frame draws as clickable is recorded in
/// `hits` with its target; mouse events are looked up there.
pub const Target = union(enum) {
    tab: View,
    /// A row of the view shown, by position in its rows.
    row: usize,
    toggle_all,
    cycle_sort,
    refresh,
    help,
    quit,
};

pub const Hit = struct {
    x: u16,
    y: u16,
    width: u16,
    target: Target,
};

pub const Action = union(enum) {
    /// Rows down (positive) or up.
    move: i32,
    /// Pages down (positive) or up.
    page: i32,
    home,
    end,
    view: View,
    next_view,
    toggle_all,
    cycle_sort,
    refresh,
    toggle_help,
    /// Escape: closes the help.
    back,
    quit,
    click: Target,
};

/// What the caller has to do after an action.
pub const Effect = enum { none, quit, refresh };

/// A claim of another active agent that overlaps one of this agent's.
pub const Conflict = struct {
    mine: []const u8,
    agent: []const u8,
    theirs: []const u8,
};

pub const AgentRow = struct {
    status: *const AgentStatus,
    stale: bool,
    /// Working or blocked, and not stale: its claims count.
    active: bool,
    /// The agent this TUI was started for (`--agent`).
    own: bool,
    conflicts: []const Conflict = &.{},
};

/// A path claimed by at least one active agent.
pub const Claim = struct {
    path: []const u8,
    /// Active agents claiming exactly this path.
    holders: []const *const AgentRow,
    /// Claims of other agents on a containing or contained path.
    overlaps: []const Overlap,

    pub const Overlap = struct { agent: *const AgentRow, path: []const u8 };

    pub fn conflict(c: Claim) bool {
        return c.holders.len > 1 or c.overlaps.len > 0;
    }
};

pub const Sync = struct {
    remote: []const u8,
    /// A fetch is running.
    fetching: bool = true,
    /// Unix seconds of the last successful fetch.
    last_fetch_at: ?i64 = null,
    next_fetch_at: ?i64 = null,
    /// Why the last fetch failed; null after a successful one.
    error_message: ?[]const u8 = null,
};

view: View = .agents,
sort: Sort = .agent,
/// Idle and stale agents too.
show_all: bool = false,
help: bool = false,
own_agent: ?[]const u8 = null,
stale_after_s: i64 = status_mod.default_stale_after_s,
sync: Sync,

/// As read from the repository; owned by the caller.
statuses: []const AgentStatus = &.{},
/// False until the first read came in.
loaded: bool = false,

/// Selected row per view, and the first row shown.
selected: [2]usize = .{ 0, 0 },
scroll: [2]usize = .{ 0, 0 },
/// The selected agent by id, so the selection follows it when rows move.
selected_agent_buf: [git_agents.git.refs.max_agent_id_len]u8 = undefined,
selected_agent_len: usize = 0,
/// Rows a page moves by: the height of the table as last drawn.
page_rows: usize = 10,

// Derived by `derive` for one frame; valid until the next call.
agents: []const AgentRow = &.{},
claims: []const Claim = &.{},
total_agents: usize = 0,
active_agents: usize = 0,
/// Active agents with at least one conflict.
conflicting_agents: usize = 0,
hits: std.ArrayList(Hit) = .empty,

/// Computes the rows of both views for `now`. Everything is allocated from
/// `arena`, which must stay untouched until the next call.
pub fn derive(s: *State, arena: std.mem.Allocator, now: i64) !void {
    s.hits = .empty;

    const all = try arena.alloc(AgentRow, s.statuses.len);
    for (s.statuses, all) |*st, *row| {
        row.* = .{
            .status = st,
            .stale = st.isStale(now, s.stale_after_s),
            .active = st.isActive(now, s.stale_after_s),
            .own = if (s.own_agent) |own| std.mem.eql(u8, own, st.agent_id) else false,
        };
    }

    s.total_agents = all.len;
    s.active_agents = 0;
    s.conflicting_agents = 0;
    for (all, 0..) |*row, i| {
        if (!row.active) continue;
        s.active_agents += 1;
        var conflicts: std.ArrayList(Conflict) = .empty;
        for (all, 0..) |other, j| {
            if (i == j or !other.active) continue;
            for (row.status.files) |mine| for (other.status.files) |theirs| {
                if (!status_mod.pathsOverlap(mine, theirs)) continue;
                try conflicts.append(arena, .{ .mine = mine, .agent = other.status.agent_id, .theirs = theirs });
            };
        }
        row.conflicts = conflicts.items;
        if (conflicts.items.len > 0) s.conflicting_agents += 1;
    }

    // The agents view: filtered and sorted, the selection following its agent.
    var shown: std.ArrayList(AgentRow) = .empty;
    for (all) |row| {
        if (s.show_all or row.active) try shown.append(arena, row);
    }
    std.mem.sort(AgentRow, shown.items, s.sort, agentLessThan);
    s.agents = shown.items;

    const a = @backingInt(View.agents);
    if (s.selected_agent_len > 0) {
        const id = s.selected_agent_buf[0..s.selected_agent_len];
        for (s.agents, 0..) |row, i| {
            if (std.mem.eql(u8, row.status.agent_id, id)) {
                s.selected[a] = i;
                break;
            }
        }
    }
    s.clampSelection(.agents);
    s.rememberSelectedAgent();

    // The files view: one row per claimed path, conflicts first.
    var claims: std.ArrayList(Claim) = .empty;
    for (all) |*row| {
        if (!row.active) continue;
        for (row.status.files) |path| {
            const known = for (claims.items) |c| {
                if (std.mem.eql(u8, c.path, path)) break true;
            } else false;
            if (known) continue;

            var holders: std.ArrayList(*const AgentRow) = .empty;
            var overlaps: std.ArrayList(Claim.Overlap) = .empty;
            for (all) |*other| {
                if (!other.active) continue;
                for (other.status.files) |theirs| {
                    if (std.mem.eql(u8, theirs, path)) {
                        try holders.append(arena, other);
                    } else if (status_mod.pathsOverlap(path, theirs)) {
                        try overlaps.append(arena, .{ .agent = other, .path = theirs });
                    }
                }
            }
            try claims.append(arena, .{ .path = path, .holders = holders.items, .overlaps = overlaps.items });
        }
    }
    std.mem.sort(Claim, claims.items, {}, claimLessThan);
    s.claims = claims.items;
    s.clampSelection(.files);
}

fn agentLessThan(sort: Sort, x: AgentRow, y: AgentRow) bool {
    switch (sort) {
        .agent => {},
        .state => {
            const rx = stateRank(x);
            const ry = stateRank(y);
            if (rx != ry) return rx < ry;
        },
        .age => if (x.status.timestamp != y.status.timestamp) return x.status.timestamp > y.status.timestamp,
    }
    return std.mem.lessThan(u8, x.status.agent_id, y.status.agent_id);
}

/// Working, blocked, idle; stale ones last.
fn stateRank(row: AgentRow) u8 {
    if (row.stale) return 3;
    return switch (row.status.state) {
        .working => 0,
        .blocked => 1,
        .idle => 2,
    };
}

fn claimLessThan(_: void, x: Claim, y: Claim) bool {
    if (x.conflict() != y.conflict()) return x.conflict();
    return std.mem.lessThan(u8, x.path, y.path);
}

fn rowCount(s: *const State, view: View) usize {
    return switch (view) {
        .agents => s.agents.len,
        .files => s.claims.len,
    };
}

fn clampSelection(s: *State, view: View) void {
    const v = @backingInt(view);
    const n = s.rowCount(view);
    s.selected[v] = if (n == 0) 0 else @min(s.selected[v], n - 1);
}

fn rememberSelectedAgent(s: *State) void {
    const i = s.selected[@backingInt(View.agents)];
    if (i >= s.agents.len) {
        s.selected_agent_len = 0;
        return;
    }
    const id = s.agents[i].status.agent_id;
    const n = @min(id.len, s.selected_agent_buf.len);
    @memcpy(s.selected_agent_buf[0..n], id[0..n]);
    s.selected_agent_len = n;
}

fn select(s: *State, index: usize) void {
    s.selected[@backingInt(s.view)] = index;
    s.clampSelection(s.view);
    if (s.view == .agents) s.rememberSelectedAgent();
}

fn moveBy(s: *State, delta: i64) void {
    const n = s.rowCount(s.view);
    if (n == 0) return;
    const cur: i64 = @intCast(s.selected[@backingInt(s.view)]);
    s.select(@intCast(std.math.clamp(cur + delta, 0, @as(i64, @intCast(n - 1)))));
}

/// The selected agent of the agents view, if any.
pub fn selectedAgent(s: *const State) ?*const AgentRow {
    const i = s.selected[@backingInt(View.agents)];
    return if (i < s.agents.len) &s.agents[i] else null;
}

/// The selected claim of the files view, if any.
pub fn selectedClaim(s: *const State) ?*const Claim {
    const i = s.selected[@backingInt(View.files)];
    return if (i < s.claims.len) &s.claims[i] else null;
}

/// Scrolls the view shown so that its selection is within `visible` rows,
/// and returns the first row to draw.
pub fn scrollTo(s: *State, visible: usize) usize {
    const v = @backingInt(s.view);
    s.page_rows = @max(1, visible);
    const sel = s.selected[v];
    if (sel < s.scroll[v]) s.scroll[v] = sel;
    if (visible > 0 and sel >= s.scroll[v] + visible) s.scroll[v] = sel + 1 - visible;
    const n = s.rowCount(s.view);
    if (s.scroll[v] + visible > n) s.scroll[v] = n -| visible;
    return s.scroll[v];
}

/// What is clickable at a cell of the last frame.
pub fn hitAt(s: *const State, col: i32, row: i32) ?Target {
    // Later hits are drawn on top of earlier ones.
    var i = s.hits.items.len;
    while (i > 0) {
        i -= 1;
        const h = s.hits.items[i];
        if (row == h.y and col >= h.x and col < @as(i32, h.x) + h.width) return h.target;
    }
    return null;
}

pub fn handle(s: *State, action: Action) Effect {
    // With the help open, any key but quit closes it.
    if (s.help) {
        s.help = false;
        return if (action == .quit) .quit else .none;
    }
    switch (action) {
        .move => |d| s.moveBy(d),
        .page => |d| s.moveBy(@as(i64, d) * @as(i64, @intCast(s.page_rows))),
        .home => s.select(0),
        .end => s.select(s.rowCount(s.view) -| 1),
        .view => |v| s.view = v,
        .next_view => s.view = if (s.view == .agents) .files else .agents,
        .toggle_all => s.show_all = !s.show_all,
        .cycle_sort => s.sort = switch (s.sort) {
            .agent => .state,
            .state => .age,
            .age => .agent,
        },
        .refresh => return .refresh,
        .toggle_help => s.help = true,
        .back => {},
        .quit => return .quit,
        .click => |target| switch (target) {
            .tab => |v| s.view = v,
            .row => |i| s.select(i),
            .toggle_all => return s.handle(.toggle_all),
            .cycle_sort => return s.handle(.cycle_sort),
            .refresh => return .refresh,
            .help => s.help = true,
            .quit => return .quit,
        },
    }
    return .none;
}

const t = std.testing;

const sample = [_]AgentStatus{
    .{ .agent_id = "alice", .state = .working, .timestamp = 900, .plan_id = "P1", .files = &.{ "src/lib", "README.md" } },
    .{ .agent_id = "bob", .state = .blocked, .timestamp = 950, .files = &.{ "src/lib/util.zig", "docs" } },
    .{ .agent_id = "carol", .state = .idle, .timestamp = 990, .files = &.{"docs"} },
    .{ .agent_id = "dave", .state = .working, .timestamp = 100, .files = &.{"src/lib"} },
    .{ .agent_id = "erin", .state = .working, .timestamp = 980, .files = &.{"docs"} },
};

fn testState(arena: std.mem.Allocator) !State {
    var s: State = .{ .sync = .{ .remote = "origin" }, .stale_after_s = 600, .statuses = &sample };
    try s.derive(arena, 1000);
    return s;
}

test "only active agents by default; conflicts between their claims" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const s = try testState(arena_state.allocator());

    // carol is idle and dave is stale: neither shown nor conflicting.
    try t.expectEqual(@as(usize, 3), s.agents.len);
    try t.expectEqual(@as(usize, 5), s.total_agents);
    try t.expectEqual(@as(usize, 3), s.active_agents);
    try t.expectEqual(@as(usize, 3), s.conflicting_agents);

    const alice = s.agents[0];
    try t.expectEqualStrings("alice", alice.status.agent_id);
    try t.expectEqual(@as(usize, 1), alice.conflicts.len);
    try t.expectEqualStrings("src/lib", alice.conflicts[0].mine);
    try t.expectEqualStrings("bob", alice.conflicts[0].agent);
    try t.expectEqualStrings("src/lib/util.zig", alice.conflicts[0].theirs);

    // bob: src/lib/util.zig against alice, docs against erin.
    try t.expectEqual(@as(usize, 2), s.agents[1].conflicts.len);
}

test "show all and sort" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = try testState(arena);

    _ = s.handle(.toggle_all);
    try s.derive(arena, 1000);
    try t.expectEqual(@as(usize, 5), s.agents.len);
    try t.expect(s.agents[3].stale);
    try t.expectEqual(@as(usize, 0), s.agents[3].conflicts.len);

    _ = s.handle(.cycle_sort);
    try s.derive(arena, 1000);
    const by_state = [_][]const u8{ "alice", "erin", "bob", "carol", "dave" };
    for (by_state, s.agents) |id, row| try t.expectEqualStrings(id, row.status.agent_id);

    _ = s.handle(.cycle_sort);
    try s.derive(arena, 1000);
    const by_age = [_][]const u8{ "carol", "erin", "bob", "alice", "dave" };
    for (by_age, s.agents) |id, row| try t.expectEqualStrings(id, row.status.agent_id);
}

test "the selection follows its agent and stays in range" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = try testState(arena);

    _ = s.handle(.{ .move = 2 });
    try t.expectEqualStrings("erin", s.selectedAgent().?.status.agent_id);
    _ = s.handle(.{ .move = 5 });
    try t.expectEqualStrings("erin", s.selectedAgent().?.status.agent_id);

    // More rows and another order: still erin.
    _ = s.handle(.toggle_all);
    _ = s.handle(.cycle_sort);
    try s.derive(arena, 1000);
    try t.expectEqualStrings("erin", s.selectedAgent().?.status.agent_id);

    // erin goes stale and is hidden: the selection stays on a row.
    _ = s.handle(.toggle_all);
    try s.derive(arena, 2000);
    try t.expectEqual(@as(usize, 0), s.agents.len);
    try t.expect(s.selectedAgent() == null);
    _ = s.handle(.{ .move = 1 });
    _ = s.handle(.end);
    _ = s.handle(.{ .page = -1 });
}

test "claims: one row per path, conflicts first" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const s = try testState(arena_state.allocator());

    const paths = [_][]const u8{ "docs", "src/lib", "src/lib/util.zig", "README.md" };
    try t.expectEqual(paths.len, s.claims.len);
    for (paths, s.claims) |p, c| try t.expectEqualStrings(p, c.path);

    // docs: bob and erin, not idle carol.
    try t.expectEqual(@as(usize, 2), s.claims[0].holders.len);
    // src/lib: alice holds it, bob's file is below it; stale dave doesn't count.
    try t.expectEqual(@as(usize, 1), s.claims[1].holders.len);
    try t.expectEqual(@as(usize, 1), s.claims[1].overlaps.len);
    try t.expectEqualStrings("bob", s.claims[1].overlaps[0].agent.status.agent_id);
    try t.expect(!s.claims[3].conflict());
}

test "actions: views, help, effects, clicks" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = try testState(arena);

    try t.expectEqual(Effect.none, s.handle(.next_view));
    try t.expectEqual(View.files, s.view);
    _ = s.handle(.{ .move = 1 });
    try t.expectEqualStrings("src/lib", s.selectedClaim().?.path);
    _ = s.handle(.{ .view = .agents });
    try t.expectEqualStrings("alice", s.selectedAgent().?.status.agent_id);

    try t.expectEqual(Effect.refresh, s.handle(.refresh));
    try t.expectEqual(Effect.quit, s.handle(.quit));

    _ = s.handle(.toggle_help);
    try t.expect(s.help);
    try t.expectEqual(Effect.none, s.handle(.{ .move = 1 }));
    try t.expect(!s.help);
    try t.expectEqualStrings("alice", s.selectedAgent().?.status.agent_id);

    try s.hits.append(arena, .{ .x = 0, .y = 3, .width = 80, .target = .{ .row = 1 } });
    try s.hits.append(arena, .{ .x = 10, .y = 0, .width = 7, .target = .{ .tab = .files } });
    try t.expect(s.hitAt(5, 1) == null);
    _ = s.handle(.{ .click = s.hitAt(5, 3).? });
    try t.expectEqualStrings("bob", s.selectedAgent().?.status.agent_id);
    _ = s.handle(.{ .click = s.hitAt(16, 0).? });
    try t.expectEqual(View.files, s.view);
    try t.expect(s.hitAt(17, 0) == null);
}

test "scrolling keeps the selection visible" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = try testState(arena);
    _ = s.handle(.toggle_all);
    try s.derive(arena, 1000);

    try t.expectEqual(@as(usize, 0), s.scrollTo(2));
    _ = s.handle(.end);
    try t.expectEqual(@as(usize, 3), s.scrollTo(2));
    _ = s.handle(.{ .page = -1 });
    try t.expectEqual(@as(usize, 2), s.scrollTo(2));
    _ = s.handle(.home);
    try t.expectEqual(@as(usize, 0), s.scrollTo(2));
    // A taller window shows everything.
    _ = s.handle(.end);
    try t.expectEqual(@as(usize, 0), s.scrollTo(10));
}

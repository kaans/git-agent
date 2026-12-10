//! Draws the state into a libvaxis window and records what is clickable.
//!
//! Colors are the terminal's own 16, so the TUI follows its theme, light
//! or dark.

const std = @import("std");
const vaxis = @import("vaxis");
const git_agents = @import("git_agents");
const State = @import("State.zig");

const Window = vaxis.Window;
const Style = vaxis.Style;
const AgentStatus = git_agents.protocol.status.AgentStatus;
const sanitize = git_agents.cli.sanitize;
const fmtAge = git_agents.cli.fmtAge;

const red: vaxis.Color = .{ .index = 1 };
const green: vaxis.Color = .{ .index = 2 };
const yellow: vaxis.Color = .{ .index = 3 };
const cyan: vaxis.Color = .{ .index = 6 };

const plain: Style = .{};
const dim: Style = .{ .dim = true };
const bold: Style = .{ .bold = true };
const heading: Style = .{ .bold = true, .dim = true };
const warn: Style = .{ .fg = red, .bold = true };

const min_width = 40;
const min_height = 8;
const gap = 2;

const Frame = struct {
    s: *State,
    win: Window,
    /// Text printed into the window must outlive the render: all of it
    /// comes from here.
    arena: std.mem.Allocator,
    now: i64,

    /// Prints `text` at a cell, clipped to the window. Returns the column
    /// after it.
    fn put(f: Frame, x: u16, y: u16, text: []const u8, style: Style) u16 {
        return putIn(f.win, x, y, text, style);
    }

    /// Prints `text` into at most `width` cells.
    fn cell(f: Frame, x: u16, y: u16, width: u16, text: []const u8, style: Style) void {
        if (x >= f.win.width or y >= f.win.height or width == 0) return;
        const w = f.win.child(.{ .x_off = x, .y_off = y, .width = width, .height = 1 });
        _ = putIn(w, 0, 0, text, style);
    }

    fn print(f: Frame, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(f.arena, fmt, args);
    }

    fn clean(f: Frame, text: []const u8) ![]const u8 {
        return sanitize(f.arena, text);
    }

    fn hit(f: Frame, x: u16, y: u16, width: u16, target: State.Target) !void {
        try f.s.hits.append(f.arena, .{ .x = x, .y = y, .width = width, .target = target });
    }

    /// Clickable text. Returns the column after it.
    fn button(f: Frame, x: u16, y: u16, text: []const u8, style: Style, target: State.Target) !u16 {
        const end = f.put(x, y, text, style);
        if (end > x) try f.hit(x, y, end - x, target);
        return end;
    }

    /// A horizontal rule with a title: "── title ─────".
    fn rule(f: Frame, y: u16, title: []const u8) void {
        var x = f.put(0, y, "── ", dim);
        x = f.put(x, y, title, bold);
        x = f.put(x, y, " ", dim);
        while (x < f.win.width) x = f.put(x, y, "─", dim);
    }
};

fn putIn(win: Window, x: u16, y: u16, text: []const u8, style: Style) u16 {
    if (x >= win.width or y >= win.height) return x;
    const r = win.print(&.{.{ .text = text, .style = style }}, .{ .col_offset = x, .row_offset = y, .wrap = .none });
    return r.col;
}

/// Draws one frame. `arena` must stay untouched until the next frame is
/// drawn: the window and the state's rows point into it.
pub fn draw(s: *State, win: Window, arena: std.mem.Allocator, now: i64) !void {
    try s.derive(arena, now);
    win.clear();
    win.hideCursor();
    const f: Frame = .{ .s = s, .win = win, .arena = arena, .now = now };

    if (win.width < min_width or win.height < min_height) {
        _ = f.put(0, 0, "terminal too small", plain);
        return;
    }

    try drawHeader(f);
    const body = win.child(.{ .y_off = 1, .height = win.height - 2 });
    const body_frame: Frame = .{ .s = s, .win = body, .arena = arena, .now = now };
    switch (s.view) {
        .agents => try drawAgents(body_frame, 1),
        .files => try drawFiles(body_frame, 1),
    }
    try drawStatusBar(f, win.height - 1);
    if (s.help) drawHelp(f);
}

fn drawHeader(f: Frame) !void {
    const s = f.s;
    var x = f.put(1, 0, "git agents", bold);
    x += gap;
    const tabs = [_]struct { view: State.View, label: []const u8 }{
        .{ .view = .agents, .label = " 1 Agents " },
        .{ .view = .files, .label = " 2 Files " },
    };
    for (tabs) |tab| {
        const style: Style = if (s.view == tab.view) .{ .reverse = true, .bold = true } else dim;
        x = try f.button(x, 0, tab.label, style, .{ .tab = tab.view });
        x += 1;
    }

    // Right-aligned: what there is at a glance.
    const summary = try f.print("{d} active  {d} total", .{ s.active_agents, s.total_agents });
    const conflicts = if (s.conflicting_agents == 0) "" else try f.print("{d} in conflict  ", .{s.conflicting_agents});
    const width = f.win.gwidth(summary) + f.win.gwidth(conflicts) + 1;
    if (x + width + gap > f.win.width) return;
    const rx = f.put(f.win.width - width, 0, conflicts, warn);
    _ = f.put(rx, 0, summary, dim);
}

fn stateStyle(row: State.AgentRow) Style {
    if (row.stale) return dim;
    return switch (row.status.state) {
        .working => .{ .fg = green },
        .blocked => .{ .fg = yellow },
        .idle => dim,
    };
}

fn stateText(f: Frame, row: State.AgentRow) ![]const u8 {
    return if (row.stale) f.print("{t} (stale)", .{row.status.state}) else @tagName(row.status.state);
}

fn agentName(f: Frame, row: State.AgentRow) ![]const u8 {
    return if (row.own) f.print("{s} (you)", .{row.status.agent_id}) else row.status.agent_id;
}

/// How many rows the table gets and how many the details below it.
fn split(height: u16, table_rows: usize, detail_lines: usize) struct { table: u16, detail: u16 } {
    // One row for the column headings, one for the rule above the details.
    const available = height -| 2;
    const detail: u16 = @intCast(@min(detail_lines, @max(3, available / 2)));
    const table: u16 = @intCast(@min(@max(table_rows, 1), available -| detail));
    return .{ .table = table, .detail = available -| table };
}

fn drawAgents(f: Frame, hit_y_off: u16) !void {
    const s = f.s;
    const win = f.win;

    if (s.agents.len == 0) {
        const text = if (!s.loaded)
            "reading agent statuses..."
        else if (s.total_agents == 0)
            "No agent has published a status yet (git agents status ...)."
        else
            "No active agents. Press a to show idle and stale ones.";
        _ = f.put(1, 1, text, dim);
        return;
    }

    // Column widths from what is shown, within bounds.
    var w_agent: u16 = 5;
    var w_plan: u16 = 4;
    var w_files: u16 = 5;
    const files_text = try f.arena.alloc([]const u8, s.agents.len);
    for (s.agents, files_text) |row, *text| {
        w_agent = @max(w_agent, win.gwidth(try agentName(f, row)));
        w_plan = @max(w_plan, win.gwidth(row.status.plan_id orelse "-"));
        text.* = if (row.status.files.len == 0) "-" else try f.clean(try std.mem.join(f.arena, ",", row.status.files));
        w_files = @max(w_files, win.gwidth(text.*));
    }
    w_agent = @min(w_agent, 24);
    w_plan = @min(w_plan, 16);
    w_files = @min(w_files, @max(12, win.width / 3));
    const w_state: u16 = 15;
    const w_age: u16 = 4;

    const x_agent: u16 = 3;
    const x_state = x_agent + w_agent + gap;
    const x_age = x_state + w_state + gap;
    const x_plan = x_age + w_age + gap;
    const x_files = x_plan + w_plan + gap;
    const x_msg = x_files + w_files + gap;
    const w_msg = win.width -| x_msg;

    f.cell(x_agent, 0, w_agent, "AGENT", heading);
    f.cell(x_state, 0, w_state, "STATE", heading);
    f.cell(x_age, 0, w_age, "AGE", heading);
    f.cell(x_plan, 0, w_plan, "PLAN", heading);
    f.cell(x_files, 0, w_files, "FILES", heading);
    f.cell(x_msg, 0, w_msg, "MESSAGE", heading);

    const selected = s.selectedAgent();
    const details = if (selected) |row| try agentDetails(f, row.*) else &[_]Line{};
    const rows = split(win.height, s.agents.len, details.len);
    const first = s.scrollTo(rows.table);

    for (0..rows.table) |i| {
        const index = first + i;
        if (index >= s.agents.len) break;
        const row = s.agents[index];
        const y: u16 = @intCast(1 + i);
        const is_selected = index == s.selected[@backingInt(State.View.agents)];
        const base: Style = if (is_selected) .{ .reverse = true } else plain;
        if (is_selected) win.child(.{ .y_off = y, .height = 1 }).fill(.{ .style = base });

        var mark = stateStyle(row);
        mark.reverse = is_selected;
        if (row.conflicts.len > 0) {
            f.cell(1, y, 1, "!", if (is_selected) base else warn);
        } else {
            f.cell(1, y, 1, "●", mark);
        }
        var name = base;
        name.bold = true;
        f.cell(x_agent, y, w_agent, try agentName(f, row), name);
        f.cell(x_state, y, w_state, try stateText(f, row), mark);
        f.cell(x_age, y, w_age, try fmtAge(f.arena, row.status.ageSeconds(f.now)), base);
        f.cell(x_plan, y, w_plan, try f.clean(row.status.plan_id orelse "-"), base);
        f.cell(x_files, y, w_files, files_text[index], base);
        f.cell(x_msg, y, w_msg, try f.clean(row.status.msg orelse "-"), base);
        try f.hit(0, y + hit_y_off, win.width, .{ .row = index });
    }

    if (selected) |row| drawDetails(f, 1 + rows.table, rows.detail, try agentName(f, row.*), details);
}

/// A line of the details: a label column and text, optionally with a
/// warning after it.
const Line = struct {
    label: []const u8 = "",
    text: []const u8,
    style: Style = plain,
    note: []const u8 = "",
};

fn drawDetails(f: Frame, y: u16, height: u16, title: []const u8, lines: []const Line) void {
    if (height == 0) return;
    f.rule(y, title);
    for (lines, 0..) |line, i| {
        const ly: u16 = @intCast(y + 1 + i);
        if (ly >= y + height) break;
        _ = f.put(1, ly, line.label, dim);
        const x = f.put(11, ly, line.text, line.style);
        if (line.note.len > 0) _ = f.put(x + gap, ly, line.note, warn);
    }
}

fn utcTime(f: Frame, timestamp: i64) ![]const u8 {
    if (timestamp < 0) return "-";
    const secs: std.time.epoch.EpochSeconds = .{ .secs = @intCast(timestamp) };
    const day = secs.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const time = secs.getDaySeconds();
    return f.print("{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{
        day.year,               month_day.month.numeric(), month_day.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(),
    });
}

fn agentDetails(f: Frame, row: State.AgentRow) ![]const Line {
    const st = row.status;
    var lines: std.ArrayList(Line) = .empty;
    try lines.append(f.arena, .{ .label = "State", .text = try stateText(f, row), .style = stateStyle(row) });
    try lines.append(f.arena, .{ .label = "Updated", .text = try f.print("{s} ago  ({s})", .{
        try fmtAge(f.arena, st.ageSeconds(f.now)), try utcTime(f, st.timestamp),
    }) });
    if (st.plan_id) |p| try lines.append(f.arena, .{ .label = "Plan", .text = try f.clean(p) });
    if (st.msg) |m| try lines.append(f.arena, .{ .label = "Message", .text = try f.clean(m) });
    for (st.files, 0..) |path, i| {
        var note: []const u8 = "";
        for (row.conflicts) |c| {
            if (!std.mem.eql(u8, c.mine, path)) continue;
            const one = if (std.mem.eql(u8, c.mine, c.theirs))
                try f.print("{s}", .{c.agent})
            else
                try f.print("{s} ({s})", .{ c.agent, try f.clean(c.theirs) });
            note = if (note.len == 0) try f.print("! also claimed by {s}", .{one}) else try f.print("{s}, {s}", .{ note, one });
        }
        try lines.append(f.arena, .{ .label = if (i == 0) "Files" else "", .text = try f.clean(path), .note = note });
    }
    if (st.files.len == 0) try lines.append(f.arena, .{ .label = "Files", .text = "-", .style = dim });
    return lines.items;
}

fn drawFiles(f: Frame, hit_y_off: u16) !void {
    const s = f.s;
    const win = f.win;

    if (s.claims.len == 0) {
        _ = f.put(1, 1, if (s.loaded) "No active agent claims any files." else "reading agent statuses...", dim);
        return;
    }

    var w_path: u16 = 4;
    for (s.claims) |c| w_path = @max(w_path, win.gwidth(c.path));
    w_path = @min(w_path, @max(20, win.width / 2));
    const x_path: u16 = 3;
    const x_agents = x_path + w_path + gap;
    const w_agents = win.width -| x_agents;

    f.cell(x_path, 0, w_path, "PATH", heading);
    f.cell(x_agents, 0, w_agents, "CLAIMED BY", heading);

    const selected = s.selectedClaim();
    const details = if (selected) |c| try claimDetails(f, c.*) else &[_]Line{};
    const rows = split(win.height, s.claims.len, details.len);
    const first = s.scrollTo(rows.table);

    for (0..rows.table) |i| {
        const index = first + i;
        if (index >= s.claims.len) break;
        const claim = s.claims[index];
        const y: u16 = @intCast(1 + i);
        const is_selected = index == s.selected[@backingInt(State.View.files)];
        const base: Style = if (is_selected) .{ .reverse = true } else plain;
        if (is_selected) win.child(.{ .y_off = y, .height = 1 }).fill(.{ .style = base });

        if (claim.conflict()) f.cell(1, y, 1, "!", if (is_selected) base else warn);
        var path_style = base;
        path_style.bold = true;
        f.cell(x_path, y, w_path, try f.clean(claim.path), path_style);

        var names: std.ArrayList(u8) = .empty;
        for (claim.holders, 0..) |holder, n| {
            if (n > 0) try names.appendSlice(f.arena, ", ");
            try names.appendSlice(f.arena, holder.status.agent_id);
        }
        for (claim.overlaps) |o| {
            try names.print(f.arena, "{s}{s} ({s})", .{
                if (names.items.len > 0) ", " else "", o.agent.status.agent_id, try f.clean(o.path),
            });
        }
        f.cell(x_agents, y, w_agents, names.items, if (claim.conflict() and !is_selected) .{ .fg = red } else base);
        try f.hit(0, y + hit_y_off, win.width, .{ .row = index });
    }

    if (selected) |c| drawDetails(f, 1 + rows.table, rows.detail, try f.clean(c.path), details);
}

fn claimDetails(f: Frame, claim: State.Claim) ![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    for (claim.holders) |holder| try lines.append(f.arena, try claimLine(f, holder.*, null));
    for (claim.overlaps) |o| try lines.append(f.arena, try claimLine(f, o.agent.*, o.path));
    return lines.items;
}

fn claimLine(f: Frame, row: State.AgentRow, other_path: ?[]const u8) !Line {
    const st = row.status;
    var text: std.ArrayList(u8) = .empty;
    try text.print(f.arena, "{s}, {s} ago", .{ try stateText(f, row), try fmtAge(f.arena, st.ageSeconds(f.now)) });
    if (other_path) |p| try text.print(f.arena, ", on {s}", .{try f.clean(p)});
    if (st.plan_id) |p| try text.print(f.arena, ", plan {s}", .{try f.clean(p)});
    if (st.msg) |m| try text.print(f.arena, ": {s}", .{try f.clean(m)});
    return .{ .label = try agentName(f, row), .text = text.items, .style = stateStyle(row) };
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
}

fn drawStatusBar(f: Frame, y: u16) !void {
    const s = f.s;
    const sync = s.sync;

    // Right: the keys, clickable. Drawn first so the sync text can use
    // what is left.
    const Key = struct { text: []const u8, target: ?State.Target };
    const keys = [_]Key{
        .{ .text = "↑↓ move", .target = null },
        .{ .text = if (s.show_all) "a active only" else "a all", .target = .toggle_all },
        .{ .text = try f.print("s sort: {s}", .{s.sort.label()}), .target = .cycle_sort },
        .{ .text = "r fetch", .target = .refresh },
        .{ .text = "? help", .target = .help },
        .{ .text = "q quit", .target = .quit },
    };
    var keys_width: u16 = 0;
    for (keys) |k| keys_width += f.win.gwidth(k.text) + gap;
    var left_limit = f.win.width;
    if (keys_width + 30 <= f.win.width) {
        var x = f.win.width - keys_width;
        left_limit = x -| gap;
        for (keys) |k| {
            if (k.target) |target| {
                x = try f.button(x, y, k.text, dim, target);
            } else {
                x = f.put(x, y, k.text, dim);
            }
            x += gap;
        }
    }

    // Left: the remote and how fresh the picture is.
    const left = f.win.child(.{ .y_off = y, .height = 1, .width = left_limit });
    var x = putIn(left, 1, 0, sync.remote, bold);
    x = putIn(left, x, 0, "  ", dim);
    if (sync.error_message) |message| {
        x = putIn(left, x, 0, try f.print("fetch failed: {s}", .{try f.clean(firstLine(message))}), warn);
        x = putIn(left, x, 0, "  ", dim);
    } else if (sync.last_fetch_at) |at| {
        x = putIn(left, x, 0, try f.print("fetched {s} ago  ", .{try fmtAge(f.arena, f.now - at)}), dim);
    }
    if (sync.fetching) {
        _ = putIn(left, x, 0, "fetching...", .{ .fg = cyan });
    } else if (sync.next_fetch_at) |at| {
        _ = putIn(left, x, 0, try f.print("next in {s}", .{try fmtAge(f.arena, at - f.now)}), dim);
    }
}

const help_lines = [_][2][]const u8{
    .{ "↑ ↓  j k", "move the selection" },
    .{ "PgUp PgDn", "move by a page" },
    .{ "Home End  g G", "first, last row" },
    .{ "1  2  Tab", "agents, claimed files" },
    .{ "a", "active agents only, or all" },
    .{ "s", "sort agents: name, state, newest" },
    .{ "r", "fetch from the remote now" },
    .{ "?", "this help" },
    .{ "q  Ctrl-C", "quit" },
    .{ "", "" },
    .{ "●", "working (green), blocked (yellow)" },
    .{ "!", "claims files another agent claims too" },
    .{ "", "The mouse works: rows, tabs, keys below." },
};

fn drawHelp(f: Frame) void {
    const width: u16 = 60;
    const height: u16 = help_lines.len + 2;
    if (f.win.width < width or f.win.height < height) return;
    const box = f.win.child(.{
        .x_off = (f.win.width - width) / 2,
        .y_off = (f.win.height - height) / 2,
        .width = width,
        .height = height,
        .border = .{ .where = .all, .style = dim },
    });
    box.fill(.{});
    for (help_lines, 0..) |line, i| {
        const y: u16 = @intCast(i);
        _ = putIn(box, 1, y, line[0], bold);
        _ = putIn(box, 17, y, line[1], plain);
    }
}

const t = std.testing;

/// The text of a screen row, trailing blanks removed.
fn rowText(screen: *const vaxis.Screen, buf: []u8, y: u16) []const u8 {
    var n: usize = 0;
    var x: u16 = 0;
    while (x < screen.width) : (x += 1) {
        const g = screen.readCell(x, y).?.char.grapheme;
        @memcpy(buf[n..][0..g.len], g);
        n += g.len;
    }
    return std.mem.trimEnd(u8, buf[0..n], " ");
}

fn expectRow(screen: *const vaxis.Screen, y: u16, expected: []const u8) !void {
    var buf: [1024]u8 = undefined;
    try t.expectEqualStrings(expected, rowText(screen, &buf, y));
}

fn testWindow(screen: *vaxis.Screen) Window {
    return .{
        .x_off = 0,
        .y_off = 0,
        .parent_x_off = 0,
        .parent_y_off = 0,
        .width = screen.width,
        .height = screen.height,
        .screen = screen,
    };
}

const sample = [_]AgentStatus{
    .{ .agent_id = "alice", .state = .working, .timestamp = 880, .plan_id = "P1", .files = &.{ "src/lib", "README.md" }, .msg = "refactor parser" },
    .{ .agent_id = "bob", .state = .blocked, .timestamp = 950, .files = &.{"src/lib/util.zig"}, .msg = "esc\x1b[2J" },
    .{ .agent_id = "carol", .state = .idle, .timestamp = 990 },
};

test "agents view: table, details, status bar and clickable rows" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = try vaxis.Screen.init(t.allocator, .{ .rows = 12, .cols = 100, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(t.allocator);

    var s: State = .{
        .sync = .{ .remote = "origin", .fetching = false, .last_fetch_at = 990, .next_fetch_at = 1015 },
        .stale_after_s = 600,
        .statuses = &sample,
        .loaded = true,
        .own_agent = "bob",
    };
    try draw(&s, testWindow(&screen), arena, 1000);

    try expectRow(&screen, 0, " git agents   1 Agents   2 Files                                   2 in conflict  2 active  3 total");
    try expectRow(&screen, 1, "   AGENT      STATE            AGE   PLAN  FILES              MESSAGE");
    try expectRow(&screen, 2, " ! alice      working          2m    P1    src/lib,README.md  refactor parser");
    try expectRow(&screen, 3, " ! bob (you)  blocked          50s   -     src/lib/util.zig   esc [2J");
    try expectRow(&screen, 4, "── alice ───────────────────────────────────────────────────────────────────────────────────────────");
    try expectRow(&screen, 5, " State     working");
    try expectRow(&screen, 6, " Updated   2m ago  (1970-01-01 00:14 UTC)");
    try expectRow(&screen, 7, " Plan      P1");
    try expectRow(&screen, 8, " Message   refactor parser");
    try expectRow(&screen, 9, " Files     src/lib  ! also claimed by bob (src/lib/util.zig)");
    try expectRow(&screen, 11, " origin  fetched 10s ago  next in 15s        ↑↓ move  a all  s sort: name  r fetch  ? help  q quit");

    // The selected row is reversed; a click on the next one selects it.
    try t.expect(screen.readCell(5, 2).?.style.reverse);
    try t.expect(!screen.readCell(5, 3).?.style.reverse);
    _ = s.handle(.{ .click = s.hitAt(20, 3).? });
    try draw(&s, testWindow(&screen), arena, 1000);
    try t.expect(screen.readCell(5, 3).?.style.reverse);
    try expectRow(&screen, 4, "── bob (you) ───────────────────────────────────────────────────────────────────────────────────────");

    // Clicks on the tab and on a key in the status bar.
    try t.expectEqual(State.Target{ .tab = .files }, s.hitAt(26, 0).?);
    try t.expectEqual(State.Target.toggle_all, s.hitAt(57, 11).?);
}

test "files view, the help, and a terminal too small" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = try vaxis.Screen.init(t.allocator, .{ .rows = 20, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(t.allocator);

    var s: State = .{
        .sync = .{ .remote = "origin", .error_message = "fatal: unable to access\nmore" },
        .stale_after_s = 600,
        .statuses = &sample,
        .loaded = true,
        .view = .files,
    };
    try draw(&s, testWindow(&screen), arena, 1000);
    try expectRow(&screen, 1, "   PATH              CLAIMED BY");
    try expectRow(&screen, 2, " ! src/lib           alice, bob (src/lib/util.zig)");
    try expectRow(&screen, 3, " ! src/lib/util.zig  bob, alice (src/lib)");
    try expectRow(&screen, 4, "   README.md         alice");
    try expectRow(&screen, 5, "── src/lib ─────────────────────────────────────────────────────────────────────");
    try expectRow(&screen, 6, " alice     working, 2m ago, plan P1: refactor parser");
    try expectRow(&screen, 7, " bob       blocked, 50s ago, on src/lib/util.zig: esc [2J");
    var buf: [1024]u8 = undefined;
    try t.expect(std.mem.startsWith(u8, rowText(&screen, &buf, 19), " origin  fetch failed: fatal: unable to access  fetching..."));

    _ = s.handle(.toggle_help);
    try draw(&s, testWindow(&screen), arena, 1000);
    var found = false;
    for (0..20) |y| {
        if (std.mem.indexOf(u8, rowText(&screen, &buf, @intCast(y)), "fetch from the remote now") != null) found = true;
    }
    try t.expect(found);

    var tiny = try vaxis.Screen.init(t.allocator, .{ .rows = 4, .cols = 30, .x_pixel = 0, .y_pixel = 0 });
    defer tiny.deinit(t.allocator);
    try draw(&s, testWindow(&tiny), arena, 1000);
    try expectRow(&tiny, 0, "terminal too small");
}

test "empty states" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var screen = try vaxis.Screen.init(t.allocator, .{ .rows = 10, .cols = 80, .x_pixel = 0, .y_pixel = 0 });
    defer screen.deinit(t.allocator);

    var s: State = .{ .sync = .{ .remote = "origin" } };
    try draw(&s, testWindow(&screen), arena, 1000);
    try expectRow(&screen, 2, " reading agent statuses...");

    s.loaded = true;
    try draw(&s, testWindow(&screen), arena, 1000);
    try expectRow(&screen, 2, " No agent has published a status yet (git agents status ...).");

    s.statuses = sample[2..];
    try draw(&s, testWindow(&screen), arena, 1000);
    try expectRow(&screen, 2, " No active agents. Press a to show idle and stale ones.");
}

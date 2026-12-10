//! Command-line parser for the git-agents subcommands.

const std = @import("std");
const builtin = @import("builtin");
const status_mod = @import("../protocol/status.zig");
const State = status_mod.State;
const refs = @import("../git/refs.zig");

pub const default_remote = "origin";

pub const Command = union(enum) {
    status: StatusArgs,
    list: ListArgs,
    check: CheckArgs,
    watch: WatchArgs,
    tui: TuiArgs,
    hook: HookArgs,
    mcp: McpArgs,
    version,
    help,
};

pub const HookEvent = enum { @"session-start", @"user-prompt-submit", @"pre-tool-use", @"post-tool-use", @"session-end" };

const hook_events = "session-start, user-prompt-submit, pre-tool-use, post-tool-use or session-end";

/// What the pre-tool-use hook does when another active agent claims the file:
/// allow the edit and tell Claude, ask the user, or deny the edit.
pub const OnConflict = enum { allow, ask, deny };

/// `git agents hook <event>`: a Claude Code hook; reads the event JSON from stdin.
pub const HookArgs = struct {
    event: HookEvent,
    /// Default: $GIT_AGENTS_ID, else derived from the session id.
    agent: ?[]const u8 = null,
    remote: []const u8 = default_remote,
    stale_after_s: i64 = status_mod.default_stale_after_s,
    /// null: $GIT_AGENTS_ON_CONFLICT, else allow.
    on_conflict: ?OnConflict = null,
    /// Fetch refs/agents/* at most this often before an edit.
    fetch_interval_s: u32 = 30,
    /// A working or blocked status is pushed again when it is this old.
    refresh_after_s: u32 = 10 * 60,
    /// Write claims locally only.
    no_push: bool = false,
};

/// `git agents mcp`: a Model Context Protocol server on stdin/stdout.
pub const McpArgs = struct {
    /// Repository to work in; default: $CLAUDE_PROJECT_DIR, else the cwd.
    repo: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    remote: []const u8 = default_remote,
    stale_after_s: i64 = status_mod.default_stale_after_s,
};

pub const StatusArgs = struct {
    agent: []const u8,
    state: State,
    plan: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    msg: ?[]const u8 = null,
    push: bool = false,
    remote: []const u8 = default_remote,
};

pub const ListArgs = struct {
    active_only: bool = false,
    fetch: bool = false,
    /// Own agent id; its ref is not overwritten by --fetch.
    agent: ?[]const u8 = null,
    remote: []const u8 = default_remote,
    stale_after_s: i64 = status_mod.default_stale_after_s,
};

pub const CheckArgs = struct {
    files: []const []const u8,
    fetch: bool = false,
    /// Own agent id; never reported as a conflict.
    agent: ?[]const u8 = null,
    remote: []const u8 = default_remote,
    stale_after_s: i64 = status_mod.default_stale_after_s,
};

pub const WatchArgs = struct {
    interval_s: u32 = 10,
    /// Show idle and stale agents too.
    all: bool = false,
    /// Exit after this many fetch cycles; null = run until interrupted.
    count: ?u32 = null,
    agent: ?[]const u8 = null,
    remote: []const u8 = default_remote,
    stale_after_s: i64 = status_mod.default_stale_after_s,
};

pub const TuiArgs = struct {
    interval_s: u32 = 10,
    /// Start with idle and stale agents shown too.
    all: bool = false,
    agent: ?[]const u8 = null,
    remote: []const u8 = default_remote,
    stale_after_s: i64 = status_mod.default_stale_after_s,
};

pub const ParseError = error{ UnknownCommand, UnknownOption, MissingValue, MissingRequired, InvalidValue } || std.mem.Allocator.Error;

/// Receives a human-readable explanation when parse() fails.
pub const Diagnostic = struct {
    message: []const u8 = "",
};

/// Parses argv (without the program name) into a Command. `default_agent`
/// (from $GIT_AGENTS_ID) is used where --agent is not given. Strings in the
/// result point into argv or are allocated from `arena`.
pub fn parse(
    arena: std.mem.Allocator,
    argv: []const []const u8,
    default_agent: ?[]const u8,
    diag: *Diagnostic,
) ParseError!Command {
    if (argv.len == 0) return .help;
    const cmd = argv[0];
    var p: Parser = .{ .arena = arena, .argv = argv[1..], .diag = diag };

    if (isAny(cmd, &.{ "help", "-h", "--help" })) return .help;
    if (isAny(cmd, &.{ "version", "--version" })) return .version;
    for (argv[1..]) |a| if (isAny(a, &.{ "-h", "--help" })) return .help;

    var agent: ?[]const u8 = default_agent;
    var remote: []const u8 = default_remote;
    var stale_after_s: i64 = status_mod.default_stale_after_s;
    var files: std.ArrayList([]const u8) = .empty;
    var fetch = false;

    if (std.mem.eql(u8, cmd, "status")) {
        var state: ?State = null;
        var plan: ?[]const u8 = null;
        var msg: ?[]const u8 = null;
        var push = false;
        while (try p.next()) |opt| {
            if (p.is(opt, "--agent")) {
                agent = try p.value();
            } else if (p.is(opt, "--state")) {
                const v = try p.value();
                state = std.meta.stringToEnum(State, v) orelse
                    return p.fail(error.InvalidValue, "invalid --state '{s}' (expected working, idle or blocked)", .{v});
            } else if (p.is(opt, "--plan")) {
                plan = try p.value();
            } else if (p.is(opt, "--files")) {
                try p.fileList(&files);
            } else if (p.is(opt, "--msg")) {
                msg = try p.value();
            } else if (p.is(opt, "--push")) {
                push = try p.flag();
            } else if (p.is(opt, "--remote")) {
                remote = try p.value();
            } else return p.unknown(opt);
        }
        return .{ .status = .{
            .agent = try p.checkAgent(agent orelse
                return p.fail(error.MissingRequired, "status requires --agent <id> (or $GIT_AGENTS_ID)", .{})),
            .state = state orelse return p.fail(error.MissingRequired, "status requires --state <working|idle|blocked>", .{}),
            .plan = plan,
            .files = try files.toOwnedSlice(arena),
            .msg = msg,
            .push = push,
            .remote = remote,
        } };
    }

    if (std.mem.eql(u8, cmd, "list")) {
        var active_only = false;
        while (try p.next()) |opt| {
            if (p.is(opt, "--active-only")) {
                active_only = try p.flag();
            } else if (p.is(opt, "--fetch")) {
                fetch = try p.flag();
            } else if (p.is(opt, "--agent")) {
                agent = try p.value();
            } else if (p.is(opt, "--remote")) {
                remote = try p.value();
            } else if (p.is(opt, "--stale-after")) {
                stale_after_s = try p.int(i64, 0);
            } else return p.unknown(opt);
        }
        return .{ .list = .{
            .active_only = active_only,
            .fetch = fetch,
            .agent = if (agent) |a| try p.checkAgent(a) else null,
            .remote = remote,
            .stale_after_s = stale_after_s,
        } };
    }

    if (std.mem.eql(u8, cmd, "check")) {
        while (try p.next()) |opt| {
            if (p.is(opt, "--files")) {
                try p.fileList(&files);
            } else if (p.is(opt, "--fetch")) {
                fetch = try p.flag();
            } else if (p.is(opt, "--agent")) {
                agent = try p.value();
            } else if (p.is(opt, "--remote")) {
                remote = try p.value();
            } else if (p.is(opt, "--stale-after")) {
                stale_after_s = try p.int(i64, 0);
            } else return p.unknown(opt);
        }
        if (files.items.len == 0) return p.fail(error.MissingRequired, "check requires --files <p1,p2>", .{});
        return .{ .check = .{
            .files = try files.toOwnedSlice(arena),
            .fetch = fetch,
            .agent = if (agent) |a| try p.checkAgent(a) else null,
            .remote = remote,
            .stale_after_s = stale_after_s,
        } };
    }

    if (std.mem.eql(u8, cmd, "watch")) {
        var w: WatchArgs = .{};
        while (try p.next()) |opt| {
            if (p.is(opt, "--interval")) {
                w.interval_s = try p.int(u32, 1);
            } else if (p.is(opt, "--all")) {
                w.all = try p.flag();
            } else if (p.is(opt, "--count")) {
                w.count = try p.int(u32, 1);
            } else if (p.is(opt, "--agent")) {
                agent = try p.value();
            } else if (p.is(opt, "--remote")) {
                remote = try p.value();
            } else if (p.is(opt, "--stale-after")) {
                stale_after_s = try p.int(i64, 0);
            } else return p.unknown(opt);
        }
        w.agent = if (agent) |a| try p.checkAgent(a) else null;
        w.remote = remote;
        w.stale_after_s = stale_after_s;
        return .{ .watch = w };
    }

    if (std.mem.eql(u8, cmd, "tui")) {
        var u: TuiArgs = .{};
        while (try p.next()) |opt| {
            if (p.is(opt, "--interval")) {
                u.interval_s = try p.int(u32, 1);
            } else if (p.is(opt, "--all")) {
                u.all = try p.flag();
            } else if (p.is(opt, "--agent")) {
                agent = try p.value();
            } else if (p.is(opt, "--remote")) {
                remote = try p.value();
            } else if (p.is(opt, "--stale-after")) {
                stale_after_s = try p.int(i64, 0);
            } else return p.unknown(opt);
        }
        u.agent = if (agent) |a| try p.checkAgent(a) else null;
        u.remote = remote;
        u.stale_after_s = stale_after_s;
        return .{ .tui = u };
    }

    if (std.mem.eql(u8, cmd, "hook")) {
        if (p.argv.len == 0) return p.fail(error.MissingRequired, "hook requires an event: " ++ hook_events, .{});
        const event = std.meta.stringToEnum(HookEvent, p.argv[0]) orelse
            return p.fail(error.InvalidValue, "unknown hook event '{s}' (expected " ++ hook_events ++ ")", .{p.argv[0]});
        p.i = 1;
        var h: HookArgs = .{ .event = event };
        while (try p.next()) |opt| {
            if (p.is(opt, "--agent")) {
                agent = try p.value();
            } else if (p.is(opt, "--remote")) {
                remote = try p.value();
            } else if (p.is(opt, "--stale-after")) {
                stale_after_s = try p.int(i64, 0);
            } else if (p.is(opt, "--on-conflict")) {
                const v = try p.value();
                h.on_conflict = std.meta.stringToEnum(OnConflict, v) orelse
                    return p.fail(error.InvalidValue, "invalid --on-conflict '{s}' (expected allow, ask or deny)", .{v});
            } else if (p.is(opt, "--fetch-interval")) {
                h.fetch_interval_s = try p.int(u32, 0);
            } else if (p.is(opt, "--refresh-after")) {
                h.refresh_after_s = try p.int(u32, 0);
            } else if (p.is(opt, "--no-push")) {
                h.no_push = try p.flag();
            } else return p.unknown(opt);
        }
        h.agent = if (agent) |a| try p.checkAgent(a) else null;
        h.remote = remote;
        h.stale_after_s = stale_after_s;
        return .{ .hook = h };
    }

    if (std.mem.eql(u8, cmd, "mcp")) {
        var m: McpArgs = .{};
        while (try p.next()) |opt| {
            if (p.is(opt, "--repo")) {
                m.repo = try p.value();
            } else if (p.is(opt, "--agent")) {
                agent = try p.value();
            } else if (p.is(opt, "--remote")) {
                remote = try p.value();
            } else if (p.is(opt, "--stale-after")) {
                stale_after_s = try p.int(i64, 0);
            } else return p.unknown(opt);
        }
        m.agent = if (agent) |a| try p.checkAgent(a) else null;
        m.remote = remote;
        m.stale_after_s = stale_after_s;
        return .{ .mcp = m };
    }

    return p.fail(error.UnknownCommand, "unknown command '{s}'", .{cmd});
}

fn isAny(s: []const u8, candidates: []const []const u8) bool {
    for (candidates) |c| if (std.mem.eql(u8, s, c)) return true;
    return false;
}

/// Iterates over `--name value`, `--name=value` and `--flag` arguments.
const Parser = struct {
    arena: std.mem.Allocator,
    argv: []const []const u8,
    diag: *Diagnostic,
    i: usize = 0,
    name: []const u8 = "",
    inline_value: ?[]const u8 = null,

    fn next(p: *Parser) ParseError!?[]const u8 {
        if (p.i >= p.argv.len) return null;
        const arg = p.argv[p.i];
        p.i += 1;
        if (!std.mem.startsWith(u8, arg, "--")) {
            return p.fail(error.UnknownOption, "unexpected argument '{s}'", .{arg});
        }
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            p.name = arg[0..eq];
            p.inline_value = arg[eq + 1 ..];
        } else {
            p.name = arg;
            p.inline_value = null;
        }
        return p.name;
    }

    fn is(_: *Parser, opt: []const u8, name: []const u8) bool {
        return std.mem.eql(u8, opt, name);
    }

    fn value(p: *Parser) ParseError![]const u8 {
        if (p.inline_value) |v| return v;
        if (p.i >= p.argv.len) return p.fail(error.MissingValue, "{s} requires a value", .{p.name});
        defer p.i += 1;
        return p.argv[p.i];
    }

    fn flag(p: *Parser) ParseError!bool {
        if (p.inline_value != null) return p.fail(error.InvalidValue, "{s} does not take a value", .{p.name});
        return true;
    }

    fn int(p: *Parser, comptime T: type, min: T) ParseError!T {
        const v = try p.value();
        const n = std.fmt.parseInt(T, v, 10) catch
            return p.fail(error.InvalidValue, "invalid number '{s}' for {s}", .{ v, p.name });
        if (n < min) return p.fail(error.InvalidValue, "{s} must be at least {d}", .{ p.name, min });
        return n;
    }

    /// Appends the comma-separated paths of the current option.
    /// On Windows, backslashes become slashes: git paths use slashes.
    fn fileList(p: *Parser, list: *std.ArrayList([]const u8)) ParseError!void {
        var it = std.mem.tokenizeScalar(u8, try p.value(), ',');
        while (it.next()) |path| {
            if (builtin.os.tag == .windows) {
                const copy = try p.arena.dupe(u8, path);
                std.mem.replaceScalar(u8, copy, '\\', '/');
                try list.append(p.arena, copy);
            } else {
                try list.append(p.arena, path);
            }
        }
    }

    fn checkAgent(p: *Parser, id: []const u8) ParseError![]const u8 {
        if (!refs.validateAgentId(id)) {
            return p.fail(error.InvalidValue, "invalid agent id '{s}' (1-64 chars of A-Z a-z 0-9 . _ -)", .{id});
        }
        return id;
    }

    fn unknown(p: *Parser, opt: []const u8) ParseError {
        return p.fail(error.UnknownOption, "unknown option '{s}'", .{opt});
    }

    fn fail(p: *Parser, err: ParseError, comptime fmt: []const u8, args: anytype) ParseError {
        p.diag.message = std.fmt.allocPrint(p.arena, fmt, args) catch return error.OutOfMemory;
        return err;
    }
};

fn testParse(arena: std.mem.Allocator, argv: []const []const u8) ParseError!Command {
    var diag: Diagnostic = .{};
    return parse(arena, argv, null, &diag);
}

test "status with all options" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const cmd = try testParse(arena_state.allocator(), &.{
        "status",  "--agent",          "alice", "--state=blocked", "--plan", "P1",
        "--files", "src/a.zig,src/b/", "--msg", "waiting",         "--push",
    });
    const s = cmd.status;
    try t.expectEqualStrings("alice", s.agent);
    try t.expectEqual(State.blocked, s.state);
    try t.expectEqualStrings("P1", s.plan.?);
    try t.expectEqual(@as(usize, 2), s.files.len);
    try t.expectEqualStrings("src/b/", s.files[1]);
    try t.expectEqualStrings("waiting", s.msg.?);
    try t.expect(s.push);
    try t.expectEqualStrings("origin", s.remote);
}

test "agent id falls back to the default" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    const cmd = try parse(arena_state.allocator(), &.{ "status", "--state", "idle" }, "envbot", &diag);
    try t.expectEqualStrings("envbot", cmd.status.agent);
}

test "list, check and watch" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try t.expect((try testParse(arena, &.{ "list", "--active-only" })).list.active_only);
    try t.expect(!(try testParse(arena, &.{"list"})).list.active_only);

    const c = (try testParse(arena, &.{ "check", "--files", "a", "--files", "b,c", "--stale-after", "60" })).check;
    try t.expectEqual(@as(usize, 3), c.files.len);
    try t.expectEqual(@as(i64, 60), c.stale_after_s);

    const w = (try testParse(arena, &.{ "watch", "--interval", "30", "--count=2" })).watch;
    try t.expectEqual(@as(u32, 30), w.interval_s);
    try t.expectEqual(@as(u32, 2), w.count.?);
    try t.expectEqual(@as(u32, 10), (try testParse(arena, &.{"watch"})).watch.interval_s);

    const u = (try testParse(arena, &.{ "tui", "--all", "--remote", "upstream" })).tui;
    try t.expect(u.all);
    try t.expectEqualStrings("upstream", u.remote);

    try t.expect((try testParse(arena, &.{})) == .help);
    try t.expect((try testParse(arena, &.{ "list", "--help" })) == .help);
    try t.expect((try testParse(arena, &.{"version"})) == .version);
    try t.expect((try testParse(arena, &.{"--version"})) == .version);
}

test "hook and mcp" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const h = (try testParse(arena, &.{ "hook", "pre-tool-use", "--on-conflict=ask", "--no-push" })).hook;
    try t.expectEqual(HookEvent.@"pre-tool-use", h.event);
    try t.expectEqual(@as(u32, 600), h.refresh_after_s);
    try t.expectEqual(HookEvent.@"post-tool-use", (try testParse(arena, &.{ "hook", "post-tool-use", "--refresh-after", "0" })).hook.event);
    try t.expectEqual(OnConflict.ask, h.on_conflict.?);
    try t.expect((try testParse(arena, &.{ "hook", "pre-tool-use" })).hook.on_conflict == null);
    try t.expect(h.no_push);
    try t.expect(h.agent == null);
    try t.expectError(error.MissingRequired, testParse(arena, &.{"hook"}));
    try t.expectError(error.InvalidValue, testParse(arena, &.{ "hook", "stop" }));
    try t.expectError(error.InvalidValue, testParse(arena, &.{ "hook", "session-end", "--on-conflict", "warn" }));

    const m = (try testParse(arena, &.{ "mcp", "--repo", "/x", "--agent", "bot" })).mcp;
    try t.expectEqualStrings("/x", m.repo.?);
    try t.expectEqualStrings("bot", m.agent.?);
}

test "usage errors" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try t.expectError(error.UnknownCommand, testParse(arena, &.{"frobnicate"}));
    try t.expectError(error.UnknownOption, testParse(arena, &.{ "list", "--nope" }));
    try t.expectError(error.MissingRequired, testParse(arena, &.{ "status", "--state", "idle" }));
    try t.expectError(error.MissingRequired, testParse(arena, &.{ "status", "--agent", "a" }));
    try t.expectError(error.MissingRequired, testParse(arena, &.{"check"}));
    try t.expectError(error.MissingValue, testParse(arena, &.{ "check", "--files" }));
    try t.expectError(error.InvalidValue, testParse(arena, &.{ "status", "--agent", "a/b", "--state", "idle" }));
    try t.expectError(error.InvalidValue, testParse(arena, &.{ "status", "--agent", "a", "--state", "busy" }));
    try t.expectError(error.InvalidValue, testParse(arena, &.{ "watch", "--interval", "0" }));
    try t.expectError(error.InvalidValue, testParse(arena, &.{ "watch", "--interval", "soon" }));
}

test "backslashes in --files become slashes on Windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const c = (try testParse(arena_state.allocator(), &.{ "check", "--files", "src\\lib\\a.zig,docs" })).check;
    try t.expectEqualStrings("src/lib/a.zig", c.files[0]);
}

//! `git agents hook <event>`: Claude Code hooks. Each reads the hook's JSON
//! from stdin and never fails the session: a git or parse problem is reported
//! on stderr and the hook exits 0, so Claude carries on as without it.
//!
//! - session-start: fetches, tells Claude its agent id and the active claims
//!   of the other agents (additionalContext), and exports GIT_AGENTS_ID to
//!   the session's Bash commands via $CLAUDE_ENV_FILE.
//! - pre-tool-use: for Edit, Write, MultiEdit and NotebookEdit, claims the
//!   path for this agent and pushes the claim. If another active agent
//!   claims it too, Claude is told so (--on-conflict allow, the default);
//!   with ask the user decides, with deny the edit is refused; in both
//!   cases nothing is claimed.
//! - user-prompt-submit and post-tool-use: a heartbeat. It fetches (at most
//!   every --fetch-interval) and pushes a working or blocked status again
//!   once it is --refresh-after old, so that it does not go stale while the
//!   agent reads or runs tests. user-prompt-submit also tells Claude its
//!   status and the other active agents, and asks it to publish a new task
//!   (plan, message, files) before it begins.
//! - session-end: sets this agent idle and pushes.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const args = @import("../args.zig");
const common = @import("../common.zig");
const status_cmd = @import("status.zig");
const refs = @import("../../git/refs.zig");
const status_mod = @import("../../protocol/status.zig");
const AgentStatus = status_mod.AgentStatus;

/// Tools whose input names a file that is about to change.
const edit_tools = [_][]const u8{ "Edit", "Write", "MultiEdit", "NotebookEdit" };

/// Name of the fetch timestamp file in the git directory.
const fetch_stamp = "git-agents-fetched";

/// post-tool-use runs a heartbeat at most this often per agent.
const heartbeat_interval_s: i64 = 60;

const max_input = 64 * 1024 * 1024;

pub fn run(ctx: *common.Context, environ_map: ?*const std.process.Environ.Map, opts: args.HookArgs) !u8 {
    var in_buffer: [4096]u8 = undefined;
    var in_file = Io.File.stdin().readerStreaming(ctx.io, &in_buffer);
    const input = in_file.interface.allocRemaining(ctx.arena, .limited(max_input)) catch |err| {
        warn("cannot read the hook input: {t}", .{err});
        return 0;
    };
    handle(ctx, environ_map, opts, input) catch |err| switch (err) {
        error.GitFailed => warn("git failed: {s}", .{ctx.git.last_error}),
        error.WriteFailed => return 0,
        else => warn("{t}", .{err}),
    };
    return 0;
}

fn warn(comptime fmt: []const u8, a: anytype) void {
    std.debug.print("git-agents hook: " ++ fmt ++ "\n", a);
}

/// Handles one hook event; `input` is the JSON Claude Code sent on stdin.
pub fn handle(ctx: *common.Context, environ_map: ?*const std.process.Environ.Map, opts: args.HookArgs, input: []const u8) !void {
    const root = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, input, .{}) catch {
        warn("the hook input is not JSON", .{});
        return;
    };
    if (root != .object) return;
    const obj = root.object;

    if (getString(obj, "cwd")) |cwd| ctx.git.repo_dir = cwd;
    const repo = Repo.find(ctx) catch return; // not in a git repository: nothing to coordinate
    const env_agent = if (environ_map) |m| m.get("GIT_AGENTS_ID") else null;
    const agent = opts.agent orelse
        (if (env_agent) |a| (if (refs.validateAgentId(a)) a else null) else null) orelse
        try agentFromSession(ctx.arena, getString(obj, "session_id"));

    switch (opts.event) {
        .@"session-start" => try sessionStart(ctx, environ_map, opts, repo, agent, env_agent == null),
        .@"user-prompt-submit" => try userPromptSubmit(ctx, opts, repo, agent),
        .@"pre-tool-use" => try preToolUse(ctx, opts, onConflict(environ_map, opts), repo, agent, obj),
        .@"post-tool-use" => try postToolUse(ctx, opts, repo, agent),
        .@"session-end" => try sessionEnd(ctx, opts, agent),
    }
}

fn sessionStart(
    ctx: *common.Context,
    environ_map: ?*const std.process.Environ.Map,
    opts: args.HookArgs,
    repo: Repo,
    agent: []const u8,
    export_agent: bool,
) !void {
    // Later Bash commands of the session see the same id as the hooks.
    if (export_agent) if (environ_map) |m| if (m.get("CLAUDE_ENV_FILE")) |path| {
        appendLine(ctx, path, try std.fmt.allocPrint(ctx.arena, "export GIT_AGENTS_ID={s}", .{agent})) catch |err|
            warn("cannot write {s}: {t}", .{ path, err });
    };

    const fetched = fetch(ctx, opts, repo, agent, true);
    const statuses = try ctx.loadStatuses();
    const now = ctx.now();

    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.print(
        \\git-agents: several agents may work in this repository at the same time. You are agent "{s}".
        \\Every file you edit is claimed for you and pushed to refs/agents/{s}. If another active agent claims a file you edit, a hook tells you who and why (or, if so configured, asks the user or blocks the edit). When the session ends you are set idle.
        \\To announce a larger task before you start, claim its files or directories up front: `git agents status --state working --files <p1,p2> --plan <id> --msg "<what>" --push` (GIT_AGENTS_ID is set), or the git-agents MCP tools with agent "{s}". `git agents list --fetch` shows everyone.
        \\
    , .{ agent, agent, agent });
    if (!fetched) try w.writeAll("(Could not fetch refs/agents/* from the remote; the list below may be out of date.)\n");

    try writeOthers(ctx, w, statuses, agent, now, opts.stale_after_s);
    try writeEventContext(ctx.out, "SessionStart", aw.written());
}

/// "Active agents now:" and one line per active agent other than `agent`.
fn writeOthers(ctx: *common.Context, w: *Io.Writer, statuses: []const AgentStatus, agent: []const u8, now: i64, stale_after_s: i64) !void {
    var others: usize = 0;
    for (statuses) |s| {
        if (std.mem.eql(u8, s.agent_id, agent) or !s.isActive(now, stale_after_s)) continue;
        if (others == 0) try w.writeAll("Active agents now:\n");
        others += 1;
        try w.writeAll("- ");
        try writeStatus(ctx, w, s, now);
        try w.writeByte('\n');
    }
    if (others == 0) try w.writeAll("No other agent is active right now.\n");
}

/// "alice: working, 5m ago, plan P1, files src,docs, "msg"".
fn writeStatus(ctx: *common.Context, w: *Io.Writer, s: AgentStatus, now: i64) !void {
    try w.print("{s}: {t}, {s} ago", .{ s.agent_id, s.state, try common.fmtAge(ctx.arena, s.ageSeconds(now)) });
    if (s.plan_id) |p| try w.print(", plan {s}", .{try common.sanitize(ctx.arena, p)});
    if (s.files.len > 0) try w.print(", files {s}", .{try common.sanitize(ctx.arena, try std.mem.join(ctx.arena, ",", s.files))});
    if (s.msg) |m| try w.print(", \"{s}\"", .{try common.sanitize(ctx.arena, m)});
}

/// Context for Claude from a SessionStart or UserPromptSubmit hook.
fn writeEventContext(out: *Io.Writer, event: []const u8, text: []const u8) !void {
    var s: std.json.Stringify = .{ .writer = out };
    try s.beginObject();
    try s.objectField("hookSpecificOutput");
    try s.beginObject();
    try s.objectField("hookEventName");
    try s.write(event);
    try s.objectField("additionalContext");
    try s.write(text);
    try s.endObject();
    try s.endObject();
    try out.writeByte('\n');
}

/// Keeps the agent's status current while it works, also when it does not
/// edit: fetches (at most every --fetch-interval) and pushes a working or
/// blocked status again once it is --refresh-after old, so that agents on
/// other machines do not see it go stale.
fn heartbeat(ctx: *common.Context, opts: args.HookArgs, repo: Repo, agent: []const u8) ![]AgentStatus {
    _ = fetch(ctx, opts, repo, agent, false);
    const statuses = try ctx.loadStatuses();
    const now = ctx.now();
    const own = findOwn(statuses, agent) orelse return statuses;
    if (own.state == .idle or own.ageSeconds(now) < opts.refresh_after_s) return statuses;
    try status_cmd.write(ctx, .{ .agent = agent, .state = own.state, .plan = own.plan_id, .files = own.files, .msg = own.msg });
    if (!opts.no_push) ctx.git.pushAgent(opts.remote, agent) catch |err| switch (err) {
        error.GitFailed => warn("refreshed the status locally, but the push to '{s}' failed: {s}", .{ opts.remote, ctx.git.last_error }),
        else => return err,
    };
    return statuses;
}

/// After every tool call: a heartbeat, at most once a minute per agent, so
/// that most calls cost one git process.
fn postToolUse(ctx: *common.Context, opts: args.HookArgs, repo: Repo, agent: []const u8) !void {
    const stamp = try std.fmt.allocPrint(ctx.arena, "{s}/git-agents-heartbeat-{s}", .{ repo.git_dir, agent });
    const now = ctx.now();
    if (readStamp(ctx, stamp)) |last| if (now - last >= 0 and now - last < heartbeat_interval_s) return;
    writeStamp(ctx, stamp, now);
    _ = try heartbeat(ctx, opts, repo, agent);
}

/// Before Claude handles a prompt: a heartbeat, then a note with the own
/// status, the other active agents, and a reminder to publish a new task.
fn userPromptSubmit(ctx: *common.Context, opts: args.HookArgs, repo: Repo, agent: []const u8) !void {
    const statuses = try heartbeat(ctx, opts, repo, agent);
    const now = ctx.now();

    var aw: Io.Writer.Allocating = .init(ctx.arena);
    const w = &aw.writer;
    try w.print("git-agents: you are agent \"{s}\"; ", .{agent});
    const own = findOwn(statuses, agent);
    if (own != null and own.?.state != .idle and !own.?.isStale(now, opts.stale_after_s)) {
        try w.writeAll("your status is ");
        try writeStatus(ctx, w, own.?, now);
        try w.writeAll(".\n");
    } else {
        try w.writeAll("your status is idle, nothing claimed.\n");
    }
    try w.writeAll(
        \\If this request starts a new task, publish it before you begin: the git-agents MCP tool set_status (state working, plan, msg, the files or directories you will change) or `git agents status --state working --files <paths> --plan <id> --msg "<what>" --push`. When a task is done, set state idle.
        \\
    );
    try writeOthers(ctx, w, statuses, agent, now, opts.stale_after_s);
    try writeEventContext(ctx.out, "UserPromptSubmit", aw.written());
}

fn preToolUse(ctx: *common.Context, opts: args.HookArgs, on_conflict: args.OnConflict, repo: Repo, agent: []const u8, obj: std.json.ObjectMap) !void {
    const tool = getString(obj, "tool_name") orelse return;
    for (edit_tools) |t| {
        if (std.mem.eql(u8, t, tool)) break;
    } else return;
    const tool_input = obj.get("tool_input") orelse return;
    if (tool_input != .object) return;
    const file = getString(tool_input.object, "file_path") orelse
        getString(tool_input.object, "notebook_path") orelse return;
    const path = try repo.relative(ctx.arena, file, getString(obj, "cwd")) orelse return;
    if (path.len == 0) return;

    _ = fetch(ctx, opts, repo, agent, false);
    const statuses = try ctx.loadStatuses();
    const now = ctx.now();

    const conflicts = try common.findConflicts(ctx.arena, statuses, agent, &.{path}, now, opts.stale_after_s);
    if (conflicts.len > 0) {
        var aw: Io.Writer.Allocating = .init(ctx.arena);
        const w = &aw.writer;
        try w.writeAll("git-agents: another active agent claims this path:\n");
        for (conflicts) |c| {
            try w.writeAll("- ");
            try common.writeConflict(ctx.arena, w, c, now);
            try w.writeByte('\n');
        }
        switch (on_conflict) {
            .allow => {
                try w.print(
                    \\You are agent "{s}". Your edit goes ahead and the file is now claimed by you too. Keep your change compatible with theirs, since both edits will have to be merged, and tell the user that you both work on it.
                , .{agent});
                // No permission decision: the edit goes through the usual checks.
                try writeEventContext(ctx.out, "PreToolUse", aw.written());
            },
            .ask, .deny => {
                try w.print(
                    \\You are agent "{s}". Leave this file to that agent: work on something else, or wait until it is idle (`git agents list --fetch`). Edit it anyway only if the user tells you to.
                , .{agent});
                // Not claimed: the edit may not happen.
                try writeDecision(ctx.out, @tagName(on_conflict), aw.written());
                return;
            },
        }
    }

    try claim(ctx, opts, statuses, agent, path, now);
}

/// Adds `path` to the claims of `agent` unless one of them already covers
/// it, and pushes the new status (best effort).
fn claim(ctx: *common.Context, opts: args.HookArgs, statuses: []const AgentStatus, agent: []const u8, path: []const u8, now: i64) !void {
    var files: std.ArrayList([]const u8) = .empty;
    var plan: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var covered = false;
    if (findOwn(statuses, agent)) |own| {
        // An idle or stale status claims nothing: start over.
        if (own.state != .idle and !own.isStale(now, opts.stale_after_s)) {
            try files.appendSlice(ctx.arena, own.files);
            plan = own.plan_id;
            msg = own.msg;
            for (own.files) |f| {
                if (contains(f, path)) covered = true;
            }
            if (covered and own.state == .working and own.ageSeconds(now) < opts.refresh_after_s) return;
        }
    }
    if (!covered) try files.append(ctx.arena, path);

    try status_cmd.write(ctx, .{
        .agent = agent,
        .state = .working,
        .plan = plan,
        .files = files.items,
        .msg = msg,
    });
    if (!opts.no_push) ctx.git.pushAgent(opts.remote, agent) catch |err| switch (err) {
        error.GitFailed => warn("claimed {s} locally, but the push to '{s}' failed: {s}", .{ path, opts.remote, ctx.git.last_error }),
        else => return err,
    };
}

fn sessionEnd(ctx: *common.Context, opts: args.HookArgs, agent: []const u8) !void {
    const statuses = try ctx.loadStatuses();
    const own = findOwn(statuses, agent) orelse return;
    if (own.state == .idle) return;
    try status_cmd.write(ctx, .{ .agent = agent, .state = .idle, .plan = own.plan_id });
    if (!opts.no_push) ctx.git.pushAgent(opts.remote, agent) catch |err| switch (err) {
        error.GitFailed => warn("set idle locally, but the push to '{s}' failed: {s}", .{ opts.remote, ctx.git.last_error }),
        else => return err,
    };
}

fn writeDecision(out: *Io.Writer, decision: []const u8, reason: []const u8) !void {
    var s: std.json.Stringify = .{ .writer = out };
    try s.beginObject();
    try s.objectField("hookSpecificOutput");
    try s.beginObject();
    try s.objectField("hookEventName");
    try s.write("PreToolUse");
    try s.objectField("permissionDecision");
    try s.write(decision);
    try s.objectField("permissionDecisionReason");
    try s.write(reason);
    try s.endObject();
    try s.endObject();
    try out.writeByte('\n');
}

/// Fetches refs/agents/*, at most every `fetch_interval_s` unless `force`.
/// Returns false if the fetch failed (no remote, offline): the hooks then
/// work with what is known locally.
fn fetch(ctx: *common.Context, opts: args.HookArgs, repo: Repo, agent: []const u8, force: bool) bool {
    const stamp = std.fs.path.join(ctx.arena, &.{ repo.git_dir, fetch_stamp }) catch return false;
    const now = ctx.now();
    if (!force) {
        if (readStamp(ctx, stamp)) |t| if (now - t >= 0 and now - t < opts.fetch_interval_s) return true;
    }
    // Stamp first: a failing fetch (no remote) is not retried on every edit.
    writeStamp(ctx, stamp, now);
    ctx.git.fetchAgents(opts.remote, agent) catch |err| {
        if (err == error.GitFailed) warn("fetch from '{s}' failed: {s}", .{ opts.remote, ctx.git.last_error });
        return false;
    };
    return true;
}

/// The unix time in a stamp file, or null.
fn readStamp(ctx: *common.Context, path: []const u8) ?i64 {
    const bytes = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64)) catch return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, bytes, " \r\n"), 10) catch null;
}

fn writeStamp(ctx: *common.Context, path: []const u8, now: i64) void {
    const text = std.fmt.allocPrint(ctx.arena, "{d}\n", .{now}) catch return;
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = text }) catch {};
}

fn appendLine(ctx: *common.Context, path: []const u8, line: []const u8) !void {
    const old = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const sep = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
    try Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = try std.mem.concat(ctx.arena, u8, &.{ old, sep, line, "\n" }) });
}

fn findOwn(statuses: []const AgentStatus, agent: []const u8) ?AgentStatus {
    for (statuses) |s| if (std.mem.eql(u8, s.agent_id, agent)) return s;
    return null;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

/// True if the claim `outer` covers `path`: equal, a parent directory of
/// it, or the repository root.
pub fn contains(outer_raw: []const u8, path_raw: []const u8) bool {
    const outer = status_mod.normalizePath(outer_raw);
    const path = status_mod.normalizePath(path_raw);
    if (outer.len == 0) return true;
    if (!std.mem.startsWith(u8, path, outer)) return false;
    return path.len == outer.len or path[outer.len] == '/';
}

/// "claude-" and the first 8 letters or digits of the session id: stable
/// for a session, distinct between parallel sessions.
pub fn agentFromSession(arena: std.mem.Allocator, session_id: ?[]const u8) ![]const u8 {
    var id: std.ArrayList(u8) = .empty;
    try id.appendSlice(arena, "claude");
    if (session_id) |sid| {
        var n: usize = 0;
        for (sid) |c| {
            if (n == 8) break;
            if (!std.ascii.isAlphanumeric(c)) continue;
            if (n == 0) try id.append(arena, '-');
            try id.append(arena, std.ascii.toLower(c));
            n += 1;
        }
    }
    return id.items;
}

/// Where the repository of the hook's cwd is.
const Repo = struct {
    /// Absolute, with slashes (also on Windows).
    top: []const u8,
    /// Absolute; shared by all worktrees.
    git_dir: []const u8,
    /// The cwd relative to `top`, with a trailing slash, or "".
    prefix: []const u8,

    fn find(ctx: *common.Context) !Repo {
        const out = try ctx.git.run(&.{ "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir", "--show-prefix" }, null);
        var lines = std.mem.splitScalar(u8, out, '\n');
        const top = std.mem.trimEnd(u8, lines.next() orelse return error.GitFailed, "\r");
        const git_dir = std.mem.trimEnd(u8, lines.next() orelse return error.GitFailed, "\r");
        const prefix = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
        if (top.len == 0 or git_dir.len == 0) return error.GitFailed;
        return .{ .top = top, .git_dir = git_dir, .prefix = prefix };
    }

    /// `file` relative to the repository, with slashes; null if it is
    /// outside. Tried against the top level and, for a cwd reached through
    /// a symlink, against the cwd.
    fn relative(repo: Repo, arena: std.mem.Allocator, file: []const u8, cwd: ?[]const u8) !?[]const u8 {
        const f = try slashes(arena, file);
        if (under(f, repo.top)) |rest| return rest;
        if (cwd) |c| if (under(f, try slashes(arena, c))) |rest| {
            return try std.mem.concat(arena, u8, &.{ repo.prefix, rest });
        };
        return null;
    }
};

fn slashes(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (builtin.os.tag != .windows) return path;
    const copy = try arena.dupe(u8, path);
    std.mem.replaceScalar(u8, copy, '\\', '/');
    return copy;
}

/// The part of `path` below `dir`, or null. Case-insensitive on Windows.
pub fn under(path: []const u8, dir_raw: []const u8) ?[]const u8 {
    const dir = std.mem.trimEnd(u8, dir_raw, "/");
    if (path.len <= dir.len + 1 or path[dir.len] != '/') return null;
    const head = path[0..dir.len];
    const same = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(head, dir) else std.mem.eql(u8, head, dir);
    return if (same) path[dir.len + 1 ..] else null;
}

test agentFromSession {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expectEqualStrings("claude-abc12345", try agentFromSession(arena, "ABC12345-6789-xyz"));
    try t.expectEqualStrings("claude-ab", try agentFromSession(arena, "a-b"));
    try t.expectEqualStrings("claude", try agentFromSession(arena, null));
    try t.expectEqualStrings("claude", try agentFromSession(arena, "--"));
}

test contains {
    const t = std.testing;
    try t.expect(contains("src", "src/a.zig"));
    try t.expect(contains("src/a.zig", "src/a.zig"));
    try t.expect(contains(".", "src/a.zig"));
    try t.expect(!contains("src/a.zig", "src"));
    try t.expect(!contains("src", "src2/a.zig"));
}

test under {
    const t = std.testing;
    try t.expectEqualStrings("src/a.zig", under("/r/src/a.zig", "/r").?);
    try t.expectEqualStrings("a", under("/r/a", "/r/").?);
    try t.expect(under("/r", "/r") == null);
    try t.expect(under("/rx/a", "/r") == null);
    try t.expect(under("/other/a", "/r") == null);
}

/// Environment variable with the default for --on-conflict, so that plugin
/// users can change it in their settings.
pub const on_conflict_env_var = "GIT_AGENTS_ON_CONFLICT";

/// --on-conflict, else $GIT_AGENTS_ON_CONFLICT, else allow.
fn onConflict(environ_map: ?*const std.process.Environ.Map, opts: args.HookArgs) args.OnConflict {
    if (opts.on_conflict) |c| return c;
    const v = (if (environ_map) |m| m.get(on_conflict_env_var) else null) orelse return .allow;
    return std.meta.stringToEnum(args.OnConflict, std.mem.trim(u8, v, " ")) orelse {
        warn("ignoring {s}='{s}' (expected allow, ask or deny)", .{ on_conflict_env_var, v });
        return .allow;
    };
}

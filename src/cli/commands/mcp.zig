//! `git agents mcp`: a Model Context Protocol server over stdio (JSON-RPC
//! 2.0, one message per line). Its tools are the CLI commands: list_agents,
//! check_files and set_status. Logs go to stderr; stdout carries only
//! protocol messages.

const std = @import("std");
const Io = std.Io;
const args = @import("../args.zig");
const common = @import("../common.zig");
const status_cmd = @import("status.zig");
const list_cmd = @import("list.zig");
const check_cmd = @import("check.zig");
const hook = @import("hook.zig");
const refs = @import("../../git/refs.zig");
const State = @import("../../protocol/status.zig").State;

/// Answered when the client asks for no particular protocol version.
pub const default_protocol_version = "2025-06-18";

const max_message = 4 * 1024 * 1024;

pub const Server = struct {
    io: Io,
    environ_map: ?*const std.process.Environ.Map,
    opts: args.McpArgs,
    version: []const u8,

    fn repoDir(server: *const Server) ?[]const u8 {
        if (server.opts.repo) |r| return r;
        if (server.environ_map) |m| if (m.get("CLAUDE_PROJECT_DIR")) |d| if (d.len > 0) return d;
        return null;
    }

    /// Serves until stdin is closed.
    pub fn serve(server: *Server, gpa: std.mem.Allocator) !u8 {
        const in_buffer = try gpa.alloc(u8, max_message);
        defer gpa.free(in_buffer);
        var in_file = Io.File.stdin().readerStreaming(server.io, in_buffer);
        var out_buffer: [4096]u8 = undefined;
        var out_file = Io.File.stdout().writer(server.io, &out_buffer);
        const out = &out_file.interface;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        while (true) {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            const line = in_file.interface.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    std.debug.print("git-agents mcp: message larger than {d} bytes\n", .{max_message});
                    return 3;
                },
                else => return err,
            } orelse return 0;
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            const response = try server.handle(arena, trimmed) orelse continue;
            try out.writeAll(response);
            try out.writeByte('\n');
            try out.flush();
        }
    }

    /// The response to one JSON-RPC message, or null for a notification.
    pub fn handle(server: *Server, arena: std.mem.Allocator, message: []const u8) !?[]const u8 {
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, message, .{}) catch
            return try errorResponse(arena, .null, -32700, "parse error");
        if (root != .object) return try errorResponse(arena, .null, -32600, "invalid request");
        const obj = root.object;
        const id = obj.get("id") orelse return null; // a notification
        const method = getString(obj, "method") orelse return try errorResponse(arena, id, -32600, "invalid request");
        const params: std.json.ObjectMap = if (obj.get("params")) |p| (if (p == .object) p.object else .empty) else .empty;

        if (std.mem.eql(u8, method, "initialize")) return try result(arena, id, try server.initialize(arena, params));
        if (std.mem.eql(u8, method, "ping")) return try result(arena, id, "{}");
        if (std.mem.eql(u8, method, "tools/list")) return try result(arena, id, tools_json);
        if (std.mem.eql(u8, method, "tools/call")) {
            const name = getString(params, "name") orelse return try errorResponse(arena, id, -32602, "tools/call needs a name");
            const arguments: std.json.ObjectMap = if (params.get("arguments")) |a| (if (a == .object) a.object else .empty) else .empty;
            const tool = std.meta.stringToEnum(Tool, name) orelse
                return try errorResponse(arena, id, -32602, try std.fmt.allocPrint(arena, "unknown tool: {s}", .{name}));
            return try result(arena, id, try server.callTool(arena, tool, arguments));
        }
        return try errorResponse(arena, id, -32601, try std.fmt.allocPrint(arena, "method not found: {s}", .{method}));
    }

    fn initialize(server: *Server, arena: std.mem.Allocator, params: std.json.ObjectMap) ![]const u8 {
        var aw: Io.Writer.Allocating = .init(arena);
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        try s.beginObject();
        try s.objectField("protocolVersion");
        // Only tools are offered, which every revision supports alike.
        try s.write(getString(params, "protocolVersion") orelse default_protocol_version);
        try s.objectField("capabilities");
        try s.print("{{\"tools\":{{}}}}", .{});
        try s.objectField("serverInfo");
        try s.beginObject();
        try s.objectField("name");
        try s.write("git-agents");
        try s.objectField("version");
        try s.write(server.version);
        try s.endObject();
        try s.objectField("instructions");
        try s.write(instructions);
        try s.endObject();
        return aw.written();
    }

    const Tool = enum { list_agents, check_files, set_status };

    /// Runs a tool; its output (or the error) becomes the text content.
    fn callTool(server: *Server, arena: std.mem.Allocator, tool: Tool, a: std.json.ObjectMap) ![]const u8 {
        var text: Io.Writer.Allocating = .init(arena);
        var ctx: common.Context = .{
            .arena = arena,
            .io = server.io,
            .out = &text.writer,
            .git = .{ .arena = arena, .io = server.io, .repo_dir = server.repoDir(), .environ_map = server.environ_map },
        };
        const is_error = server.runTool(&ctx, tool, a) catch |err| blk: {
            switch (err) {
                error.GitFailed => try ctx.out.print("git failed: {s}\n", .{ctx.git.last_error}),
                error.FileNotFound => try ctx.out.writeAll("git executable not found in PATH\n"),
                else => try ctx.out.print("error: {t}\n", .{err}),
            }
            break :blk true;
        };

        var aw: Io.Writer.Allocating = .init(arena);
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        try s.beginObject();
        try s.objectField("content");
        try s.beginArray();
        try s.beginObject();
        try s.objectField("type");
        try s.write("text");
        try s.objectField("text");
        try s.write(text.written());
        try s.endObject();
        try s.endArray();
        try s.objectField("isError");
        try s.write(is_error);
        try s.endObject();
        return aw.written();
    }

    /// Returns whether the call failed; the text explains it.
    fn runTool(server: *Server, ctx: *common.Context, tool: Tool, a: std.json.ObjectMap) !bool {
        const o = server.opts;
        const agent = getString(a, "agent") orelse o.agent orelse
            if (server.environ_map) |m| m.get("GIT_AGENTS_ID") else null;
        if (agent) |id| if (!refs.validateAgentId(id)) {
            try ctx.out.print("invalid agent id '{s}' (1-64 chars of A-Z a-z 0-9 . _ -)\n", .{id});
            return true;
        };

        switch (tool) {
            .list_agents => {
                if (getBool(a, "fetch") orelse true) try fetch(ctx, o.remote, agent);
                _ = try list_cmd.run(ctx, .{
                    .active_only = getBool(a, "active_only") orelse false,
                    .stale_after_s = o.stale_after_s,
                });
                return false;
            },
            .check_files => {
                const files = try getPaths(ctx, a, "files");
                if (files.len == 0) {
                    try ctx.out.writeAll("files is required: the paths to check\n");
                    return true;
                }
                if (getBool(a, "fetch") orelse true) try fetch(ctx, o.remote, agent);
                _ = try check_cmd.run(ctx, .{ .files = files, .agent = agent, .stale_after_s = o.stale_after_s });
                return false;
            },
            .set_status => {
                const id = agent orelse {
                    try ctx.out.writeAll("agent is required (or start the server with --agent or $GIT_AGENTS_ID)\n");
                    return true;
                };
                const state_name = getString(a, "state") orelse "";
                const state = std.meta.stringToEnum(State, state_name) orelse {
                    try ctx.out.writeAll("state must be working, idle or blocked\n");
                    return true;
                };
                const opts: args.StatusArgs = .{
                    .agent = id,
                    .state = state,
                    .plan = getString(a, "plan"),
                    .files = try getPaths(ctx, a, "files"),
                    .msg = getString(a, "msg"),
                    .push = getBool(a, "push") orelse true,
                    .remote = o.remote,
                };
                // Same output and push handling as the CLI, but the push
                // error goes into the result.
                try status_cmd.write(ctx, opts);
                if (!opts.push) {
                    try ctx.out.print("{s}: {t} (local only, not pushed)\n", .{ id, state });
                    return false;
                }
                ctx.git.pushAgent(o.remote, id) catch |err| switch (err) {
                    error.GitFailed => {
                        try ctx.out.print("{s}: {t} saved locally, but the push to '{s}' failed:\n{s}\n", .{ id, state, o.remote, ctx.git.last_error });
                        return true;
                    },
                    else => return err,
                };
                try ctx.out.print("{s}: {t} (pushed to {s})\n", .{ id, state, o.remote });
                return false;
            },
        }
    }
};

/// A failed fetch (offline, no remote) is reported, then the local state is used.
fn fetch(ctx: *common.Context, remote: []const u8, agent: ?[]const u8) !void {
    ctx.git.fetchAgents(remote, agent) catch |err| switch (err) {
        error.GitFailed => try ctx.out.print("warning: fetch from '{s}' failed, showing the local state: {s}\n", .{ remote, ctx.git.last_error }),
        else => return err,
    };
}

/// A string array argument as repo-relative paths: absolute paths inside the
/// repository are made relative, backslashes become slashes.
fn getPaths(ctx: *common.Context, a: std.json.ObjectMap, key: []const u8) ![]const []const u8 {
    const v = a.get(key) orelse return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    var top: ?[]const u8 = null;
    const items: []const std.json.Value = switch (v) {
        .array => |arr| arr.items,
        .string => &.{v},
        else => &.{},
    };
    for (items) |item| {
        if (item != .string) continue;
        var it = std.mem.tokenizeScalar(u8, item.string, ',');
        while (it.next()) |raw| {
            const p = try ctx.arena.dupe(u8, std.mem.trim(u8, raw, " "));
            std.mem.replaceScalar(u8, p, '\\', '/');
            if (p.len == 0) continue;
            if (std.fs.path.isAbsolute(p) or std.fs.path.isAbsoluteWindows(p)) {
                if (top == null) top = std.mem.trimEnd(u8, try ctx.git.run(&.{ "rev-parse", "--show-toplevel" }, null), "\r\n");
                try list.append(ctx.arena, hook.under(p, top.?) orelse p);
            } else {
                try list.append(ctx.arena, p);
            }
        }
    }
    return list.items;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string and v.string.len > 0) v.string else null;
}

fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn result(arena: std.mem.Allocator, id: std.json.Value, result_json: []const u8) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("id");
    try s.write(id);
    try s.objectField("result");
    try s.print("{s}", .{result_json});
    try s.endObject();
    return aw.written();
}

fn errorResponse(arena: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) ![]const u8 {
    var aw: Io.Writer.Allocating = .init(arena);
    var s: std.json.Stringify = .{ .writer = &aw.writer };
    try s.beginObject();
    try s.objectField("jsonrpc");
    try s.write("2.0");
    try s.objectField("id");
    try s.write(id);
    try s.objectField("error");
    try s.beginObject();
    try s.objectField("code");
    try s.write(code);
    try s.objectField("message");
    try s.write(message);
    try s.endObject();
    try s.endObject();
    return aw.written();
}

const instructions =
    \\git-agents coordinates several AI agents working in the same git repository. Each agent publishes its status (working, idle or blocked) and the files or directories it works on as refs/agents/<agent-id>, synced through the git remote.
    \\Before you start a task, call check_files with the paths you plan to change; if another active agent claims them, you may still work on them, but keep your changes easy to merge and tell the user who else works there. Then call set_status with state "working" and those files; when you finish, call set_status with state "idle". Use list_agents to see who works on what.
;

/// The tools/list result.
/// The tools/list result, on one line: stdio messages are separated by
/// newlines, so none may contain one.
const tools_json = oneLine(tools_json_source);

const tools_json_source =
    \\{"tools":[
    \\{"name":"list_agents","description":"Show the latest status of every agent in the repository: state, age, plan, claimed files and message. Fetches refs/agents/* from the remote first.","inputSchema":{"type":"object","properties":{"active_only":{"type":"boolean","description":"Only agents that are working or blocked and not stale. Default false."},"fetch":{"type":"boolean","description":"Fetch from the remote first. Default true."}}}},
    \\{"name":"check_files","description":"Check whether another active agent works on any of the given files or directories (a directory overlaps everything below it). The text starts with 'ok:' or lists each 'conflict:'.","inputSchema":{"type":"object","properties":{"files":{"type":"array","items":{"type":"string"},"description":"Paths relative to the repository root, or absolute paths inside it."},"agent":{"type":"string","description":"Your own agent id; its claims are never a conflict."},"fetch":{"type":"boolean","description":"Fetch from the remote first. Default true."}},"required":["files"]}},
    \\{"name":"set_status","description":"Publish your status: what you work on and which files or directories you claim. Replaces your previous status and pushes it to the remote.","inputSchema":{"type":"object","properties":{"agent":{"type":"string","description":"Your agent id (1-64 chars of A-Z a-z 0-9 . _ -). Claude Code sessions get theirs at session start."},"state":{"type":"string","enum":["working","idle","blocked"]},"files":{"type":"array","items":{"type":"string"},"description":"Files or directories you work on; replaces the previous list."},"plan":{"type":"string","description":"Id of the plan, issue or task."},"msg":{"type":"string","description":"A short note for the other agents."},"push":{"type":"boolean","description":"Push to the remote. Default true."}},"required":["state"]}}
    \\]}
;

test "initialize, tools/list, notifications and errors" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server: Server = .{ .io = t.io, .environ_map = null, .opts = .{}, .version = "9.9.9" };

    const init = (try server.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}")).?;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, init, .{});
    const res = parsed.object.get("result").?.object;
    try t.expectEqualStrings("2025-03-26", res.get("protocolVersion").?.string);
    try t.expectEqualStrings("9.9.9", res.get("serverInfo").?.object.get("version").?.string);
    try t.expectEqual(@as(i64, 1), parsed.object.get("id").?.integer);

    try t.expect((try server.handle(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);

    const list = (try server.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/list\"}")).?;
    const tools = (try std.json.parseFromSliceLeaky(std.json.Value, arena, list, .{})).object.get("result").?.object.get("tools").?.array;
    try t.expectEqual(@as(usize, 3), tools.items.len);
    for (tools.items) |tool| _ = std.meta.stringToEnum(Server.Tool, tool.object.get("name").?.string).?;
    // One message per line.
    try t.expect(std.mem.indexOfScalar(u8, list, '\n') == null);
    try t.expect(std.mem.indexOfScalar(u8, init, '\n') == null);

    try t.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"parse error"}}
    , (try server.handle(arena, "{nope")).?);
    try t.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":7,"error":{"code":-32601,"message":"method not found: resources/list"}}
    , (try server.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"resources/list\"}")).?);
    try t.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":8,"error":{"code":-32602,"message":"unknown tool: rm"}}
    , (try server.handle(arena, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"rm\"}}")).?);
}

/// `s` without its newlines (they sit between JSON tokens).
fn oneLine(comptime s: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(10 * s.len);
        var buf: [s.len]u8 = undefined;
        var n: usize = 0;
        for (s) |c| {
            if (c == '\n') continue;
            buf[n] = c;
            n += 1;
        }
        const final = buf[0..n].*;
        return &final;
    }
}

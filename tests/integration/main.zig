//! Integration tests: a local bare repository acts as the remote and two
//! simulated agents (two clones) push status updates in parallel and query
//! each other. The binary under test is `build_options.git_agents_bin`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const t = std.testing;
const io = t.io;

/// $TMPDIR, or %TEMP% on Windows.
fn tempDir(env: *const std.process.Environ.Map) []const u8 {
    if (builtin.os.tag == .windows) return env.get("TEMP") orelse env.get("TMP") orelse "C:\\Windows\\Temp";
    return env.get("TMPDIR") orelse "/tmp";
}

const Result = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

/// A bare remote plus two clones, `a` (agent alice) and `b` (agent bob),
/// in a directory below the system's temporary directory (not inside this repository, which may be
/// on a slow bind mount). The remote has one commit on `main` and a tag.
const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    bin: []const u8,
    env: std.process.Environ.Map,

    fn init(f: *Fixture) !void {
        f.arena_state = .init(t.allocator);
        errdefer f.arena_state.deinit();
        const arena = f.arena_state.allocator();

        var cwd_buf: [4096]u8 = undefined;
        const cwd = cwd_buf[0..try std.process.currentPath(io, &cwd_buf)];
        f.bin = try std.fs.path.resolve(arena, &.{ cwd, build_options.git_agents_bin });

        // Keep the developer's git configuration out of the tests.
        f.env = try t.environ.createMap(arena);

        var random: [8]u8 = undefined;
        io.random(&random);
        f.root = try std.fmt.allocPrint(arena, "{s}/git-agents-test-{x}", .{
            tempDir(&f.env),
            std.mem.readInt(u64, &random, .little),
        });
        try std.Io.Dir.cwd().createDirPath(io, f.root);
        errdefer std.Io.Dir.cwd().deleteTree(io, f.root) catch {};
        try f.env.put("GIT_CONFIG_GLOBAL", if (builtin.os.tag == .windows) "NUL" else "/dev/null");
        try f.env.put("GIT_CONFIG_NOSYSTEM", "1");
        try f.env.put("GIT_TERMINAL_PROMPT", "0");
        _ = f.env.swapRemove("GIT_AGENTS_ID");

        try f.ok("", &.{ "git", "init", "-q", "--bare", "-b", "main", "remote.git" });
        try f.ok("", &.{ "git", "clone", "-q", "remote.git", "a" });
        try f.ok("a", &.{ "git", "-c", "user.name=dev", "-c", "user.email=dev@example.com", "commit", "-q", "--allow-empty", "-m", "init" });
        try f.ok("a", &.{ "git", "tag", "v1" });
        try f.ok("a", &.{ "git", "push", "-q", "origin", "HEAD:main", "v1" });
        try f.ok("", &.{ "git", "clone", "-q", "remote.git", "b" });
    }

    fn deinit(f: *Fixture) void {
        std.Io.Dir.cwd().deleteTree(io, f.root) catch {};
        f.arena_state.deinit();
    }

    fn path(f: *Fixture, sub: []const u8) []const u8 {
        return std.fs.path.join(f.arena_state.allocator(), &.{ f.root, sub }) catch @panic("OOM");
    }

    fn run(f: *Fixture, dir: []const u8, argv: []const []const u8) !Result {
        const r = try std.process.run(f.arena_state.allocator(), io, .{
            .argv = argv,
            .cwd = .{ .path = f.path(dir) },
            .environ_map = &f.env,
        });
        return .{
            .code = switch (r.term) {
                .exited => |c| c,
                else => 255,
            },
            .stdout = r.stdout,
            .stderr = r.stderr,
        };
    }

    /// Runs a command that must succeed.
    fn ok(f: *Fixture, dir: []const u8, argv: []const []const u8) !void {
        _ = try f.out(dir, argv);
    }

    /// Runs a command that must succeed and returns its stdout.
    fn out(f: *Fixture, dir: []const u8, argv: []const []const u8) ![]const u8 {
        const r = try f.run(dir, argv);
        if (r.code != 0) {
            std.debug.print("command failed ({d}) in {s}: {s}\n{s}\n", .{ r.code, dir, argv[0], r.stderr });
            return error.CommandFailed;
        }
        return r.stdout;
    }

    /// Runs `git-agents <args>` in clone `dir`.
    fn agents(f: *Fixture, dir: []const u8, args: []const []const u8) !Result {
        return f.run(dir, try std.mem.concat(f.arena_state.allocator(), []const u8, &.{ &.{f.bin}, args }));
    }

    /// Runs `git-agents <args>` in clone `dir` with `input` on stdin.
    fn agentsInput(f: *Fixture, dir: []const u8, args: []const []const u8, input: []const u8) !Result {
        const arena = f.arena_state.allocator();
        var child = try std.process.spawn(io, .{
            .argv = try std.mem.concat(arena, []const u8, &.{ &.{f.bin}, args }),
            .cwd = .{ .path = f.path(dir) },
            .environ_map = &f.env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(io);
        try child.stdin.?.writeStreamingAll(io, input);
        child.stdin.?.close(io);
        child.stdin = null;

        var mr_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var mr: std.Io.File.MultiReader = undefined;
        mr.init(arena, io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();
        while (mr.fill(64, .none)) |_| {} else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        try mr.checkAnyError();
        const term = try child.wait(io);
        return .{
            .code = switch (term) {
                .exited => |c| c,
                else => 255,
            },
            .stdout = try mr.toOwnedSlice(0),
            .stderr = try mr.toOwnedSlice(1),
        };
    }

    /// The JSON Claude Code sends to a hook.
    fn hookInput(f: *Fixture, session: []const u8, dir: []const u8, tool: ?[]const u8, file: ?[]const u8) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(f.arena_state.allocator());
        var s: std.json.Stringify = .{ .writer = &aw.writer };
        try s.beginObject();
        try s.objectField("session_id");
        try s.write(session);
        try s.objectField("cwd");
        try s.write(f.path(dir));
        if (tool) |name| {
            try s.objectField("hook_event_name");
            try s.write("PreToolUse");
            try s.objectField("tool_name");
            try s.write(name);
            try s.objectField("tool_input");
            try s.beginObject();
            try s.objectField("file_path");
            try s.write(file.?);
            try s.objectField("content");
            try s.write("x");
            try s.endObject();
        }
        try s.endObject();
        return aw.written();
    }

    fn spawnAgents(f: *Fixture, dir: []const u8, args: []const []const u8) !std.process.Child {
        return std.process.spawn(io, .{
            .argv = try std.mem.concat(f.arena_state.allocator(), []const u8, &.{ &.{f.bin}, args }),
            .cwd = .{ .path = f.path(dir) },
            .environ_map = &f.env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print("expected not to find \"{s}\" in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedNotContains;
    }
}

test "two agents share status via bare remote" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    const refs_before = try f.out("remote.git", &.{ "git", "for-each-ref", "refs/heads", "refs/tags" });

    // Both agents publish at the same time, several rounds in a row.
    for (0..4) |round| {
        const msg = try std.fmt.allocPrint(f.arena_state.allocator(), "round {d}", .{round});
        var alice = try f.spawnAgents("a", &.{ "status", "--agent", "alice", "--state", "working", "--plan", "PLAN-1", "--files", "src/parser.zig,src/lib/", "--msg", msg, "--push" });
        var bob = try f.spawnAgents("b", &.{ "status", "--agent", "bob", "--state", "blocked", "--files", "docs/guide.md", "--msg", msg, "--push" });
        try t.expect((try alice.wait(io)).success());
        try t.expect((try bob.wait(io)).success());
    }

    // Each agent sees the other one after fetching.
    const list_a = try f.agents("a", &.{ "list", "--fetch" });
    try t.expectEqual(@as(u8, 0), list_a.code);
    try expectContains(list_a.stdout, "alice  working");
    try expectContains(list_a.stdout, "bob    blocked");
    try expectContains(list_a.stdout, "docs/guide.md");
    try expectContains(list_a.stdout, "round 3");

    const list_b = try f.agents("b", &.{ "list", "--fetch", "--active-only" });
    try expectContains(list_b.stdout, "alice");
    try expectContains(list_b.stdout, "PLAN-1");
    try expectContains(list_b.stdout, "src/parser.zig,src/lib");

    // Bob wants a file inside a directory alice works on: conflict.
    const conflict = try f.agents("b", &.{ "check", "--agent", "bob", "--files", "README.md,src/lib/util.zig" });
    try t.expectEqual(@as(u8, 1), conflict.code);
    try expectContains(conflict.stdout, "src/lib/util.zig overlaps src/lib of agent alice");
    try expectNotContains(conflict.stdout, "README.md");

    // Unrelated paths and bob's own claim are fine.
    const free = try f.agents("b", &.{ "check", "--agent", "bob", "--files", "docs/guide.md,build.zig" });
    try t.expectEqual(@as(u8, 0), free.code);

    // Without --agent, bob's own claim counts as a conflict for anyone.
    const anon = try f.agents("a", &.{ "check", "--files", "docs/" });
    try t.expectEqual(@as(u8, 1), anon.code);
    try expectContains(anon.stdout, "agent bob");

    // Alice finishes; after a fetch bob no longer conflicts with her.
    const idle = try f.agents("a", &.{ "status", "--agent", "alice", "--state", "idle", "--push" });
    try t.expectEqual(@as(u8, 0), idle.code);
    const after = try f.agents("b", &.{ "check", "--agent", "bob", "--fetch", "--files", "src/lib/util.zig" });
    try t.expectEqual(@as(u8, 0), after.code);
    const active = try f.agents("b", &.{ "list", "--active-only" });
    try expectNotContains(active.stdout, "alice");

    // The remote got exactly one ref per agent; branches and tags are untouched.
    const agent_refs = try f.out("remote.git", &.{ "git", "for-each-ref", "--format=%(refname)", "refs/agents" });
    try t.expectEqualStrings("refs/agents/alice\nrefs/agents/bob\n", agent_refs);
    try t.expectEqualStrings(refs_before, try f.out("remote.git", &.{ "git", "for-each-ref", "refs/heads", "refs/tags" }));

    // Each status replaces the previous one: no history accumulates.
    try t.expectEqualStrings("1\n", try f.out("remote.git", &.{ "git", "rev-list", "--count", "refs/agents/bob" }));

    // Working tree and index of the clones were never touched.
    try t.expectEqualStrings("", try f.out("a", &.{ "git", "status", "--porcelain" }));
    try t.expectEqualStrings("", try f.out("b", &.{ "git", "status", "--porcelain" }));
}

test "watch fetches agent refs and reports them" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "status", "--agent", "alice", "--state", "working", "--files", "src/", "--push" })).code);
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "status", "--agent", "carol", "--state", "idle", "--push" })).code);

    const watch = try f.agents("b", &.{ "watch", "--count", "2", "--interval", "1" });
    try t.expectEqual(@as(u8, 0), watch.code);
    // Not a terminal: printed once, because the second cycle saw no change.
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, watch.stdout, "AGENT"));
    try expectContains(watch.stdout, "alice  working");
    try expectNotContains(watch.stdout, "carol");

    const all = try f.agents("b", &.{ "watch", "--count", "1", "--all" });
    try expectContains(all.stdout, "carol  idle");

    // Only refs/agents/* arrived; no FETCH_HEAD was written.
    const fetch_head = try f.run("b", &.{ "git", "rev-parse", "-q", "--verify", "FETCH_HEAD" });
    try t.expect(fetch_head.code != 0);

    const broken = try f.agents("b", &.{ "watch", "--count", "1", "--remote", "no-such-remote" });
    try t.expectEqual(@as(u8, 3), broken.code);
    try expectContains(broken.stderr, "fetch from 'no-such-remote' failed");
}

test "unpushed own status survives a fetch, stale claims are ignored" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "status", "--agent", "alice", "--state", "working", "--files", "old.zig", "--push" })).code);
    const local = try f.agents("a", &.{ "status", "--agent", "alice", "--state", "working", "--files", "new.zig" });
    try expectContains(local.stdout, "local only");

    const list = try f.agents("a", &.{ "list", "--fetch", "--agent", "alice" });
    try expectContains(list.stdout, "new.zig");
    // The remote still has the pushed status.
    try expectContains((try f.agents("b", &.{ "list", "--fetch" })).stdout, "old.zig");

    // A claim older than --stale-after no longer blocks others.
    try io.sleep(.fromMilliseconds(1200), .awake);
    try t.expectEqual(@as(u8, 1), (try f.agents("b", &.{ "check", "--files", "old.zig" })).code);
    try t.expectEqual(@as(u8, 0), (try f.agents("b", &.{ "check", "--files", "old.zig", "--stale-after", "0" })).code);
    try expectContains((try f.agents("b", &.{ "list", "--stale-after", "0" })).stdout, "working (stale)");
}

test "usage errors and empty repositories" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try expectContains((try f.agents("a", &.{"list"})).stdout, "no agents");
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "list", "--fetch" })).code);
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "check", "--files", "src/" })).code);

    try t.expectEqual(@as(u8, 2), (try f.agents("a", &.{ "status", "--agent", "../evil", "--state", "idle" })).code);
    try t.expectEqual(@as(u8, 2), (try f.agents("a", &.{ "status", "--agent", "alice" })).code);
    try t.expectEqual(@as(u8, 2), (try f.agents("a", &.{"bogus"})).code);
    // Hooks never exit 2 (it would block Claude), not even for unknown events.
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "hook", "some-future-event" })).code);
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "hook", "pre-tool-use", "--future-option" })).code);
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{"--help"})).code);
    try t.expectEqualStrings("git-agents version " ++ build_options.version ++ "\n", (try f.agents("a", &.{"version"})).stdout);

    // $GIT_AGENTS_ID is the default for --agent.
    try f.env.put("GIT_AGENTS_ID", "envbot");
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "status", "--state", "working" })).code);
    try expectContains((try f.agents("a", &.{"list"})).stdout, "envbot  working");
}

test "claude code hooks claim edited files and report conflicting edits" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const env_file = f.path("claude-env");
    try f.env.put("CLAUDE_ENV_FILE", env_file);

    // Session start: the agent id comes from the session id and is exported.
    const start = try f.agentsInput("a", &.{ "hook", "session-start" }, try f.hookInput("AAAA1111-2222", "a", null, null));
    try t.expectEqual(@as(u8, 0), start.code);
    try expectContains(start.stdout, "\"hookEventName\":\"SessionStart\"");
    try expectContains(start.stdout, "You are agent \\\"claude-aaaa1111\\\"");
    try expectContains(start.stdout, "No other agent is active");
    const exported = try std.Io.Dir.cwd().readFileAlloc(io, env_file, f.arena_state.allocator(), .limited(4096));
    try t.expectEqualStrings("export GIT_AGENTS_ID=claude-aaaa1111\n", exported);
    _ = f.env.swapRemove("CLAUDE_ENV_FILE");

    // Agent a writes src/x.zig: allowed (no output), claimed and pushed.
    const write_a = try f.agentsInput("a", &.{ "hook", "pre-tool-use" }, try f.hookInput("AAAA1111-2222", "a", "Write", f.path("a/src/x.zig")));
    try t.expectEqual(@as(u8, 0), write_a.code);
    try t.expectEqualStrings("", write_a.stdout);
    const list_b = (try f.agents("b", &.{ "list", "--fetch" })).stdout;
    try expectContains(list_b, "claude-aaaa1111  working");
    try expectContains(list_b, "  src/x.zig");

    // Agent b sees the claim at its session start. With --on-conflict deny
    // or ask, its edit of the file is refused or asked about, and not claimed.
    const start_b = try f.agentsInput("b", &.{ "hook", "session-start" }, try f.hookInput("bbbb2222", "b", null, null));
    try expectContains(start_b.stdout, "- claude-aaaa1111: working");
    const deny_b = try f.agentsInput("b", &.{ "hook", "pre-tool-use", "--on-conflict", "deny" }, try f.hookInput("bbbb2222", "b", "Edit", f.path("b/src/x.zig")));
    try t.expectEqual(@as(u8, 0), deny_b.code);
    try expectContains(deny_b.stdout, "\"permissionDecision\":\"deny\"");
    try expectContains(deny_b.stdout, "src/x.zig overlaps src/x.zig of agent claude-aaaa1111");
    const ask_b = try f.agentsInput("b", &.{ "hook", "pre-tool-use", "--on-conflict", "ask" }, try f.hookInput("bbbb2222", "b", "Edit", f.path("b/src/x.zig")));
    try expectContains(ask_b.stdout, "\"permissionDecision\":\"ask\"");
    // $GIT_AGENTS_ON_CONFLICT is the default for the option.
    try f.env.put("GIT_AGENTS_ON_CONFLICT", "deny");
    const env_b = try f.agentsInput("b", &.{ "hook", "pre-tool-use" }, try f.hookInput("bbbb2222", "b", "Edit", f.path("b/src/x.zig")));
    try expectContains(env_b.stdout, "\"permissionDecision\":\"deny\"");
    _ = f.env.swapRemove("GIT_AGENTS_ON_CONFLICT");
    try expectNotContains((try f.agents("a", &.{ "list", "--fetch" })).stdout, "claude-bbbb2222");

    // Other files, other tools and files outside the repository pass.
    try t.expectEqualStrings("", (try f.agentsInput("b", &.{ "hook", "pre-tool-use" }, try f.hookInput("bbbb2222", "b", "Edit", f.path("b/docs/y.md")))).stdout);
    try t.expectEqualStrings("", (try f.agentsInput("b", &.{ "hook", "pre-tool-use" }, try f.hookInput("bbbb2222", "b", "Read", f.path("b/src/x.zig")))).stdout);
    try t.expectEqualStrings("", (try f.agentsInput("b", &.{ "hook", "pre-tool-use" }, try f.hookInput("bbbb2222", "b", "Write", f.path("elsewhere/z")))).stdout);
    const list_a = (try f.agents("a", &.{ "list", "--fetch" })).stdout;
    try expectContains(list_a, "claude-bbbb2222  working");
    try expectContains(list_a, "  docs/y.md");

    // By default the edit goes ahead: Claude is told about the other agent,
    // no permission decision is made, and b claims the file too.
    const edit_b = try f.agentsInput("b", &.{ "hook", "pre-tool-use" }, try f.hookInput("bbbb2222", "b", "Edit", f.path("b/src/x.zig")));
    try t.expectEqual(@as(u8, 0), edit_b.code);
    try expectContains(edit_b.stdout, "\"additionalContext\":\"git-agents: another active agent claims this path");
    try expectContains(edit_b.stdout, "src/x.zig overlaps src/x.zig of agent claude-aaaa1111");
    try expectNotContains(edit_b.stdout, "permissionDecision");
    try expectContains((try f.agents("a", &.{ "list", "--fetch" })).stdout, "docs/y.md,src/x.zig");

    // A second file adds to the claims of agent a.
    _ = try f.agentsInput("a", &.{ "hook", "pre-tool-use" }, try f.hookInput("AAAA1111-2222", "a", "Edit", f.path("a/README.md")));
    try expectContains((try f.agents("b", &.{ "list", "--fetch" })).stdout, "src/x.zig,README.md");

    // Session end: a is idle, so even --on-conflict deny lets b edit the file.
    try t.expectEqual(@as(u8, 0), (try f.agentsInput("a", &.{ "hook", "session-end" }, try f.hookInput("AAAA1111-2222", "a", null, null))).code);
    const after = try f.agentsInput("b", &.{ "hook", "pre-tool-use", "--on-conflict", "deny", "--fetch-interval", "0" }, try f.hookInput("bbbb2222", "b", "Edit", f.path("b/src/x.zig")));
    try t.expectEqualStrings("", after.stdout);
    try expectContains((try f.agents("a", &.{ "list", "--fetch" })).stdout, "claude-aaaa1111  idle");

    // Garbage input and a directory outside any repository are no errors.
    try t.expectEqual(@as(u8, 0), (try f.agentsInput("a", &.{ "hook", "pre-tool-use" }, "not json")).code);
    try t.expectEqual(@as(u8, 0), (try f.agentsInput("", &.{ "hook", "session-start" }, "{\"session_id\":\"x\"}")).code);
}

test "mcp server lists, checks and sets status" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try t.expectEqual(@as(u8, 0), (try f.agents("b", &.{ "status", "--agent", "bob", "--state", "working", "--files", "lib", "--push" })).code);

    const requests =
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"check_files","arguments":{"files":["lib/z.zig","docs"],"agent":"mcpbot"}}}
        \\{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"set_status","arguments":{"agent":"mcpbot","state":"working","files":["docs"],"plan":"P7","msg":"writing docs"}}}
        \\{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_agents","arguments":{"active_only":true}}}
        \\{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"set_status","arguments":{"state":"busy"}}}
        \\{"jsonrpc":"2.0","id":6,"method":"tools/list"}
        \\
    ;
    const r = try f.agentsInput("a", &.{"mcp"}, requests);
    try t.expectEqual(@as(u8, 0), r.code);

    var lines = std.mem.tokenizeScalar(u8, r.stdout, '\n');
    var texts: [6][]const u8 = undefined;
    var errors: [6]bool = undefined;
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const msg = try std.json.parseFromSliceLeaky(std.json.Value, f.arena_state.allocator(), line, .{});
        const res = msg.object.get("result").?.object;
        try t.expectEqual(@as(i64, @intCast(n + 1)), msg.object.get("id").?.integer);
        if (n == 0) {
            try t.expectEqualStrings("git-agents", res.get("serverInfo").?.object.get("name").?.string);
            continue;
        }
        if (n == 5) {
            // Each message is one line: the tools list too.
            try t.expectEqual(@as(usize, 3), res.get("tools").?.array.items.len);
            continue;
        }
        texts[n] = res.get("content").?.array.items[0].object.get("text").?.string;
        errors[n] = res.get("isError").?.bool;
    }
    try t.expectEqual(@as(usize, 6), n);
    try expectContains(texts[1], "conflict: lib/z.zig overlaps lib of agent bob");
    try expectNotContains(texts[1], "docs");
    try expectContains(texts[2], "mcpbot: working (pushed to origin)");
    try expectContains(texts[3], "mcpbot  working");
    try expectContains(texts[3], "P7    docs   writing docs");
    try expectContains(texts[3], "bob");
    try t.expect(!errors[1] and !errors[2] and !errors[3]);
    try t.expect(errors[4]);
    try expectContains(texts[4], "agent is required");

    try expectContains((try f.agents("b", &.{ "list", "--fetch" })).stdout, "mcpbot");
}

test "heartbeat hooks keep a working status fresh and remind of new tasks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ref = "refs/agents/claude-aaaa1111";

    _ = try f.agentsInput("a", &.{ "hook", "pre-tool-use" }, try f.hookInput("AAAA1111-2222", "a", "Write", f.path("a/src/x.zig")));
    const first = try f.out("remote.git", &.{ "git", "rev-parse", ref });

    // A prompt: the own status, a reminder and the others; nothing to push yet.
    const prompt_a = try f.agentsInput("a", &.{ "hook", "user-prompt-submit" }, try f.hookInput("AAAA1111-2222", "a", null, null));
    try t.expectEqual(@as(u8, 0), prompt_a.code);
    try expectContains(prompt_a.stdout, "\"hookEventName\":\"UserPromptSubmit\"");
    try expectContains(prompt_a.stdout, "your status is claude-aaaa1111: working");
    try expectContains(prompt_a.stdout, "files src/x.zig");
    try expectContains(prompt_a.stdout, "If this request starts a new task, publish it");
    try expectContains(prompt_a.stdout, "No other agent is active");
    try t.expectEqualStrings(first, try f.out("remote.git", &.{ "git", "rev-parse", ref }));

    const prompt_b = try f.agentsInput("b", &.{ "hook", "user-prompt-submit" }, try f.hookInput("bbbb2222", "b", null, null));
    try expectContains(prompt_b.stdout, "your status is idle, nothing claimed");
    try expectContains(prompt_b.stdout, "- claude-aaaa1111: working");

    // After any tool, a status older than --refresh-after is pushed again
    // with the same claims; within a minute the next tool call does nothing.
    try io.sleep(.fromMilliseconds(1100), .awake);
    try t.expectEqualStrings("", (try f.agentsInput("a", &.{ "hook", "post-tool-use", "--refresh-after", "0" }, try f.hookInput("AAAA1111-2222", "a", "Bash", "x"))).stdout);
    const second = try f.out("remote.git", &.{ "git", "rev-parse", ref });
    try t.expect(!std.mem.eql(u8, first, second));
    try expectContains((try f.agents("b", &.{ "list", "--fetch" })).stdout, "  src/x.zig");
    try io.sleep(.fromMilliseconds(1100), .awake);
    _ = try f.agentsInput("a", &.{ "hook", "post-tool-use", "--refresh-after", "0" }, try f.hookInput("AAAA1111-2222", "a", "Bash", "x"));
    try t.expectEqualStrings(second, try f.out("remote.git", &.{ "git", "rev-parse", ref }));

    // An idle agent is not refreshed.
    _ = try f.agentsInput("a", &.{ "hook", "session-end" }, try f.hookInput("AAAA1111-2222", "a", null, null));
    const idle = try f.out("remote.git", &.{ "git", "rev-parse", ref });
    try io.sleep(.fromMilliseconds(1100), .awake);
    _ = try f.agentsInput("a", &.{ "hook", "user-prompt-submit", "--refresh-after", "0" }, try f.hookInput("AAAA1111-2222", "a", null, null));
    try t.expectEqualStrings(idle, try f.out("remote.git", &.{ "git", "rev-parse", ref }));
}

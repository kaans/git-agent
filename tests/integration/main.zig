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
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{"--help"})).code);
    try t.expectEqualStrings("git-agents version " ++ build_options.version ++ "\n", (try f.agents("a", &.{"version"})).stdout);

    // $GIT_AGENTS_ID is the default for --agent.
    try f.env.put("GIT_AGENTS_ID", "envbot");
    try t.expectEqual(@as(u8, 0), (try f.agents("a", &.{ "status", "--state", "working" })).code);
    try expectContains((try f.agents("a", &.{"list"})).stdout, "envbot  working");
}

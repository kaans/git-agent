//! Thin wrapper around git plumbing commands, run as child processes:
//! hash-object, mktree, commit-tree, update-ref, for-each-ref, cat-file,
//! fetch, push. Never touches the working tree or index.
//!
//! Storage layout: `refs/agents/<agent-id>` points to a parentless commit
//! whose tree has a single blob named `s` holding the codec payload. Every
//! update replaces the previous commit instead of extending a history, so
//! the object store and the transfers stay small (old objects are dropped
//! by git gc).

const std = @import("std");
const Io = std.Io;
const refs = @import("refs.zig");

pub const Error = error{GitFailed};

/// Name of the payload blob inside the status commit's tree.
pub const payload_entry = "s";

/// How many refs are resolved per `cat-file --batch` process. The request
/// is written to the child's stdin before its output is read, so it must
/// fit into a pipe buffer (128 * 80 bytes is well below the 16 KiB minimum).
const batch_size = 128;

pub const RawStatus = struct {
    agent_id: []const u8,
    payload: []const u8,
};

pub const Git = struct {
    /// Results are never freed individually; pass an arena.
    arena: std.mem.Allocator,
    io: Io,
    /// Repository to operate on (passed as `git -C <dir>`); null = cwd.
    repo_dir: ?[]const u8 = null,
    /// Environment for the git child processes; null = inherit.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Trimmed stderr of the last failed git command, for error messages.
    last_error: []const u8 = "",

    /// Runs `git <args>` and returns its stdout. If `stdin` is given it is
    /// written to the child before any output is read, which is safe for
    /// commands that consume all input first (hash-object, mktree) and for
    /// inputs smaller than a pipe buffer.
    pub fn run(g: *Git, args: []const []const u8, stdin: ?[]const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(g.arena, "git");
        if (g.repo_dir) |dir| try argv.appendSlice(g.arena, &.{ "-C", dir });
        try argv.appendSlice(g.arena, args);

        var child = try std.process.spawn(g.io, .{
            .argv = argv.items,
            .environ_map = g.environ_map,
            .stdin = if (stdin != null) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        defer child.kill(g.io);

        if (stdin) |bytes| {
            // A write error means git exited early; its stderr says why.
            child.stdin.?.writeStreamingAll(g.io, bytes) catch {};
            child.stdin.?.close(g.io);
            child.stdin = null;
        }

        var mr_buffer: Io.File.MultiReader.Buffer(2) = undefined;
        var mr: Io.File.MultiReader = undefined;
        mr.init(g.arena, g.io, mr_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer mr.deinit();
        while (mr.fill(64, .none)) |_| {} else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        try mr.checkAnyError();

        const term = try child.wait(g.io);
        const stdout = try mr.toOwnedSlice(0);
        const stderr = try mr.toOwnedSlice(1);
        if (!term.success()) {
            g.last_error = std.mem.trim(u8, stderr, " \t\r\n");
            return error.GitFailed;
        }
        return stdout;
    }

    fn runTrimmed(g: *Git, args: []const []const u8, stdin: ?[]const u8) ![]const u8 {
        return std.mem.trim(u8, try g.run(args, stdin), " \t\r\n");
    }

    /// Writes `data` as a blob and returns its object id.
    pub fn hashObject(g: *Git, data: []const u8) ![]const u8 {
        return g.runTrimmed(&.{ "hash-object", "-w", "--stdin" }, data);
    }

    /// Writes a tree with a single blob entry and returns its object id.
    pub fn mkTree(g: *Git, name: []const u8, blob_oid: []const u8) ![]const u8 {
        const entry = try std.fmt.allocPrint(g.arena, "100644 blob {s}\t{s}\n", .{ blob_oid, name });
        return g.runTrimmed(&.{"mktree"}, entry);
    }

    /// Writes a parentless commit with an empty message. The agent id is
    /// used as identity so that no user.name/user.email setup is required.
    pub fn commitTree(g: *Git, tree_oid: []const u8, agent_id: []const u8) ![]const u8 {
        const name = try std.fmt.allocPrint(g.arena, "user.name={s}", .{agent_id});
        const email = try std.fmt.allocPrint(g.arena, "user.email={s}@git-agents", .{agent_id});
        return g.runTrimmed(&.{ "-c", name, "-c", email, "commit-tree", "--no-gpg-sign", tree_oid, "-m", "" }, null);
    }

    pub fn updateRef(g: *Git, ref: []const u8, oid: []const u8) !void {
        _ = try g.run(&.{ "update-ref", ref, oid }, null);
    }

    /// Stores `payload` as the new status of `agent_id` (local ref only).
    pub fn writeStatus(g: *Git, agent_id: []const u8, payload: []const u8) !void {
        const blob = try g.hashObject(payload);
        const tree = try g.mkTree(payload_entry, blob);
        const commit = try g.commitTree(tree, agent_id);
        try g.updateRef(try refs.refName(g.arena, agent_id), commit);
    }

    /// One "<refname> <oid>" line per agent ref, sorted by ref name. Two
    /// snapshots are equal iff no agent status changed in between.
    pub fn snapshot(g: *Git) ![]const u8 {
        return g.run(&.{ "for-each-ref", "--format=%(refname) %(objectname)", refs.namespace }, null);
    }

    /// Reads the latest payload of every valid agent ref, sorted by agent id.
    pub fn readStatuses(g: *Git) ![]RawStatus {
        var ids: std.ArrayList([]const u8) = .empty;
        var oids: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, try g.snapshot(), '\n');
        while (lines.next()) |line| {
            const sep = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
            const id = refs.agentIdFromRef(line[0..sep]) orelse continue;
            try ids.append(g.arena, id);
            try oids.append(g.arena, line[sep + 1 ..]);
        }

        var result: std.ArrayList(RawStatus) = .empty;
        var start: usize = 0;
        while (start < ids.items.len) : (start += batch_size) {
            const end = @min(ids.items.len, start + batch_size);
            var request: std.ArrayList(u8) = .empty;
            for (oids.items[start..end]) |oid| {
                try request.print(g.arena, "{s}:{s}\n", .{ oid, payload_entry });
            }
            var out: []const u8 = try g.run(&.{ "cat-file", "--batch" }, request.items);
            for (ids.items[start..end]) |id| {
                const payload = (try nextBatchObject(&out)) orelse continue;
                try result.append(g.arena, .{ .agent_id = id, .payload = payload });
            }
        }
        return result.toOwnedSlice(g.arena);
    }

    /// Fetches only refs/agents/* from `remote`. Branches, tags, FETCH_HEAD
    /// and the working tree are left alone. If `own_agent` is given, that
    /// agent's ref is excluded so a local, not yet pushed status survives.
    pub fn fetchAgents(g: *Git, remote: []const u8, own_agent: ?[]const u8) !void {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(g.arena, &.{
            "fetch",      "--quiet",               "--no-tags",
            "--no-prune", "--no-write-fetch-head", "--no-recurse-submodules",
            remote,       refs.fetch_refspec,
        });
        if (own_agent) |id| {
            try args.append(g.arena, try std.mem.concat(g.arena, u8, &.{ "^", refs.namespace, id }));
        }
        _ = try g.run(args.items, null);
    }

    /// Pushes only refs/agents/<agent-id> to the ref of the same name on
    /// `remote`. Forced, because each status commit replaces the last one.
    pub fn pushAgent(g: *Git, remote: []const u8, agent_id: []const u8) !void {
        const ref = try refs.refName(g.arena, agent_id);
        const refspec = try std.mem.concat(g.arena, u8, &.{ "+", ref, ":", ref });
        _ = try g.run(&.{ "push", "--quiet", "--no-verify", "--no-follow-tags", remote, refspec }, null);
    }
};

/// Consumes one `cat-file --batch` response from `out`. Returns the blob
/// content, or null if the object is missing or not a blob.
fn nextBatchObject(out: *[]const u8) !?[]const u8 {
    const nl = std.mem.indexOfScalar(u8, out.*, '\n') orelse return error.GitFailed;
    const header = out.*[0..nl];
    out.* = out.*[nl + 1 ..];
    if (std.mem.endsWith(u8, header, " missing")) return null;

    var parts = std.mem.splitScalar(u8, header, ' ');
    _ = parts.next();
    const kind = parts.next() orelse return error.GitFailed;
    const size = std.fmt.parseInt(usize, parts.next() orelse return error.GitFailed, 10) catch
        return error.GitFailed;
    if (out.len < size + 1) return error.GitFailed;
    const data = out.*[0..size];
    out.* = out.*[size + 1 ..];
    return if (std.mem.eql(u8, kind, "blob")) data else null;
}

test nextBatchObject {
    const t = std.testing;
    var out: []const u8 = "abc blob 5\nhe\nlo\nabc:s missing\ndef tree 2\nxx\nabc blob 0\n\n";
    try t.expectEqualStrings("he\nlo", (try nextBatchObject(&out)).?);
    try t.expect((try nextBatchObject(&out)) == null);
    try t.expect((try nextBatchObject(&out)) == null);
    try t.expectEqualStrings("", (try nextBatchObject(&out)).?);
    try t.expectEqual(@as(usize, 0), out.len);
    try t.expectError(error.GitFailed, nextBatchObject(&out));
}

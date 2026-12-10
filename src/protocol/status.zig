//! Wire-format independent data model of an agent status update.

const std = @import("std");

pub const State = enum { working, idle, blocked };

/// A status older than this is considered stale unless overridden
/// with `--stale-after`.
pub const default_stale_after_s: i64 = 30 * 60;

pub const AgentStatus = struct {
    agent_id: []const u8,
    state: State,
    /// Unix seconds when the status was written.
    timestamp: i64,
    plan_id: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    msg: ?[]const u8 = null,

    pub fn ageSeconds(s: AgentStatus, now: i64) i64 {
        return @max(0, now - s.timestamp);
    }

    pub fn isStale(s: AgentStatus, now: i64, stale_after_s: i64) bool {
        return now - s.timestamp > stale_after_s;
    }

    /// Active = claims work (working or blocked) and the claim is fresh.
    pub fn isActive(s: AgentStatus, now: i64, stale_after_s: i64) bool {
        return s.state != .idle and !s.isStale(now, stale_after_s);
    }
};

/// Strips leading "./" and trailing "/". The repository root (".", "./", "")
/// becomes the empty string.
pub fn normalizePath(path: []const u8) []const u8 {
    var p = path;
    while (std.mem.startsWith(u8, p, "./")) p = p[2..];
    while (p.len > 0 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    if (std.mem.eql(u8, p, ".")) return "";
    return p;
}

/// Two repo-relative paths overlap if they are equal or one is a directory
/// prefix of the other. The repository root overlaps everything.
pub fn pathsOverlap(a_raw: []const u8, b_raw: []const u8) bool {
    const a = normalizePath(a_raw);
    const b = normalizePath(b_raw);
    const short, const long = if (a.len <= b.len) .{ a, b } else .{ b, a };
    if (short.len == 0) return true;
    if (!std.mem.startsWith(u8, long, short)) return false;
    return long.len == short.len or long[short.len] == '/';
}

test pathsOverlap {
    const t = std.testing;
    try t.expect(pathsOverlap("src/a.zig", "src/a.zig"));
    try t.expect(pathsOverlap("src", "src/a.zig"));
    try t.expect(pathsOverlap("src/lib/x.zig", "./src/lib/"));
    try t.expect(pathsOverlap(".", "anything"));
    try t.expect(!pathsOverlap("src", "src2/a.zig"));
    try t.expect(!pathsOverlap("src/a.zig", "src/b.zig"));
    try t.expect(!pathsOverlap("docs/", "src/"));
}

test "staleness and activity" {
    const t = std.testing;
    const s: AgentStatus = .{ .agent_id = "a", .state = .working, .timestamp = 1000 };
    try t.expect(s.isActive(1100, 600));
    try t.expect(!s.isActive(1601, 600));
    const idle: AgentStatus = .{ .agent_id = "a", .state = .idle, .timestamp = 1000 };
    try t.expect(!idle.isActive(1001, 600));
}

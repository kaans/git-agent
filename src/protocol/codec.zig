//! Serialization boundary for AgentStatus payloads.
//!
//! All code outside this module goes through encode()/decode() only, so the
//! wire format can be swapped (e.g. for Protobuf or a compact binary format)
//! without touching the rest of the tool. Payloads are stored as git blobs,
//! so the format may be binary.
//!
//! MVP format (version 1): one version byte, then one record per line. The
//! first byte of a line is the key, the rest is the value:
//!
//!   a<agent-id>   s<w|i|b>   t<unix seconds>   p<plan-id>   f<path>   m<msg>
//!
//! `f` may repeat; `p`, `f` and `m` are optional. In values, backslash and
//! newline are escaped as `\\` and `\n`. Unknown keys are ignored, so fields
//! can be added without a version bump.

const std = @import("std");
const status_mod = @import("status.zig");
const AgentStatus = status_mod.AgentStatus;
const State = status_mod.State;

/// Version byte written at the start of every payload, so readers can
/// detect and reject (or migrate) unknown formats.
pub const format_version: u8 = 1;

pub const Error = error{ InvalidPayload, UnsupportedVersion } || std.mem.Allocator.Error;

pub fn encode(allocator: std.mem.Allocator, status: AgentStatus) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.append(allocator, format_version);
    try putField(allocator, &out, 'a', status.agent_id);
    try putField(allocator, &out, 's', &.{stateChar(status.state)});
    var num_buf: [24]u8 = undefined;
    const num = std.fmt.bufPrint(&num_buf, "{d}", .{status.timestamp}) catch unreachable;
    try putField(allocator, &out, 't', num);
    if (status.plan_id) |p| try putField(allocator, &out, 'p', p);
    for (status.files) |f| try putField(allocator, &out, 'f', f);
    if (status.msg) |m| try putField(allocator, &out, 'm', m);

    return out.toOwnedSlice(allocator);
}

/// All strings in the result are owned by `allocator` (use an arena).
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!AgentStatus {
    if (bytes.len == 0) return error.InvalidPayload;
    if (bytes[0] != format_version) return error.UnsupportedVersion;

    var agent_id: ?[]const u8 = null;
    var state: ?State = null;
    var timestamp: ?i64 = null;
    var plan_id: ?[]const u8 = null;
    var msg: ?[]const u8 = null;
    var files: std.ArrayList([]const u8) = .empty;

    var lines = std.mem.splitScalar(u8, bytes[1..], '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const value = line[1..];
        switch (line[0]) {
            'a' => agent_id = try unescape(allocator, value),
            's' => state = if (value.len == 1) stateFromChar(value[0]) else null,
            't' => timestamp = std.fmt.parseInt(i64, value, 10) catch return error.InvalidPayload,
            'p' => plan_id = try unescape(allocator, value),
            'f' => try files.append(allocator, try unescape(allocator, value)),
            'm' => msg = try unescape(allocator, value),
            else => {},
        }
    }

    return .{
        .agent_id = agent_id orelse return error.InvalidPayload,
        .state = state orelse return error.InvalidPayload,
        .timestamp = timestamp orelse return error.InvalidPayload,
        .plan_id = plan_id,
        .files = try files.toOwnedSlice(allocator),
        .msg = msg,
    };
}

fn stateChar(s: State) u8 {
    return switch (s) {
        .working => 'w',
        .idle => 'i',
        .blocked => 'b',
    };
}

fn stateFromChar(c: u8) ?State {
    return switch (c) {
        'w' => .working,
        'i' => .idle,
        'b' => .blocked,
        else => null,
    };
}

fn putField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), key: u8, value: []const u8) !void {
    try out.append(allocator, key);
    for (value) |c| switch (c) {
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        else => try out.append(allocator, c),
    };
    try out.append(allocator, '\n');
}

fn unescape(allocator: std.mem.Allocator, value: []const u8) Error![]const u8 {
    const out = try allocator.alloc(u8, value.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        var c = value[i];
        if (c == '\\') {
            i += 1;
            if (i == value.len) return error.InvalidPayload;
            c = switch (value[i]) {
                '\\' => '\\',
                'n' => '\n',
                else => return error.InvalidPayload,
            };
        }
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

test "roundtrip with all fields" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const in: AgentStatus = .{
        .agent_id = "alice-1",
        .state = .blocked,
        .timestamp = 1_765_000_000,
        .plan_id = "PLAN-42",
        .files = &.{ "src/main.zig", "src/cli/", "odd\\name\nfile" },
        .msg = "line one\nline two \\ done",
    };
    const bytes = try encode(arena, in);
    try t.expectEqual(format_version, bytes[0]);
    const out = try decode(arena, bytes);
    try t.expectEqualStrings(in.agent_id, out.agent_id);
    try t.expectEqual(in.state, out.state);
    try t.expectEqual(in.timestamp, out.timestamp);
    try t.expectEqualStrings(in.plan_id.?, out.plan_id.?);
    try t.expectEqual(in.files.len, out.files.len);
    for (in.files, out.files) |a, b| try t.expectEqualStrings(a, b);
    try t.expectEqualStrings(in.msg.?, out.msg.?);
}

test "roundtrip with required fields only is compact" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try encode(arena, .{ .agent_id = "bob", .state = .idle, .timestamp = 7 });
    try t.expectEqualStrings("\x01abob\nsi\nt7\n", bytes);
    const out = try decode(arena, bytes);
    try t.expect(out.plan_id == null and out.msg == null and out.files.len == 0);
}

test "rejects bad payloads" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try t.expectError(error.InvalidPayload, decode(arena, ""));
    try t.expectError(error.UnsupportedVersion, decode(arena, "\x02abob\nsi\nt7\n"));
    try t.expectError(error.InvalidPayload, decode(arena, "\x01abob\nt7\n"));
    try t.expectError(error.InvalidPayload, decode(arena, "\x01abob\nsx\nt7\n"));
    try t.expectError(error.InvalidPayload, decode(arena, "\x01abob\nsi\ntseven\n"));
    try t.expectError(error.InvalidPayload, decode(arena, "\x01abob\nsi\nt7\nmbad\\x\n"));
}

test "ignores unknown keys" {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const out = try decode(arena_state.allocator(), "\x01abob\nsw\nt7\nzfuture\n");
    try t.expectEqual(State.working, out.state);
}

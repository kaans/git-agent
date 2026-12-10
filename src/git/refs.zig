//! Ref naming for agent status refs. Each agent owns exactly one ref,
//! so concurrent pushes from different agents never conflict.

const std = @import("std");

pub const namespace = "refs/agents/";

/// Refspec used by fetch: only agent refs, never branches or tags. Forced,
/// because every status is a parentless commit that replaces the previous one.
pub const fetch_refspec = "+refs/agents/*:refs/agents/*";

pub const max_agent_id_len = 64;

/// An agent id is a single ref path component: 1..64 chars of [A-Za-z0-9._-],
/// not starting with '.' or '-', not ending with '.' or ".lock", without "..".
pub fn validateAgentId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_agent_id_len) return false;
    if (id[0] == '.' or id[0] == '-' or id[id.len - 1] == '.') return false;
    if (std.mem.endsWith(u8, id, ".lock")) return false;
    if (std.mem.indexOf(u8, id, "..") != null) return false;
    for (id) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

pub fn refName(allocator: std.mem.Allocator, agent_id: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ namespace, agent_id });
}

/// Returns the agent id of a `refs/agents/<id>` ref name, or null if the
/// ref is not a valid agent ref.
pub fn agentIdFromRef(ref: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, ref, namespace)) return null;
    const id = ref[namespace.len..];
    return if (validateAgentId(id)) id else null;
}

test validateAgentId {
    const t = std.testing;
    try t.expect(validateAgentId("alice"));
    try t.expect(validateAgentId("claude-7.dev_box"));
    try t.expect(!validateAgentId(""));
    try t.expect(!validateAgentId("a/b"));
    try t.expect(!validateAgentId("a b"));
    try t.expect(!validateAgentId(".hidden"));
    try t.expect(!validateAgentId("-flag"));
    try t.expect(!validateAgentId("a..b"));
    try t.expect(!validateAgentId("a.lock"));
    const too_long: [max_agent_id_len + 1]u8 = @splat('a');
    try t.expect(!validateAgentId(&too_long));
}

test agentIdFromRef {
    const t = std.testing;
    try t.expectEqualStrings("bob", agentIdFromRef("refs/agents/bob").?);
    try t.expect(agentIdFromRef("refs/heads/main") == null);
    try t.expect(agentIdFromRef("refs/agents/team/bob") == null);
}

//! Wire-format independent data model of an agent status update.

pub const State = enum { working, idle, blocked };

pub const AgentStatus = struct {
    agent_id: []const u8,
    state: State,
    /// Unix seconds when the status was written.
    timestamp: i64,
    plan_id: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    msg: ?[]const u8 = null,
};

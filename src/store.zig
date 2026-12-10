//! Reads the agent statuses of a repository: git plumbing plus codec.

const std = @import("std");
const Git = @import("git/plumbing.zig").Git;
const codec = @import("protocol/codec.zig");
const AgentStatus = @import("protocol/status.zig").AgentStatus;

/// Latest status of every agent ref, sorted by agent id, allocated from the
/// arena of `git`. Payloads that cannot be decoded (e.g. written by a newer
/// version) are skipped; unless `quiet`, with a warning on stderr.
pub fn loadStatuses(git: *Git, quiet: bool) ![]AgentStatus {
    const raw = try git.readStatuses();
    var list: std.ArrayList(AgentStatus) = try .initCapacity(git.arena, raw.len);
    for (raw) |r| {
        var s = codec.decode(git.arena, r.payload) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                if (!quiet) std.debug.print("git-agents: warning: skipping {s}: {t}\n", .{ r.agent_id, err });
                continue;
            },
        };
        // The ref name is authoritative: only its owner pushes to it.
        s.agent_id = r.agent_id;
        list.appendAssumeCapacity(s);
    }
    return list.items;
}

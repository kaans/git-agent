//! `git agents status`: write a status commit to refs/agents/<agent-id>, optionally push it.

const std = @import("std");
const args = @import("../args.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, opts: args.StatusArgs) !u8 {
    _ = allocator;
    _ = io;
    _ = opts;
    return error.NotImplemented; // TODO
}

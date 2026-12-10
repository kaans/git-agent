//! `git agents watch`: live monitor that fetches refs/agents/* with backoff.

const std = @import("std");
const args = @import("../args.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, opts: args.WatchArgs) !u8 {
    _ = allocator;
    _ = io;
    _ = opts;
    return error.NotImplemented; // TODO
}

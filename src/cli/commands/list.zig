//! `git agents list`: show the latest status of every refs/agents/* ref.

const std = @import("std");
const args = @import("../args.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, opts: args.ListArgs) !u8 {
    _ = allocator;
    _ = io;
    _ = opts;
    return error.NotImplemented; // TODO
}

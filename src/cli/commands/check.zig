//! `git agents check`: exit non-zero if other active agents touch the given paths.

const std = @import("std");
const args = @import("../args.zig");

pub fn run(allocator: std.mem.Allocator, io: std.Io, opts: args.CheckArgs) !u8 {
    _ = allocator;
    _ = io;
    _ = opts;
    return error.NotImplemented; // TODO
}

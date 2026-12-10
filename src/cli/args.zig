//! Command-line parser for the git-agents subcommands.

const std = @import("std");
const State = @import("../protocol/status.zig").State;

pub const Command = union(enum) {
    status: StatusArgs,
    list: ListArgs,
    check: CheckArgs,
    watch: WatchArgs,
    help,
};

pub const StatusArgs = struct {
    agent: []const u8,
    state: State,
    plan: ?[]const u8 = null,
    files: []const []const u8 = &.{},
    msg: ?[]const u8 = null,
    push: bool = false,
};

pub const ListArgs = struct {
    active_only: bool = false,
};

pub const CheckArgs = struct {
    files: []const []const u8,
};

pub const WatchArgs = struct {
    interval_s: u32 = 10,
};

pub const ParseError = error{ UnknownCommand, UnknownOption, MissingValue, MissingRequired, InvalidValue, NotImplemented };

/// Parses argv (without the program name) into a Command.
pub fn parse(allocator: std.mem.Allocator, argv: []const []const u8) ParseError!Command {
    _ = allocator;
    _ = argv;
    return error.NotImplemented; // TODO
}

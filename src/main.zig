//! Entry point of the `git-agents` binary (invoked by git as `git agents`).

const std = @import("std");
const git_agents = @import("git_agents");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const code = git_agents.cli.run(arena, init.io, args[1..]);
    std.process.exit(code);
}

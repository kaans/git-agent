//! Entry point of the `git-agents` binary (invoked by git as `git agents`).

const std = @import("std");
const git_agents = @import("git_agents");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // The tool runs unattended (agents, watch loop): let git fail instead of
    // waiting for a username/password prompt, unless the user says otherwise.
    if (!init.environ_map.contains("GIT_TERMINAL_PROMPT")) {
        try init.environ_map.put("GIT_TERMINAL_PROMPT", "0");
    }

    const code = git_agents.cli.run(arena, init.io, init.environ_map, args[1..]);
    std.process.exit(code);
}

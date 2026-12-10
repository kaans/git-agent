//! Library root of git-agents. Everything but the process entry point
//! lives behind this module so it can be unit tested.

pub const cli = @import("cli/cli.zig");
pub const git = struct {
    pub const plumbing = @import("git/plumbing.zig");
    pub const refs = @import("git/refs.zig");
};
pub const protocol = struct {
    pub const status = @import("protocol/status.zig");
    pub const codec = @import("protocol/codec.zig");
};
pub const store = @import("store.zig");
pub const sync = struct {
    pub const backoff = @import("sync/backoff.zig");
};

test {
    // Tests are only collected from files that are referenced from here.
    _ = @import("cli/args.zig");
    _ = @import("cli/cli.zig");
    _ = @import("cli/common.zig");
    _ = @import("cli/commands/status.zig");
    _ = @import("cli/commands/list.zig");
    _ = @import("cli/commands/check.zig");
    _ = @import("cli/commands/watch.zig");
    _ = @import("cli/commands/hook.zig");
    _ = @import("cli/commands/mcp.zig");
    _ = @import("git/plumbing.zig");
    _ = @import("git/refs.zig");
    _ = @import("protocol/status.zig");
    _ = @import("protocol/codec.zig");
    _ = @import("store.zig");
    _ = @import("sync/backoff.zig");
}

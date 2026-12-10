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
pub const sync = struct {
    pub const backoff = @import("sync/backoff.zig");
};

test {
    @import("std").testing.refAllDecls(@This());
}

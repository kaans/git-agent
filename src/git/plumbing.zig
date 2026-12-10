//! Thin wrapper around git plumbing commands, run as child processes:
//! hash-object, mktree, commit-tree, update-ref, for-each-ref, cat-file,
//! fetch, push. Never touches the working tree or index.

const std = @import("std");

pub const Error = error{ GitFailed, NotImplemented };

pub const Git = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Repository to operate on (passed as `git -C <dir>`); null = cwd.
    repo_dir: ?[]const u8 = null,

    // TODO: hashObject, mkTree, commitTree, updateRef, forEachRef,
    //       catFile, fetchAgents, pushAgent
};

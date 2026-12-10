//! Integration tests: a local bare repository acts as the remote and two
//! simulated agents push status updates in parallel and query each other.
//! The binary under test is `build_options.git_agents_bin`.

const std = @import("std");
const build_options = @import("build_options");

test "two agents share status via bare remote" {
    _ = build_options.git_agents_bin;
    return error.SkipZigTest; // TODO
}

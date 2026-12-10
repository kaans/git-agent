//! Serialization boundary for AgentStatus payloads.
//!
//! All code outside this module goes through encode()/decode() only, so the
//! wire format can be swapped (e.g. for Protobuf or a compact binary format)
//! without touching the rest of the tool. The MVP will use a minimal
//! key-value format.

const std = @import("std");
const AgentStatus = @import("status.zig").AgentStatus;

/// Version byte written at the start of every payload, so readers can
/// detect and reject (or migrate) unknown formats.
pub const format_version: u8 = 1;

pub const Error = error{ InvalidPayload, UnsupportedVersion, NotImplemented } || std.mem.Allocator.Error;

pub fn encode(allocator: std.mem.Allocator, status: AgentStatus) Error![]u8 {
    _ = allocator;
    _ = status;
    return error.NotImplemented; // TODO
}

pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!AgentStatus {
    _ = allocator;
    _ = bytes;
    return error.NotImplemented; // TODO
}

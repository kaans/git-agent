//! Polling interval with backoff for `watch`, so fetching does not trip
//! rate limits or abuse protection on forges like GitHub or Codeberg.
//! The interval grows on errors and while nothing changes, and resets
//! when new agent updates arrive.

const std = @import("std");

pub const Backoff = struct {
    base_s: u32,
    /// Upper bound after repeated errors.
    max_s: u32,
    /// Upper bound while fetches succeed but nothing changes.
    quiet_max_s: u32,
    current_s: u32,

    pub fn init(base_s: u32) Backoff {
        const base = @max(1, base_s);
        const max = @max(300, base);
        return .{
            .base_s = base,
            .max_s = max,
            .quiet_max_s = @min(max, base *| 6),
            .current_s = base,
        };
    }

    /// New agent updates arrived: poll at the base interval again.
    pub fn onChange(b: *Backoff) void {
        b.current_s = b.base_s;
    }

    /// Fetch succeeded without changes: grow by 1.5x up to quiet_max_s.
    pub fn onUnchanged(b: *Backoff) void {
        if (b.current_s >= b.quiet_max_s) return;
        b.current_s = @min(b.quiet_max_s, b.current_s +| (b.current_s + 1) / 2);
    }

    /// Fetch failed (network, rate limit, auth): double up to max_s.
    pub fn onError(b: *Backoff) void {
        b.current_s = @min(b.max_s, b.current_s *| 2);
    }

    /// Delay before the next fetch in milliseconds, with +/-10% jitter
    /// derived from `random` so that many agents do not poll in lockstep.
    pub fn nextDelayMs(b: Backoff, random: u32) u64 {
        const ms = @as(u64, b.current_s) * 1000;
        const span = ms / 5;
        return ms - span / 2 + random % (span + 1);
    }
};

test "grows while quiet, resets on change" {
    const t = std.testing;
    var b: Backoff = .init(10);
    b.onUnchanged();
    try t.expectEqual(@as(u32, 15), b.current_s);
    for (0..20) |_| b.onUnchanged();
    try t.expectEqual(@as(u32, 60), b.current_s);
    b.onChange();
    try t.expectEqual(@as(u32, 10), b.current_s);
}

test "doubles on error up to max, quiet polls do not shrink it" {
    const t = std.testing;
    var b: Backoff = .init(10);
    b.onError();
    try t.expectEqual(@as(u32, 20), b.current_s);
    for (0..20) |_| b.onError();
    try t.expectEqual(@as(u32, 300), b.current_s);
    b.onUnchanged();
    try t.expectEqual(@as(u32, 300), b.current_s);
}

test "jitter stays within 10 percent" {
    const t = std.testing;
    const b: Backoff = .init(10);
    for ([_]u32{ 0, 1, 999, 12345, std.math.maxInt(u32) }) |r| {
        const d = b.nextDelayMs(r);
        try t.expect(d >= 9000 and d <= 11000);
    }
    var one: Backoff = .init(0);
    one.onUnchanged();
    try t.expectEqual(@as(u32, 2), one.current_s);
}

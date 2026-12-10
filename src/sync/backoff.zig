//! Polling interval with backoff for `watch`, so fetching does not trip
//! rate limits or abuse protection on forges like GitHub or Codeberg.
//! The interval grows on errors and while nothing changes, and resets
//! when new agent updates arrive.

pub const Backoff = struct {
    base_s: u32,
    max_s: u32 = 300,
    current_s: u32,

    pub fn init(base_s: u32) Backoff {
        return .{ .base_s = base_s, .current_s = base_s };
    }

    // TODO: onChange(), onUnchanged(), onError(), nextDelay() with jitter
};

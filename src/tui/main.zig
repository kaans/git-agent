//! `git agents tui`: the current state of all agents in a terminal UI. A
//! table of the agents with the details of the selected one, and the
//! claimed files with their conflicts; usable with the mouse.
//!
//! A worker thread fetches refs/agents/* with the same backoff as `watch`
//! and reads the statuses; the UI thread only draws and handles input.

const std = @import("std");
const Io = std.Io;
const vaxis = @import("vaxis");
const git_agents = @import("git_agents");

const State = @import("State.zig");
const view = @import("view.zig");

const Env = git_agents.cli.Env;
const TuiArgs = git_agents.cli.args.TuiArgs;
const Git = git_agents.git.plumbing.Git;
const Backoff = git_agents.sync.backoff.Backoff;
const AgentStatus = git_agents.protocol.status.AgentStatus;

const Event = union(enum) {
    key_press: vaxis.Key,
    mouse: vaxis.Mouse,
    winsize: vaxis.Winsize,
    focus_in,
    /// The worker starts a fetch.
    fetching,
    /// The worker fetched or saw the statuses change. Owned by the receiver.
    update: *Update,
    /// Every second: ages and countdowns move on.
    tick,
};

const Loop = vaxis.Loop(Event);

/// What the worker found, with the memory it lives in.
const Update = struct {
    arena: std.heap.ArenaAllocator,
    /// Null: unchanged since the last update.
    statuses: ?[]const AgentStatus = null,
    /// A fetch was tried; `fetch_error` says whether it failed.
    fetched: bool = false,
    fetch_error: ?[]const u8 = null,
    /// Unix seconds.
    at: i64 = 0,
    next_fetch_at: ?i64 = null,

    fn destroy(u: *Update, gpa: std.mem.Allocator) void {
        u.arena.deinit();
        gpa.destroy(u);
    }
};

fn unixNow(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toSeconds();
}

/// Fetches with backoff and reads the statuses, off the UI thread. Local
/// changes (an agent in this clone writing its status) are noticed too.
const Worker = struct {
    gpa: std.mem.Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    loop: *Loop,
    opts: TuiArgs,
    stop: std.atomic.Value(bool) = .init(false),
    /// Set by the UI: fetch now.
    refresh: std.atomic.Value(bool) = .init(false),

    /// How often the local refs are looked at between fetches.
    const poll_ms = 2000;
    const slice_ms = 100;

    fn run(w: *Worker) void {
        var backoff: Backoff = .init(w.opts.interval_s);
        var last_snapshot: ?[]u8 = null;
        defer if (last_snapshot) |s| w.gpa.free(s);
        var fetch_in_ms: i64 = 0;

        while (!w.stop.load(.acquire)) {
            const due = w.refresh.swap(false, .acq_rel) or fetch_in_ms <= 0;
            if (w.cycle(due, &backoff, &last_snapshot)) |delay_ms| {
                if (delay_ms) |d| fetch_in_ms = d;
            } else |_| {
                // Out of memory or git missing: try again later.
                if (due) fetch_in_ms = @as(i64, backoff.max_s) * 1000;
            }

            var slept: i64 = 0;
            while (slept < poll_ms and !w.stop.load(.acquire) and !w.refresh.load(.acquire)) {
                w.io.sleep(.fromMilliseconds(slice_ms), .awake) catch return;
                slept += slice_ms;
            }
            fetch_in_ms -= slept;
        }
    }

    /// One look at the repository, after a fetch if one is `due`. Returns
    /// the delay until the next fetch if it fetched.
    fn cycle(w: *Worker, due: bool, backoff: *Backoff, last_snapshot: *?[]u8) !?i64 {
        const update = try w.gpa.create(Update);
        update.* = .{ .arena = .init(w.gpa) };
        errdefer update.destroy(w.gpa);
        const arena = update.arena.allocator();
        var git: Git = .{ .arena = arena, .io = w.io, .environ_map = w.environ_map };

        if (due) {
            w.post(.fetching);
            update.fetched = true;
            git.fetchAgents(w.opts.remote, w.opts.agent) catch |err| {
                update.fetch_error = if (err == error.GitFailed) git.last_error else @errorName(err);
            };
        }

        const snapshot = try git.snapshot();
        const changed = if (last_snapshot.*) |last| !std.mem.eql(u8, last, snapshot) else true;
        if (changed) {
            update.statuses = try git_agents.store.loadStatuses(&git, true);
            const copy = try w.gpa.dupe(u8, snapshot);
            if (last_snapshot.*) |last| w.gpa.free(last);
            last_snapshot.* = copy;
        }

        var delay_ms: ?i64 = null;
        update.at = unixNow(w.io);
        if (due) {
            if (update.fetch_error != null) {
                backoff.onError();
            } else if (changed) {
                backoff.onChange();
            } else {
                backoff.onUnchanged();
            }
            var random: [4]u8 = undefined;
            w.io.random(&random);
            delay_ms = @intCast(backoff.nextDelayMs(std.mem.readInt(u32, &random, .little)));
            update.next_fetch_at = update.at + @divTrunc(delay_ms.? + 500, 1000);
        }

        if (!due and !changed) {
            update.destroy(w.gpa);
        } else if (w.stop.load(.acquire)) {
            update.destroy(w.gpa);
        } else {
            w.loop.postEvent(.{ .update = update }) catch update.destroy(w.gpa);
        }
        return delay_ms;
    }

    fn post(w: *Worker, event: Event) void {
        if (w.stop.load(.acquire)) return;
        _ = w.loop.tryPostEvent(event) catch {};
    }
};

/// Posts `tick` every second until stopped.
const Ticker = struct {
    io: Io,
    loop: *Loop,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(tk: *Ticker) void {
        var n: u32 = 0;
        while (!tk.stop.load(.acquire)) {
            tk.io.sleep(.fromMilliseconds(250), .awake) catch return;
            n += 1;
            if (n % 4 == 0) _ = tk.loop.tryPostEvent(.tick) catch {};
        }
    }
};

/// The panic handler of a program with the TUI: the terminal back to how
/// it was, if the TUI has it, then the default handler.
pub fn panic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    vaxis.recover();
    std.debug.defaultPanic(msg, first_trace_addr);
}

/// Entry point of the `tui` subcommand; returns the exit code.
pub fn run(env: Env, opts: TuiArgs) anyerror!u8 {
    // Fail before taking over the terminal if this is no repository.
    var probe: Git = .{ .arena = env.arena, .io = env.io, .environ_map = env.environ_map };
    _ = probe.run(&.{ "rev-parse", "--git-dir" }, null) catch |err| {
        if (err != error.GitFailed) return err;
        std.debug.print("git-agents: git failed:\n{s}\n", .{probe.last_error});
        return git_agents.cli.exit_failure;
    };

    runUi(env, opts) catch |err| {
        if (err == error.NoTerminal) {
            std.debug.print("git-agents: the tui needs a terminal; use `git agents list` or `watch` instead\n", .{});
        } else {
            std.debug.print("git-agents: tui failed: {t}\n", .{err});
        }
        return git_agents.cli.exit_failure;
    };
    return 0;
}

fn actionForKey(key: vaxis.Key) ?State.Action {
    if (key.matches('c', .{ .ctrl = true }) or key.matches('q', .{})) return .quit;
    if (key.matches('j', .{}) or key.matches(vaxis.Key.down, .{})) return .{ .move = 1 };
    if (key.matches('k', .{}) or key.matches(vaxis.Key.up, .{})) return .{ .move = -1 };
    if (key.matches(vaxis.Key.page_down, .{}) or key.matches('d', .{ .ctrl = true })) return .{ .page = 1 };
    if (key.matches(vaxis.Key.page_up, .{}) or key.matches('u', .{ .ctrl = true })) return .{ .page = -1 };
    if (key.matches('g', .{}) or key.matches(vaxis.Key.home, .{})) return .home;
    if (key.matches('G', .{}) or key.matches(vaxis.Key.end, .{})) return .end;
    if (key.matches('1', .{})) return .{ .view = .agents };
    if (key.matches('2', .{})) return .{ .view = .files };
    if (key.matches(vaxis.Key.tab, .{})) return .next_view;
    if (key.matches('a', .{})) return .toggle_all;
    if (key.matches('s', .{})) return .cycle_sort;
    if (key.matches('r', .{})) return .refresh;
    if (key.matches('?', .{})) return .toggle_help;
    if (key.matches(vaxis.Key.escape, .{})) return .back;
    return null;
}

fn actionForMouse(state: *const State, mouse: vaxis.Mouse) ?State.Action {
    if (mouse.type != .press) return null;
    return switch (mouse.button) {
        .wheel_up => .{ .move = -1 },
        .wheel_down => .{ .move = 1 },
        .left => if (state.hitAt(mouse.col, mouse.row)) |target| .{ .click = target } else null,
        else => null,
    };
}

fn runUi(env: Env, opts: TuiArgs) !void {
    const io = env.io;
    const gpa = env.gpa;

    var buffer: [4096]u8 = undefined;
    var tty = vaxis.Tty.init(io, &buffer) catch return error.NoTerminal;
    defer {
        tty.deinit();
        // Given back: a panic after this leaves the terminal alone.
        vaxis.tty.global_tty = null;
    }
    const writer = tty.writer();

    var vx = try vaxis.init(io, gpa, env.environ_map, .{});
    defer vx.deinit(gpa, tty.writer());

    // The loop, the worker and the ticker live until the process exits:
    // quitting doesn't wait for a fetch that is still running, and the
    // worker may post into the loop's queue until then.
    const loop = try env.arena.create(Loop);
    loop.* = .init(io, &tty, &vx);
    try loop.installResizeHandler();
    defer loop.uninstallResizeHandler();
    try loop.start();
    defer loop.stop();

    try vx.enterAltScreen(writer);
    try writer.flush();
    try vx.queryTerminal(tty.writer(), .fromSeconds(1));
    try vx.setMouseMode(writer, true);
    try vx.setTitle(writer, "git agents");

    const worker = try env.arena.create(Worker);
    worker.* = .{ .gpa = gpa, .io = io, .environ_map = env.environ_map, .loop = loop, .opts = opts };
    const worker_thread = try std.Thread.spawn(.{}, Worker.run, .{worker});
    worker_thread.detach();
    defer worker.stop.store(true, .release);

    const ticker = try env.arena.create(Ticker);
    ticker.* = .{ .io = io, .loop = loop };
    const ticker_thread = try std.Thread.spawn(.{}, Ticker.run, .{ticker});
    ticker_thread.detach();
    defer ticker.stop.store(true, .release);

    var state: State = .{
        .sync = .{ .remote = opts.remote },
        .show_all = opts.all,
        .own_agent = opts.agent,
        .stale_after_s = opts.stale_after_s,
    };
    // The update the shown statuses live in.
    var shown: ?*Update = null;
    defer if (shown) |u| u.destroy(gpa);
    var error_buffer: [512]u8 = undefined;

    var frame: std.heap.ArenaAllocator = .init(gpa);
    defer frame.deinit();

    while (true) {
        const action: ?State.Action = switch (try loop.nextEvent()) {
            .key_press => |key| actionForKey(key),
            // The pointer moving with no button held changes nothing: no
            // frame for it.
            .mouse => |mouse| if (mouse.type == .motion) continue else actionForMouse(&state, mouse),
            .winsize => |ws| blk: {
                try vx.resize(gpa, tty.writer(), ws);
                break :blk null;
            },
            .focus_in, .tick => null,
            .fetching => blk: {
                state.sync.fetching = true;
                break :blk null;
            },
            .update => |update| blk: {
                if (update.fetched) {
                    state.sync.fetching = false;
                    state.sync.next_fetch_at = update.next_fetch_at;
                    if (update.fetch_error) |message| {
                        const n = @min(message.len, error_buffer.len);
                        @memcpy(error_buffer[0..n], message[0..n]);
                        state.sync.error_message = error_buffer[0..n];
                    } else {
                        state.sync.error_message = null;
                        state.sync.last_fetch_at = update.at;
                    }
                }
                if (update.statuses) |statuses| {
                    // The rows of the last frame point into the old ones:
                    // nothing reads them before the next `derive`.
                    state.statuses = statuses;
                    state.agents = &.{};
                    state.claims = &.{};
                    state.loaded = true;
                    if (shown) |old| old.destroy(gpa);
                    shown = update;
                } else {
                    update.destroy(gpa);
                }
                break :blk null;
            },
        };

        if (action) |a| switch (state.handle(a)) {
            .none => {},
            .quit => return,
            .refresh => {
                state.sync.fetching = true;
                worker.refresh.store(true, .release);
            },
        };

        _ = frame.reset(.retain_capacity);
        try view.draw(&state, vx.window(), frame.allocator(), unixNow(io));
        try vx.render(writer);
        try writer.flush();
    }
}

test {
    _ = State;
    _ = view;
}

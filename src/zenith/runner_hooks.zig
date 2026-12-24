const std = @import("std");
const lp = @import("lightpanda");

const Watchdog = @import("../Watchdog.zig");
const Browser = @import("../browser/Browser.zig");
const Page = @import("../browser/Page.zig");
const Runner = @import("../browser/Runner.zig");
const js = @import("../browser/js/js.zig");
const Env = @import("../browser/js/Env.zig");

const ActionWait = struct {
    pre_tag_id: u29,
    post_tag_id: u29,
    direct_timer_deadline_ms: u64,
    deadline_ms: u64,
    render_ticks_remaining: u8 = 2,
};

const SpaWait = struct {
    render_ticks_remaining: u8 = 4,
    render_only_since_ms: ?u64 = null,
};

pub const WaitMode = union(enum) {
    none,
    action: ActionWait,
    spa: SpaWait,
};

const spa_render_only_hold_ms: u64 = 300;
const max_direct_action_timer_ms: u32 = 400;

pub fn waitForAction(runner: *Runner, frame_id: u32, timeout_ms: u32, pre_tag_id: u29, post_tag_id: u29) !Runner.WaitResult {
    const start_ms = lp.datetime.milliTimestamp(.boot);
    return waitSingleCondition(runner, timeout_ms, .{
        .frame_id = frame_id,
        .until = .done,
        .zenith_wait = .{ .action = .{
            .pre_tag_id = pre_tag_id,
            .post_tag_id = post_tag_id,
            .direct_timer_deadline_ms = start_ms + @min(timeout_ms, max_direct_action_timer_ms),
            .deadline_ms = start_ms + timeout_ms,
        } },
    });
}

pub fn waitForSpaSettled(runner: *Runner, frame_id: u32, timeout_ms: u32) !Runner.WaitResult {
    return waitSingleCondition(runner, timeout_ms, .{
        .frame_id = frame_id,
        .until = .settled,
        .zenith_wait = .{ .spa = .{} },
    });
}

fn waitSingleCondition(runner: *Runner, timeout_ms: u32, condition: Runner.WaitCondition) !Runner.WaitResult {
    var conditions = [_]Runner.WaitCondition{condition};
    const result = try runner.waitResult(timeout_ms, &conditions);
    switch (conditions[0].status) {
        .err => |err| return err,
        else => {},
    }
    return result;
}

pub fn isMet(wait_mode: *WaitMode, browser: *Browser, page: *Page, network_idle: bool) ?bool {
    const frame = &page.frame;
    const no_root_navigation = frame._queued_navigation == null;
    return switch (wait_mode.*) {
        .none => null,
        .action => |*aw| blk: {
            if (!no_root_navigation or frame._load_state != .complete or !network_idle) {
                break :blk false;
            }
            break :blk switch (classifyActionTasks(browser, aw)) {
                .none => true,
                .work => false,
                .render_only => if (aw.render_ticks_remaining > 0) r_blk: {
                    aw.render_ticks_remaining -= 1;
                    break :r_blk false;
                } else true,
            };
        },
        .spa => |*sw| blk: {
            if (!no_root_navigation or frame._load_state != .complete) {
                sw.render_ticks_remaining = 4;
                sw.render_only_since_ms = null;
                break :blk false;
            }
            if (page.settle.pending == 0) {
                break :blk true;
            }
            if (!network_idle) {
                sw.render_ticks_remaining = 4;
                sw.render_only_since_ms = null;
                break :blk false;
            }
            break :blk switch (classifySpaTrackedTasks(browser)) {
                .render_only => r_blk: {
                    const now_ms: u64 = @intCast(@max(0, lp.datetime.milliTimestamp(.boot)));
                    if (sw.render_only_since_ms == null) {
                        sw.render_only_since_ms = now_ms;
                    }
                    if (sw.render_ticks_remaining > 0) {
                        sw.render_ticks_remaining -= 1;
                        break :r_blk false;
                    }
                    break :r_blk (now_ms -| sw.render_only_since_ms.?) >= spa_render_only_hold_ms;
                },
                .work => w_blk: {
                    sw.render_ticks_remaining = 4;
                    sw.render_only_since_ms = null;
                    break :w_blk false;
                },
            };
        },
    };
}

fn isActionTask(aw: *const ActionWait, tag: js.Attribution.Tag, run_at: ?u64) bool {
    if (aw.post_tag_id >= aw.pre_tag_id) {
        const direct = tag.id > aw.pre_tag_id and tag.id <= aw.post_tag_id;
        if (direct) {
            return if (run_at) |ra| ra <= aw.direct_timer_deadline_ms else true;
        }
        const continuation = tag.id > aw.post_tag_id and tag.tracked;
        if (continuation) {
            return if (run_at) |ra| ra <= aw.deadline_ms else true;
        }
        return false;
    }
    if (!tag.tracked) return false;
    return if (run_at) |ra| ra <= aw.deadline_ms else true;
}

fn isSpinningRenderTask(name: []const u8) bool {
    return std.mem.eql(u8, name, "window.requestAnimationFrame") or
        std.mem.eql(u8, name, "observers.rendering") or
        std.mem.eql(u8, name, "MessagePort.postMessage");
}

fn classifyActionTasks(browser: *Browser, aw: *const ActionWait) enum { none, render_only, work } {
    var saw_render = false;
    for (browser.env.contexts.items) |ctx| {
        const sched = &ctx.scheduler;
        if (sched.blocking == 0) continue;

        const TaskSlice = @TypeOf(sched.immediate.tasks.items);
        const slices = [_]TaskSlice{
            sched.front.tasks.items[sched.front.head..],
            sched.immediate.tasks.items[sched.immediate.head..],
        };
        for (slices) |tasks| {
            for (tasks) |task| {
                if (!task.blocks_done) continue;
                if (std.mem.eql(u8, task.name, "window.setInterval")) continue;
                if (!isActionTask(aw, task.tag, null)) continue;
                if (isSpinningRenderTask(task.name)) {
                    saw_render = true;
                } else {
                    return .work;
                }
            }
        }

        var it = sched.timed.iterator();
        while (it.next()) |task| {
            if (!task.blocks_done) continue;
            if (std.mem.eql(u8, task.name, "window.setInterval")) continue;
            const run_at = task.key >> 24;
            if (!isActionTask(aw, task.tag, run_at)) continue;
            if (isSpinningRenderTask(task.name)) {
                saw_render = true;
            } else {
                return .work;
            }
        }
    }
    return if (saw_render) .render_only else .none;
}

fn classifySpaTrackedTasks(browser: *Browser) enum { render_only, work } {
    var saw_render = false;
    for (browser.env.contexts.items) |ctx| {
        const sched = &ctx.scheduler;
        const TaskSlice = @TypeOf(sched.immediate.tasks.items);
        const slices = [_]TaskSlice{
            sched.front.tasks.items[sched.front.head..],
            sched.immediate.tasks.items[sched.immediate.head..],
        };
        for (slices) |tasks| {
            for (tasks) |task| {
                if (!task.tag.tracked) continue;
                if (isSpinningRenderTask(task.name)) {
                    saw_render = true;
                } else {
                    return .work;
                }
            }
        }

        var it = sched.timed.iterator();
        while (it.next()) |task| {
            if (!task.tag.tracked) continue;
            if (isSpinningRenderTask(task.name)) {
                saw_render = true;
            } else {
                return .work;
            }
        }
    }
    return if (saw_render) .render_only else .work;
}

fn normalizeWatchdogTimeout(ms: ?u32) ?u32 {
    return if (ms) |v| (if (v == 0) null else v) else null;
}

pub fn watchdogSetTimeoutMs(watchdog: *Watchdog, entry: *Watchdog.Entry, ms: ?u32) void {
    const normalized = normalizeWatchdogTimeout(ms);
    watchdog.mutex.lockUncancelable(lp.io);
    defer watchdog.mutex.unlock(lp.io);
    entry.timeout_ms = normalized;
}

pub fn watchdogIsFired(watchdog: *Watchdog, entry: *const Watchdog.Entry) bool {
    watchdog.mutex.lockUncancelable(lp.io);
    defer watchdog.mutex.unlock(lp.io);
    return entry.fired;
}

pub fn watchdogClearFired(watchdog: *Watchdog, entry: *Watchdog.Entry) void {
    watchdog.mutex.lockUncancelable(lp.io);
    defer watchdog.mutex.unlock(lp.io);
    entry.fired = false;
}

pub fn watchdogResetEntry(watchdog: *Watchdog, entry: *Watchdog.Entry, ms: ?u32) void {
    const normalized = normalizeWatchdogTimeout(ms);
    watchdog.mutex.lockUncancelable(lp.io);
    defer watchdog.mutex.unlock(lp.io);
    entry.timeout_ms = normalized;
    entry.fired = false;
}

pub const WatchdogScope = struct {
    watchdog: *Watchdog,
    entry: *Watchdog.Entry,
    prev_ms: ?u32,

    pub fn enter(
        watchdog: *Watchdog,
        entry: *Watchdog.Entry,
        heartbeat: *Watchdog.Heartbeat,
        base_ms: ?u32,
        call_timeout_ms: u32,
    ) WatchdogScope {
        watchdog.mutex.lockUncancelable(lp.io);
        const prev = entry.timeout_ms;
        if (call_timeout_ms > 0) {
            const tightened: u32 = if (base_ms) |base|
                @min(base, call_timeout_ms)
            else
                call_timeout_ms;
            entry.timeout_ms = @max(tightened, 500);
        }
        entry.fired = false;
        watchdog.mutex.unlock(lp.io);
        heartbeat.touch();
        return .{ .watchdog = watchdog, .entry = entry, .prev_ms = prev };
    }

    pub fn exit(self: WatchdogScope) void {
        watchdogSetTimeoutMs(self.watchdog, self.entry, self.prev_ms);
    }
};

pub const TerminateReason = enum(u8) {
    none = 0,
    stalled = 1,
    heap_limit = 2,
};

pub const TerminateReasonState = struct {
    raw: std.atomic.Value(u8) = .init(@backingInt(TerminateReason.none)),

    pub fn load(self: *const TerminateReasonState) TerminateReason {
        return @fromBackingInt(self.raw.load(.acquire));
    }

    pub fn markHeapLimit(self: *TerminateReasonState) void {
        self.raw.store(@backingInt(TerminateReason.heap_limit), .release);
    }

    pub fn markStalled(self: *TerminateReasonState) void {
        _ = self.raw.cmpxchgStrong(
            @backingInt(TerminateReason.none),
            @backingInt(TerminateReason.stalled),
            .acq_rel,
            .acquire,
        );
    }

    pub fn clear(self: *TerminateReasonState) void {
        self.raw.store(@backingInt(TerminateReason.none), .release);
    }
};

pub fn onNearHeapLimit(env: *Env, current_limit: usize, initial_limit: usize) usize {
    if (!env.tearing_down) {
        env.terminate_reason.markHeapLimit();
    }
    // Cap emergency headroom to min(32 MiB, initial_limit / 4) (at least 4 MiB)
    // so multi-context deployments avoid 256 MiB RSS spikes during unwind.
    const headroom = @min(32 * 1024 * 1024, @max(initial_limit / 4, 4 * 1024 * 1024));
    return @max(current_limit, initial_limit + headroom);
}

const testing = @import("../testing.zig");

test "Runner: waitForAction skips pre-existing long timers and rAF loops while waiting for action timers and fetches" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const attribution = frame.js.attribution;

    // Seed pre-existing page-load blockers: 60s timeout, 24h interval, and a MessageChannel-driven rAF loop.
    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval(
            \\globalThis.__rafCount = 0;
            \\setTimeout(() => {}, 60000);
            \\setInterval(() => {}, 86400000);
            \\const __ch = new MessageChannel();
            \\__ch.port1.onmessage = () => requestAnimationFrame(() => { __rafCount++; __ch.port2.postMessage(1); });
            \\__ch.port2.postMessage(1);
        , null);
    }

    var runner = page.session.runner(.{});

    // 1. No-op action finishes immediately despite pre-existing 60s timeout, 24h interval, and rAF loop.
    {
        const pre_id = attribution.last_id;
        const scope = attribution.enter(attribution.begin(.event, .{ .root = true, .label = "noop" }));
        scope.exit();
        const post_id = attribution.last_id;

        const start = lp.datetime.milliTimestamp(.boot);
        const res = try waitForAction(&runner, page.frame_id, 1250, pre_id, post_id);
        const elapsed = lp.datetime.milliTimestamp(.boot) -| start;
        try testing.expectEqual(Runner.WaitResult.completed, res);
        try testing.expect(elapsed < 250);
    }

    // 2. Direct action setTimeout(120ms) (exceeding Attribution.short_timeout_ms=100) still completes.
    {
        const pre_id = attribution.last_id;
        const scope = attribution.enter(attribution.begin(.event, .{ .root = true, .label = "timer" }));
        {
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            try ls.local.eval("globalThis.__timerRan = false; setTimeout(() => { __timerRan = true; }, 120);", null);
        }
        scope.exit();
        const post_id = attribution.last_id;

        const start = lp.datetime.milliTimestamp(.boot);
        const res = try waitForAction(&runner, page.frame_id, 1250, pre_id, post_id);
        const elapsed = lp.datetime.milliTimestamp(.boot) -| start;
        try testing.expectEqual(Runner.WaitResult.completed, res);
        try testing.expect(elapsed >= 100 and elapsed < 600);

        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        try testing.expectEqual(true, (try ls.local.exec("globalThis.__timerRan === true", null)).toBool());
    }

    // 3. Action-triggered fetch + short continuation completes, while a direct 1000ms timer does not stall.
    {
        const pre_id = attribution.last_id;
        const scope = attribution.enter(attribution.begin(.event, .{ .root = true, .label = "fetch" }));
        {
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            try ls.local.eval(
                \\globalThis.__fetchDone = false;
                \\setTimeout(() => {}, 1000);
                \\fetch('/src/browser/tests/runner/plain.txt').then(r => r.text()).then(() => {
                \\  setTimeout(() => { __fetchDone = true; }, 20);
                \\});
            , null);
        }
        scope.exit();
        const post_id = attribution.last_id;

        const start = lp.datetime.milliTimestamp(.boot);
        const res = try waitForAction(&runner, page.frame_id, 1250, pre_id, post_id);
        const elapsed = lp.datetime.milliTimestamp(.boot) -| start;
        try testing.expectEqual(Runner.WaitResult.completed, res);
        try testing.expect(elapsed < 400);

        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        try testing.expectEqual(true, (try ls.local.exec("globalThis.__fetchDone === true", null)).toBool());
    }
}

test "Runner: waitForSpaSettled breaks out of infinite rAF/MessagePort loops after load while waiting for tracked fetches" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const attribution = frame.js.attribution;

    // Simulate a SPA root script that starts both a tracked fetch and an infinite MessageChannel+rAF loop.
    {
        const scope = attribution.enter(attribution.begin(.script, .{ .root = true, .label = "spa-boot" }));
        defer scope.exit();
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        try ls.local.eval(
            \\globalThis.__bootFetched = false;
            \\fetch('/src/browser/tests/runner/plain.txt').then(r => r.text()).then(() => {
            \\  globalThis.__bootFetched = true;
            \\});
            \\const __ch = new MessageChannel();
            \\__ch.port1.onmessage = () => requestAnimationFrame(() => { __ch.port2.postMessage(1); });
            \\__ch.port2.postMessage(1);
        , null);
    }

    var runner = page.session.runner(.{});
    const start = lp.datetime.milliTimestamp(.boot);
    const res = try waitForSpaSettled(&runner, page.frame_id, 2000);
    const elapsed = lp.datetime.milliTimestamp(.boot) -| start;
    try testing.expectEqual(Runner.WaitResult.completed, res);
    try testing.expect(elapsed >= 250 and elapsed < 1000);

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    try testing.expectEqual(true, (try ls.local.exec("globalThis.__bootFetched === true", null)).toBool());
}

test "zenith.runner_hooks: Watchdog per-entry timeout override and fired helpers" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var watchdog = Watchdog.init(30_000);
    var heartbeat: Watchdog.Heartbeat = .{};
    var entry: Watchdog.Entry = .{ .env = frame.js.env, .heartbeat = &heartbeat };

    try testing.expectEqual(@as(?u32, null), entry.timeout_ms);
    try testing.expectEqual(false, watchdogIsFired(&watchdog, &entry));

    watchdogSetTimeoutMs(&watchdog, &entry, 0);
    try testing.expectEqual(@as(?u32, null), entry.timeout_ms);

    watchdogSetTimeoutMs(&watchdog, &entry, 25_000);
    try testing.expectEqual(@as(?u32, 25_000), entry.timeout_ms);

    entry.fired = true;
    try testing.expectEqual(true, watchdogIsFired(&watchdog, &entry));
    watchdogClearFired(&watchdog, &entry);
    try testing.expectEqual(false, watchdogIsFired(&watchdog, &entry));

    entry.fired = true;
    const scope = WatchdogScope.enter(&watchdog, &entry, &heartbeat, 25_000, 1200);
    try testing.expectEqual(@as(?u32, 1200), entry.timeout_ms);
    try testing.expectEqual(false, watchdogIsFired(&watchdog, &entry));
    try testing.expect(heartbeat.last_activity.load(.acquire) > 0);

    const floor_scope = WatchdogScope.enter(&watchdog, &entry, &heartbeat, 25_000, 100);
    try testing.expectEqual(@as(?u32, 500), entry.timeout_ms);
    floor_scope.exit();
    try testing.expectEqual(@as(?u32, 1200), entry.timeout_ms);
    scope.exit();
    try testing.expectEqual(@as(?u32, 25_000), entry.timeout_ms);

    entry.fired = true;
    watchdogResetEntry(&watchdog, &entry, null);
    try testing.expectEqual(@as(?u32, null), entry.timeout_ms);
    try testing.expectEqual(false, watchdogIsFired(&watchdog, &entry));
}

test "zenith.runner_hooks: TerminateReasonState priority and near-heap-limit headroom cap" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    const env = frame.js.env;
    defer env.cancelTerminate();

    try testing.expectEqual(TerminateReason.none, env.terminate_reason.load());

    env.requestTerminateForStall(31_000);
    try testing.expectEqual(TerminateReason.stalled, env.terminate_reason.load());

    const limit_64m: usize = 64 * 1024 * 1024;
    const limit_256m: usize = 256 * 1024 * 1024;
    const limit_8m: usize = 8 * 1024 * 1024;

    // Heap limit overrides stalled, and headroom is capped to min(32 MiB, max(initial/4, 4 MiB)).
    try testing.expectEqual(limit_64m + 16 * 1024 * 1024, onNearHeapLimit(env, limit_64m, limit_64m));
    try testing.expectEqual(TerminateReason.heap_limit, env.terminate_reason.load());
    try testing.expectEqual(limit_256m + 32 * 1024 * 1024, onNearHeapLimit(env, limit_256m, limit_256m));
    try testing.expectEqual(limit_8m + 4 * 1024 * 1024, onNearHeapLimit(env, limit_8m, limit_8m));

    // A later stall report does not downgrade heap_limit.
    env.requestTerminateForStall(32_000);
    try testing.expectEqual(TerminateReason.heap_limit, env.terminate_reason.load());

    env.cancelTerminate();
    try testing.expectEqual(TerminateReason.none, env.terminate_reason.load());

    // Near-heap-limit during teardown grants headroom without arming terminate_reason.
    env.tearing_down = true;
    defer env.tearing_down = false;
    try testing.expectEqual(limit_64m + 16 * 1024 * 1024, onNearHeapLimit(env, limit_64m, limit_64m));
    try testing.expectEqual(TerminateReason.none, env.terminate_reason.load());
}

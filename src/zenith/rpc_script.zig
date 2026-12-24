const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const WorkerRuntime = context_pool.WorkerRuntime;
const parseParams = context_pool.parseParams;
const net_guard_mod = @import("net_guard.zig");
const runner_hooks = @import("runner_hooks.zig");
const domxss_runner = @import("domxss_runner.zig");
const snapshot_locator = @import("snapshot_locator.zig");
const agent_script = @import("agent_script.zig");
const rpc_navigate = @import("rpc_navigate.zig");
const rpc_snapshot = @import("rpc_snapshot.zig");
const rpc_actions = @import("rpc_actions.zig");
const rpc_browser_ops = @import("rpc_browser_ops.zig");

const Element = @import("../browser/webapi/Element.zig");
const Runner = @import("../browser/Runner.zig");
const SafeString = @import("../server/cdp/SafeString.zig");

const v8 = lp.js.v8;
const Allocator = std.mem.Allocator;

const DEFAULT_ACTION_AUTO_WAIT_MS: u32 = 3000;

pub const ScriptHostData = struct {
    rt: *WorkerRuntime,
    deadline_ms: u64 = 0,
};

fn ensureScriptEnv(rt: *WorkerRuntime) !void {
    if (rt.script_env != null and rt.has_script_ctx) return;

    var env = try lp.js.Env.init(rt.app, .{ .v8_max_heap_mb = 64 });
    errdefer env.deinit();

    // `Env.init` left `env.isolate` entered on this thread. Create the bare
    // context and install `__zenith_invoke`, then exit back to `browser.env.isolate`.
    defer env.isolate.exit();

    const host_data = try rt.allocator.create(ScriptHostData);
    errdefer rt.allocator.destroy(host_data);
    host_data.* = .{ .rt = rt };

    var hs: lp.js.HandleScope = undefined;
    hs.init(env.isolate);
    defer hs.deinit();

    const context = v8.v8__Context__New(env.isolate.handle, null, null) orelse return error.ScriptRuntimeInitFailed;
    v8.v8__Global__New(env.isolate.handle, context, &rt.script_ctx);
    errdefer v8.v8__Global__Reset(&rt.script_ctx);

    v8.v8__Context__Enter(context);
    defer v8.v8__Context__Exit(context);

    v8.v8__Context__SetAlignedPointerInEmbedderData(context, 1, null);

    const global = v8.v8__Context__Global(context) orelse return error.ScriptRuntimeInitFailed;
    const external = env.isolate.createExternal(host_data);
    const invoke_fn = v8.v8__Function__New__DEFAULT2(context, zenithScriptInvokeCallback, external) orelse
        return error.ScriptRuntimeInitFailed;

    const key = env.isolate.initStringHandle("__zenith_invoke") catch return error.ScriptRuntimeInitFailed;
    var out: v8.MaybeBool = undefined;
    v8.v8__Object__Set(global, context, @ptrCast(key), @ptrCast(invoke_fn), &out);
    if (!out.has_value or !out.value) return error.ScriptRuntimeInitFailed;

    rt.script_env = env;
    // Register the near-heap-limit callback only after `env` is at its stable
    // address inside `WorkerRuntime.script_env` (never on the stack local).
    rt.script_env.?.protectHeapLimit();
    rt.has_script_ctx = true;
    rt.script_host_data = host_data;
    rt.script_heartbeat = .{};
    rt.script_watchdog_entry = .{
        .env = &rt.script_env.?,
        .heartbeat = &rt.script_heartbeat,
    };
    rt.app.watchdog.register(&rt.script_watchdog_entry);
}

pub fn deinitScriptEnv(rt: *WorkerRuntime) void {
    if (rt.script_env != null) {
        rt.app.watchdog.unregister(&rt.script_watchdog_entry);
    }
    if (rt.script_env) |*env| {
        // Re-enter so `Env.deinit`'s `isolate.exit()` balances properly.
        env.isolate.enter();
        env.cancelTerminate();
        if (rt.has_script_ctx) {
            v8.v8__Global__Reset(&rt.script_ctx);
            env.isolate.notifyContextDisposed();
            rt.has_script_ctx = false;
        }
        env.deinit();
        rt.script_env = null;
    }
    if (rt.script_host_data) |hd| {
        rt.allocator.destroy(hd);
        rt.script_host_data = null;
    }
}

fn zenithScriptInvokeCallback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info = raw_info orelse return;
    const script_isolate = v8.v8__FunctionCallbackInfo__GetIsolate(info) orelse return;
    const data_val = v8.v8__FunctionCallbackInfo__Data(info) orelse return;
    const host_data: *ScriptHostData = @ptrCast(@alignCast(v8.v8__External__Value(@ptrCast(data_val)) orelse return));
    const rt = host_data.rt;
    const script_ctx = v8.v8__Isolate__GetCurrentContext(script_isolate) orelse return;

    var call_arena_inst = std.heap.ArenaAllocator.init(rt.allocator);
    defer call_arena_inst.deinit();
    const call_arena = call_arena_inst.allocator();

    const argc = v8.v8__FunctionCallbackInfo__Length(info);
    const op_name = if (argc > 0) readV8ArgSlice(call_arena, script_isolate, script_ctx, info, 0) else "";
    const args_json = if (argc > 1) readV8ArgSlice(call_arena, script_isolate, script_ctx, info, 1) else "{}";

    const resp_json: []u8 = blk: {
        rt.script_heartbeat.enterWait();
        defer rt.script_heartbeat.exitWait();

        rt.browser.http_client.heartbeat.exitWait();
        defer rt.browser.http_client.heartbeat.enterWait();

        rt.browser.env.isolate.enter();
        defer rt.browser.env.isolate.exit();

        const backend: agent_script.HostBackend = .{
            .ctx = @ptrCast(rt),
            .invokeFn = handleScriptHostOp,
        };
        break :blk agent_script.dispatchHostCall(rt.allocator, backend, op_name, args_json) catch
            (rt.allocator.dupe(u8, "{\"ok\":false,\"value\":null,\"error_kind\":\"permanent\",\"error_code\":\"oom\",\"error\":\"out of memory\"}") catch return);
    };
    defer rt.allocator.free(resp_json);

    const v8_resp = v8.v8__String__NewFromUtf8(script_isolate, resp_json.ptr, v8.kNormal, @intCast(resp_json.len)) orelse return;
    var rv: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
    v8.v8__ReturnValue__Set(rv, @ptrCast(v8_resp));
}

fn readV8ArgSlice(
    arena: Allocator,
    isolate: *v8.Isolate,
    ctx: *const v8.Context,
    info: *const v8.FunctionCallbackInfo,
    index: c_int,
) []const u8 {
    const arg = v8.v8__FunctionCallbackInfo__INDEX(info, index) orelse return "";
    const str = v8.v8__Value__ToString(arg, ctx) orelse return "";
    const utf8_len = v8.v8__String__Utf8Length(str, isolate);
    if (utf8_len <= 0) return "";
    const buf = arena.alloc(u8, @intCast(utf8_len)) catch return "";
    const n = v8.v8__String__WriteUtf8(str, isolate, buf.ptr, buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
    return buf[0..n];
}

fn handleScriptHostOp(
    raw_ctx: *anyopaque,
    arena: Allocator,
    op: agent_script.HostOp,
    args_json: []const u8,
) agent_script.HostResponse {
    const rt: *WorkerRuntime = @ptrCast(@alignCast(raw_ctx));
    return handleScriptHostOpInner(rt, arena, op, args_json) catch |err| {
        if (err == error.ExecutionTerminated or rt.browser.env.terminatePending()) {
            const reason = rt.browser.env.terminate_reason.load();
            rt.recoverAfterTermination();
            return if (reason == .heap_limit)
                agent_script.HostResponse.failure(.transient, "heap_limit", "V8 heap limit exceeded")
            else
                agent_script.HostResponse.failure(.transient, "stalled", "page execution stalled");
        }
        return agent_script.HostResponse.failure(.permanent, "host_error", @errorName(err));
    };
}

fn clampToScriptBudget(rt: *const WorkerRuntime, requested_ms: u32) u32 {
    const capped = @min(requested_ms, agent_script.MAX_TIMEOUT_MS);
    if (rt.script_host_data) |hd| {
        if (hd.deadline_ms > 0) {
            const rem: u32 = @intCast(@min(hd.deadline_ms -| lp.datetime.milliTimestamp(.boot), std.math.maxInt(u32)));
            return @min(capped, rem);
        }
    }
    return capped;
}

const WaitState = enum {
    visible,
    hidden,
    attached,
    detached,

    fn parse(raw: ?[]const u8) ?WaitState {
        const s = raw orelse return .visible;
        if (s.len == 0 or std.mem.eql(u8, s, "visible")) return .visible;
        if (std.mem.eql(u8, s, "hidden")) return .hidden;
        if (std.mem.eql(u8, s, "attached")) return .attached;
        if (std.mem.eql(u8, s, "detached")) return .detached;
        return null;
    }
};

fn tickWaitOnce(rt: *WorkerRuntime, runner: *Runner, slice_ms: u32, idle_sleep_cap_ms: u32) !bool {
    const ticked = runner.tickForFrame(rt.activePageHandle().frame_id, slice_ms, .{ .until = .done }) catch |err| switch (err) {
        error.ExecutionTerminated => return error.ExecutionTerminated,
        else => return false,
    };
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    rt.session.processDestroyQueues();
    const sleep_ms: u32 = switch (ticked) {
        .done => @min(slice_ms, idle_sleep_cap_ms),
        .ok => |next_ms| @min(slice_ms, next_ms),
    };
    if (sleep_ms > 0) lp.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch {};
    return true;
}

fn matchFullStarGlob(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var star_text: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_text = t;
            p += 1;
        } else if (p < pattern.len and pattern[p] == text[t]) {
            p += 1;
            t += 1;
        } else if (star) |s| {
            p = s + 1;
            star_text += 1;
            t = star_text;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn matchUrlPattern(pattern: []const u8, url: []const u8) bool {
    if (pattern.len == 0) return false;
    if (std.mem.findScalar(u8, pattern, '*') == null) {
        return std.mem.indexOf(u8, url, pattern) != null;
    }
    if (pattern[0] == '*' or std.mem.indexOf(u8, pattern, "://") != null) {
        return matchFullStarGlob(pattern, url);
    }
    var start: usize = 0;
    while (start <= url.len) : (start += 1) {
        if (matchFullStarGlob(pattern, url[start..])) return true;
    }
    return false;
}

fn isJsonTruthy(raw_json: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_json, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (std.mem.eql(u8, trimmed, "null") or std.mem.eql(u8, trimmed, "false") or std.mem.eql(u8, trimmed, "\"\"")) {
        return false;
    }
    if (trimmed[0] == '-' or std.ascii.isDigit(trimmed[0])) {
        const n = std.fmt.parseFloat(f64, trimmed) catch return true;
        return n != 0.0 and !std.math.isNan(n);
    }
    return true;
}

fn findMatchingResponse(
    items: []const net_guard_mod.ApiRequest,
    start_idx: usize,
    args: agent_script.WaitForResponseArgs,
) ?*const net_guard_mod.ApiRequest {
    var i = items.len;
    while (i > start_idx) {
        i -= 1;
        const req = &items[i];
        if (req.failed) continue;
        if (args.status) |want_status| {
            if (req.status != want_status) continue;
        }
        if (args.method) |want_method| {
            if (want_method.len > 0 and !std.ascii.eqlIgnoreCase(req.method, want_method)) continue;
        }
        if (matchUrlPattern(args.pattern, req.url)) return req;
    }
    return null;
}

const WaitBudgetScope = struct {
    rt: *WorkerRuntime,
    wd: runner_hooks.WatchdogScope,

    fn enter(rt: *WorkerRuntime, duration_ms: u32) WaitBudgetScope {
        const sync_budget_ms = @max(duration_ms, 5000);
        const wd = rt.enterWatchdogScope(sync_budget_ms +| 3000);
        rt.browser.http_client.setWaitDeadline(lp.datetime.milliTimestamp(.boot) + sync_budget_ms);
        return .{ .rt = rt, .wd = wd };
    }

    fn exit(self: WaitBudgetScope) void {
        self.rt.browser.http_client.setWaitDeadline(null);
        self.wd.exit();
    }
};

fn handleWaitFor(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = try parseParams(agent_script.WaitForArgs, arena, args_json);
    const wait_state = WaitState.parse(args.state) orelse
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "waitFor state must be visible, hidden, attached, or detached");

    if (args.ms) |ms| {
        const scope = WaitBudgetScope.enter(rt, ms);
        defer scope.exit();
        const timer: std.Io.Timestamp = .now(lp.io, .boot);
        var runner = rt.session.runner(.{});
        while (true) {
            const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
            if (elapsed >= ms) break;
            const slice = @min(ms - elapsed, 50);
            if (!try tickWaitOnce(rt, &runner, slice, 25)) break;
        }
        return agent_script.HostResponse.success("true");
    }

    const target_str = args.target orelse
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "waitFor requires target or ms");

    const timeout_ms = clampToScriptBudget(rt, if (args.timeout_ms > 0) args.timeout_ms else 5000);
    const scope = WaitBudgetScope.enter(rt, timeout_ms);
    defer scope.exit();

    const is_snap_backed = rpc_actions.isSnapshotBackedTarget(arena, target_str);
    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    var runner = rt.session.runner(.{});
    var poll_arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer poll_arena.deinit();

    while (true) {
        _ = poll_arena.reset(.retain_capacity);
        const poll_a = poll_arena.allocator();
        const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "frame not ready");

        if (is_snap_backed and (wait_state == .hidden or wait_state == .detached)) {
            _ = try rpc_snapshot.captureSnapshotAndCache(rt, poll_a, .{ .include_iframes = true });
        }
        var res = try rpc_actions.resolveTargetLive(rt, poll_a, frame, target_str, true, true);
        if (is_snap_backed and wait_state == .visible and res == .found) {
            const vis_now = if (res.found.node.is(Element)) |el| rpc_actions.isElementVisible(el, res.found.frame) else false;
            if (!vis_now) {
                _ = try rpc_snapshot.captureSnapshotAndCache(rt, poll_a, .{ .include_iframes = true });
                res = try rpc_actions.resolveTargetCrossFrame(rt, poll_a, rt.activeFrame() orelse frame, target_str, true);
            }
        }

        switch (res) {
            .found => |hit| switch (wait_state) {
                .attached => return agent_script.HostResponse.success("true"),
                .visible => {
                    if (hit.node.is(Element)) |el| {
                        if (rpc_actions.isElementVisible(el, hit.frame)) return agent_script.HostResponse.success("true");
                    }
                },
                .hidden => {
                    const vis = if (hit.node.is(Element)) |el| rpc_actions.isElementVisible(el, hit.frame) else false;
                    if (!vis) return agent_script.HostResponse.success("true");
                },
                .detached => {},
            },
            .failed => |f| {
                if (wait_state == .hidden or wait_state == .detached) {
                    if (std.mem.eql(u8, f.code, "element_not_found_yet") or
                        std.mem.eql(u8, f.code, "element_detached") or
                        std.mem.eql(u8, f.code, "stale_ref"))
                    {
                        return agent_script.HostResponse.success("true");
                    }
                }
                if (f.kind == .permanent) {
                    return agent_script.HostResponse.failure(.permanent, try arena.dupe(u8, f.code), try arena.dupe(u8, f.message));
                }
            },
        }

        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= timeout_ms) {
            return agent_script.HostResponse.failure(.transient, "timeout", "waitFor timed out waiting for target");
        }
        const slice = @min(timeout_ms - elapsed, 50);
        if (!try tickWaitOnce(rt, &runner, slice, 25)) break;
    }
    return agent_script.HostResponse.failure(.transient, "timeout", "waitFor timed out waiting for target");
}

fn handleWaitForFunction(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = try parseParams(agent_script.WaitForFunctionArgs, arena, args_json);
    const timeout_ms = clampToScriptBudget(rt, if (args.timeout_ms > 0) args.timeout_ms else 5000);
    const scope = WaitBudgetScope.enter(rt, timeout_ms);
    defer scope.exit();

    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    var runner = rt.session.runner(.{});
    var poll_arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer poll_arena.deinit();

    while (true) {
        _ = poll_arena.reset(.retain_capacity);
        const poll_a = poll_arena.allocator();
        const elapsed_before: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (rt.activeFrame()) |frame| {
            const eval_budget = @max(@min(timeout_ms -| elapsed_before, 5000), 100);
            const outcome = try rpc_navigate.evalInFrame(poll_a, frame, args.expression, eval_budget);
            if (!outcome.ok) {
                if (!std.mem.eql(u8, outcome.err_msg, "promise timed out")) {
                    return agent_script.HostResponse.failure(.permanent, "eval_error", try arena.dupe(u8, outcome.err_msg));
                }
            } else if (isJsonTruthy(outcome.value_json)) {
                return agent_script.HostResponse.success(try arena.dupe(u8, outcome.value_json));
            }
        }
        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= timeout_ms) break;
        const slice = @min(timeout_ms - elapsed, 50);
        if (!try tickWaitOnce(rt, &runner, slice, 25)) break;
    }
    return agent_script.HostResponse.failure(.transient, "timeout", "waitForFunction timed out");
}

fn handleWaitForUrl(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = try parseParams(agent_script.WaitForUrlArgs, arena, args_json);
    const timeout_ms = clampToScriptBudget(rt, if (args.timeout_ms > 0) args.timeout_ms else 5000);
    const scope = WaitBudgetScope.enter(rt, timeout_ms);
    defer scope.exit();

    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    var runner = rt.session.runner(.{});
    while (true) {
        if (rt.activeFrame()) |frame| {
            if (matchUrlPattern(args.pattern, frame.url)) {
                var aw: std.Io.Writer.Allocating = .init(arena);
                var jws: std.json.Stringify = .{ .writer = &aw.writer };
                try jws.write(SafeString.wrap(frame.url));
                return agent_script.HostResponse.success(aw.written());
            }
        }
        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= timeout_ms) break;
        const slice = @min(timeout_ms - elapsed, 50);
        if (!try tickWaitOnce(rt, &runner, slice, 25)) break;
    }
    return agent_script.HostResponse.failure(.transient, "timeout", "waitForURL timed out waiting for URL match");
}

fn handleWaitForResponse(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = try parseParams(agent_script.WaitForResponseArgs, arena, args_json);
    const timeout_ms = clampToScriptBudget(rt, if (args.timeout_ms > 0) args.timeout_ms else 5000);
    const scope = WaitBudgetScope.enter(rt, timeout_ms);
    defer scope.exit();

    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    var runner = rt.session.runner(.{});
    var checked_len: usize = 0;
    while (true) {
        const items = rt.net_guard.api_requests.items;
        if (items.len < checked_len) checked_len = 0;
        if (findMatchingResponse(items, checked_len, args)) |matched| {
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try matched.writeJson(arena, &jws);
            return agent_script.HostResponse.success(aw.written());
        }
        checked_len = items.len;

        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= timeout_ms) break;
        const slice = @min(timeout_ms - elapsed, 50);
        if (!try tickWaitOnce(rt, &runner, slice, 25)) break;
    }
    return agent_script.HostResponse.failure(.transient, "timeout", "waitForResponse timed out waiting for matching response");
}

fn handleWaitForNetworkIdle(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = try parseParams(agent_script.WaitForNetworkIdleArgs, arena, args_json);
    const timeout_ms = clampToScriptBudget(rt, if (args.timeout_ms > 0) args.timeout_ms else 5000);
    const scope = WaitBudgetScope.enter(rt, timeout_ms);
    defer scope.exit();

    const timer: std.Io.Timestamp = .now(lp.io, .boot);
    var runner = rt.session.runner(.{});
    var idle_since_ms: ?u64 = null;
    var last_req_count: usize = rt.net_guard.api_requests.items.len;

    while (true) {
        const now_ms = lp.datetime.milliTimestamp(.boot);
        const cur_req_count = rt.net_guard.api_requests.items.len;
        const is_idle = rt.browser.http_client.activity().idle() and cur_req_count == last_req_count;
        last_req_count = cur_req_count;

        if (is_idle) {
            if (idle_since_ms == null) idle_since_ms = now_ms;
            if (now_ms -| idle_since_ms.? >= args.idle_ms) {
                return agent_script.HostResponse.success("true");
            }
        } else {
            idle_since_ms = null;
        }

        const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
        if (elapsed >= timeout_ms) break;
        const rem_timeout = timeout_ms -| elapsed;
        const rem_idle: u32 = if (idle_since_ms) |since|
            args.idle_ms -| @as(u32, @intCast(now_ms -| since))
        else
            @max(args.idle_ms, 25);
        const slice = @max(@as(u32, 1), @min(@min(rem_timeout, rem_idle), 25));
        if (!try tickWaitOnce(rt, &runner, slice, slice)) break;
    }
    return agent_script.HostResponse.failure(.transient, "timeout", "waitForNetworkIdle timed out");
}

fn handleScriptHostOpInner(
    rt: *WorkerRuntime,
    arena: Allocator,
    op: agent_script.HostOp,
    args_json: []const u8,
) !agent_script.HostResponse {
    switch (op) {
        .goto => {
            const args = try parseParams(agent_script.GotoArgs, arena, args_json);
            const nav_out = try rpc_navigate.navigateToUrl(rt, arena, args.url, args.wait_mode, args.timeout_ms, false, null, null);
            const title = (try nav_out.frame.getTitle()) orelse "";
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginObject();
            try jws.objectField("ok");
            try jws.write(nav_out.ok);
            try jws.objectField("url");
            try jws.write(SafeString.wrap(nav_out.frame.url));
            try jws.objectField("status");
            try jws.write(nav_out.frame._http_status orelse 0);
            try jws.objectField("title");
            try jws.write(SafeString.wrap(title));
            try jws.endObject();
            return agent_script.HostResponse.success(aw.written());
        },
        .url => {
            const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.write(SafeString.wrap(frame.url));
            return agent_script.HostResponse.success(aw.written());
        },
        .title => {
            const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
            const title = (try frame.getTitle()) orelse "";
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.write(SafeString.wrap(title));
            return agent_script.HostResponse.success(aw.written());
        },
        .snapshot => {
            const args = try parseParams(agent_script.SnapshotArgs, arena, args_json);
            const snap = rpc_snapshot.captureSnapshotAndCache(rt, arena, .{
                .interactive_only = args.interactive_only,
                .max_bytes = @intCast(@min(args.max_bytes, std.math.maxInt(u32))),
                .include_iframes = args.include_iframes,
                .scope = args.scope,
                .viewport_only = args.viewport_only,
            }) catch |err| switch (err) {
                error.InvalidParams => return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid or unmatched snapshot scope"),
                else => return err,
            };
            var aw: std.Io.Writer.Allocating = .init(arena);
            try snap.writeJson(&aw.writer);
            return agent_script.HostResponse.success(aw.written());
        },
        .snapshot_diff => {
            const args = try parseParams(agent_script.SnapshotArgs, arena, args_json);
            var out = rpc_snapshot.captureSnapshotAndDiff(rt, arena, .{
                .interactive_only = args.interactive_only,
                .max_bytes = @intCast(@min(args.max_bytes, std.math.maxInt(u32))),
                .include_iframes = args.include_iframes,
                .scope = args.scope,
                .viewport_only = args.viewport_only,
            }) catch |err| switch (err) {
                error.InvalidParams => return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid or unmatched snapshot scope"),
                else => return err,
            };
            defer out.deinit(rt.allocator);
            var aw: std.Io.Writer.Allocating = .init(arena);
            try rpc_snapshot.writeSnapshotDiffJson(out.snapshot, &out.diff, &aw.writer);
            return agent_script.HostResponse.success(aw.written());
        },
        .click,
        .dblclick,
        .right_click,
        .fill,
        .type_text,
        .press,
        .hover,
        .select,
        .check,
        .uncheck,
        .set_checked,
        .scroll,
        .scroll_into_view,
        .drag,
        => {
            const args = try parseParams(agent_script.ActionArgs, arena, args_json);
            const action_name: []const u8 = if (op == .type_text) "type" else @tagName(op);
            const val = if (op == .press) args.key else args.value;
            const auto_wait_ms = clampToScriptBudget(rt, args.timeout_ms orelse DEFAULT_ACTION_AUTO_WAIT_MS);
            const act = try rpc_actions.executeActionWithOpts(rt, arena, action_name, args.target, val, .{
                .wait_ms = args.wait_ms,
                .auto_wait_ms = auto_wait_ms,
                .dest_target = args.dest_target,
                .checked = args.checked,
                .scroll_x = args.x,
                .scroll_y = args.y,
                .delta_x = args.delta_x,
                .delta_y = args.delta_y,
            });
            if (!act.ok) {
                const kind: snapshot_locator.ErrorKind = if (std.mem.eql(u8, act.error_kind, "transient")) .transient else .permanent;
                return agent_script.HostResponse.failure(kind, act.error_code, act.error_msg);
            }
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginObject();
            try jws.objectField("ok");
            try jws.write(true);
            try jws.objectField("before_url");
            try jws.write(SafeString.wrap(act.before_url));
            try jws.objectField("after_url");
            try jws.write(SafeString.wrap(act.after_url));
            if (act.scroll_x) |sx| {
                try jws.objectField("scroll_x");
                try jws.write(sx);
            }
            if (act.scroll_y) |sy| {
                try jws.objectField("scroll_y");
                try jws.write(sy);
            }
            try jws.endObject();
            return agent_script.HostResponse.success(aw.written());
        },
        .wait_for => return handleWaitFor(rt, arena, args_json),
        .wait_for_function => return handleWaitForFunction(rt, arena, args_json),
        .wait_for_url => return handleWaitForUrl(rt, arena, args_json),
        .wait_for_response => return handleWaitForResponse(rt, arena, args_json),
        .wait_for_network_idle => return handleWaitForNetworkIdle(rt, arena, args_json),
        .evaluate => {
            const args = try parseParams(agent_script.EvaluateArgs, arena, args_json);
            const wd = rt.enterWatchdogScope(args.timeout_ms);
            defer wd.exit();
            const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
            const outcome = try rpc_navigate.evalInFrame(arena, frame, args.expression, args.timeout_ms);
            if (!outcome.ok) {
                return agent_script.HostResponse.failure(.permanent, "eval_error", outcome.err_msg);
            }
            return agent_script.HostResponse.success(outcome.value_json);
        },
        .console_logs => {
            const args = try parseParams(agent_script.ConsoleLogsArgs, arena, args_json);
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try rt.page_console.writeEntriesJson(&jws, args.level);
            if (args.clear) rt.page_console.clear();
            return agent_script.HostResponse.success(aw.written());
        },
        .mutating_blocked => {
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginArray();
            for (rt.net_guard.mutating_blocked.items) |*m| {
                try m.writeJson(arena, &jws);
            }
            try jws.endArray();
            return agent_script.HostResponse.success(aw.written());
        },
        .clear_network_log => {
            rt.net_guard.clearNetworkLog();
            return agent_script.HostResponse.success("{\"ok\":true}");
        },
        .network_log => {
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginArray();
            for (rt.net_guard.api_requests.items) |*req| {
                try req.writeJson(arena, &jws);
            }
            try jws.endArray();
            return agent_script.HostResponse.success(aw.written());
        },
        .ws_log => {
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginArray();
            for (rt.net_guard.ws_frames.items) |*frame| {
                try frame.writeJson(&jws);
            }
            try jws.endArray();
            return agent_script.HostResponse.success(aw.written());
        },
        .cookies => {
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginArray();
            var c_it = rt.session.cookie_jar.iterator();
            while (c_it.next()) |c| {
                try jws.beginObject();
                try jws.objectField("name");
                try jws.write(SafeString.wrap(c.name));
                try jws.objectField("value");
                try jws.write(SafeString.wrap(c.value));
                try jws.objectField("domain");
                try jws.write(SafeString.wrap(c.domain));
                try jws.objectField("path");
                try jws.write(SafeString.wrap(c.path));
                try jws.objectField("secure");
                try jws.write(c.secure);
                try jws.objectField("http_only");
                try jws.write(c.http_only);
                if (!c.same_site_default) {
                    try jws.objectField("same_site");
                    try jws.write(@tagName(c.same_site));
                }
                if (c.expires) |exp| {
                    if (std.math.isFinite(exp)) {
                        try jws.objectField("expires");
                        if (@trunc(exp) == exp and exp >= 0 and exp <= 9_007_199_254_740_991.0) {
                            try jws.write(@as(i64, @intFromFloat(exp)));
                        } else try jws.write(exp);
                    }
                }
                try jws.endObject();
            }
            try jws.endArray();
            return agent_script.HostResponse.success(aw.written());
        },
        .storage => {
            const st = try collectStorageSnapshot(arena, rt);
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginObject();
            try jws.objectField("local_storage");
            try writeKvMapJson(&jws, st.local_storage);
            try jws.objectField("session_storage");
            try writeKvMapJson(&jws, st.session_storage);
            try jws.endObject();
            return agent_script.HostResponse.success(aw.written());
        },
        .sink_hits => {
            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            if (rt.sink_observer) |obs| {
                try obs.writeSinkHitsJson(&jws);
            } else {
                try jws.beginArray();
                try jws.endArray();
            }
            return agent_script.HostResponse.success(aw.written());
        },
        .csp => {
            if (rt.activeFrame()) |frame| rpc_navigate.mergeFrameCspHeaders(rt, frame);
            var viols: std.ArrayList(domxss_runner.CspViolation) = .empty;
            if (rt.page_handle.frame()) |frame| rpc_navigate.collectCspViolationsRecursive(arena, frame, &viols);

            var aw: std.Io.Writer.Allocating = .init(arena);
            var jws: std.json.Stringify = .{ .writer = &aw.writer };
            try jws.beginObject();
            try jws.objectField("headers");
            try jws.beginArray();
            for (rt.net_guard.csp_headers.items) |h| {
                try jws.write(SafeString.wrap(h));
            }
            try jws.endArray();
            try jws.objectField("violations");
            try jws.beginArray();
            for (viols.items) |*v| {
                try v.writeJson(&jws);
            }
            try jws.endArray();
            try jws.endObject();
            return agent_script.HostResponse.success(aw.written());
        },
        .new_page => return rpc_browser_ops.handleNewPage(rt, arena, args_json),
        .pages,
        .switch_page,
        .close_page,
        .on_dialog,
        .dialogs,
        .back,
        .forward,
        .reload,
        .screenshot,
        .markdown,
        .set_files,
        .downloads,
        .set_cookie,
        .delete_cookies,
        .set_storage,
        .remove_storage,
        .clear_storage,
        .save_state,
        .load_state,
        .set_read_only,
        => return rpc_browser_ops.handleHostOp(rt, arena, op, args_json),
    }
}

fn writeKvMapJson(jws: *std.json.Stringify, entries: []const agent_script.KeyValue) !void {
    try jws.beginObject();
    for (entries) |kv| {
        try SafeString.writeObjectField(jws, kv.key);
        try jws.write(SafeString.wrap(kv.value));
    }
    try jws.endObject();
}

fn collectStorageSnapshot(arena: Allocator, rt: *WorkerRuntime) !agent_script.StorageSnapshot {
    const frame = rt.activeFrame() orelse return .{};
    const bucket = rt.session.storage_shed.get(frame.js.origin.key) orelse return .{};

    var local_list: std.ArrayList(agent_script.KeyValue) = .empty;
    var lit = bucket.local._data.iterator();
    while (lit.next()) |kv| {
        try local_list.append(arena, .{
            .key = try arena.dupe(u8, kv.key_ptr.*),
            .value = try arena.dupe(u8, kv.value_ptr.*),
        });
    }

    var sess_list: std.ArrayList(agent_script.KeyValue) = .empty;
    var sit = bucket.session._data.iterator();
    while (sit.next()) |kv| {
        try sess_list.append(arena, .{
            .key = try arena.dupe(u8, kv.key_ptr.*),
            .value = try arena.dupe(u8, kv.value_ptr.*),
        });
    }

    return .{
        .local_storage = local_list.items,
        .session_storage = sess_list.items,
    };
}

pub fn handleRunScript(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const req = agent_script.parseRunScriptParams(arena, params_json) catch |err| {
        const outcome = agent_script.ScriptExecOutcome.fromError(
            agent_script.validationErrorKind(err),
            agent_script.validationErrorMessage(err),
        );
        return try outcome.toJsonAlloc(rt.allocator);
    };

    const wd = rt.enterWatchdogScope(req.timeout_ms);
    defer wd.exit();

    try ensureScriptEnv(rt);
    const host_data = rt.script_host_data.?;
    host_data.deadline_ms = lp.datetime.milliTimestamp(.boot) + req.timeout_ms;
    defer if (rt.script_host_data) |hd| {
        hd.deadline_ms = 0;
    };

    const wrapped = agent_script.buildWrappedScript(arena, req.script, .{}) catch |err| {
        const outcome = agent_script.ScriptExecOutcome.fromError(
            agent_script.validationErrorKind(err),
            agent_script.validationErrorMessage(err),
        );
        return try outcome.toJsonAlloc(rt.allocator);
    };

    var env_parsed: ?agent_script.ParsedEnvelope = null;
    defer if (env_parsed) |*ep| ep.deinit(rt.allocator);

    var fallback_err_kind: ?agent_script.ErrorKind = null;
    var fallback_err_msg: []const u8 = "";

    const snap_opts: rpc_snapshot.SnapshotParams = .{
        .interactive_only = req.interactive_only,
        .max_bytes = @intCast(req.max_snapshot_bytes),
        .include_iframes = req.include_iframes,
    };

    var script_heap_oom = false;

    // Execute wrapped script in the isolated V8 script isolate.
    {
        rt.browser.http_client.heartbeat.enterWait();
        defer rt.browser.http_client.heartbeat.exitWait();

        var script_env = &rt.script_env.?;
        script_env.cancelTerminate();
        runner_hooks.watchdogResetEntry(&rt.app.watchdog, &rt.script_watchdog_entry, @max(req.timeout_ms, 500));
        rt.script_heartbeat.touch();
        defer {
            rt.script_heartbeat.disarm();
            runner_hooks.watchdogResetEntry(&rt.app.watchdog, &rt.script_watchdog_entry, null);
        }

        script_env.isolate.enter();
        defer script_env.isolate.exit();

        var hs: lp.js.HandleScope = undefined;
        hs.init(script_env.isolate);
        defer hs.deinit();

        const v8_ctx: *const v8.Context = @ptrCast(v8.v8__Global__Get(&rt.script_ctx, script_env.isolate.handle) orelse {
            fallback_err_kind = .permanent;
            fallback_err_msg = "script context unavailable";
            return try buildFinalScriptOutcome(rt, arena, snap_opts, req.include_trace, req.include_snapshot, null, fallback_err_kind, fallback_err_msg);
        });
        v8.v8__Context__Enter(v8_ctx);
        defer v8.v8__Context__Exit(v8_ctx);

        var try_catch: v8.TryCatch = undefined;
        v8.v8__TryCatch__CONSTRUCT(&try_catch, script_env.isolate.handle);
        defer v8.v8__TryCatch__DESTRUCT(&try_catch);

        const name_str = script_env.isolate.initStringHandle("zenith-agent-script.js") catch {
            fallback_err_kind = .permanent;
            fallback_err_msg = "script name allocation failed";
            return try buildFinalScriptOutcome(rt, arena, snap_opts, req.include_trace, req.include_snapshot, null, fallback_err_kind, fallback_err_msg);
        };
        const src_str = script_env.isolate.initStringHandle(wrapped) catch {
            fallback_err_kind = .permanent;
            fallback_err_msg = "script source allocation failed";
            return try buildFinalScriptOutcome(rt, arena, snap_opts, req.include_trace, req.include_snapshot, null, fallback_err_kind, fallback_err_msg);
        };

        var origin: v8.ScriptOrigin = undefined;
        v8.v8__ScriptOrigin__CONSTRUCT(&origin, name_str);
        var compiler_source: v8.ScriptCompilerSource = undefined;
        v8.v8__ScriptCompiler__Source__CONSTRUCT2(src_str, &origin, null, &compiler_source);
        defer v8.v8__ScriptCompiler__Source__DESTRUCT(&compiler_source);

        if (v8.v8__ScriptCompiler__Compile(v8_ctx, &compiler_source, v8.kNoCompileOptions, v8.kNoCacheNoReason)) |compiled| {
            if (v8.v8__Script__Run(compiled, v8_ctx)) |completion| {
                const promise: *const v8.Promise = @ptrCast(completion);
                const run_timer: std.Io.Timestamp = .now(lp.io, .boot);
                while (v8.v8__Promise__State(promise) == @as(c_uint, @intCast(v8.kPending))) {
                    script_env.performIsolateMicrotasks();
                    if (runner_hooks.watchdogIsFired(&rt.app.watchdog, &rt.script_watchdog_entry) or script_env.terminatePending()) break;
                    if (v8.v8__Promise__State(promise) != @as(c_uint, @intCast(v8.kPending))) break;
                    const elapsed: u32 = @intCast(run_timer.untilNow(lp.io, .boot).toMilliseconds());
                    if (elapsed >= req.timeout_ms) {
                        fallback_err_kind = .transient;
                        fallback_err_msg = "agent script timed out";
                        break;
                    }
                    // No host timer pending in bare context; break once microtasks settle.
                    break;
                }

                if (runner_hooks.watchdogIsFired(&rt.app.watchdog, &rt.script_watchdog_entry) or script_env.terminatePending()) {
                    const reason = script_env.terminate_reason.load();
                    script_env.cancelTerminate();
                    fallback_err_kind = .transient;
                    if (reason == .heap_limit) {
                        script_heap_oom = true;
                        fallback_err_msg = "agent script exceeded V8 heap limit";
                    } else {
                        fallback_err_msg = "agent script timed out (watchdog terminated)";
                    }
                } else {
                    const state: c_int = @intCast(v8.v8__Promise__State(promise));
                    if (state == v8.kFulfilled) {
                        if (v8.v8__Promise__Result(promise)) |res_val| {
                            const raw_env = readV8ValueSlice(arena, script_env.isolate.handle, v8_ctx, res_val);
                            env_parsed = try agent_script.parseWrappedEnvelope(rt.allocator, raw_env);
                        }
                    } else if (state == v8.kRejected) {
                        const rej_val = v8.v8__Promise__Result(promise);
                        fallback_err_msg = if (rej_val) |rv|
                            readV8ValueSlice(arena, script_env.isolate.handle, v8_ctx, rv)
                        else
                            "agent script promise rejected";
                        fallback_err_kind = agent_script.classifyError(fallback_err_msg, null);
                    } else if (fallback_err_kind == null) {
                        fallback_err_kind = .transient;
                        fallback_err_msg = "agent script promise did not settle";
                    }
                }
            } else if (runner_hooks.watchdogIsFired(&rt.app.watchdog, &rt.script_watchdog_entry) or script_env.terminatePending()) {
                const reason = script_env.terminate_reason.load();
                script_env.cancelTerminate();
                fallback_err_kind = .transient;
                if (reason == .heap_limit) {
                    script_heap_oom = true;
                    fallback_err_msg = "agent script exceeded V8 heap limit";
                } else {
                    fallback_err_msg = "agent script timed out (watchdog terminated)";
                }
            } else {
                fallback_err_msg = readV8TryCatchMessage(arena, script_env.isolate.handle, v8_ctx, &try_catch, "script execution failed");
                fallback_err_kind = agent_script.classifyError(fallback_err_msg, null);
            }
        } else {
            fallback_err_msg = readV8TryCatchMessage(arena, script_env.isolate.handle, v8_ctx, &try_catch, "script syntax error");
            fallback_err_kind = .permanent;
        }
    }

    if (script_heap_oom) {
        deinitScriptEnv(rt);
    }

    return try buildFinalScriptOutcome(rt, arena, snap_opts, req.include_trace, req.include_snapshot, if (env_parsed) |*ep| ep else null, fallback_err_kind, fallback_err_msg);
}

fn readV8ValueSlice(arena: Allocator, isolate: *v8.Isolate, ctx: *const v8.Context, val: *const v8.Value) []const u8 {
    const str = v8.v8__Value__ToString(val, ctx) orelse return "";
    const len = v8.v8__String__Utf8Length(str, isolate);
    if (len <= 0) return "";
    const buf = arena.alloc(u8, @intCast(len)) catch return "";
    const n = v8.v8__String__WriteUtf8(str, isolate, buf.ptr, buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
    return buf[0..n];
}

fn readV8TryCatchMessage(
    arena: Allocator,
    isolate: *v8.Isolate,
    ctx: *const v8.Context,
    try_catch: *const v8.TryCatch,
    default_msg: []const u8,
) []const u8 {
    if (v8.v8__TryCatch__Exception(try_catch)) |exc| {
        const s = readV8ValueSlice(arena, isolate, ctx, exc);
        if (s.len > 0) return s;
    }
    return default_msg;
}

fn buildFinalScriptOutcome(
    rt: *WorkerRuntime,
    arena: Allocator,
    snap_opts: rpc_snapshot.SnapshotParams,
    include_trace: bool,
    include_snapshot: bool,
    env_parsed: ?*const agent_script.ParsedEnvelope,
    fallback_err_kind: ?agent_script.ErrorKind,
    fallback_err_msg: []const u8,
) ![]u8 {
    const snap_text: []const u8 = if (include_snapshot)
        (if (rpc_snapshot.captureSnapshotAndCache(rt, arena, snap_opts) catch null) |s| s.content else "")
    else
        "";

    var logs_slices: []const []const u8 = &.{};
    if (env_parsed) |ep| {
        const tmp = try arena.alloc([]const u8, ep.logs.len);
        for (ep.logs, 0..) |l, i| tmp[i] = l;
        logs_slices = tmp;
    }

    const console_out = try arena.alloc(agent_script.PageConsoleRecord, rt.page_console.entries.items.len);
    for (rt.page_console.entries.items, 0..) |e, i| {
        console_out[i] = .{
            .level = e.level,
            .source = e.source,
            .text = e.text,
            .url = e.url,
            .line = e.line,
            .timestamp = e.timestamp,
        };
    }

    const mut_out = try arena.alloc(agent_script.MutatingBlockedRecord, rt.net_guard.mutating_blocked.items.len);
    for (rt.net_guard.mutating_blocked.items, 0..) |*m, i| {
        const hdrs = try arena.alloc(agent_script.KeyValue, m.headers.len);
        for (m.headers, 0..) |h, j| hdrs[j] = .{ .key = h.name, .value = h.value };
        mut_out[i] = .{
            .method = m.method,
            .url = m.url,
            .content_type = m.content_type,
            .headers = hdrs,
            .body_snippet = m.body_snippet,
            .source = m.source,
        };
    }

    const dialogs_out = try rt.browser_ops.toDialogRecords(arena);
    const downloads_out = try rt.browser_ops.toDownloadRecords(arena);

    var outcome = agent_script.ScriptExecOutcome{
        .ok = if (env_parsed) |ep| ep.ok else false,
        .include_trace = include_trace,
        .include_snapshot = include_snapshot,
        .result_json = if (env_parsed) |ep| ep.result_json else "null",
        .logs = logs_slices,
        .page_console = console_out,
        .mutating_blocked = mut_out,
        .snapshot = snap_text,
        .dialogs = dialogs_out,
        .downloads = downloads_out,
        .error_kind = if (env_parsed) |ep| ep.error_kind else fallback_err_kind,
        .error_message = if (env_parsed) |ep| ep.error_message else fallback_err_msg,
    };

    if (include_trace) {
        var cap_reqs: std.ArrayList(agent_script.CapturedRequest) = .empty;
        for (rt.net_guard.api_requests.items) |*req| {
            const req_hdrs = try arena.alloc(agent_script.KeyValue, req.request_headers.len);
            for (req.request_headers, 0..) |h, i| req_hdrs[i] = .{ .key = h.name, .value = h.value };
            const resp_hdrs = try arena.alloc(agent_script.KeyValue, req.response_headers.len);
            for (req.response_headers, 0..) |h, i| resp_hdrs[i] = .{ .key = h.name, .value = h.value };
            try cap_reqs.append(arena, .{
                .method = req.method,
                .url = req.url,
                .status = req.status,
                .content_type = req.content_type,
                .resource_type = req.resource_type,
                .request_headers = req_hdrs,
                .response_headers = resp_hdrs,
                .body_snippet = req.body_snippet,
                .rule = if (req.rule) |r| @tagName(r) else null,
                .failed = req.failed,
                .error_text = req.error_text,
            });
        }
        outcome.captured_requests = cap_reqs.items;

        var cookies_list: std.ArrayList(agent_script.CookieRecord) = .empty;
        var c_it = rt.session.cookie_jar.iterator();
        while (c_it.next()) |c| {
            try cookies_list.append(arena, .{
                .name = c.name,
                .value = c.value,
                .domain = c.domain,
                .path = c.path,
                .secure = c.secure,
                .http_only = c.http_only,
                .same_site = if (!c.same_site_default) @tagName(c.same_site) else "",
                .expires = c.expires,
            });
        }
        outcome.cookies = cookies_list.items;
        outcome.storage = try collectStorageSnapshot(arena, rt);

        var sinks_list: std.ArrayList(agent_script.SinkHit) = .empty;
        if (rt.sink_observer) |obs| {
            for (obs.sinkHits()) |h| {
                try sinks_list.append(arena, .{
                    .sink = h.sink,
                    .snippet = h.snippet,
                    .stack = h.stack,
                    .frame_id = h.frame_id,
                });
            }
        }
        outcome.sink_hits = sinks_list.items;

        const root_frame = rt.page_handle.frame();
        if (rt.activeFrame()) |af| {
            if (root_frame == null or af != root_frame.?) rpc_navigate.mergeFrameCspHeaders(rt, af);
        }
        if (root_frame) |frame| rpc_navigate.mergeFrameCspHeaders(rt, frame);
        var viols_raw: std.ArrayList(domxss_runner.CspViolation) = .empty;
        if (root_frame) |frame| rpc_navigate.collectCspViolationsRecursive(arena, frame, &viols_raw);
        const viols_out = try arena.alloc(agent_script.CspViolation, viols_raw.items.len);
        for (viols_raw.items, 0..) |v, i| {
            viols_out[i] = .{
                .directive = v.directive,
                .blocked_uri = v.blocked_uri,
                .sample = v.sample,
                .policy = v.policy,
            };
        }
        outcome.csp_headers = rt.net_guard.csp_headers.items;
        outcome.csp_violations = viols_out;

        const ws_frames_out = try arena.alloc(agent_script.WsFrame, rt.net_guard.ws_frames.items.len);
        for (rt.net_guard.ws_frames.items, 0..) |f, i| {
            ws_frames_out[i] = .{
                .url = f.url,
                .direction = @tagName(f.direction),
                .frame_type = @tagName(f.frame_type),
                .data = f.data,
                .truncated = f.truncated,
            };
        }
        outcome.ws_frames = ws_frames_out;
    }

    return try outcome.toJsonAlloc(rt.allocator);
}

const testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");
const RpcServer = @import("rpc_server.zig").RpcServer;

fn slowModuleTestHandler(req: *std.http.Server.Request) anyerror!void {
    const target = req.head.target;
    if (std.mem.eql(u8, target, "/")) {
        const body =
            \\<!doctype html><html><body>
            \\<script type="module">
            \\setTimeout(() => {
            \\  import('/lazy.js').catch((e) => { document.body.dataset.err = String(e); });
            \\}, 35);
            \\</script>
            \\</body></html>
        ;
        try req.respond(body, .{
            .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
        });
        return;
    }
    if (std.mem.eql(u8, target, "/lazy.js")) {
        const body = "import { tag } from '/dep-slow.js'; document.body.dataset.loaded = tag;\n";
        try req.respond(body, .{
            .extra_headers = &.{.{ .name = "content-type", .value = "application/javascript; charset=utf-8" }},
        });
        return;
    }
    if (std.mem.eql(u8, target, "/dep-slow.js")) {
        lp.io.sleep(.fromMilliseconds(90), .awake) catch {};
        const body = "export const tag = 'ok';\n";
        try req.respond(body, .{
            .extra_headers = &.{.{ .name = "content-type", .value = "application/javascript; charset=utf-8" }},
        });
        return;
    }
    try req.respond("not found", .{ .status = .not_found });
}

test "zenith.rpc_script: page.waitFor(ms) and page.waitFor(target) do not abort dynamic ES module transitive imports at 50ms slice boundary" {
    var srv_http = TestHTTPServer.init(slowModuleTestHandler, 0);
    var wg: lp.WaitGroup = .{};
    wg.start();
    const srv_thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &srv_http, &wg });
    wg.wait();
    defer {
        srv_http.stop();
        srv_thread.join();
        srv_http.deinit();
    }
    const port = srv_http.listener.?.socket.address.getPort();

    const sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-waitfor-mod-{d}.sock", .{std.c.getpid()}, 0);
    defer testing.allocator.free(sock_path);
    const rpc_srv = try RpcServer.init(testing.test_app, sock_path, 2, 0);
    defer rpc_srv.deinit();

    const create_resp = try rpc_srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.createContext\",\"params\":{\"allow_private_ip\":true,\"load_mode\":\"verify\"}}");
    defer rpc_srv.allocator.free(create_resp);
    const created_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, create_resp, .{});
    defer created_parsed.deinit();
    const ctx_id = created_parsed.value.object.get("result").?.object.get("context_id").?.string;

    {
        const script = try std.fmt.allocPrint(
            testing.allocator,
            "await page.goto(\"http://127.0.0.1:{d}/\", {{ waitMode: \"fast\" }});\nawait page.waitFor(450);\nreturn await page.evaluate(() => ({{ loaded: document.body.dataset.loaded || \"\", err: document.body.dataset.err || \"\" }}));",
            .{port},
        );
        defer testing.allocator.free(script);

        const req_line = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"Zenith.runScript\",\"params\":{{\"context_id\":\"{s}\",\"script\":{f},\"timeout_ms\":10000}}}}",
            .{ ctx_id, std.json.fmt(script, .{}) },
        );
        defer testing.allocator.free(req_line);

        const resp = try rpc_srv.handleLine(req_line);
        defer rpc_srv.allocator.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, resp, .{});
        defer parsed.deinit();

        const res = parsed.value.object.get("result").?.object;
        try testing.expectEqual(true, res.get("ok").?.bool);
        const val = res.get("result").?.object;
        try testing.expectString("", val.get("err").?.string);
        try testing.expectString("ok", val.get("loaded").?.string);
    }

    {
        const script = try std.fmt.allocPrint(
            testing.allocator,
            "await page.goto(\"http://127.0.0.1:{d}/\", {{ waitMode: \"fast\" }});\nawait page.waitFor(\"loc=css:body[data-loaded='ok']\", {{ timeoutMs: 2500 }});\nreturn await page.evaluate(() => ({{ loaded: document.body.dataset.loaded || \"\", err: document.body.dataset.err || \"\" }}));",
            .{port},
        );
        defer testing.allocator.free(script);

        const req_line = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"Zenith.runScript\",\"params\":{{\"context_id\":\"{s}\",\"script\":{f},\"timeout_ms\":10000}}}}",
            .{ ctx_id, std.json.fmt(script, .{}) },
        );
        defer testing.allocator.free(req_line);

        const resp = try rpc_srv.handleLine(req_line);
        defer rpc_srv.allocator.free(resp);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, resp, .{});
        defer parsed.deinit();

        const res = parsed.value.object.get("result").?.object;
        try testing.expectEqual(true, res.get("ok").?.bool);
        const val = res.get("result").?.object;
        try testing.expectString("", val.get("err").?.string);
        try testing.expectString("ok", val.get("loaded").?.string);
    }
}

test "zenith.rpc_script: heap-limit OOM recovery does not UAF script_host_data and keeps context usable" {
    const sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-heap-uaf-{d}.sock", .{std.c.getpid()}, 0);
    defer testing.allocator.free(sock_path);
    const rpc_srv = try RpcServer.init(testing.test_app, sock_path, 2, 0);
    defer rpc_srv.deinit();

    const create_resp = try rpc_srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.createContext\",\"params\":{\"allow_private_ip\":true,\"load_mode\":\"crawl\"}}");
    defer rpc_srv.allocator.free(create_resp);
    const created_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, create_resp, .{});
    defer created_parsed.deinit();
    const ctx_id = created_parsed.value.object.get("result").?.object.get("context_id").?.string;

    const oom_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"Zenith.runScript\",\"params\":{{\"context_id\":\"{s}\",\"script\":\"const a = []; while (true) {{ a.push(\\\"x\\\".repeat(1024 * 1024)); }}\",\"timeout_ms\":5000}}}}",
        .{ctx_id},
    );
    defer testing.allocator.free(oom_req);
    const oom_resp = try rpc_srv.handleLine(oom_req);
    defer rpc_srv.allocator.free(oom_resp);
    const oom_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, oom_resp, .{});
    defer oom_parsed.deinit();
    const oom_res = oom_parsed.value.object.get("result").?.object;
    try testing.expectEqual(false, oom_res.get("ok").?.bool);
    try testing.expectString("transient", oom_res.get("error_kind").?.string);

    const follow_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"Zenith.runScript\",\"params\":{{\"context_id\":\"{s}\",\"script\":\"return 21 * 2;\",\"timeout_ms\":3000}}}}",
        .{ctx_id},
    );
    defer testing.allocator.free(follow_req);
    const follow_resp = try rpc_srv.handleLine(follow_req);
    defer rpc_srv.allocator.free(follow_resp);
    const follow_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, follow_resp, .{});
    defer follow_parsed.deinit();
    const follow_res = follow_parsed.value.object.get("result").?.object;
    try testing.expectEqual(true, follow_res.get("ok").?.bool);
    try testing.expectEqual(@as(i64, 42), follow_res.get("result").?.integer);
}

test "zenith.rpc_script: horizontal scroll left/right, isolated stale-snapshot refresh, disabled waitFor, and ref fast-fail" {
    const Handler = struct {
        fn handle(req: *std.http.Server.Request) anyerror!void {
            const html =
                \\<!doctype html><html><body style="margin:0;width:3000px;height:600px">
                \\<button id="dis-role" disabled onclick="window.__hits.push('role-enabled')">EnableRole</button>
                \\<button id="dis-id" disabled onclick="window.__hits.push('id-enabled')">EnableId</button>
                \\<button id="dis-forever" disabled>DisForever</button>
                \\<button id="dis-hide" disabled>DisHide</button>
                \\<button id="dis-detach" disabled>DisDetach</button>
                \\<button id="swap-1" onclick="window.__hits.push('swap-1')">SwapDup</button>
                \\<button id="swap-2" style="display:none" onclick="window.__hits.push('swap-2')">SwapDup</button>
                \\<button id="remount-btn" onclick="window.__hits.push('old-remount')">OldRemount</button>
                \\<script>window.__hits = [];</script></body></html>
            ;
            try req.respond(html, .{ .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }} });
        }
    };

    var srv = TestHTTPServer.init(Handler.handle, 0);
    var wg: lp.WaitGroup = .{};
    wg.start();
    const srv_thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &srv, &wg });
    wg.wait();
    defer {
        srv.stop();
        srv_thread.join();
        srv.deinit();
    }
    const port = srv.listener.?.socket.address.getPort();

    const sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-scroll-stale-{d}.sock", .{std.c.getpid()}, 0);
    defer testing.allocator.free(sock_path);
    const rpc_srv = try RpcServer.init(testing.test_app, sock_path, 2, 0);
    defer rpc_srv.deinit();

    const create_resp = try rpc_srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.createContext\",\"params\":{\"allow_private_ip\":true,\"load_mode\":\"full\",\"viewport_width\":800,\"viewport_height\":600}}");
    defer rpc_srv.allocator.free(create_resp);
    const cp = try std.json.parseFromSlice(std.json.Value, testing.allocator, create_resp, .{});
    defer cp.deinit();
    const ctx_id = cp.value.object.get("result").?.object.get("context_id").?.string;

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/");
        \\const r = await page.scroll("right");
        \\const l = await page.scroll("left");
        \\const s1 = await page.snapshot();
        \\const disRef = s1.refs.find(x => x.name === "DisForever").ref;
        \\const t0 = Date.now();
        \\let refErr = "";
        \\try {{ await page.click(disRef, {{ timeoutMs: 1500, waitMs: 0 }}); }} catch (e) {{ refErr = e.code || e.message; }}
        \\const refElapsed = Date.now() - t0;
        \\await page.evaluate(() => setTimeout(() => {{ document.getElementById('dis-role').disabled = false; }}, 80));
        \\await page.click('loc=role:button[name="EnableRole"]', {{ timeoutMs: 2000, waitMs: 0 }});
        \\await page.snapshot();
        \\await page.evaluate(() => setTimeout(() => {{ document.getElementById('dis-id').disabled = false; }}, 80));
        \\await page.click('loc=id:dis-id', {{ timeoutMs: 2000, waitMs: 0 }});
        \\await page.snapshot();
        \\await page.evaluate(() => {{
        \\  document.getElementById('swap-1').style.display = 'none';
        \\  document.getElementById('swap-2').style.display = 'block';
        \\}});
        \\await page.click('loc=role:button[name="SwapDup"]', {{ timeoutMs: 2000, waitMs: 0 }});
        \\await page.snapshot();
        \\await page.evaluate(() => {{
        \\  const oldEl = document.getElementById('remount-btn');
        \\  const nxt = document.createElement('button');
        \\  nxt.id = 'remount-btn';
        \\  nxt.textContent = 'Remounted';
        \\  nxt.onclick = () => window.__hits.push('remount');
        \\  oldEl.replaceWith(nxt);
        \\}});
        \\await page.click('loc=id:remount-btn', {{ timeoutMs: 2000, waitMs: 0 }});
        \\await page.waitFor('loc=role:button[name="DisForever"]', {{ state: 'visible', timeoutMs: 1000 }});
        \\await page.evaluate(() => setTimeout(() => {{ document.getElementById('dis-hide').style.display = 'none'; }}, 80));
        \\await page.waitFor('loc=role:button[name="DisHide"]', {{ state: 'hidden', timeoutMs: 2000 }});
        \\await page.evaluate(() => setTimeout(() => {{ document.getElementById('dis-detach').remove(); }}, 80));
        \\await page.waitFor('loc=role:button[name="DisDetach"]', {{ state: 'detached', timeoutMs: 2000 }});
        \\return {{ rx: r.scroll_x, lx: l.scroll_x, refErr, refElapsed, hits: await page.evaluate(() => window.__hits.join(',')) }};
    , .{port});
    defer testing.allocator.free(script);

    const req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"Zenith.runScript\",\"params\":{{\"context_id\":\"{s}\",\"script\":{f},\"timeout_ms\":15000}}}}",
        .{ ctx_id, std.json.fmt(script, .{}) },
    );
    defer testing.allocator.free(req);
    const resp = try rpc_srv.handleLine(req);
    defer rpc_srv.allocator.free(resp);
    const rp = try std.json.parseFromSlice(std.json.Value, testing.allocator, resp, .{});
    defer rp.deinit();
    const res = rp.value.object.get("result").?.object;
    try testing.expectEqual(true, res.get("ok").?.bool);
    const val = res.get("result").?.object;
    try testing.expectEqual(@as(i64, 800), val.get("rx").?.integer);
    try testing.expectEqual(@as(i64, 0), val.get("lx").?.integer);
    try testing.expectString("element_not_interactable", val.get("refErr").?.string);
    try testing.expect(val.get("refElapsed").?.integer < 500);
    try testing.expectString("role-enabled,id-enabled,swap-2,remount", val.get("hits").?.string);
}

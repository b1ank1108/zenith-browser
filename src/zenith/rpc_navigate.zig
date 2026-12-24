const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const WorkerRuntime = context_pool.WorkerRuntime;
const parseParams = context_pool.parseParams;
const net_guard_mod = @import("net_guard.zig");
const runner_hooks = @import("runner_hooks.zig");
const domxss_runner = @import("domxss_runner.zig");

const Element = @import("../browser/webapi/Element.zig");
const TreeWalker = @import("../browser/webapi/TreeWalker.zig");
const EventManagerBase = @import("../browser/EventManagerBase.zig");
const SafeString = @import("../server/cdp/SafeString.zig");

const Allocator = std.mem.Allocator;

// ── Shared Navigation Helper ─────────────────────────────────────────────────

pub const NavigateOutcome = struct {
    ok: bool,
    nav_failed: bool,
    frame: *lp.Frame,
};

pub fn navigateToUrl(
    rt: *WorkerRuntime,
    arena: Allocator,
    raw_url: []const u8,
    wait_mode: []const u8,
    timeout_ms: u32,
    reset_capture: bool,
    preset_window_name: ?[]const u8,
    preset_referer: ?[]const u8,
) !NavigateOutcome {
    const wd = rt.enterWatchdogScope(timeout_ms +| 3000);
    defer wd.exit();

    if (reset_capture) {
        rt.net_guard.resetCapture();
        rt.resetRoutes();
        rt.browser_ops.resetDialogs();
        rt.page_console.clear();
        if (rt.sink_observer) |obs| obs.resetForNavigation();
        rt.browser.http_client.cache.maintenance(lp.datetime.timestamp(.real));
    }

    rt.clearLastSnapshot();
    rt.snapshot_generation += 1;

    const handle = rt.activePageHandle();
    if (preset_window_name) |wname| {
        if (handle.frame()) |cur| {
            cur.window.setName(wname) catch {};
        }
    }

    const url_z = try arena.dupeSentinel(u8, raw_url, 0);
    const encoded_url = try lp.URL.resolveNavigation(arena, url_z, .{});

    const frame_id = handle.frame_id;
    var nav_failed = false;
    rt.session.initiateRootNavigation(frame_id, encoded_url, .{
        .reason = .address_bar,
        .kind = .{ .push = null },
        .referer = preset_referer,
    }) catch |err| {
        if (err == error.ExecutionTerminated or rt.browser.env.terminatePending()) {
            return error.ExecutionTerminated;
        }
        nav_failed = true;
    };

    if (preset_window_name) |wname| {
        if (rt.session.pendingOrLivePage(frame_id)) |pending| {
            pending.frame.window.setName(wname) catch {};
        }
    }

    const wait_until: lp.Config.WaitUntil = if (std.ascii.eqlIgnoreCase(wait_mode, "fast"))
        .domcontentloaded
    else if (std.ascii.eqlIgnoreCase(wait_mode, "spa"))
        .settled
    else
        .load;

    if (!nav_failed) {
        var runner = rt.session.runner(.{});
        const wait_res = if (wait_until == .settled)
            runner_hooks.waitForSpaSettled(&runner, frame_id, timeout_ms)
        else
            runner.waitForFrameResult(frame_id, timeout_ms, .{ .until = wait_until });
        _ = wait_res catch |err| switch (err) {
            error.WaitDeadlineExceeded, error.Timeout => {},
            error.ExecutionTerminated => return error.ExecutionTerminated,
            else => {
                if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
                nav_failed = true;
            },
        };
    }

    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;

    rt.session.processDestroyQueues();
    const frame = rt.activeFrame() orelse return error.FrameClosed;

    // Merge document HTTP + <meta> CSP policies into net_guard.csp_headers.
    mergeFrameCspHeaders(rt, frame);

    const nav = rt.session.navigationFor(frame);
    for (nav._entries.items) |entry| {
        if (entry.url()) |entry_url| {
            rt.recordRoute(entry_url);
        }
    }
    rt.recordRoute(frame.url);

    const status = frame._http_status orelse 0;
    const ok = !nav_failed and (frame._last_navigate_error == null or status > 0);
    return .{ .ok = ok, .nav_failed = nav_failed, .frame = frame };
}

pub fn mergeFrameCspHeaders(rt: *WorkerRuntime, frame: *lp.Frame) void {
    for (frame.httpMetadata().headers) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "content-security-policy")) {
            rt.net_guard.appendCspHeader(hdr.value) catch {};
        }
    }
    for (frame.csp.rawPolicies()) |raw| {
        rt.net_guard.appendCspHeader(raw) catch {};
    }
}

pub fn collectCspViolationsRecursive(arena: Allocator, frame: *lp.Frame, out: *std.ArrayList(domxss_runner.CspViolation)) void {
    for (frame.csp.violations()) |v| {
        out.append(arena, .{
            .directive = arena.dupe(u8, v.directive) catch continue,
            .blocked_uri = arena.dupe(u8, v.blocked_uri) catch continue,
            .sample = arena.dupe(u8, v.sample) catch continue,
            .policy = arena.dupe(u8, v.policy) catch continue,
        }) catch {};
    }
    for (frame.child_frames.items) |child| {
        collectCspViolationsRecursive(arena, child, out);
    }
    if (frame == &frame.page.frame) {
        for (frame.page.popups.items) |popup_id| {
            if (popup_id == frame._frame_id) continue;
            if (frame._session.livePage(popup_id)) |popup_page| {
                collectCspViolationsRecursive(arena, &popup_page.frame, out);
            }
        }
    }
}

// ── Method 4: Zenith.navigate ────────────────────────────────────────────────

pub const RpcTimings = struct {
    rt: *WorkerRuntime,
    start_us: u64,
    network_wait_us: u64 = 0,
    parse_us: u64 = 0,
    js_exec_us: u64 = 0,
    idle_wait_us: u64 = 0,
    previous_hook: @FieldType(lp.Session, "cancel_hook"),
    last: ?Sample = null,

    pub const Boundary = enum { dispatch, tick, finish };

    const Sample = struct {
        boundary: Boundary,
        wall_us: u64,
        cpu_us: u64,
        network: bool,
        responses: usize,
        task_id: u32,
        next_task_ms: ?u64,
        foreground: bool,
        background: bool,

        fn now(rt: *WorkerRuntime, boundary: Boundary) Sample {
            const browser = rt.browser;
            const client = &browser.http_client;
            return .{
                .boundary = boundary,
                .wall_us = lp.datetime.microTimestamp(.boot),
                .cpu_us = lp.datetime.microTimestamp(.cpu_thread),
                .network = client.http_active != 0 or client.activity().pending or client.delayed_count != 0,
                .responses = rt.net_guard.api_requests.items.len,
                .task_id = browser.env.attribution.last_id,
                .next_task_ms = browser.msToNextTask(),
                .foreground = browser.foreground_task_posted.load(.acquire),
                .background = boundary == .tick and browser.hasBackgroundTasks(),
            };
        }
    };

    pub fn start(rt: *WorkerRuntime) RpcTimings {
        return .{
            .rt = rt,
            .start_us = lp.datetime.microTimestamp(.boot),
            .previous_hook = rt.session.cancel_hook,
        };
    }

    // Runner polls cancellation once per tick. Preserve the caller's decision
    // and let Runner own the deadline, network polling and sleeps.
    pub fn observeTicks(self: *RpcTimings) void {
        self.rt.session.cancel_hook = .{ .context = self, .check = onTick };
    }

    fn onTick(ctx: *anyopaque) bool {
        const self: *RpcTimings = @ptrCast(@alignCast(ctx));
        self.sample(.tick);
        const hook = self.previous_hook orelse return false;
        return hook.check(hook.context);
    }

    pub fn stopTicks(self: *RpcTimings) void {
        self.rt.session.cancel_hook = self.previous_hook;
        self.sample(.finish);
    }

    pub fn sample(self: *RpcTimings, boundary: Boundary) void {
        const current = Sample.now(self.rt, boundary);
        defer self.last = current;
        const prev = self.last orelse return;
        const wall = current.wall_us - prev.wall_us;
        // The two clocks are read separately and have independent rounding.
        const cpu = @min(wall, current.cpu_us - prev.cpu_us);
        const responses = self.rt.net_guard.api_requests.items[prev.responses..];
        // Parser-blocking transfers may start and finish inside one tick.
        const transferred = for (responses) |response| {
            if (response.rule != .stub) break true;
        } else false;
        const between_ticks = prev.boundary == .tick and boundary == .tick;
        if (prev.network or current.network or transferred) {
            self.network_wait_us += wall - cpu;
        } else if (between_ticks and responses.len == 0 and current.next_task_ms != null and !prev.background) {
            // Runner can drain ready tasks and sleep for the next timer in the same tick.
            self.idle_wait_us += wall - cpu;
        }

        const parsing = @min(cpu, self.parseOverlap(prev.wall_us, current.wall_us));
        self.parse_us += parsing;
        const ready = prev.next_task_ms == 0 or prev.foreground;
        if (prev.boundary == .dispatch or ready or responses.len != 0 or current.task_id != prev.task_id) {
            self.js_exec_us += cpu - parsing;
        }
    }

    fn parseOverlap(self: *const RpcTimings, from: u64, to: u64) u64 {
        const frame = self.rt.activeFrame() orelse return 0;
        const perf = frame.window._performance;
        const nav = perf._navigation_timing orelse return 0;
        const begin = perf._time_origin + @as(u64, @intFromFloat(@round(nav._proto._response_end * std.time.us_per_ms)));
        const end = perf._time_origin + @as(u64, @intFromFloat(@round(nav._dom_interactive * std.time.us_per_ms)));
        return @min(to, end) -| @max(from, begin);
    }

    fn ms(us: u64) f64 {
        return @as(f64, @floatFromInt(us)) / std.time.us_per_ms;
    }

    pub fn write(self: *const RpcTimings, jws: *std.json.Stringify, serialize_start_us: u64) !void {
        const end_us = lp.datetime.microTimestamp(.boot);
        try jws.objectField("timings");
        try jws.write(.{
            .network_wait = ms(self.network_wait_us),
            .parse = ms(self.parse_us),
            .js_exec = ms(self.js_exec_us),
            .idle_wait = ms(self.idle_wait_us),
            .serialize = ms(end_us - serialize_start_us),
            .total = ms(end_us - self.start_us),
        });
    }
};

const NavigateParams = struct {
    context_id: []const u8 = "",
    url: []const u8,
    wait_mode: []const u8 = "balanced",
    timeout_ms: u32 = 12000,
    max_html_bytes: u32 = 524288,
    reset_capture: bool = true,
};

pub fn handleNavigate(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    var timings = RpcTimings.start(rt);
    const params = try parseParams(NavigateParams, arena, params_json);
    if (params.url.len == 0) return error.InvalidParams;

    const nav_out = blk: {
        timings.observeTicks();
        defer timings.stopTicks();
        break :blk try navigateToUrl(rt, arena, params.url, params.wait_mode, params.timeout_ms, params.reset_capture, null, null);
    };
    const frame = nav_out.frame;

    const html = try dumpHtml(arena, frame, params.max_html_bytes);
    const dom_assets = try collectDomAssets(arena, frame);
    const msg_info = collectMessageListeners(arena, frame);

    var csp_viols: std.ArrayList(domxss_runner.CspViolation) = .empty;
    collectCspViolationsRecursive(arena, frame, &csp_viols);

    // Merge route history from SinkObserver + WorkerRuntime
    if (rt.sink_observer) |obs| {
        for (obs.routeHistory()) |r| rt.recordRoute(r);
    }

    const status = frame._http_status orelse 0;
    const title = (try frame.getTitle()) orelse "";
    const fragment = lp.URL.getHash(frame.url);

    const serialize_start_us = lp.datetime.microTimestamp(.boot);
    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };

    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(nav_out.ok);
    try jws.objectField("final_url");
    try jws.write(SafeString.wrap(frame.url));
    try jws.objectField("fragment");
    try jws.write(SafeString.wrap(fragment));
    try jws.objectField("status");
    try jws.write(status);
    try jws.objectField("title");
    try jws.write(SafeString.wrap(title));
    try jws.objectField("html");
    try jws.write(SafeString.wrap(html));

    try jws.objectField("csp_headers");
    try jws.beginArray();
    for (rt.net_guard.csp_headers.items) |csp| {
        try jws.write(SafeString.wrap(csp));
    }
    try jws.endArray();

    try jws.objectField("has_message_listener");
    try jws.write(msg_info.has_listener);
    try jws.objectField("message_listener_sources");
    try jws.beginArray();
    for (msg_info.sources) |src| {
        try jws.write(SafeString.wrap(src));
    }
    try jws.endArray();

    try jws.objectField("links");
    try jws.beginArray();
    for (dom_assets.links) |link| {
        try jws.write(SafeString.wrap(link));
    }
    try jws.endArray();

    try jws.objectField("script_urls");
    try jws.beginArray();
    for (dom_assets.script_urls) |s| {
        try jws.write(SafeString.wrap(s));
    }
    try jws.endArray();

    try jws.objectField("forms");
    try jws.beginArray();
    for (dom_assets.forms) |f| {
        try jws.beginObject();
        try jws.objectField("action");
        try jws.write(SafeString.wrap(f.action));
        try jws.objectField("method");
        try jws.write(SafeString.wrap(f.method));
        try jws.objectField("inputs");
        try jws.beginArray();
        for (f.inputs) |inp| {
            try jws.write(SafeString.wrap(inp));
        }
        try jws.endArray();
        try jws.endObject();
    }
    try jws.endArray();

    try jws.objectField("api_requests");
    try jws.beginArray();
    for (rt.net_guard.api_requests.items) |*req| {
        try req.writeJson(arena, &jws);
    }
    try jws.endArray();

    try jws.objectField("mutating_blocked");
    try jws.beginArray();
    for (rt.net_guard.mutating_blocked.items) |*m| {
        try m.writeJson(arena, &jws);
    }
    try jws.endArray();

    try jws.objectField("sink_hits");
    if (rt.sink_observer) |obs| {
        try obs.writeSinkHitsJson(&jws);
    } else {
        try jws.beginArray();
        try jws.endArray();
    }

    try jws.objectField("csp_violations");
    try jws.beginArray();
    for (csp_viols.items) |*v| {
        try v.writeJson(&jws);
    }
    try jws.endArray();

    try jws.objectField("route_history");
    try jws.beginArray();
    for (rt.route_history.items) |route| {
        try jws.write(SafeString.wrap(route));
    }
    try jws.endArray();

    try timings.write(&jws, serialize_start_us);
    try jws.endObject();
    return try aw.toOwnedSlice();
}

// ── Method 5: Zenith.eval ────────────────────────────────────────────────────

const EvalParams = struct {
    context_id: []const u8 = "",
    expression: []const u8,
    timeout_ms: u32 = 5000,
};

pub const JsEvalOutcome = struct {
    ok: bool,
    value_json: []const u8,
    err_msg: []const u8,
};

pub fn evalInFrame(arena: Allocator, frame: *lp.Frame, expression: []const u8, timeout_ms: u32) !JsEvalOutcome {
    const expr_z = try arena.dupeSentinel(u8, expression, 0);

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    var try_catch: lp.js.TryCatch = undefined;
    try_catch.init(&ls.local);
    defer try_catch.deinit();

    const js_result = ls.local.compileAndRun(expr_z, null) catch |err| {
        if (err == error.ExecutionTerminated or frame.js.env.terminatePending()) {
            return error.ExecutionTerminated;
        }
        return .{
            .ok = false,
            .value_json = "null",
            .err_msg = try formatCaughtError(arena, &try_catch, err),
        };
    };

    if (frame.js.env.terminatePending()) return error.ExecutionTerminated;

    if (js_result.isPromise()) {
        const promise = js_result.toPromise();
        promise.markAsHandled();

        const PromiseSettled = struct {
            p: lp.js.Promise,
            pub fn met(self: @This()) !bool {
                return self.p.state() != .pending;
            }
        };
        var runner = frame._session.runner(.{});
        runner.waitUntil(frame._frame_id, timeout_ms, PromiseSettled{ .p = promise }) catch |err| {
            if (err == error.ExecutionTerminated or frame.js.env.terminatePending()) {
                return error.ExecutionTerminated;
            }
            return .{
                .ok = false,
                .value_json = "null",
                .err_msg = switch (err) {
                    error.Timeout => "promise timed out",
                    else => @errorName(err),
                },
            };
        };

        const settled = promise.result();
        if (promise.state() == .rejected) {
            const msg = settled.toStringSliceWithAlloc(arena) catch "promise rejected";
            return .{ .ok = false, .value_json = "null", .err_msg = msg };
        }
        return .{
            .ok = true,
            .value_json = try serializeJsValueJson(arena, settled),
            .err_msg = "",
        };
    }

    return .{
        .ok = true,
        .value_json = try serializeJsValueJson(arena, js_result),
        .err_msg = "",
    };
}

fn serializeJsValueJson(arena: Allocator, val: lp.js.Value) ![]const u8 {
    if (val.isUndefined() or val.isNull()) return "null";
    if (val.toJson(arena) catch null) |json_str| {
        if (json_str.len > 0) return json_str;
    }
    const text = val.toStringSliceWithAlloc(arena) catch return "null";
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.write(SafeString.wrap(text));
    return aw.written();
}

fn formatCaughtError(arena: Allocator, try_catch: *const lp.js.TryCatch, err: anyerror) ![]const u8 {
    const caught = try_catch.caughtOrError(arena, err);
    var aw: std.Io.Writer.Allocating = .init(arena);
    caught.format(&aw.writer) catch return @errorName(err);
    return aw.written();
}

pub fn handleEval(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(EvalParams, arena, params_json);
    const wd = rt.enterWatchdogScope(params.timeout_ms);
    defer wd.exit();

    const frame = rt.activeFrame() orelse return error.FrameClosed;
    const outcome = try evalInFrame(arena, frame, params.expression, params.timeout_ms);

    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };

    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(outcome.ok);
    try jws.objectField("value");
    try jws.beginWriteRaw();
    try jws.writer.writeAll(outcome.value_json);
    jws.endWriteRaw();
    try jws.objectField("error");
    try jws.write(SafeString.wrap(outcome.err_msg));
    try jws.endObject();

    return try aw.toOwnedSlice();
}

// ── DOM Asset Helpers ────────────────────────────────────────────────────────

pub const FormSnapshot = struct {
    action: []const u8,
    method: []const u8,
    inputs: []const []const u8,
};

pub const DomAssets = struct {
    links: []const []const u8,
    script_urls: []const []const u8,
    forms: []const FormSnapshot,
};

fn dumpHtml(arena: Allocator, frame: *lp.Frame, max_bytes: u32) ![]const u8 {
    const doc_node = frame.window._document.asNode();
    const state = lp.RenderTree.resolve(arena, doc_node, .{}, frame) catch return "";
    var aw: std.Io.Writer.Allocating = .init(arena);
    lp.dump.render(state, .{ .max_bytes = if (max_bytes > 0) max_bytes else null }, &aw.writer, frame) catch {};
    return aw.written();
}

pub fn collectDomAssets(arena: Allocator, frame: *lp.Frame) !DomAssets {
    const root = frame.window._document.asNode();
    const base = frame.base();

    var link_set: std.StringArrayHashMapUnmanaged(void) = .empty;
    var script_set: std.StringArrayHashMapUnmanaged(void) = .empty;
    var forms_list: std.ArrayList(FormSnapshot) = .empty;

    var tw = TreeWalker.Flat.init(root, .{ .frame = frame });
    while (tw.next()) |node| {
        const el = node.is(Element) orelse continue;
        switch (el.getTag()) {
            .a, .area => {
                if (el.getAttributeInterned("href")) |raw| {
                    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                    if (trimmed.len > 0) {
                        const resolved = lp.URL.resolve(arena, base, trimmed, .{ .encoding = frame.charset }) catch trimmed;
                        try link_set.put(arena, resolved, {});
                    }
                }
            },
            .script => {
                if (el.getAttributeInterned("src")) |raw| {
                    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                    if (trimmed.len > 0) {
                        const resolved = lp.URL.resolve(arena, base, trimmed, .{ .encoding = frame.charset }) catch trimmed;
                        try script_set.put(arena, resolved, {});
                    }
                }
            },
            .form => {
                if (el.is(Element.Html.Form)) |form| {
                    const raw_action = el.getAttributeInterned("action") orelse "";
                    const action = if (raw_action.len > 0)
                        (lp.URL.resolve(arena, base, raw_action, .{ .encoding = frame.charset }) catch raw_action)
                    else
                        frame.url;

                    const raw_method = form.getMethod();
                    const method_upper = try std.ascii.allocUpperString(arena, if (raw_method.len > 0) raw_method else "GET");

                    var input_set: std.StringArrayHashMapUnmanaged(void) = .empty;
                    if (form.getElements(frame)) |*elements_val| {
                        var elements = elements_val.*;
                        var it = elements.iterator();
                        while (it.next()) |ctrl| {
                            switch (ctrl.getTag()) {
                                .input => {
                                    if (ctrl.is(Element.Html.Input)) |inp| {
                                        if (inp._input_type == .submit or inp._input_type == .button or inp._input_type == .reset or inp._input_type == .image) continue;
                                    }
                                },
                                .textarea, .select => {},
                                else => continue,
                            }
                            const ctrl_name = ctrl.getName() orelse ctrl.getId() orelse continue;
                            if (ctrl_name.len == 0) continue;
                            try input_set.put(arena, ctrl_name, {});
                        }
                    } else |_| {}

                    try forms_list.append(arena, .{
                        .action = action,
                        .method = method_upper,
                        .inputs = input_set.keys(),
                    });
                }
            },
            else => {},
        }
    }

    return .{
        .links = link_set.keys(),
        .script_urls = script_set.keys(),
        .forms = forms_list.items,
    };
}

const MessageListenerInfo = struct {
    has_listener: bool,
    sources: []const []const u8,
};

fn collectMessageListenersInFrame(
    arena: Allocator,
    frame: *lp.Frame,
    has_listener: *bool,
    sources_map: *std.StringArrayHashMapUnmanaged(void),
) void {
    const target_key = @intFromPtr(frame.window.asEventTarget());
    if (frame.page_group.event_listeners.lookup.get(target_key)) |type_list| {
        var ls: lp.js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        for (type_list.items) |*tl| {
            if (!std.mem.eql(u8, tl.typ.str(), "message")) continue;
            var n = tl.list.first;
            while (n) |node| : (n = node.next) {
                const listener: *EventManagerBase.Listener = @alignCast(@fieldParentPtr("node", node));
                if (listener.removed) continue;
                if (listener.function == .handler and listener.function.handler == null) continue;
                has_listener.* = true;

                const src: ?[]const u8 = switch (listener.function) {
                    .value => |f| (lp.js.Value{ .local = &ls.local, .handle = @ptrCast(ls.local.toLocal(f).handle) }).toStringSliceWithAlloc(arena) catch null,
                    .object => |o| (lp.js.Value{ .local = &ls.local, .handle = @ptrCast(ls.local.toLocal(o).handle) }).toStringSliceWithAlloc(arena) catch null,
                    .handler => |maybe_h| if (maybe_h) |h| (lp.js.Value{ .local = &ls.local, .handle = @ptrCast(ls.local.toLocal(h).handle) }).toStringSliceWithAlloc(arena) catch null else null,
                    .handler_source => |s| s,
                };
                if (src) |s| {
                    const trimmed = std.mem.trim(u8, s, " \t\r\n");
                    if (trimmed.len > 0) {
                        const clipped = net_guard_mod.truncateSnippet(trimmed, 4096);
                        sources_map.put(arena, clipped, {}) catch {};
                    }
                }
            }
        }
    }

    for (frame.child_frames.items) |child| {
        collectMessageListenersInFrame(arena, child, has_listener, sources_map);
    }
    if (frame == &frame.page.frame) {
        for (frame.page.popups.items) |popup_id| {
            if (popup_id == frame._frame_id) continue;
            if (frame._session.livePage(popup_id)) |popup_page| {
                collectMessageListenersInFrame(arena, &popup_page.frame, has_listener, sources_map);
            }
        }
    }
}

fn collectMessageListeners(arena: Allocator, frame: *lp.Frame) MessageListenerInfo {
    var has_listener = false;
    var sources_map: std.StringArrayHashMapUnmanaged(void) = .empty;

    collectMessageListenersInFrame(arena, frame, &has_listener, &sources_map);

    return .{
        .has_listener = has_listener,
        .sources = sources_map.keys(),
    };
}

const testing = @import("../testing.zig");

test "zenith.rpc_navigate: collectMessageListenersInFrame walks child frames and filters removed/null handlers" {
    const session = testing.test_session;
    const prev_csp = session.csp_enforce;
    defer session.csp_enforce = prev_csp;
    session.csp_enforce = true;

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);
    frame.url = "https://app.example.test/";
    frame.origin = "https://app.example.test";
    try frame.js.setOrigin(frame.origin);

    {
        var ls: lp.js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        _ = try ls.local.exec(
            \\(() => {
            \\  const meta = document.createElement('meta');
            \\  meta.setAttribute('http-equiv', 'Content-Security-Policy');
            \\  meta.setAttribute('content', "script-src 'self'");
            \\  document.head.appendChild(meta);
            \\
            \\  const transient = function transientFn(e) { return e.data; };
            \\  window.addEventListener('message', transient);
            \\  window.removeEventListener('message', transient);
            \\
            \\  // Blocked inline onmessage compiles to null handler upon dispatch.
            \\  document.body.setAttribute('onmessage', 'window.__blocked = 1');
            \\  window.dispatchEvent(new MessageEvent('message', { data: 'x' }));
            \\
            \\  // Live listener inside a child iframe must be discovered recursively.
            \\  const ifr = document.createElement('iframe');
            \\  document.body.appendChild(ifr);
            \\  ifr.contentWindow.addEventListener('message', function childMsgHandler(ev) { return ev.data; });
            \\  return true;
            \\})()
        , null);
    }

    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    var has_listener = false;
    var sources_map: std.StringArrayHashMapUnmanaged(void) = .empty;
    collectMessageListenersInFrame(arena_inst.allocator(), frame, &has_listener, &sources_map);

    try testing.expect(has_listener);
    try testing.expectEqual(@as(usize, 1), sources_map.count());
    try testing.expect(std.mem.indexOf(u8, sources_map.keys()[0], "childMsgHandler") != null);
}

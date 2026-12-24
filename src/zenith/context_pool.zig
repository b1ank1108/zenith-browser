const std = @import("std");
const lp = @import("lightpanda");

const identity = @import("identity.zig");
const fingerprint = @import("fingerprint.zig");
const human_input = @import("human_input.zig");
const timezone_mod = @import("timezone.zig");
const net_guard_mod = @import("net_guard.zig");
const net_hooks = @import("net_hooks.zig");
const runner_hooks = @import("runner_hooks.zig");
const NetGuard = net_guard_mod.NetGuard;
const ResolveEntry = net_guard_mod.ResolveEntry;
const sink_observer_mod = @import("sink_observer.zig");
const sink_hooks = @import("sink_hooks.zig");
const SinkObserver = sink_observer_mod.SinkObserver;
const synthetic_events_mod = @import("synthetic_events.zig");
const LoadMode = synthetic_events_mod.LoadMode;
const snapshot_mod = @import("snapshot.zig");
const rpc_navigate = @import("rpc_navigate.zig");
const rpc_actions = @import("rpc_actions.zig");
const rpc_domxss = @import("rpc_domxss.zig");
const rpc_snapshot = @import("rpc_snapshot.zig");
const rpc_script = @import("rpc_script.zig");
const rpc_browser_ops = @import("rpc_browser_ops.zig");
const session_store = @import("session_store.zig");

const http = @import("../network/http.zig");
const Watchdog = @import("../Watchdog.zig");
const Cookie = @import("../browser/webapi/storage/Cookie.zig");
const SafeString = @import("../server/cdp/SafeString.zig");

const v8 = lp.js.v8;
const log = lp.log;
const Allocator = std.mem.Allocator;

pub const RpcError = struct {
    code: i32,
    kind: []const u8,
    message: []const u8,
    message_owned: bool = false,

    pub fn deinit(self: RpcError, allocator: Allocator) void {
        if (self.message_owned) {
            allocator.free(self.message);
        }
    }
};

pub const CallResult = union(enum) {
    ok: []u8,
    err: RpcError,

    pub fn deinit(self: CallResult, allocator: Allocator) void {
        switch (self) {
            .ok => |bytes| allocator.free(bytes),
            .err => |e| e.deinit(allocator),
        }
    }
};

pub const Method = enum {
    navigate,
    eval,
    discover_events,
    dispatch_action,
    run_dom_xss_probe,
    snapshot,
    snapshot_diff,
    run_script,
    set_read_only,
    save_state,
    load_state,
    new_page,
    pages,
    switch_page,
    close_page,
    console_logs,
};

const PendingCall = struct {
    method: Method,
    params_json: []const u8,
    done: bool = false,
    result: ?CallResult = null,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    node: std.DoublyLinkedList.Node = .{},
};

const ContextCookieParam = struct {
    name: []const u8 = "",
    value: []const u8 = "",
    domain: []const u8 = "",
    path: []const u8 = "/",
    url: []const u8 = "",
    secure: bool = false,
    http_only: bool = false,
    same_site: ?[]const u8 = null,
    expires: ?f64 = null,
};

pub const CreateContextParams = struct {
    user_agent: ?[]const u8 = null,
    accept_language: ?[]const u8 = null,
    mobile: bool = false,
    viewport_width: u32 = 1366,
    viewport_height: u32 = 768,
    proxy_url: ?[]const u8 = null,
    resolve_map: []const ResolveEntry = &.{},
    scope_hosts: []const []const u8 = &.{},
    allow_private_ip: bool = false,
    allow_mutating: bool = true,
    download_dir: ?[]const u8 = null,
    load_mode: []const u8 = "crawl",
    csp_enforce: bool = true,
    sink_observe: bool = true,
    ignore_cert_errors: bool = true,
    v8_max_heap_mb: ?u32 = null,
    watchdog_ms: ?u32 = null,
    timezone: ?[]const u8 = null,
    fingerprint_seed: ?u64 = null,
    input_mode: ?[]const u8 = null,
    headers: ?std.json.ArrayHashMap([]const u8) = null,
    header_origins: []const []const u8 = &.{},
    cookies: []const ContextCookieParam = &.{},
    init_scripts: []const []const u8 = &.{},
    response_rules: ?std.json.Value = null,
};

pub const MAX_INIT_SCRIPTS_BYTES: usize = 256 * 1024;

const ContextWorker = struct {
    pool: *ContextPool,
    context_id: []const u8,
    init_params_json: []const u8,

    // Startup handshake
    ready_mutex: std.Io.Mutex = .init,
    ready_cond: std.Io.Condition = .init,
    ready: bool = false,
    init_err: ?RpcError = null,

    // Command queue
    queue_mutex: std.Io.Mutex = .init,
    queue_cond: std.Io.Condition = .init,
    queue: std.DoublyLinkedList = .{},
    stop: bool = false,

    // Refcount for safe concurrent disposeContext
    refs: usize = 0,
    disposing: bool = false,
    drain_cond: std.Io.Condition = .init,

    thread: ?std.Thread = null,
};

pub const ContextPool = struct {
    app: *lp.App,
    allocator: Allocator,
    max_contexts: u32,
    process_tz: timezone_mod.ProcessTimezone,
    mutex: std.Io.Mutex = .init,
    next_id: u64 = 1,
    workers: std.StringHashMapUnmanaged(*ContextWorker) = .empty,

    pub fn init(app: *lp.App, max_contexts: u32) ContextPool {
        return .{
            .app = app,
            .allocator = app.allocator,
            .max_contexts = @max(max_contexts, 1),
            .process_tz = timezone_mod.ProcessTimezone.init(app.config.timezone()),
        };
    }

    pub fn deinit(self: *ContextPool) void {
        var to_stop: std.ArrayList(*ContextWorker) = .empty;
        defer to_stop.deinit(self.allocator);

        {
            self.mutex.lockUncancelable(lp.io);
            defer self.mutex.unlock(lp.io);

            var it = self.workers.valueIterator();
            while (it.next()) |w_ptr| {
                const w = w_ptr.*;
                w.disposing = true;
                to_stop.append(self.allocator, w) catch {};
            }
            self.workers.clearRetainingCapacity();

            for (to_stop.items) |w| {
                while (w.refs > 0) {
                    w.drain_cond.waitUncancelable(lp.io, &self.mutex);
                }
            }
        }

        for (to_stop.items) |w| {
            self.stopAndDestroyWorker(w);
        }

        self.mutex.lockUncancelable(lp.io);
        self.workers.deinit(self.allocator);
        self.mutex.unlock(lp.io);
    }

    pub fn activeCount(self: *ContextPool) usize {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        return self.workers.count();
    }

    pub fn createContext(self: *ContextPool, params_json: []const u8) CallResult {
        const worker = blk: {
            self.mutex.lockUncancelable(lp.io);
            defer self.mutex.unlock(lp.io);

            if (self.workers.count() >= self.max_contexts) {
                return .{ .err = .{
                    .code = -32001,
                    .kind = "transient",
                    .message = "max_contexts limit reached",
                } };
            }

            const id_num = self.next_id;
            self.next_id += 1;

            const context_id = std.fmt.allocPrint(self.allocator, "ctx-{d}", .{id_num}) catch {
                return .{ .err = .{ .code = -32000, .kind = "internal", .message = "out of memory" } };
            };

            const w = self.allocator.create(ContextWorker) catch {
                self.allocator.free(context_id);
                return .{ .err = .{ .code = -32000, .kind = "internal", .message = "out of memory" } };
            };
            w.* = .{
                .pool = self,
                .context_id = context_id,
                .init_params_json = params_json,
            };

            self.workers.put(self.allocator, context_id, w) catch {
                self.allocator.free(context_id);
                self.allocator.destroy(w);
                return .{ .err = .{ .code = -32000, .kind = "internal", .message = "out of memory" } };
            };
            break :blk w;
        };

        const thread = std.Thread.spawn(.{}, workerMain, .{worker}) catch {
            self.removeWorkerEntry(worker.context_id);
            self.allocator.free(worker.context_id);
            self.allocator.destroy(worker);
            return .{ .err = .{ .code = -32001, .kind = "transient", .message = "failed to spawn browser thread" } };
        };
        worker.thread = thread;

        // Wait for the browser isolate + session to finish initializing.
        {
            worker.ready_mutex.lockUncancelable(lp.io);
            defer worker.ready_mutex.unlock(lp.io);
            while (!worker.ready) {
                worker.ready_cond.waitUncancelable(lp.io, &worker.ready_mutex);
            }
        }

        if (worker.init_err) |init_err| {
            self.removeWorkerEntry(worker.context_id);
            if (worker.thread) |t| t.join();
            self.allocator.free(worker.context_id);
            self.allocator.destroy(worker);
            return .{ .err = init_err };
        }

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jws: std.json.Stringify = .{ .writer = &aw.writer };
        jws.beginObject() catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.objectField("context_id") catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.write(worker.context_id) catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.endObject() catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };

        const owned = aw.toOwnedSlice() catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "out of memory" } };
        return .{ .ok = owned };
    }

    pub fn disposeContext(self: *ContextPool, context_id: []const u8) CallResult {
        const worker = blk: {
            self.mutex.lockUncancelable(lp.io);
            defer self.mutex.unlock(lp.io);

            const kv = self.workers.fetchRemove(context_id) orelse {
                return .{ .err = .{
                    .code = -32002,
                    .kind = "context_not_found",
                    .message = "context not found",
                } };
            };
            const w = kv.value;
            w.disposing = true;
            while (w.refs > 0) {
                w.drain_cond.waitUncancelable(lp.io, &self.mutex);
            }
            break :blk w;
        };

        self.stopAndDestroyWorker(worker);

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jws: std.json.Stringify = .{ .writer = &aw.writer };
        jws.beginObject() catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.objectField("ok") catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.write(true) catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.objectField("rss_bytes") catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.write(readRssBytes()) catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };
        jws.endObject() catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "encode error" } };

        const owned = aw.toOwnedSlice() catch return .{ .err = .{ .code = -32000, .kind = "internal", .message = "out of memory" } };
        return .{ .ok = owned };
    }

    pub fn dispatch(self: *ContextPool, context_id: []const u8, method: Method, params_json: []const u8) CallResult {
        const worker = self.acquireWorker(context_id) orelse {
            return .{ .err = .{
                .code = -32002,
                .kind = "context_not_found",
                .message = "context not found",
            } };
        };
        defer self.releaseWorker(worker);

        var call = PendingCall{
            .method = method,
            .params_json = params_json,
        };

        {
            worker.queue_mutex.lockUncancelable(lp.io);
            defer worker.queue_mutex.unlock(lp.io);
            if (worker.stop) {
                return .{ .err = .{
                    .code = -32002,
                    .kind = "context_not_found",
                    .message = "context is shutting down",
                } };
            }
            worker.queue.append(&call.node);
            worker.queue_cond.signal(lp.io);
        }

        {
            call.mutex.lockUncancelable(lp.io);
            defer call.mutex.unlock(lp.io);
            while (!call.done) {
                call.cond.waitUncancelable(lp.io, &call.mutex);
            }
        }

        return call.result orelse .{ .err = .{
            .code = -32000,
            .kind = "internal",
            .message = "worker returned no result",
        } };
    }

    fn acquireWorker(self: *ContextPool, context_id: []const u8) ?*ContextWorker {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        const w = self.workers.get(context_id) orelse return null;
        if (w.disposing) return null;
        w.refs += 1;
        return w;
    }

    fn releaseWorker(self: *ContextPool, worker: *ContextWorker) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        worker.refs -= 1;
        if (worker.refs == 0 and worker.disposing) {
            worker.drain_cond.broadcast(lp.io);
        }
    }

    fn removeWorkerEntry(self: *ContextPool, context_id: []const u8) void {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        _ = self.workers.remove(context_id);
    }

    fn stopAndDestroyWorker(self: *ContextPool, worker: *ContextWorker) void {
        {
            worker.queue_mutex.lockUncancelable(lp.io);
            worker.stop = true;
            worker.queue_cond.signal(lp.io);
            worker.queue_mutex.unlock(lp.io);
        }
        if (worker.thread) |t| {
            t.join();
        }
        self.allocator.free(worker.context_id);
        self.allocator.destroy(worker);
    }
};

pub const MAX_CONSOLE_ENTRIES: usize = 512;
pub const MAX_CONSOLE_TEXT_BYTES: usize = 8 * 1024;

pub const ConsoleEntry = struct {
    level: []const u8,
    source: []const u8,
    text: []u8,
    url: []u8,
    line: u32,
    timestamp: u64,

    fn deinit(self: ConsoleEntry, allocator: Allocator) void {
        allocator.free(self.text);
        allocator.free(self.url);
    }
};

pub const PageConsoleState = struct {
    allocator: Allocator,
    entries: std.ArrayList(ConsoleEntry) = .empty,

    pub fn init(allocator: Allocator) PageConsoleState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PageConsoleState) void {
        self.clear();
        self.entries.deinit(self.allocator);
    }

    pub fn clear(self: *PageConsoleState) void {
        for (self.entries.items) |e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
    }

    pub fn append(
        self: *PageConsoleState,
        level: []const u8,
        source: []const u8,
        raw_text: []const u8,
        raw_url: []const u8,
        line: u32,
        timestamp: u64,
    ) !void {
        const clean_text = sink_observer_mod.truncateUtf8(raw_text, MAX_CONSOLE_TEXT_BYTES);
        const clean_url = sink_observer_mod.truncateUtf8(raw_url, 2048);
        const owned_text = try self.allocator.dupe(u8, clean_text);
        errdefer self.allocator.free(owned_text);
        const owned_url = try self.allocator.dupe(u8, clean_url);
        errdefer self.allocator.free(owned_url);

        if (self.entries.items.len >= MAX_CONSOLE_ENTRIES) {
            const oldest = self.entries.orderedRemove(0);
            oldest.deinit(self.allocator);
        }
        try self.entries.append(self.allocator, .{
            .level = level,
            .source = source,
            .text = owned_text,
            .url = owned_url,
            .line = line,
            .timestamp = timestamp,
        });
    }

    pub fn onRuntimeConsoleMessage(ctx: *anyopaque, event: *const lp.Notification.ConsoleMessage) anyerror!void {
        const self: *PageConsoleState = @ptrCast(@alignCast(ctx));
        var buf: [MAX_CONSOLE_TEXT_BYTES]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        for (event.values, 0..) |val, i| {
            if (i > 0) w.writeByte(' ') catch break;
            val.format(&w) catch break;
        }
        try self.append(@tagName(event.type), @tagName(event.source), w.buffered(), event.url orelse "", event.line orelse 0, event.timestamp);
    }

    pub fn onExceptionThrown(ctx: *anyopaque, event: *const lp.Notification.ExceptionThrown) anyerror!void {
        const self: *PageConsoleState = @ptrCast(@alignCast(ctx));
        var buf: [MAX_CONSOLE_TEXT_BYTES]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        const prefix = switch (event.kind) {
            .exception => "Uncaught ",
            .rejection => "Uncaught (in promise) ",
        };
        w.writeAll(prefix) catch {};
        event.value.format(&w) catch {};
        try self.append("error", @tagName(event.kind), w.buffered(), event.location.url, event.location.line, event.timestamp);
    }

    pub fn writeEntriesJson(self: *const PageConsoleState, jws: *std.json.Stringify, level_filter: ?[]const u8) !void {
        const filter = if (level_filter) |lf| std.mem.trim(u8, lf, " \t\r\n") else "";
        try jws.beginArray();
        for (self.entries.items) |e| {
            if (filter.len > 0 and !levelMatches(e.level, filter)) continue;
            try jws.beginObject();
            try jws.objectField("level");
            try jws.write(e.level);
            try jws.objectField("source");
            try jws.write(e.source);
            try jws.objectField("text");
            try jws.write(SafeString.wrap(e.text));
            try jws.objectField("url");
            try jws.write(SafeString.wrap(e.url));
            try jws.objectField("line");
            try jws.write(e.line);
            try jws.objectField("timestamp");
            try jws.write(e.timestamp);
            try jws.endObject();
        }
        try jws.endArray();
    }

    fn levelMatches(entry_level: []const u8, wanted: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(entry_level, wanted)) return true;
        if (std.ascii.eqlIgnoreCase(wanted, "warn") and std.ascii.eqlIgnoreCase(entry_level, "warning")) return true;
        return false;
    }
};

pub const WorkerRuntime = struct {
    app: *lp.App,
    allocator: Allocator,
    browser: *lp.Browser,
    session: *lp.Session,
    page_handle: lp.Session.PageHandle,
    active_page_id: ?u32 = null,
    browser_ops: rpc_browser_ops.BrowserOpsState,
    page_console: PageConsoleState,
    net_guard: *NetGuard,
    sink_observer: ?*SinkObserver,
    node_registry: lp.NodeRegistry,
    csp_enforce: bool,
    sink_observe: bool,
    load_mode: LoadMode,
    base_watchdog_ms: ?u32,
    poisoned: bool = false,
    route_history: std.ArrayList([]const u8) = .empty,

    // M3 cross-iframe snapshot cache
    snapshot_generation: u64 = 1,
    hydrated_for_generation: u64 = 0,
    last_snapshot: ?snapshot_mod.SnapshotResult = null,
    frame_map: std.StringHashMapUnmanaged(u32) = .empty,

    // M3 isolated V8 runtime for Zenith.runScript
    script_env: ?lp.js.Env = null,
    script_ctx: v8.Global = undefined,
    has_script_ctx: bool = false,
    script_host_data: ?*rpc_script.ScriptHostData = null,
    script_heartbeat: Watchdog.Heartbeat = .{},
    script_watchdog_entry: Watchdog.Entry = undefined,

    pub fn deinit(self: *WorkerRuntime) void {
        rpc_script.deinitScriptEnv(self);
        self.browser_ops.deinit();
        self.page_console.deinit();
        self.clearLastSnapshot();
        self.clearFrameMap();
        self.frame_map.deinit(self.allocator);
        for (self.route_history.items) |u| self.allocator.free(u);
        self.route_history.deinit(self.allocator);
        self.node_registry.deinit();
    }

    pub fn activePageHandle(self: *WorkerRuntime) lp.Session.PageHandle {
        if (self.active_page_id) |aid| {
            if (aid == self.page_handle.frame_id) {
                self.active_page_id = null;
            } else {
                if (self.session.livePage(aid)) |live| {
                    if (!live.destroying and !live.frame.window._closed) {
                        return .{ .session = self.session, .frame_id = aid };
                    }
                }
                self.active_page_id = null;
                self.clearLastSnapshot();
                self.clearFrameMap();
                self.snapshot_generation += 1;
            }
        }
        if (self.session.livePage(self.page_handle.frame_id)) |root_live| {
            if (!root_live.destroying and !root_live.frame.window._closed) return self.page_handle;
        }
        for (self.session.pages.items) |p| {
            if (p.replaces != null or p.destroying or p.frame.window._closed) continue;
            self.page_handle = .{ .session = self.session, .frame_id = p.frame._frame_id };
            return self.page_handle;
        }
        return self.page_handle;
    }

    pub fn activeFrame(self: *WorkerRuntime) ?*lp.Frame {
        return self.activePageHandle().frame();
    }

    pub fn clearLastSnapshot(self: *WorkerRuntime) void {
        if (self.last_snapshot) |*snap| {
            snap.deinit(self.allocator);
            self.last_snapshot = null;
        }
    }

    pub fn clearFrameMap(self: *WorkerRuntime) void {
        var it = self.frame_map.keyIterator();
        while (it.next()) |k| {
            self.allocator.free(k.*);
        }
        self.frame_map.clearRetainingCapacity();
    }

    pub fn putFrameMapping(self: *WorkerRuntime, label: []const u8, fid: u32) !void {
        if (self.frame_map.getPtr(label)) |ptr| {
            ptr.* = fid;
            return;
        }
        const key = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(key);
        try self.frame_map.put(self.allocator, key, fid);
    }

    pub fn findLiveFrameByIdStr(self: *WorkerRuntime, label: []const u8) ?*lp.Frame {
        const root = self.activeFrame() orelse return null;
        if (std.mem.eql(u8, label, "main")) return root;
        const target_fid = self.frame_map.get(label) orelse return null;
        return findFrameByNumericId(root, target_fid);
    }

    pub fn recoverAfterTermination(self: *WorkerRuntime) void {
        self.clearLastSnapshot();
        self.clearFrameMap();
        self.active_page_id = null;
        self.browser_ops.resetAll();
        self.page_console.clear();
        self.session.closeAllPages();
        self.browser.env.cancelTerminate();
        runner_hooks.watchdogClearFired(&self.app.watchdog, &self.browser.watchdog_entry);
        self.browser.http_client.heartbeat.touch();
        self.browser.env.memoryPressureNotification(.critical);
        if (self.sink_observer) |obs| obs.resetForNavigation();
        self.net_guard.resetCapture();
        self.resetRoutes();
        const new_page = self.session.createPage() catch {
            self.poisoned = true;
            return;
        };
        self.page_handle = new_page;
        self.snapshot_generation += 1;
    }

    pub fn recordRoute(self: *WorkerRuntime, url: []const u8) void {
        if (url.len == 0 or std.mem.eql(u8, url, "about:blank")) return;
        for (self.route_history.items) |existing| {
            if (std.mem.eql(u8, existing, url)) return;
        }
        if (self.route_history.items.len >= 256) return;
        const duped = self.allocator.dupe(u8, url) catch return;
        self.route_history.append(self.allocator, duped) catch {
            self.allocator.free(duped);
        };
    }

    pub fn resetRoutes(self: *WorkerRuntime) void {
        for (self.route_history.items) |u| self.allocator.free(u);
        self.route_history.clearRetainingCapacity();
    }

    pub fn enterWatchdogScope(self: *WorkerRuntime, call_timeout_ms: u32) runner_hooks.WatchdogScope {
        return runner_hooks.WatchdogScope.enter(
            &self.app.watchdog,
            &self.browser.watchdog_entry,
            &self.browser.http_client.heartbeat,
            self.base_watchdog_ms,
            call_timeout_ms,
        );
    }
};

fn findFrameByNumericId(root: *lp.Frame, target_fid: u32) ?*lp.Frame {
    if (root._frame_id == target_fid) return root;
    for (root.child_frames.items) |child| {
        if (findFrameByNumericId(child, target_fid)) |found| return found;
    }
    return null;
}

fn signalInitDone(worker: *ContextWorker, err: ?RpcError) void {
    worker.ready_mutex.lockUncancelable(lp.io);
    defer worker.ready_mutex.unlock(lp.io);
    worker.init_err = err;
    worker.ready = true;
    worker.ready_cond.signal(lp.io);
}

fn workerMain(worker: *ContextWorker) void {
    const app = worker.pool.app;
    const allocator = worker.pool.allocator;

    var init_arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer init_arena_inst.deinit();
    const init_arena = init_arena_inst.allocator();

    const params = parseParams(CreateContextParams, init_arena, worker.init_params_json) catch |err| {
        signalInitDone(worker, .{
            .code = -32602,
            .kind = "invalid_params",
            .message = std.fmt.allocPrint(allocator, "invalid createContext params: {s}", .{@errorName(err)}) catch "invalid params",
            .message_owned = true,
        });
        return;
    };

    const input_mode: human_input.Mode = if (params.input_mode) |raw_im| blk: {
        if (raw_im.len == 0) break :blk .auto;
        break :blk human_input.Mode.parse(raw_im) orelse {
            signalInitDone(worker, .{
                .code = -32602,
                .kind = "invalid_params",
                .message = "invalid input_mode (must be auto, fast, or human)",
            });
            return;
        };
    } else .auto;

    if (params.download_dir) |dl_dir| {
        if (std.mem.findScalar(u8, dl_dir, 0) != null) {
            signalInitDone(worker, .{
                .code = -32602,
                .kind = "invalid_params",
                .message = "download_dir contains NUL byte",
            });
            return;
        }
    }

    validateCookies(params.cookies) catch |err| {
        const msg = switch (err) {
            error.InvalidCookieSameSite => "invalid cookie same_site (must be strict, lax, or none; none requires secure=true)",
            error.InvalidCookieExpires => "invalid cookie expires timestamp",
        };
        signalInitDone(worker, .{
            .code = -32602,
            .kind = "invalid_params",
            .message = msg,
        });
        return;
    };

    const profile = identity.resolve(.{
        .user_agent = params.user_agent,
        .accept_language = params.accept_language,
        .mobile = params.mobile,
    }) catch |err| {
        signalInitDone(worker, .{
            .code = -32602,
            .kind = "invalid_params",
            .message = std.fmt.allocPrint(allocator, "invalid identity config: {s}", .{@errorName(err)}) catch "invalid identity",
            .message_owned = true,
        });
        return;
    };

    var init_scripts_total: usize = 0;
    for (params.init_scripts) |src| {
        if (std.mem.findScalar(u8, src, 0) != null) {
            signalInitDone(worker, .{
                .code = -32602,
                .kind = "invalid_params",
                .message = "init_scripts contains NUL byte",
            });
            return;
        }
        init_scripts_total = std.math.add(usize, init_scripts_total, src.len) catch {
            signalInitDone(worker, .{
                .code = -32602,
                .kind = "invalid_params",
                .message = "init_scripts exceeds 256 KiB limit",
            });
            return;
        };
        if (init_scripts_total > MAX_INIT_SCRIPTS_BYTES) {
            signalInitDone(worker, .{
                .code = -32602,
                .kind = "invalid_params",
                .message = "init_scripts exceeds 256 KiB limit",
            });
            return;
        }
    }

    const rules_json: ?[]const u8 = if (params.response_rules) |rv|
        std.json.Stringify.valueAlloc(init_arena, rv, .{}) catch {
            signalInitDone(worker, .{ .code = -32000, .kind = "internal", .message = "out of memory" });
            return;
        }
    else
        null;

    var extra_headers: std.ArrayList(http.Header) = .empty;
    if (params.headers) |hdr_map| {
        var it = hdr_map.map.iterator();
        while (it.next()) |entry| {
            extra_headers.append(init_arena, .{
                .name = entry.key_ptr.*,
                .value = entry.value_ptr.*,
            }) catch {};
        }
    }

    const net_guard = NetGuard.init(allocator, .{
        .resolve_map = params.resolve_map,
        .scope_hosts = params.scope_hosts,
        .allow_private_ip = params.allow_private_ip,
        .allow_mutating = params.allow_mutating,
        .proxy_url = params.proxy_url,
        .extra_headers = extra_headers.items,
        .header_origins = params.header_origins,
        .response_rules_json = rules_json,
    }) catch |err| {
        const is_invalid = err == error.InvalidResponseRules or err == error.InvalidParams;
        signalInitDone(worker, .{
            .code = if (is_invalid) -32602 else -32000,
            .kind = if (is_invalid) "invalid_params" else "internal",
            .message = std.fmt.allocPrint(allocator, "net_guard init failed: {s}", .{@errorName(err)}) catch "net_guard init failed",
            .message_owned = true,
        });
        return;
    };
    defer net_guard.deinit();

    var owned_init_scripts: std.ArrayList([]const u8) = .empty;
    defer {
        for (owned_init_scripts.items) |s| allocator.free(s);
        owned_init_scripts.deinit(allocator);
    }
    for (params.init_scripts) |src| {
        const duped = allocator.dupe(u8, src) catch {
            signalInitDone(worker, .{ .code = -32000, .kind = "internal", .message = "out of memory" });
            return;
        };
        owned_init_scripts.append(allocator, duped) catch {
            allocator.free(duped);
            signalInitDone(worker, .{ .code = -32000, .kind = "internal", .message = "out of memory" });
            return;
        };
    }

    const sink_observer: ?*SinkObserver = if (params.sink_observe)
        SinkObserver.initHeap(allocator, true) catch |err| {
            signalInitDone(worker, .{
                .code = -32000,
                .kind = "internal",
                .message = std.fmt.allocPrint(allocator, "sink_observer init failed: {s}", .{@errorName(err)}) catch "sink_observer init failed",
                .message_owned = true,
            });
            return;
        }
    else
        null;
    defer if (sink_observer) |obs| obs.destroy();

    const tz_lease = switch (worker.pool.process_tz.acquire(allocator, params.timezone)) {
        .ok => |lease| lease,
        .err => |e| {
            signalInitDone(worker, .{
                .code = -32602,
                .kind = "invalid_params",
                .message = e.message,
                .message_owned = e.owned,
            });
            return;
        },
    };
    defer worker.pool.process_tz.release(tz_lease);

    var browser: lp.Browser = undefined;
    browser.init(app, .{
        .env = .{ .v8_max_heap_mb = params.v8_max_heap_mb },
    }) catch |err| {
        signalInitDone(worker, .{
            .code = -32001,
            .kind = "transient",
            .message = std.fmt.allocPrint(allocator, "browser init failed: {s}", .{@errorName(err)}) catch "browser init failed",
            .message_owned = true,
        });
        return;
    };
    defer browser.deinit();

    timezone_mod.syncBrowser(&browser, tz_lease);

    const base_watchdog_ms: ?u32 = if (params.watchdog_ms) |w_ms|
        (if (w_ms == 0) null else w_ms)
    else
        app.config.watchdogMs();
    runner_hooks.watchdogSetTimeoutMs(&app.watchdog, &browser.watchdog_entry, base_watchdog_ms);

    identity.applyToClient(profile, &browser.http_client) catch |err| {
        signalInitDone(worker, .{
            .code = -32000,
            .kind = "internal",
            .message = std.fmt.allocPrint(allocator, "identity apply failed: {s}", .{@errorName(err)}) catch "identity apply failed",
            .message_owned = true,
        });
        return;
    };

    if (params.proxy_url) |proxy| {
        if (proxy.len > 0) {
            const proxy_z = init_arena.dupeSentinel(u8, proxy, 0) catch {
                signalInitDone(worker, .{ .code = -32000, .kind = "internal", .message = "out of memory" });
                return;
            };
            browser.http_client.changeProxy(proxy_z) catch |err| {
                signalInitDone(worker, .{
                    .code = -32602,
                    .kind = "invalid_params",
                    .message = std.fmt.allocPrint(allocator, "proxy config failed: {s}", .{@errorName(err)}) catch "proxy failed",
                    .message_owned = true,
                });
                return;
            };
        }
    }

    browser.http_client.setTlsVerify(!params.ignore_cert_errors) catch {};
    browser.http_client.net_guard = net_guard;
    defer browser.http_client.net_guard = null;
    net_hooks.initContextCache(&browser.http_client, 256, 12 * 1024 * 1024, true);

    browser.setViewportOverride(.{
        .width = if (params.viewport_width > 0) params.viewport_width else 1366,
        .height = if (params.viewport_height > 0) params.viewport_height else 768,
    });

    const notification = lp.Notification.init(allocator) catch |err| {
        signalInitDone(worker, .{
            .code = -32000,
            .kind = "internal",
            .message = std.fmt.allocPrint(allocator, "notification init failed: {s}", .{@errorName(err)}) catch "notification init failed",
            .message_owned = true,
        });
        return;
    };
    defer notification.deinit();

    const session = browser.newSession(notification) catch |err| {
        signalInitDone(worker, .{
            .code = -32000,
            .kind = "internal",
            .message = std.fmt.allocPrint(allocator, "session init failed: {s}", .{@errorName(err)}) catch "session init failed",
            .message_owned = true,
        });
        return;
    };
    defer browser.closeSession();

    const load_mode = LoadMode.parse(params.load_mode);
    session.load_resources = resolveLoadMode(params.load_mode);
    session.load_mode = load_mode;
    session.csp_enforce = params.csp_enforce;
    session.sink_observer = sink_observer;
    const fp_seed = params.fingerprint_seed orelse 0;
    if (fp_seed != 0) {
        fingerprint.setSeed(session, fp_seed);
    }
    session.zenith_input_mode = input_mode;
    defer session.sink_observer = null;
    if (sink_observer) |obs| {
        notification.register(.frame_navigated_within_document, obs, sink_hooks.onNavigatedWithinDocument) catch {};
    }
    defer if (sink_observer) |obs| {
        notification.unregister(.frame_navigated_within_document, obs);
    };
    session.zenith_init_scripts = owned_init_scripts.items;
    defer session.zenith_init_scripts = &.{};

    if (params.download_dir) |dl_dir| {
        if (dl_dir.len > 0) {
            session.download_behavior = .allow;
            session.download_path = session.arena.dupe(u8, dl_dir) catch {
                signalInitDone(worker, .{ .code = -32000, .kind = "internal", .message = "out of memory" });
                return;
            };
            session.download_events_enabled = true;
        }
    }

    loadCookies(session, params.cookies);

    const page_handle = session.createPage() catch |err| {
        signalInitDone(worker, .{
            .code = -32000,
            .kind = "internal",
            .message = std.fmt.allocPrint(allocator, "page init failed: {s}", .{@errorName(err)}) catch "page init failed",
            .message_owned = true,
        });
        return;
    };

    var rt = WorkerRuntime{
        .app = app,
        .allocator = allocator,
        .browser = &browser,
        .session = session,
        .page_handle = page_handle,
        .browser_ops = rpc_browser_ops.BrowserOpsState.init(allocator),
        .page_console = PageConsoleState.init(allocator),
        .net_guard = net_guard,
        .sink_observer = sink_observer,
        .node_registry = lp.NodeRegistry.init(allocator),
        .csp_enforce = params.csp_enforce,
        .sink_observe = params.sink_observe,
        .load_mode = load_mode,
        .base_watchdog_ms = base_watchdog_ms,
    };
    defer rt.deinit();

    notification.register(.frame_destroyed, &rt.node_registry, lp.NodeRegistry.onFrameDestroyed) catch {};
    defer notification.unregister(.frame_destroyed, &rt.node_registry);
    notification.register(.javascript_dialog_opening, &rt.browser_ops, rpc_browser_ops.BrowserOpsState.onDialogOpening) catch {};
    defer notification.unregister(.javascript_dialog_opening, &rt.browser_ops);
    notification.register(.download_will_begin, &rt.browser_ops, rpc_browser_ops.BrowserOpsState.onDownloadWillBegin) catch {};
    defer notification.unregister(.download_will_begin, &rt.browser_ops);
    notification.register(.download_progress, &rt.browser_ops, rpc_browser_ops.BrowserOpsState.onDownloadProgress) catch {};
    defer notification.unregister(.download_progress, &rt.browser_ops);
    notification.register(.runtime_console_message, &rt.page_console, PageConsoleState.onRuntimeConsoleMessage) catch {};
    defer notification.unregister(.runtime_console_message, &rt.page_console);
    notification.register(.exception_thrown, &rt.page_console, PageConsoleState.onExceptionThrown) catch {};
    defer notification.unregister(.exception_thrown, &rt.page_console);
    notification.register(.http_request_fail, net_guard, net_hooks.onRequestFail) catch {};
    defer notification.unregister(.http_request_fail, net_guard);

    _ = init_arena_inst.reset(.free_all);

    signalInitDone(worker, null);

    while (true) {
        browser.http_client.heartbeat.disarm();

        const call: *PendingCall = blk: {
            worker.queue_mutex.lockUncancelable(lp.io);
            defer worker.queue_mutex.unlock(lp.io);

            while (worker.queue.first == null and !worker.stop) {
                worker.queue_cond.waitUncancelable(lp.io, &worker.queue_mutex);
            }
            if (worker.stop and worker.queue.first == null) {
                return;
            }
            const node = worker.queue.popFirst().?;
            break :blk @fieldParentPtr("node", node);
        };

        browser.http_client.heartbeat.touch();
        const res = executeCall(&rt, call.method, call.params_json);
        session.processDestroyQueues();

        {
            call.mutex.lockUncancelable(lp.io);
            call.result = res;
            call.done = true;
            call.cond.signal(lp.io);
            call.mutex.unlock(lp.io);
        }
    }
}

fn resolveLoadMode(mode: []const u8) lp.Config.LoadResources {
    if (std.ascii.eqlIgnoreCase(mode, "full")) {
        return .{
            .image = true,
            .iframe = true,
            .worker = true,
            .stylesheet = true,
            .beacon = true,
            .media = true,
        };
    }
    if (std.ascii.eqlIgnoreCase(mode, "verify")) {
        return .{
            .iframe = true,
            .worker = true,
            .stylesheet = true,
            .beacon = true,
        };
    }
    return .{
        .iframe = true,
        .beacon = true,
    };
}

fn validateCookies(cookies: []const ContextCookieParam) error{ InvalidCookieSameSite, InvalidCookieExpires }!void {
    for (cookies) |c| {
        if (c.name.len == 0) continue;
        const parsed_same_site: ?Cookie.SameSite = if (c.same_site) |raw_ss| blk: {
            const trimmed = std.mem.trim(u8, raw_ss, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            break :blk Cookie.SameSite.parse(trimmed) orelse return error.InvalidCookieSameSite;
        } else null;
        if (parsed_same_site == .none and !c.secure) return error.InvalidCookieSameSite;
        if (c.expires) |exp| {
            if (!std.math.isFinite(exp)) return error.InvalidCookieExpires;
        }
    }
}

fn loadCookies(session: *lp.Session, cookies: []const ContextCookieParam) void {
    if (cookies.len == 0) return;
    const jar = &session.cookie_jar;
    const now = lp.datetime.timestamp(.real);
    const now_f: f64 = @floatFromInt(now);

    for (cookies) |c| {
        if (c.name.len == 0) continue;
        if (c.expires) |exp| {
            if (exp <= now_f) continue;
        }
        const raw_domain: []const u8 = if (c.domain.len > 0)
            c.domain
        else if (c.url.len > 0)
            lp.URL.getHostname(c.url)
        else
            continue;
        if (raw_domain.len == 0) continue;

        const parsed_same_site: ?Cookie.SameSite = if (c.same_site) |raw_ss| blk: {
            const trimmed = std.mem.trim(u8, raw_ss, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            break :blk Cookie.SameSite.parse(trimmed);
        } else null;

        var arena = std.heap.ArenaAllocator.init(jar.allocator);
        const a = arena.allocator();
        const name = a.dupe(u8, c.name) catch {
            arena.deinit();
            continue;
        };
        const value = a.dupe(u8, c.value) catch {
            arena.deinit();
            continue;
        };
        const domain = std.ascii.allocLowerString(a, raw_domain) catch {
            arena.deinit();
            continue;
        };
        const path = a.dupe(u8, if (c.path.len > 0) c.path else "/") catch {
            arena.deinit();
            continue;
        };
        const cookie: Cookie = .{
            .arena = arena,
            .name = name,
            .value = value,
            .domain = domain,
            .path = path,
            .expires = c.expires,
            .secure = c.secure,
            .http_only = c.http_only,
            .same_site = parsed_same_site orelse .lax,
            .same_site_default = parsed_same_site == null,
        };
        jar.add(cookie, now, true) catch |err| {
            log.warn(.app, "zenith cookie add failed", .{ .name = c.name, .err = err });
        };
    }
}

fn executeCall(rt: *WorkerRuntime, method: Method, params_json: []const u8) CallResult {
    if (rt.poisoned) {
        return .{ .err = .{
            .code = -32003,
            .kind = "stalled",
            .message = "context poisoned after unrecoverable termination; dispose and recreate",
        } };
    }

    var arena_inst = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const res = switch (method) {
        .navigate => rpc_navigate.handleNavigate(rt, arena, params_json),
        .eval => rpc_navigate.handleEval(rt, arena, params_json),
        .discover_events => rpc_actions.handleDiscoverEvents(rt, arena, params_json),
        .dispatch_action => rpc_actions.handleDispatchAction(rt, arena, params_json),
        .run_dom_xss_probe => rpc_domxss.handleRunDomXssProbe(rt, arena, params_json),
        .snapshot => rpc_snapshot.handleSnapshot(rt, arena, params_json),
        .snapshot_diff => rpc_snapshot.handleSnapshotDiff(rt, arena, params_json),
        .run_script => rpc_script.handleRunScript(rt, arena, params_json),
        .set_read_only => handleSetReadOnly(rt, arena, params_json),
        .save_state => handleSaveState(rt, arena, params_json),
        .load_state => handleLoadState(rt, arena, params_json),
        .new_page => rpc_browser_ops.handleNewPageRpc(rt, arena, params_json),
        .pages => rpc_browser_ops.handlePagesRpc(rt, arena),
        .switch_page => rpc_browser_ops.handleSwitchPageRpc(rt, arena, params_json),
        .close_page => rpc_browser_ops.handleClosePageRpc(rt, arena, params_json),
        .console_logs => handleConsoleLogs(rt, arena, params_json),
    };

    if (res) |bytes| {
        if (rt.browser.env.terminatePending()) {
            rt.allocator.free(bytes);
            const rpc_err = classifyRuntimeError(rt, error.ExecutionTerminated);
            rt.recoverAfterTermination();
            return .{ .err = rpc_err };
        }
        return .{ .ok = bytes };
    } else |err| {
        const rpc_err = classifyRuntimeError(rt, err);
        if (rpc_err.code == -32003 or rpc_err.code == -32004 or rt.browser.env.terminatePending()) {
            rt.recoverAfterTermination();
        }
        return .{ .err = rpc_err };
    }
}

fn classifyRuntimeError(rt: *WorkerRuntime, err: anyerror) RpcError {
    const reason = rt.browser.env.terminate_reason.load();
    if (reason == .heap_limit or rt.browser.env.heap_report_requested.load(.acquire)) {
        return .{
            .code = -32004,
            .kind = "heap_limit",
            .message = "V8 heap limit exceeded",
        };
    }
    if (reason == .stalled or runner_hooks.watchdogIsFired(&rt.app.watchdog, &rt.browser.watchdog_entry) or err == error.ExecutionTerminated or rt.browser.env.terminatePending()) {
        return .{
            .code = -32003,
            .kind = "stalled",
            .message = "JavaScript execution stalled",
        };
    }
    return switch (err) {
        error.InvalidParams,
        error.InvalidPath,
        error.InvalidStateJson,
        error.UnsupportedStateVersion,
        error.FileTooLarge,
        error.MissingField,
        error.UnexpectedToken,
        error.SyntaxError,
        error.InvalidNumber,
        error.Overflow,
        => .{
            .code = -32602,
            .kind = "invalid_params",
            .message = std.fmt.allocPrint(rt.allocator, "invalid params: {s}", .{@errorName(err)}) catch "invalid params",
            .message_owned = true,
        },
        error.Timeout,
        error.WaitDeadlineExceeded,
        error.OperationTimedout,
        => .{
            .code = -32001,
            .kind = "transient",
            .message = "operation timed out",
        },
        else => .{
            .code = -32000,
            .kind = "internal",
            .message = std.fmt.allocPrint(rt.allocator, "internal error: {s}", .{@errorName(err)}) catch "internal error",
            .message_owned = true,
        },
    };
}

const ConsoleLogsParams = struct {
    clear: bool = false,
    level: ?[]const u8 = null,
};

fn handleConsoleLogs(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(ConsoleLogsParams, arena, params_json);
    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("entries");
    try rt.page_console.writeEntriesJson(&jws, params.level);
    try jws.endObject();
    if (params.clear) rt.page_console.clear();
    return try aw.toOwnedSlice();
}

const SetReadOnlyParams = struct {
    read_only: bool,
};

fn handleSetReadOnly(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(SetReadOnlyParams, arena, params_json);
    rt.net_guard.allow_mutating = !params.read_only;

    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("allow_mutating");
    try jws.write(rt.net_guard.allow_mutating);
    try jws.endObject();
    return try aw.toOwnedSlice();
}

const StateFileParams = struct {
    path: []const u8,
};

fn formatStateResult(allocator: Allocator, path: []const u8, counts: session_store.StateCounts) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("path");
    try jws.write(path);
    try jws.objectField("cookies");
    try jws.write(counts.cookies);
    try jws.objectField("origins");
    try jws.write(counts.origins);
    try jws.endObject();
    return try aw.toOwnedSlice();
}

fn handleSaveState(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(StateFileParams, arena, params_json);
    const counts = try session_store.saveStateToFile(rt.session, rt.allocator, params.path);
    return try formatStateResult(rt.allocator, params.path, counts);
}

fn handleLoadState(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(StateFileParams, arena, params_json);
    const counts = try session_store.loadStateFromFile(rt.session, rt.allocator, params.path);
    return try formatStateResult(rt.allocator, params.path, counts);
}

pub fn parseParams(comptime T: type, arena: Allocator, params_json: []const u8) !T {
    const trimmed = std.mem.trim(u8, params_json, &std.ascii.whitespace);
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "null")) {
        return std.json.parseFromSliceLeaky(T, arena, "{}", .{ .ignore_unknown_fields = true });
    }
    return std.json.parseFromSliceLeaky(T, arena, trimmed, .{ .ignore_unknown_fields = true });
}

/// Read resident set size in bytes from `/proc/self/statm` on Linux.
pub fn readRssBytes() u64 {
    var buf: [256]u8 = undefined;
    const fd = std.c.open("/proc/self/statm", .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return 0;
    defer _ = std.c.close(fd);

    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return 0;

    const line = std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
    var it = std.mem.tokenizeScalar(u8, line, ' ');
    _ = it.next() orelse return 0; // total program size
    const resident_str = it.next() orelse return 0;
    const resident_pages = std.fmt.parseInt(u64, resident_str, 10) catch return 0;
    return resident_pages * std.heap.page_size_min;
}

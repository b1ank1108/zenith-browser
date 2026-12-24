const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const WorkerRuntime = context_pool.WorkerRuntime;
const parseParams = context_pool.parseParams;
const agent_script = @import("agent_script.zig");
const runner_hooks = @import("runner_hooks.zig");
const rpc_navigate = @import("rpc_navigate.zig");
const rpc_actions = @import("rpc_actions.zig");
const session_store = @import("session_store.zig");

const Element = @import("../browser/webapi/Element.zig");
const History = @import("../browser/webapi/History.zig");
const Cookie = @import("../browser/webapi/storage/Cookie.zig");
const SafeString = @import("../server/cdp/SafeString.zig");
const file_input = @import("../server/file_input.zig");

const Allocator = std.mem.Allocator;

pub const MAX_DIALOG_RECORDS: usize = 512;
pub const MAX_DOWNLOAD_RECORDS: usize = 256;

const DialogRule = struct {
    accept: bool,
    prompt_text: ?[]u8 = null,

    fn deinit(self: DialogRule, allocator: Allocator) void {
        if (self.prompt_text) |pt| allocator.free(pt);
    }
};

const DialogRecordOwned = struct {
    dialog_type: []u8,
    message: []u8,
    url: []u8,
    accepted: bool,
    prompt_text: []u8,

    fn deinit(self: DialogRecordOwned, allocator: Allocator) void {
        allocator.free(self.dialog_type);
        allocator.free(self.message);
        allocator.free(self.url);
        allocator.free(self.prompt_text);
    }
};

const DownloadRecordOwned = struct {
    guid: []u8,
    url: []u8,
    filename: []u8,
    path: []u8,
    received_bytes: u64,
    total_bytes: u64,
    state: []u8,

    fn deinit(self: DownloadRecordOwned, allocator: Allocator) void {
        allocator.free(self.guid);
        allocator.free(self.url);
        allocator.free(self.filename);
        allocator.free(self.path);
        allocator.free(self.state);
    }
};

pub const BrowserOpsState = struct {
    allocator: Allocator,
    default_dialog_rule: ?DialogRule = null,
    once_dialog_rules: std.ArrayList(DialogRule) = .empty,
    dialogs: std.ArrayList(DialogRecordOwned) = .empty,
    /// Retains the most recent prompt response text so `Notification.DialogResponse.prompt_text`
    /// outlives the synchronous `.javascript_dialog_opening` dispatch even past `MAX_DIALOG_RECORDS`.
    last_prompt_text: ?[]u8 = null,
    downloads: std.ArrayList(DownloadRecordOwned) = .empty,

    pub fn init(allocator: Allocator) BrowserOpsState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *BrowserOpsState) void {
        self.clearDialogRules();
        self.once_dialog_rules.deinit(self.allocator);
        self.resetDialogs();
        self.dialogs.deinit(self.allocator);
        if (self.last_prompt_text) |pt| {
            self.allocator.free(pt);
            self.last_prompt_text = null;
        }
        self.resetDownloads();
        self.downloads.deinit(self.allocator);
    }

    pub fn clearDialogRules(self: *BrowserOpsState) void {
        if (self.default_dialog_rule) |r| {
            r.deinit(self.allocator);
            self.default_dialog_rule = null;
        }
        for (self.once_dialog_rules.items) |r| r.deinit(self.allocator);
        self.once_dialog_rules.clearRetainingCapacity();
    }

    pub fn resetDialogs(self: *BrowserOpsState) void {
        for (self.dialogs.items) |d| d.deinit(self.allocator);
        self.dialogs.clearRetainingCapacity();
    }

    pub fn resetDownloads(self: *BrowserOpsState) void {
        for (self.downloads.items) |dl| dl.deinit(self.allocator);
        self.downloads.clearRetainingCapacity();
    }

    pub fn resetAll(self: *BrowserOpsState) void {
        self.clearDialogRules();
        self.resetDialogs();
        self.resetDownloads();
        if (self.last_prompt_text) |pt| {
            self.allocator.free(pt);
            self.last_prompt_text = null;
        }
    }

    pub fn setDialogRule(self: *BrowserOpsState, accept: bool, prompt_text: ?[]const u8, once: bool) !void {
        const owned_prompt: ?[]u8 = if (prompt_text) |pt| try self.allocator.dupe(u8, pt) else null;
        errdefer if (owned_prompt) |pt| self.allocator.free(pt);

        if (once) {
            try self.once_dialog_rules.append(self.allocator, .{
                .accept = accept,
                .prompt_text = owned_prompt,
            });
        } else {
            if (self.default_dialog_rule) |old| old.deinit(self.allocator);
            self.default_dialog_rule = .{
                .accept = accept,
                .prompt_text = owned_prompt,
            };
        }
    }

    pub fn onDialogOpening(ctx: *anyopaque, event: *const lp.Notification.JavascriptDialogOpening) anyerror!void {
        const self: *BrowserOpsState = @ptrCast(@alignCast(ctx));

        var popped_once: ?DialogRule = null;
        defer if (popped_once) |r| r.deinit(self.allocator);

        var accept: bool = undefined;
        var prompt_text_src: ?[]const u8 = null;

        if (self.once_dialog_rules.items.len > 0) {
            popped_once = self.once_dialog_rules.orderedRemove(0);
            accept = popped_once.?.accept;
            prompt_text_src = popped_once.?.prompt_text;
        } else if (self.default_dialog_rule) |rule| {
            accept = rule.accept;
            prompt_text_src = rule.prompt_text;
        } else if (std.mem.eql(u8, event.dialog_type, "alert")) {
            accept = true;
            prompt_text_src = null;
        } else {
            accept = false;
            prompt_text_src = null;
        }

        event.response.accept = accept;
        if (accept) {
            if (prompt_text_src) |pt| {
                const duped = try self.allocator.dupe(u8, pt);
                if (self.last_prompt_text) |old| self.allocator.free(old);
                self.last_prompt_text = duped;
                event.response.prompt_text = duped;
            } else {
                event.response.prompt_text = null;
            }
        } else {
            event.response.prompt_text = null;
        }

        if (self.dialogs.items.len < MAX_DIALOG_RECORDS) {
            const dtype = try self.allocator.dupe(u8, event.dialog_type);
            errdefer self.allocator.free(dtype);
            const msg = try self.allocator.dupe(u8, event.message);
            errdefer self.allocator.free(msg);
            const url = try self.allocator.dupe(u8, event.url);
            errdefer self.allocator.free(url);
            const pt_rec = try self.allocator.dupe(u8, if (accept) (prompt_text_src orelse "") else "");
            errdefer self.allocator.free(pt_rec);

            try self.dialogs.append(self.allocator, .{
                .dialog_type = dtype,
                .message = msg,
                .url = url,
                .accepted = accept,
                .prompt_text = pt_rec,
            });
        }
    }

    pub fn onDownloadWillBegin(ctx: *anyopaque, event: *const lp.Notification.DownloadWillBegin) anyerror!void {
        const self: *BrowserOpsState = @ptrCast(@alignCast(ctx));
        if (self.downloads.items.len >= MAX_DOWNLOAD_RECORDS) return;

        const guid = try self.allocator.dupe(u8, event.guid);
        errdefer self.allocator.free(guid);
        const url = try self.allocator.dupe(u8, event.url);
        errdefer self.allocator.free(url);
        const filename = try self.allocator.dupe(u8, event.suggested_filename);
        errdefer self.allocator.free(filename);
        const path = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(path);
        const state = try self.allocator.dupe(u8, "in_progress");
        errdefer self.allocator.free(state);

        try self.downloads.append(self.allocator, .{
            .guid = guid,
            .url = url,
            .filename = filename,
            .path = path,
            .received_bytes = 0,
            .total_bytes = 0,
            .state = state,
        });
    }

    pub fn onDownloadProgress(ctx: *anyopaque, event: *const lp.Notification.DownloadProgress) anyerror!void {
        const self: *BrowserOpsState = @ptrCast(@alignCast(ctx));
        var idx = self.downloads.items.len;
        while (idx > 0) {
            idx -= 1;
            const entry = &self.downloads.items[idx];
            if (!std.mem.eql(u8, entry.guid, event.guid)) continue;

            entry.received_bytes = event.received_bytes;
            entry.total_bytes = event.total_bytes;

            const next_state = try self.allocator.dupe(u8, @tagName(event.state));
            self.allocator.free(entry.state);
            entry.state = next_state;

            if (event.file_path) |fp| {
                const next_path = try self.allocator.dupe(u8, fp);
                self.allocator.free(entry.path);
                entry.path = next_path;
            }
            return;
        }
    }

    pub fn toDialogRecords(self: *const BrowserOpsState, arena: Allocator) ![]const agent_script.DialogRecord {
        const out = try arena.alloc(agent_script.DialogRecord, self.dialogs.items.len);
        for (self.dialogs.items, 0..) |d, i| {
            out[i] = .{
                .dialog_type = d.dialog_type,
                .message = d.message,
                .url = d.url,
                .accepted = d.accepted,
                .prompt_text = d.prompt_text,
            };
        }
        return out;
    }

    pub fn toDownloadRecords(self: *const BrowserOpsState, arena: Allocator) ![]const agent_script.DownloadRecord {
        const out = try arena.alloc(agent_script.DownloadRecord, self.downloads.items.len);
        for (self.downloads.items, 0..) |dl, i| {
            out[i] = .{
                .guid = dl.guid,
                .url = dl.url,
                .filename = dl.filename,
                .path = dl.path,
                .received_bytes = dl.received_bytes,
                .total_bytes = dl.total_bytes,
                .state = dl.state,
            };
        }
        return out;
    }
};

pub fn handleHostOp(
    rt: *WorkerRuntime,
    arena: Allocator,
    op: agent_script.HostOp,
    args_json: []const u8,
) !agent_script.HostResponse {
    return switch (op) {
        .pages => handlePages(rt, arena),
        .switch_page => handleSwitchPage(rt, arena, args_json),
        .close_page => handleClosePage(rt, arena, args_json),
        .on_dialog => handleOnDialog(rt, arena, args_json),
        .dialogs => handleDialogs(rt, arena),
        .back => handleHistoryTraverse(rt, arena, args_json, -1),
        .forward => handleHistoryTraverse(rt, arena, args_json, 1),
        .reload => handleReload(rt, arena, args_json),
        .screenshot => handleScreenshot(rt, arena, args_json),
        .markdown => handleMarkdown(rt, arena, args_json),
        .set_files => handleSetFiles(rt, arena, args_json),
        .downloads => handleDownloads(rt, arena),
        .set_cookie => handleSetCookie(rt, arena, args_json),
        .delete_cookies => handleDeleteCookies(rt, arena, args_json),
        .set_storage => handleSetStorage(rt, arena, args_json),
        .remove_storage => handleRemoveStorage(rt, arena, args_json),
        .clear_storage => handleClearStorage(rt, arena, args_json),
        .save_state => handleSaveStateOp(rt, arena, args_json),
        .load_state => handleLoadStateOp(rt, arena, args_json),
        .set_read_only => handleSetReadOnlyOp(rt, arena, args_json),
        else => agent_script.HostResponse.failure(.permanent, "unsupported_op", "operation not handled by browser_ops"),
    };
}

fn drainClosingPages(rt: *WorkerRuntime) void {
    while (rt.session._closing_pages.items.len > 0) {
        const progressed = rt.session.processQueuedNavigation() catch break;
        if (!progressed) break;
    }
    rt.session.processDestroyQueues();
}

fn formatPageId(arena: Allocator, frame_id: u32) ![]const u8 {
    return std.fmt.allocPrint(arena, "page-{d}", .{frame_id});
}

fn parsePageId(rt: *const WorkerRuntime, raw: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.mem.eql(u8, trimmed, "main") or std.mem.eql(u8, trimmed, "root")) {
        return rt.page_handle.frame_id;
    }
    const digits = if (std.mem.startsWith(u8, trimmed, "page-"))
        trimmed["page-".len..]
    else
        trimmed;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

fn handlePages(rt: *WorkerRuntime, arena: Allocator) !agent_script.HostResponse {
    drainClosingPages(rt);
    const active_id = rt.activePageHandle().frame_id;

    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginArray();
    for (rt.session.pages.items) |p| {
        if (p.replaces != null or p.destroying or p.frame.window._closed) continue;
        const fid = p.frame._frame_id;
        const pid = try formatPageId(arena, fid);
        const title = (p.frame.getTitle() catch null) orelse "";
        try jws.beginObject();
        try jws.objectField("id");
        try jws.write(pid);
        try jws.objectField("url");
        try jws.write(SafeString.wrap(p.frame.url));
        try jws.objectField("title");
        try jws.write(SafeString.wrap(title));
        try jws.objectField("is_active");
        try jws.write(fid == active_id);
        try jws.objectField("is_popup");
        try jws.write(p.script_opened);
        try jws.endObject();
    }
    try jws.endArray();
    return agent_script.HostResponse.success(aw.written());
}

const NewPageArgs = struct {
    url: ?[]const u8 = null,
    wait_mode: []const u8 = "balanced",
    timeout_ms: u32 = agent_script.DEFAULT_TIMEOUT_MS,
};

pub fn handleNewPage(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    drainClosingPages(rt);
    const args = parseParams(NewPageArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid newPage params");
    };

    const new_handle = try rt.session.createPage();
    rt.active_page_id = if (new_handle.frame_id == rt.page_handle.frame_id) null else new_handle.frame_id;
    rt.clearLastSnapshot();
    rt.clearFrameMap();
    rt.snapshot_generation += 1;

    var ok = true;
    var url: []const u8 = "about:blank";
    var title: []const u8 = "";
    var status: u16 = 0;

    if (args.url) |raw_url| {
        const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
        if (trimmed.len > 0) {
            const timeout_ms = agent_script.resolveTimeoutMs(args.timeout_ms).value;
            const nav_out = try rpc_navigate.navigateToUrl(rt, arena, trimmed, args.wait_mode, timeout_ms, false, null, null);
            ok = nav_out.ok;
            url = nav_out.frame.url;
            status = nav_out.frame._http_status orelse 0;
            title = (nav_out.frame.getTitle() catch null) orelse "";
        }
    } else if (new_handle.frame()) |f| {
        url = f.url;
        title = (f.getTitle() catch null) orelse "";
    }

    const pid = try formatPageId(arena, new_handle.frame_id);
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(ok);
    try jws.objectField("id");
    try jws.write(pid);
    try jws.objectField("url");
    try jws.write(SafeString.wrap(url));
    try jws.objectField("title");
    try jws.write(SafeString.wrap(title));
    try jws.objectField("status");
    try jws.write(status);
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

const PageIdArgs = struct {
    page_id: ?[]const u8 = null,
};

fn handleSwitchPage(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    drainClosingPages(rt);
    const args = parseParams(PageIdArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid switchPage params");
    };
    const raw_id = args.page_id orelse return agent_script.HostResponse.failure(.permanent, "invalid_params", "switchPage requires pageId");
    const target_id = parsePageId(rt, raw_id) orelse {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid pageId format");
    };

    var live = rt.session.livePage(target_id) orelse {
        return agent_script.HostResponse.failure(.permanent, "page_not_found", "page not found");
    };
    if (live.destroying or live.frame.window._closed) {
        return agent_script.HostResponse.failure(.permanent, "page_not_found", "page is closed");
    }

    if (live.frame._load_state != .complete and rt.browser.http_client.http_active != 0) {
        const wd = rt.enterWatchdogScope(6000);
        defer wd.exit();
        var runner = rt.session.runner(.{});
        _ = runner.waitForFrameResult(target_id, 3000, .{ .until = .load }) catch |err| switch (err) {
            error.ExecutionTerminated => return error.ExecutionTerminated,
            else => {},
        };
        if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
        drainClosingPages(rt);
        live = rt.session.livePage(target_id) orelse {
            return agent_script.HostResponse.failure(.permanent, "page_not_found", "page closed during load");
        };
        if (live.destroying or live.frame.window._closed) {
            return agent_script.HostResponse.failure(.permanent, "page_not_found", "page closed during load");
        }
    }

    rt.active_page_id = if (target_id == rt.page_handle.frame_id) null else target_id;
    rt.clearLastSnapshot();
    rt.clearFrameMap();
    rt.snapshot_generation += 1;

    const pid = try formatPageId(arena, target_id);
    const title = (live.frame.getTitle() catch null) orelse "";

    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("id");
    try jws.write(pid);
    try jws.objectField("url");
    try jws.write(SafeString.wrap(live.frame.url));
    try jws.objectField("title");
    try jws.write(SafeString.wrap(title));
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

fn findSurvivingPageId(rt: *const WorkerRuntime, closing: *const lp.Page) ?u32 {
    const closing_id = closing.frame._frame_id;
    for (rt.session.pages.items) |p| {
        if (p.replaces != null or p.destroying or p.frame.window._closed) continue;
        const fid = p.frame._frame_id;
        if (fid == closing_id) continue;
        if (std.mem.findScalar(u32, closing.popups.items, fid) != null) continue;
        return fid;
    }
    return null;
}

fn handleClosePage(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    drainClosingPages(rt);
    const args = parseParams(PageIdArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid closePage params");
    };

    const target_id: u32 = if (args.page_id) |raw| blk: {
        if (std.mem.trim(u8, raw, " \t\r\n").len == 0) break :blk rt.activePageHandle().frame_id;
        break :blk parsePageId(rt, raw) orelse {
            return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid pageId format");
        };
    } else rt.activePageHandle().frame_id;

    const live = rt.session.livePage(target_id) orelse {
        return agent_script.HostResponse.failure(.permanent, "page_not_found", "page not found");
    };
    if (live.destroying or live.frame.window._closed) {
        return agent_script.HostResponse.failure(.permanent, "page_not_found", "page already closed");
    }

    const prev_active_id = rt.activePageHandle().frame_id;
    const survivor_id = findSurvivingPageId(rt, live) orelse {
        return agent_script.HostResponse.failure(.permanent, "cannot_close_root", "cannot close the last remaining page");
    };

    if (target_id == rt.page_handle.frame_id) {
        rt.page_handle = .{ .session = rt.session, .frame_id = survivor_id };
    }

    rt.session.closePage(target_id);
    drainClosingPages(rt);

    if (prev_active_id == target_id or rt.active_page_id == target_id or rt.activePageHandle().frame() == null) {
        rt.active_page_id = null;
        rt.clearLastSnapshot();
        rt.clearFrameMap();
        rt.snapshot_generation += 1;
    } else if (rt.active_page_id == rt.page_handle.frame_id) {
        rt.active_page_id = null;
    }

    const active_id = rt.activePageHandle().frame_id;
    const closed_pid = try formatPageId(arena, target_id);
    const active_pid = try formatPageId(arena, active_id);

    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("closed_id");
    try jws.write(closed_pid);
    try jws.objectField("active_id");
    try jws.write(active_pid);
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

fn hostResponseToRpcAlloc(rt: *WorkerRuntime, resp: agent_script.HostResponse) ![]u8 {
    if (resp.ok) return try rt.allocator.dupe(u8, resp.value_json);
    if (std.mem.eql(u8, resp.error_code, "invalid_params")) return error.InvalidParams;
    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(false);
    try jws.objectField("error_kind");
    try jws.write(if (resp.error_kind) |k| k.asStr() else "permanent");
    try jws.objectField("error_code");
    try jws.write(SafeString.wrap(resp.error_code));
    try jws.objectField("error");
    try jws.write(SafeString.wrap(resp.error_message));
    try jws.endObject();
    return try aw.toOwnedSlice();
}

pub fn handleNewPageRpc(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    return try hostResponseToRpcAlloc(rt, try handleNewPage(rt, arena, params_json));
}

pub fn handlePagesRpc(rt: *WorkerRuntime, arena: Allocator) ![]u8 {
    const resp = try handlePages(rt, arena);
    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    try aw.writer.writeAll("{\"pages\":");
    try aw.writer.writeAll(resp.value_json);
    try aw.writer.writeByte('}');
    return try aw.toOwnedSlice();
}

pub fn handleSwitchPageRpc(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    return try hostResponseToRpcAlloc(rt, try handleSwitchPage(rt, arena, params_json));
}

pub fn handleClosePageRpc(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    return try hostResponseToRpcAlloc(rt, try handleClosePage(rt, arena, params_json));
}

const OnDialogArgs = struct {
    accept: bool = true,
    prompt_text: ?[]const u8 = null,
    once: bool = false,
    reset: bool = false,
};

fn handleOnDialog(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(OnDialogArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid onDialog params");
    };
    if (args.reset) {
        rt.browser_ops.clearDialogRules();
        return agent_script.HostResponse.success("{\"ok\":true,\"reset\":true}");
    }
    try rt.browser_ops.setDialogRule(args.accept, args.prompt_text, args.once);

    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("accept");
    try jws.write(args.accept);
    try jws.objectField("once");
    try jws.write(args.once);
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

fn handleDialogs(rt: *WorkerRuntime, arena: Allocator) !agent_script.HostResponse {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginArray();
    for (rt.browser_ops.dialogs.items) |d| {
        try jws.beginObject();
        try jws.objectField("type");
        try jws.write(SafeString.wrap(d.dialog_type));
        try jws.objectField("message");
        try jws.write(SafeString.wrap(d.message));
        try jws.objectField("url");
        try jws.write(SafeString.wrap(d.url));
        try jws.objectField("accepted");
        try jws.write(d.accepted);
        try jws.objectField("prompt_text");
        try jws.write(SafeString.wrap(d.prompt_text));
        try jws.endObject();
    }
    try jws.endArray();
    return agent_script.HostResponse.success(aw.written());
}

const NavControlArgs = struct {
    wait_mode: []const u8 = "balanced",
    timeout_ms: u32 = agent_script.DEFAULT_TIMEOUT_MS,
    ignore_cache: bool = false,
};

fn waitForNavigationSettle(rt: *WorkerRuntime, frame_id: u32, wait_mode: []const u8, timeout_ms: u32) !bool {
    const wait_until: lp.Config.WaitUntil = if (std.ascii.eqlIgnoreCase(wait_mode, "fast"))
        .domcontentloaded
    else if (std.ascii.eqlIgnoreCase(wait_mode, "spa"))
        .settled
    else
        .load;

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
            return false;
        },
    };
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    return true;
}

fn formatNavControlResult(arena: Allocator, ok: bool, moved: bool, frame: *lp.Frame) ![]const u8 {
    const title = (frame.getTitle() catch null) orelse "";
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(ok);
    try jws.objectField("moved");
    try jws.write(moved);
    try jws.objectField("url");
    try jws.write(SafeString.wrap(frame.url));
    try jws.objectField("status");
    try jws.write(frame._http_status orelse 0);
    try jws.objectField("title");
    try jws.write(SafeString.wrap(title));
    try jws.endObject();
    return aw.written();
}

fn finishNavControl(rt: *WorkerRuntime, arena: Allocator, nav_ok: bool) !agent_script.HostResponse {
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    drainClosingPages(rt);

    const after_frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "frame closed");
    rpc_navigate.mergeFrameCspHeaders(rt, after_frame);
    rt.recordRoute(after_frame.url);

    const status = after_frame._http_status orelse 0;
    const ok = nav_ok and (after_frame._last_navigate_error == null or status > 0);
    return agent_script.HostResponse.success(try formatNavControlResult(arena, ok, true, after_frame));
}

fn handleHistoryTraverse(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8, delta: i32) !agent_script.HostResponse {
    const args = parseParams(NavControlArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid history navigation params");
    };
    const timeout_ms = agent_script.resolveTimeoutMs(args.timeout_ms).value;
    const wd = rt.enterWatchdogScope(timeout_ms +| 3000);
    defer wd.exit();

    const handle = rt.activePageHandle();
    const frame = handle.frame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
    const nav = rt.session.navigationFor(frame);
    const target_s: i64 = @as(i64, @intCast(nav._index)) + @as(i64, delta);
    if (target_s < 0 or target_s >= @as(i64, @intCast(nav._entries.items.len))) {
        return agent_script.HostResponse.success(try formatNavControlResult(arena, false, false, frame));
    }

    const target_idx: usize = @intCast(target_s);
    const entry = nav._entries.items[target_idx];
    const entry_url = entry._url orelse return agent_script.HostResponse.failure(.permanent, "invalid_history_entry", "history entry has no URL");
    const url_z = try arena.dupeSentinel(u8, entry_url, 0);

    var nav_ok = true;
    if (entry.sameDocument(frame)) {
        {
            var ls: lp.js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();

            var caller: lp.js.Caller = undefined;
            caller.initWithContext(frame.js, ls.local.handle);
            defer caller.deinit();

            History.traverse(target_idx, frame) catch |err| {
                if (err == error.ExecutionTerminated or rt.browser.env.terminatePending()) return error.ExecutionTerminated;
                nav_ok = false;
            };
        }
        if (nav_ok) {
            const settle_ms = @min(timeout_ms, 200);
            const sync_budget_ms = @max(timeout_ms, 5000);
            rt.browser.http_client.setWaitDeadline(lp.datetime.milliTimestamp(.boot) + sync_budget_ms);
            defer rt.browser.http_client.setWaitDeadline(null);
            const timer: std.Io.Timestamp = .now(lp.io, .boot);
            var runner = rt.session.runner(.{});
            while (true) {
                const elapsed: u32 = @intCast(timer.untilNow(lp.io, .boot).toMilliseconds());
                if (elapsed >= settle_ms) break;
                const slice = @min(settle_ms - elapsed, 50);
                const ticked = runner.tickForFrame(handle.frame_id, slice, .{ .until = .done }) catch |err| switch (err) {
                    error.ExecutionTerminated => return error.ExecutionTerminated,
                    else => break,
                };
                if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
                rt.session.processDestroyQueues();
                switch (ticked) {
                    .done => break,
                    .ok => |next_ms| {
                        const sleep_ms = @min(slice, next_ms);
                        if (sleep_ms > 0) lp.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch {};
                    },
                }
            }
        }
    } else {
        rt.clearLastSnapshot();
        rt.snapshot_generation += 1;

        rt.session.initiateRootNavigation(handle.frame_id, url_z, .{
            .reason = .history,
            .kind = .{ .traverse = target_idx },
        }) catch |err| {
            if (err == error.ExecutionTerminated or rt.browser.env.terminatePending()) return error.ExecutionTerminated;
            nav_ok = false;
        };

        if (nav_ok) {
            nav_ok = try waitForNavigationSettle(rt, handle.frame_id, args.wait_mode, timeout_ms);
        }
    }

    return finishNavControl(rt, arena, nav_ok);
}

fn handleReload(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(NavControlArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid reload params");
    };
    const timeout_ms = agent_script.resolveTimeoutMs(args.timeout_ms).value;
    const wd = rt.enterWatchdogScope(timeout_ms +| 3000);
    defer wd.exit();

    const handle = rt.activePageHandle();
    const frame = handle.frame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");

    const reload_url = try arena.dupeSentinel(u8, frame.url, 0);
    const prev_nav = frame._navigated_options;
    const prev_body: ?[]const u8 = if (prev_nav) |p| (if (p.body) |b| try arena.dupe(u8, b) else null) else null;
    const prev_header: ?[:0]const u8 = if (prev_nav) |p| (if (p.header) |h| try arena.dupeSentinel(u8, h, 0) else null) else null;

    rt.clearLastSnapshot();
    rt.snapshot_generation += 1;

    var nav_ok = true;
    rt.session.initiateRootNavigation(handle.frame_id, reload_url, .{
        .reason = .address_bar,
        .kind = .reload,
        .force = args.ignore_cache,
        .method = if (prev_nav) |p| p.method else .GET,
        .body = prev_body,
        .header = prev_header,
    }) catch |err| {
        if (err == error.ExecutionTerminated or rt.browser.env.terminatePending()) return error.ExecutionTerminated;
        nav_ok = false;
    };

    if (nav_ok) {
        nav_ok = try waitForNavigationSettle(rt, handle.frame_id, args.wait_mode, timeout_ms);
    }
    return finishNavControl(rt, arena, nav_ok);
}

const ScreenshotArgs = struct {
    path: ?[]const u8 = null,
    full_page: bool = false,
    mode: []const u8 = "layout",
    base64: ?bool = null,
};

fn handleScreenshot(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(ScreenshotArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid screenshot params");
    };
    const mode: lp.screenshot.Mode = if (args.mode.len == 0 or std.ascii.eqlIgnoreCase(args.mode, "layout"))
        .layout
    else if (std.ascii.eqlIgnoreCase(args.mode, "reader"))
        .reader
    else
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "screenshot mode must be 'layout' or 'reader'");

    const out_path: []const u8 = args.path orelse "";
    if (std.mem.findScalar(u8, out_path, 0) != null) {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "screenshot path contains NUL byte");
    }

    const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
    defer frame.resetLocalArena();

    const state = try lp.RenderTree.resolve(arena, frame.window._document.asNode(), .{}, frame);
    const ss_opts: lp.screenshot.Opts = .fromViewport(frame.page.getViewport(), args.full_page, mode);
    const prepared = lp.screenshot.preparePng(arena, state, ss_opts, frame) catch |err| {
        return agent_script.HostResponse.failure(.permanent, "screenshot_failed", @errorName(err));
    };

    var png_aw: std.Io.Writer.Allocating = .init(arena);
    _ = prepared.write(&png_aw.writer) catch |err| {
        return agent_script.HostResponse.failure(.permanent, "screenshot_failed", @errorName(err));
    };
    const png_bytes = png_aw.written();

    if (out_path.len > 0) {
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(out_path)) |dir| {
            if (dir.len > 0) {
                cwd.createDirPath(lp.io, dir) catch |err| {
                    return agent_script.HostResponse.failure(.permanent, "file_write_error", @errorName(err));
                };
            }
        }
        const file = cwd.createFile(lp.io, out_path, .{ .truncate = true }) catch |err| {
            return agent_script.HostResponse.failure(.permanent, "file_write_error", @errorName(err));
        };
        defer file.close(lp.io);
        file.writeStreamingAll(lp.io, png_bytes) catch |err| {
            return agent_script.HostResponse.failure(.permanent, "file_write_error", @errorName(err));
        };
    }

    const include_base64 = args.base64 orelse (out_path.len == 0);
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("path");
    try jws.write(SafeString.wrap(out_path));
    try jws.objectField("byte_length");
    try jws.write(png_bytes.len);
    if (include_base64) {
        const b64_buf = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(png_bytes.len));
        const encoded = std.base64.standard.Encoder.encode(b64_buf, png_bytes);
        try jws.objectField("base64");
        try jws.write(encoded);
    }
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

const MarkdownArgs = struct {
    max_bytes: ?u32 = null,
};

fn handleMarkdown(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(MarkdownArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid markdown params");
    };
    const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
    defer frame.resetLocalArena();

    const state = try lp.RenderTree.resolve(arena, frame.window._document.asNode(), .{}, frame);
    var md_aw: std.Io.Writer.Allocating = .init(arena);
    try lp.markdown.dump(state, .{ .max_bytes = args.max_bytes }, &md_aw.writer, frame);

    var out_aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &out_aw.writer };
    try jws.write(SafeString.wrap(md_aw.written()));
    return agent_script.HostResponse.success(out_aw.written());
}

fn extractFilePaths(arena: Allocator, val: std.json.Value) !?[]const []const u8 {
    switch (val) {
        .string => |s| {
            if (std.mem.findScalar(u8, s, 0) != null) return null;
            const list = try arena.alloc([]const u8, 1);
            list[0] = s;
            return list;
        },
        .array => |arr| {
            const list = try arena.alloc([]const u8, arr.items.len);
            for (arr.items, 0..) |item, i| {
                if (item != .string) return null;
                if (std.mem.findScalar(u8, item.string, 0) != null) return null;
                list[i] = item.string;
            }
            return list;
        },
        else => return null,
    }
}

fn handleSetFiles(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid setFiles params");
    };
    if (parsed != .object) {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "setFiles params must be an object");
    }
    const target_val = parsed.object.get("target") orelse {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "setFiles requires target");
    };
    if (target_val != .string or target_val.string.len == 0) {
        return agent_script.HostResponse.failure(.permanent, "invalid_selector", "setFiles target must be non-empty");
    }
    const paths_val = parsed.object.get("paths") orelse {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "setFiles requires paths");
    };
    const path_list = (try extractFilePaths(arena, paths_val)) orelse {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "setFiles paths must be a string or string array");
    };
    const wait_ms: u32 = if (parsed.object.get("wait_ms")) |w| (if (w == .integer and w.integer >= 0) @intCast(@min(w.integer, 30_000)) else 200) else 200;

    const handle = rt.activePageHandle();
    const root_frame = handle.frame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");

    const resolved = try rpc_actions.resolveTargetCrossFrame(rt, arena, root_frame, target_val.string, false);
    const hit = switch (resolved) {
        .found => |h| h,
        .failed => |f| return agent_script.HostResponse.failure(f.kind, f.code, f.message),
    };

    const element = hit.node.is(Element) orelse {
        return agent_script.HostResponse.failure(.permanent, "not_file_input", "target node is not an element");
    };
    const input = element.is(Element.Html.Input) orelse {
        return agent_script.HostResponse.failure(.permanent, "not_file_input", "target element is not an <input>");
    };
    if (input._input_type != .file) {
        return agent_script.HostResponse.failure(.permanent, "not_file_input", "target <input> does not have type=\"file\"");
    }

    const files = file_input.loadFromDisk(arena, hit.frame.page, path_list) catch |err| {
        return agent_script.HostResponse.failure(.permanent, "file_read_error", @errorName(err));
    };

    const wd = rt.enterWatchdogScope(@max(wait_ms, 3000) +| 3000);
    defer wd.exit();

    const pre_tag_id = rt.browser.env.attribution.last_id;
    {
        const scope = hit.frame.js.attribution.enter(
            hit.frame.js.attribution.begin(.event, .{ .root = true, .label = "setFiles" }),
        );
        defer scope.exit();

        input.selectFiles(files, hit.frame) catch |err| {
            if (err == error.ExecutionTerminated or rt.browser.env.terminatePending()) return error.ExecutionTerminated;
            return agent_script.HostResponse.failure(.permanent, "action_failed", @errorName(err));
        };
    }
    const post_tag_id = rt.browser.env.attribution.last_id;

    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    if (wait_ms > 0) {
        var runner = rt.session.runner(.{});
        _ = runner_hooks.waitForAction(&runner, handle.frame_id, wait_ms, pre_tag_id, post_tag_id) catch |err| switch (err) {
            error.ExecutionTerminated => return error.ExecutionTerminated,
            else => {},
        };
    }
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    drainClosingPages(rt);

    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("count");
    try jws.write(path_list.len);
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

fn handleDownloads(rt: *WorkerRuntime, arena: Allocator) !agent_script.HostResponse {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginArray();
    for (rt.browser_ops.downloads.items) |dl| {
        try jws.beginObject();
        try jws.objectField("guid");
        try jws.write(SafeString.wrap(dl.guid));
        try jws.objectField("url");
        try jws.write(SafeString.wrap(dl.url));
        try jws.objectField("filename");
        try jws.write(SafeString.wrap(dl.filename));
        try jws.objectField("path");
        try jws.write(SafeString.wrap(dl.path));
        try jws.objectField("received_bytes");
        try jws.write(dl.received_bytes);
        try jws.objectField("total_bytes");
        try jws.write(dl.total_bytes);
        try jws.objectField("state");
        try jws.write(SafeString.wrap(dl.state));
        try jws.endObject();
    }
    try jws.endArray();
    return agent_script.HostResponse.success(aw.written());
}

const SetCookieArgs = struct {
    name: []const u8 = "",
    value: []const u8 = "",
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    url: ?[]const u8 = null,
    secure: ?bool = null,
    http_only: bool = false,
    same_site: ?[]const u8 = null,
    expires: ?f64 = null,
};

fn handleSetCookie(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(SetCookieArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid setCookie params");
    };
    if (args.name.len == 0) {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "setCookie requires a non-empty name");
    }

    const raw_domain = args.domain orelse "";
    const raw_url = args.url orelse "";
    const active_url: []const u8 = if (rt.activeFrame()) |f|
        (if (lp.URL.isRemoteScheme(f.url)) f.url else "")
    else
        "";

    const effective_url = if (raw_url.len > 0) raw_url else if (raw_domain.len == 0) active_url else "";
    const secure = (args.secure orelse false) or lp.URL.isSecure(effective_url);
    const dotted = std.mem.startsWith(u8, raw_domain, ".");
    const host = if (raw_domain.len > 0)
        raw_domain[@intFromBool(dotted)..]
    else if (effective_url.len > 0)
        lp.URL.getHostname(effective_url)
    else
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "setCookie requires domain, url, or an active http(s) page");

    if (host.len == 0) {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "unable to determine cookie host");
    }

    const cookie_url = try std.fmt.allocPrintSentinel(arena, "{s}://{s}/", .{ if (secure) "https" else "http", host }, 0);
    const same_site = Cookie.SameSite.parse(args.same_site);
    const expires: ?f64 = if (args.expires) |e| (if (e < 0) null else e) else null;

    const jar = &rt.session.cookie_jar;
    const cookie = Cookie.fromFields(jar.allocator, cookie_url, .{
        .name = args.name,
        .value = args.value,
        .domain = if (dotted) raw_domain else null,
        .path = if (args.path) |p| (if (p.len > 0) p else "/") else "/",
        .expires = expires,
        .secure = secure,
        .http_only = args.http_only,
        .same_site = same_site,
    }) catch |err| {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", @errorName(err));
    };

    if (cookie.same_site == .none and !cookie.secure) {
        cookie.deinit();
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "SameSite=None requires secure=true");
    }

    jar.add(cookie, lp.datetime.timestamp(.real), true) catch |err| {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", @errorName(err));
    };
    return agent_script.HostResponse.success("{\"ok\":true}");
}

const DeleteCookiesArgs = struct {
    name: ?[]const u8 = null,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    url: ?[]const u8 = null,
};

const CookieDeleteFilter = struct {
    name: []const u8,
    domain: []const u8,
    url_host: []const u8,
    path: []const u8,

    fn matches(self: *const CookieDeleteFilter, c: *const Cookie) bool {
        if (self.name.len > 0 and !std.mem.eql(u8, c.name, self.name)) return false;
        if (self.path.len > 0 and !std.mem.eql(u8, c.path, self.path)) return false;
        if (self.domain.len > 0) {
            const want_dotted = self.domain[0] == '.';
            const want_bare = self.domain[@intFromBool(want_dotted)..];
            const have_bare = if (c.domain.len > 0 and c.domain[0] == '.') c.domain[1..] else c.domain;
            if (want_dotted) {
                const is_exact = std.ascii.eqlIgnoreCase(have_bare, want_bare);
                const is_sub = c.domain.len >= self.domain.len and
                    std.ascii.eqlIgnoreCase(c.domain[c.domain.len - self.domain.len ..], self.domain);
                if (!is_exact and !is_sub) return false;
            } else {
                if (!std.ascii.eqlIgnoreCase(have_bare, want_bare) and !c.matchesHost(want_bare)) return false;
            }
        } else if (self.url_host.len > 0) {
            if (!c.matchesHost(self.url_host)) return false;
        }
        return true;
    }
};

fn handleDeleteCookies(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(DeleteCookiesArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid deleteCookies params");
    };
    const name = args.name orelse "";
    const domain = args.domain orelse "";
    const path = args.path orelse "";
    const raw_url = args.url orelse "";
    const url_host = if (raw_url.len > 0) lp.URL.getHostname(raw_url) else "";
    if (raw_url.len > 0 and url_host.len == 0) {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "deleteCookies url must include a valid host (e.g. https://example.com)");
    }

    const jar = &rt.session.cookie_jar;
    const before_len = jar.len;
    if (name.len == 0 and domain.len == 0 and path.len == 0 and url_host.len == 0) {
        jar.clearRetainingCapacity();
    } else {
        const filter: CookieDeleteFilter = .{
            .name = name,
            .domain = domain,
            .url_host = url_host,
            .path = path,
        };
        jar.removeWhere(&filter, CookieDeleteFilter.matches);
    }
    const deleted = before_len -| jar.len;

    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("deleted");
    try jws.write(deleted);
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

const StorageKind = enum { local, session };

fn parseStorageKind(raw: []const u8) ?StorageKind {
    if (std.mem.eql(u8, raw, "local")) return .local;
    if (std.mem.eql(u8, raw, "session")) return .session;
    return null;
}

fn storageLookup(bucket: anytype, kind: StorageKind) *@TypeOf(bucket.local) {
    return switch (kind) {
        .local => &bucket.local,
        .session => &bucket.session,
    };
}

const SetStorageArgs = struct {
    kind: []const u8 = "",
    key: []const u8 = "",
    value: []const u8 = "",
};

const RemoveStorageArgs = struct {
    kind: []const u8 = "",
    key: []const u8 = "",
};

const ClearStorageArgs = struct {
    kind: []const u8 = "",
};

fn handleSetStorage(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(SetStorageArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid setStorage params");
    };
    const kind = parseStorageKind(args.kind) orelse {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "storage kind must be 'local' or 'session'");
    };
    const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
    const bucket = try rt.session.storage_shed.getOrPut(rt.browser.app.allocator, frame.js.origin.key);
    storageLookup(bucket, kind).setItem(args.key, args.value) catch |err| switch (err) {
        error.QuotaExceeded => return agent_script.HostResponse.failure(.permanent, "quota_exceeded", "storage quota exceeded"),
        else => return err,
    };
    return agent_script.HostResponse.success("{\"ok\":true}");
}

fn handleRemoveStorage(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(RemoveStorageArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid removeStorage params");
    };
    const kind = parseStorageKind(args.kind) orelse {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "storage kind must be 'local' or 'session'");
    };
    const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
    if (rt.session.storage_shed.get(frame.js.origin.key)) |bucket| {
        storageLookup(bucket, kind).removeItem(args.key);
    }
    return agent_script.HostResponse.success("{\"ok\":true}");
}

fn handleClearStorage(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(ClearStorageArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid clearStorage params");
    };
    const kind = parseStorageKind(args.kind) orelse {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "storage kind must be 'local' or 'session'");
    };
    const frame = rt.activeFrame() orelse return agent_script.HostResponse.failure(.transient, "frame_not_ready", "no active frame");
    if (rt.session.storage_shed.get(frame.js.origin.key)) |bucket| {
        storageLookup(bucket, kind).clear();
    }
    return agent_script.HostResponse.success("{\"ok\":true}");
}

const StateOpArgs = struct {
    path: []const u8 = "",
};

fn formatStateOpResult(arena: Allocator, path: []const u8, counts: session_store.StateCounts) !agent_script.HostResponse {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("path");
    try jws.write(SafeString.wrap(path));
    try jws.objectField("cookies");
    try jws.write(counts.cookies);
    try jws.objectField("origins");
    try jws.write(counts.origins);
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

fn handleSaveStateOp(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(StateOpArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid saveState params");
    };
    const counts = session_store.saveStateToFile(rt.session, rt.allocator, args.path) catch |err| {
        return agent_script.HostResponse.failure(.permanent, "state_error", @errorName(err));
    };
    return try formatStateOpResult(arena, args.path, counts);
}

fn handleLoadStateOp(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(StateOpArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "invalid loadState params");
    };
    const counts = session_store.loadStateFromFile(rt.session, rt.allocator, args.path) catch |err| {
        return agent_script.HostResponse.failure(.permanent, "state_error", @errorName(err));
    };
    return try formatStateOpResult(arena, args.path, counts);
}

const SetReadOnlyOpArgs = struct {
    read_only: bool,
};

fn handleSetReadOnlyOp(rt: *WorkerRuntime, arena: Allocator, args_json: []const u8) !agent_script.HostResponse {
    const args = parseParams(SetReadOnlyOpArgs, arena, args_json) catch {
        return agent_script.HostResponse.failure(.permanent, "invalid_params", "setReadOnly requires a boolean read_only argument");
    };
    rt.net_guard.allow_mutating = !args.read_only;

    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("allow_mutating");
    try jws.write(rt.net_guard.allow_mutating);
    try jws.endObject();
    return agent_script.HostResponse.success(aw.written());
}

const testing = @import("../testing.zig");

test "zenith.rpc_browser_ops: BrowserOpsState dialog queue, once-vs-default, and download tracking zero leaks" {
    var st = BrowserOpsState.init(testing.allocator);
    defer st.deinit();

    var r1: lp.Notification.DialogResponse = .{};
    try BrowserOpsState.onDialogOpening(&st, &.{
        .frame_id = 1,
        .url = "https://a.test/",
        .message = "hi",
        .dialog_type = "alert",
        .response = &r1,
    });
    try testing.expect(r1.accept);

    var r2: lp.Notification.DialogResponse = .{};
    try BrowserOpsState.onDialogOpening(&st, &.{
        .frame_id = 1,
        .url = "https://a.test/",
        .message = "ok?",
        .dialog_type = "confirm",
        .response = &r2,
    });
    try testing.expect(!r2.accept);

    try st.setDialogRule(false, null, false);
    try st.setDialogRule(true, "first-once", true);
    try st.setDialogRule(true, "second-once", true);

    var r3: lp.Notification.DialogResponse = .{};
    try BrowserOpsState.onDialogOpening(&st, &.{
        .frame_id = 1,
        .url = "https://a.test/",
        .message = "p1",
        .dialog_type = "prompt",
        .response = &r3,
    });
    try testing.expect(r3.accept);
    try testing.expectString("first-once", r3.prompt_text.?);

    var r4: lp.Notification.DialogResponse = .{};
    try BrowserOpsState.onDialogOpening(&st, &.{
        .frame_id = 1,
        .url = "https://a.test/",
        .message = "p2",
        .dialog_type = "prompt",
        .response = &r4,
    });
    try testing.expect(r4.accept);
    try testing.expectString("second-once", r4.prompt_text.?);

    var r5: lp.Notification.DialogResponse = .{};
    try BrowserOpsState.onDialogOpening(&st, &.{
        .frame_id = 1,
        .url = "https://a.test/",
        .message = "p3",
        .dialog_type = "prompt",
        .response = &r5,
    });
    try testing.expect(!r5.accept);
    try testing.expectEqual(null, r5.prompt_text);

    try BrowserOpsState.onDownloadWillBegin(&st, &.{
        .frame_id = 1,
        .guid = "g-1",
        .url = "https://a.test/f.bin",
        .suggested_filename = "f.bin",
        .content_type = "application/octet-stream",
    });
    try BrowserOpsState.onDownloadProgress(&st, &.{
        .guid = "g-1",
        .total_bytes = 100,
        .received_bytes = 100,
        .state = .completed,
        .file_path = "/tmp/f.bin",
    });
    try testing.expectEqual(@as(usize, 1), st.downloads.items.len);
    try testing.expectString("completed", st.downloads.items[0].state);
    try testing.expectString("/tmp/f.bin", st.downloads.items[0].path);
    try testing.expectEqual(@as(u64, 100), st.downloads.items[0].received_bytes);
}

test "zenith.rpc_browser_ops: deleteCookies rejects schemeless url without wiping cookies" {
    var pool = context_pool.ContextPool.init(testing.test_app, 1);
    defer pool.deinit();

    const create_res = pool.createContext("{\"allow_private_ip\":true}");
    defer create_res.deinit(pool.allocator);
    const create_bytes = switch (create_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const create_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, create_bytes, .{});
    defer create_parsed.deinit();
    const ctx_id = create_parsed.value.object.get("context_id").?.string;
    defer {
        const disp = pool.disposeContext(ctx_id);
        disp.deinit(pool.allocator);
    }

    const script =
        \\await page.setCookie({ name: "a", value: "1", domain: "example.com" });
        \\await page.setCookie({ name: "b", value: "2", domain: "other.org" });
        \\const before = (await page.cookies()).length;
        \\let errCode = "";
        \\try {
        \\  await page.deleteCookies({ url: "example.com" });
        \\} catch (e) {
        \\  errCode = e.code || "";
        \\}
        \\const afterCookies = await page.cookies();
        \\return {
        \\  before,
        \\  errCode,
        \\  after: afterCookies.length,
        \\  hasExample: afterCookies.some(c => c.name === "a" && c.domain === "example.com"),
        \\  hasOther: afterCookies.some(c => c.name === "b" && c.domain === "other.org"),
        \\};
    ;

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("context_id");
    try jws.write(ctx_id);
    try jws.objectField("script");
    try jws.write(script);
    try jws.objectField("timeout_ms");
    try jws.write(@as(u32, 10_000));
    try jws.endObject();

    const res = pool.dispatch(ctx_id, .run_script, aw.written());
    defer res.deinit(pool.allocator);
    const bytes = switch (res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value.object.get("ok").?.bool);
    const r = parsed.value.object.get("result").?.object;
    try testing.expectEqual(@as(i64, 2), r.get("before").?.integer);
    try testing.expectString("invalid_params", r.get("errCode").?.string);
    try testing.expectEqual(@as(i64, 2), r.get("after").?.integer);
    try testing.expect(r.get("hasExample").?.bool);
    try testing.expect(r.get("hasOther").?.bool);
}

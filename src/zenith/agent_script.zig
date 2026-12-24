const std = @import("std");
const snapshot_locator = @import("snapshot_locator.zig");

const Allocator = std.mem.Allocator;

pub const ErrorKind = snapshot_locator.ErrorKind;
pub const ErrorCode = snapshot_locator.ErrorCode;

pub const MAX_SCRIPT_BYTES: usize = 1024 * 1024;
pub const DEFAULT_TIMEOUT_MS: u32 = 30_000;
pub const MIN_TIMEOUT_MS: u32 = 100;
pub const MAX_TIMEOUT_MS: u32 = 600_000;
pub const MAX_LOGS: usize = 512;
pub const MAX_LOG_LINE_BYTES: usize = 16 * 1024;
pub const MAX_WAIT_FOR_MS: u32 = 120_000;
pub const DEFAULT_MAX_SNAPSHOT_BYTES: usize = 65_536;

pub const ScriptRequest = struct {
    context_id: []const u8 = "",
    script: []const u8 = "",
    /// `0` selects `DEFAULT_TIMEOUT_MS` (30000ms). Values above `MAX_TIMEOUT_MS`
    /// (600000ms) are clamped to `MAX_TIMEOUT_MS`.
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    interactive_only: bool = false,
    include_iframes: bool = true,
    include_trace: bool = false,
    include_snapshot: bool = true,
    max_snapshot_bytes: usize = DEFAULT_MAX_SNAPSHOT_BYTES,
};

pub const ValidatedScriptRequest = struct {
    context_id: []const u8,
    script: []const u8,
    timeout_ms: u32,
    timeout_clamped: bool,
    interactive_only: bool = false,
    include_iframes: bool = true,
    include_trace: bool = false,
    include_snapshot: bool = true,
    max_snapshot_bytes: usize = DEFAULT_MAX_SNAPSHOT_BYTES,
};

pub const ValidationError = error{
    EmptyScript,
    ScriptTooLarge,
    InvalidScriptEncoding,
    InvalidParams,
    OutOfMemory,
};

pub fn validationErrorMessage(err: ValidationError) []const u8 {
    return switch (err) {
        error.EmptyScript => "script must not be empty",
        error.ScriptTooLarge => "script exceeds 1 MiB safety limit",
        error.InvalidScriptEncoding => "script contains invalid NUL bytes or non-UTF-8 encoding",
        error.InvalidParams => "invalid Zenith.runScript JSON params",
        error.OutOfMemory => "out of memory",
    };
}

/// All request validation errors are permanent (caller must fix the script or params).
pub fn validationErrorKind(_: ValidationError) ErrorKind {
    return .permanent;
}

pub fn resolveTimeoutMs(requested_ms: u32) struct { value: u32, clamped: bool } {
    if (requested_ms == 0) {
        return .{ .value = DEFAULT_TIMEOUT_MS, .clamped = false };
    }
    if (requested_ms < MIN_TIMEOUT_MS) {
        return .{ .value = MIN_TIMEOUT_MS, .clamped = true };
    }
    if (requested_ms > MAX_TIMEOUT_MS) {
        return .{ .value = MAX_TIMEOUT_MS, .clamped = true };
    }
    return .{ .value = requested_ms, .clamped = false };
}

pub fn validateScriptRequest(req: ScriptRequest) ValidationError!ValidatedScriptRequest {
    if (req.script.len > MAX_SCRIPT_BYTES) return error.ScriptTooLarge;
    if (std.mem.findScalar(u8, req.script, 0) != null) return error.InvalidScriptEncoding;
    if (!std.unicode.utf8ValidateSlice(req.script)) return error.InvalidScriptEncoding;

    const trimmed = std.mem.trim(u8, req.script, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyScript;

    const resolved = resolveTimeoutMs(req.timeout_ms);
    const max_snap_bytes: usize = if (req.max_snapshot_bytes == 0)
        DEFAULT_MAX_SNAPSHOT_BYTES
    else
        @min(req.max_snapshot_bytes, 512 * 1024);
    return .{
        .context_id = req.context_id,
        .script = req.script,
        .timeout_ms = resolved.value,
        .timeout_clamped = resolved.clamped,
        .interactive_only = req.interactive_only,
        .include_iframes = req.include_iframes,
        .include_trace = req.include_trace,
        .include_snapshot = req.include_snapshot,
        .max_snapshot_bytes = max_snap_bytes,
    };
}

const RawRunScriptParams = struct {
    context_id: []const u8 = "",
    script: []const u8 = "",
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    interactive_only: bool = false,
    include_iframes: bool = true,
    include_trace: bool = false,
    include_snapshot: bool = true,
    max_snapshot_bytes: usize = DEFAULT_MAX_SNAPSHOT_BYTES,
};

/// Parse `Zenith.runScript` JSON params (`PROTOCOL.md` Section 10) into a validated request.
/// Allocated strings live in `arena`.
pub fn parseRunScriptParams(arena: Allocator, params_json: []const u8) ValidationError!ValidatedScriptRequest {
    const trimmed = std.mem.trim(u8, params_json, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidParams;
    const raw = std.json.parseFromSliceLeaky(RawRunScriptParams, arena, trimmed, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    return validateScriptRequest(.{
        .context_id = raw.context_id,
        .script = raw.script,
        .timeout_ms = raw.timeout_ms,
        .interactive_only = raw.interactive_only,
        .include_iframes = raw.include_iframes,
        .include_trace = raw.include_trace,
        .include_snapshot = raw.include_snapshot,
        .max_snapshot_bytes = raw.max_snapshot_bytes,
    });
}

pub const HostOp = enum {
    goto,
    back,
    forward,
    reload,
    url,
    title,
    snapshot,
    snapshot_diff,
    screenshot,
    markdown,
    new_page,
    pages,
    switch_page,
    close_page,
    on_dialog,
    dialogs,
    click,
    dblclick,
    right_click,
    fill,
    type_text,
    press,
    hover,
    select,
    check,
    uncheck,
    set_checked,
    scroll,
    scroll_into_view,
    drag,
    wait_for,
    wait_for_function,
    wait_for_url,
    wait_for_response,
    wait_for_network_idle,
    set_files,
    evaluate,
    set_cookie,
    delete_cookies,
    set_storage,
    remove_storage,
    clear_storage,
    save_state,
    load_state,
    set_read_only,
    console_logs,
    mutating_blocked,
    clear_network_log,
    network_log,
    ws_log,
    cookies,
    storage,
    sink_hits,
    csp,
    downloads,

    pub fn fromName(name: []const u8) ?HostOp {
        const table = std.StaticStringMap(HostOp).initComptime(.{
            .{ "goto", .goto },
            .{ "back", .back },
            .{ "forward", .forward },
            .{ "reload", .reload },
            .{ "url", .url },
            .{ "title", .title },
            .{ "snapshot", .snapshot },
            .{ "snapshotDiff", .snapshot_diff },
            .{ "snapshot_diff", .snapshot_diff },
            .{ "screenshot", .screenshot },
            .{ "markdown", .markdown },
            .{ "newPage", .new_page },
            .{ "new_page", .new_page },
            .{ "pages", .pages },
            .{ "switchPage", .switch_page },
            .{ "switch_page", .switch_page },
            .{ "closePage", .close_page },
            .{ "close_page", .close_page },
            .{ "onDialog", .on_dialog },
            .{ "on_dialog", .on_dialog },
            .{ "dialogs", .dialogs },
            .{ "click", .click },
            .{ "dblclick", .dblclick },
            .{ "rightClick", .right_click },
            .{ "right_click", .right_click },
            .{ "fill", .fill },
            .{ "type", .type_text },
            .{ "type_text", .type_text },
            .{ "press", .press },
            .{ "hover", .hover },
            .{ "select", .select },
            .{ "check", .check },
            .{ "uncheck", .uncheck },
            .{ "setChecked", .set_checked },
            .{ "set_checked", .set_checked },
            .{ "scroll", .scroll },
            .{ "scrollIntoView", .scroll_into_view },
            .{ "scroll_into_view", .scroll_into_view },
            .{ "drag", .drag },
            .{ "waitFor", .wait_for },
            .{ "wait_for", .wait_for },
            .{ "waitForFunction", .wait_for_function },
            .{ "wait_for_function", .wait_for_function },
            .{ "waitForURL", .wait_for_url },
            .{ "wait_for_url", .wait_for_url },
            .{ "waitForResponse", .wait_for_response },
            .{ "wait_for_response", .wait_for_response },
            .{ "waitForNetworkIdle", .wait_for_network_idle },
            .{ "wait_for_network_idle", .wait_for_network_idle },
            .{ "setFiles", .set_files },
            .{ "set_files", .set_files },
            .{ "evaluate", .evaluate },
            .{ "setCookie", .set_cookie },
            .{ "set_cookie", .set_cookie },
            .{ "deleteCookies", .delete_cookies },
            .{ "delete_cookies", .delete_cookies },
            .{ "setStorage", .set_storage },
            .{ "set_storage", .set_storage },
            .{ "removeStorage", .remove_storage },
            .{ "remove_storage", .remove_storage },
            .{ "clearStorage", .clear_storage },
            .{ "clear_storage", .clear_storage },
            .{ "saveState", .save_state },
            .{ "save_state", .save_state },
            .{ "loadState", .load_state },
            .{ "load_state", .load_state },
            .{ "setReadOnly", .set_read_only },
            .{ "set_read_only", .set_read_only },
            .{ "consoleLogs", .console_logs },
            .{ "console_logs", .console_logs },
            .{ "mutatingBlocked", .mutating_blocked },
            .{ "mutating_blocked", .mutating_blocked },
            .{ "clearNetworkLog", .clear_network_log },
            .{ "clear_network_log", .clear_network_log },
            .{ "networkLog", .network_log },
            .{ "network_log", .network_log },
            .{ "wsLog", .ws_log },
            .{ "ws_log", .ws_log },
            .{ "cookies", .cookies },
            .{ "storage", .storage },
            .{ "sinkHits", .sink_hits },
            .{ "sink_hits", .sink_hits },
            .{ "csp", .csp },
            .{ "downloads", .downloads },
        });
        return table.get(name);
    }

    pub fn isReadOnlySecurityApi(self: HostOp) bool {
        return switch (self) {
            .network_log, .mutating_blocked, .console_logs, .ws_log, .cookies, .storage, .sink_hits, .csp, .pages, .dialogs, .downloads => true,
            else => false,
        };
    }

    pub fn requiresTargetValidation(self: HostOp) bool {
        return switch (self) {
            .click, .dblclick, .right_click, .fill, .hover, .select, .check, .uncheck, .set_checked, .scroll_into_view, .drag, .set_files => true,
            else => false,
        };
    }
};

pub const HostResponse = struct {
    ok: bool = true,
    /// Raw JSON value returned to JS on success.
    value_json: []const u8 = "null",
    error_kind: ?ErrorKind = null,
    error_code: []const u8 = "",
    error_message: []const u8 = "",

    pub fn success(value_json: []const u8) HostResponse {
        return .{
            .ok = true,
            .value_json = if (value_json.len > 0) value_json else "null",
        };
    }

    pub fn failure(kind: ErrorKind, code: []const u8, message: []const u8) HostResponse {
        return .{
            .ok = false,
            .value_json = "null",
            .error_kind = kind,
            .error_code = code,
            .error_message = message,
        };
    }

    pub fn writeJson(self: HostResponse, writer: *std.Io.Writer) !void {
        var jws: std.json.Stringify = .{ .writer = writer };
        try jws.beginObject();
        try jws.objectField("ok");
        try jws.write(self.ok);
        try jws.objectField("value");
        try jws.beginWriteRaw();
        try jws.writer.writeAll(if (self.value_json.len > 0) self.value_json else "null");
        jws.endWriteRaw();
        try jws.objectField("error_kind");
        try jws.write(if (self.error_kind) |k| k.asStr() else "");
        try jws.objectField("error_code");
        try snapshot_locator.writeSafeJsonString(&jws, self.error_code);
        try jws.objectField("error");
        try snapshot_locator.writeSafeJsonString(&jws, self.error_message);
        try jws.endObject();
    }

    pub fn toJsonAlloc(self: HostResponse, allocator: Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        try self.writeJson(&aw.writer);
        return try aw.toOwnedSlice();
    }
};

/// Vtable implemented by `context_pool.zig` (or `script/Runtime.zig`) to handle
/// validated `page.*` bridge calls from V8.
pub const HostBackend = struct {
    ctx: *anyopaque,
    invokeFn: *const fn (
        ctx: *anyopaque,
        arena: Allocator,
        op: HostOp,
        args_json: []const u8,
    ) HostResponse,

    pub fn invoke(self: HostBackend, arena: Allocator, op: HostOp, args_json: []const u8) HostResponse {
        return self.invokeFn(self.ctx, arena, op, args_json);
    }
};

/// Typed host bridge argument structs (snake_case, aligned with `PROTOCOL.md`).
pub const GotoArgs = struct {
    url: []const u8 = "",
    wait_mode: []const u8 = "balanced",
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
};

pub const SnapshotArgs = struct {
    interactive_only: bool = false,
    max_bytes: usize = DEFAULT_MAX_SNAPSHOT_BYTES,
    include_iframes: bool = true,
    scope: []const u8 = "",
    viewport_only: bool = false,
};

pub const ActionArgs = struct {
    target: []const u8 = "",
    dest_target: []const u8 = "",
    value: []const u8 = "",
    key: []const u8 = "",
    checked: ?bool = null,
    x: ?i32 = null,
    y: ?i32 = null,
    delta_x: ?i32 = null,
    delta_y: ?i32 = null,
    wait_ms: u32 = 1500,
    timeout_ms: ?u32 = null,
};

pub const WaitForArgs = struct {
    target: ?[]const u8 = null,
    ms: ?u32 = null,
    state: ?[]const u8 = null,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
};

pub const WaitForFunctionArgs = struct {
    expression: []const u8 = "",
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
};

pub const WaitForUrlArgs = struct {
    pattern: []const u8 = "",
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
};

pub const WaitForResponseArgs = struct {
    pattern: []const u8 = "",
    status: ?u16 = null,
    method: ?[]const u8 = null,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
};

pub const WaitForNetworkIdleArgs = struct {
    idle_ms: u32 = 300,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
};

pub const ConsoleLogsArgs = struct {
    clear: bool = false,
    level: ?[]const u8 = null,
};

pub const EvaluateArgs = struct {
    expression: []const u8 = "",
    timeout_ms: u32 = 5000,
};

const TargetArgEnvelope = struct {
    target: ?[]const u8 = null,
    dest_target: ?[]const u8 = null,
    key: ?[]const u8 = null,
    ms: ?u32 = null,
    idle_ms: ?u32 = null,
    state: ?[]const u8 = null,
    url: ?[]const u8 = null,
    pattern: ?[]const u8 = null,
    expression: ?[]const u8 = null,
};

fn validateTargetOrFailure(arena: Allocator, target: []const u8) Allocator.Error!?HostResponse {
    const spec = snapshot_locator.parseTargetSpec(arena, target) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return HostResponse.failure(.permanent, "invalid_selector", snapshot_locator.targetParseErrorMessage(err)),
    };
    spec.deinit(arena);
    return null;
}

/// Validate a host bridge call (op name, target locator syntax, wait bounds)
/// before delegating to `backend`, returning the JSON envelope string for V8.
pub fn dispatchHostCall(
    allocator: Allocator,
    backend: HostBackend,
    op_name: []const u8,
    args_json: []const u8,
) Allocator.Error![]u8 {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const op = HostOp.fromName(op_name) orelse {
        const resp = HostResponse.failure(.permanent, "unsupported_op", "unsupported page host operation");
        return resp.toJsonAlloc(allocator) catch return error.OutOfMemory;
    };

    const trimmed_args = std.mem.trim(u8, args_json, " \t\r\n");
    const parsed_args = std.json.parseFromSliceLeaky(
        TargetArgEnvelope,
        arena,
        if (trimmed_args.len > 0) trimmed_args else "{}",
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const resp = HostResponse.failure(.permanent, "invalid_params", "malformed JSON arguments for page operation");
            return resp.toJsonAlloc(allocator) catch return error.OutOfMemory;
        },
    };

    if (op == .goto) {
        if (std.mem.trim(u8, parsed_args.url orelse "", " \t\r\n").len == 0) {
            return (HostResponse.failure(.permanent, "invalid_params", "page.goto(url) requires a non-empty url")).toJsonAlloc(allocator) catch return error.OutOfMemory;
        }
    }

    if (op.requiresTargetValidation()) {
        if (try validateTargetOrFailure(arena, parsed_args.target orelse "")) |fail| {
            return fail.toJsonAlloc(allocator) catch return error.OutOfMemory;
        }
        if (op == .drag) {
            if (try validateTargetOrFailure(arena, parsed_args.dest_target orelse "")) |fail| {
                return fail.toJsonAlloc(allocator) catch return error.OutOfMemory;
            }
        }
    } else if (op == .press or op == .type_text or op == .scroll) {
        if (parsed_args.target) |t| {
            if (t.len > 0) {
                if (try validateTargetOrFailure(arena, t)) |fail| {
                    return fail.toJsonAlloc(allocator) catch return error.OutOfMemory;
                }
            }
        }
        if (op == .press) {
            const key: []const u8 = parsed_args.key orelse "";
            if (key.len == 0) {
                return (HostResponse.failure(.permanent, "invalid_params", "page.press(target, key) requires a non-empty key")).toJsonAlloc(allocator) catch return error.OutOfMemory;
            }
        }
    } else if (op == .wait_for) {
        if (parsed_args.state) |st| {
            if (st.len > 0 and !std.mem.eql(u8, st, "visible") and !std.mem.eql(u8, st, "hidden") and !std.mem.eql(u8, st, "attached") and !std.mem.eql(u8, st, "detached")) {
                return (HostResponse.failure(.permanent, "invalid_params", "waitFor state must be visible, hidden, attached, or detached")).toJsonAlloc(allocator) catch return error.OutOfMemory;
            }
        }
        if (parsed_args.target) |t| {
            if (try validateTargetOrFailure(arena, t)) |fail| {
                return fail.toJsonAlloc(allocator) catch return error.OutOfMemory;
            }
        } else if (parsed_args.ms) |ms| {
            if (ms > MAX_WAIT_FOR_MS) {
                return (HostResponse.failure(.permanent, "invalid_params", "page.waitFor(ms) exceeds 120000ms single-wait cap")).toJsonAlloc(allocator) catch return error.OutOfMemory;
            }
        } else {
            return (HostResponse.failure(.permanent, "invalid_params", "page.waitFor(targetOrMs) requires a selector/ref string or millisecond number")).toJsonAlloc(allocator) catch return error.OutOfMemory;
        }
    } else if (op == .wait_for_function) {
        if (std.mem.trim(u8, parsed_args.expression orelse "", " \t\r\n").len == 0) {
            return (HostResponse.failure(.permanent, "invalid_params", "page.waitForFunction requires a function or expression")).toJsonAlloc(allocator) catch return error.OutOfMemory;
        }
    } else if (op == .wait_for_url or op == .wait_for_response) {
        if (std.mem.trim(u8, parsed_args.pattern orelse "", " \t\r\n").len == 0) {
            return (HostResponse.failure(.permanent, "invalid_params", "waitForURL/waitForResponse requires a non-empty pattern")).toJsonAlloc(allocator) catch return error.OutOfMemory;
        }
    } else if (op == .wait_for_network_idle) {
        if (parsed_args.idle_ms) |ims| {
            if (ims > MAX_WAIT_FOR_MS) {
                return (HostResponse.failure(.permanent, "invalid_params", "waitForNetworkIdle idleMs exceeds 120000ms cap")).toJsonAlloc(allocator) catch return error.OutOfMemory;
            }
        }
    }

    const resp = backend.invoke(arena, op, if (trimmed_args.len > 0) trimmed_args else "{}");
    return resp.toJsonAlloc(allocator) catch return error.OutOfMemory;
}

// ── Preamble & Wrapped Script Builder ────────────────────────────────────────

pub const WrapOptions = struct {
    /// Global V8 host callback name installed by the runtime.
    host_invoke_global: []const u8 = "__zenith_invoke",
    /// Optional global log callback `__zenith_log(level, line)`.
    host_log_global: []const u8 = "__zenith_log",
    max_logs: usize = MAX_LOGS,
    max_log_line_bytes: usize = MAX_LOG_LINE_BYTES,
};

/// Build the wrapped async IIFE script that injects the frozen `page` API,
/// structured `ZenithActionError` (`error_kind: "transient" | "permanent"`),
/// bounded console log capture, and safe JSON envelope output.
pub fn buildWrappedScript(
    allocator: Allocator,
    user_script: []const u8,
    opts: WrapOptions,
) ValidationError![]u8 {
    _ = try validateScriptRequest(.{ .script = user_script });

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();

    const w = &aw.writer;
    w.print(
        \\(async () => {{
        \\  "use strict";
        \\  const __hostInvoke = globalThis[{f}];
        \\  const __hostLog = typeof globalThis[{f}] === "function" ? globalThis[{f}] : null;
        \\  if (typeof __hostInvoke !== "function") {{
        \\    return JSON.stringify({{
        \\      __zenith_outcome: true,
        \\      ok: false,
        \\      result: null,
        \\      logs: [],
        \\      error_kind: "permanent",
        \\      error_message: "zenith host bridge is not installed"
        \\    }});
        \\  }}
        \\
        \\  const __MAX_LOGS = {d};
        \\  const __MAX_LOG_LINE = {d};
        \\  const __logs = [];
        \\
        \\  class ZenithActionError extends Error {{
        \\    constructor(message, error_kind, code, action, target) {{
        \\      super(String(message || "action failed"));
        \\      this.name = "ZenithActionError";
        \\      this.error_kind = error_kind === "transient" ? "transient" : "permanent";
        \\      this.code = code || "action_failed";
        \\      this.action = action || "";
        \\      this.target = target || "";
        \\    }}
        \\  }}
        \\
        \\  function __safeJsonValue(value, depth, seen) {{
        \\    if (value === null || value === undefined) return null;
        \\    const t = typeof value;
        \\    if (t === "boolean" || t === "string") return value;
        \\    if (t === "number") return Number.isFinite(value) ? value : String(value);
        \\    if (t === "bigint") return value.toString();
        \\    if (t === "function" || t === "symbol") return String(value);
        \\    if (depth > 16) return "[MaxDepth]";
        \\    if (seen.has(value)) return "[Circular]";
        \\    seen.add(value);
        \\    if (value instanceof Error) {{
        \\      return {{ name: value.name, message: value.message, error_kind: value.error_kind || "" }};
        \\    }}
        \\    if (Array.isArray(value)) {{
        \\      return value.map((item) => __safeJsonValue(item, depth + 1, seen));
        \\    }}
        \\    const out = {{}};
        \\    for (const k of Object.keys(value)) {{
        \\      try {{
        \\        out[k] = __safeJsonValue(value[k], depth + 1, seen);
        \\      }} catch (_) {{
        \\        out[k] = "[Unreadable]";
        \\      }}
        \\    }}
        \\    return out;
        \\  }}
        \\
        \\  function __formatArg(a) {{
        \\    if (typeof a === "string") return a;
        \\    try {{
        \\      return JSON.stringify(__safeJsonValue(a, 0, new Set()));
        \\    }} catch (_) {{
        \\      return String(a);
        \\    }}
        \\  }}
        \\
        \\  function __pushLog(level, args) {{
        \\    if (__logs.length >= __MAX_LOGS) return;
        \\    let line = Array.prototype.map.call(args, __formatArg).join(" ");
        \\    if (level !== "log") line = "[" + level + "] " + line;
        \\    if (line.length > __MAX_LOG_LINE) line = line.slice(0, __MAX_LOG_LINE) + "...[truncated]";
        \\    __logs.push(line);
        \\    if (__hostLog) {{
        \\      try {{ __hostLog(level, line); }} catch (_) {{}}
        \\    }}
        \\  }}
        \\
        \\  const __console = Object.freeze({{
        \\    log: (...args) => __pushLog("log", args),
        \\    info: (...args) => __pushLog("info", args),
        \\    warn: (...args) => __pushLog("warn", args),
        \\    error: (...args) => __pushLog("error", args),
        \\    debug: (...args) => __pushLog("debug", args),
        \\  }});
        \\
        \\  async function __invoke(op, params) {{
        \\    const raw = await __hostInvoke(op, JSON.stringify(params || {{}}));
        \\    let env;
        \\    try {{
        \\      env = typeof raw === "string" ? JSON.parse(raw) : raw;
        \\    }} catch (e) {{
        \\      throw new ZenithActionError("invalid host bridge response for " + op, "permanent", "bridge_protocol_error", op, "");
        \\    }}
        \\    if (!env || env.ok !== true) {{
        \\      throw new ZenithActionError(
        \\        (env && env.error) || (op + " failed"),
        \\        (env && env.error_kind) || "permanent",
        \\        (env && env.error_code) || "action_failed",
        \\        op,
        \\        params && params.target ? String(params.target) : ""
        \\      );
        \\    }}
        \\    return env.value;
        \\  }}
        \\
        \\  function __normOpts(opts) {{
        \\    if (!opts || typeof opts !== "object") return {{}};
        \\    const out = {{}};
        \\    if (opts.wait_mode !== undefined || opts.waitMode !== undefined) out.wait_mode = String(opts.wait_mode !== undefined ? opts.wait_mode : opts.waitMode);
        \\    if (opts.timeout_ms !== undefined || opts.timeoutMs !== undefined) out.timeout_ms = Number(opts.timeout_ms !== undefined ? opts.timeout_ms : opts.timeoutMs);
        \\    if (opts.wait_ms !== undefined || opts.waitMs !== undefined) out.wait_ms = Number(opts.wait_ms !== undefined ? opts.wait_ms : opts.waitMs);
        \\    if (opts.interactive_only !== undefined || opts.interactiveOnly !== undefined) out.interactive_only = Boolean(opts.interactive_only !== undefined ? opts.interactive_only : opts.interactiveOnly);
        \\    if (opts.max_bytes !== undefined || opts.maxBytes !== undefined) out.max_bytes = Number(opts.max_bytes !== undefined ? opts.max_bytes : opts.maxBytes);
        \\    if (opts.include_iframes !== undefined || opts.includeIframes !== undefined) out.include_iframes = Boolean(opts.include_iframes !== undefined ? opts.include_iframes : opts.includeIframes);
        \\    if (opts.scope !== undefined && opts.scope !== null) out.scope = String(opts.scope);
        \\    if (opts.viewport_only !== undefined || opts.viewportOnly !== undefined) out.viewport_only = Boolean(opts.viewport_only !== undefined ? opts.viewport_only : opts.viewportOnly);
        \\    return out;
        \\  }}
        \\
        \\  function __scrollPayload(targetOrOpts, opts) {{
        \\    const out = {{}};
        \\    const copyCoords = (o) => {{
        \\      if (!o || typeof o !== "object") return;
        \\      Object.assign(out, __normOpts(o));
        \\      if (o.x !== undefined && o.x !== null) out.x = Number(o.x);
        \\      if (o.y !== undefined && o.y !== null) out.y = Number(o.y);
        \\      if (o.delta_x !== undefined || o.deltaX !== undefined) out.delta_x = Number(o.delta_x !== undefined ? o.delta_x : o.deltaX);
        \\      if (o.delta_y !== undefined || o.deltaY !== undefined) out.delta_y = Number(o.delta_y !== undefined ? o.delta_y : o.deltaY);
        \\      if (o.value !== undefined && o.value !== null) out.value = String(o.value);
        \\      else if (o.direction !== undefined && o.direction !== null) out.value = String(o.direction);
        \\    }};
        \\    if (typeof targetOrOpts === "string") {{
        \\      if (opts === undefined) out.value = targetOrOpts;
        \\      else {{ out.target = targetOrOpts; if (typeof opts === "string") out.value = opts; else copyCoords(opts); }}
        \\    }} else copyCoords(targetOrOpts);
        \\    return out;
        \\  }}
        \\
        \\  const page = Object.freeze({{
        \\    goto: (url, opts) => __invoke("goto", Object.assign(__normOpts(opts), {{ url: String(url || "") }})),
        \\    back: (opts) => __invoke("back", __normOpts(opts)),
        \\    forward: (opts) => __invoke("forward", __normOpts(opts)),
        \\    reload: (opts) => {{
        \\      const out = __normOpts(opts);
        \\      if (opts && typeof opts === "object" && (opts.ignore_cache !== undefined || opts.ignoreCache !== undefined)) {{
        \\        out.ignore_cache = Boolean(opts.ignore_cache !== undefined ? opts.ignore_cache : opts.ignoreCache);
        \\      }}
        \\      return __invoke("reload", out);
        \\    }},
        \\    url: () => __invoke("url", {{}}),
        \\    title: () => __invoke("title", {{}}),
        \\    snapshot: (opts) => __invoke("snapshot", __normOpts(opts)),
        \\    snapshotDiff: (opts) => __invoke("snapshot_diff", __normOpts(opts)),
        \\    screenshot: (opts) => {{
        \\      const out = {{}};
        \\      if (opts && typeof opts === "object") {{
        \\        if (opts.path !== undefined && opts.path !== null) out.path = String(opts.path);
        \\        if (opts.full_page !== undefined || opts.fullPage !== undefined) {{
        \\          out.full_page = Boolean(opts.full_page !== undefined ? opts.full_page : opts.fullPage);
        \\        }}
        \\        if (opts.mode !== undefined && opts.mode !== null) out.mode = String(opts.mode);
        \\        if (opts.base64 !== undefined) out.base64 = Boolean(opts.base64);
        \\      }}
        \\      return __invoke("screenshot", out);
        \\    }},
        \\    markdown: (opts) => __invoke("markdown", __normOpts(opts)),
        \\    newPage: (url, opts) => {{
        \\      const out = typeof url === "object" && url !== null && opts === undefined ? __normOpts(url) : __normOpts(opts);
        \\      if (typeof url === "string") out.url = url;
        \\      return __invoke("new_page", out);
        \\    }},
        \\    pages: () => __invoke("pages", {{}}),
        \\    switchPage: (pageId) => __invoke("switch_page", {{ page_id: pageId == null ? "" : String(pageId) }}),
        \\    closePage: (pageId) => __invoke("close_page", pageId == null ? {{}} : {{ page_id: String(pageId) }}),
        \\    onDialog: (opts) => {{
        \\      if (opts === null || opts === undefined) return __invoke("on_dialog", {{ reset: true }});
        \\      const out = {{}};
        \\      if (opts.accept !== undefined) out.accept = Boolean(opts.accept);
        \\      if (opts.prompt_text !== undefined || opts.promptText !== undefined) {{
        \\        const pt = opts.prompt_text !== undefined ? opts.prompt_text : opts.promptText;
        \\        if (pt !== null && pt !== undefined) out.prompt_text = String(pt);
        \\      }}
        \\      if (opts.once !== undefined) out.once = Boolean(opts.once);
        \\      if (opts.reset !== undefined) out.reset = Boolean(opts.reset);
        \\      return __invoke("on_dialog", out);
        \\    }},
        \\    dialogs: () => __invoke("dialogs", {{}}),
        \\    click: (target, opts) => __invoke("click", Object.assign(__normOpts(opts), {{ target: String(target || "") }})),
        \\    dblclick: (target, opts) => __invoke("dblclick", Object.assign(__normOpts(opts), {{ target: String(target || "") }})),
        \\    rightClick: (target, opts) => __invoke("right_click", Object.assign(__normOpts(opts), {{ target: String(target || "") }})),
        \\    fill: (target, value, opts) => __invoke("fill", Object.assign(__normOpts(opts), {{ target: String(target || ""), value: String(value == null ? "" : value) }})),
        \\    type: (targetOrText, maybeText, opts) => (maybeText === undefined || (typeof maybeText === "object" && maybeText !== null))
        \\      ? __invoke("type", Object.assign(__normOpts(maybeText), {{ target: "", value: String(targetOrText == null ? "" : targetOrText) }}))
        \\      : __invoke("type", Object.assign(__normOpts(opts), {{ target: String(targetOrText || ""), value: String(maybeText == null ? "" : maybeText) }})),
        \\    press: (targetOrKey, maybeKey, opts) => (maybeKey === undefined || (typeof maybeKey === "object" && maybeKey !== null))
        \\      ? __invoke("press", Object.assign(__normOpts(maybeKey), {{ target: "", key: String(targetOrKey || "") }}))
        \\      : __invoke("press", Object.assign(__normOpts(opts), {{ target: String(targetOrKey || ""), key: String(maybeKey || "") }})),
        \\    hover: (target, opts) => __invoke("hover", Object.assign(__normOpts(opts), {{ target: String(target || "") }})),
        \\    select: (target, value, opts) => __invoke("select", Object.assign(__normOpts(opts), {{ target: String(target || ""), value: String(value == null ? "" : value) }})),
        \\    check: (target, opts) => __invoke("check", Object.assign(__normOpts(opts), {{ target: String(target || "") }})),
        \\    uncheck: (target, opts) => __invoke("uncheck", Object.assign(__normOpts(opts), {{ target: String(target || "") }})),
        \\    setChecked: (target, checked, opts) => __invoke("set_checked", Object.assign(__normOpts(opts), {{ target: String(target || ""), checked: Boolean(checked) }})),
        \\    scroll: (targetOrOpts, opts) => __invoke("scroll", __scrollPayload(targetOrOpts, opts)),
        \\    scrollIntoView: (target, opts) => __invoke("scroll_into_view", Object.assign(__normOpts(opts), {{ target: String(target || "") }})),
        \\    drag: (src, dst, opts) => __invoke("drag", Object.assign(__normOpts(opts), {{ target: String(src || ""), dest_target: String(dst || "") }})),
        \\    waitFor: (targetOrMs, opts) => {{
        \\      const out = __normOpts(opts);
        \\      if (opts && typeof opts === "object" && opts.state !== undefined && opts.state !== null) out.state = String(opts.state);
        \\      if (typeof targetOrMs === "number") out.ms = targetOrMs;
        \\      else out.target = String(targetOrMs || "");
        \\      return __invoke("wait_for", out);
        \\    }},
        \\    waitForFunction: (fnOrExpr, argOrOpts, maybeOpts) => {{
        \\      let arg = argOrOpts, opts = maybeOpts;
        \\      if (maybeOpts === undefined && argOrOpts !== undefined) {{
        \\        if (typeof fnOrExpr !== "function" || (fnOrExpr.length === 0 && argOrOpts && typeof argOrOpts === "object" && (argOrOpts.timeoutMs !== undefined || argOrOpts.timeout_ms !== undefined))) {{
        \\          opts = argOrOpts;
        \\          arg = undefined;
        \\        }}
        \\      }}
        \\      const expression = typeof fnOrExpr === "function"
        \\        ? "(" + fnOrExpr.toString() + ")(" + JSON.stringify(arg === undefined ? null : arg) + ")"
        \\        : String(fnOrExpr || "");
        \\      return __invoke("wait_for_function", Object.assign(__normOpts(opts), {{ expression }}));
        \\    }},
        \\    waitForURL: (pattern, opts) => __invoke("wait_for_url", Object.assign(__normOpts(opts), {{ pattern: String(pattern || "") }})),
        \\    waitForResponse: (pattern, opts) => {{
        \\      const out = Object.assign(__normOpts(opts), {{ pattern: String(pattern || "") }});
        \\      if (opts && typeof opts === "object") {{
        \\        if (opts.status !== undefined && opts.status !== null) out.status = Number(opts.status);
        \\        if (opts.method !== undefined && opts.method !== null) out.method = String(opts.method);
        \\      }}
        \\      return __invoke("wait_for_response", out);
        \\    }},
        \\    waitForNetworkIdle: (opts) => {{
        \\      const out = __normOpts(opts);
        \\      if (opts && typeof opts === "object" && (opts.idle_ms !== undefined || opts.idleMs !== undefined)) {{
        \\        out.idle_ms = Number(opts.idle_ms !== undefined ? opts.idle_ms : opts.idleMs);
        \\      }}
        \\      return __invoke("wait_for_network_idle", out);
        \\    }},
        \\    setFiles: (target, paths) => {{
        \\      const list = Array.isArray(paths)
        \\        ? paths.map((p) => String(p))
        \\        : (paths == null ? [] : [String(paths)]);
        \\      return __invoke("set_files", {{ target: String(target || ""), paths: list }});
        \\    }},
        \\    evaluate: (fnOrExpr, arg) => {{
        \\      const expression = typeof fnOrExpr === "function"
        \\        ? "(" + fnOrExpr.toString() + ")(" + JSON.stringify(arg === undefined ? null : arg) + ")"
        \\        : String(fnOrExpr || "");
        \\      return __invoke("evaluate", {{ expression }});
        \\    }},
        \\    setCookie: (cookie) => {{
        \\      if (!cookie || typeof cookie !== "object") return __invoke("set_cookie", {{}});
        \\      const out = {{
        \\        name: cookie.name == null ? "" : String(cookie.name),
        \\        value: cookie.value == null ? "" : String(cookie.value),
        \\      }};
        \\      if (cookie.domain !== undefined && cookie.domain !== null) out.domain = String(cookie.domain);
        \\      if (cookie.path !== undefined && cookie.path !== null) out.path = String(cookie.path);
        \\      if (cookie.url !== undefined && cookie.url !== null) out.url = String(cookie.url);
        \\      if (cookie.secure !== undefined) out.secure = Boolean(cookie.secure);
        \\      if (cookie.http_only !== undefined || cookie.httpOnly !== undefined) {{
        \\        out.http_only = Boolean(cookie.http_only !== undefined ? cookie.http_only : cookie.httpOnly);
        \\      }}
        \\      if (cookie.same_site !== undefined || cookie.sameSite !== undefined) {{
        \\        const ss = cookie.same_site !== undefined ? cookie.same_site : cookie.sameSite;
        \\        if (ss !== null && ss !== undefined) out.same_site = String(ss);
        \\      }}
        \\      if (cookie.expires !== undefined && cookie.expires !== null) out.expires = Number(cookie.expires);
        \\      return __invoke("set_cookie", out);
        \\    }},
        \\    deleteCookies: (filter) => {{
        \\      const out = {{}};
        \\      if (filter && typeof filter === "object") {{
        \\        if (filter.name !== undefined && filter.name !== null) out.name = String(filter.name);
        \\        if (filter.domain !== undefined && filter.domain !== null) out.domain = String(filter.domain);
        \\        if (filter.path !== undefined && filter.path !== null) out.path = String(filter.path);
        \\        if (filter.url !== undefined && filter.url !== null) out.url = String(filter.url);
        \\      }}
        \\      return __invoke("delete_cookies", out);
        \\    }},
        \\    setStorage: (kind, key, value) => __invoke("set_storage", {{
        \\      kind: String(kind || ""),
        \\      key: key == null ? "" : String(key),
        \\      value: value == null ? "" : String(value),
        \\    }}),
        \\    removeStorage: (kind, key) => __invoke("remove_storage", {{
        \\      kind: String(kind || ""),
        \\      key: key == null ? "" : String(key),
        \\    }}),
        \\    clearStorage: (kind) => __invoke("clear_storage", {{ kind: String(kind || "") }}),
        \\    saveState: (path) => __invoke("save_state", {{ path: path == null ? "" : String(path) }}),
        \\    loadState: (path) => __invoke("load_state", {{ path: path == null ? "" : String(path) }}),
        \\    setReadOnly: (readOnly) => __invoke("set_read_only", readOnly === undefined ? {{}} : {{ read_only: Boolean(readOnly) }}),
        \\    consoleLogs: (opts) => {{
        \\      const out = {{}};
        \\      if (opts && typeof opts === "object") {{
        \\        if (opts.clear !== undefined) out.clear = Boolean(opts.clear);
        \\        if (opts.level !== undefined && opts.level !== null) out.level = String(opts.level);
        \\      }}
        \\      return __invoke("console_logs", out);
        \\    }},
        \\    mutatingBlocked: () => __invoke("mutating_blocked", {{}}),
        \\    clearNetworkLog: () => __invoke("clear_network_log", {{}}),
        \\    networkLog: () => __invoke("network_log", {{}}),
        \\    wsLog: () => __invoke("ws_log", {{}}),
        \\    cookies: () => __invoke("cookies", {{}}),
        \\    storage: () => __invoke("storage", {{}}),
        \\    sinkHits: () => __invoke("sink_hits", {{}}),
        \\    csp: () => __invoke("csp", {{}}),
        \\    downloads: () => __invoke("downloads", {{}}),
        \\  }});
        \\
        \\  function __inferErrorKind(err) {{
        \\    if (err && (err.error_kind === "transient" || err.error_kind === "permanent")) return err.error_kind;
        \\    const msg = String((err && err.message) || err || "").toLowerCase();
        \\    if (msg.includes("timeout") || msg.includes("timed out") || msg.includes("navigating") || msg.includes("not ready") || msg.includes("not found yet")) {{
        \\      return "transient";
        \\    }}
        \\    return "permanent";
        \\  }}
        \\
        \\  try {{
        \\    const __userMain = async (page, console, ZenithActionError) => {{
        \\
    , .{
        std.json.fmt(opts.host_invoke_global, .{}),
        std.json.fmt(opts.host_log_global, .{}),
        std.json.fmt(opts.host_log_global, .{}),
        opts.max_logs,
        opts.max_log_line_bytes,
    }) catch return error.OutOfMemory;

    w.writeAll(user_script) catch return error.OutOfMemory;

    // Ensure a newline before closing brace so a trailing `//` comment in user_script cannot eat it.
    w.writeAll(
        \\
        \\    };
        \\    const __ret = await __userMain(page, __console, ZenithActionError);
        \\    return JSON.stringify({
        \\      __zenith_outcome: true,
        \\      ok: true,
        \\      result: __safeJsonValue(__ret, 0, new Set()),
        \\      logs: __logs,
        \\      error_kind: "",
        \\      error_message: ""
        \\    });
        \\  } catch (__err) {
        \\    const __kind = __inferErrorKind(__err);
        \\    const __msg = __err && __err.message ? String(__err.message) : String(__err || "script error");
        \\    return JSON.stringify({
        \\      __zenith_outcome: true,
        \\      ok: false,
        \\      result: null,
        \\      logs: __logs,
        \\      error_kind: __kind,
        \\      error_message: __msg
        \\    });
        \\  }
        \\})()
        \\
    ) catch return error.OutOfMemory;

    return aw.toOwnedSlice() catch return error.OutOfMemory;
}

// ── Error Classification ─────────────────────────────────────────────────────

pub fn classifyError(error_message: []const u8, explicit_kind: ?ErrorKind) ErrorKind {
    if (explicit_kind) |k| return k;
    if (containsIgnoreCase(error_message, "timeout") or
        containsIgnoreCase(error_message, "timed out") or
        containsIgnoreCase(error_message, "deadline") or
        containsIgnoreCase(error_message, "stalled") or
        containsIgnoreCase(error_message, "navigating") or
        containsIgnoreCase(error_message, "frame_not_ready") or
        containsIgnoreCase(error_message, "not ready") or
        containsIgnoreCase(error_message, "element_not_found_yet") or
        containsIgnoreCase(error_message, "not found yet") or
        containsIgnoreCase(error_message, "connection reset") or
        containsIgnoreCase(error_message, "eagain"))
    {
        return .transient;
    }
    return .permanent;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn parseErrorKindStr(s: []const u8) ?ErrorKind {
    if (std.ascii.eqlIgnoreCase(s, "transient")) return .transient;
    if (std.ascii.eqlIgnoreCase(s, "permanent")) return .permanent;
    return null;
}

// ── Wrapped Script Envelope Parser ───────────────────────────────────────────

pub const ParsedEnvelope = struct {
    ok: bool,
    result_json: []u8,
    logs: [][]u8,
    error_kind: ?ErrorKind,
    error_message: []u8,

    pub fn deinit(self: *ParsedEnvelope, allocator: Allocator) void {
        allocator.free(self.result_json);
        for (self.logs) |line| allocator.free(line);
        allocator.free(self.logs);
        allocator.free(self.error_message);
    }
};

/// Parse the JSON envelope returned by `buildWrappedScript` into owned slices.
pub fn parseWrappedEnvelope(allocator: Allocator, raw_json: []const u8) Allocator.Error!ParsedEnvelope {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            return .{
                .ok = false,
                .result_json = try allocator.dupe(u8, "null"),
                .logs = try allocator.alloc([]u8, 0),
                .error_kind = .permanent,
                .error_message = try allocator.dupe(u8, "invalid JSON envelope returned by agent script"),
            };
        },
    };

    if (parsed != .object) {
        return .{
            .ok = false,
            .result_json = try allocator.dupe(u8, "null"),
            .logs = try allocator.alloc([]u8, 0),
            .error_kind = .permanent,
            .error_message = try allocator.dupe(u8, "non-object envelope returned by agent script"),
        };
    }

    const obj = parsed.object;
    const ok = if (obj.get("ok")) |v| (v == .bool and v.bool) else false;

    const result_json: []u8 = if (obj.get("result")) |res_val| blk: {
        var res_aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer res_aw.deinit();
        std.json.Stringify.value(res_val, .{}, &res_aw.writer) catch return error.OutOfMemory;
        break :blk try res_aw.toOwnedSlice();
    } else try allocator.dupe(u8, "null");
    errdefer allocator.free(result_json);

    var logs_list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (logs_list.items) |l| allocator.free(l);
        logs_list.deinit(allocator);
    }
    if (obj.get("logs")) |logs_val| {
        if (logs_val == .array) {
            for (logs_val.array.items) |item| {
                if (logs_list.items.len >= MAX_LOGS) break;
                if (item == .string) {
                    const clipped = if (item.string.len > MAX_LOG_LINE_BYTES)
                        item.string[0..MAX_LOG_LINE_BYTES]
                    else
                        item.string;
                    try logs_list.append(allocator, try allocator.dupe(u8, clipped));
                }
            }
        }
    }

    const err_msg_slice: []const u8 = if (obj.get("error_message")) |v|
        (if (v == .string) v.string else "")
    else if (obj.get("error")) |v|
        (if (v == .string) v.string else "")
    else
        "";

    const raw_kind_slice: []const u8 = if (obj.get("error_kind")) |v|
        (if (v == .string) v.string else "")
    else
        "";

    const err_kind: ?ErrorKind = if (ok)
        null
    else
        classifyError(err_msg_slice, parseErrorKindStr(raw_kind_slice));

    const err_msg_owned = try allocator.dupe(u8, if (ok) "" else err_msg_slice);
    errdefer allocator.free(err_msg_owned);

    return .{
        .ok = ok,
        .result_json = result_json,
        .logs = try logs_list.toOwnedSlice(allocator),
        .error_kind = err_kind,
        .error_message = err_msg_owned,
    };
}

// ── Aggregated Batch Script Outcome (`ScriptExecOutcome`) ────────────────────

pub const KeyValue = struct {
    key: []const u8,
    value: []const u8,
};

pub const CapturedRequest = struct {
    method: []const u8 = "GET",
    url: []const u8 = "",
    status: u16 = 0,
    content_type: []const u8 = "",
    resource_type: []const u8 = "",
    request_headers: []const KeyValue = &.{},
    response_headers: []const KeyValue = &.{},
    body_snippet: []const u8 = "",
    rule: ?[]const u8 = null,
    failed: bool = false,
    error_text: []const u8 = "",
};

pub const PageConsoleRecord = struct {
    level: []const u8 = "",
    source: []const u8 = "",
    text: []const u8 = "",
    url: []const u8 = "",
    line: u32 = 0,
    timestamp: u64 = 0,
};

pub const MutatingBlockedRecord = struct {
    method: []const u8 = "",
    url: []const u8 = "",
    content_type: []const u8 = "",
    headers: []const KeyValue = &.{},
    body_snippet: []const u8 = "",
    source: []const u8 = "",
};

pub const CookieRecord = struct {
    name: []const u8 = "",
    value: []const u8 = "",
    domain: []const u8 = "",
    path: []const u8 = "/",
    secure: bool = false,
    http_only: bool = false,
    same_site: []const u8 = "",
    expires: ?f64 = null,
};

pub const StorageSnapshot = struct {
    local_storage: []const KeyValue = &.{},
    session_storage: []const KeyValue = &.{},
};

pub const SinkHit = struct {
    sink: []const u8 = "",
    snippet: []const u8 = "",
    stack: []const u8 = "",
    frame_id: []const u8 = "main",
};

pub const CspViolation = struct {
    directive: []const u8 = "",
    blocked_uri: []const u8 = "",
    sample: []const u8 = "",
    policy: []const u8 = "",
};

pub const WsFrame = struct {
    url: []const u8 = "",
    direction: []const u8 = "",
    frame_type: []const u8 = "",
    data: []const u8 = "",
    truncated: bool = false,
};

pub const DialogRecord = struct {
    dialog_type: []const u8 = "",
    message: []const u8 = "",
    url: []const u8 = "",
    accepted: bool = false,
    prompt_text: []const u8 = "",
};

pub const DownloadRecord = struct {
    guid: []const u8 = "",
    url: []const u8 = "",
    filename: []const u8 = "",
    path: []const u8 = "",
    received_bytes: u64 = 0,
    total_bytes: u64 = 0,
    state: []const u8 = "",
};

/// Aggregated batch script execution result aligned with `PROTOCOL.md`
/// `Zenith.runScript` and `zenith-browser agent-exec` JSON output.
pub const ScriptExecOutcome = struct {
    ok: bool = true,
    include_trace: bool = false,
    include_snapshot: bool = true,
    /// Raw JSON literal for the script's return value (e.g. `"null"`, `"{\"token\":\"...\"}"`).
    result_json: []const u8 = "null",
    logs: []const []const u8 = &.{},
    page_console: []const PageConsoleRecord = &.{},
    mutating_blocked: []const MutatingBlockedRecord = &.{},
    warnings: []const []const u8 = &.{},
    /// Final compact cross-iframe snapshot text after script execution.
    snapshot: []const u8 = "",
    captured_requests: []const CapturedRequest = &.{},
    cookies: []const CookieRecord = &.{},
    storage: StorageSnapshot = .{},
    sink_hits: []const SinkHit = &.{},
    csp_headers: []const []const u8 = &.{},
    csp_violations: []const CspViolation = &.{},
    ws_frames: []const WsFrame = &.{},
    dialogs: []const DialogRecord = &.{},
    downloads: []const DownloadRecord = &.{},
    error_kind: ?ErrorKind = null,
    error_message: []const u8 = "",

    pub fn fromError(err_kind: ErrorKind, message: []const u8) ScriptExecOutcome {
        return .{
            .ok = false,
            .result_json = "null",
            .error_kind = err_kind,
            .error_message = message,
        };
    }

    pub fn writeJson(self: *const ScriptExecOutcome, writer: *std.Io.Writer) !void {
        var jws: std.json.Stringify = .{ .writer = writer };
        try jws.beginObject();

        try jws.objectField("ok");
        try jws.write(self.ok);
        try jws.objectField("result");
        try jws.beginWriteRaw();
        try jws.writer.writeAll(if (self.result_json.len > 0) self.result_json else "null");
        jws.endWriteRaw();

        try jws.objectField("logs");
        try jws.beginArray();
        for (self.logs) |line| try snapshot_locator.writeSafeJsonString(&jws, line);
        try jws.endArray();

        try jws.objectField("page_console");
        try jws.beginArray();
        for (self.page_console) |e| {
            try jws.beginObject();
            try jws.objectField("level");
            try snapshot_locator.writeSafeJsonString(&jws, e.level);
            try jws.objectField("source");
            try snapshot_locator.writeSafeJsonString(&jws, e.source);
            try jws.objectField("text");
            try snapshot_locator.writeSafeJsonString(&jws, e.text);
            try jws.objectField("url");
            try snapshot_locator.writeSafeJsonString(&jws, e.url);
            try jws.objectField("line");
            try jws.write(e.line);
            try jws.objectField("timestamp");
            try jws.write(e.timestamp);
            try jws.endObject();
        }
        try jws.endArray();

        try jws.objectField("mutating_blocked");
        try jws.beginArray();
        for (self.mutating_blocked) |m| {
            try jws.beginObject();
            try jws.objectField("method");
            try snapshot_locator.writeSafeJsonString(&jws, m.method);
            try jws.objectField("url");
            try snapshot_locator.writeSafeJsonString(&jws, m.url);
            try jws.objectField("content_type");
            try snapshot_locator.writeSafeJsonString(&jws, m.content_type);
            try jws.objectField("headers");
            try writeKvObject(&jws, m.headers);
            try jws.objectField("body_snippet");
            try snapshot_locator.writeSafeJsonString(&jws, m.body_snippet);
            try jws.objectField("source");
            try snapshot_locator.writeSafeJsonString(&jws, m.source);
            try jws.endObject();
        }
        try jws.endArray();

        if (self.include_snapshot) {
            try jws.objectField("snapshot");
            try snapshot_locator.writeSafeJsonString(&jws, self.snapshot);
        }

        if (self.include_trace) {
            try self.writeTraceFields(&jws);
        }

        try jws.objectField("dialogs");
        try jws.beginArray();
        for (self.dialogs) |d| {
            try jws.beginObject();
            try jws.objectField("type");
            try snapshot_locator.writeSafeJsonString(&jws, d.dialog_type);
            try jws.objectField("message");
            try snapshot_locator.writeSafeJsonString(&jws, d.message);
            try jws.objectField("url");
            try snapshot_locator.writeSafeJsonString(&jws, d.url);
            try jws.objectField("accepted");
            try jws.write(d.accepted);
            try jws.objectField("prompt_text");
            try snapshot_locator.writeSafeJsonString(&jws, d.prompt_text);
            try jws.endObject();
        }
        try jws.endArray();

        try jws.objectField("downloads");
        try jws.beginArray();
        for (self.downloads) |dl| {
            try jws.beginObject();
            try jws.objectField("guid");
            try snapshot_locator.writeSafeJsonString(&jws, dl.guid);
            try jws.objectField("url");
            try snapshot_locator.writeSafeJsonString(&jws, dl.url);
            try jws.objectField("filename");
            try snapshot_locator.writeSafeJsonString(&jws, dl.filename);
            try jws.objectField("path");
            try snapshot_locator.writeSafeJsonString(&jws, dl.path);
            try jws.objectField("received_bytes");
            try jws.write(dl.received_bytes);
            try jws.objectField("total_bytes");
            try jws.write(dl.total_bytes);
            try jws.objectField("state");
            try snapshot_locator.writeSafeJsonString(&jws, dl.state);
            try jws.endObject();
        }
        try jws.endArray();

        try jws.objectField("warnings");
        try jws.beginArray();
        for (self.warnings) |w| try snapshot_locator.writeSafeJsonString(&jws, w);
        try jws.endArray();

        try jws.objectField("error_kind");
        try jws.write(if (self.error_kind) |k| k.asStr() else "");
        try jws.objectField("error");
        try snapshot_locator.writeSafeJsonString(&jws, self.error_message);
        try jws.endObject();
    }

    fn writeTraceFields(self: *const ScriptExecOutcome, jws: *std.json.Stringify) !void {
        try jws.objectField("captured_requests");
        try jws.beginArray();
        for (self.captured_requests) |req| {
            try jws.beginObject();
            try jws.objectField("method");
            try snapshot_locator.writeSafeJsonString(jws, req.method);
            try jws.objectField("url");
            try snapshot_locator.writeSafeJsonString(jws, req.url);
            try jws.objectField("status");
            try jws.write(req.status);
            try jws.objectField("content_type");
            try snapshot_locator.writeSafeJsonString(jws, req.content_type);
            try jws.objectField("resource_type");
            try snapshot_locator.writeSafeJsonString(jws, req.resource_type);
            try jws.objectField("request_headers");
            try writeKvObject(jws, req.request_headers);
            try jws.objectField("response_headers");
            try writeKvObject(jws, req.response_headers);
            try jws.objectField("body_snippet");
            try snapshot_locator.writeSafeJsonString(jws, req.body_snippet);
            if (req.rule) |r| {
                try jws.objectField("rule");
                try snapshot_locator.writeSafeJsonString(jws, r);
            }
            if (req.failed or req.error_text.len > 0) {
                try jws.objectField("failed");
                try jws.write(req.failed);
                try jws.objectField("error_text");
                try snapshot_locator.writeSafeJsonString(jws, req.error_text);
            }
            try jws.endObject();
        }
        try jws.endArray();

        try jws.objectField("cookies");
        try jws.beginArray();
        for (self.cookies) |c| {
            try jws.beginObject();
            try jws.objectField("name");
            try snapshot_locator.writeSafeJsonString(jws, c.name);
            try jws.objectField("value");
            try snapshot_locator.writeSafeJsonString(jws, c.value);
            try jws.objectField("domain");
            try snapshot_locator.writeSafeJsonString(jws, c.domain);
            try jws.objectField("path");
            try snapshot_locator.writeSafeJsonString(jws, c.path);
            try jws.objectField("secure");
            try jws.write(c.secure);
            try jws.objectField("http_only");
            try jws.write(c.http_only);
            if (c.same_site.len > 0) {
                try jws.objectField("same_site");
                try snapshot_locator.writeSafeJsonString(jws, c.same_site);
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

        try jws.objectField("storage");
        try jws.beginObject();
        try jws.objectField("local_storage");
        try writeKvObject(jws, self.storage.local_storage);
        try jws.objectField("session_storage");
        try writeKvObject(jws, self.storage.session_storage);
        try jws.endObject();

        try jws.objectField("sink_hits");
        try jws.beginArray();
        for (self.sink_hits) |hit| {
            try jws.beginObject();
            try writeSafeField(jws, "sink", hit.sink);
            try writeSafeField(jws, "snippet", hit.snippet);
            try writeSafeField(jws, "stack", hit.stack);
            try writeSafeField(jws, "frame_id", hit.frame_id);
            try jws.endObject();
        }
        try jws.endArray();

        try jws.objectField("csp_headers");
        try jws.beginArray();
        for (self.csp_headers) |hdr| try snapshot_locator.writeSafeJsonString(jws, hdr);
        try jws.endArray();

        try jws.objectField("csp_violations");
        try jws.beginArray();
        for (self.csp_violations) |v| {
            try jws.beginObject();
            try writeSafeField(jws, "directive", v.directive);
            try writeSafeField(jws, "blocked_uri", v.blocked_uri);
            try writeSafeField(jws, "sample", v.sample);
            try writeSafeField(jws, "policy", v.policy);
            try jws.endObject();
        }
        try jws.endArray();

        try jws.objectField("ws_frames");
        try jws.beginArray();
        for (self.ws_frames) |f| {
            try jws.beginObject();
            try writeSafeField(jws, "url", f.url);
            try writeSafeField(jws, "direction", f.direction);
            try writeSafeField(jws, "type", f.frame_type);
            try writeSafeField(jws, "data", f.data);
            try jws.objectField("truncated");
            try jws.write(f.truncated);
            try jws.endObject();
        }
        try jws.endArray();
    }

    pub fn toJsonAlloc(self: *const ScriptExecOutcome, allocator: Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        try self.writeJson(&aw.writer);
        return try aw.toOwnedSlice();
    }
};

fn writeSafeField(jws: *std.json.Stringify, key: []const u8, val: []const u8) !void {
    try jws.objectField(key);
    try snapshot_locator.writeSafeJsonString(jws, val);
}

fn writeKvObject(jws: *std.json.Stringify, entries: []const KeyValue) !void {
    try jws.beginObject();
    for (entries) |kv| {
        if (std.unicode.utf8ValidateSlice(kv.key)) {
            try jws.objectField(kv.key);
        } else {
            try jws.beginObjectFieldRaw();
            try jws.writer.writeByte('"');
            try std.json.Stringify.encodeJsonStringChars(kv.key, jws.options, jws.writer);
            try jws.writer.writeByte('"');
            jws.endObjectFieldRaw();
        }
        try snapshot_locator.writeSafeJsonString(jws, kv.value);
    }
    try jws.endObject();
}

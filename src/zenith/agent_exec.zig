const std = @import("std");
const builtin = @import("builtin");
const lp = @import("lightpanda");

const agent_script = @import("agent_script.zig");
const zenith_cli = @import("cli.zig");
const context_pool = @import("context_pool.zig");
const response_rules = @import("response_rules.zig");
const session_store = @import("session_store.zig");
const timezone_mod = @import("timezone.zig");
const SafeString = @import("../server/cdp/SafeString.zig");
const sys_net = @import("../sys/net.zig");

const posix = std.posix;
const Allocator = std.mem.Allocator;

const MAX_RESPONSE_RULES_BYTES: usize = 1024 * 1024;

pub const SessionCreateConfig = struct {
    allow_private_ip: bool = false,
    allow_mutating: bool = true,
    load_mode: ?[]const u8 = null,
    mobile: bool = false,
    proxy: ?[]const u8 = null,
    user_agent: ?[]const u8 = null,
    accept_language: ?[]const u8 = null,
    viewport: ?zenith_cli.Viewport = null,
    headers: []const zenith_cli.HeaderEntry = &.{},
    scope_hosts: []const []const u8 = &.{},
    ignore_cert_errors: ?bool = null,
    v8_max_heap_mb: ?u32 = null,
    watchdog_ms: ?u32 = null,
    timezone: ?[]const u8 = null,
    fingerprint_seed: u64 = 0,
    input_mode: ?[]const u8 = null,
    download_dir: ?[]const u8 = null,
    init_scripts: []const []const u8 = &.{},
    response_rules: ?std.json.Value = null,
    idle_timeout_ms: u64 = session_store.DEFAULT_IDLE_TIMEOUT_MS,
};

pub const AttachedSession = struct {
    fd: posix.socket_t,
    context_id: []const u8,
    socket_path: []const u8,
    pid: i32,
    reattached: bool,
    warnings: []const []const u8,

    pub fn close(self: AttachedSession) void {
        sys_net.close(self.fd);
    }
};

pub const AttachResult = union(enum) {
    attached: AttachedSession,
    rpc_error: struct {
        kind: agent_script.ErrorKind,
        message: []const u8,
    },
};

pub const ExecOutput = struct {
    json: []u8,
    exit_code: u8,

    pub fn deinit(self: ExecOutput, allocator: Allocator) void {
        allocator.free(self.json);
    }
};

/// Execute the `zenith-browser agent-exec` CLI subcommand:
/// supports `--list-sessions`, `--close-session <name>`, named persistent
/// `--session <name>`, `--state-file <path>`, `--unix-socket <path>`, or
/// in-process isolated execution; prints a single-line JSON response to stdout
/// and returns exit code `0` (`ok == true`) or `1`.
pub fn run(allocator: Allocator, app: ?*lp.App, opts: zenith_cli.AgentExec) u8 {
    const out = executeToJson(allocator, app, opts, null);
    defer out.deinit(allocator);
    writeStdoutLine(out.json);
    return out.exit_code;
}

pub fn executeToJson(
    allocator: Allocator,
    app: ?*lp.App,
    opts: zenith_cli.AgentExec,
    session_dir_override: ?[]const u8,
) ExecOutput {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    if (opts.list_sessions and opts.close_session != null) {
        return makeErrorOutput(allocator, .permanent, "--list-sessions cannot be combined with --close-session");
    }

    if (opts.list_sessions) {
        const json = runListSessions(allocator, arena, session_dir_override) catch |err| {
            return makeErrorOutput(allocator, .permanent, @errorName(err));
        };
        return .{ .json = json, .exit_code = 0 };
    }

    if (opts.close_session) |target_name| {
        const json = runCloseSession(allocator, arena, session_dir_override, target_name) catch |err| {
            const msg = switch (err) {
                error.InvalidSessionName => "invalid session name",
                else => @errorName(err),
            };
            return makeErrorOutput(allocator, .permanent, msg);
        };
        return .{ .json = json, .exit_code = 0 };
    }

    if (opts.session != null and opts.unix_socket != null) {
        return makeErrorOutput(allocator, .permanent, "--session cannot be combined with --unix-socket");
    }
    if (opts.session) |session_name| {
        session_store.validateSessionName(session_name) catch {
            return makeErrorOutput(allocator, .permanent, "invalid session name");
        };
    }

    const state_file_abs: ?[]const u8 = if (opts.state_file) |sf| blk: {
        if (sf.len == 0) break :blk null;
        break :blk resolvePathAgainstCwd(arena, sf) catch |err| {
            return makeErrorOutput(allocator, .permanent, @errorName(err));
        };
    } else null;

    const raw_script = loadScriptSource(arena, opts) catch |err| {
        const msg = switch (err) {
            error.ScriptTooLarge => agent_script.validationErrorMessage(error.ScriptTooLarge),
            error.FileNotFound => "script file not found",
            else => @errorName(err),
        };
        return makeErrorOutput(allocator, .permanent, msg);
    };

    const validated = agent_script.validateScriptRequest(.{
        .script = raw_script,
        .timeout_ms = opts.timeout_ms,
        .interactive_only = opts.interactive_only,
        .include_iframes = !opts.no_iframes,
        .include_trace = opts.full_output,
        .include_snapshot = !opts.no_snapshot,
        .max_snapshot_bytes = opts.max_snapshot_bytes,
    }) catch |err| {
        return makeErrorOutput(
            allocator,
            agent_script.validationErrorKind(err),
            agent_script.validationErrorMessage(err),
        );
    };

    const init_scripts = loadInitScripts(arena, opts.init_script.items) catch |err| {
        const msg = switch (err) {
            error.FileNotFound => "init script file not found",
            error.InitScriptsTooLarge => "init scripts exceed 256 KiB total limit",
            error.InvalidInitScriptEncoding => "init script contains NUL byte or invalid UTF-8",
            else => @errorName(err),
        };
        return makeErrorOutput(allocator, .permanent, msg);
    };

    const rules_val = loadResponseRules(arena, opts.response_rules) catch |err| {
        const msg = switch (err) {
            error.FileNotFound => "response rules file not found",
            error.ResponseRulesTooLarge => "response rules file exceeds 1 MiB limit",
            error.InvalidResponseRules => "invalid response_rules JSON",
            else => @errorName(err),
        };
        return makeErrorOutput(allocator, .permanent, msg);
    };

    const outcome_json: []u8 = if (opts.session) |session_name|
        runViaNamedSession(allocator, arena, session_dir_override, session_name, opts, validated, init_scripts, rules_val, state_file_abs) catch |err| {
            return makeErrorOutput(allocator, .transient, @errorName(err));
        }
    else if (opts.unix_socket) |sock_path|
        runViaUnixSocket(allocator, arena, sock_path, opts, validated, init_scripts, rules_val, state_file_abs) catch |err| {
            return makeErrorOutput(allocator, .transient, @errorName(err));
        }
    else if (app) |a|
        runInProcess(allocator, arena, a, opts, validated, init_scripts, rules_val, state_file_abs) catch |err| {
            return makeErrorOutput(allocator, .permanent, @errorName(err));
        }
    else
        return makeErrorOutput(allocator, .permanent, "in-process app unavailable");

    return .{
        .json = outcome_json,
        .exit_code = outcomeExitCode(arena, outcome_json),
    };
}

fn outcomeExitCode(arena: Allocator, json_bytes: []const u8) u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json_bytes, .{}) catch return 1;
    if (parsed == .object) {
        if (parsed.object.get("ok")) |v| {
            if (v == .bool and v.bool) return 0;
        }
    }
    return 1;
}

fn makeErrorOutput(allocator: Allocator, kind: agent_script.ErrorKind, message: []const u8) ExecOutput {
    const json = buildOutcomeErrorJson(allocator, kind, message) catch
        (allocator.dupe(u8, "{\"ok\":false,\"result\":null,\"logs\":[],\"page_console\":[],\"mutating_blocked\":[],\"snapshot\":\"\",\"dialogs\":[],\"downloads\":[],\"warnings\":[],\"error_kind\":\"permanent\",\"error\":\"internal error\"}") catch unreachable);
    return .{ .json = json, .exit_code = 1 };
}

fn loadScriptSource(arena: Allocator, opts: zenith_cli.AgentExec) ![]const u8 {
    if (opts.eval) |inline_code| {
        return inline_code;
    }
    if (opts.file) |path_z| {
        return readFdBounded(arena, try openReadOnly(path_z));
    }
    // Read from stdin (fd 0) until EOF (heredoc / pipe).
    return readFdBoundedNoClose(arena, 0);
}

fn openReadOnly(path_z: [:0]const u8) !posix.fd_t {
    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    return fd;
}

fn readFdBounded(arena: Allocator, fd: posix.fd_t) ![]u8 {
    return readFdBoundedLimit(arena, fd, agent_script.MAX_SCRIPT_BYTES);
}

fn readFdBoundedLimit(arena: Allocator, fd: posix.fd_t, max_bytes: usize) ![]u8 {
    defer _ = std.c.close(fd);
    return readFdBoundedNoCloseLimit(arena, fd, max_bytes);
}

fn readFdBoundedNoClose(arena: Allocator, fd: posix.fd_t) ![]u8 {
    return readFdBoundedNoCloseLimit(arena, fd, agent_script.MAX_SCRIPT_BYTES);
}

fn readFdBoundedNoCloseLimit(arena: Allocator, fd: posix.fd_t, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const rc = std.c.read(fd, &buf, buf.len);
        if (rc == 0) break;
        if (rc < 0) {
            const err = std.c.errno(rc);
            if (err == .INTR) continue;
            return error.ReadFailed;
        }
        const chunk = buf[0..@intCast(rc)];
        if (out.items.len + chunk.len > max_bytes) {
            return error.ScriptTooLarge;
        }
        try out.appendSlice(arena, chunk);
    }
    return out.items;
}

pub fn loadInitScripts(arena: Allocator, paths: []const [:0]const u8) ![]const []const u8 {
    if (paths.len == 0) return &.{};
    const scripts = try arena.alloc([]const u8, paths.len);
    var total_bytes: usize = 0;
    for (paths, 0..) |path_z, idx| {
        const remaining = context_pool.MAX_INIT_SCRIPTS_BYTES - total_bytes;
        const fd = try openReadOnly(path_z);
        const bytes = readFdBoundedLimit(arena, fd, remaining) catch |err| switch (err) {
            error.ScriptTooLarge => return error.InitScriptsTooLarge,
            else => return err,
        };
        if (std.mem.findScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes)) {
            return error.InvalidInitScriptEncoding;
        }
        total_bytes += bytes.len;
        scripts[idx] = bytes;
    }
    return scripts;
}

pub fn loadResponseRules(arena: Allocator, path_opt: ?[:0]const u8) !?std.json.Value {
    const path_z = path_opt orelse return null;
    const fd = try openReadOnly(path_z);
    const bytes = readFdBoundedLimit(arena, fd, MAX_RESPONSE_RULES_BYTES) catch |err| switch (err) {
        error.ScriptTooLarge => return error.ResponseRulesTooLarge,
        else => return err,
    };
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    var parsed_rules = try response_rules.ResponseRules.init(arena, trimmed);
    parsed_rules.deinit();
    return try std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{ .parse_numbers = false });
}

pub fn resolvePathAgainstCwd(arena: Allocator, path: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    if (std.fs.path.isAbsolute(path)) return path;
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(lp.io, ".", arena);
    return try std.fmt.allocPrint(arena, "{s}/{s}", .{ cwd, path });
}

pub fn fileExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(lp.io, path, .{}) catch return false;
    return true;
}

pub fn resolveEffectiveSessionDir(arena: Allocator, override: ?[]const u8) ![]const u8 {
    if (override) |dir| return dir;
    return try session_store.resolveSessionDir(arena);
}

fn isDaemonAlive(arena: Allocator, socket_path: []const u8) bool {
    if (socket_path.len == 0 or std.mem.findScalar(u8, socket_path, 0) != null) return false;
    const sock_z = arena.dupeSentinel(u8, socket_path, 0) catch return false;
    const fd = connectUnix(sock_z) catch return false;
    defer sys_net.close(fd);
    session_store.setSocketTimeoutMs(fd, 2000);
    const resp = rpcCall(arena, fd, 1, "Zenith.health", "{}") catch return false;
    return resp.err_msg == null;
}

pub fn runListSessions(allocator: Allocator, arena: Allocator, session_dir_override: ?[]const u8) ![]u8 {
    const sdir = try resolveEffectiveSessionDir(arena, session_dir_override);
    const items = try session_store.listSessionMetadata(allocator, sdir);
    defer {
        for (items) |item| item.deinit(allocator);
        allocator.free(items);
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };

    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("sessions");
    try jws.beginArray();
    for (items) |meta| {
        const alive = isDaemonAlive(arena, meta.socket_path);
        try jws.beginObject();
        try jws.objectField("name");
        try jws.write(SafeString.wrap(meta.name));
        try jws.objectField("pid");
        try jws.write(meta.pid);
        try jws.objectField("socket");
        try jws.write(SafeString.wrap(meta.socket_path));
        try jws.objectField("context_id");
        try jws.write(SafeString.wrap(meta.context_id));
        try jws.objectField("alive");
        try jws.write(alive);
        try jws.endObject();
    }
    try jws.endArray();
    try jws.endObject();
    return try aw.toOwnedSlice();
}

pub fn runCloseSession(allocator: Allocator, arena: Allocator, session_dir_override: ?[]const u8, name: []const u8) ![]u8 {
    try session_store.validateSessionName(name);
    const sdir = try resolveEffectiveSessionDir(arena, session_dir_override);

    var had_metadata = false;
    var socket_to_clean: ?[]const u8 = null;

    if (session_store.readSessionMetadata(arena, sdir, name)) |maybe_meta| {
        if (maybe_meta) |meta| {
            had_metadata = true;
            socket_to_clean = meta.socket_path;

            var health_pid_matched = false;
            if (meta.socket_path.len > 0 and std.mem.findScalar(u8, meta.socket_path, 0) == null) {
                if (arena.dupeSentinel(u8, meta.socket_path, 0)) |sock_z| {
                    if (connectUnix(sock_z)) |fd| {
                        defer sys_net.close(fd);
                        session_store.setSocketTimeoutMs(fd, 2000);
                        if (rpcCall(arena, fd, 1, "Zenith.health", "{}")) |hresp| {
                            if (hresp.err_msg == null) {
                                if (std.json.parseFromSliceLeaky(std.json.Value, arena, hresp.result_json, .{})) |hp| {
                                    if (hp == .object) {
                                        if (hp.object.get("pid")) |pv| {
                                            if (pv == .integer and pv.integer == meta.pid) {
                                                health_pid_matched = true;
                                            }
                                        }
                                    }
                                } else |_| {}
                            }
                        } else |_| {}

                        if (meta.context_id.len > 0) {
                            const disp_params = std.fmt.allocPrint(arena, "{{\"context_id\":{f}}}", .{std.json.fmt(meta.context_id, .{})}) catch "";
                            if (disp_params.len > 0) {
                                _ = rpcCall(arena, fd, 2, "Zenith.disposeContext", disp_params) catch {};
                            }
                        }
                    } else |_| {}
                } else |_| {}
            }

            session_store.terminateDaemonPid(allocator, meta.pid, meta.socket_path, health_pid_matched);
        }
    } else |err| switch (err) {
        error.InvalidMetadata => had_metadata = true,
        else => return err,
    }

    session_store.cleanupStaleSession(allocator, sdir, name, socket_to_clean);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("ok");
    try jws.write(true);
    try jws.objectField("closed");
    try jws.write(had_metadata);
    try jws.objectField("session");
    try jws.write(SafeString.wrap(name));
    try jws.endObject();
    return try aw.toOwnedSlice();
}

fn runInProcess(
    allocator: Allocator,
    arena: Allocator,
    app: *lp.App,
    opts: zenith_cli.AgentExec,
    validated: agent_script.ValidatedScriptRequest,
    init_scripts: []const []const u8,
    rules_val: ?std.json.Value,
    state_file_abs: ?[]const u8,
) ![]u8 {
    if (opts.timezone) |tz| {
        if (tz.len > 0 and app.config.timezone() != null) {
            timezone_mod.applyPlatformTimezone(tz) catch {
                return buildOutcomeErrorJson(allocator, .permanent, "unknown timezone id");
            };
        }
    }

    var pool = context_pool.ContextPool.init(app, 1);
    defer pool.deinit();

    const create_params = try buildCreateContextParamsJson(arena, opts, init_scripts, rules_val);
    const create_res = pool.createContext(create_params);
    defer create_res.deinit(pool.allocator);

    const ctx_id = switch (create_res) {
        .ok => |bytes| try extractJsonStringField(arena, bytes, "context_id"),
        .err => |e| return buildOutcomeErrorJson(
            allocator,
            if (std.mem.eql(u8, e.kind, "invalid_params") or std.mem.eql(u8, e.kind, "permanent")) .permanent else .transient,
            e.message,
        ),
    };
    defer {
        const disp = pool.disposeContext(ctx_id);
        disp.deinit(pool.allocator);
    }

    if (state_file_abs) |sf| {
        if (fileExists(sf)) {
            const load_params = try buildStateFileParamsJson(arena, ctx_id, sf);
            const load_res = pool.dispatch(ctx_id, .load_state, load_params);
            defer load_res.deinit(pool.allocator);
            switch (load_res) {
                .ok => {},
                .err => |e| return buildOutcomeErrorJson(allocator, .permanent, e.message),
            }
        }
    }

    if (opts.url) |target_url| {
        if (target_url.len > 0) {
            const nav_params = try buildNavigateParamsJson(arena, ctx_id, target_url, validated.timeout_ms);
            const nav_res = pool.dispatch(ctx_id, .navigate, nav_params);
            defer nav_res.deinit(pool.allocator);
            switch (nav_res) {
                .ok => {},
                .err => |e| return buildOutcomeErrorJson(allocator, .transient, e.message),
            }
        }
    }

    const run_params = try buildRunScriptParamsJson(arena, ctx_id, validated);
    const run_res = pool.dispatch(ctx_id, .run_script, run_params);
    defer run_res.deinit(pool.allocator);

    const outcome_bytes = switch (run_res) {
        .ok => |bytes| try allocator.dupe(u8, bytes),
        .err => |e| return buildOutcomeErrorJson(
            allocator,
            agent_script.classifyError(e.message, null),
            e.message,
        ),
    };
    errdefer allocator.free(outcome_bytes);

    if (state_file_abs) |sf| {
        const save_params = try buildStateFileParamsJson(arena, ctx_id, sf);
        const save_res = pool.dispatch(ctx_id, .save_state, save_params);
        defer save_res.deinit(pool.allocator);
        switch (save_res) {
            .ok => {},
            .err => |e| {
                allocator.free(outcome_bytes);
                return buildOutcomeErrorJson(allocator, .permanent, e.message);
            },
        }
    }

    return outcome_bytes;
}

fn runScriptOverRpcFd(
    allocator: Allocator,
    arena: Allocator,
    fd: posix.socket_t,
    ctx_id: []const u8,
    opts: zenith_cli.AgentExec,
    validated: agent_script.ValidatedScriptRequest,
    state_file_abs: ?[]const u8,
) ![]u8 {
    if (state_file_abs) |sf| {
        if (fileExists(sf)) {
            const load_params = try buildStateFileParamsJson(arena, ctx_id, sf);
            const load_resp = try rpcCall(arena, fd, 10, "Zenith.loadState", load_params);
            if (load_resp.err_msg) |msg| return buildOutcomeErrorJson(allocator, .permanent, msg);
        }
    }

    if (opts.url) |target_url| {
        if (target_url.len > 0) {
            const nav_params = try buildNavigateParamsJson(arena, ctx_id, target_url, validated.timeout_ms);
            const nav_resp = try rpcCall(arena, fd, 11, "Zenith.navigate", nav_params);
            if (nav_resp.err_msg) |msg| return buildOutcomeErrorJson(allocator, .transient, msg);
        }
    }

    const run_params = try buildRunScriptParamsJson(arena, ctx_id, validated);
    const run_resp = try rpcCall(arena, fd, 12, "Zenith.runScript", run_params);
    if (run_resp.err_msg) |msg| {
        return buildOutcomeErrorJson(allocator, agent_script.classifyError(msg, null), msg);
    }

    if (state_file_abs) |sf| {
        const save_params = try buildStateFileParamsJson(arena, ctx_id, sf);
        const save_resp = try rpcCall(arena, fd, 13, "Zenith.saveState", save_params);
        if (save_resp.err_msg) |msg| return buildOutcomeErrorJson(allocator, .permanent, msg);
    }

    return try allocator.dupe(u8, run_resp.result_json);
}

fn applyReadOnlyOverRpc(arena: Allocator, fd: posix.socket_t, rpc_id: u32, ctx_id: []const u8) !?[]const u8 {
    const ro_params = try std.fmt.allocPrint(
        arena,
        "{{\"context_id\":{f},\"read_only\":true}}",
        .{std.json.fmt(ctx_id, .{})},
    );
    const ro_resp = try rpcCall(arena, fd, rpc_id, "Zenith.setReadOnly", ro_params);
    return ro_resp.err_msg;
}

fn runViaUnixSocket(
    allocator: Allocator,
    arena: Allocator,
    sock_path: [:0]const u8,
    opts: zenith_cli.AgentExec,
    validated: agent_script.ValidatedScriptRequest,
    init_scripts: []const []const u8,
    rules_val: ?std.json.Value,
    state_file_abs: ?[]const u8,
) ![]u8 {
    const fd = try connectUnix(sock_path);
    defer sys_net.close(fd);

    var created_ctx = false;
    var ctx_id: []const u8 = opts.context_id orelse "";

    if (ctx_id.len == 0) {
        const create_params = try buildCreateContextParamsJson(arena, opts, init_scripts, rules_val);
        const resp = try rpcCall(arena, fd, 1, "Zenith.createContext", create_params);
        if (resp.err_msg) |msg| return buildOutcomeErrorJson(allocator, rpcErrorKind(resp), msg);
        ctx_id = try extractJsonStringField(arena, resp.result_json, "context_id");
        created_ctx = true;
    }
    defer if (created_ctx) {
        const disp_params = std.fmt.allocPrint(arena, "{{\"context_id\":{f}}}", .{std.json.fmt(ctx_id, .{})}) catch "";
        if (disp_params.len > 0) {
            _ = rpcCall(arena, fd, 99, "Zenith.disposeContext", disp_params) catch {};
        }
    };

    if (!created_ctx and !opts.allow_mutating) {
        if (try applyReadOnlyOverRpc(arena, fd, 2, ctx_id)) |msg| {
            return buildOutcomeErrorJson(allocator, .transient, msg);
        }
    }

    return try runScriptOverRpcFd(allocator, arena, fd, ctx_id, opts, validated, state_file_abs);
}

pub fn rpcErrorKind(resp: RpcCallResp) agent_script.ErrorKind {
    if (resp.err_kind) |ek| {
        if (std.mem.eql(u8, ek, "invalid_params") or std.mem.eql(u8, ek, "permanent")) return .permanent;
    }
    return .transient;
}

fn formatViewport(arena: Allocator, vp: ?zenith_cli.Viewport) !?[]const u8 {
    const v = vp orelse return null;
    return try std.fmt.allocPrint(arena, "{d}x{d}", .{ v.width, v.height });
}

fn strLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn formatScopeHosts(arena: Allocator, hosts: []const []const u8) !?[]const u8 {
    if (hosts.len == 0) return null;
    var norm: std.ArrayList([]const u8) = .empty;
    for (hosts) |h| {
        const trimmed = std.mem.trim(u8, h, " \t");
        if (trimmed.len > 0) try norm.append(arena, try std.ascii.allocLowerString(arena, trimmed));
    }
    if (norm.items.len == 0) return null;
    std.mem.sort([]const u8, norm.items, {}, strLessThan);
    var aw: std.Io.Writer.Allocating = .init(arena);
    var prev: ?[]const u8 = null;
    for (norm.items) |item| {
        if (prev) |p| if (std.mem.eql(u8, p, item)) continue;
        if (prev != null) try aw.writer.writeByte(',');
        try aw.writer.writeAll(item);
        prev = item;
    }
    return aw.written();
}

fn buildSessionMetadata(
    name: []const u8,
    pid: i32,
    socket_path: []const u8,
    context_id: []const u8,
    created_at_ms: u64,
    idle_timeout_ms: u64,
    cfg: SessionCreateConfig,
    resolved_dl: ?[]const u8,
    viewport_str: ?[]const u8,
    scope_hosts_str: ?[]const u8,
) session_store.SessionMetadata {
    return .{
        .name = name,
        .pid = pid,
        .socket_path = socket_path,
        .context_id = context_id,
        .created_at_ms = created_at_ms,
        .idle_timeout_ms = idle_timeout_ms,
        .load_mode = cfg.load_mode orelse "full",
        .proxy = cfg.proxy orelse "",
        .mobile = cfg.mobile,
        .allow_private_ip = cfg.allow_private_ip,
        .read_only = !cfg.allow_mutating,
        .download_dir = resolved_dl orelse "",
        .init_scripts_count = cfg.init_scripts.len,
        .has_response_rules = cfg.response_rules != null,
        .viewport = viewport_str orelse "",
        .accept_language = cfg.accept_language orelse "",
        .scope_hosts = scope_hosts_str orelse "",
        .ignore_cert_errors = cfg.ignore_cert_errors orelse true,
        .headers_count = cfg.headers.len,
        .timezone = cfg.timezone orelse "",
        .fingerprint_seed = cfg.fingerprint_seed,
        .input_mode = cfg.input_mode orelse "auto",
    };
}

pub fn ensureNamedSession(
    allocator: Allocator,
    arena: Allocator,
    session_dir_override: ?[]const u8,
    session_name: []const u8,
    cfg: SessionCreateConfig,
) !AttachResult {
    try session_store.validateSessionName(session_name);
    const raw_dir = try resolveEffectiveSessionDir(arena, session_dir_override);
    const sdir = try session_store.ensureSessionDir(arena, raw_dir);

    const resolved_dl: ?[]const u8 = if (cfg.download_dir) |dl|
        (if (dl.len > 0) try resolvePathAgainstCwd(arena, dl) else null)
    else
        null;
    const viewport_str = try formatViewport(arena, cfg.viewport);
    const scope_hosts_str = try formatScopeHosts(arena, cfg.scope_hosts);

    if (session_store.readSessionMetadata(arena, sdir, session_name) catch null) |meta| {
        const sock_z: ?[:0]const u8 = if (meta.socket_path.len > 0 and std.mem.findScalar(u8, meta.socket_path, 0) == null)
            try arena.dupeSentinel(u8, meta.socket_path, 0)
        else
            null;

        if (sock_z) |sz| {
            if (connectUnix(sz)) |fd| {
                var fd_owned = true;
                errdefer if (fd_owned) sys_net.close(fd);

                session_store.setSocketTimeoutMs(fd, 2000);
                const hresp = rpcCall(arena, fd, 1, "Zenith.health", "{}") catch null;
                if (hresp != null and hresp.?.err_msg == null) {
                    session_store.setSocketTimeoutMs(fd, 0);

                    var need_recreate = meta.context_id.len == 0;
                    if (!need_recreate) {
                        const probe_params = try std.fmt.allocPrint(
                            arena,
                            "{{\"context_id\":{f},\"expression\":\"1\",\"timeout_ms\":5000}}",
                            .{std.json.fmt(meta.context_id, .{})},
                        );
                        const probe_resp = try rpcCall(arena, fd, 2, "Zenith.eval", probe_params);
                        if (probe_resp.err_kind) |ek| {
                            if (std.mem.eql(u8, ek, "context_not_found")) {
                                need_recreate = true;
                            }
                        }
                    }

                    if (need_recreate) {
                        const create_params = try buildCreateContextParamsJsonFromConfig(arena, cfg);
                        const cresp = try rpcCall(arena, fd, 3, "Zenith.createContext", create_params);
                        if (cresp.err_msg) |msg| {
                            sys_net.close(fd);
                            fd_owned = false;
                            return .{ .rpc_error = .{ .kind = rpcErrorKind(cresp), .message = msg } };
                        }
                        const ctx_id = try extractJsonStringField(arena, cresp.result_json, "context_id");
                        try session_store.writeSessionMetadata(
                            allocator,
                            sdir,
                            buildSessionMetadata(session_name, meta.pid, meta.socket_path, ctx_id, meta.created_at_ms, meta.idle_timeout_ms, cfg, resolved_dl, viewport_str, scope_hosts_str),
                        );
                        fd_owned = false;
                        return .{ .attached = .{
                            .fd = fd,
                            .context_id = ctx_id,
                            .socket_path = meta.socket_path,
                            .pid = meta.pid,
                            .reattached = false,
                            .warnings = &.{},
                        } };
                    }

                    const requested: session_store.RequestedConfig = .{
                        .load_mode = cfg.load_mode,
                        .proxy = cfg.proxy,
                        .mobile = if (cfg.mobile) true else null,
                        .allow_private_ip = if (cfg.allow_private_ip) true else null,
                        .read_only = if (!cfg.allow_mutating) true else null,
                        .download_dir = resolved_dl,
                        .init_scripts_count = cfg.init_scripts.len,
                        .has_response_rules = cfg.response_rules != null,
                        .viewport = viewport_str,
                        .accept_language = cfg.accept_language,
                        .scope_hosts = scope_hosts_str,
                        .ignore_cert_errors = cfg.ignore_cert_errors,
                        .headers_count = cfg.headers.len,
                        .timezone = cfg.timezone,
                        .fingerprint_seed = if (cfg.fingerprint_seed != 0) cfg.fingerprint_seed else null,
                        .input_mode = cfg.input_mode,
                    };
                    const raw_warnings = try meta.detectConflicts(arena, requested);
                    const warnings = try arena.alloc([]const u8, raw_warnings.len);
                    for (raw_warnings, 0..) |w, i| warnings[i] = w;

                    if (!cfg.allow_mutating) {
                        if (try applyReadOnlyOverRpc(arena, fd, 4, meta.context_id)) |msg| {
                            sys_net.close(fd);
                            fd_owned = false;
                            return .{ .rpc_error = .{ .kind = .transient, .message = msg } };
                        }
                    }

                    fd_owned = false;
                    return .{ .attached = .{
                        .fd = fd,
                        .context_id = meta.context_id,
                        .socket_path = meta.socket_path,
                        .pid = meta.pid,
                        .reattached = true,
                        .warnings = warnings,
                    } };
                } else {
                    sys_net.close(fd);
                    fd_owned = false;
                    session_store.cleanupStaleSession(allocator, sdir, session_name, meta.socket_path);
                }
            } else |_| {
                session_store.cleanupStaleSession(allocator, sdir, session_name, meta.socket_path);
            }
        } else {
            session_store.cleanupStaleSession(allocator, sdir, session_name, null);
        }
    }

    const sock_path = try session_store.buildSocketPath(arena, sdir, session_name);
    const daemon_pid = try session_store.spawnDetachedRpcDaemon(allocator, sock_path, 4, cfg.idle_timeout_ms, cfg.timezone);
    var daemon_committed = false;
    errdefer if (!daemon_committed) {
        session_store.terminateDaemonPid(allocator, daemon_pid, sock_path, true);
        session_store.cleanupStaleSession(allocator, sdir, session_name, sock_path);
    };

    const fd = try connectUnix(sock_path);
    var fd_owned = true;
    errdefer if (fd_owned) sys_net.close(fd);

    const create_params = try buildCreateContextParamsJsonFromConfig(arena, cfg);
    const cresp = try rpcCall(arena, fd, 1, "Zenith.createContext", create_params);
    if (cresp.err_msg) |msg| {
        sys_net.close(fd);
        fd_owned = false;
        session_store.terminateDaemonPid(allocator, daemon_pid, sock_path, true);
        session_store.cleanupStaleSession(allocator, sdir, session_name, sock_path);
        daemon_committed = true;
        return .{ .rpc_error = .{ .kind = rpcErrorKind(cresp), .message = msg } };
    }
    const ctx_id = try extractJsonStringField(arena, cresp.result_json, "context_id");

    try session_store.writeSessionMetadata(
        allocator,
        sdir,
        buildSessionMetadata(session_name, daemon_pid, sock_path, ctx_id, lp.datetime.milliTimestamp(.real), cfg.idle_timeout_ms, cfg, resolved_dl, viewport_str, scope_hosts_str),
    );
    daemon_committed = true;
    fd_owned = false;
    return .{ .attached = .{
        .fd = fd,
        .context_id = ctx_id,
        .socket_path = sock_path,
        .pid = daemon_pid,
        .reattached = false,
        .warnings = &.{},
    } };
}

fn mergeWarningsIntoJson(
    allocator: Allocator,
    arena: Allocator,
    raw_json: []u8,
    warnings: []const []const u8,
) ![]u8 {
    if (warnings.len == 0) return raw_json;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_json, .{ .parse_numbers = false }) catch return raw_json;
    if (parsed != .object) return raw_json;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    var wrote_warnings = false;
    var it = parsed.object.iterator();
    while (it.next()) |kv| {
        try jws.objectField(kv.key_ptr.*);
        if (std.mem.eql(u8, kv.key_ptr.*, "warnings") and kv.value_ptr.* == .array) {
            try jws.beginArray();
            for (kv.value_ptr.*.array.items) |item| try jws.write(item);
            for (warnings) |w| try jws.write(SafeString.wrap(w));
            try jws.endArray();
            wrote_warnings = true;
        } else {
            try jws.write(kv.value_ptr.*);
        }
    }
    if (!wrote_warnings) {
        try jws.objectField("warnings");
        try jws.beginArray();
        for (warnings) |w| try jws.write(SafeString.wrap(w));
        try jws.endArray();
    }
    try jws.endObject();
    const out = try aw.toOwnedSlice();
    allocator.free(raw_json);
    return out;
}

fn sessionConfigFromAgentExec(
    opts: zenith_cli.AgentExec,
    init_scripts: []const []const u8,
    rules_val: ?std.json.Value,
) SessionCreateConfig {
    return .{
        .allow_private_ip = opts.allow_private_ip,
        .allow_mutating = opts.allow_mutating,
        .load_mode = opts.load_mode,
        .mobile = opts.mobile,
        .proxy = opts.proxy orelse opts.http_proxy,
        .user_agent = opts.user_agent,
        .accept_language = opts.accept_language,
        .viewport = opts.viewport,
        .headers = opts.header.items,
        .scope_hosts = opts.scope_host.items,
        .ignore_cert_errors = opts.ignore_cert_errors.asOptionalBool(),
        .v8_max_heap_mb = opts.v8_max_heap_mb,
        .watchdog_ms = opts.watchdog_ms,
        .timezone = opts.timezone,
        .fingerprint_seed = opts.fingerprint_seed,
        .input_mode = opts.input_mode,
        .download_dir = opts.download_dir,
        .init_scripts = init_scripts,
        .response_rules = rules_val,
        .idle_timeout_ms = opts.idle_timeout_ms,
    };
}

fn runViaNamedSession(
    allocator: Allocator,
    arena: Allocator,
    session_dir_override: ?[]const u8,
    session_name: []const u8,
    opts: zenith_cli.AgentExec,
    validated: agent_script.ValidatedScriptRequest,
    init_scripts: []const []const u8,
    rules_val: ?std.json.Value,
    state_file_abs: ?[]const u8,
) ![]u8 {
    const cfg = sessionConfigFromAgentExec(opts, init_scripts, rules_val);
    const attached = switch (try ensureNamedSession(allocator, arena, session_dir_override, session_name, cfg)) {
        .attached => |a| a,
        .rpc_error => |e| return buildOutcomeErrorJson(allocator, e.kind, e.message),
    };
    defer attached.close();

    const outcome = try runScriptOverRpcFd(allocator, arena, attached.fd, attached.context_id, opts, validated, state_file_abs);
    errdefer allocator.free(outcome);
    return try mergeWarningsIntoJson(allocator, arena, outcome, attached.warnings);
}

pub fn buildCreateContextParamsJson(
    arena: Allocator,
    opts: zenith_cli.AgentExec,
    init_scripts: []const []const u8,
    rules_val: ?std.json.Value,
) ![]u8 {
    return buildCreateContextParamsJsonFromConfig(arena, sessionConfigFromAgentExec(opts, init_scripts, rules_val));
}

fn writeJsonField(jws: *std.json.Stringify, key: []const u8, val: anytype) !void {
    try jws.objectField(key);
    try jws.write(val);
}

pub fn buildCreateContextParamsJsonFromConfig(
    arena: Allocator,
    cfg: SessionCreateConfig,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try writeJsonField(&jws, "allow_private_ip", cfg.allow_private_ip);
    try writeJsonField(&jws, "allow_mutating", cfg.allow_mutating);
    try writeJsonField(&jws, "load_mode", cfg.load_mode orelse "full");
    try writeJsonField(&jws, "mobile", cfg.mobile);
    try writeJsonField(&jws, "csp_enforce", true);
    try writeJsonField(&jws, "sink_observe", true);
    try writeJsonField(&jws, "ignore_cert_errors", cfg.ignore_cert_errors orelse true);
    if (cfg.viewport) |vp| {
        try writeJsonField(&jws, "viewport_width", vp.width);
        try writeJsonField(&jws, "viewport_height", vp.height);
    }
    if (cfg.accept_language) |al| if (al.len > 0) try writeJsonField(&jws, "accept_language", al);
    if (cfg.headers.len > 0) {
        var dedup: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
        for (cfg.headers) |h| try dedup.put(arena, h.name, h.value);
        try jws.objectField("headers");
        try jws.beginObject();
        var it = dedup.iterator();
        while (it.next()) |kv| try writeJsonField(&jws, kv.key_ptr.*, kv.value_ptr.*);
        try jws.endObject();
    }
    if (cfg.scope_hosts.len > 0) {
        try jws.objectField("scope_hosts");
        try jws.beginArray();
        for (cfg.scope_hosts) |h| try jws.write(std.mem.trim(u8, h, " \t"));
        try jws.endArray();
    }
    if (cfg.proxy) |p| if (p.len > 0) try writeJsonField(&jws, "proxy_url", p);
    if (cfg.user_agent) |ua| if (ua.len > 0) try writeJsonField(&jws, "user_agent", ua);
    if (cfg.v8_max_heap_mb) |mb| try writeJsonField(&jws, "v8_max_heap_mb", mb);
    if (cfg.watchdog_ms) |w| try writeJsonField(&jws, "watchdog_ms", w);
    if (cfg.timezone) |tz| if (tz.len > 0) try writeJsonField(&jws, "timezone", tz);
    if (cfg.fingerprint_seed != 0) try writeJsonField(&jws, "fingerprint_seed", cfg.fingerprint_seed);
    if (cfg.input_mode) |im| if (im.len > 0) try writeJsonField(&jws, "input_mode", im);
    if (cfg.download_dir) |dl| if (dl.len > 0) try writeJsonField(&jws, "download_dir", try resolvePathAgainstCwd(arena, dl));
    if (cfg.init_scripts.len > 0) {
        try jws.objectField("init_scripts");
        try jws.beginArray();
        for (cfg.init_scripts) |src| try jws.write(src);
        try jws.endArray();
    }
    if (cfg.response_rules) |rv| try writeJsonField(&jws, "response_rules", rv);
    try jws.endObject();
    return aw.written();
}

pub fn buildStateFileParamsJson(arena: Allocator, ctx_id: []const u8, path: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .context_id = ctx_id, .path = path }, .{}, &aw.writer);
    return aw.written();
}

fn buildNavigateParamsJson(arena: Allocator, ctx_id: []const u8, url: []const u8, timeout_ms: u32) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .context_id = ctx_id, .url = url, .timeout_ms = timeout_ms }, .{}, &aw.writer);
    return aw.written();
}

fn buildRunScriptParamsJson(arena: Allocator, ctx_id: []const u8, validated: agent_script.ValidatedScriptRequest) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{
        .context_id = ctx_id,
        .script = validated.script,
        .timeout_ms = validated.timeout_ms,
        .interactive_only = validated.interactive_only,
        .include_iframes = validated.include_iframes,
        .include_trace = validated.include_trace,
        .include_snapshot = validated.include_snapshot,
        .max_snapshot_bytes = validated.max_snapshot_bytes,
    }, .{}, &aw.writer);
    return aw.written();
}

pub fn extractJsonStringField(arena: Allocator, raw_json: []const u8, field: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw_json, .{});
    if (parsed != .object) return error.InvalidResponse;
    const val = parsed.object.get(field) orelse return error.InvalidResponse;
    if (val != .string) return error.InvalidResponse;
    return val.string;
}

pub const RpcCallResp = struct {
    result_json: []const u8 = "null",
    err_msg: ?[]const u8 = null,
    err_kind: ?[]const u8 = null,
};

pub fn rpcCall(arena: Allocator, fd: posix.socket_t, id: u32, method: []const u8, params_json: []const u8) !RpcCallResp {
    const line = try std.fmt.allocPrint(
        arena,
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}\n",
        .{ id, std.json.fmt(method, .{}), params_json },
    );
    try sendAll(fd, line);
    const resp_line = try readLine(arena, fd);

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, resp_line, .{});
    if (parsed != .object) return error.InvalidResponse;
    if (parsed.object.get("error")) |err_val| {
        if (err_val == .object) {
            const kind: ?[]const u8 = if (err_val.object.get("kind")) |k| (if (k == .string) k.string else null) else null;
            if (err_val.object.get("message")) |m| {
                if (m == .string) return .{ .err_msg = m.string, .err_kind = kind };
            }
            return .{ .err_msg = "rpc error", .err_kind = kind };
        }
        return .{ .err_msg = "rpc error" };
    }
    if (parsed.object.get("result")) |res_val| {
        var aw: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(res_val, .{}, &aw.writer);
        return .{ .result_json = aw.written() };
    }
    return .{};
}

pub fn connectUnix(path: [:0]const u8) !posix.socket_t {
    var sa = std.mem.zeroes(posix.sockaddr.un);
    if (path.len >= sa.path.len) return error.InvalidArgument;
    sa.family = posix.AF.UNIX;
    @memcpy(sa.path[0..path.len], path);

    const fd = try sys_net.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    errdefer sys_net.close(fd);

    const addr_len: posix.socklen_t = @intCast(@offsetOf(posix.sockaddr.un, "path") + path.len + 1);
    const rc = std.c.connect(fd, @ptrCast(&sa), addr_len);
    if (rc < 0) return error.ConnectionRefused;
    return fd;
}

fn sendAll(fd: posix.socket_t, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const flags: u32 = if (comptime builtin.os.tag == .linux) posix.MSG.NOSIGNAL else 0;
        const rc = std.c.send(fd, bytes[pos..].ptr, bytes.len - pos, flags);
        if (rc < 0) {
            if (std.c.errno(rc) == .INTR) continue;
            return error.WriteFailed;
        }
        if (rc == 0) return error.BrokenPipe;
        pos += @intCast(rc);
    }
}

fn readLine(arena: Allocator, fd: posix.socket_t) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var ch: [1]u8 = undefined;
    while (true) {
        const rc = std.c.read(fd, &ch, 1);
        if (rc == 0) break;
        if (rc < 0) {
            if (std.c.errno(rc) == .INTR) continue;
            return error.ReadFailed;
        }
        if (ch[0] == '\n') break;
        if (out.items.len >= 16 * 1024 * 1024) return error.ResponseTooLarge;
        try out.append(arena, ch[0]);
    }
    return out.items;
}

fn buildOutcomeErrorJson(allocator: Allocator, kind: agent_script.ErrorKind, message: []const u8) ![]u8 {
    const outcome = agent_script.ScriptExecOutcome.fromError(kind, message);
    return outcome.toJsonAlloc(allocator);
}

pub fn writeStdoutLine(line: []const u8) void {
    var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
    stdout.interface.writeAll(line) catch {};
    stdout.interface.writeByte('\n') catch {};
    stdout.interface.flush() catch {};
}

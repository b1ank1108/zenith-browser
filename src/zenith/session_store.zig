const std = @import("std");
const builtin = @import("builtin");
const lp = @import("lightpanda");

const Cookie = @import("../browser/webapi/storage/Cookie.zig");
const SafeString = @import("../server/cdp/SafeString.zig");

const posix = std.posix;
const Allocator = std.mem.Allocator;

pub const DEFAULT_SESSION_NAME = "default";
pub const DEFAULT_IDLE_TIMEOUT_MS: u64 = 15 * 60 * 1000;
pub const MAX_SESSION_NAME_LEN: usize = 64;
pub const MAX_SOCKET_PATH_BYTES: usize = 99;
pub const MAX_METADATA_BYTES: usize = 64 * 1024;
pub const MAX_STATE_FILE_BYTES: usize = 16 * 1024 * 1024;
pub const STATE_FILE_VERSION: u32 = 1;

var atomic_tmp_seq: std.atomic.Value(u64) = .init(1);

pub const SessionError = error{
    InvalidSessionName,
    InvalidPath,
    InvalidMetadata,
    SessionDirError,
};

pub const StateError = error{
    InvalidPath,
    FileNotFound,
    FileTooLarge,
    InvalidStateJson,
    UnsupportedStateVersion,
    WriteFailed,
    ReadFailed,
    OutOfMemory,
};

pub const RequestedConfig = struct {
    load_mode: ?[]const u8 = null,
    proxy: ?[]const u8 = null,
    mobile: ?bool = null,
    allow_private_ip: ?bool = null,
    read_only: ?bool = null,
    download_dir: ?[]const u8 = null,
    init_scripts_count: usize = 0,
    has_response_rules: bool = false,
    viewport: ?[]const u8 = null,
    accept_language: ?[]const u8 = null,
    scope_hosts: ?[]const u8 = null,
    ignore_cert_errors: ?bool = null,
    headers_count: usize = 0,
    timezone: ?[]const u8 = null,
    fingerprint_seed: ?u64 = null,
    input_mode: ?[]const u8 = null,
};

pub fn freeWarnings(allocator: Allocator, warnings: [][]u8) void {
    for (warnings) |w| allocator.free(w);
    allocator.free(warnings);
}

fn appendWarning(
    allocator: Allocator,
    warnings: *std.ArrayList([]u8),
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!void {
    const msg = try std.fmt.allocPrint(allocator, fmt, args);
    errdefer allocator.free(msg);
    try warnings.append(allocator, msg);
}

fn appendBoolConflict(
    allocator: Allocator,
    warnings: *std.ArrayList([]u8),
    session_name: []const u8,
    flag: []const u8,
    current: bool,
    requested: ?bool,
    verb: []const u8,
) Allocator.Error!void {
    const req = requested orelse return;
    if (req == current) return;
    try appendWarning(
        allocator,
        warnings,
        "session '{s}' was created with {s}={s}; requested {s}={s} {s} on reattach",
        .{ session_name, flag, if (current) "true" else "false", flag, if (req) "true" else "false", verb },
    );
}

fn appendOptStrConflict(
    allocator: Allocator,
    warnings: *std.ArrayList([]u8),
    session_name: []const u8,
    flag: []const u8,
    current: []const u8,
    requested: ?[]const u8,
    case_insensitive: bool,
) Allocator.Error!void {
    const req = requested orelse return;
    if (req.len == 0) return;
    const same = if (case_insensitive) std.ascii.eqlIgnoreCase(current, req) else std.mem.eql(u8, current, req);
    if (same) return;
    if (current.len == 0) {
        try appendWarning(allocator, warnings, "session '{s}' was created without {s}; requested {s}={s} is ignored on reattach", .{ session_name, flag, flag, req });
    } else {
        try appendWarning(allocator, warnings, "session '{s}' was created with {s}={s}; requested {s}={s} is ignored on reattach", .{ session_name, flag, current, flag, req });
    }
}

pub const SessionMetadata = struct {
    name: []const u8,
    pid: i32,
    socket_path: []const u8,
    context_id: []const u8,
    created_at_ms: u64,
    idle_timeout_ms: u64,
    load_mode: []const u8 = "",
    proxy: []const u8 = "",
    mobile: bool = false,
    allow_private_ip: bool = false,
    read_only: bool = false,
    download_dir: []const u8 = "",
    init_scripts_count: usize = 0,
    has_response_rules: bool = false,
    viewport: []const u8 = "",
    accept_language: []const u8 = "",
    scope_hosts: []const u8 = "",
    ignore_cert_errors: bool = true,
    headers_count: usize = 0,
    timezone: []const u8 = "",
    fingerprint_seed: u64 = 0,
    input_mode: []const u8 = "",

    pub fn deinit(self: SessionMetadata, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.socket_path);
        allocator.free(self.context_id);
        allocator.free(self.load_mode);
        allocator.free(self.proxy);
        allocator.free(self.download_dir);
        allocator.free(self.viewport);
        allocator.free(self.accept_language);
        allocator.free(self.scope_hosts);
        allocator.free(self.timezone);
        allocator.free(self.input_mode);
    }

    pub fn detectConflicts(
        self: SessionMetadata,
        allocator: Allocator,
        requested: RequestedConfig,
    ) Allocator.Error![][]u8 {
        var warnings: std.ArrayList([]u8) = .empty;
        errdefer {
            for (warnings.items) |w| allocator.free(w);
            warnings.deinit(allocator);
        }

        if (requested.load_mode) |req_lm| {
            if (req_lm.len > 0 and self.load_mode.len > 0 and !std.ascii.eqlIgnoreCase(self.load_mode, req_lm)) {
                try appendWarning(allocator, &warnings, "session '{s}' was created with --load-mode={s}; requested --load-mode={s} is ignored on reattach", .{ self.name, self.load_mode, req_lm });
            }
        }
        if (requested.proxy) |req_proxy| {
            if (req_proxy.len > 0 and !std.mem.eql(u8, self.proxy, req_proxy)) {
                const desc = if (self.proxy.len == 0) "without --proxy" else "with a different --proxy";
                try appendWarning(allocator, &warnings, "session '{s}' was created {s}; requested --proxy is ignored on reattach", .{ self.name, desc });
            }
        }
        try appendBoolConflict(allocator, &warnings, self.name, "mobile", self.mobile, requested.mobile, "is ignored");
        try appendBoolConflict(allocator, &warnings, self.name, "allow_private_ip", self.allow_private_ip, requested.allow_private_ip, "is ignored");
        try appendBoolConflict(allocator, &warnings, self.name, "read_only", self.read_only, requested.read_only, "differs");
        try appendBoolConflict(allocator, &warnings, self.name, "ignore_cert_errors", self.ignore_cert_errors, requested.ignore_cert_errors, "is ignored");
        try appendOptStrConflict(allocator, &warnings, self.name, "--download-dir", trimTrailingSlashes(self.download_dir), if (requested.download_dir) |d| trimTrailingSlashes(d) else null, false);
        try appendOptStrConflict(allocator, &warnings, self.name, "--viewport", self.viewport, requested.viewport, true);
        try appendOptStrConflict(allocator, &warnings, self.name, "--accept-language", self.accept_language, requested.accept_language, false);
        try appendOptStrConflict(allocator, &warnings, self.name, "--scope-host", self.scope_hosts, requested.scope_hosts, true);
        if (requested.init_scripts_count > 0) {
            try appendWarning(allocator, &warnings, "session '{s}' was created with {d} --init-script file(s); {d} requested --init-script file(s) ignored on reattach", .{ self.name, self.init_scripts_count, requested.init_scripts_count });
        }
        if (requested.has_response_rules) {
            try appendWarning(allocator, &warnings, "session '{s}' was created {s} --response-rules; requested --response-rules is ignored on reattach", .{ self.name, if (self.has_response_rules) "with" else "without" });
        }
        if (requested.headers_count > 0) {
            try appendWarning(allocator, &warnings, "session '{s}' was created with {d} --header entry(ies); {d} requested --header entry(ies) ignored on reattach", .{ self.name, self.headers_count, requested.headers_count });
        }
        try appendOptStrConflict(allocator, &warnings, self.name, "--timezone", self.timezone, requested.timezone, false);
        if (requested.fingerprint_seed) |req_seed| {
            if (req_seed != self.fingerprint_seed) {
                if (self.fingerprint_seed == 0) {
                    try appendWarning(allocator, &warnings, "session '{s}' was created without --fingerprint-seed; requested --fingerprint-seed={d} is ignored on reattach", .{ self.name, req_seed });
                } else {
                    try appendWarning(allocator, &warnings, "session '{s}' was created with --fingerprint-seed={d}; requested --fingerprint-seed={d} is ignored on reattach", .{ self.name, self.fingerprint_seed, req_seed });
                }
            }
        }
        if (requested.input_mode) |req_im| {
            if (req_im.len > 0) {
                const cur_im = if (self.input_mode.len > 0) self.input_mode else "auto";
                if (!std.ascii.eqlIgnoreCase(cur_im, req_im)) {
                    try appendWarning(allocator, &warnings, "session '{s}' was created with --input-mode={s}; requested --input-mode={s} is ignored on reattach", .{ self.name, cur_im, req_im });
                }
            }
        }

        return try warnings.toOwnedSlice(allocator);
    }
};

pub const EnvOverrides = struct {
    session_dir: ?[]const u8 = null,
    browser_tmpdir: ?[]const u8 = null,
    tmpdir: ?[]const u8 = null,
    uid: ?u32 = null,
};

pub fn validateSessionName(name: []const u8) SessionError!void {
    if (name.len == 0 or name.len > MAX_SESSION_NAME_LEN) return error.InvalidSessionName;
    if (std.mem.eql(u8, name, ".") or std.mem.indexOf(u8, name, "..") != null) {
        return error.InvalidSessionName;
    }
    for (name) |c| {
        const ok = (c >= 'A' and c <= 'Z') or
            (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or
            c == '.' or c == '_' or c == '-';
        if (!ok) return error.InvalidSessionName;
    }
}

fn getenvSlice(name: [:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name.ptr) orelse return null;
    const s = std.mem.span(raw);
    if (s.len == 0) return null;
    return s;
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') : (end -= 1) {}
    return path[0..end];
}

pub fn resolveSessionDirWithEnv(allocator: Allocator, env: EnvOverrides) ![]u8 {
    if (env.session_dir) |dir| {
        if (dir.len > 0) return try allocator.dupe(u8, trimTrailingSlashes(dir));
    }
    if (env.browser_tmpdir) |tmp| {
        if (tmp.len > 0) {
            return try std.fmt.allocPrint(allocator, "{s}/sessions", .{trimTrailingSlashes(tmp)});
        }
    }
    const uid: u32 = env.uid orelse @intCast(std.c.getuid());
    if (env.tmpdir) |tmp| {
        if (tmp.len > 0) {
            return try std.fmt.allocPrint(allocator, "{s}/zenith-browser-sessions-{d}", .{ trimTrailingSlashes(tmp), uid });
        }
    }
    return try std.fmt.allocPrint(allocator, "/tmp/zenith-browser-sessions-{d}", .{uid});
}

pub fn resolveSessionDir(allocator: Allocator) ![]u8 {
    return resolveSessionDirWithEnv(allocator, .{
        .session_dir = getenvSlice("ZENITH_BROWSER_SESSION_DIR"),
        .browser_tmpdir = getenvSlice("ZENITH_BROWSER_TMPDIR"),
        .tmpdir = getenvSlice("TMPDIR"),
        .uid = @intCast(std.c.getuid()),
    });
}

pub fn ensureSessionDir(allocator: Allocator, dir_path: []const u8) ![:0]u8 {
    if (dir_path.len == 0 or std.mem.findScalar(u8, dir_path, 0) != null) {
        return error.InvalidPath;
    }
    try std.Io.Dir.cwd().createDirPath(lp.io, dir_path);
    const real = try std.Io.Dir.cwd().realPathFileAlloc(lp.io, dir_path, allocator);
    errdefer allocator.free(real);

    if (std.c.chmod(real.ptr, 0o700) != 0) {
        return error.SessionDirError;
    }
    return real;
}

pub fn buildSocketPath(allocator: Allocator, session_dir: []const u8, name: []const u8) ![:0]u8 {
    try validateSessionName(name);
    if (session_dir.len == 0 or std.mem.findScalar(u8, session_dir, 0) != null) {
        return error.InvalidPath;
    }
    const dir = trimTrailingSlashes(session_dir);

    const direct_len = dir.len + 1 + name.len + ".sock".len;
    if (direct_len <= MAX_SOCKET_PATH_BYTES) {
        return try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.sock", .{ dir, name }, 0);
    }

    const name_hash = std.hash.Wyhash.hash(0, name);
    const hashed_in_dir_len = dir.len + "/s-".len + 16 + ".sock".len;
    if (hashed_in_dir_len <= MAX_SOCKET_PATH_BYTES) {
        return try std.fmt.allocPrintSentinel(allocator, "{s}/s-{x:0>16}.sock", .{ dir, name_hash }, 0);
    }

    var hasher = std.hash.Wyhash.init(0);
    hasher.update(dir);
    hasher.update("\x00");
    hasher.update(name);
    const combined_hash = hasher.final();
    const uid: u32 = @intCast(std.c.getuid());
    return try std.fmt.allocPrintSentinel(allocator, "/tmp/zb-s-{d}-{x:0>16}.sock", .{ uid, combined_hash }, 0);
}

pub fn metadataPath(allocator: Allocator, session_dir: []const u8, name: []const u8) ![:0]u8 {
    try validateSessionName(name);
    if (session_dir.len == 0 or std.mem.findScalar(u8, session_dir, 0) != null) {
        return error.InvalidPath;
    }
    const dir = trimTrailingSlashes(session_dir);
    return try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.json", .{ dir, name }, 0);
}

pub fn writeFileAtomic0600(allocator: Allocator, path: []const u8, content: []const u8) !void {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) {
        return error.InvalidPath;
    }
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) {
            std.Io.Dir.cwd().createDirPath(lp.io, parent) catch return error.WriteFailed;
        }
    }

    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    const pid = std.c.getpid();
    var attempt: u32 = 0;
    var tmp_z: [:0]u8 = undefined;
    var fd: posix.fd_t = -1;

    while (attempt < 16) : (attempt += 1) {
        const seq = atomic_tmp_seq.fetchAdd(1, .monotonic);
        tmp_z = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp.{d}.{d}", .{ path, pid, seq }, 0);
        const rc = std.c.open(
            tmp_z.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
            @as(std.c.mode_t, 0o600),
        );
        if (rc >= 0) {
            fd = rc;
            break;
        }
        const err = std.c.errno(rc);
        allocator.free(tmp_z);
        if (err == .EXIST) continue;
        return error.WriteFailed;
    }
    if (fd < 0) return error.WriteFailed;
    defer allocator.free(tmp_z);

    var renamed = false;
    defer if (!renamed) {
        _ = std.c.unlink(tmp_z.ptr);
    };

    var fd_open = true;
    defer if (fd_open) {
        _ = std.c.close(fd);
    };

    if (std.c.fchmod(fd, 0o600) != 0) return error.WriteFailed;

    var written: usize = 0;
    while (written < content.len) {
        const n = std.c.write(fd, content[written..].ptr, content.len - written);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return error.WriteFailed;
        }
        if (n == 0) return error.WriteFailed;
        written += @intCast(n);
    }

    _ = std.c.close(fd);
    fd_open = false;

    if (std.c.rename(tmp_z.ptr, path_z.ptr) != 0) {
        return error.WriteFailed;
    }
    renamed = true;
}

fn writeJsonField(jws: *std.json.Stringify, key: []const u8, val: anytype) !void {
    try jws.objectField(key);
    try jws.write(val);
}

pub fn writeSessionMetadata(allocator: Allocator, session_dir: []const u8, meta: SessionMetadata) !void {
    try validateSessionName(meta.name);
    const mpath = try metadataPath(allocator, session_dir, meta.name);
    defer allocator.free(mpath);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try writeJsonField(&jws, "name", SafeString.wrap(meta.name));
    try writeJsonField(&jws, "pid", meta.pid);
    try writeJsonField(&jws, "socket_path", SafeString.wrap(meta.socket_path));
    try writeJsonField(&jws, "context_id", SafeString.wrap(meta.context_id));
    try writeJsonField(&jws, "created_at_ms", meta.created_at_ms);
    try writeJsonField(&jws, "idle_timeout_ms", meta.idle_timeout_ms);
    try writeJsonField(&jws, "load_mode", SafeString.wrap(meta.load_mode));
    try writeJsonField(&jws, "proxy", SafeString.wrap(meta.proxy));
    try writeJsonField(&jws, "mobile", meta.mobile);
    try writeJsonField(&jws, "allow_private_ip", meta.allow_private_ip);
    try writeJsonField(&jws, "read_only", meta.read_only);
    try writeJsonField(&jws, "download_dir", SafeString.wrap(meta.download_dir));
    try writeJsonField(&jws, "init_scripts_count", meta.init_scripts_count);
    try writeJsonField(&jws, "has_response_rules", meta.has_response_rules);
    try writeJsonField(&jws, "viewport", SafeString.wrap(meta.viewport));
    try writeJsonField(&jws, "accept_language", SafeString.wrap(meta.accept_language));
    try writeJsonField(&jws, "scope_hosts", SafeString.wrap(meta.scope_hosts));
    try writeJsonField(&jws, "ignore_cert_errors", meta.ignore_cert_errors);
    try writeJsonField(&jws, "headers_count", meta.headers_count);
    try writeJsonField(&jws, "timezone", SafeString.wrap(meta.timezone));
    try writeJsonField(&jws, "fingerprint_seed", meta.fingerprint_seed);
    try writeJsonField(&jws, "input_mode", SafeString.wrap(meta.input_mode));
    try jws.endObject();
    try aw.writer.writeByte('\n');

    try writeFileAtomic0600(allocator, mpath, aw.written());
}

const RawMetadata = struct {
    name: []const u8 = "",
    pid: i32 = 0,
    socket_path: []const u8 = "",
    context_id: []const u8 = "",
    created_at_ms: u64 = 0,
    idle_timeout_ms: u64 = DEFAULT_IDLE_TIMEOUT_MS,
    load_mode: []const u8 = "",
    proxy: []const u8 = "",
    mobile: bool = false,
    allow_private_ip: bool = false,
    read_only: bool = false,
    download_dir: []const u8 = "",
    init_scripts_count: usize = 0,
    has_response_rules: bool = false,
    viewport: []const u8 = "",
    accept_language: []const u8 = "",
    scope_hosts: []const u8 = "",
    ignore_cert_errors: bool = true,
    headers_count: usize = 0,
    timezone: []const u8 = "",
    fingerprint_seed: u64 = 0,
    input_mode: []const u8 = "",
};

pub fn readSessionMetadata(allocator: Allocator, session_dir: []const u8, name: []const u8) !?SessionMetadata {
    try validateSessionName(name);
    const mpath = try metadataPath(allocator, session_dir, name);
    defer allocator.free(mpath);

    const bytes = std.Io.Dir.cwd().readFileAlloc(lp.io, mpath, allocator, .limited(MAX_METADATA_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return error.InvalidMetadata,
    };
    defer allocator.free(bytes);

    return parseSessionMetadataJson(allocator, bytes) catch return error.InvalidMetadata;
}

fn parseSessionMetadataJson(allocator: Allocator, bytes: []const u8) !SessionMetadata {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const raw = try std.json.parseFromSliceLeaky(RawMetadata, arena_inst.allocator(), bytes, .{
        .ignore_unknown_fields = true,
    });
    try validateSessionName(raw.name);
    if (raw.socket_path.len == 0 or std.mem.findScalar(u8, raw.socket_path, 0) != null) {
        return error.InvalidMetadata;
    }

    const owned_name = try allocator.dupe(u8, raw.name);
    errdefer allocator.free(owned_name);
    const owned_sock = try allocator.dupe(u8, raw.socket_path);
    errdefer allocator.free(owned_sock);
    const owned_ctx = try allocator.dupe(u8, raw.context_id);
    errdefer allocator.free(owned_ctx);
    const owned_load_mode = try allocator.dupe(u8, raw.load_mode);
    errdefer allocator.free(owned_load_mode);
    const owned_proxy = try allocator.dupe(u8, raw.proxy);
    errdefer allocator.free(owned_proxy);
    const owned_download_dir = try allocator.dupe(u8, raw.download_dir);
    errdefer allocator.free(owned_download_dir);
    const owned_viewport = try allocator.dupe(u8, raw.viewport);
    errdefer allocator.free(owned_viewport);
    const owned_accept_lang = try allocator.dupe(u8, raw.accept_language);
    errdefer allocator.free(owned_accept_lang);
    const owned_scope_hosts = try allocator.dupe(u8, raw.scope_hosts);
    errdefer allocator.free(owned_scope_hosts);
    const owned_timezone = try allocator.dupe(u8, raw.timezone);
    errdefer allocator.free(owned_timezone);
    const owned_input_mode = try allocator.dupe(u8, raw.input_mode);
    errdefer allocator.free(owned_input_mode);

    return .{
        .name = owned_name,
        .pid = raw.pid,
        .socket_path = owned_sock,
        .context_id = owned_ctx,
        .created_at_ms = raw.created_at_ms,
        .idle_timeout_ms = raw.idle_timeout_ms,
        .load_mode = owned_load_mode,
        .proxy = owned_proxy,
        .mobile = raw.mobile,
        .allow_private_ip = raw.allow_private_ip,
        .read_only = raw.read_only,
        .download_dir = owned_download_dir,
        .init_scripts_count = raw.init_scripts_count,
        .has_response_rules = raw.has_response_rules,
        .viewport = owned_viewport,
        .accept_language = owned_accept_lang,
        .scope_hosts = owned_scope_hosts,
        .ignore_cert_errors = raw.ignore_cert_errors,
        .headers_count = raw.headers_count,
        .timezone = owned_timezone,
        .fingerprint_seed = raw.fingerprint_seed,
        .input_mode = owned_input_mode,
    };
}

fn metadataLessThan(_: void, a: SessionMetadata, b: SessionMetadata) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

pub fn listSessionMetadata(allocator: Allocator, session_dir: []const u8) ![]SessionMetadata {
    var dir = std.Io.Dir.cwd().openDir(lp.io, session_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return try allocator.alloc(SessionMetadata, 0),
        else => return err,
    };
    defer dir.close(lp.io);

    var list: std.ArrayList(SessionMetadata) = .empty;
    errdefer {
        for (list.items) |item| item.deinit(allocator);
        list.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(lp.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        if (std.mem.indexOf(u8, entry.name, ".tmp.") != null) continue;
        const stem = entry.name[0 .. entry.name.len - ".json".len];
        validateSessionName(stem) catch continue;

        const maybe_meta = readSessionMetadata(allocator, session_dir, stem) catch continue;
        if (maybe_meta) |meta| {
            try list.append(allocator, meta);
        }
    }

    std.mem.sort(SessionMetadata, list.items, {}, metadataLessThan);
    return try list.toOwnedSlice(allocator);
}

pub fn cleanupStaleSession(allocator: Allocator, session_dir: []const u8, name: []const u8, socket_path: ?[]const u8) void {
    if (metadataPath(allocator, session_dir, name)) |mpath| {
        defer allocator.free(mpath);
        _ = std.c.unlink(mpath.ptr);
    } else |_| {}

    if (socket_path) |sp| {
        if (sp.len > 0 and std.mem.findScalar(u8, sp, 0) == null) {
            if (allocator.dupeSentinel(u8, sp, 0)) |sp_z| {
                defer allocator.free(sp_z);
                _ = std.c.unlink(sp_z.ptr);
            } else |_| {}
        }
    }

    if (buildSocketPath(allocator, session_dir, name)) |derived| {
        defer allocator.free(derived);
        _ = std.c.unlink(derived.ptr);
    } else |_| {}
}

pub const StateCounts = struct {
    cookies: usize = 0,
    origins: usize = 0,
};

fn writeStateJson(session: *lp.Session, w: *std.Io.Writer) !StateCounts {
    var jws: std.json.Stringify = .{ .writer = w };
    var cookie_count: usize = 0;
    var origin_count: usize = 0;

    try jws.beginObject();
    try writeJsonField(&jws, "version", STATE_FILE_VERSION);
    try jws.objectField("cookies");
    try jws.beginArray();
    var c_it = session.cookie_jar.iterator();
    while (c_it.next()) |c| {
        try jws.beginObject();
        try writeJsonField(&jws, "name", SafeString.wrap(c.name));
        try writeJsonField(&jws, "value", SafeString.wrap(c.value));
        try writeJsonField(&jws, "domain", SafeString.wrap(c.domain));
        try writeJsonField(&jws, "path", SafeString.wrap(c.path));
        try writeJsonField(&jws, "secure", c.secure);
        try writeJsonField(&jws, "http_only", c.http_only);
        if (!c.same_site_default) try writeJsonField(&jws, "same_site", @tagName(c.same_site));
        if (c.expires) |exp| if (std.math.isFinite(exp)) {
            if (@trunc(exp) == exp and exp >= 0 and exp <= 9_007_199_254_740_991.0) {
                try writeJsonField(&jws, "expires", @as(i64, @intFromFloat(exp)));
            } else try writeJsonField(&jws, "expires", exp);
        };
        try jws.endObject();
        cookie_count += 1;
    }
    try jws.endArray();

    try jws.objectField("origins");
    try jws.beginObject();
    var o_it = session.storage_shed._origins.iterator();
    while (o_it.next()) |entry| {
        const bucket = entry.value_ptr.*;
        if (bucket.local._data.count() == 0 and bucket.session._data.count() == 0) continue;
        try SafeString.writeObjectField(&jws, entry.key_ptr.*);
        try jws.beginObject();
        inline for (.{ .{ "local_storage", bucket.local }, .{ "session_storage", bucket.session } }) |pair| {
            try jws.objectField(pair[0]);
            try jws.beginObject();
            var sit = pair[1]._data.iterator();
            while (sit.next()) |kv| {
                try SafeString.writeObjectField(&jws, kv.key_ptr.*);
                try jws.write(SafeString.wrap(kv.value_ptr.*));
            }
            try jws.endObject();
        }
        try jws.endObject();
        origin_count += 1;
    }
    try jws.endObject();
    try jws.endObject();
    try w.writeByte('\n');
    return .{ .cookies = cookie_count, .origins = origin_count };
}

pub fn saveStateToFile(session: *lp.Session, allocator: Allocator, path: []const u8) StateError!StateCounts {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    session.cookie_jar.removeExpired(null);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const counts = writeStateJson(session, &aw.writer) catch return error.OutOfMemory;
    writeFileAtomic0600(allocator, path, aw.written()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => return error.InvalidPath,
        else => return error.WriteFailed,
    };
    return counts;
}

const ParsedOriginStorage = struct {
    origin: []const u8,
    local: ?std.json.ObjectMap,
    session: ?std.json.ObjectMap,
};

fn buildCookieFromJsonObj(jar_allocator: Allocator, arena: Allocator, obj: std.json.ObjectMap) StateError!Cookie {
    const name_val = obj.get("name") orelse return error.InvalidStateJson;
    const value_val = obj.get("value") orelse return error.InvalidStateJson;
    const domain_val = obj.get("domain") orelse return error.InvalidStateJson;
    if (name_val != .string or value_val != .string or domain_val != .string) {
        return error.InvalidStateJson;
    }

    const path_str: []const u8 = if (obj.get("path")) |pv| blk: {
        if (pv != .string) return error.InvalidStateJson;
        break :blk if (pv.string.len > 0) pv.string else "/";
    } else "/";

    const secure: bool = if (obj.get("secure")) |sv| blk: {
        if (sv != .bool) return error.InvalidStateJson;
        break :blk sv.bool;
    } else false;

    const http_only: bool = if (obj.get("http_only")) |hv| blk: {
        if (hv != .bool) return error.InvalidStateJson;
        break :blk hv.bool;
    } else false;

    const same_site: ?Cookie.SameSite = if (obj.get("same_site")) |ssv| switch (ssv) {
        .null => null,
        .string => |s| Cookie.SameSite.parse(s) orelse return error.InvalidStateJson,
        else => return error.InvalidStateJson,
    } else null;

    if (same_site == .none and !secure) return error.InvalidStateJson;

    const expires: ?f64 = if (obj.get("expires")) |ev| switch (ev) {
        .null => null,
        .integer => |iv| @as(f64, @floatFromInt(iv)),
        .float => |fv| blk: {
            if (!std.math.isFinite(fv)) return error.InvalidStateJson;
            break :blk fv;
        },
        .number_string => |ns| blk: {
            const parsed = std.fmt.parseFloat(f64, ns) catch return error.InvalidStateJson;
            if (!std.math.isFinite(parsed)) return error.InvalidStateJson;
            break :blk parsed;
        },
        else => return error.InvalidStateJson,
    } else null;

    const raw_domain = domain_val.string;
    const dotted = std.mem.startsWith(u8, raw_domain, ".");
    const host = raw_domain[@intFromBool(dotted)..];
    if (host.len == 0) return error.InvalidStateJson;

    const cookie_url = std.fmt.allocPrintSentinel(
        arena,
        "{s}://{s}/",
        .{ if (secure) "https" else "http", host },
        0,
    ) catch return error.OutOfMemory;

    return Cookie.fromFields(jar_allocator, cookie_url, .{
        .name = name_val.string,
        .value = value_val.string,
        .domain = if (dotted) raw_domain else null,
        .path = path_str,
        .expires = expires,
        .secure = secure,
        .http_only = http_only,
        .same_site = same_site,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidStateJson,
    };
}

fn validateStorageMap(val: std.json.Value) StateError!std.json.ObjectMap {
    if (val != .object) return error.InvalidStateJson;
    var it = val.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) return error.InvalidStateJson;
    }
    return val.object;
}

pub fn loadStateFromFile(session: *lp.Session, allocator: Allocator, path: []const u8) StateError!StateCounts {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) {
        return error.InvalidPath;
    }

    const bytes = std.Io.Dir.cwd().readFileAlloc(lp.io, path, allocator, .limited(MAX_STATE_FILE_BYTES)) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.StreamTooLong => return error.FileTooLarge,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ReadFailed,
    };
    defer allocator.free(bytes);

    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidStateJson,
    };
    if (root != .object) return error.InvalidStateJson;

    const version_val = root.object.get("version") orelse return error.InvalidStateJson;
    if (version_val != .integer) return error.InvalidStateJson;
    if (version_val.integer != STATE_FILE_VERSION) return error.UnsupportedStateVersion;

    var staged_cookies: std.ArrayList(Cookie) = .empty;
    var transferred_cookies: usize = 0;
    defer {
        for (staged_cookies.items[transferred_cookies..]) |c| c.deinit();
        staged_cookies.deinit(allocator);
    }

    const now = lp.datetime.timestamp(.real);
    const now_f: f64 = @floatFromInt(now);

    if (root.object.get("cookies")) |cookies_val| {
        if (cookies_val != .array) return error.InvalidStateJson;
        for (cookies_val.array.items) |item| {
            if (item != .object) return error.InvalidStateJson;
            const c = try buildCookieFromJsonObj(session.cookie_jar.allocator, arena, item.object);
            if (c.expires) |exp| {
                if (exp <= now_f) {
                    c.deinit();
                    continue;
                }
            }
            staged_cookies.append(allocator, c) catch {
                c.deinit();
                return error.OutOfMemory;
            };
        }
    }

    var staged_origins: std.ArrayList(ParsedOriginStorage) = .empty;
    if (root.object.get("origins")) |origins_val| {
        if (origins_val != .object) return error.InvalidStateJson;
        var it = origins_val.object.iterator();
        while (it.next()) |entry| {
            if (entry.key_ptr.*.len == 0) return error.InvalidStateJson;
            if (entry.value_ptr.* != .object) return error.InvalidStateJson;
            const o_obj = entry.value_ptr.*.object;
            const local_map: ?std.json.ObjectMap = if (o_obj.get("local_storage")) |lv|
                try validateStorageMap(lv)
            else
                null;
            const sess_map: ?std.json.ObjectMap = if (o_obj.get("session_storage")) |sv|
                try validateStorageMap(sv)
            else
                null;
            staged_origins.append(arena, .{
                .origin = entry.key_ptr.*,
                .local = local_map,
                .session = sess_map,
            }) catch return error.OutOfMemory;
        }
    }

    session.cookie_jar.clearRetainingCapacity();
    for (staged_cookies.items) |cookie| {
        transferred_cookies += 1;
        session.cookie_jar.add(cookie, now, true) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidStateJson,
        };
    }

    var existing_it = session.storage_shed._origins.valueIterator();
    while (existing_it.next()) |b_ptr| {
        b_ptr.*.local.clear();
        b_ptr.*.session.clear();
    }

    const storage_alloc = session.browser.app.allocator;
    for (staged_origins.items) |orig| {
        const bucket = session.storage_shed.getOrPut(storage_alloc, orig.origin) catch return error.OutOfMemory;
        if (orig.local) |lmap| {
            var lit = lmap.iterator();
            while (lit.next()) |kv| {
                bucket.local.setItem(kv.key_ptr.*, kv.value_ptr.*.string) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidStateJson,
                };
            }
        }
        if (orig.session) |smap| {
            var sit = smap.iterator();
            while (sit.next()) |kv| {
                bucket.session.setItem(kv.key_ptr.*, kv.value_ptr.*.string) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidStateJson,
                };
            }
        }
    }

    return .{
        .cookies = session.cookie_jar.len,
        .origins = staged_origins.items.len,
    };
}

pub fn setSocketTimeoutMs(fd: posix.socket_t, timeout_ms: u32) void {
    const tv: std.c.timeval = .{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast((timeout_ms % 1000) * 1000),
    };
    _ = std.c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval));
    _ = std.c.setsockopt(fd, posix.SOL.SOCKET, posix.SO.SNDTIMEO, &tv, @sizeOf(std.c.timeval));
}

pub fn readSelfExePath(allocator: Allocator) ![:0]u8 {
    var buf: [4096]u8 = undefined;
    const n = std.c.readlink("/proc/self/exe", &buf, buf.len);
    if (n > 0 and @as(usize, @intCast(n)) < buf.len) {
        return try allocator.dupeSentinel(u8, buf[0..@intCast(n)], 0);
    }
    return try allocator.dupeSentinel(u8, "/proc/self/exe", 0);
}

pub fn parseReadyBannerPid(line: []const u8) !i32 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidMetadata;

    var stack_buf: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), trimmed, .{}) catch
        return error.InvalidMetadata;
    if (parsed != .object) return error.InvalidMetadata;

    const ready_val = parsed.object.get("ready") orelse return error.InvalidMetadata;
    if (ready_val != .bool or !ready_val.bool) return error.InvalidMetadata;

    const pid_val = parsed.object.get("pid") orelse return error.InvalidMetadata;
    if (pid_val != .integer or pid_val.integer <= 1 or pid_val.integer > std.math.maxInt(i32)) {
        return error.InvalidMetadata;
    }
    return @intCast(pid_val.integer);
}

pub fn readLineFdWithTimeout(allocator: Allocator, fd: posix.fd_t, timeout_ms: u32, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const start_ms = lp.datetime.milliTimestamp(.boot);
    var ch: [1]u8 = undefined;

    while (true) {
        const elapsed = lp.datetime.milliTimestamp(.boot) -| start_ms;
        if (elapsed >= timeout_ms) return error.Timeout;
        const remaining: c_int = @intCast(@min(timeout_ms - elapsed, std.math.maxInt(c_int)));

        var pfd = [_]posix.pollfd{.{
            .fd = fd,
            .events = posix.POLL.IN,
            .revents = 0,
        }};
        const prc = std.c.poll(&pfd, 1, remaining);
        if (prc < 0) {
            if (std.c.errno(prc) == .INTR) continue;
            return error.ReadFailed;
        }
        if (prc == 0) return error.Timeout;

        const n = std.c.read(fd, &ch, 1);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) {
            if (out.items.len == 0) return error.UnexpectedEof;
            break;
        }
        if (ch[0] == '\n') break;
        if (out.items.len >= max_bytes) return error.ResponseTooLarge;
        try out.append(allocator, ch[0]);
    }

    if (out.items.len > 0 and out.items[out.items.len - 1] == '\r') {
        out.items.len -= 1;
    }
    return try out.toOwnedSlice(allocator);
}

pub fn buildDaemonArgv(
    exe_z: [:0]const u8,
    socket_path: [:0]const u8,
    max_ctx_z: [:0]const u8,
    idle_z: [:0]const u8,
    tz_z: ?[:0]const u8,
) [10:null]?[*:0]const u8 {
    var argv: [10:null]?[*:0]const u8 = @splat(null);
    argv[0] = exe_z.ptr;
    argv[1] = "zenith-rpc";
    argv[2] = "--unix-socket";
    argv[3] = socket_path.ptr;
    argv[4] = "--max-contexts";
    argv[5] = max_ctx_z.ptr;
    argv[6] = "--idle-timeout-ms";
    argv[7] = idle_z.ptr;
    if (tz_z) |tz| {
        if (tz.len > 0) {
            argv[8] = "--timezone";
            argv[9] = tz.ptr;
        }
    }
    return argv;
}

pub fn spawnDetachedRpcDaemon(
    allocator: Allocator,
    socket_path: [:0]const u8,
    max_contexts: u32,
    idle_timeout_ms: u64,
    timezone: ?[]const u8,
) !i32 {
    const exe_z = try readSelfExePath(allocator);
    defer allocator.free(exe_z);
    const max_ctx_z = try std.fmt.allocPrintSentinel(allocator, "{d}", .{@max(max_contexts, 1)}, 0);
    defer allocator.free(max_ctx_z);
    const idle_z = try std.fmt.allocPrintSentinel(allocator, "{d}", .{idle_timeout_ms}, 0);
    defer allocator.free(idle_z);
    const tz_z: ?[:0]u8 = if (timezone) |tz|
        (if (tz.len > 0) try allocator.dupeSentinel(u8, tz, 0) else null)
    else
        null;
    defer if (tz_z) |z| allocator.free(z);

    _ = std.c.unlink(socket_path.ptr);

    var pipe_fds: [2]posix.fd_t = undefined;
    if (std.c.pipe2(&pipe_fds, .{ .CLOEXEC = true }) != 0) {
        return error.SpawnFailed;
    }

    const pid1 = std.c.fork();
    if (pid1 < 0) {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.close(pipe_fds[1]);
        return error.SpawnFailed;
    }

    if (pid1 == 0) {
        // Double-fork after setsid so the daemon is detached and immediately reparented (0 zombies).
        _ = std.c.setsid();
        const pid2 = std.c.fork();
        if (pid2 < 0) std.c._exit(126);
        if (pid2 > 0) std.c._exit(0);

        // Ensure pipe write end is >= 3 so dup2(devnull, 0/2) cannot clobber it and dup2(pw, 1) clears FD_CLOEXEC.
        var pipe_write = pipe_fds[1];
        if (pipe_write <= 2) {
            const duped = std.c.fcntl(pipe_write, @as(c_int, posix.F.DUPFD_CLOEXEC), @as(usize, 3));
            if (duped < 0) std.c._exit(125);
            pipe_write = duped;
        }
        if (pipe_fds[0] > 2) _ = std.c.close(pipe_fds[0]);
        if (pipe_fds[1] > 2 and pipe_fds[1] != pipe_write) _ = std.c.close(pipe_fds[1]);

        const devnull = std.c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(std.c.mode_t, 0));
        if (devnull >= 0) {
            _ = std.c.dup2(devnull, 0);
            _ = std.c.dup2(devnull, 2);
            if (devnull > 2) _ = std.c.close(devnull);
        }
        _ = std.c.dup2(pipe_write, 1);
        _ = std.c.close(pipe_write);

        const argv = buildDaemonArgv(exe_z, socket_path, max_ctx_z, idle_z, tz_z);
        _ = std.c.execve(exe_z.ptr, &argv, std.c.environ);
        std.c._exit(127);
    }

    _ = std.c.close(pipe_fds[1]);
    defer _ = std.c.close(pipe_fds[0]);

    var status: c_int = 0;
    while (true) {
        const wrc = std.c.waitpid(pid1, &status, 0);
        if (wrc < 0 and std.c.errno(wrc) == .INTR) continue;
        break;
    }

    const ready_line = readLineFdWithTimeout(allocator, pipe_fds[0], 10_000, 16 * 1024) catch
        return error.DaemonStartFailed;
    defer allocator.free(ready_line);

    return parseReadyBannerPid(ready_line) catch return error.DaemonStartFailed;
}

pub fn isPidOwnedRpcDaemon(allocator: Allocator, pid: i32, socket_path: []const u8) bool {
    if (pid <= 1 or pid == std.c.getpid()) return false;
    if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return false;

    if (comptime builtin.os.tag != .linux) return true;

    const proc_path = std.fmt.allocPrint(allocator, "/proc/{d}/cmdline", .{pid}) catch return false;
    defer allocator.free(proc_path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(lp.io, proc_path, allocator, .limited(8192)) catch return false;
    defer allocator.free(bytes);

    if (std.mem.indexOf(u8, bytes, "zenith-rpc") == null) return false;
    if (socket_path.len > 0 and std.mem.indexOf(u8, bytes, socket_path) == null) return false;
    return true;
}

pub fn terminateDaemonPid(allocator: Allocator, pid: i32, socket_path: []const u8, verified_health_pid: bool) void {
    if (pid <= 1 or pid == std.c.getpid()) return;
    if (!verified_health_pid and !isPidOwnedRpcDaemon(allocator, pid, socket_path)) return;

    _ = std.c.kill(pid, .TERM);
    const term_start = lp.datetime.milliTimestamp(.boot);
    while (lp.datetime.milliTimestamp(.boot) -| term_start < 1500) {
        if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return;
        lp.io.sleep(.fromMilliseconds(25), .awake) catch {};
    }

    _ = std.c.kill(pid, .KILL);
    const kill_start = lp.datetime.milliTimestamp(.boot);
    while (lp.datetime.milliTimestamp(.boot) -| kill_start < 500) {
        if (std.c.kill(pid, @fromBackingInt(@intCast(0))) != 0) return;
        lp.io.sleep(.fromMilliseconds(25), .awake) catch {};
    }
}

const std = @import("std");
const lp = @import("lightpanda");
const builtin = @import("builtin");

const context_pool = @import("context_pool.zig");
const ContextPool = context_pool.ContextPool;
const RpcError = context_pool.RpcError;
const CallResult = context_pool.CallResult;
const sys_net = @import("../sys/net.zig");
const SafeString = @import("../server/cdp/SafeString.zig");

const log = lp.log;
const posix = std.posix;
const Allocator = std.mem.Allocator;

pub const PROTOCOL_VERSION: u32 = 1;
pub const MAX_LINE_BYTES: usize = 16 * 1024 * 1024;

pub const RpcServer = struct {
    app: *lp.App,
    allocator: Allocator,
    socket_path: [:0]const u8,
    listener: posix.socket_t,
    wake_fd: posix.fd_t,
    idle_timeout_ms: u64 = 0,
    in_flight_requests: std.atomic.Value(usize) = .init(0),
    last_activity_ms: std.atomic.Value(u64) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),

    pool: ContextPool,
    conn_wg: lp.WaitGroup = .{},
    conn_mutex: std.Io.Mutex = .init,
    active_fds: std.ArrayList(posix.socket_t) = .empty,

    pub fn init(app: *lp.App, socket_path: [:0]const u8, max_contexts: u32, idle_timeout_ms: u64) !*RpcServer {
        const allocator = app.allocator;

        const listener = try listenUnix(socket_path, 128);
        errdefer {
            sys_net.close(listener);
            _ = std.c.unlink(socket_path.ptr);
        }

        const wake_fd = try sys_net.eventfd(0, std.os.linux.EFD.NONBLOCK | std.os.linux.EFD.CLOEXEC);
        errdefer sys_net.close(wake_fd);

        const self = try allocator.create(RpcServer);
        self.* = .{
            .app = app,
            .allocator = allocator,
            .socket_path = socket_path,
            .listener = listener,
            .wake_fd = wake_fd,
            .idle_timeout_ms = idle_timeout_ms,
            .last_activity_ms = .init(lp.datetime.milliTimestamp(.boot)),
            .pool = ContextPool.init(app, max_contexts),
        };
        return self;
    }

    pub fn deinit(self: *RpcServer) void {
        self.stop();
        self.conn_wg.wait();
        self.pool.deinit();

        sys_net.close(self.wake_fd);
        sys_net.close(self.listener);
        _ = std.c.unlink(self.socket_path.ptr);

        self.active_fds.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn stop(self: *RpcServer) void {
        if (self.stopping.swap(true, .acq_rel)) return;

        // Wake the accept poll loop.
        const val: u64 = 1;
        _ = std.c.write(self.wake_fd, std.mem.asBytes(&val).ptr, @sizeOf(u64));

        // Unblock any idle client reader threads.
        self.conn_mutex.lockUncancelable(lp.io);
        for (self.active_fds.items) |fd| {
            sys_net.shutdown(fd, .both) catch {};
        }
        self.conn_mutex.unlock(lp.io);
    }

    pub fn run(self: *RpcServer) void {
        self.writeReadyBanner() catch |err| {
            log.err(.app, "zenith-rpc ready write", .{ .err = err });
        };
        self.serve();
    }

    fn touchActivity(self: *RpcServer) void {
        self.last_activity_ms.store(lp.datetime.milliTimestamp(.boot), .release);
    }

    pub fn serve(self: *RpcServer) void {
        self.touchActivity();

        var pfds = [_]posix.pollfd{
            .{ .fd = self.listener, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = self.wake_fd, .events = posix.POLL.IN, .revents = 0 },
        };

        const poll_timeout_ms: c_int = if (self.idle_timeout_ms > 0)
            @intCast(@max(@as(u64, 20), @min(self.idle_timeout_ms / 2, @as(u64, 200))))
        else
            -1;

        while (!self.stopping.load(.acquire)) {
            pfds[0].revents = 0;
            pfds[1].revents = 0;

            const rc = std.c.poll(&pfds, pfds.len, poll_timeout_ms);
            if (rc < 0) {
                const err = std.c.errno(rc);
                if (err == .INTR) continue;
                log.err(.app, "zenith-rpc poll error", .{ .errno = @backingInt(err) });
                break;
            }
            if (self.stopping.load(.acquire) or (pfds[1].revents & posix.POLL.IN) != 0) {
                break;
            }
            if ((pfds[0].revents & posix.POLL.IN) != 0) {
                self.acceptPending();
            }
            if (self.idle_timeout_ms > 0 and self.in_flight_requests.load(.acquire) == 0) {
                const now_ms = lp.datetime.milliTimestamp(.boot);
                const last_ms = self.last_activity_ms.load(.acquire);
                if (now_ms >= last_ms and (now_ms - last_ms) >= self.idle_timeout_ms) {
                    self.stop();
                    break;
                }
            }
        }
    }

    fn writeReadyBanner(self: *const RpcServer) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();

        var jws: std.json.Stringify = .{ .writer = &aw.writer };
        try jws.beginObject();
        try jws.objectField("ready");
        try jws.write(true);
        try jws.objectField("socket");
        try jws.write(SafeString.wrap(self.socket_path));
        try jws.objectField("version");
        try jws.write(lp.build_config.version);
        try jws.objectField("protocol_version");
        try jws.write(PROTOCOL_VERSION);
        try jws.objectField("pid");
        try jws.write(std.c.getpid());
        try jws.endObject();
        try aw.writer.writeByte('\n');

        var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
        try stdout.interface.writeAll(aw.written());
        try stdout.interface.flush();
    }

    fn acceptPending(self: *RpcServer) void {
        while (!self.stopping.load(.acquire)) {
            const client_fd = sys_net.accept(self.listener, null, null, posix.SOCK.CLOEXEC) catch |err| switch (err) {
                error.WouldBlock => break,
                error.ConnectionAborted => continue,
                else => {
                    log.err(.app, "zenith-rpc accept error", .{ .err = err });
                    break;
                },
            };

            self.touchActivity();
            self.registerClient(client_fd) catch {
                sys_net.close(client_fd);
                continue;
            };

            self.conn_wg.start();
            const thread = std.Thread.spawn(.{}, clientThreadMain, .{ self, client_fd }) catch |err| {
                log.err(.app, "zenith-rpc thread spawn", .{ .err = err });
                self.unregisterClient(client_fd);
                sys_net.close(client_fd);
                self.conn_wg.finish();
                continue;
            };
            thread.detach();
        }
    }

    fn registerClient(self: *RpcServer, fd: posix.socket_t) !void {
        self.conn_mutex.lockUncancelable(lp.io);
        defer self.conn_mutex.unlock(lp.io);
        try self.active_fds.append(self.allocator, fd);
    }

    fn unregisterClient(self: *RpcServer, fd: posix.socket_t) void {
        self.conn_mutex.lockUncancelable(lp.io);
        defer self.conn_mutex.unlock(lp.io);
        if (std.mem.findScalar(posix.socket_t, self.active_fds.items, fd)) |idx| {
            _ = self.active_fds.swapRemove(idx);
        }
    }

    fn clientThreadMain(self: *RpcServer, fd: posix.socket_t) void {
        defer {
            self.unregisterClient(fd);
            sys_net.close(fd);
            self.conn_wg.finish();
        }

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(self.allocator);

        var read_buf: [16384]u8 = undefined;

        while (!self.stopping.load(.acquire)) {
            const rc = std.c.read(fd, &read_buf, read_buf.len);
            if (rc == 0) break;
            if (rc < 0) {
                const err = std.c.errno(rc);
                if (err == .INTR) continue;
                break;
            }

            const chunk = read_buf[0..@intCast(rc)];
            var start: usize = 0;

            while (std.mem.findScalarPos(u8, chunk, start, '\n')) |nl_idx| {
                const piece = chunk[start..nl_idx];
                start = nl_idx + 1;

                if (line_buf.items.len + piece.len > MAX_LINE_BYTES) {
                    const err_resp = formatErrorResponse(self.allocator, "null", .{
                        .code = -32600,
                        .kind = "invalid_params",
                        .message = "request line exceeds 16 MiB limit",
                    }) catch break;
                    defer self.allocator.free(err_resp);
                    sendAll(fd, err_resp) catch {};
                    return;
                }

                line_buf.appendSlice(self.allocator, piece) catch return;
                const raw_line = std.mem.trimEnd(u8, line_buf.items, "\r");
                const trimmed = std.mem.trim(u8, raw_line, " \t");
                if (trimmed.len > 0) {
                    _ = self.in_flight_requests.fetchAdd(1, .acq_rel);
                    self.touchActivity();
                    const resp = blk: {
                        defer {
                            self.touchActivity();
                            _ = self.in_flight_requests.fetchSub(1, .acq_rel);
                        }
                        break :blk self.handleLine(trimmed) catch return;
                    };
                    defer self.allocator.free(resp);
                    sendAll(fd, resp) catch return;
                }
                line_buf.clearRetainingCapacity();
                if (line_buf.capacity > 256 * 1024) {
                    line_buf.shrinkAndFree(self.allocator, 0);
                }
            }

            if (start < chunk.len) {
                const rest = chunk[start..];
                if (line_buf.items.len + rest.len > MAX_LINE_BYTES) {
                    const err_resp = formatErrorResponse(self.allocator, "null", .{
                        .code = -32600,
                        .kind = "invalid_params",
                        .message = "request line exceeds 16 MiB limit",
                    }) catch break;
                    defer self.allocator.free(err_resp);
                    sendAll(fd, err_resp) catch {};
                    return;
                }
                line_buf.appendSlice(self.allocator, rest) catch return;
            }
        }
    }

    pub fn handleLine(self: *RpcServer, line: []const u8) ![]u8 {
        var arena_inst = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_inst.deinit();
        const arena = arena_inst.allocator();

        const req = parseRequest(arena, line) catch |err| {
            return try formatErrorResponse(self.allocator, "null", switch (err) {
                error.InvalidRequest => .{ .code = -32600, .kind = "invalid_params", .message = "invalid JSON-RPC request" },
                else => .{ .code = -32700, .kind = "invalid_params", .message = "parse error" },
            });
        };

        if (std.mem.eql(u8, req.method, "Zenith.health")) {
            const health_json = self.buildHealthResult() catch {
                return try formatErrorResponse(self.allocator, req.id_json, .{
                    .code = -32000,
                    .kind = "internal",
                    .message = "failed to build health response",
                });
            };
            defer self.allocator.free(health_json);
            return try formatResultResponse(self.allocator, req.id_json, health_json);
        }

        if (std.mem.eql(u8, req.method, "Zenith.createContext")) {
            const res = self.pool.createContext(req.params_json);
            defer res.deinit(self.allocator);
            return try formatCallResult(self.allocator, req.id_json, res);
        }

        if (std.mem.eql(u8, req.method, "Zenith.disposeContext")) {
            const ctx_id = req.context_id orelse {
                return try formatErrorResponse(self.allocator, req.id_json, .{
                    .code = -32602,
                    .kind = "invalid_params",
                    .message = "missing required param: context_id",
                });
            };
            const res = self.pool.disposeContext(ctx_id);
            defer res.deinit(self.allocator);
            return try formatCallResult(self.allocator, req.id_json, res);
        }

        const method_enum: context_pool.Method = if (std.mem.eql(u8, req.method, "Zenith.navigate"))
            .navigate
        else if (std.mem.eql(u8, req.method, "Zenith.eval"))
            .eval
        else if (std.mem.eql(u8, req.method, "Zenith.discoverEvents"))
            .discover_events
        else if (std.mem.eql(u8, req.method, "Zenith.dispatchAction"))
            .dispatch_action
        else if (std.mem.eql(u8, req.method, "Zenith.runDOMXSSProbe"))
            .run_dom_xss_probe
        else if (std.mem.eql(u8, req.method, "Zenith.snapshot"))
            .snapshot
        else if (std.mem.eql(u8, req.method, "Zenith.snapshotDiff"))
            .snapshot_diff
        else if (std.mem.eql(u8, req.method, "Zenith.runScript"))
            .run_script
        else if (std.mem.eql(u8, req.method, "Zenith.setReadOnly"))
            .set_read_only
        else if (std.mem.eql(u8, req.method, "Zenith.saveState"))
            .save_state
        else if (std.mem.eql(u8, req.method, "Zenith.loadState"))
            .load_state
        else if (std.mem.eql(u8, req.method, "Zenith.newPage"))
            .new_page
        else if (std.mem.eql(u8, req.method, "Zenith.pages"))
            .pages
        else if (std.mem.eql(u8, req.method, "Zenith.switchPage"))
            .switch_page
        else if (std.mem.eql(u8, req.method, "Zenith.closePage"))
            .close_page
        else if (std.mem.eql(u8, req.method, "Zenith.consoleLogs"))
            .console_logs
        else {
            return try formatErrorResponse(self.allocator, req.id_json, .{
                .code = -32601,
                .kind = "invalid_params",
                .message = "method not found",
            });
        };

        const ctx_id = req.context_id orelse {
            return try formatErrorResponse(self.allocator, req.id_json, .{
                .code = -32602,
                .kind = "invalid_params",
                .message = "missing required param: context_id",
            });
        };

        const res = self.pool.dispatch(ctx_id, method_enum, req.params_json);
        defer res.deinit(self.allocator);
        return try formatCallResult(self.allocator, req.id_json, res);
    }

    fn buildHealthResult(self: *RpcServer) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        var jws: std.json.Stringify = .{ .writer = &aw.writer };
        try jws.beginObject();
        try jws.objectField("version");
        try jws.write(lp.build_config.version);
        try jws.objectField("protocol_version");
        try jws.write(PROTOCOL_VERSION);
        try jws.objectField("active_contexts");
        try jws.write(self.pool.activeCount());
        try jws.objectField("max_contexts");
        try jws.write(self.pool.max_contexts);
        try jws.objectField("rss_bytes");
        try jws.write(context_pool.readRssBytes());
        try jws.objectField("pid");
        try jws.write(std.c.getpid());
        try jws.endObject();
        return try aw.toOwnedSlice();
    }
};

pub const ParsedRequest = struct {
    id_json: []const u8,
    method: []const u8,
    params_json: []const u8,
    context_id: ?[]const u8,
};

pub fn parseRequest(arena: Allocator, line: []const u8) !ParsedRequest {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
    if (root != .object) return error.InvalidRequest;
    const obj = root.object;

    const method_val = obj.get("method") orelse return error.InvalidRequest;
    if (method_val != .string or method_val.string.len == 0) return error.InvalidRequest;

    const id_json: []const u8 = if (obj.get("id")) |id_val| blk: {
        var id_aw: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(id_val, .{}, &id_aw.writer);
        break :blk id_aw.written();
    } else "null";

    var params_json: []const u8 = "{}";
    var context_id: ?[]const u8 = null;

    if (obj.get("params")) |params_val| {
        switch (params_val) {
            .null => params_json = "{}",
            .object => |p_obj| {
                if (p_obj.get("context_id")) |cid| {
                    if (cid == .string and cid.string.len > 0) {
                        context_id = cid.string;
                    }
                }
                var p_aw: std.Io.Writer.Allocating = .init(arena);
                try std.json.Stringify.value(params_val, .{}, &p_aw.writer);
                params_json = p_aw.written();
            },
            else => return error.InvalidRequest,
        }
    }

    return .{
        .id_json = id_json,
        .method = method_val.string,
        .params_json = params_json,
        .context_id = context_id,
    };
}

fn formatCallResult(allocator: Allocator, id_json: []const u8, res: CallResult) ![]u8 {
    return switch (res) {
        .ok => |result_json| try formatResultResponse(allocator, id_json, result_json),
        .err => |err_info| try formatErrorResponse(allocator, id_json, err_info),
    };
}

pub fn formatResultResponse(allocator: Allocator, id_json: []const u8, result_json: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();

    try aw.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try aw.writer.writeAll(id_json);
    try aw.writer.writeAll(",\"result\":");
    try aw.writer.writeAll(result_json);
    try aw.writer.writeAll("}\n");

    return try aw.toOwnedSlice();
}

pub fn formatErrorResponse(allocator: Allocator, id_json: []const u8, err: RpcError) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();

    try aw.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try aw.writer.writeAll(id_json);
    try aw.writer.writeAll(",\"error\":");

    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("code");
    try jws.write(err.code);
    try jws.objectField("message");
    try jws.write(SafeString.wrap(err.message));
    try jws.objectField("kind");
    try jws.write(err.kind);
    try jws.endObject();

    try aw.writer.writeAll("}\n");
    return try aw.toOwnedSlice();
}

fn listenUnix(path: [:0]const u8, backlog: u31) !posix.socket_t {
    var sa = std.mem.zeroes(posix.sockaddr.un);
    if (path.len >= sa.path.len) return error.InvalidArgument;
    sa.family = posix.AF.UNIX;
    @memcpy(sa.path[0..path.len], path);

    // Clean up any stale socket file at this path before binding.
    _ = std.c.unlink(path.ptr);

    const flags = posix.SOCK.STREAM | posix.SOCK.CLOEXEC | posix.SOCK.NONBLOCK;
    const l = try sys_net.socket(posix.AF.UNIX, flags, 0);
    errdefer sys_net.close(l);

    try sys_net.bind(l, @ptrCast(&sa), @intCast(@offsetOf(posix.sockaddr.un, "path") + path.len + 1));
    errdefer _ = std.c.unlink(path.ptr);

    if (std.c.chmod(path.ptr, 0o600) != 0) {
        return error.SocketPermissions;
    }

    try sys_net.listen(l, backlog);
    return l;
}

fn sendAll(fd: posix.socket_t, bytes: []const u8) !void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const flags: u32 = if (comptime builtin.os.tag == .linux) posix.MSG.NOSIGNAL else 0;
        const rc = std.c.send(fd, bytes[pos..].ptr, bytes.len - pos, flags);
        if (rc < 0) {
            const err = std.c.errno(rc);
            if (err == .INTR) continue;
            return error.WriteFailed;
        }
        if (rc == 0) return error.BrokenPipe;
        pos += @intCast(rc);
    }
}

const testing = @import("../testing.zig");

test "zenith.rpc_server: parseRequest handles integer/string ids and extracts context_id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const r1 = try parseRequest(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"Zenith.navigate\",\"params\":{\"context_id\":\"ctx-1\",\"url\":\"http://127.0.0.1/\"}}");
    try testing.expectString("42", r1.id_json);
    try testing.expectString("Zenith.navigate", r1.method);
    try testing.expectString("ctx-1", r1.context_id.?);

    const r2 = try parseRequest(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":\"req-abc\",\"method\":\"Zenith.health\"}");
    try testing.expectString("\"req-abc\"", r2.id_json);
    try testing.expectString("Zenith.health", r2.method);
    try testing.expectEqual(null, r2.context_id);
    try testing.expectString("{}", r2.params_json);

    try testing.expectError(error.InvalidRequest, parseRequest(arena.allocator(), "{\"jsonrpc\":\"2.0\",\"id\":1}"));
    try testing.expectError(error.InvalidRequest, parseRequest(arena.allocator(), "[]"));
}

test "zenith.rpc_server: formatErrorResponse and formatResultResponse produce single-line NDJSON" {
    const err_line = try formatErrorResponse(testing.allocator, "7", .{
        .code = -32001,
        .kind = "transient",
        .message = "max_contexts limit reached",
    });
    defer testing.allocator.free(err_line);

    try testing.expect(err_line[err_line.len - 1] == '\n');
    try testing.expect(std.mem.findScalar(u8, err_line[0 .. err_line.len - 1], '\n') == null);
    try testing.expectJson(.{
        .jsonrpc = "2.0",
        .id = 7,
        .@"error" = .{
            .code = -32001,
            .message = "max_contexts limit reached",
            .kind = "transient",
        },
    }, err_line);

    const ok_line = try formatResultResponse(testing.allocator, "\"abc\"", "{\"ok\":true}");
    defer testing.allocator.free(ok_line);

    try testing.expect(ok_line[ok_line.len - 1] == '\n');
    try testing.expectJson(.{
        .jsonrpc = "2.0",
        .id = "abc",
        .result = .{ .ok = true },
    }, ok_line);
}

test "zenith.rpc_server: Zenith.setReadOnly dispatches via handleLine and enforces context_id" {
    const sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-ro-{d}.sock", .{std.c.getpid()}, 0);
    defer testing.allocator.free(sock_path);
    const srv = try RpcServer.init(testing.test_app, sock_path, 1, 0);
    defer srv.deinit();

    const missing = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.setReadOnly\",\"params\":{\"read_only\":true}}");
    defer srv.allocator.free(missing);
    try testing.expectJson(.{
        .jsonrpc = "2.0",
        .id = 1,
        .@"error" = .{
            .code = -32602,
            .message = "missing required param: context_id",
            .kind = "invalid_params",
        },
    }, missing);

    const not_found = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"Zenith.setReadOnly\",\"params\":{\"context_id\":\"ctx-missing\",\"read_only\":true}}");
    defer srv.allocator.free(not_found);
    try testing.expectJson(.{
        .jsonrpc = "2.0",
        .id = 2,
        .@"error" = .{
            .code = -32002,
            .message = "context not found",
            .kind = "context_not_found",
        },
    }, not_found);

    const created = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"Zenith.createContext\",\"params\":{}}");
    defer srv.allocator.free(created);
    const created_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, created, .{});
    defer created_parsed.deinit();
    const ctx_id = created_parsed.value.object.get("result").?.object.get("context_id").?.string;

    const req_ro = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"Zenith.setReadOnly\",\"params\":{{\"context_id\":\"{s}\",\"read_only\":true}}}}", .{ctx_id});
    defer testing.allocator.free(req_ro);
    const resp_ro = try srv.handleLine(req_ro);
    defer srv.allocator.free(resp_ro);
    try testing.expectJson(.{
        .jsonrpc = "2.0",
        .id = 4,
        .result = .{ .ok = true, .allow_mutating = false },
    }, resp_ro);

    const req_rw = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"Zenith.setReadOnly\",\"params\":{{\"context_id\":\"{s}\",\"read_only\":false}}}}", .{ctx_id});
    defer testing.allocator.free(req_rw);
    const resp_rw = try srv.handleLine(req_rw);
    defer srv.allocator.free(resp_rw);
    try testing.expectJson(.{
        .jsonrpc = "2.0",
        .id = 5,
        .result = .{ .ok = true, .allow_mutating = true },
    }, resp_rw);

    const req_disp = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"Zenith.disposeContext\",\"params\":{{\"context_id\":\"{s}\"}}}}", .{ctx_id});
    defer testing.allocator.free(req_disp);
    const resp_disp = try srv.handleLine(req_disp);
    defer srv.allocator.free(resp_disp);
}

test "zenith.rpc_server: idle_timeout_ms exits serve cleanly, disposes contexts, unlinks socket, 0 leaks" {
    const sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-idle-{d}.sock", .{std.c.getpid()}, 0);
    defer testing.allocator.free(sock_path);

    const srv = try RpcServer.init(testing.test_app, sock_path, 2, 150);

    var serve_done: std.atomic.Value(bool) = .init(false);
    const ServeRunner = struct {
        fn run(s: *RpcServer, done: *std.atomic.Value(bool)) void {
            s.serve();
            done.store(true, .release);
        }
    };
    const serve_thread = try std.Thread.spawn(.{}, ServeRunner.run, .{ srv, &serve_done });

    var sa = std.mem.zeroes(posix.sockaddr.un);
    sa.family = posix.AF.UNIX;
    @memcpy(sa.path[0..sock_path.len], sock_path);
    const fd = try sys_net.socket(posix.AF.UNIX, posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    defer sys_net.close(fd);
    const rc = std.c.connect(fd, @ptrCast(&sa), @intCast(@offsetOf(posix.sockaddr.un, "path") + sock_path.len + 1));
    try testing.expectEqual(@as(c_int, 0), rc);

    try sendAll(fd, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.createContext\",\"params\":{}}\n");
    var buf: [512]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    try testing.expect(n > 0);
    try testing.expect(std.mem.indexOf(u8, buf[0..@intCast(n)], "\"context_id\":\"ctx-1\"") != null);

    const start_ms = lp.datetime.milliTimestamp(.boot);
    while (!serve_done.load(.acquire)) {
        if (lp.datetime.milliTimestamp(.boot) -| start_ms > 1200) {
            srv.stop();
            serve_thread.join();
            srv.deinit();
            return error.IdleTimeoutDidNotFire;
        }
        lp.io.sleep(.fromMilliseconds(20), .awake) catch {};
    }

    serve_thread.join();
    srv.deinit();

    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(lp.io, sock_path, .{}));
}

test "zenith.rpc_server: Zenith.saveState and Zenith.loadState validate params and persist across fresh contexts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_path = try testing.tmpPath(&tmp, "rpc-state.json");

    const sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-state-{d}.sock", .{std.c.getpid()}, 0);
    defer testing.allocator.free(sock_path);
    const srv = try RpcServer.init(testing.test_app, sock_path, 2, 0);
    defer srv.deinit();

    const missing_ctx = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.saveState\",\"params\":{\"path\":\"/tmp/x.json\"}}");
    defer srv.allocator.free(missing_ctx);
    try testing.expectJson(.{
        .jsonrpc = "2.0",
        .id = 1,
        .@"error" = .{
            .code = -32602,
            .message = "missing required param: context_id",
            .kind = "invalid_params",
        },
    }, missing_ctx);

    const created1 = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"Zenith.createContext\",\"params\":{\"cookies\":[{\"name\":\"sid\",\"value\":\"s-http-only\",\"domain\":\"app.test\",\"path\":\"/\",\"secure\":true,\"http_only\":true}]}}");
    defer srv.allocator.free(created1);
    const p1 = try std.json.parseFromSlice(std.json.Value, testing.allocator, created1, .{});
    defer p1.deinit();
    const ctx1 = p1.value.object.get("result").?.object.get("context_id").?.string;

    const save_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"Zenith.saveState\",\"params\":{{\"context_id\":\"{s}\",\"path\":{f}}}}}",
        .{ ctx1, std.json.fmt(state_path, .{}) },
    );
    defer testing.allocator.free(save_req);
    const save_resp = try srv.handleLine(save_req);
    defer srv.allocator.free(save_resp);
    const save_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, save_resp, .{});
    defer save_parsed.deinit();
    try testing.expect(save_parsed.value.object.get("result") != null);
    try testing.expectEqual(@as(i64, 1), save_parsed.value.object.get("result").?.object.get("cookies").?.integer);

    const file_st = try std.Io.Dir.cwd().statFile(lp.io, state_path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), file_st.permissions.toMode() & 0o777);

    const created2 = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"Zenith.createContext\",\"params\":{}}");
    defer srv.allocator.free(created2);
    const p2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, created2, .{});
    defer p2.deinit();
    const ctx2 = p2.value.object.get("result").?.object.get("context_id").?.string;

    const load_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"Zenith.loadState\",\"params\":{{\"context_id\":\"{s}\",\"path\":{f}}}}}",
        .{ ctx2, std.json.fmt(state_path, .{}) },
    );
    defer testing.allocator.free(load_req);
    const load_resp = try srv.handleLine(load_req);
    defer srv.allocator.free(load_resp);
    const load_parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, load_resp, .{});
    defer load_parsed.deinit();
    try testing.expect(load_parsed.value.object.get("result") != null);
    try testing.expectEqual(@as(i64, 1), load_parsed.value.object.get("result").?.object.get("cookies").?.integer);
}

const TestHTTPServer = @import("../TestHTTPServer.zig");

fn rpcExtTestHandler(req: *std.http.Server.Request) anyerror!void {
    const target = req.head.target;
    const html: []const u8 = if (std.mem.eql(u8, target, "/t1"))
        "<!doctype html><html><head><title>Tab 1</title></head><body><div id='v'>one</div></body></html>"
    else if (std.mem.eql(u8, target, "/t2"))
        "<!doctype html><html><head><title>Tab 2</title></head><body><div id='v'>two</div></body></html>"
    else if (std.mem.eql(u8, target, "/console"))
        \\<!doctype html><html><body><script>
        \\console.log("hello", 42);
        \\console.warn("careful");
        \\console.error("oops");
        \\const evil = { get trap() { window.__sideEffect = true; return 1; }, toString() { window.__sideEffect = true; return "bad"; } };
        \\console.log(evil);
        \\console.log(new Proxy({}, { get() { window.__sideEffect = true; } }));
        \\Promise.reject(new Error("unhandled-rej"));
        \\setTimeout(() => { throw new Error("kaboom"); }, 0);
        \\</script></body></html>
    else if (std.mem.eql(u8, target, "/diff"))
        \\<!doctype html><html><head><title>Diff</title></head><body>
        \\<p>Item 1</p><p>Item 2</p><p>Item 3</p><p>Item 4</p>
        \\<p>Item 5</p><p>Item 6</p><p>Item 7</p><p>Item 8</p>
        \\<button id="inc" onclick="this.textContent='Count 1'; const b=document.createElement('button'); b.id='added'; b.textContent='Added'; document.body.appendChild(b);">Count 0</button>
        \\</body></html>
    else {
        try req.respond("not found", .{ .status = .not_found });
        return;
    };
    try req.respond(html, .{
        .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
    });
}

fn callRpc(srv: *RpcServer, line: []const u8) !std.json.Parsed(std.json.Value) {
    const resp = try srv.handleLine(line);
    defer srv.allocator.free(resp);
    return std.json.parseFromSlice(std.json.Value, testing.allocator, resp, .{});
}

const RpcExtHarness = struct {
    http_srv: TestHTTPServer,
    http_thread: std.Thread,
    port: u16,
    sock_path: [:0]u8,
    srv: *RpcServer,
    ctx_id: []u8,

    fn start(self: *RpcExtHarness, tag: []const u8) !void {
        self.http_srv = TestHTTPServer.init(rpcExtTestHandler, 0);
        var wg: lp.WaitGroup = .{};
        wg.start();
        self.http_thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &self.http_srv, &wg });
        wg.wait();
        self.port = self.http_srv.listener.?.socket.address.getPort();

        self.sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-{s}-{d}.sock", .{ tag, std.c.getpid() }, 0);
        self.srv = try RpcServer.init(testing.test_app, self.sock_path, 1, 0);
        var created = try callRpc(self.srv, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.createContext\",\"params\":{\"allow_private_ip\":true}}");
        defer created.deinit();
        self.ctx_id = try testing.allocator.dupe(u8, created.value.object.get("result").?.object.get("context_id").?.string);
    }

    fn deinit(self: *RpcExtHarness) void {
        testing.allocator.free(self.ctx_id);
        self.srv.deinit();
        testing.allocator.free(self.sock_path);
        self.http_srv.stop();
        self.http_thread.join();
        self.http_srv.deinit();
    }

    fn call(self: *RpcExtHarness, method: []const u8, extra_fields: []const u8) !std.json.Parsed(std.json.Value) {
        const sep: []const u8 = if (extra_fields.len > 0) "," else "";
        const req = try std.fmt.allocPrint(
            testing.allocator,
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{{\"context_id\":\"{s}\"{s}{s}}}}}",
            .{ method, self.ctx_id, sep, extra_fields },
        );
        defer testing.allocator.free(req);
        return callRpc(self.srv, req);
    }

    fn navigate(self: *RpcExtHarness, path: []const u8, wait_mode: []const u8) !void {
        const extra = try std.fmt.allocPrint(testing.allocator, "\"url\":\"http://127.0.0.1:{d}{s}\",\"wait_mode\":\"{s}\"", .{ self.port, path, wait_mode });
        defer testing.allocator.free(extra);
        var r = try self.call("Zenith.navigate", extra);
        r.deinit();
    }
};

test "zenith.rpc_server: Zenith.newPage, pages, switchPage, and closePage fallback" {
    var h: RpcExtHarness = undefined;
    try h.start("tabs");
    defer h.deinit();
    try h.navigate("/t1", "balanced");

    var p1 = try h.call("Zenith.pages", "");
    defer p1.deinit();
    const tab1_id = try testing.allocator.dupe(u8, p1.value.object.get("result").?.object.get("pages").?.array.items[0].object.get("id").?.string);
    defer testing.allocator.free(tab1_id);

    const np_extra = try std.fmt.allocPrint(testing.allocator, "\"url\":\"http://127.0.0.1:{d}/t2\"", .{h.port});
    defer testing.allocator.free(np_extra);
    var np_r = try h.call("Zenith.newPage", np_extra);
    defer np_r.deinit();
    const np_obj = np_r.value.object.get("result").?.object;
    try testing.expect(np_obj.get("ok").?.bool);
    try testing.expectString("Tab 2", np_obj.get("title").?.string);
    const tab2_id = try testing.allocator.dupe(u8, np_obj.get("id").?.string);
    defer testing.allocator.free(tab2_id);

    var np_b = try h.call("Zenith.newPage", "");
    defer np_b.deinit();
    try testing.expect(np_b.value.object.get("result").?.object.get("ok").?.bool);
    try testing.expectString("about:blank", np_b.value.object.get("result").?.object.get("url").?.string);

    const close1_extra = try std.fmt.allocPrint(testing.allocator, "\"page_id\":\"{s}\"", .{tab1_id});
    defer testing.allocator.free(close1_extra);
    var c1 = try h.call("Zenith.closePage", close1_extra);
    defer c1.deinit();
    try testing.expect(c1.value.object.get("result").?.object.get("ok").?.bool);

    var ca = try h.call("Zenith.closePage", "");
    defer ca.deinit();
    try testing.expect(ca.value.object.get("result").?.object.get("ok").?.bool);
    try testing.expectString(tab2_id, ca.value.object.get("result").?.object.get("active_id").?.string);

    var ev = try h.call("Zenith.eval", "\"expression\":\"document.title\"");
    defer ev.deinit();
    try testing.expectString("Tab 2", ev.value.object.get("result").?.object.get("value").?.string);

    var clast = try h.call("Zenith.closePage", "");
    defer clast.deinit();
    try testing.expect(!clast.value.object.get("result").?.object.get("ok").?.bool);
    try testing.expectString("cannot_close_root", clast.value.object.get("result").?.object.get("error_code").?.string);
}

test "zenith.rpc_server: Zenith.consoleLogs captures console, exceptions, rejections with zero side effects and 512 bound" {
    var h: RpcExtHarness = undefined;
    try h.start("console");
    defer h.deinit();
    try h.navigate("/console", "spa");

    var side_r = try h.call("Zenith.eval", "\"expression\":\"window.__sideEffect === undefined\"");
    defer side_r.deinit();
    try testing.expect(side_r.value.object.get("result").?.object.get("value").?.bool);

    var logs_r = try h.call("Zenith.consoleLogs", "");
    defer logs_r.deinit();
    const entries = logs_r.value.object.get("result").?.object.get("entries").?.array.items;

    var saw_log = false;
    var saw_warn = false;
    var saw_err = false;
    var saw_exc = false;
    var saw_rej = false;
    for (entries) |item| {
        const obj = item.object;
        const lvl = obj.get("level").?.string;
        const src = obj.get("source").?.string;
        const txt = obj.get("text").?.string;
        if (std.mem.eql(u8, lvl, "log") and std.mem.eql(u8, txt, "hello 42")) saw_log = true;
        if (std.mem.eql(u8, lvl, "warning") and std.mem.eql(u8, txt, "careful")) saw_warn = true;
        if (std.mem.eql(u8, lvl, "error") and std.mem.eql(u8, txt, "oops")) saw_err = true;
        if (std.mem.eql(u8, src, "exception") and std.mem.indexOf(u8, txt, "kaboom") != null) {
            try testing.expect(std.mem.endsWith(u8, obj.get("url").?.string, "/console"));
            try testing.expect(obj.get("line").?.integer > 0);
            saw_exc = true;
        }
        if (std.mem.eql(u8, src, "rejection") and std.mem.indexOf(u8, txt, "unhandled-rej") != null) saw_rej = true;
    }
    try testing.expect(saw_log and saw_warn and saw_err and saw_exc and saw_rej);

    var clr_r = try h.call("Zenith.consoleLogs", "\"level\":\"error\",\"clear\":true");
    defer clr_r.deinit();
    for (clr_r.value.object.get("result").?.object.get("entries").?.array.items) |item| {
        try testing.expectString("error", item.object.get("level").?.string);
    }

    var after_clr = try h.call("Zenith.consoleLogs", "");
    defer after_clr.deinit();
    try testing.expectEqual(@as(usize, 0), after_clr.value.object.get("result").?.object.get("entries").?.array.items.len);

    var fl = try h.call("Zenith.eval", "\"expression\":\"for(let i=0;i<520;i++) console.log('m-'+i); 520\"");
    fl.deinit();

    var bounded_r = try h.call("Zenith.consoleLogs", "");
    defer bounded_r.deinit();
    const b_entries = bounded_r.value.object.get("result").?.object.get("entries").?.array.items;
    try testing.expectEqual(@as(usize, 512), b_entries.len);
    try testing.expectString("m-8", b_entries[0].object.get("text").?.string);
    try testing.expectString("m-519", b_entries[511].object.get("text").?.string);
}

test "zenith.rpc_server: Zenith.snapshotDiff returns full fallback first/on URL change and compact diff on mutation" {
    var h: RpcExtHarness = undefined;
    try h.start("sdiff");
    defer h.deinit();
    try h.navigate("/diff", "balanced");

    var d1 = try h.call("Zenith.snapshotDiff", "");
    defer d1.deinit();
    const d1_obj = d1.value.object.get("result").?.object;
    try testing.expect(d1_obj.get("fallback_full").?.bool);
    const full_len = d1_obj.get("content").?.string.len;
    try testing.expect(std.mem.indexOf(u8, d1_obj.get("content").?.string, "Count 0") != null);

    var ck = try h.call("Zenith.dispatchAction", "\"action\":\"click\",\"target\":\"#inc\",\"wait_ms\":0");
    ck.deinit();

    var d2 = try h.call("Zenith.snapshotDiff", "");
    defer d2.deinit();
    const d2_obj = d2.value.object.get("result").?.object;
    try testing.expect(!d2_obj.get("fallback_full").?.bool);
    try testing.expect(d2_obj.get("added").?.integer >= 1);
    try testing.expect(d2_obj.get("changed").?.integer >= 1);
    const diff_content = d2_obj.get("content").?.string;
    try testing.expect(std.mem.indexOf(u8, diff_content, "+ button \"Added\"") != null);
    try testing.expect(std.mem.indexOf(u8, diff_content, "~ button \"Count 1\"") != null);
    try testing.expect(diff_content.len < full_len);

    var ps = try h.call("Zenith.eval", "\"expression\":\"history.pushState({}, '', '/diff2'); location.pathname\"");
    ps.deinit();

    var d3 = try h.call("Zenith.snapshotDiff", "");
    defer d3.deinit();
    try testing.expect(d3.value.object.get("result").?.object.get("fallback_full").?.bool);
}

const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const rpc_server = @import("rpc_server.zig");
const timezone = @import("timezone.zig");
const fingerprint = @import("fingerprint.zig");
const identity = @import("identity.zig");
const zenith_cli = @import("cli.zig");
const testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");

fn tzWorkerHandler(req: *std.http.Server.Request) anyerror!void {
    if (std.mem.eql(u8, req.head.target, "/tz-worker.js")) {
        try req.respond(
            \\self.postMessage({
            \\  tz: Intl.DateTimeFormat().resolvedOptions().timeZone,
            \\  offset: new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset()
            \\});
        , .{
            .extra_headers = &.{.{ .name = "content-type", .value = "application/javascript; charset=utf-8" }},
        });
        return;
    }
    try req.respond(
        \\<!doctype html><html><body><script>
        \\window.__tzResult = null;
        \\const w = new Worker('/tz-worker.js');
        \\w.onmessage = (ev) => {
        \\  window.__tzResult = {
        \\    winTz: Intl.DateTimeFormat().resolvedOptions().timeZone,
        \\    winOffset: new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset(),
        \\    workerTz: ev.data.tz,
        \\    workerOffset: ev.data.offset
        \\  };
        \\};
        \\</script></body></html>
    , .{
        .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
    });
}

fn evalJsonValue(pool: *context_pool.ContextPool, ctx_id: []const u8, expr: []const u8) !std.json.Parsed(std.json.Value) {
    const req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"context_id\":{f},\"expression\":{f},\"timeout_ms\":5000}}",
        .{ std.json.fmt(ctx_id, .{}), std.json.fmt(expr, .{}) },
    );
    defer testing.allocator.free(req);
    const res = pool.dispatch(ctx_id, .eval, req);
    defer res.deinit(pool.allocator);
    return switch (res) {
        .ok => |bytes| try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{}),
        .err => error.TestUnexpectedResult,
    };
}

fn createCtxId(pool: *context_pool.ContextPool, params_json: []const u8) ![]u8 {
    const res = pool.createContext(params_json);
    defer res.deinit(pool.allocator);
    const bytes = switch (res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
    defer parsed.deinit();
    return try testing.allocator.dupe(u8, parsed.value.object.get("context_id").?.string);
}

test "zenith.timezone: ProcessTimezone state machine enforces pre-bound, runtime-bound, unbound active, and invalid IDs" {
    defer timezone.restoreHostForTest(testing.test_browser.env.isolate);

    var pre = timezone.ProcessTimezone.init("Europe/Vienna");
    var buf: [timezone.MAX_TIMEZONE_LEN]u8 = undefined;
    try testing.expectString("Europe/Vienna", pre.boundTimezone(&buf).?);

    const same = pre.acquire(testing.allocator, "Europe/Vienna");
    try testing.expect(same == .ok);
    try testing.expect(!same.ok.holds_unbound);

    const inherited = pre.acquire(testing.allocator, null);
    try testing.expect(inherited == .ok);
    try testing.expect(!inherited.ok.holds_unbound);

    const conflict = pre.acquire(testing.allocator, "Asia/Tokyo");
    switch (conflict) {
        .err => |e| {
            defer if (e.owned) testing.allocator.free(e.message);
            try testing.expect(std.mem.indexOf(u8, e.message, "Europe/Vienna") != null);
            try testing.expect(std.mem.indexOf(u8, e.message, "Asia/Tokyo") != null);
        },
        .ok => return error.TestExpectedError,
    }

    var dyn = timezone.ProcessTimezone.init(null);
    try testing.expectEqual(null, dyn.boundTimezone(&buf));

    const host_lease = dyn.acquire(testing.allocator, "");
    try testing.expect(host_lease == .ok);
    try testing.expect(host_lease.ok.holds_unbound);

    const blocked = dyn.acquire(testing.allocator, "Asia/Tokyo");
    switch (blocked) {
        .err => |e| {
            defer if (e.owned) testing.allocator.free(e.message);
            try testing.expect(std.mem.indexOf(u8, e.message, "host-default") != null);
        },
        .ok => return error.TestExpectedError,
    }

    dyn.release(host_lease.ok);

    const bad_shape = dyn.acquire(testing.allocator, "Europe/ Vienna");
    switch (bad_shape) {
        .err => |e| if (e.owned) testing.allocator.free(e.message),
        .ok => return error.TestExpectedError,
    }
    const unknown_iana = dyn.acquire(testing.allocator, "Mars/Phobos");
    switch (unknown_iana) {
        .err => |e| {
            defer if (e.owned) testing.allocator.free(e.message);
            try testing.expect(std.mem.indexOf(u8, e.message, "Mars/Phobos") != null);
        },
        .ok => return error.TestExpectedError,
    }
    try testing.expectEqual(null, dyn.boundTimezone(&buf));

    const bound_lease = dyn.acquire(testing.allocator, "Asia/Tokyo");
    try testing.expect(bound_lease == .ok);
    try testing.expect(bound_lease.ok.needs_isolate_sync);
    try testing.expectString("Asia/Tokyo", dyn.boundTimezone(&buf).?);

    const after_inherit = dyn.acquire(testing.allocator, null);
    try testing.expect(after_inherit == .ok);
    try testing.expect(!after_inherit.ok.holds_unbound);
    try testing.expect(after_inherit.ok.needs_isolate_sync);
}

test "zenith.timezone: createContext binds ICU timezone for Window and Worker and rejects conflicts" {
    defer timezone.restoreHostForTest(testing.test_browser.env.isolate);

    var http_srv = TestHTTPServer.init(tzWorkerHandler, 0);
    var wg: lp.WaitGroup = .{};
    wg.start();
    const http_thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &http_srv, &wg });
    wg.wait();
    defer {
        http_srv.stop();
        http_thread.join();
        http_srv.deinit();
    }
    const port = http_srv.listener.?.socket.address.getPort();

    var pool = context_pool.ContextPool.init(testing.test_app, 3);
    defer pool.deinit();

    const malformed = pool.createContext("{\"timezone\":\"Asia/Tokyo\",\"input_mode\":\"turbo\"}");
    defer malformed.deinit(pool.allocator);
    switch (malformed) {
        .err => |e| {
            try testing.expectEqual(@as(i32, -32602), e.code);
            try testing.expectString("invalid_params", e.kind);
        },
        .ok => return error.TestExpectedError,
    }

    const ctx1 = try createCtxId(&pool, "{\"timezone\":\"Europe/Vienna\",\"load_mode\":\"full\",\"allow_private_ip\":true,\"fingerprint_seed\":42,\"input_mode\":\"human\"}");
    defer testing.allocator.free(ctx1);

    const nav_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"context_id\":{f},\"url\":\"http://127.0.0.1:{d}/\",\"wait_mode\":\"spa\",\"timeout_ms\":5000}}",
        .{ std.json.fmt(ctx1, .{}), port },
    );
    defer testing.allocator.free(nav_req);
    const nav_res = pool.dispatch(ctx1, .navigate, nav_req);
    defer nav_res.deinit(pool.allocator);
    try testing.expect(nav_res == .ok);

    var ev1 = try evalJsonValue(&pool, ctx1, "window.__tzResult");
    defer ev1.deinit();
    const tz_obj = ev1.value.object.get("value").?.object;
    try testing.expectString("Europe/Vienna", tz_obj.get("winTz").?.string);
    try testing.expectEqual(@as(i64, -60), tz_obj.get("winOffset").?.integer);
    try testing.expectString("Europe/Vienna", tz_obj.get("workerTz").?.string);
    try testing.expectEqual(@as(i64, -60), tz_obj.get("workerOffset").?.integer);

    const expected_fp = fingerprint.Profile.derive(42, identity.deriveProfile(identity.default_desktop_ua, false));
    var ev_fp = try evalJsonValue(&pool, ctx1, "({hc: navigator.hardwareConcurrency, sx: window.screenX, sy: window.screenY})");
    defer ev_fp.deinit();
    const fp_obj = ev_fp.value.object.get("value").?.object;
    try testing.expectEqual(@as(i64, @intCast(expected_fp.hardware_concurrency)), fp_obj.get("hc").?.integer);
    try testing.expectEqual(@as(i64, expected_fp.screen_x), fp_obj.get("sx").?.integer);
    try testing.expectEqual(@as(i64, expected_fp.screen_y), fp_obj.get("sy").?.integer);

    const ctx2 = try createCtxId(&pool, "{\"fingerprint_seed\":99,\"input_mode\":\"fast\"}");
    defer testing.allocator.free(ctx2);
    var ev2 = try evalJsonValue(&pool, ctx2, "Intl.DateTimeFormat().resolvedOptions().timeZone + ' ' + new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset()");
    defer ev2.deinit();
    try testing.expectString("Europe/Vienna -60", ev2.value.object.get("value").?.string);

    const conflict = pool.createContext("{\"timezone\":\"America/New_York\"}");
    defer conflict.deinit(pool.allocator);
    switch (conflict) {
        .err => |e| {
            try testing.expectEqual(@as(i32, -32602), e.code);
            try testing.expectString("invalid_params", e.kind);
            try testing.expect(std.mem.indexOf(u8, e.message, "Europe/Vienna") != null);
            try testing.expect(std.mem.indexOf(u8, e.message, "America/New_York") != null);
        },
        .ok => return error.TestExpectedError,
    }
}

test "zenith.timezone: active host-default context blocks timezone binding until disposed via RpcServer" {
    defer timezone.restoreHostForTest(testing.test_browser.env.isolate);

    const sock_path = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/zrpc-tz-{d}.sock", .{std.c.getpid()}, 0);
    defer testing.allocator.free(sock_path);
    const srv = try rpc_server.RpcServer.init(testing.test_app, sock_path, 2, 0);
    defer srv.deinit();

    const c_host = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Zenith.createContext\",\"params\":{}}");
    defer srv.allocator.free(c_host);
    const p_host = try std.json.parseFromSlice(std.json.Value, testing.allocator, c_host, .{});
    defer p_host.deinit();
    const host_id = p_host.value.object.get("result").?.object.get("context_id").?.string;

    const blocked = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"Zenith.createContext\",\"params\":{\"timezone\":\"Asia/Tokyo\"}}");
    defer srv.allocator.free(blocked);
    const p_blocked = try std.json.parseFromSlice(std.json.Value, testing.allocator, blocked, .{});
    defer p_blocked.deinit();
    const err_obj = p_blocked.value.object.get("error").?.object;
    try testing.expectEqual(@as(i64, -32602), err_obj.get("code").?.integer);
    try testing.expectString("invalid_params", err_obj.get("kind").?.string);

    const disp_req = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"Zenith.disposeContext\",\"params\":{{\"context_id\":\"{s}\"}}}}", .{host_id});
    defer testing.allocator.free(disp_req);
    const disp_resp = try srv.handleLine(disp_req);
    defer srv.allocator.free(disp_resp);

    const c_tokyo = try srv.handleLine("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"Zenith.createContext\",\"params\":{\"timezone\":\"Asia/Tokyo\"}}");
    defer srv.allocator.free(c_tokyo);
    const p_tokyo = try std.json.parseFromSlice(std.json.Value, testing.allocator, c_tokyo, .{});
    defer p_tokyo.deinit();
    const tokyo_id = p_tokyo.value.object.get("result").?.object.get("context_id").?.string;

    const eval_req = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"Zenith.eval\",\"params\":{{\"context_id\":\"{s}\",\"expression\":\"Intl.DateTimeFormat().resolvedOptions().timeZone + ' ' + new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset()\"}}}}",
        .{tokyo_id},
    );
    defer testing.allocator.free(eval_req);
    const eval_resp = try srv.handleLine(eval_req);
    defer srv.allocator.free(eval_resp);
    const p_eval = try std.json.parseFromSlice(std.json.Value, testing.allocator, eval_resp, .{});
    defer p_eval.deinit();
    try testing.expectString("Asia/Tokyo -540", p_eval.value.object.get("result").?.object.get("value").?.string);
}

test "zenith.timezone: zenith-rpc and agent-exec CLI parse --timezone, --fingerprint-seed, and --input-mode and render help" {
    const saved_log_opts = lp.log.opts;
    defer lp.log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rpc_argv = [_][*:0]const u8{
        "zenith-browser", "zenith-rpc",
        "--unix-socket",  "/tmp/z-tz.sock",
        "--timezone",     "Europe/Vienna",
    };
    const rpc_parsed = (try zenith_cli.parseArgs(a, .{ .vector = &rpc_argv })).?;
    try testing.expectString("Europe/Vienna", rpc_parsed.command.@"zenith-rpc".timezone.?);
    const rpc_cfg = try zenith_cli.buildRpcConfig(a, rpc_parsed.exec_name, rpc_parsed.command.@"zenith-rpc");
    defer rpc_cfg.deinit(a);
    try testing.expectString("Europe/Vienna", rpc_cfg.timezone().?);

    const exec_help = try zenith_cli.formatHelp(testing.allocator, "zenith-browser", .@"agent-exec");
    defer testing.allocator.free(exec_help);
    try testing.expect(std.mem.indexOf(u8, exec_help, "--fingerprint-seed <UINT64>") != null);
    try testing.expect(std.mem.indexOf(u8, exec_help, "--input-mode <MODE>") != null);
    try testing.expect(std.mem.indexOf(u8, exec_help, "--timezone") != null);
}

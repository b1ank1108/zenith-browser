const std = @import("std");
const lp = @import("lightpanda");

const agent_exec = @import("agent_exec.zig");
const zenith_cli = @import("cli.zig");
const context_pool = @import("context_pool.zig");
const rpc_server = @import("rpc_server.zig");
const session_store = @import("session_store.zig");
const lp_testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");

test "agent_exec: buildCreateContextParamsJson includes init_scripts, response_rules, timezone, fingerprint_seed, and input_mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const opts: zenith_cli.AgentExec = .{
        .allow_private_ip = true,
        .download_dir = "/tmp/zenith-dl",
        .timezone = "Europe/Vienna",
        .fingerprint_seed = 123456,
        .input_mode = "human",
    };
    const scripts = [_][]const u8{ "window.a = 1;", "window.b = 2;" };
    const rules_val = try std.json.parseFromSliceLeaky(
        std.json.Value,
        a,
        "[\n  {\"url_pattern\":\"*/api/*\",\"action\":\"stub\",\"body\":{\"code\":0}}\n]",
        .{ .parse_numbers = false },
    );

    const json = try agent_exec.buildCreateContextParamsJson(a, opts, &scripts, rules_val);
    try std.testing.expect(std.mem.indexOfAny(u8, json, "\r\n") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();

    const obj = parsed.value.object;
    try std.testing.expectEqual(true, obj.get("allow_mutating").?.bool);
    try std.testing.expectEqualStrings("full", obj.get("load_mode").?.string);
    try std.testing.expectEqual(true, obj.get("ignore_cert_errors").?.bool);
    try std.testing.expectEqualStrings("/tmp/zenith-dl", obj.get("download_dir").?.string);
    try std.testing.expectEqualStrings("Europe/Vienna", obj.get("timezone").?.string);
    try std.testing.expectEqual(@as(i64, 123456), obj.get("fingerprint_seed").?.integer);
    try std.testing.expectEqualStrings("human", obj.get("input_mode").?.string);

    const is_arr = obj.get("init_scripts").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), is_arr.len);
    try std.testing.expectEqualStrings("window.a = 1;", is_arr[0].string);
    try std.testing.expectEqualStrings("window.b = 2;", is_arr[1].string);

    const rr_arr = obj.get("response_rules").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), rr_arr.len);
    try std.testing.expectEqualStrings("*/api/*", rr_arr[0].object.get("url_pattern").?.string);
    try std.testing.expectEqualStrings("stub", rr_arr[0].object.get("action").?.string);

    const hdrs = [_]zenith_cli.HeaderEntry{ .{ .name = "X-Auth", .value = "old" }, .{ .name = "X-Auth", .value = "new" } };
    const scopes = [_][]const u8{ "app.test", "api.app.test" };
    const ext_json = try agent_exec.buildCreateContextParamsJsonFromConfig(a, .{
        .allow_mutating = false,
        .viewport = .{ .width = 1440, .height = 900 },
        .accept_language = "zh-CN,zh;q=0.9",
        .headers = &hdrs,
        .scope_hosts = &scopes,
        .ignore_cert_errors = false,
    });
    const ext_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, ext_json, .{});
    defer ext_parsed.deinit();
    const eobj = ext_parsed.value.object;
    try std.testing.expectEqual(false, eobj.get("allow_mutating").?.bool);
    try std.testing.expectEqual(@as(i64, 1440), eobj.get("viewport_width").?.integer);
    try std.testing.expectEqual(@as(i64, 900), eobj.get("viewport_height").?.integer);
    try std.testing.expectEqualStrings("zh-CN,zh;q=0.9", eobj.get("accept_language").?.string);
    try std.testing.expectEqualStrings("new", eobj.get("headers").?.object.get("X-Auth").?.string);
    try std.testing.expectEqual(@as(usize, 2), eobj.get("scope_hosts").?.array.items.len);
    try std.testing.expectEqual(false, eobj.get("ignore_cert_errors").?.bool);
    try std.testing.expect(eobj.get("timezone") == null);
    try std.testing.expect(eobj.get("fingerprint_seed") == null);
    try std.testing.expect(eobj.get("input_mode") == null);
}

test "agent_exec: compact default output, --full-output, and --no-snapshot" {
    const def = agent_exec.executeToJson(std.testing.allocator, lp_testing.test_app, .{ .eval = "return 7;" }, null);
    defer def.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), def.exit_code);
    const pd = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, def.json, .{});
    defer pd.deinit();
    try std.testing.expect(pd.value.object.get("snapshot") != null);
    try std.testing.expect(pd.value.object.get("captured_requests") == null);
    try std.testing.expect(pd.value.object.get("cookies") == null);

    const full = agent_exec.executeToJson(std.testing.allocator, lp_testing.test_app, .{ .eval = "return 7;", .full_output = true, .no_snapshot = true }, null);
    defer full.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), full.exit_code);
    const pf = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full.json, .{});
    defer pf.deinit();
    try std.testing.expect(pf.value.object.get("snapshot") == null);
    try std.testing.expect(pf.value.object.get("captured_requests") != null);
    try std.testing.expect(pf.value.object.get("cookies") != null);
}

test "agent_exec: Config.parseArgs accepts repeatable --init-script, --response-rules, --timezone, --fingerprint-seed, and --input-mode" {
    const saved_log_opts = lp.log.opts;
    defer lp.log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const argv = [_][*:0]const u8{
        "zenith-browser",
        "agent-exec",
        "--init-script",
        "/tmp/a.js",
        "--init-script",
        "/tmp/b.js",
        "--response-rules",
        "/tmp/rules.json",
        "--timezone",
        "Europe/Vienna",
        "--fingerprint-seed",
        "987654321",
        "--input-mode",
        "human",
        "-e",
        "return 1;",
    };
    const parsed = (try zenith_cli.parseArgs(arena.allocator(), .{ .vector = &argv })).?;
    const opts = parsed.command.@"agent-exec";
    try std.testing.expectEqual(@as(usize, 2), opts.init_script.items.len);
    try std.testing.expectEqualStrings("/tmp/a.js", opts.init_script.items[0]);
    try std.testing.expectEqualStrings("/tmp/b.js", opts.init_script.items[1]);
    try std.testing.expectEqualStrings("/tmp/rules.json", opts.response_rules.?);
    try std.testing.expectEqualStrings("Europe/Vienna", opts.timezone.?);
    try std.testing.expectEqual(@as(u64, 987654321), opts.fingerprint_seed);
    try std.testing.expectEqualStrings("human", opts.input_mode.?);

    {
        lp.log.expectLog(&.{.app});
        const bad_im = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--input-mode", "turbo", "-e", "return 1;" };
        try std.testing.expectError(error.InvalidArgument, zenith_cli.parseArgs(arena.allocator(), .{ .vector = &bad_im }));
    }
    {
        lp.log.expectLog(&.{.app});
        const bad_tz = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--timezone", "Europe/ Vienna", "-e", "return 1;" };
        try std.testing.expectError(error.InvalidArgument, zenith_cli.parseArgs(arena.allocator(), .{ .vector = &bad_tz }));
    }
}

test "agent_exec: loadInitScripts enforces 256 KiB cap and loadResponseRulesJson rejects bad JSON" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.writeFile(lp.io, .{ .sub_path = "s1.js", .data = "window.x=1;" });
    const big = try std.testing.allocator.alloc(u8, context_pool.MAX_INIT_SCRIPTS_BYTES);
    defer std.testing.allocator.free(big);
    @memset(big, 'a');
    try tmp.dir.writeFile(lp.io, .{ .sub_path = "big.js", .data = big });
    try tmp.dir.writeFile(lp.io, .{ .sub_path = "good.json", .data = "[\n  {\n    \"url_pattern\": \"*\",\n    \"action\": \"stub\"\n  }\n]\n" });
    try tmp.dir.writeFile(lp.io, .{ .sub_path = "bad.json", .data = "{\"not\":\"array\"}" });

    const dir_path = try tmp.dir.realPathFileAlloc(lp.io, ".", a);
    const p_s1 = try std.fmt.allocPrintSentinel(a, "{s}/s1.js", .{dir_path}, 0);
    const p_big = try std.fmt.allocPrintSentinel(a, "{s}/big.js", .{dir_path}, 0);
    const p_good = try std.fmt.allocPrintSentinel(a, "{s}/good.json", .{dir_path}, 0);
    const p_bad = try std.fmt.allocPrintSentinel(a, "{s}/bad.json", .{dir_path}, 0);
    const p_missing = try std.fmt.allocPrintSentinel(a, "{s}/missing.js", .{dir_path}, 0);

    const loaded = try agent_exec.loadInitScripts(a, &.{p_s1});
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings("window.x=1;", loaded[0]);

    try std.testing.expectError(error.InitScriptsTooLarge, agent_exec.loadInitScripts(a, &.{ p_s1, p_big }));
    try std.testing.expectError(error.FileNotFound, agent_exec.loadInitScripts(a, &.{p_missing}));

    const good_rules = (try agent_exec.loadResponseRules(a, p_good)).?;
    const create_json = try agent_exec.buildCreateContextParamsJson(a, .{}, &.{}, good_rules);
    try std.testing.expect(std.mem.indexOf(u8, create_json, "stub") != null);
    try std.testing.expect(std.mem.indexOfAny(u8, create_json, "\r\n") == null);
    try std.testing.expectError(error.InvalidResponseRules, agent_exec.loadResponseRules(a, p_bad));
    try std.testing.expectError(error.FileNotFound, agent_exec.loadResponseRules(a, p_missing));
}

test "agent_exec: --state-file persists and reloads cookies and storage in in-process and unix-socket modes" {
    const Handler = struct {
        fn handle(req: *std.http.Server.Request) !void {
            return req.respond(
                "<!doctype html><html><head><title>State Test</title></head><body>ok</body></html>",
                .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
            );
        }
    };

    var http_srv = TestHTTPServer.init(Handler.handle, 0);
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

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_path = try lp_testing.tmpPath(&tmp, "exec-state.json");
    const state_path_z = try std.testing.allocator.dupeSentinel(u8, state_path, 0);
    defer std.testing.allocator.free(state_path_z);

    const script1 = try std.fmt.allocPrint(std.testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/");
        \\await page.setCookie({{ name: "auth", value: "tok-1", httpOnly: true }});
        \\await page.setStorage("local", "theme", "dark");
        \\return "saved";
    , .{port});
    defer std.testing.allocator.free(script1);

    const out1 = agent_exec.executeToJson(std.testing.allocator, lp_testing.test_app, .{
        .eval = script1,
        .allow_private_ip = true,
        .state_file = state_path_z,
    }, null);
    defer out1.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), out1.exit_code);

    const script2 = try std.fmt.allocPrint(std.testing.allocator,
        \\const c = await page.cookies();
        \\await page.goto("http://127.0.0.1:{d}/");
        \\const before = await page.evaluate(() => localStorage.getItem("theme"));
        \\await page.setStorage("local", "theme", "light");
        \\return {{ cookieVal: c.find(x => x.name === "auth")?.value ?? "", before }};
    , .{port});
    defer std.testing.allocator.free(script2);

    const out2 = agent_exec.executeToJson(std.testing.allocator, lp_testing.test_app, .{
        .eval = script2,
        .allow_private_ip = true,
        .state_file = state_path_z,
    }, null);
    defer out2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), out2.exit_code);
    const p2 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out2.json, .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("tok-1", p2.value.object.get("result").?.object.get("cookieVal").?.string);
    try std.testing.expectEqualStrings("dark", p2.value.object.get("result").?.object.get("before").?.string);

    const sock_path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/zexec-st-{d}.sock", .{std.c.getpid()}, 0);
    defer std.testing.allocator.free(sock_path);
    const rpc_srv = try rpc_server.RpcServer.init(lp_testing.test_app, sock_path, 2, 0);
    const rpc_thread = try std.Thread.spawn(.{}, rpc_server.RpcServer.serve, .{rpc_srv});
    defer {
        rpc_srv.stop();
        rpc_thread.join();
        rpc_srv.deinit();
    }

    const script3 = try std.fmt.allocPrint(std.testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/");
        \\return await page.evaluate(() => localStorage.getItem("theme"));
    , .{port});
    defer std.testing.allocator.free(script3);

    const out3 = agent_exec.executeToJson(std.testing.allocator, null, .{
        .eval = script3,
        .allow_private_ip = true,
        .unix_socket = sock_path,
        .state_file = state_path_z,
    }, null);
    defer out3.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), out3.exit_code);
    const p3 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out3.json, .{});
    defer p3.deinit();
    try std.testing.expectEqualStrings("light", p3.value.object.get("result").?.string);
}

test "agent_exec: --session reuse, context_not_found recovery, --list-sessions, and --close-session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(lp.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const sdir = try session_store.ensureSessionDir(std.testing.allocator, base);
    defer std.testing.allocator.free(sdir);

    const sock_path = try session_store.buildSocketPath(std.testing.allocator, sdir, "work-1");
    defer std.testing.allocator.free(sock_path);
    const rpc_srv = try rpc_server.RpcServer.init(lp_testing.test_app, sock_path, 4, 0);
    const rpc_thread = try std.Thread.spawn(.{}, rpc_server.RpcServer.serve, .{rpc_srv});
    defer {
        rpc_srv.stop();
        rpc_thread.join();
        rpc_srv.deinit();
    }

    try session_store.writeSessionMetadata(std.testing.allocator, sdir, .{
        .name = "work-1",
        .pid = std.c.getpid(),
        .socket_path = sock_path,
        .context_id = "ctx-missing",
        .created_at_ms = 1700000000000,
        .idle_timeout_ms = 900_000,
    });
    try session_store.writeSessionMetadata(std.testing.allocator, sdir, .{
        .name = "dead-1",
        .pid = 99999999,
        .socket_path = "/tmp/nonexistent-zenith-dead.sock",
        .context_id = "ctx-99",
        .created_at_ms = 1700000000000,
        .idle_timeout_ms = 900_000,
    });

    const out1 = agent_exec.executeToJson(std.testing.allocator, null, .{
        .session = "work-1",
        .fingerprint_seed = 42,
        .input_mode = "fast",
        .eval = "await page.evaluate(() => { window.__marker = 'persisted-42'; }); return 'r1';",
    }, sdir);
    defer out1.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), out1.exit_code);
    try std.testing.expectEqual(@as(usize, 1), rpc_srv.pool.activeCount());

    const meta1 = (try session_store.readSessionMetadata(std.testing.allocator, sdir, "work-1")).?;
    defer meta1.deinit(std.testing.allocator);
    try std.testing.expect(!std.mem.eql(u8, "ctx-missing", meta1.context_id));
    try std.testing.expectEqualStrings("full", meta1.load_mode);
    try std.testing.expectEqual(@as(u64, 42), meta1.fingerprint_seed);
    try std.testing.expectEqualStrings("fast", meta1.input_mode);

    const out2 = agent_exec.executeToJson(std.testing.allocator, null, .{
        .session = "work-1",
        .eval = "return await page.evaluate(() => window.__marker);",
    }, sdir);
    defer out2.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), out2.exit_code);
    const p2 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out2.json, .{});
    defer p2.deinit();
    try std.testing.expectEqualStrings("persisted-42", p2.value.object.get("result").?.string);
    try std.testing.expectEqual(@as(usize, 0), p2.value.object.get("warnings").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), rpc_srv.pool.activeCount());

    var warn_hdrs: std.ArrayList(zenith_cli.HeaderEntry) = .empty;
    defer warn_hdrs.deinit(std.testing.allocator);
    try warn_hdrs.append(std.testing.allocator, .{ .name = "X-Secret", .value = "topsecret" });
    var warn_scopes: std.ArrayList([]const u8) = .empty;
    defer warn_scopes.deinit(std.testing.allocator);
    try warn_scopes.append(std.testing.allocator, "only.example.test");

    const out_warn = agent_exec.executeToJson(std.testing.allocator, null, .{
        .session = "work-1",
        .load_mode = "crawl",
        .proxy = "http://127.0.0.1:9999",
        .viewport = .{ .width = 1440, .height = 900 },
        .accept_language = "zh-CN",
        .scope_host = warn_scopes,
        .ignore_cert_errors = .enforce,
        .header = warn_hdrs,
        .timezone = "Asia/Tokyo",
        .fingerprint_seed = 99,
        .input_mode = "human",
        .eval = "return 'still-ok';",
    }, sdir);
    defer out_warn.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), out_warn.exit_code);
    const pw = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out_warn.json, .{});
    defer pw.deinit();
    try std.testing.expectEqual(true, pw.value.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("still-ok", pw.value.object.get("result").?.string);
    const warns = pw.value.object.get("warnings").?.array.items;
    try std.testing.expectEqual(@as(usize, 10), warns.len);
    for (warns) |w| try std.testing.expect(std.mem.indexOf(u8, w.string, "topsecret") == null);

    const list_out = agent_exec.executeToJson(std.testing.allocator, null, .{ .list_sessions = true }, sdir);
    defer list_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), list_out.exit_code);
    const lp_json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, list_out.json, .{});
    defer lp_json.deinit();
    try std.testing.expect(lp_json.value.object.get("ok").?.bool);
    const sessions = lp_json.value.object.get("sessions").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), sessions.len);
    try std.testing.expectEqualStrings("dead-1", sessions[0].object.get("name").?.string);
    try std.testing.expectEqual(false, sessions[0].object.get("alive").?.bool);
    try std.testing.expectEqualStrings("work-1", sessions[1].object.get("name").?.string);
    try std.testing.expectEqual(true, sessions[1].object.get("alive").?.bool);
    try std.testing.expectEqualStrings(meta1.context_id, sessions[1].object.get("context_id").?.string);

    const close_out = agent_exec.executeToJson(std.testing.allocator, null, .{ .close_session = "work-1" }, sdir);
    defer close_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), close_out.exit_code);
    const cp_json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, close_out.json, .{});
    defer cp_json.deinit();
    try std.testing.expect(cp_json.value.object.get("ok").?.bool);
    try std.testing.expect(cp_json.value.object.get("closed").?.bool);
    try std.testing.expectEqualStrings("work-1", cp_json.value.object.get("session").?.string);
    try std.testing.expectEqual(@as(usize, 0), rpc_srv.pool.activeCount());
    try std.testing.expectEqual(@as(?session_store.SessionMetadata, null), try session_store.readSessionMetadata(std.testing.allocator, sdir, "work-1"));
}

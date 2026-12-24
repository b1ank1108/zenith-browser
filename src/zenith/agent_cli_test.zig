const std = @import("std");
const lp = @import("lightpanda");

const agent_cli = @import("agent_cli.zig");
const agent_exec = @import("agent_exec.zig");
const rpc_server = @import("rpc_server.zig");
const session_store = @import("session_store.zig");
const lp_testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");

const log = lp.log;
const Command = agent_cli.Command;

test "zenith.agent_cli: parseArgs and formatHelp cover all 23 atomic subcommands" {
    const saved_log_opts = log.opts;
    defer log.opts = saved_log_opts;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    inline for (@typeInfo(Command).@"enum".field_names) |cmd_name| {
        const cmd = Command.fromName(cmd_name).?;
        const help_txt = try agent_cli.formatHelp(std.testing.allocator, "zenith-browser", cmd);
        defer std.testing.allocator.free(help_txt);
        try std.testing.expect(std.mem.indexOf(u8, help_txt, "usage: zenith-browser ") != null);
        try std.testing.expect(std.mem.indexOf(u8, help_txt, "--json") != null);
    }

    const open_help = try agent_cli.formatHelp(std.testing.allocator, "zenith-browser", .open);
    defer std.testing.allocator.free(open_help);
    try std.testing.expect(std.mem.indexOf(u8, open_help, "--timezone <IANA>") != null);
    try std.testing.expect(std.mem.indexOf(u8, open_help, "--fingerprint-seed <UINT64>") != null);
    try std.testing.expect(std.mem.indexOf(u8, open_help, "--input-mode <auto|fast|human>") != null);

    const open_p = (try agent_cli.parseArgs(a, .open, &.{
        "https://example.com",        "--allow-private-ip", "--viewport",    "1280x720",
        "--header",                   "X-Test: a:b",        "--scope-host",  "example.com",
        "--ignore-cert-errors=false", "--timezone",         "Europe/Vienna", "--fingerprint-seed",
        "4242",                       "--input-mode",       "human",         "--json",
    })).opts;
    try std.testing.expectEqualStrings(session_store.DEFAULT_SESSION_NAME, open_p.session);
    try std.testing.expectEqualStrings("https://example.com", open_p.url.?);
    try std.testing.expectEqual(@as(?[]const u8, null), open_p.load_mode);
    try std.testing.expectEqual(@as(?bool, false), open_p.ignore_cert_errors);
    try std.testing.expectEqualStrings("Europe/Vienna", open_p.timezone.?);
    try std.testing.expectEqual(@as(u64, 4242), open_p.fingerprint_seed);
    try std.testing.expectEqualStrings("human", open_p.input_mode.?);
    try std.testing.expectEqual(@as(?bool, null), (try agent_cli.parseArgs(a, .open, &.{"https://example.com"})).opts.ignore_cert_errors);
    try std.testing.expect(open_p.json);

    try std.testing.expectEqual(@as(usize, 1), (try agent_cli.parseArgs(a, .type, &.{"hello"})).opts.positionals.len);
    try std.testing.expectEqual(@as(usize, 2), (try agent_cli.parseArgs(a, .type, &.{ "@1", "hello" })).opts.positionals.len);
    try std.testing.expectEqual(@as(usize, 1), (try agent_cli.parseArgs(a, .press, &.{"Enter"})).opts.positionals.len);
    try std.testing.expectEqual(@as(usize, 2), (try agent_cli.parseArgs(a, .press, &.{ "@1", "Enter" })).opts.positionals.len);
    try std.testing.expect((try agent_cli.parseArgs(a, .check, &.{ "@3", "false" })).opts.uncheck);
    try std.testing.expect((try agent_cli.parseArgs(a, .check, &.{ "@3", "--uncheck" })).opts.uncheck);

    const sc = (try agent_cli.parseArgs(a, .scroll, &.{ "--dx", "-120", "--dy", "400" })).opts;
    try std.testing.expectEqual(@as(?i32, -120), sc.delta_x);
    try std.testing.expectEqual(@as(?i32, 400), sc.delta_y);

    const w_fn = (try agent_cli.parseArgs(a, .wait, &.{ "--fn", "window.ready === true", "--timeout-ms", "5000" })).opts;
    try std.testing.expectEqualStrings("window.ready === true", w_fn.wait_fn.?);
    try std.testing.expectEqual(@as(?u32, 5000), w_fn.timeout_ms);

    try std.testing.expectError(error.MissingArgument, agent_cli.parseArgs(a, .wait, &.{}));
    try std.testing.expectError(error.InvalidArgument, agent_cli.parseArgs(a, .wait, &.{ "100", "--network-idle" }));
    try std.testing.expectError(error.InvalidArgument, agent_cli.parseArgs(a, .close, &.{ "--all", "--state-file", "/tmp/s.json" }));
    log.expectLog(&.{.app});
    try std.testing.expectError(error.UnknownOption, agent_cli.parseArgs(a, .snap, &.{"--bogus"}));
    log.expectLog(&.{.app});
    try std.testing.expectError(error.InvalidArgument, agent_cli.parseArgs(a, .open, &.{ "https://example.com", "--timezone", "Europe/ Vienna" }));
    log.expectLog(&.{.app});
    try std.testing.expectError(error.InvalidArgument, agent_cli.parseArgs(a, .open, &.{ "https://example.com", "--input-mode", "turbo" }));
    log.expectLog(&.{.app});
    try std.testing.expectError(error.InvalidArgument, agent_cli.parseArgs(a, .open, &.{ "https://example.com", "--fingerprint-seed", "not-a-num" }));
    log.expectLog(&.{.app});
    try std.testing.expectError(error.UnknownOption, agent_cli.parseArgs(a, .snap, &.{ "--timezone", "UTC" }));
}

test "zenith.agent_cli: persistent flow with diff, tabs, logs, eval, warnings, agent-exec share, and close" {
    const Handler = struct {
        fn handle(req: *std.http.Server.Request) !void {
            const html: []const u8 = if (std.mem.eql(u8, req.head.target, "/"))
                \\<!doctype html><html><head><title>SPA Home</title></head><body>
                \\<h1>Welcome</h1><p>R1</p><p>R2</p><p>R3</p><p>R4</p><p>R5</p><p>R6</p>
                \\<label for="user">Username</label><input id="user" type="text">
                \\<label for="agree">Agree</label><input id="agree" type="checkbox">
                \\<select id="role"><option value="u">User</option><option value="a">Admin</option></select>
                \\<button id="go" onclick="document.cookie='sid=abc; path=/'; console.warn('clicked-warn'); const d=document.createElement('p'); d.id='status'; d.textContent='Hello ' + document.getElementById('user').value; document.body.appendChild(d);">Submit</button>
                \\<script>console.log("boot-ok");</script></body></html>
            else
                "<!doctype html><html><head><title>Tab Two</title></head><body><h1>Second Tab</h1></body></html>";
            try req.respond(html, .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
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
    const base = try tmp.dir.realPathFileAlloc(lp.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const sdir = try session_store.ensureSessionDir(std.testing.allocator, base);
    defer std.testing.allocator.free(sdir);

    const sock_path = try session_store.buildSocketPath(std.testing.allocator, sdir, session_store.DEFAULT_SESSION_NAME);
    defer std.testing.allocator.free(sock_path);
    const rpc_srv = try rpc_server.RpcServer.init(lp_testing.test_app, sock_path, 4, 0);
    const rpc_thread = try std.Thread.spawn(.{}, rpc_server.RpcServer.serve, .{rpc_srv});
    defer {
        rpc_srv.stop();
        rpc_thread.join();
        rpc_srv.deinit();
    }

    const st0 = agent_cli.execute(std.testing.allocator, .{ .command = .status }, sdir);
    defer st0.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), st0.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, st0.stdout, "not running") != null);

    try session_store.writeSessionMetadata(std.testing.allocator, sdir, .{
        .name = session_store.DEFAULT_SESSION_NAME,
        .pid = std.c.getpid(),
        .socket_path = sock_path,
        .context_id = "ctx-missing",
        .created_at_ms = 1700000000000,
        .idle_timeout_ms = 900_000,
    });

    const url1 = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/", .{port});
    defer std.testing.allocator.free(url1);
    const url2 = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/two", .{port});
    defer std.testing.allocator.free(url2);

    const open_out = agent_cli.execute(std.testing.allocator, .{ .command = .open, .url = url1, .allow_private_ip = true }, sdir);
    defer open_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), open_out.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, open_out.stdout, "Submit") != null);

    const fill_out = agent_cli.execute(std.testing.allocator, .{ .command = .fill, .positionals = &.{ "#user", "Alice" } }, sdir);
    defer fill_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), fill_out.exit_code);
    try std.testing.expect(fill_out.stdout.len < open_out.stdout.len);

    const check_out = agent_cli.execute(std.testing.allocator, .{ .command = .check, .positionals = &.{"#agree"} }, sdir);
    defer check_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), check_out.exit_code);

    const sel_out = agent_cli.execute(std.testing.allocator, .{ .command = .select, .positionals = &.{ "#role", "Admin" } }, sdir);
    defer sel_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), sel_out.exit_code);

    const type_out = agent_cli.execute(std.testing.allocator, .{ .command = .type, .positionals = &.{ "#user", "!" }, .no_diff = true }, sdir);
    defer type_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), type_out.exit_code);

    const press_out = agent_cli.execute(std.testing.allocator, .{ .command = .press, .positionals = &.{"Tab"}, .no_diff = true }, sdir);
    defer press_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), press_out.exit_code);

    const hover_out = agent_cli.execute(std.testing.allocator, .{ .command = .hover, .positionals = &.{"#go"}, .no_diff = true }, sdir);
    defer hover_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), hover_out.exit_code);

    const scroll_out = agent_cli.execute(std.testing.allocator, .{ .command = .scroll, .positionals = &.{"down"}, .no_diff = true }, sdir);
    defer scroll_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), scroll_out.exit_code);

    const click_out = agent_cli.execute(std.testing.allocator, .{ .command = .click, .positionals = &.{"#go"}, .json = true }, sdir);
    defer click_out.deinit(std.testing.allocator);
    const cp = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, click_out.stdout, .{});
    defer cp.deinit();
    try std.testing.expectEqual(true, cp.value.object.get("ok").?.bool);
    try std.testing.expectEqual(false, cp.value.object.get("fallback_full").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, cp.value.object.get("content").?.string, "Hello Alice!") != null);

    const diff_out = agent_cli.execute(std.testing.allocator, .{ .command = .diff }, sdir);
    defer diff_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), diff_out.exit_code);

    const read_out = agent_cli.execute(std.testing.allocator, .{ .command = .read }, sdir);
    defer read_out.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, read_out.stdout, "Welcome") != null);

    const wait_out = agent_cli.execute(std.testing.allocator, .{ .command = .wait, .wait_text = "Hello Alice!" }, sdir);
    defer wait_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), wait_out.exit_code);

    const wait_fn_out = agent_cli.execute(std.testing.allocator, .{ .command = .wait, .wait_fn = "document.title === 'SPA Home'" }, sdir);
    defer wait_fn_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), wait_fn_out.exit_code);

    const wait_ms_out = agent_cli.execute(std.testing.allocator, .{ .command = .wait, .positionals = &.{"10"} }, sdir);
    defer wait_ms_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), wait_ms_out.exit_code);

    const eval_out = agent_cli.execute(std.testing.allocator, .{ .command = .eval, .positionals = &.{"document.getElementById('agree').checked"}, .json = true }, sdir);
    defer eval_out.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, eval_out.stdout, "\"value\":true") != null);

    const logs_out = agent_cli.execute(std.testing.allocator, .{ .command = .logs, .level = "warn", .json = true }, sdir);
    defer logs_out.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, logs_out.stdout, "clicked-warn") != null);

    const shot_path = try lp_testing.tmpPath(&tmp, "shot.png");
    const shot_out = agent_cli.execute(std.testing.allocator, .{ .command = .shot, .path = shot_path, .json = true }, sdir);
    defer shot_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), shot_out.exit_code);
    try std.testing.expect(agent_exec.fileExists(shot_path));

    const snap_out = agent_cli.execute(std.testing.allocator, .{ .command = .snap, .interactive_only = true, .json = true }, sdir);
    defer snap_out.deinit(std.testing.allocator);
    const sj = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, snap_out.stdout, .{});
    defer sj.deinit();
    var submit_ref: []const u8 = "";
    for (sj.value.object.get("refs").?.array.items) |r| {
        if (std.mem.eql(u8, r.object.get("name").?.string, "Submit")) {
            submit_ref = r.object.get("ref").?.string;
            break;
        }
    }
    try std.testing.expect(submit_ref.len > 0);
    const share_script = try std.fmt.allocPrint(std.testing.allocator, "await page.click({f}); return await page.evaluate(() => document.querySelectorAll('#status').length);", .{std.json.fmt(submit_ref, .{})});
    defer std.testing.allocator.free(share_script);
    const exec_share = agent_exec.executeToJson(std.testing.allocator, null, .{ .session = session_store.DEFAULT_SESSION_NAME, .eval = share_script }, sdir);
    defer exec_share.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), exec_share.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, exec_share.json, "\"result\":2") != null);

    const nt_out = agent_cli.execute(std.testing.allocator, .{ .command = .@"new-tab", .url = url2, .json = true }, sdir);
    defer nt_out.deinit(std.testing.allocator);
    const ntp = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, nt_out.stdout, .{});
    defer ntp.deinit();
    const tab2_id = ntp.value.object.get("id").?.string;
    try std.testing.expect(std.mem.indexOf(u8, ntp.value.object.get("snapshot").?.string, "Second Tab") != null);

    const tabs_out = agent_cli.execute(std.testing.allocator, .{ .command = .tabs, .json = true }, sdir);
    defer tabs_out.deinit(std.testing.allocator);
    const tp = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, tabs_out.stdout, .{});
    defer tp.deinit();
    try std.testing.expectEqual(@as(usize, 2), tp.value.object.get("pages").?.array.items.len);

    const sw_out = agent_cli.execute(std.testing.allocator, .{ .command = .@"switch-tab", .positionals = &.{"main"} }, sdir);
    defer sw_out.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, sw_out.stdout, "SPA Home") != null);

    const ct_out = agent_cli.execute(std.testing.allocator, .{ .command = .@"close-tab", .positionals = &.{tab2_id} }, sdir);
    defer ct_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), ct_out.exit_code);

    const warn_txt = agent_cli.execute(std.testing.allocator, .{ .command = .open, .url = url1, .load_mode = "crawl", .proxy = "http://127.0.0.1:9999", .no_snap = true }, sdir);
    defer warn_txt.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, warn_txt.stdout, "warning:") != null);

    const warn_json = agent_cli.execute(std.testing.allocator, .{ .command = .goto, .url = url1, .load_mode = "verify", .timezone = "Asia/Tokyo", .fingerprint_seed = 77, .input_mode = "human", .no_snap = true, .json = true }, sdir);
    defer warn_json.deinit(std.testing.allocator);
    const wjp = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, warn_json.stdout, .{});
    defer wjp.deinit();
    try std.testing.expectEqual(@as(usize, 4), wjp.value.object.get("warnings").?.array.items.len);

    const st_live = agent_cli.execute(std.testing.allocator, .{ .command = .status, .json = true }, sdir);
    defer st_live.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, st_live.stdout, "\"alive\":true") != null);

    const st_all = agent_cli.execute(std.testing.allocator, .{ .command = .status, .all = true, .json = true }, sdir);
    defer st_all.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, st_all.stdout, "\"sessions\":[") != null);

    const state_path = try lp_testing.tmpPath(&tmp, "cli-state.json");
    const state_path_z = try std.testing.allocator.dupeSentinel(u8, state_path, 0);
    defer std.testing.allocator.free(state_path_z);
    const close_out = agent_cli.execute(std.testing.allocator, .{ .command = .close, .state_file = state_path_z }, sdir);
    defer close_out.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 0), close_out.exit_code);
    try std.testing.expect(agent_exec.fileExists(state_path));

    const st_after = agent_cli.execute(std.testing.allocator, .{ .command = .status }, sdir);
    defer st_after.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.indexOf(u8, st_after.stdout, "not running") != null);
}

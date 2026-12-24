const std = @import("std");
const lp = @import("lightpanda");
const agent_script = @import("agent_script.zig");
const context_pool = @import("context_pool.zig");
const lp_testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;

test "agent_script: parseRunScriptParams validates size/encoding limits and clamps timeouts" {
    var arena_inst = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const req1 = try agent_script.parseRunScriptParams(arena, "{\"context_id\":\"ctx-1\",\"script\":\"return await page.url();\"}");
    try testing.expectEqualStrings("ctx-1", req1.context_id);
    try testing.expectEqual(@as(u32, 30_000), req1.timeout_ms);
    try testing.expect(!req1.timeout_clamped);
    try testing.expect(!req1.include_trace);
    try testing.expect(req1.include_snapshot);

    const req2 = try agent_script.parseRunScriptParams(arena, "{\"context_id\":\"ctx-1\",\"script\":\"return 1;\",\"timeout_ms\":999999,\"include_trace\":true,\"include_snapshot\":false}");
    try testing.expectEqual(@as(u32, 600_000), req2.timeout_ms);
    try testing.expect(req2.timeout_clamped);
    try testing.expect(req2.include_trace);
    try testing.expect(!req2.include_snapshot);

    const req3 = try agent_script.parseRunScriptParams(arena, "{\"script\":\"return 1;\",\"timeout_ms\":10}");
    try testing.expectEqual(agent_script.MIN_TIMEOUT_MS, req3.timeout_ms);
    try testing.expect(req3.timeout_clamped);

    try testing.expectError(error.EmptyScript, agent_script.validateScriptRequest(.{ .script = "  \n\t " }));
    try testing.expectError(error.InvalidScriptEncoding, agent_script.validateScriptRequest(.{ .script = "return 1;\x00" }));

    try testing.expectEqual(@as(usize, 1024 * 1024), agent_script.MAX_SCRIPT_BYTES);
    try testing.expect(std.mem.find(u8, agent_script.validationErrorMessage(error.ScriptTooLarge), "1 MiB") != null);
    const oversized = try testing.allocator.alloc(u8, agent_script.MAX_SCRIPT_BYTES + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, 'a');
    try testing.expectError(error.ScriptTooLarge, agent_script.validateScriptRequest(.{ .script = oversized }));

    const exact_max = try agent_script.validateScriptRequest(.{ .script = oversized[0..agent_script.MAX_SCRIPT_BYTES] });
    try testing.expectEqual(agent_script.MAX_SCRIPT_BYTES, exact_max.script.len);
}

test "agent_script: buildWrappedScript exposes all page.* APIs and handles trailing comments" {
    const alloc = testing.allocator;
    const user_code =
        \\await page.goto("https://app.example/admin");
        \\const snap = await page.snapshot({ interactiveOnly: true });
        \\const reqs = await page.networkLog();
        \\return { url: await page.url(), count: reqs.length, snap }; // trailing comment without newline
    ;

    const wrapped = try agent_script.buildWrappedScript(alloc, user_code, .{});
    defer alloc.free(wrapped);

    const required_apis = [_][]const u8{
        "goto:",
        "url:",
        "title:",
        "snapshot:",
        "click:",
        "fill:",
        "press:",
        "hover:",
        "select:",
        "waitFor:",
        "evaluate:",
        "networkLog:",
        "cookies:",
        "storage:",
        "sinkHits:",
        "csp:",
        "class ZenithActionError",
        "__zenith_outcome: true",
    };
    for (required_apis) |api| {
        try testing.expect(std.mem.find(u8, wrapped, api) != null);
    }

    try testing.expect(std.mem.find(u8, wrapped, "// trailing comment without newline\n    };") != null);
    try testing.expect(std.mem.find(u8, wrapped, "catch (__err) {") != null);
    try testing.expect(std.mem.find(u8, wrapped, "catch (__err) {{") == null);
    try testing.expect(std.mem.find(u8, wrapped, "})()\n") != null);
    try testing.expect(std.mem.find(u8, wrapped, "}})()") == null);
}

test "agent_script: dispatchHostCall validates targets, bounds, and propagates error_kind" {
    const alloc = testing.allocator;

    const MockState = struct {
        calls: usize = 0,
        last_op: ?agent_script.HostOp = null,

        fn handle(ctx: *anyopaque, _: Allocator, op: agent_script.HostOp, _: []const u8) agent_script.HostResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last_op = op;
            return switch (op) {
                .network_log => agent_script.HostResponse.success("[{\"method\":\"GET\",\"url\":\"https://app.example/api/me\",\"status\":200}]"),
                .click => agent_script.HostResponse.failure(.transient, "element_not_found_yet", "waiting for button"),
                else => agent_script.HostResponse.success("{\"ok\":true}"),
            };
        }
    };

    var state: MockState = .{};
    const backend: agent_script.HostBackend = .{ .ctx = &state, .invokeFn = MockState.handle };

    const bad_resp = try agent_script.dispatchHostCall(alloc, backend, "click", "{\"target\":\"loc=unstable\"}");
    defer alloc.free(bad_resp);
    try testing.expectEqual(@as(usize, 0), state.calls);
    const bad_parsed = try std.json.parseFromSlice(std.json.Value, alloc, bad_resp, .{});
    defer bad_parsed.deinit();
    try testing.expect(!bad_parsed.value.object.get("ok").?.bool);
    try testing.expectEqualStrings("permanent", bad_parsed.value.object.get("error_kind").?.string);
    try testing.expectEqualStrings("invalid_selector", bad_parsed.value.object.get("error_code").?.string);

    const wait_ok = try agent_script.dispatchHostCall(alloc, backend, "waitFor", "{\"ms\":120000}");
    defer alloc.free(wait_ok);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.find(u8, wait_ok, "\"ok\":true") != null);

    const wait_resp = try agent_script.dispatchHostCall(alloc, backend, "waitFor", "{\"ms\":120001}");
    defer alloc.free(wait_resp);
    try testing.expectEqual(@as(usize, 1), state.calls);
    try testing.expect(std.mem.find(u8, wait_resp, "\"error_kind\":\"permanent\"") != null);
    try testing.expect(std.mem.find(u8, wait_resp, "120000ms") != null);

    const click_resp = try agent_script.dispatchHostCall(alloc, backend, "click", "{\"target\":\"loc=role:button[name=\\\"Submit\\\"]\"}");
    defer alloc.free(click_resp);
    try testing.expectEqual(@as(usize, 2), state.calls);
    try testing.expectEqual(agent_script.HostOp.click, state.last_op.?);
    try testing.expect(std.mem.find(u8, click_resp, "\"error_kind\":\"transient\"") != null);

    const net_resp = try agent_script.dispatchHostCall(alloc, backend, "networkLog", "{}");
    defer alloc.free(net_resp);
    try testing.expectEqual(@as(usize, 3), state.calls);
    try testing.expectEqual(agent_script.HostOp.network_log, state.last_op.?);
    try testing.expect(std.mem.find(u8, net_resp, "\"ok\":true") != null);
    try testing.expect(std.mem.find(u8, net_resp, "https://app.example/api/me") != null);
}

test "agent_script: ScriptExecOutcome JSON serialization and parseWrappedEnvelope zero leaks" {
    const alloc = testing.allocator;

    const env_ok_json =
        \\{"__zenith_outcome":true,"ok":true,"result":{"token":"jwt-xyz","role":"admin"},"logs":["step 1","step 2"],"error_kind":"","error_message":""}
    ;
    var env_ok = try agent_script.parseWrappedEnvelope(alloc, env_ok_json);
    defer env_ok.deinit(alloc);
    try testing.expect(env_ok.ok);
    try testing.expectEqual(@as(?agent_script.ErrorKind, null), env_ok.error_kind);
    try testing.expectEqual(@as(usize, 2), env_ok.logs.len);

    const req_hdrs = [_]agent_script.KeyValue{.{ .key = "Authorization", .value = "Bearer jwt-xyz" }};
    const resp_hdrs = [_]agent_script.KeyValue{.{ .key = "Content-Type", .value = "application/json" }};
    const requests = [_]agent_script.CapturedRequest{
        .{
            .method = "GET",
            .url = "https://target.example/api/v1/admin/users",
            .status = 200,
            .content_type = "application/json",
            .resource_type = "fetch",
            .request_headers = &req_hdrs,
            .response_headers = &resp_hdrs,
            .body_snippet = "{\"users\":[{\"id\":1}]}",
        },
        .{
            .method = "GET",
            .url = "https://blocked.example/api",
            .status = 0,
            .resource_type = "fetch",
            .failed = true,
            .error_text = "net::ERR_BLOCKED_BY_CORS",
        },
    };
    const cookies = [_]agent_script.CookieRecord{.{
        .name = "sid",
        .value = "secret-session",
        .domain = "target.example",
        .path = "/",
        .secure = true,
        .http_only = true,
    }};
    const local_kv = [_]agent_script.KeyValue{.{ .key = "auth_token", .value = "jwt-xyz" }};
    const session_kv = [_]agent_script.KeyValue{.{ .key = "csrf", .value = "tok-123" }};
    const sinks = [_]agent_script.SinkHit{.{
        .sink = "Element.innerHTML",
        .snippet = "<img src=x onerror=alert(1)>",
        .stack = "at renderBanner (app.js:42:9)",
        .frame_id = "f1",
    }};
    const csp_hdrs = [_][]const u8{"default-src 'self'; script-src 'self' 'nonce-abc'"};
    const csp_viols = [_]agent_script.CspViolation{.{
        .directive = "script-src",
        .blocked_uri = "inline",
        .sample = "alert(1)",
        .policy = "script-src 'self' 'nonce-abc'",
    }};
    const console_recs = [_]agent_script.PageConsoleRecord{.{
        .level = "error",
        .source = "exception",
        .text = "Uncaught Error: boom",
        .url = "https://target.example/app.js",
        .line = 12,
        .timestamp = 1700000000,
    }};
    const mut_recs = [_]agent_script.MutatingBlockedRecord{.{
        .method = "POST",
        .url = "https://target.example/api/delete",
        .content_type = "application/json",
        .body_snippet = "{\"id\":1}",
        .source = "fetch",
    }};
    const warns = [_][]const u8{"session warning"};

    var outcome = agent_script.ScriptExecOutcome{
        .ok = env_ok.ok,
        .result_json = env_ok.result_json,
        .logs = env_ok.logs,
        .page_console = &console_recs,
        .mutating_blocked = &mut_recs,
        .warnings = &warns,
        .snapshot = "root \"Admin\"\n  button \"Export\" [@1] [loc=id:export-btn]\n",
        .captured_requests = &requests,
        .cookies = &cookies,
        .storage = .{
            .local_storage = &local_kv,
            .session_storage = &session_kv,
        },
        .sink_hits = &sinks,
        .csp_headers = &csp_hdrs,
        .csp_violations = &csp_viols,
        .error_kind = env_ok.error_kind,
        .error_message = env_ok.error_message,
    };

    const compact_json = try outcome.toJsonAlloc(alloc);
    defer alloc.free(compact_json);
    const compact_parsed = try std.json.parseFromSlice(std.json.Value, alloc, compact_json, .{});
    defer compact_parsed.deinit();
    const cobj = compact_parsed.value.object;
    try testing.expect(cobj.get("ok").?.bool);
    try testing.expect(cobj.get("snapshot") != null);
    try testing.expectEqual(@as(usize, 1), cobj.get("page_console").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), cobj.get("mutating_blocked").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), cobj.get("warnings").?.array.items.len);
    for ([_][]const u8{ "captured_requests", "cookies", "storage", "ws_frames", "sink_hits", "csp_headers", "csp_violations" }) |omitted| {
        try testing.expect(cobj.get(omitted) == null);
    }

    outcome.include_snapshot = false;
    const nosnap_json = try outcome.toJsonAlloc(alloc);
    defer alloc.free(nosnap_json);
    const nosnap_parsed = try std.json.parseFromSlice(std.json.Value, alloc, nosnap_json, .{});
    defer nosnap_parsed.deinit();
    try testing.expect(nosnap_parsed.value.object.get("snapshot") == null);

    outcome.include_snapshot = true;
    outcome.include_trace = true;
    const json_out = try outcome.toJsonAlloc(alloc);
    defer alloc.free(json_out);

    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_out, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    try testing.expect(obj.get("ok").?.bool);
    try testing.expectEqualStrings("jwt-xyz", obj.get("result").?.object.get("token").?.string);
    try testing.expectEqual(@as(usize, 2), obj.get("logs").?.array.items.len);
    const cap_arr = obj.get("captured_requests").?.array.items;
    try testing.expectEqual(@as(usize, 2), cap_arr.len);
    try testing.expect(cap_arr[0].object.get("failed") == null);
    try testing.expect(cap_arr[0].object.get("error_text") == null);
    try testing.expectEqual(true, cap_arr[1].object.get("failed").?.bool);
    try testing.expectEqualStrings("net::ERR_BLOCKED_BY_CORS", cap_arr[1].object.get("error_text").?.string);
    try testing.expectEqual(@as(usize, 1), obj.get("cookies").?.array.items.len);
    try testing.expectEqualStrings("jwt-xyz", obj.get("storage").?.object.get("local_storage").?.object.get("auth_token").?.string);
    try testing.expectEqualStrings("Element.innerHTML", obj.get("sink_hits").?.array.items[0].object.get("sink").?.string);
    try testing.expectEqual(@as(usize, 1), obj.get("csp_headers").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), obj.get("csp_violations").?.array.items.len);
    try testing.expectEqualStrings("", obj.get("error_kind").?.string);
    try testing.expectEqualStrings("", obj.get("error").?.string);

    var env_timeout = try agent_script.parseWrappedEnvelope(alloc, "{\"__zenith_outcome\":true,\"ok\":false,\"result\":null,\"logs\":[],\"error_kind\":\"\",\"error_message\":\"waitFor timed out after 5000ms\"}");
    defer env_timeout.deinit(alloc);
    try testing.expect(!env_timeout.ok);
    try testing.expectEqual(agent_script.ErrorKind.transient, env_timeout.error_kind.?);

    var env_perm = try agent_script.parseWrappedEnvelope(alloc, "{\"__zenith_outcome\":true,\"ok\":false,\"result\":null,\"logs\":[],\"error_kind\":\"permanent\",\"error_message\":\"stale_ref: @9\"}");
    defer env_perm.deinit(alloc);
    try testing.expect(!env_perm.ok);
    try testing.expectEqual(agent_script.ErrorKind.permanent, env_perm.error_kind.?);
}

test "agent_script: wsLog host op and ScriptExecOutcome ws_frames serialization" {
    try testing.expectEqual(agent_script.HostOp.ws_log, agent_script.HostOp.fromName("wsLog").?);
    try testing.expectEqual(agent_script.HostOp.ws_log, agent_script.HostOp.fromName("ws_log").?);
    try testing.expect(agent_script.HostOp.ws_log.isReadOnlySecurityApi());

    const wrapped = try agent_script.buildWrappedScript(testing.allocator, "return await page.wsLog();", .{});
    defer testing.allocator.free(wrapped);
    try testing.expect(std.mem.indexOf(u8, wrapped, "wsLog: () => __invoke(\"ws_log\"") != null);

    const frames = [_]agent_script.WsFrame{.{
        .url = "ws://app.test/ws",
        .direction = "send",
        .frame_type = "text",
        .data = "hello",
        .truncated = false,
    }};
    const outcome = agent_script.ScriptExecOutcome{
        .ok = true,
        .include_trace = true,
        .ws_frames = &frames,
    };
    const json_out = try outcome.toJsonAlloc(testing.allocator);
    defer testing.allocator.free(json_out);

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json_out, .{});
    defer parsed.deinit();
    const arr = parsed.value.object.get("ws_frames").?.array.items;
    try testing.expectEqual(@as(usize, 1), arr.len);
    try testing.expectEqualStrings("ws://app.test/ws", arr[0].object.get("url").?.string);
    try testing.expectEqualStrings("send", arr[0].object.get("direction").?.string);
    try testing.expectEqualStrings("text", arr[0].object.get("type").?.string);
    try testing.expectEqualStrings("hello", arr[0].object.get("data").?.string);
    try testing.expectEqual(false, arr[0].object.get("truncated").?.bool);
}

test "agent_script: general-purpose browser ops, --download-dir, and dialogs/downloads outcome JSON" {
    const ops = [_][]const u8{
        "newPage",
        "pages",
        "switchPage",
        "closePage",
        "onDialog",
        "dialogs",
        "back",
        "forward",
        "reload",
        "screenshot",
        "markdown",
        "snapshotDiff",
        "consoleLogs",
        "mutatingBlocked",
        "clearNetworkLog",
        "scroll",
        "scrollIntoView",
        "check",
        "uncheck",
        "setChecked",
        "type",
        "dblclick",
        "rightClick",
        "drag",
        "waitForFunction",
        "waitForURL",
        "waitForResponse",
        "waitForNetworkIdle",
        "setFiles",
        "downloads",
        "setCookie",
        "deleteCookies",
        "setStorage",
        "removeStorage",
        "clearStorage",
        "saveState",
        "loadState",
        "setReadOnly",
    };
    for (ops) |name| {
        try testing.expect(agent_script.HostOp.fromName(name) != null);
    }

    const wrapped = try agent_script.buildWrappedScript(testing.allocator, "return await page.pages();", .{});
    defer testing.allocator.free(wrapped);
    const wrapped_methods = [_][]const u8{
        "newPage:",
        "pages:",
        "switchPage:",
        "closePage:",
        "onDialog:",
        "dialogs:",
        "back:",
        "forward:",
        "reload:",
        "screenshot:",
        "markdown:",
        "snapshotDiff:",
        "consoleLogs:",
        "mutatingBlocked:",
        "clearNetworkLog:",
        "scroll:",
        "scrollIntoView:",
        "check:",
        "uncheck:",
        "setChecked:",
        "type:",
        "dblclick:",
        "rightClick:",
        "drag:",
        "waitForFunction:",
        "waitForURL:",
        "waitForResponse:",
        "waitForNetworkIdle:",
        "setFiles:",
        "downloads:",
        "setCookie:",
        "deleteCookies:",
        "setStorage:",
        "removeStorage:",
        "clearStorage:",
        "saveState:",
        "loadState:",
        "setReadOnly:",
    };
    for (wrapped_methods) |m| {
        try testing.expect(std.mem.find(u8, wrapped, m) != null);
    }

    const dialogs = [_]agent_script.DialogRecord{.{
        .dialog_type = "prompt",
        .message = "Enter name",
        .url = "https://app.test/",
        .accepted = true,
        .prompt_text = "alice",
    }};
    const downloads = [_]agent_script.DownloadRecord{.{
        .guid = "dl-1",
        .url = "https://app.test/report.csv",
        .filename = "report.csv",
        .path = "/tmp/zenith-dl/report.csv",
        .received_bytes = 28,
        .total_bytes = 28,
        .state = "completed",
    }};
    const outcome = agent_script.ScriptExecOutcome{
        .ok = true,
        .dialogs = &dialogs,
        .downloads = &downloads,
    };
    const json_out = try outcome.toJsonAlloc(testing.allocator);
    defer testing.allocator.free(json_out);

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json_out, .{});
    defer parsed.deinit();
    const d_arr = parsed.value.object.get("dialogs").?.array.items;
    try testing.expectEqual(@as(usize, 1), d_arr.len);
    try testing.expectEqualStrings("prompt", d_arr[0].object.get("type").?.string);
    try testing.expectEqualStrings("alice", d_arr[0].object.get("prompt_text").?.string);
    try testing.expect(d_arr[0].object.get("accepted").?.bool);

    const dl_arr = parsed.value.object.get("downloads").?.array.items;
    try testing.expectEqual(@as(usize, 1), dl_arr.len);
    try testing.expectEqualStrings("dl-1", dl_arr[0].object.get("guid").?.string);
    try testing.expectEqualStrings("report.csv", dl_arr[0].object.get("filename").?.string);
    try testing.expectEqualStrings("completed", dl_arr[0].object.get("state").?.string);
    try testing.expectEqual(@as(i64, 28), dl_arr[0].object.get("received_bytes").?.integer);
}

const OpsTestFixture = struct {
    var reload_hits: std.atomic.Value(u32) = .init(0);
    var post_hits: std.atomic.Value(u32) = .init(0);

    fn reset() void {
        reload_hits.store(0, .release);
        post_hits.store(0, .release);
    }

    fn handle(req: *std.http.Server.Request) !void {
        const target = req.head.target;
        if (std.mem.eql(u8, target, "/nav1")) {
            return req.respond(
                "<!doctype html><html><head><title>Nav One</title></head><body><h1>Nav 1</h1></body></html>",
                .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
            );
        }
        if (std.mem.eql(u8, target, "/page1")) {
            return req.respond(
                \\<!doctype html><html><head><title>Page One</title></head><body>
                \\<h1>Main Heading</h1>
                \\<p>Visit <a href="/page2">Page Two</a>.</p>
                \\<ul><li>Item A</li><li>Item B</li></ul>
                \\<button id="open-popup" onclick="window.open('/popup', 'pop1')">Open Popup</button>
                \\<input id="text-in" type="text" value="abc">
                \\<input id="file-in" type="file" multiple>
                \\<iframe src="/child-upload"></iframe>
                \\<script>
                \\  window.__events = [];
                \\  const fi = document.getElementById('file-in');
                \\  fi.addEventListener('input', () => window.__events.push('input'));
                \\  fi.addEventListener('change', () => window.__events.push('change:' + Array.from(fi.files).map(f => f.name + ':' + f.size).join(',')));
                \\</script>
                \\</body></html>
            , .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
        }
        if (std.mem.eql(u8, target, "/page2")) {
            const count = reload_hits.fetchAdd(1, .acq_rel) + 1;
            var buf: [512]u8 = undefined;
            const body = try std.fmt.bufPrint(
                &buf,
                "<!doctype html><html><head><title>Page Two #{d}</title></head><body><div id=\"hits\">{d}</div></body></html>",
                .{ count, count },
            );
            return req.respond(body, .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
        }
        if (std.mem.eql(u8, target, "/popup")) {
            return req.respond(
                \\<!doctype html><html><head><title>Popup Window</title></head><body>
                \\<h2 id="pop-title">Inside Popup</h2>
                \\<button id="pop-btn" onclick="document.getElementById('pop-title').textContent='Clicked Popup'">Click Me</button>
                \\</body></html>
            , .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
        }
        if (std.mem.eql(u8, target, "/child-upload")) {
            return req.respond(
                \\<!doctype html><html><head><title>Child Upload</title></head><body>
                \\<input id="iframe-file" type="file">
                \\<script>
                \\  window.__iframeEvents = [];
                \\  const f = document.getElementById('iframe-file');
                \\  f.addEventListener('change', () => window.__iframeEvents.push(f.files[0].name));
                \\</script>
                \\</body></html>
            , .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
        }
        if (std.mem.eql(u8, target, "/download-page")) {
            return req.respond(
                \\<!doctype html><html><head><title>Download Page</title></head><body>
                \\<a id="dl-link" href="/files/report.csv" download="report.csv">Download</a>
                \\</body></html>
            , .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
        }
        if (std.mem.eql(u8, target, "/files/report.csv")) {
            return req.respond("col1,col2\nhello,world\n42,1337\n", .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/csv" },
                    .{ .name = "Content-Disposition", .value = "attachment; filename=\"report.csv\"" },
                },
            });
        }
        if (std.mem.eql(u8, target, "/api/write")) {
            if (req.head.method == .POST) {
                _ = post_hits.fetchAdd(1, .acq_rel);
                return req.respond("{\"written\":true}", .{
                    .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
                });
            }
            return req.respond("{\"written\":false}", .{
                .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
            });
        }
        if (std.mem.eql(u8, target, "/api/slow")) {
            lp.io.sleep(.fromMilliseconds(80), .awake) catch {};
            return req.respond("{\"ready\":true,\"item\":7}", .{
                .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
            });
        }
        if (std.mem.eql(u8, target, "/ux-wait")) {
            return req.respond(
                \\<!doctype html><html><head><title>UX Wait</title></head><body>
                \\<div id="hidden-box" style="display:none">Hidden Initially</div>
                \\<div id="ephemeral">LoadingSpinner</div>
                \\<button id="kick" onclick="setTimeout(() => {
                \\  const b = document.createElement('button'); b.textContent = 'AsyncGo'; b.onclick = () => { window.__clicked = true; history.pushState({}, '', '/dashboard/42?ok=1'); };
                \\  const a = document.createElement('a'); a.href = '/docs/guide'; a.textContent = 'Read Guide';
                \\  const p = document.createElement('p'); p.textContent = 'Loaded Banner';
                \\  const lbl = document.createElement('label'); lbl.htmlFor = 'code-in'; lbl.textContent = 'Invite Code';
                \\  const inp = document.createElement('input'); inp.id = 'code-in'; inp.placeholder = 'Enter code';
                \\  document.body.append(b, a, p, lbl, inp);
                \\  document.getElementById('hidden-box').style.display = 'block';
                \\  window.__readyVal = 42;
                \\}, 60)">Kick</button>
                \\<button id="vanish" onclick="setTimeout(() => {
                \\  const e = document.getElementById('ephemeral'); e.style.display = 'none';
                \\  setTimeout(() => e.remove(), 60);
                \\}, 50)">Vanish</button>
                \\<button id="fetch-slow" onclick="setTimeout(() => fetch('/api/slow').then(r => r.json()).then(d => { window.__slow = d; }), 40)">FetchSlow</button>
                \\</body></html>
            , .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
        }
        if (std.mem.eql(u8, target, "/ux-sdk")) {
            return req.respond(
                \\<!doctype html><html><head><title>UX SDK</title></head><body style="margin:0;height:2600px">
                \\<section id="sec-a"><button id="dbl">Dbl</button><button id="rclk">RClk</button></section>
                \\<section id="sec-b"><input id="chk" type="checkbox"><input id="ty" value="a"><div id="src">S</div><div id="dst">D</div></section>
                \\<button id="spawn-btn" onclick="setTimeout(() => { const b = document.createElement('button'); b.textContent = 'DelayedBtn'; b.onclick = () => window.__ev.push('delayed'); document.body.appendChild(b); }, 70)">Spawn</button>
                \\<div style="height:1600px"></div><button id="far">Far</button>
                \\<script>
                \\window.__ev = [];
                \\document.getElementById('dbl').addEventListener('dblclick', () => window.__ev.push('dbl'));
                \\document.getElementById('rclk').addEventListener('contextmenu', e => { e.preventDefault(); window.__ev.push('rclk'); });
                \\document.getElementById('dst').addEventListener('mouseup', () => window.__ev.push('drag'));
                \\console.log('page-hello'); console.error('page-err');
                \\</script></body></html>
            , .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} });
        }
        return req.respond("not found", .{ .status = .not_found });
    }
};

const RunningOpsServer = struct {
    server: TestHTTPServer,
    thread: std.Thread,
    port: u16,

    fn start(allocator: Allocator) !*RunningOpsServer {
        const self = try allocator.create(RunningOpsServer);
        errdefer allocator.destroy(self);
        self.server = TestHTTPServer.init(OpsTestFixture.handle, 0);
        var wg: lp.WaitGroup = .{};
        wg.start();
        self.thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &self.server, &wg });
        wg.wait();
        self.port = self.server.listener.?.socket.address.getPort();
        return self;
    }

    fn stopAndDestroy(self: *RunningOpsServer, allocator: Allocator) void {
        self.server.stop();
        self.thread.join();
        self.server.deinit();
        allocator.destroy(self);
    }
};

fn createTestContext(pool: *context_pool.ContextPool, params_json: []const u8) ![]u8 {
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

fn runScriptJsonOpts(
    pool: *context_pool.ContextPool,
    ctx_id: []const u8,
    script: []const u8,
    include_trace: ?bool,
    include_snapshot: ?bool,
) !std.json.Parsed(std.json.Value) {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    try jws.objectField("context_id");
    try jws.write(ctx_id);
    try jws.objectField("script");
    try jws.write(script);
    try jws.objectField("timeout_ms");
    try jws.write(@as(u32, 15_000));
    if (include_trace) |it| {
        try jws.objectField("include_trace");
        try jws.write(it);
    }
    if (include_snapshot) |is| {
        try jws.objectField("include_snapshot");
        try jws.write(is);
    }
    try jws.endObject();

    const res = pool.dispatch(ctx_id, .run_script, aw.written());
    defer res.deinit(pool.allocator);
    const bytes = switch (res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    return try std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
}

fn runScriptJson(pool: *context_pool.ContextPool, ctx_id: []const u8, script: []const u8) !std.json.Parsed(std.json.Value) {
    return runScriptJsonOpts(pool, ctx_id, script, null, null);
}

test "zenith.rpc_browser_ops: group 1 multi-page popup switching, active routing, close, and auto-fallback" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/page1");
        \\await page.click("#open-popup");
        \\const beforePages = await page.pages();
        \\const popup = beforePages.find(p => p.is_popup);
        \\const switched = await page.switchPage(popup.id);
        \\const popTitle = await page.title();
        \\const popSnap = await page.snapshot();
        \\await page.click("#pop-btn");
        \\const popText = await page.evaluate(() => document.getElementById('pop-title').textContent);
        \\const closed = await page.closePage();
        \\const afterPages = await page.pages();
        \\const rootTitle = await page.title();
        \\let rootCloseErr = "";
        \\try {{ await page.closePage(afterPages[0].id); }} catch (e) {{ rootCloseErr = e.code || e.message; }}
        \\await page.click("#open-popup");
        \\const p2 = (await page.pages()).find(p => p.is_popup);
        \\await page.switchPage(p2.id);
        \\await page.evaluate(() => window.close());
        \\const fallbackTitle = await page.title();
        \\return {{
        \\  beforeCount: beforePages.length,
        \\  switchedUrl: switched.url,
        \\  popTitle,
        \\  snapHasPopup: popSnap.content.includes("Inside Popup"),
        \\  popText,
        \\  closedOk: closed.ok,
        \\  afterCount: afterPages.length,
        \\  rootTitle,
        \\  rootCloseErr,
        \\  fallbackTitle
        \\}};
    , .{srv.port});
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expectEqual(@as(i64, 2), r.get("beforeCount").?.integer);
    try testing.expect(std.mem.endsWith(u8, r.get("switchedUrl").?.string, "/popup"));
    try testing.expectEqualStrings("Popup Window", r.get("popTitle").?.string);
    try testing.expect(r.get("snapHasPopup").?.bool);
    try testing.expectEqualStrings("Clicked Popup", r.get("popText").?.string);
    try testing.expect(r.get("closedOk").?.bool);
    try testing.expectEqual(@as(i64, 1), r.get("afterCount").?.integer);
    try testing.expectEqualStrings("Page One", r.get("rootTitle").?.string);
    try testing.expectEqualStrings("cannot_close_root", r.get("rootCloseErr").?.string);
    try testing.expectEqualStrings("Page One", r.get("fallbackTitle").?.string);
}

test "zenith.rpc_browser_ops: group 2 dialogs defaults, onDialog persistent/once, and ScriptExecOutcome.dialogs" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/page1");
        \\const defRes = await page.evaluate(() => {{
        \\  alert("hello alert");
        \\  const c = confirm("sure?");
        \\  const p = prompt("name?", "fallback");
        \\  return {{ c, p }};
        \\}});
        \\await page.onDialog({{ accept: true, promptText: "alice", once: true }});
        \\const oncePrompt = await page.evaluate(() => prompt("who?"));
        \\const afterOnce = await page.evaluate(() => confirm("back to default?"));
        \\await page.onDialog({{ accept: true, promptText: "bob" }});
        \\const permRes = await page.evaluate(() => ({{
        \\  c: confirm("ok?"),
        \\  p: prompt("who2?"),
        \\}}));
        \\const log = await page.dialogs();
        \\return {{ defRes, oncePrompt, afterOnce, permRes, count: log.length }};
    , .{srv.port});
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expectEqual(false, r.get("defRes").?.object.get("c").?.bool);
    try testing.expect(r.get("defRes").?.object.get("p").? == .null);
    try testing.expectEqualStrings("alice", r.get("oncePrompt").?.string);
    try testing.expectEqual(false, r.get("afterOnce").?.bool);
    try testing.expectEqual(true, r.get("permRes").?.object.get("c").?.bool);
    try testing.expectEqualStrings("bob", r.get("permRes").?.object.get("p").?.string);
    try testing.expectEqual(@as(i64, 7), r.get("count").?.integer);

    const outcome_dialogs = obj.get("dialogs").?.array.items;
    try testing.expectEqual(@as(usize, 7), outcome_dialogs.len);
    try testing.expectEqualStrings("alert", outcome_dialogs[0].object.get("type").?.string);
    try testing.expectEqual(true, outcome_dialogs[0].object.get("accepted").?.bool);
    try testing.expectEqualStrings("confirm", outcome_dialogs[1].object.get("type").?.string);
    try testing.expectEqual(false, outcome_dialogs[1].object.get("accepted").?.bool);
    try testing.expectEqualStrings("prompt", outcome_dialogs[3].object.get("type").?.string);
    try testing.expectEqual(true, outcome_dialogs[3].object.get("accepted").?.bool);
    try testing.expectEqualStrings("alice", outcome_dialogs[3].object.get("prompt_text").?.string);
}

test "zenith.rpc_browser_ops: group 3 navigation back, forward, reload, and same-document history" {
    OpsTestFixture.reset();
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/nav1");
        \\const noBack = await page.back();
        \\await page.goto("http://127.0.0.1:{d}/page2");
        \\const firstHits = await page.evaluate(() => document.getElementById('hits').textContent);
        \\const reloaded = await page.reload();
        \\const secondHits = await page.evaluate(() => document.getElementById('hits').textContent);
        \\const backed = await page.back();
        \\const fwd = await page.forward();
        \\await page.evaluate(() => history.pushState({{ step: 1 }}, "", "#spa-step"));
        \\const spaUrl = await page.url();
        \\const spaBack = await page.back();
        \\return {{
        \\  noBackMoved: noBack.moved,
        \\  firstHits,
        \\  reloadedOk: reloaded.ok,
        \\  secondHits,
        \\  backedUrl: backed.url,
        \\  backedMoved: backed.moved,
        \\  fwdUrl: fwd.url,
        \\  spaUrl,
        \\  spaBackUrl: spaBack.url
        \\}};
    , .{ srv.port, srv.port });
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expectEqual(false, r.get("noBackMoved").?.bool);
    try testing.expectEqualStrings("1", r.get("firstHits").?.string);
    try testing.expectEqual(true, r.get("reloadedOk").?.bool);
    try testing.expectEqualStrings("2", r.get("secondHits").?.string);
    try testing.expectEqual(true, r.get("backedMoved").?.bool);
    try testing.expect(std.mem.endsWith(u8, r.get("backedUrl").?.string, "/nav1"));
    try testing.expect(std.mem.endsWith(u8, r.get("fwdUrl").?.string, "/page2"));
    try testing.expect(std.mem.endsWith(u8, r.get("spaUrl").?.string, "/page2#spa-step"));
    try testing.expect(std.mem.endsWith(u8, r.get("spaBackUrl").?.string, "/page2"));
}

test "zenith.rpc_browser_ops: groups 4 & 5 screenshot PNG (base64 + file) and markdown export" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png_path = try lp_testing.tmpPath(&tmp, "shots/page1.png");

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/page1");
        \\const shotMem = await page.screenshot();
        \\const shotFile = await page.screenshot({{ path: {f}, fullPage: true, mode: "reader" }});
        \\const shotBoth = await page.screenshot({{ path: {f}, base64: true }});
        \\const md = await page.markdown();
        \\const mdShort = await page.markdown({{ maxBytes: 24 }});
        \\return {{
        \\  memLen: shotMem.byte_length,
        \\  memB64Prefix: shotMem.base64.slice(0, 12),
        \\  fileLen: shotFile.byte_length,
        \\  filePath: shotFile.path,
        \\  fileHasB64: shotFile.base64 !== undefined,
        \\  bothHasB64: typeof shotBoth.base64 === "string" && shotBoth.base64.startsWith("iVBORw0KGgo"),
        \\  md,
        \\  mdShortLen: mdShort.length
        \\}};
    , .{ srv.port, std.json.fmt(png_path, .{}), std.json.fmt(png_path, .{}) });
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expect(r.get("memLen").?.integer > 64);
    try testing.expect(std.mem.startsWith(u8, r.get("memB64Prefix").?.string, "iVBORw0KGgo"));
    try testing.expect(r.get("fileLen").?.integer > 64);
    try testing.expectEqual(false, r.get("fileHasB64").?.bool);
    try testing.expectEqual(true, r.get("bothHasB64").?.bool);

    const file_bytes = try std.Io.Dir.cwd().readFileAlloc(lp.io, png_path, testing.allocator, .limited(4 * 1024 * 1024));
    defer testing.allocator.free(file_bytes);
    try testing.expect(file_bytes.len >= 8);
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", file_bytes[0..8]);

    const md = r.get("md").?.string;
    try testing.expect(std.mem.find(u8, md, "# Main Heading") != null);
    try testing.expect(std.mem.find(u8, md, "[Page Two]") != null);
    try testing.expect(std.mem.find(u8, md, "- Item A") != null);
    try testing.expect(r.get("mdShortLen").?.integer < @as(i64, @intCast(md.len)));
}

test "zenith.rpc_browser_ops: group 6 file upload setFiles across main frame and iframe" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file_a = try lp_testing.writeTmpFile(&tmp, "alpha.txt", "hello-alpha");
    const file_b = try lp_testing.writeTmpFile(&tmp, "beta.csv", "k,v\n1,2\n");

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/page1");
        \\const r1 = await page.setFiles("#file-in", [{f}, {f}]);
        \\const mainEvents = await page.evaluate(() => window.__events);
        \\const content = await page.evaluate(async () => await document.getElementById('file-in').files[0].text());
        \\const r2 = await page.setFiles("#iframe-file", {f});
        \\const iframeEvents = await page.evaluate(() => document.querySelector('iframe').contentWindow.__iframeEvents);
        \\let nonFileErr = "";
        \\try {{ await page.setFiles("#text-in", {f}); }} catch (e) {{ nonFileErr = e.code; }}
        \\return {{ r1Count: r1.count, mainEvents, content, r2Count: r2.count, iframeEvents, nonFileErr }};
    , .{
        srv.port,
        std.json.fmt(file_a, .{}),
        std.json.fmt(file_b, .{}),
        std.json.fmt(file_b, .{}),
        std.json.fmt(file_a, .{}),
    });
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expectEqual(@as(i64, 2), r.get("r1Count").?.integer);
    try testing.expectEqualStrings("hello-alpha", r.get("content").?.string);
    const evs = r.get("mainEvents").?.array.items;
    try testing.expectEqual(@as(usize, 2), evs.len);
    try testing.expectEqualStrings("input", evs[0].string);
    try testing.expectEqualStrings("change:alpha.txt:11,beta.csv:8", evs[1].string);
    try testing.expectEqual(@as(i64, 1), r.get("r2Count").?.integer);
    try testing.expectEqualStrings("beta.csv", r.get("iframeEvents").?.array.items[0].string);
    try testing.expectEqualStrings("not_file_input", r.get("nonFileErr").?.string);
}

test "zenith.rpc_browser_ops: group 7 downloads with download_dir persist to disk and default denies" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dl_dir = try tmp.dir.realPathFileAlloc(lp.io, ".", testing.allocator);
    defer testing.allocator.free(dl_dir);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();

    {
        const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
        defer testing.allocator.free(ctx_id);
        defer {
            const d = pool.disposeContext(ctx_id);
            d.deinit(pool.allocator);
        }
        const script = try std.fmt.allocPrint(testing.allocator,
            \\await page.goto("http://127.0.0.1:{d}/download-page");
            \\await page.click("#dl-link");
            \\return await page.downloads();
        , .{srv.port});
        defer testing.allocator.free(script);

        const parsed = try runScriptJson(&pool, ctx_id, script);
        defer parsed.deinit();
        try testing.expect(parsed.value.object.get("ok").?.bool);
        try testing.expectEqual(@as(usize, 0), parsed.value.object.get("downloads").?.array.items.len);
    }

    const create_params = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"allow_private_ip\":true,\"download_dir\":{f}}}",
        .{std.json.fmt(dl_dir, .{})},
    );
    defer testing.allocator.free(create_params);

    const ctx_id = try createTestContext(&pool, create_params);
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/download-page");
        \\await page.click("#dl-link");
        \\return await page.downloads();
    , .{srv.port});
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);

    const expected_csv = "col1,col2\nhello,world\n42,1337\n";
    const dls = obj.get("downloads").?.array.items;
    try testing.expectEqual(@as(usize, 1), dls.len);
    const dl = dls[0].object;
    try testing.expect(dl.get("guid").?.string.len > 0);
    try testing.expectEqualStrings("report.csv", dl.get("filename").?.string);
    try testing.expectEqualStrings("completed", dl.get("state").?.string);
    try testing.expectEqual(@as(i64, expected_csv.len), dl.get("received_bytes").?.integer);

    const saved_path = dl.get("path").?.string;
    const saved_bytes = try std.Io.Dir.cwd().readFileAlloc(lp.io, saved_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(saved_bytes);
    try testing.expectEqualStrings(expected_csv, saved_bytes);
}

test "zenith.rpc_browser_ops: group 8 cookies and storage write/remove/clear" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/page1");
        \\await page.setCookie({{ name: "sid", value: "sec-1", httpOnly: true }});
        \\await page.setCookie({{ name: "theme", value: "dark", domain: "example.com" }});
        \\const cBefore = await page.cookies();
        \\const delOne = await page.deleteCookies({{ name: "sid" }});
        \\const cMid = await page.cookies();
        \\const delAll = await page.deleteCookies();
        \\const cAfter = await page.cookies();
        \\await page.setStorage("local", "tok", "v1");
        \\await page.setStorage("local", "keep", "v2");
        \\await page.setStorage("session", "sid", "s1");
        \\const fromJs = await page.evaluate(() => ({{
        \\  tok: localStorage.getItem("tok"),
        \\  sid: sessionStorage.getItem("sid"),
        \\}}));
        \\await page.removeStorage("local", "tok");
        \\const stAfterRemove = await page.storage();
        \\await page.clearStorage("session");
        \\const stAfterClear = await page.storage();
        \\let badKindErr = "";
        \\try {{ await page.clearStorage("invalid"); }} catch (e) {{ badKindErr = e.code; }}
        \\return {{
        \\  cBeforeLen: cBefore.length,
        \\  sidHttpOnly: cBefore.find(c => c.name === "sid").http_only,
        \\  delOne: delOne.deleted,
        \\  cMidLen: cMid.length,
        \\  delAll: delAll.deleted,
        \\  cAfterLen: cAfter.length,
        \\  fromJs,
        \\  tokAfterRemove: stAfterRemove.local_storage.tok ?? null,
        \\  keepAfterRemove: stAfterRemove.local_storage.keep,
        \\  sessCountAfterClear: Object.keys(stAfterClear.session_storage).length,
        \\  badKindErr
        \\}};
    , .{srv.port});
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expectEqual(@as(i64, 2), r.get("cBeforeLen").?.integer);
    try testing.expectEqual(true, r.get("sidHttpOnly").?.bool);
    try testing.expectEqual(@as(i64, 1), r.get("delOne").?.integer);
    try testing.expectEqual(@as(i64, 1), r.get("cMidLen").?.integer);
    try testing.expectEqual(@as(i64, 1), r.get("delAll").?.integer);
    try testing.expectEqual(@as(i64, 0), r.get("cAfterLen").?.integer);
    try testing.expectEqualStrings("v1", r.get("fromJs").?.object.get("tok").?.string);
    try testing.expectEqualStrings("s1", r.get("fromJs").?.object.get("sid").?.string);
    try testing.expect(r.get("tokAfterRemove").? == .null);
    try testing.expectEqualStrings("v2", r.get("keepAfterRemove").?.string);
    try testing.expectEqual(@as(i64, 0), r.get("sessCountAfterClear").?.integer);
    try testing.expectEqualStrings("invalid_params", r.get("badKindErr").?.string);
}

test "zenith.rpc_browser_ops: group 9 page.setReadOnly toggles mutating guard live mid-script" {
    OpsTestFixture.reset();
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/page1");
        \\const s1 = await page.evaluate(async () => (await fetch("/api/write", {{ method: "POST", body: "a=1" }})).status);
        \\const ro = await page.setReadOnly(true);
        \\const s2 = await page.evaluate(async () => (await fetch("/api/write", {{ method: "POST", body: "a=2" }})).status);
        \\const rw = await page.setReadOnly(false);
        \\const s3 = await page.evaluate(async () => (await fetch("/api/write", {{ method: "POST", body: "a=3" }})).status);
        \\return {{ s1, ro, s2, rw, s3 }};
    , .{srv.port});
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expectEqual(@as(i64, 200), r.get("s1").?.integer);
    try testing.expectEqual(true, r.get("ro").?.object.get("ok").?.bool);
    try testing.expectEqual(false, r.get("ro").?.object.get("allow_mutating").?.bool);
    try testing.expectEqual(@as(i64, 204), r.get("s2").?.integer);
    try testing.expectEqual(true, r.get("rw").?.object.get("ok").?.bool);
    try testing.expectEqual(true, r.get("rw").?.object.get("allow_mutating").?.bool);
    try testing.expectEqual(@as(i64, 200), r.get("s3").?.integer);
    try testing.expectEqual(@as(u32, 2), OpsTestFixture.post_hits.load(.acquire));
}

test "zenith.rpc_browser_ops: page.saveState and page.loadState round-trip HttpOnly cookies and multi-origin storage across fresh contexts" {
    const srv_a = try RunningOpsServer.start(testing.allocator);
    defer srv_a.stopAndDestroy(testing.allocator);
    const srv_b = try RunningOpsServer.start(testing.allocator);
    defer srv_b.stopAndDestroy(testing.allocator);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const state_path = try lp_testing.tmpPath(&tmp, "browser-state.json");
    const bad_ver_path = try lp_testing.writeTmpFile(&tmp, "bad-ver.json", "{\"version\":2,\"cookies\":[],\"origins\":{}}");

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 2);
    defer pool.deinit();

    {
        const ctx1 = try createTestContext(&pool, "{\"allow_private_ip\":true}");
        defer testing.allocator.free(ctx1);
        defer {
            const d = pool.disposeContext(ctx1);
            d.deinit(pool.allocator);
        }

        const script1 = try std.fmt.allocPrint(testing.allocator,
            \\await page.goto("http://127.0.0.1:{d}/nav1");
            \\await page.setCookie({{ name: "sid", value: "http-only-val", httpOnly: true, path: "/" }});
            \\await page.setCookie({{ name: "subc", value: "sub-val", domain: ".example.com", secure: true, httpOnly: true }});
            \\await page.setStorage("local", "token_a", "jwt-a");
            \\await page.setStorage("session", "csrf_a", "cs-a");
            \\await page.goto("http://127.0.0.1:{d}/nav1");
            \\await page.setStorage("local", "token_b", "jwt-b");
            \\await page.setStorage("session", "csrf_b", "cs-b");
            \\return await page.saveState({f});
        , .{ srv_a.port, srv_b.port, std.json.fmt(state_path, .{}) });
        defer testing.allocator.free(script1);

        const parsed1 = try runScriptJson(&pool, ctx1, script1);
        defer parsed1.deinit();
        try testing.expect(parsed1.value.object.get("ok").?.bool);
        const r1 = parsed1.value.object.get("result").?.object;
        try testing.expectEqual(@as(i64, 2), r1.get("cookies").?.integer);
        try testing.expectEqual(@as(i64, 2), r1.get("origins").?.integer);
    }

    const st = try std.Io.Dir.cwd().statFile(lp.io, state_path, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o777);
    const raw_state = try std.Io.Dir.cwd().readFileAlloc(lp.io, state_path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(raw_state);
    const state_json = try std.json.parseFromSlice(std.json.Value, testing.allocator, raw_state, .{});
    defer state_json.deinit();
    try testing.expectEqual(@as(i64, 1), state_json.value.object.get("version").?.integer);
    try testing.expectEqual(@as(usize, 2), state_json.value.object.get("cookies").?.array.items.len);
    try testing.expectEqual(@as(usize, 2), state_json.value.object.get("origins").?.object.count());

    {
        const ctx2 = try createTestContext(&pool, "{\"allow_private_ip\":true}");
        defer testing.allocator.free(ctx2);
        defer {
            const d = pool.disposeContext(ctx2);
            d.deinit(pool.allocator);
        }

        const script2 = try std.fmt.allocPrint(testing.allocator,
            \\const loaded = await page.loadState({f});
            \\let badVerErr = "";
            \\try {{ await page.loadState({f}); }} catch (e) {{ badVerErr = e.message; }}
            \\const cookies = await page.cookies();
            \\await page.goto("http://127.0.0.1:{d}/nav1");
            \\const stA = await page.evaluate(() => ({{ l: localStorage.getItem("token_a"), s: sessionStorage.getItem("csrf_a") }}));
            \\await page.goto("http://127.0.0.1:{d}/nav1");
            \\const stB = await page.evaluate(() => ({{ l: localStorage.getItem("token_b"), s: sessionStorage.getItem("csrf_b") }}));
            \\return {{ loaded, badVerErr, cookies, stA, stB }};
        , .{ std.json.fmt(state_path, .{}), std.json.fmt(bad_ver_path, .{}), srv_a.port, srv_b.port });
        defer testing.allocator.free(script2);

        const parsed2 = try runScriptJson(&pool, ctx2, script2);
        defer parsed2.deinit();
        try testing.expect(parsed2.value.object.get("ok").?.bool);
        const r2 = parsed2.value.object.get("result").?.object;
        try testing.expectEqual(@as(i64, 2), r2.get("loaded").?.object.get("cookies").?.integer);
        try testing.expectEqual(@as(i64, 2), r2.get("loaded").?.object.get("origins").?.integer);
        try testing.expect(r2.get("badVerErr").?.string.len > 0);
        const cookies_arr = r2.get("cookies").?.array.items;
        try testing.expectEqual(@as(usize, 2), cookies_arr.len);
        var saw_sid = false;
        var saw_sub = false;
        for (cookies_arr) |cv| {
            const co = cv.object;
            if (std.mem.eql(u8, co.get("name").?.string, "sid")) {
                try testing.expectEqualStrings("http-only-val", co.get("value").?.string);
                try testing.expect(co.get("http_only").?.bool);
                saw_sid = true;
            } else if (std.mem.eql(u8, co.get("name").?.string, "subc")) {
                try testing.expectEqualStrings(".example.com", co.get("domain").?.string);
                try testing.expect(co.get("secure").?.bool);
                try testing.expect(co.get("http_only").?.bool);
                saw_sub = true;
            }
        }
        try testing.expect(saw_sid and saw_sub);
        try testing.expectEqualStrings("jwt-a", r2.get("stA").?.object.get("l").?.string);
        try testing.expectEqualStrings("cs-a", r2.get("stA").?.object.get("s").?.string);
        try testing.expectEqualStrings("jwt-b", r2.get("stB").?.object.get("l").?.string);
        try testing.expectEqualStrings("cs-b", r2.get("stB").?.object.get("s").?.string);
    }
}

test "zenith.agent_script: waitFor live snapshot refresh, state visible/hidden/attached/detached, and waitForFunction/URL/Response/NetworkIdle" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true,\"load_mode\":\"full\"}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/ux-wait");
        \\await page.snapshot();
        \\const attachedHidden = await page.waitFor("#hidden-box", {{ state: "attached", timeoutMs: 500 }});
        \\await page.click("#kick", {{ waitMs: 0 }});
        \\await page.waitFor("loc=role:button[name=\"AsyncGo\"]", {{ timeoutMs: 2500 }});
        \\await page.waitFor("loc=href:http://127.0.0.1:{d}/docs/guide", {{ timeoutMs: 2500 }});
        \\await page.waitFor("loc=text:Loaded Banner", {{ timeoutMs: 2500 }});
        \\await page.waitFor("loc=label:Invite Code", {{ timeoutMs: 2500 }});
        \\await page.waitFor("loc=placeholder:Enter code", {{ timeoutMs: 2500 }});
        \\await page.waitFor("#hidden-box", {{ state: "visible", timeoutMs: 2500 }});
        \\const fnVal = await page.waitForFunction((want) => window.__readyVal === want ? window.__readyVal : 0, 42, {{ timeoutMs: 2500 }});
        \\await page.click("loc=role:button[name=\"AsyncGo\"]", {{ waitMs: 0 }});
        \\const matchedUrl = await page.waitForURL("*/dashboard/*?ok=1", {{ timeoutMs: 2500 }});
        \\await page.click("#vanish", {{ waitMs: 0 }});
        \\await page.waitFor("loc=text:LoadingSpinner", {{ state: "hidden", timeoutMs: 2500 }});
        \\await page.waitFor("#ephemeral", {{ state: "detached", timeoutMs: 2500 }});
        \\await page.clearNetworkLog();
        \\await page.click("#fetch-slow", {{ waitMs: 0 }});
        \\const slowResp = await page.waitForResponse("*/api/slow", {{ status: 200, timeoutMs: 2500 }});
        \\const idleOk = await page.waitForNetworkIdle({{ idleMs: 120, timeoutMs: 2500 }});
        \\return {{ attachedHidden, fnVal, matchedUrl, slowStatus: slowResp.status, idleOk }};
    , .{ srv.port, srv.port });
    defer testing.allocator.free(script);

    const parsed = try runScriptJson(&pool, ctx_id, script);
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("", obj.get("error").?.string);
    try testing.expect(obj.get("ok").?.bool);
    const r = obj.get("result").?.object;
    try testing.expectEqual(true, r.get("attachedHidden").?.bool);
    try testing.expectEqual(@as(i64, 42), r.get("fnVal").?.integer);
    try testing.expect(std.mem.endsWith(u8, r.get("matchedUrl").?.string, "/dashboard/42?ok=1"));
    try testing.expectEqual(@as(i64, 200), r.get("slowStatus").?.integer);
    try testing.expectEqual(true, r.get("idleOk").?.bool);
}

test "zenith.agent_script: extended page.* SDK, auto_wait_ms, failed network capture, and compact vs include_trace output" {
    const srv = try RunningOpsServer.start(testing.allocator);
    defer srv.stopAndDestroy(testing.allocator);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();
    const ctx_id = try createTestContext(&pool, "{\"allow_private_ip\":true,\"load_mode\":\"full\",\"scope_hosts\":[\"127.0.0.1\"]}");
    defer testing.allocator.free(ctx_id);
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const script = try std.fmt.allocPrint(testing.allocator,
        \\await page.goto("http://127.0.0.1:{d}/ux-sdk");
        \\const tab2 = await page.newPage("http://127.0.0.1:{d}/nav1");
        \\const pagesMid = await page.pages();
        \\await page.closePage(tab2.id);
        \\const scopedSnap = await page.snapshot({{ scope: "#sec-a" }});
        \\await page.dblclick("#dbl", {{ waitMs: 0 }});
        \\await page.rightClick("#rclk", {{ waitMs: 0 }});
        \\await page.check("#chk", {{ waitMs: 0 }});
        \\await page.uncheck("#chk", {{ waitMs: 0 }});
        \\await page.setChecked("#chk", true, {{ waitMs: 0 }});
        \\await page.type("#ty", "bc", {{ waitMs: 0 }});
        \\await page.drag("#src", "#dst", {{ waitMs: 0 }});
        \\const s1 = await page.scroll({{ y: 200 }});
        \\const s2 = await page.scrollIntoView("#far");
        \\await page.click("#spawn-btn", {{ waitMs: 0 }});
        \\await page.click("loc=role:button[name=\"DelayedBtn\"]", {{ waitMs: 0 }});
        \\const diff = await page.snapshotDiff();
        \\await page.setReadOnly(true);
        \\await page.evaluate(async () => {{ await fetch("/api/write", {{ method: "POST", body: "x=1" }}); try {{ await fetch("http://outside.invalid/fail"); }} catch (_) {{}} }});
        \\const muts = await page.mutatingBlocked();
        \\const netBefore = await page.networkLog();
        \\const failedEntry = netBefore.find(r => r.failed === true);
        \\await page.clearNetworkLog();
        \\const netAfter = await page.networkLog();
        \\const errs = await page.consoleLogs({{ level: "error" }});
        \\const ev = await page.evaluate(() => ({{ ev: window.__ev.join(","), ty: document.getElementById("ty").value, chk: document.getElementById("chk").checked }}));
        \\return {{ tabCount: pagesMid.length, scopedHasDbl: scopedSnap.content.includes("Dbl"), scopedHasChk: scopedSnap.content.includes("checkbox"), s1y: s1.scroll_y, s2y: s2.scroll_y, diffAdded: diff.added, mutCount: muts.length, failedErr: failedEntry ? failedEntry.error_text : "", netAfterLen: netAfter.length, errCount: errs.length, ev }};
    , .{ srv.port, srv.port });
    defer testing.allocator.free(script);

    const compact = try runScriptJson(&pool, ctx_id, script);
    defer compact.deinit();
    const co = compact.value.object;
    try testing.expectEqualStrings("", co.get("error").?.string);
    try testing.expect(co.get("ok").?.bool);
    try testing.expect(co.get("snapshot") != null);
    try testing.expect(co.get("page_console").?.array.items.len >= 2);
    try testing.expectEqual(@as(usize, 1), co.get("mutating_blocked").?.array.items.len);
    try testing.expect(co.get("warnings") != null);
    for ([_][]const u8{ "captured_requests", "cookies", "storage", "ws_frames", "sink_hits", "csp_headers", "csp_violations" }) |omitted| {
        try testing.expect(co.get(omitted) == null);
    }
    const r = co.get("result").?.object;
    try testing.expectEqual(@as(i64, 2), r.get("tabCount").?.integer);
    try testing.expect(r.get("scopedHasDbl").?.bool and !r.get("scopedHasChk").?.bool);
    try testing.expect(r.get("s1y").?.integer >= 200 and r.get("s2y").?.integer > 200);
    try testing.expectEqual(@as(i64, 1), r.get("mutCount").?.integer);
    try testing.expectEqualStrings("net::ERR_BLOCKED_BY_CLIENT", r.get("failedErr").?.string);
    try testing.expectEqual(@as(i64, 0), r.get("netAfterLen").?.integer);
    try testing.expectEqual(@as(i64, 1), r.get("errCount").?.integer);
    const ev = r.get("ev").?.object;
    try testing.expectEqualStrings("abc", ev.get("ty").?.string);
    try testing.expect(ev.get("chk").?.bool);
    try testing.expectEqualStrings("dbl,rclk,drag,delayed", ev.get("ev").?.string);

    const trace = try runScriptJsonOpts(&pool, ctx_id, "await page.evaluate(async () => { try { await fetch('http://outside.invalid/leak2'); } catch (_) {} }); return true;", true, false);
    defer trace.deinit();
    const to = trace.value.object;
    try testing.expect(to.get("ok").?.bool);
    try testing.expect(to.get("snapshot") == null);
    const cap_reqs = to.get("captured_requests").?.array.items;
    try testing.expectEqual(@as(usize, 1), cap_reqs.len);
    try testing.expectEqual(true, cap_reqs[0].object.get("failed").?.bool);
    try testing.expect(to.get("cookies") != null and to.get("storage") != null and to.get("ws_frames") != null);
}

const std = @import("std");
const lp = @import("lightpanda");

const HttpClient = @import("../network/HttpClient.zig");
const Inbox = @import("../Inbox.zig");
const IpFilter = @import("../network/IpFilter.zig");
const Notification = @import("../Notification.zig");
const CDP = @import("../server/cdp/CDP.zig");
const Link = @import("../server/Link.zig");
const libcurl = @import("../sys/libcurl.zig");
const NetGuard = @import("net_guard.zig").NetGuard;

const Allocator = std.mem.Allocator;

const GuardConfig = struct {
    block_private_ip: bool = false,
    scope_hosts: []const []const u8 = &.{},
    read_only: bool = false,
    proxy_url: ?[]const u8 = null,

    fn isEnabled(self: GuardConfig) bool {
        return self.block_private_ip or self.scope_hosts.len > 0 or self.read_only;
    }
};

fn fromConfig(config: *const lp.Config) GuardConfig {
    return switch (config.mode) {
        .serve => |*opts| {
            const enabled = opts.block_private_ip or opts.scope_host.items.len > 0 or opts.read_only;
            if (!enabled) return .{};
            return .{
                .block_private_ip = opts.block_private_ip or opts.block_private_networks,
                .scope_hosts = opts.scope_host.items,
                .read_only = opts.read_only,
                .proxy_url = config.httpProxy(),
            };
        },
        else => .{},
    };
}

fn validateRawScopeHost(raw: []const u8) error{InvalidParams}![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidParams;
    for (trimmed) |c| {
        if (c <= 0x20 or c >= 0x7f) return error.InvalidParams;
    }
    return trimmed;
}

fn validateNormalizedScopeHosts(hosts: []const []const u8) error{InvalidParams}!void {
    for (hosts) |host| {
        if (std.mem.findScalar(u8, host, '*') != null) {
            return error.InvalidParams;
        }
    }
}

fn validateScopeHost(allocator: Allocator, raw: []const u8) error{ InvalidParams, OutOfMemory }!void {
    const trimmed = try validateRawScopeHost(raw);
    const ng = NetGuard.init(allocator, .{ .scope_hosts = &.{trimmed} }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    defer ng.deinit();
    try validateNormalizedScopeHosts(ng.scope_hosts.items);
}

/// CLI validator for `serve --scope-host`. Rejects malformed entries at startup.
pub fn scopeHostValidator(
    allocator: Allocator,
    args: *std.process.Args.Iterator,
    list: *std.ArrayList([]const u8),
) !void {
    const str = args.next() orelse return error.MissingArgument;
    validateScopeHost(allocator, str) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidParams => {
            lp.log.fatal(.app, "invalid option value", .{
                .arg = "--scope-host",
                .value = str,
                .hint = "must be a valid host, wildcard (*.example.com), or origin",
            });
            return error.InvalidArgument;
        },
    };
    try list.append(allocator, try allocator.dupe(u8, str));
}

/// Attach a `NetGuard` to `client` when any CDP guardrail flag is enabled on
/// `config`. Returns `null` without allocating when none of `--block-private-ip`,
/// `--scope-host`, or `--read-only` are set, preserving default Chrome CDP behavior.
pub fn attach(allocator: Allocator, config: *const lp.Config, client: *HttpClient) !?*NetGuard {
    const cfg = fromConfig(config);
    if (!cfg.isEnabled()) return null;

    for (cfg.scope_hosts) |raw_host| {
        _ = validateRawScopeHost(raw_host) catch |err| {
            lp.log.err(.cdp, "invalid cdp --scope-host", .{ .value = raw_host, .err = err });
            return err;
        };
    }

    const ng = NetGuard.init(allocator, .{
        .scope_hosts = cfg.scope_hosts,
        .allow_private_ip = !cfg.block_private_ip,
        .allow_mutating = !cfg.read_only,
        .proxy_url = cfg.proxy_url,
    }) catch |err| {
        lp.log.err(.cdp, "cdp net_guard init failed", .{ .err = err });
        return err;
    };
    errdefer ng.deinit();

    validateNormalizedScopeHosts(ng.scope_hosts.items) catch |err| {
        lp.log.err(.cdp, "invalid cdp --scope-host", .{ .err = err });
        return err;
    };

    client.net_guard = ng;
    return ng;
}

/// Detach and free a `NetGuard` previously returned by `attach`.
/// Safe when `guard.*` is `null` or called more than once.
pub fn detach(client: *HttpClient, guard: *?*NetGuard) void {
    const ng = guard.* orelse return;
    if (client.net_guard == ng) {
        client.net_guard = null;
    }
    ng.deinit();
    guard.* = null;
}

const DEFAULT_CDP_DIALOG_TIMEOUT_MS: u64 = 10_000;

const DialogHandleParams = struct {
    accept: bool,
    promptText: ?[]const u8 = null,
};

fn isDialogWaitMessage(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        .ping => true,
        .cdp => |c| std.mem.eql(u8, c.input.method, "Page.handleJavaScriptDialog"),
        else => false,
    };
}

fn isDialogAbortMessage(msg: *Inbox.Message) bool {
    return switch (msg.payload) {
        .close, .disconnect, .quit => true,
        .cdp => |c| c.link.guest == false and (std.mem.eql(u8, c.input.method, "Page.close") or
            std.mem.eql(u8, c.input.method, "Target.closeTarget") or
            std.mem.eql(u8, c.input.method, "Target.disposeBrowserContext") or
            std.mem.eql(u8, c.input.method, "Browser.close")),
        else => false,
    };
}

fn sendDialogError(link: *Link, id: ?i64, session_id: ?[]const u8, code: i32, message: []const u8) void {
    link.sendJSON(.{
        .id = id,
        .@"error" = .{ .code = code, .message = message },
        .sessionId = session_id,
    }, .{
        .stringify = .{ .emit_null_optional_fields = false },
    }) catch {};
}

/// Wait synchronously on the CDP inbox for a reactive `Page.handleJavaScriptDialog`
/// response from Playwright/Puppeteer after `Page.javascriptDialogOpening` is sent.
/// Only engages when at least one session on `target` has explicitly enabled the
/// `Page` domain, preserving non-blocking behavior for clients/tests that do not.
pub fn waitForJavaScriptDialogResponse(
    target: *CDP.Target,
    event: *const Notification.JavascriptDialogOpening,
) void {
    waitForJavaScriptDialogResponseWithTimeout(target, event, DEFAULT_CDP_DIALOG_TIMEOUT_MS);
}

pub fn waitForJavaScriptDialogResponseWithTimeout(
    target: *CDP.Target,
    event: *const Notification.JavascriptDialogOpening,
    timeout_ms: u64,
) void {
    var has_page_enabled = false;
    for (target.bc.attached_sessions.values()) |attached| {
        if (attached.target == target and attached.page_enabled) {
            has_page_enabled = true;
            break;
        }
    }
    if (!has_page_enabled) return;

    const cdp = target.cdp;
    const http_client = &cdp.browser.http_client;
    const driver = http_client.driver orelse return;
    const inbox = driver.inbox;

    http_client.heartbeat.enterWait();
    defer http_client.heartbeat.exitWait();

    const start_ms = lp.datetime.milliTimestamp(.boot);

    while (true) {
        while (inbox.popIf(isDialogWaitMessage)) |msg| {
            defer msg.deinit();
            switch (msg.payload) {
                .ping => |ping| driver.onPing(ping),
                .cdp => |c| {
                    if (c.input.sessionId) |sid| {
                        const attached = target.bc.attached_sessions.get(sid);
                        if (attached == null or attached.?.link != c.link) {
                            sendDialogError(c.link, c.input.id, c.input.sessionId, -32001, "Unknown sessionId");
                            continue;
                        }
                        if (attached.?.target != target) {
                            sendDialogError(c.link, c.input.id, c.input.sessionId, -32000, "No dialog is showing");
                            continue;
                        }
                    } else if (c.link != &cdp.link) {
                        sendDialogError(c.link, c.input.id, null, -32000, "Not allowed on a connection that joined the browser");
                        continue;
                    }

                    const raw_params = c.input.params orelse {
                        sendDialogError(c.link, c.input.id, c.input.sessionId, -32602, "Invalid parameters");
                        continue;
                    };

                    var parse_arena = std.heap.ArenaAllocator.init(cdp.allocator);
                    defer parse_arena.deinit();

                    const parsed = std.json.parseFromSliceLeaky(
                        DialogHandleParams,
                        parse_arena.allocator(),
                        raw_params.raw,
                        .{ .ignore_unknown_fields = true },
                    ) catch {
                        sendDialogError(c.link, c.input.id, c.input.sessionId, -32602, "Invalid parameters");
                        continue;
                    };

                    event.response.accept = parsed.accept;
                    if (parsed.accept) {
                        if (parsed.promptText) |pt| {
                            event.response.prompt_text = target.frame_arena.allocator().dupe(u8, pt) catch null;
                        } else {
                            event.response.prompt_text = null;
                        }
                    } else {
                        event.response.prompt_text = null;
                    }

                    c.link.sendJSON(.{
                        .id = c.input.id,
                        .result = struct {}{},
                        .sessionId = c.input.sessionId,
                    }, .{
                        .stringify = .{ .emit_null_optional_fields = false },
                    }) catch {};
                    return;
                },
                else => {},
            }
        }

        if (cdp.browser.env.terminatePending() or inbox.contains(isDialogAbortMessage)) {
            return;
        }

        const elapsed = lp.datetime.milliTimestamp(.boot) -| start_ms;
        if (elapsed >= timeout_ms) return;

        const step_ms: c_int = @intCast(@min(timeout_ms - elapsed, @as(u64, 50)));
        http_client.handles.poll(&.{}, step_ms) catch return;
    }
}

const testing = @import("../testing.zig");
const cdp_testing = @import("../server/cdp/testing.zig");

fn isIpBlocked(filter: *const IpFilter, ip: []const u8) bool {
    var sa: libcurl.CurlSockAddr = std.mem.zeroes(libcurl.CurlSockAddr);
    if (std.Io.net.IpAddress.parseIp4(ip, 0)) |v4| {
        sa.family = std.posix.AF.INET;
        const sin: *std.posix.sockaddr.in = @ptrCast(@alignCast(&sa.addr));
        sin.family = std.posix.AF.INET;
        sin.addr = @bitCast(v4.ip4.bytes);
        return filter.isBlockedSockaddr(&sa);
    } else |_| {}
    if (std.Io.net.IpAddress.parseIp6(ip, 0)) |v6| {
        sa.family = std.posix.AF.INET6;
        const sin6: *std.posix.sockaddr.in6 = @ptrCast(@alignCast(&sa.addr));
        sin6.family = std.posix.AF.INET6;
        sin6.addr = v6.ip6.bytes;
        return filter.isBlockedSockaddr(&sa);
    } else |_| {}
    unreachable;
}

const TransferOutcome = struct {
    status: ?u16 = null,
    err: ?anyerror = null,

    fn onDone(transfer: *HttpClient.Transfer) anyerror!void {
        const self: *TransferOutcome = @ptrCast(@alignCast(transfer.req.ctx));
        self.status = transfer.responseStatus();
    }

    fn onErr(ctx: *anyopaque, err: anyerror) void {
        const self: *TransferOutcome = @ptrCast(@alignCast(ctx));
        self.err = err;
    }
};

test "zenith.cdp_guard: default serve and non-serve configs attach null guard" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const client = &testing.test_browser.http_client;
    const prev_ng = client.net_guard;
    defer client.net_guard = prev_ng;
    client.net_guard = null;

    {
        const argv = [_][*:0]const u8{ "lightpanda", "serve" };
        const config = try lp.Config.parseArgs(arena.allocator(), .{ .vector = &argv });

        var guard = try attach(testing.allocator, &config, client);
        defer detach(client, &guard);

        try testing.expect(guard == null);
        try testing.expect(client.net_guard == null);
    }

    {
        const argv = [_][*:0]const u8{ "lightpanda", "mcp", "--cdp-port", "9222" };
        const config = try lp.Config.parseArgs(arena.allocator(), .{ .vector = &argv });

        var guard = try attach(testing.allocator, &config, client);
        defer detach(client, &guard);

        try testing.expect(guard == null);
        try testing.expect(client.net_guard == null);
    }
}

test "zenith.cdp_guard: --block-private-ip attaches NetGuard blocking loopback and RFC1918 while allowing mutating" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{ "lightpanda", "serve", "--block-private-ip" };
    const config = try lp.Config.parseArgs(arena.allocator(), .{ .vector = &argv });

    const client = &testing.test_browser.http_client;
    const prev_ng = client.net_guard;
    defer client.net_guard = prev_ng;
    client.net_guard = null;

    var guard = try attach(testing.allocator, &config, client);
    defer detach(client, &guard);

    try testing.expect(guard != null);
    const ng = guard.?;
    try testing.expect(client.net_guard == ng);
    try testing.expect(!ng.allow_private_ip);
    try testing.expect(ng.allow_mutating);
    try testing.expect(isIpBlocked(&ng.ip_filter, "127.0.0.1"));
    try testing.expect(isIpBlocked(&ng.ip_filter, "10.0.0.1"));
    try testing.expect(isIpBlocked(&ng.ip_filter, "172.16.0.1"));
    try testing.expect(isIpBlocked(&ng.ip_filter, "192.168.1.10"));
    try testing.expect(isIpBlocked(&ng.ip_filter, "::1"));
    try testing.expect(isIpBlocked(&ng.ip_filter, "169.254.169.254"));
    try testing.expect(!ng.shouldBlockMutating(.POST));
    try testing.expect(!ng.shouldBlockWsSend());
}

test "zenith.cdp_guard: --read-only attaches NetGuard blocking POST and WS_SEND while allowing private IPs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{ "lightpanda", "serve", "--read-only" };
    const config = try lp.Config.parseArgs(arena.allocator(), .{ .vector = &argv });

    const client = &testing.test_browser.http_client;
    const prev_ng = client.net_guard;
    defer client.net_guard = prev_ng;
    client.net_guard = null;

    var guard = try attach(testing.allocator, &config, client);
    defer detach(client, &guard);

    try testing.expect(guard != null);
    const ng = guard.?;
    try testing.expect(client.net_guard == ng);
    try testing.expect(ng.allow_private_ip);
    try testing.expect(!ng.allow_mutating);
    try testing.expect(!isIpBlocked(&ng.ip_filter, "127.0.0.1"));
    try testing.expect(!isIpBlocked(&ng.ip_filter, "10.0.0.1"));
    try testing.expect(!isIpBlocked(&ng.ip_filter, "192.168.1.10"));
    try testing.expect(!isIpBlocked(&ng.ip_filter, "::1"));
    try testing.expect(isIpBlocked(&ng.ip_filter, "169.254.169.254"));
    try testing.expect(isIpBlocked(&ng.ip_filter, "100.100.100.200"));
    try testing.expect(!ng.shouldBlockMutating(.GET));
    try testing.expect(!ng.shouldBlockMutating(.HEAD));
    try testing.expect(!ng.shouldBlockMutating(.OPTIONS));
    try testing.expect(ng.shouldBlockMutating(.POST));
    try testing.expect(ng.shouldBlockMutating(.PUT));
    try testing.expect(ng.shouldBlockMutating(.DELETE));
    try testing.expect(ng.shouldBlockMutating(.PATCH));
    try testing.expect(ng.shouldBlockMutating(.PROPFIND));
    try testing.expect(ng.shouldBlockWsSend());
}

test "zenith.cdp_guard: --scope-host restricts allowed hosts and rejects invalid entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{
        "lightpanda",   "serve",
        "--scope-host", "example.com",
        "--scope-host", "*.internal.test:8443",
    };
    const config = try lp.Config.parseArgs(arena.allocator(), .{ .vector = &argv });

    const client = &testing.test_browser.http_client;
    const prev_ng = client.net_guard;
    defer client.net_guard = prev_ng;
    client.net_guard = null;

    var guard = try attach(testing.allocator, &config, client);
    try testing.expect(guard != null);
    const ng = guard.?;
    try testing.expect(ng.allow_private_ip);
    try testing.expect(ng.allow_mutating);
    try testing.expect(ng.isHostInScope("https://example.com/"));
    try testing.expect(ng.isHostInScope("https://api.example.com/v1"));
    try testing.expect(ng.isHostInScope("https://app.internal.test/"));
    try testing.expect(!ng.isHostInScope("https://evil.example.org/"));
    try testing.expect(!ng.isHostInScope("https://example.com@evil.test/"));

    detach(client, &guard);
    detach(client, &guard);
    try testing.expect(guard == null);
    try testing.expect(client.net_guard == null);

    const invalid_cli = [_][*:0]const u8{
        "",
        "   ",
        "bad host",
        "*",
        "*example.com",
        "[2001:db8::1",
        "https://u@a@app.test",
    };
    for (invalid_cli) |bad| {
        lp.log.expectLog(&.{.app});
        const bad_argv = [_][*:0]const u8{ "lightpanda", "serve", "--scope-host", bad };
        try testing.expectError(error.InvalidArgument, lp.Config.parseArgs(testing.allocator, .{ .vector = &bad_argv }));
    }

    lp.log.expectLog(&.{.app});
    const missing_argv = [_][*:0]const u8{ "lightpanda", "serve", "--scope-host" };
    try testing.expectError(error.MissingArgument, lp.Config.parseArgs(testing.allocator, .{ .vector = &missing_argv }));

    for ([_][]const u8{ "https://u@a@app.test", "*", "bad host" }) |bad_host| {
        var bad_list: std.ArrayList([]const u8) = .empty;
        defer bad_list.deinit(testing.allocator);
        try bad_list.append(testing.allocator, bad_host);
        var bad_cfg = try lp.Config.init(testing.allocator, "test", .{ .serve = .{
            .scope_host = bad_list,
        } });
        defer bad_cfg.deinit(testing.allocator);

        client.net_guard = null;
        lp.log.expectLog(&.{.cdp});
        try testing.expectError(error.InvalidParams, attach(testing.allocator, &bad_cfg, client));
        try testing.expect(client.net_guard == null);
    }
}

test "zenith.cdp_guard: combined flags preserve proxy and --block-private-networks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const argv = [_][*:0]const u8{
        "lightpanda",               "serve",
        "--block-private-networks", "--read-only",
        "--scope-host",             "app.example.com",
        "--http-proxy",             "http://127.0.0.1:8080",
    };
    const config = try lp.Config.parseArgs(arena.allocator(), .{ .vector = &argv });

    const client = &testing.test_browser.http_client;
    const prev_ng = client.net_guard;
    defer client.net_guard = prev_ng;
    client.net_guard = null;

    var guard = try attach(testing.allocator, &config, client);
    defer detach(client, &guard);

    try testing.expect(guard != null);
    const ng = guard.?;
    try testing.expect(!ng.allow_private_ip);
    try testing.expect(!ng.allow_mutating);
    try testing.expect(ng.has_proxy);
    try testing.expect(ng.isHostInScope("https://app.example.com/"));
    try testing.expect(!ng.isHostInScope("https://other.test/"));
}

test "zenith.cdp_guard: CDP init/deinit enforces guardrails on HttpClient with zero leaks" {
    const opts = &cdp_testing.base.test_config.mode.serve;
    const prev_block = opts.block_private_ip;
    const prev_ro = opts.read_only;
    const prev_scope = opts.scope_host;
    defer {
        opts.block_private_ip = prev_block;
        opts.read_only = prev_ro;
        opts.scope_host = prev_scope;
    }

    {
        opts.block_private_ip = false;
        opts.read_only = false;
        opts.scope_host = .empty;
        var ctx = try cdp_testing.context();
        defer ctx.deinit();
        const cdp = ctx.cdp();
        try testing.expect(cdp.net_guard == null);
        try testing.expect(cdp.browser.http_client.net_guard == null);
    }

    {
        var scopes: std.ArrayList([]const u8) = .empty;
        defer scopes.deinit(testing.allocator);
        try scopes.append(testing.allocator, "127.0.0.1");

        opts.block_private_ip = false;
        opts.read_only = true;
        opts.scope_host = scopes;

        var ctx = try cdp_testing.context();
        defer ctx.deinit();
        const cdp = ctx.cdp();
        try testing.expect(cdp.net_guard != null);
        try testing.expect(cdp.browser.http_client.net_guard == cdp.net_guard);

        const client = &cdp.browser.http_client;
        const notification = try Notification.init(testing.allocator);
        defer notification.deinit();

        var post_outcome: TransferOutcome = .{};
        try client.request(.{
            .method = .POST,
            .url = "http://127.0.0.1:9582/mutate",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .fetch,
            .notification = notification,
            .ctx = &post_outcome,
            .done_callback = TransferOutcome.onDone,
            .error_callback = TransferOutcome.onErr,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
        _ = try client.tick(20);
        try std.testing.expectEqual(@as(?u16, 204), post_outcome.status);
        try std.testing.expectEqual(@as(?anyerror, null), post_outcome.err);
        try testing.expectEqual(@as(usize, 1), cdp.net_guard.?.mutating_blocked.items.len);

        var scope_outcome: TransferOutcome = .{};
        try client.request(.{
            .method = .GET,
            .url = "http://out-of-scope.example.test/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .fetch,
            .notification = notification,
            .ctx = &scope_outcome,
            .done_callback = TransferOutcome.onDone,
            .error_callback = TransferOutcome.onErr,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
        _ = try client.tick(20);
        try std.testing.expectEqual(@as(?anyerror, error.UrlBlocked), scope_outcome.err);
    }
}

test "zenith.cdp_guard: reactive Page.handleJavaScriptDialog answers confirm/prompt/alert when Page.enable is active" {
    var ctx = try cdp_testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .session_id = "SID-DLG", .url = "cdp/dialog.html" });
    const target = try cdp_testing.firstTarget(bc);
    const frame = target.mainFrame().?;

    try ctx.processMessage(.{ .id = 1, .method = "Page.enable", .sessionId = "SID-DLG" });
    try ctx.expectSentResult(null, .{ .id = 1, .session_id = "SID-DLG" });

    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    try ctx.queueMessage(.{
        .id = 10,
        .method = "Page.handleJavaScriptDialog",
        .sessionId = "SID-DLG",
        .params = .{ .accept = true },
    });
    const c_yes = try ls.local.exec("confirm('accept?')", null);
    try testing.expectEqual(true, c_yes.toBool());
    try ctx.expectSentResult(null, .{ .id = 10, .session_id = "SID-DLG" });
    try ctx.expectSentEvent("Page.javascriptDialogClosed", .{ .result = true, .userInput = "" }, .{ .session_id = "SID-DLG" });

    try ctx.queueMessage(.{
        .id = 11,
        .method = "Page.handleJavaScriptDialog",
        .sessionId = "SID-DLG",
        .params = .{ .accept = false },
    });
    const c_no = try ls.local.exec("confirm('dismiss?')", null);
    try testing.expectEqual(false, c_no.toBool());
    try ctx.expectSentResult(null, .{ .id = 11, .session_id = "SID-DLG" });

    try ctx.queueMessage(.{
        .id = 12,
        .method = "Page.handleJavaScriptDialog",
        .sessionId = "SID-DLG",
        .params = .{ .accept = true, .promptText = "reactive-val" },
    });
    const p_val = try ls.local.exec("prompt('who?', 'def')", null);
    try testing.expectEqualSlices(u8, "reactive-val", try p_val.toStringSlice());
    try ctx.expectSentResult(null, .{ .id = 12, .session_id = "SID-DLG" });

    try ctx.queueMessage(.{
        .id = 13,
        .method = "Page.handleJavaScriptDialog",
        .sessionId = "SID-DLG",
        .params = .{ .accept = false },
    });
    const p_null = try ls.local.exec("prompt('cancel?', 'def')", null);
    try testing.expect(p_null.isNull());
    try ctx.expectSentResult(null, .{ .id = 13, .session_id = "SID-DLG" });

    try ctx.queueMessage(.{
        .id = 14,
        .method = "Page.handleJavaScriptDialog",
        .sessionId = "SID-DLG",
        .params = .{ .accept = true },
    });
    _ = try ls.local.exec("alert('notice')", null);
    try ctx.expectSentResult(null, .{ .id = 14, .session_id = "SID-DLG" });

    var resp: Notification.DialogResponse = .{};
    waitForJavaScriptDialogResponseWithTimeout(target, &.{
        .frame_id = frame._frame_id,
        .url = frame.url,
        .message = "unanswered",
        .dialog_type = "confirm",
        .response = &resp,
    }, 30);
    try testing.expectEqual(false, resp.accept);
    try testing.expectEqual(null, resp.prompt_text);

    try ctx.queueMessage(.{
        .id = 15,
        .method = "Page.close",
        .sessionId = "SID-DLG",
    });
    const abort_start = lp.datetime.milliTimestamp(.boot);
    var resp_abort: Notification.DialogResponse = .{};
    waitForJavaScriptDialogResponseWithTimeout(target, &.{
        .frame_id = frame._frame_id,
        .url = frame.url,
        .message = "aborting",
        .dialog_type = "confirm",
        .response = &resp_abort,
    }, 5000);
    try testing.expect((lp.datetime.milliTimestamp(.boot) -| abort_start) < 500);
    try testing.expectEqual(false, resp_abort.accept);
    try testing.expect(!ctx.inbox.isEmpty());
}

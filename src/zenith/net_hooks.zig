const std = @import("std");
const lp = @import("lightpanda");

const http = @import("../network/http.zig");
const HttpClient = @import("../network/HttpClient.zig");
const URL = @import("../browser/URL.zig");
const Cache = @import("../network/cache/Cache.zig");
const CorsGate = @import("../network/CorsGate.zig");
const RobotsGate = @import("../network/RobotsGate.zig");
const libcurl = @import("../sys/libcurl.zig");
const server_net_error = @import("../server/net_error.zig");
const Notification = @import("../Notification.zig");
const net_guard_mod = @import("net_guard.zig");
const MemoryCache = @import("memory_cache.zig").MemoryCache;

const max_context_cache_entry_bytes: usize = 2 * 1024 * 1024;

pub fn initContextCache(client: *HttpClient, entry_limit: u32, max_bytes: usize, private_cache: bool) void {
    deinitContextCache(client);
    const cc = client.allocator.create(Cache) catch return;
    cc.* = MemoryCache.initCache(client.allocator, entry_limit, max_bytes, private_cache);
    client.context_cache = cc;
    client.cache = cc;
}

pub fn deinitContextCache(client: *HttpClient) void {
    if (client.context_cache) |cc| {
        cc.deinit();
        client.allocator.destroy(cc);
        client.context_cache = null;
        client.cache = &Cache.noop;
    }
}

pub fn disableCache(client: *HttpClient, disable: bool) bool {
    if (disable) return false;
    if (client.context_cache) |cc| {
        client.cache = cc;
        return true;
    }
    if (client.net_guard != null) {
        client.cache = &Cache.noop;
        return true;
    }
    return false;
}

pub fn baselineHeaders(client: *const HttpClient) ?[4]HttpClient.Transfer.RequestHeader {
    const id = &(client.zenith_identity orelse return null);
    return .{
        .{ .name = "User-Agent", .value = client.getUserAgent() },
        .{ .name = "Sec-Ch-Ua", .value = id.secChUa() },
        .{ .name = "Sec-Ch-Ua-Mobile", .value = id.secChUaMobile() },
        .{ .name = "Accept-Language", .value = client.getAcceptLanguage() },
    };
}

pub fn addWebSocketBaselineHeaders(
    client: *const HttpClient,
    conn: *http.Connection,
    allocator: std.mem.Allocator,
    url: []const u8,
) !void {
    const id = &(client.zenith_identity orelse {
        for (client.baselineHeaders()) |hdr| {
            try conn.addHeader(allocator, hdr.name, hdr.value);
        }
        return;
    });
    if (URL.isPotentiallyTrustworthy(url)) {
        try conn.addHeader(allocator, "Sec-Ch-Ua", id.secChUa());
        try conn.addHeader(allocator, "Sec-Ch-Ua-Mobile", id.secChUaMobile());
        try conn.addHeader(allocator, "Sec-Ch-Ua-Platform", id.secChUaPlatform());
    }
    try conn.addHeader(allocator, "User-Agent", client.getUserAgent());
    try conn.addHeader(allocator, "Accept-Language", client.getAcceptLanguage());
}

pub fn onBeforeRequest(client: *HttpClient, transfer: *HttpClient.Transfer) !bool {
    // Cancel speculative script preloads (preload.prescan / <link rel=preload as=script>)
    // before any network connection when HTTP CSP sandbox disables scripting.
    if (!transfer.req.internal and transfer.req.resource_type == .script) {
        if (transfer.owner) |owner| {
            if (owner.log_page != null) {
                switch (owner.scope) {
                    .frame => |frame| {
                        if (frame.csp.sandboxBlocksScripts()) {
                            transfer.failAsync(error.TransferCanceled);
                            return true;
                        }
                    },
                    .worker => {},
                }
            }
        }
    }
    const ng = client.net_guard orelse return false;
    transfer._notify_cdp = true;
    if (!ng.isHostInScope(transfer.req.url)) {
        lp.log.info(.http, "blocked out-of-scope url", .{ .url = transfer.req.url });
        transfer.failAsync(error.UrlBlocked);
        return true;
    }
    if (!transfer.req.internal) {
        if (ng.matchResponseRule(transfer.req.url, transfer.req.method, transfer.req.resource_type)) |rule| {
            if (rule.action == .stub) {
                const stub = rule.action.stub;
                const hdrs: []const http.Header = if (stub.content_type.len > 0) blk: {
                    const a = transfer.arena.allocator();
                    const out = try a.alloc(http.Header, 1);
                    out[0] = try (http.Header{ .name = "content-type", .value = stub.content_type }).normalize(a);
                    break :blk out;
                } else &.{};
                try transfer.bufferFulfilled(stub.status, hdrs, stub.body);
                ng.recordResponse(transfer, .stub);
                return true;
            }
        }
    }
    if (ng.shouldBlockMutating(transfer.req.method)) {
        ng.recordMutatingBlocked(transfer);
        if (transfer.req.resource_type == .document) {
            transfer.failAsync(error.TransferCanceled);
            return true;
        }
        try transfer.bufferFulfilled(204, &.{}, "");
        return true;
    }
    return false;
}

pub fn skipCacheLookup(client: *const HttpClient, transfer: *const HttpClient.Transfer) bool {
    if (client.net_guard == null) return false;
    if (client.cache == &client.network.cache) return true;
    return transfer.req.resource_type == .document;
}

pub fn skipCacheRevalidate(client: *const HttpClient) bool {
    return client.net_guard != null and client.cache == &client.network.cache;
}

pub fn skipCacheStore(client: *const HttpClient, transfer: *const HttpClient.Transfer) bool {
    if (client.net_guard == null) return false;
    if (client.cache == &client.network.cache) return true;
    return transfer.res.buffer.items().len > max_context_cache_entry_bytes;
}

pub fn onResponse(client: *HttpClient, transfer: *HttpClient.Transfer) !void {
    const ng = client.net_guard orelse return;
    if (!transfer._from_cache) {
        transfer.script_cache = null;
    }
    var applied_rule: ?net_guard_mod.RuleAction = null;
    if (!transfer.req.internal and !transfer.res.stream.started) {
        if (ng.matchResponseRule(transfer.req.url, transfer.req.method, transfer.req.resource_type)) |rule| {
            if (rule.action == .patch_json) {
                const patch = &rule.action.patch_json;
                if (try patch.apply(client.allocator, transfer.res.buffer.items())) |patched| {
                    transfer.res.buffer.deinit();
                    transfer.res.buffer = .{ ._list = .fromOwnedSlice(patched), ._allocator = client.allocator };
                    transfer._content_length = patched.len;
                    transfer._encoded_data_length = patched.len;
                    if (patch.status) |new_status| {
                        if (transfer.res.header) |*hdr| {
                            hdr.status = new_status;
                        }
                        transfer.res.status_text = .{};
                    }
                    try updateTransferContentLengthHeader(transfer, patched.len);
                    transfer.script_cache = null;
                    applied_rule = .patch_json;
                }
            }
        }
    }
    ng.recordResponse(transfer, applied_rule);
}

fn updateTransferContentLengthHeader(transfer: *HttpClient.Transfer, new_len: usize) !void {
    const src = transfer.res.headers;
    var has_cl = false;
    for (src) |hdr| {
        if (std.mem.eql(u8, hdr.name, "content-length")) {
            has_cl = true;
            break;
        }
    }
    if (!has_cl) return;
    const a = transfer.arena.allocator();
    const len_str = try std.fmt.allocPrint(a, "{d}", .{new_len});
    const out = try a.alloc(http.Header, src.len);
    for (src, out) |hdr, *slot| {
        slot.* = if (std.mem.eql(u8, hdr.name, "content-length"))
            .{ .name = hdr.name, .value = len_str }
        else
            hdr;
    }
    transfer.res.headers = out;
}

pub fn onConfigureConn(client: *const HttpClient, conn: *http.Connection) !void {
    if (client.net_guard) |ng| {
        try ng.configureConnection(conn);
    }
}

pub fn onReleaseConn(client: *const HttpClient, conn: *http.Connection) void {
    if (conn.transport != .websocket) {
        conn.setDnsShare(client.network.dns_share) catch |err| {
            lp.assert(false, "couldn't restore curl dns share", .{ .err = err });
        };
    }
}

pub fn onRedirect(transfer: *HttpClient.Transfer) !void {
    if (transfer.client.zenith_identity) |*id| {
        try syncClientHintHeaders(transfer, id);
    }
    if (transfer.req.internal) return;
    const ng = transfer.client.net_guard orelse return;
    if (ng.header_origins.items.len == 0 or ng.extra_headers.items.len == 0) return;
    if (ng.shouldAttachExtraHeaders(transfer.req.url)) {
        for (ng.extra_headers.items) |hdr| {
            try transfer.setHeader(hdr.name, hdr.value, .{ .source = .cdp });
        }
    } else {
        for (ng.extra_headers.items) |hdr| {
            removeRequestHeader(transfer, hdr.name);
        }
    }
}

fn syncClientHintHeaders(transfer: *HttpClient.Transfer, id: *const lp.zenith.identity.Profile) !void {
    if (URL.isPotentiallyTrustworthy(transfer.req.url)) {
        try transfer.setHeader("Sec-Ch-Ua", id.secChUa(), .{});
        try transfer.setHeader("Sec-Ch-Ua-Mobile", id.secChUaMobile(), .{});
        try transfer.setHeader("Sec-Ch-Ua-Platform", id.secChUaPlatform(), .{});
    } else {
        removeRequestHeader(transfer, "Sec-Ch-Ua");
        removeRequestHeader(transfer, "Sec-Ch-Ua-Mobile");
        removeRequestHeader(transfer, "Sec-Ch-Ua-Platform");
    }
}

pub fn priorityForResourceType(rtype: HttpClient.Request.ResourceType) []const u8 {
    return switch (rtype) {
        .document => "u=0, i",
        .stylesheet, .script, .worker => "u=0",
        .fetch, .xhr, .eventsource, .beacon => "u=1, i",
        .image, .audio, .video, .text_track, .download => "u=4, i",
    };
}

fn defaultAcceptForResourceType(rtype: HttpClient.Request.ResourceType) []const u8 {
    return switch (rtype) {
        .document => lp.zenith.identity.chrome_navigation_accept,
        .stylesheet => "text/css,*/*;q=0.1",
        .image => "image/avif,image/webp,image/apng,image/svg+xml,image/*,*/*;q=0.8",
        else => "*/*",
    };
}

pub fn acceptEncodingForUrl(url: []const u8) []const u8 {
    return if (URL.isSecure(url)) "gzip, deflate, br, zstd" else "gzip, deflate";
}

pub fn headerWireRank(name: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(name, "cache-control")) return 10;
    if (std.ascii.eqlIgnoreCase(name, "pragma")) return 11;
    if (std.ascii.eqlIgnoreCase(name, "sec-ch-ua")) return 20;
    if (std.ascii.eqlIgnoreCase(name, "sec-ch-ua-mobile")) return 21;
    if (std.ascii.eqlIgnoreCase(name, "sec-ch-ua-platform")) return 22;
    if (std.ascii.eqlIgnoreCase(name, "sec-ch-ua-full-version-list")) return 23;
    if (std.ascii.eqlIgnoreCase(name, "upgrade-insecure-requests")) return 30;
    if (std.ascii.eqlIgnoreCase(name, "origin")) return 35;
    if (std.ascii.eqlIgnoreCase(name, "content-type")) return 36;
    if (std.ascii.eqlIgnoreCase(name, "user-agent")) return 40;
    if (std.ascii.eqlIgnoreCase(name, "accept")) return 50;
    if (std.ascii.eqlIgnoreCase(name, "sec-fetch-site")) return 70;
    if (std.ascii.eqlIgnoreCase(name, "sec-fetch-mode")) return 71;
    if (std.ascii.eqlIgnoreCase(name, "sec-fetch-user")) return 72;
    if (std.ascii.eqlIgnoreCase(name, "sec-fetch-dest")) return 73;
    if (std.ascii.eqlIgnoreCase(name, "referer")) return 80;
    if (std.ascii.eqlIgnoreCase(name, "accept-encoding")) return 90;
    if (std.ascii.eqlIgnoreCase(name, "accept-language")) return 95;
    if (std.ascii.eqlIgnoreCase(name, "cookie")) return 100;
    if (std.ascii.eqlIgnoreCase(name, "priority")) return 110;
    return 60;
}

/// Emit all request headers (including Accept, Accept-Encoding, and Cookie) in
/// canonical Chrome wire order when `zenith_identity` is active. Returns true
/// when headers and cookies were added so the caller skips libcurl's unordered
/// header loop and `CURLOPT_COOKIE`.
pub fn addOrderedHeaders(
    transfer: *HttpClient.Transfer,
    conn: *http.Connection,
    arena: std.mem.Allocator,
) !bool {
    if (transfer.client.zenith_identity == null) return false;

    const WireHeader = struct {
        name: []const u8,
        value: []const u8,
        rank: u8,
    };

    var list = try std.ArrayList(WireHeader).initCapacity(arena, transfer.req_headers.items.len + 3);

    var has_accept = false;
    var has_accept_encoding = false;
    var has_cookie = false;

    for (transfer.req_headers.items) |hdr| {
        if (std.ascii.eqlIgnoreCase(hdr.name, "accept")) has_accept = true;
        if (std.ascii.eqlIgnoreCase(hdr.name, "accept-encoding")) has_accept_encoding = true;
        if (std.ascii.eqlIgnoreCase(hdr.name, "cookie")) has_cookie = true;
        list.appendAssumeCapacity(.{
            .name = hdr.name,
            .value = hdr.value,
            .rank = headerWireRank(hdr.name),
        });
    }

    if (!has_accept) {
        list.appendAssumeCapacity(.{
            .name = "Accept",
            .value = defaultAcceptForResourceType(transfer.req.resource_type),
            .rank = headerWireRank("Accept"),
        });
    }

    if (!has_accept_encoding) {
        list.appendAssumeCapacity(.{
            .name = "Accept-Encoding",
            .value = acceptEncodingForUrl(transfer.req.url),
            .rank = headerWireRank("Accept-Encoding"),
        });
    }

    if (!has_cookie) {
        if (try transfer.getCookieString(arena)) |cookies| {
            list.appendAssumeCapacity(.{
                .name = "Cookie",
                .value = cookies,
                .rank = headerWireRank("Cookie"),
            });
        }
    }

    var i: usize = 1;
    while (i < list.items.len) : (i += 1) {
        const key = list.items[i];
        var j: usize = i;
        while (j > 0 and list.items[j - 1].rank > key.rank) : (j -= 1) {
            list.items[j] = list.items[j - 1];
        }
        list.items[j] = key;
    }

    for (list.items) |hdr| {
        try conn.addHeader(arena, hdr.name, hdr.value);
    }
    return true;
}

fn removeRequestHeader(transfer: *HttpClient.Transfer, name: []const u8) void {
    var i: usize = 0;
    while (i < transfer.req_headers.items.len) {
        if (std.ascii.eqlIgnoreCase(transfer.req_headers.items[i].name, name)) {
            _ = transfer.req_headers.orderedRemove(i);
            continue;
        }
        i += 1;
    }
}

pub fn onSeedHeaders(transfer: *HttpClient.Transfer) !void {
    if (transfer.client.zenith_identity) |*id| {
        try syncClientHintHeaders(transfer, id);
        if (!transfer.req.internal) {
            if (transfer.req.resource_type == .document and transfer.req.request_mode == .navigate) {
                try transfer.setHeader("Accept", lp.zenith.identity.chrome_navigation_accept, .{});
                try transfer.setHeader("Upgrade-Insecure-Requests", "1", .{});
            }
            try transfer.setHeader("Priority", priorityForResourceType(transfer.req.resource_type), .{});
        }
    }
    if (!transfer.req.internal) {
        if (transfer.client.net_guard) |ng| {
            if (ng.shouldAttachExtraHeaders(transfer.req.url)) {
                for (ng.extra_headers.items) |hdr| {
                    try transfer.setHeader(hdr.name, hdr.value, .{ .source = .cdp });
                }
            }
        }
    }
}

pub fn resetTestClient(client: *HttpClient) void {
    client.zenith_identity = null;
    client.net_guard = null;
    client.context_cache = null;
}

pub fn contextId(client: *const HttpClient) u64 {
    return if (client.net_guard) |ng| ng.context_id else 0;
}

pub fn contextIdFromCorsGate(gate: *const CorsGate) u64 {
    const client: *const HttpClient = @alignCast(@fieldParentPtr("cors", gate));
    return contextId(client);
}

pub fn appendCorsContextKey(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), context_id: u64) !void {
    if (context_id == 0) return;
    try buf.appendSlice(allocator, std.mem.asBytes(&context_id));
    try buf.append(allocator, 0);
}

pub fn robotsStoreKey(allocator: std.mem.Allocator, client: *const HttpClient, robots_url: [:0]const u8) ![]const u8 {
    const id = contextId(client);
    if (id == 0) return robots_url;
    return std.fmt.allocPrint(allocator, "{d}\x00{s}", .{ id, robots_url });
}

pub fn robotsStoreKeyFromGate(allocator: std.mem.Allocator, gate: *const RobotsGate, robots_url: [:0]const u8) ![]const u8 {
    const client: *const HttpClient = @alignCast(@fieldParentPtr("robots", gate));
    return robotsStoreKey(allocator, client, robots_url);
}

pub fn onWsConnect(client: *const HttpClient, resolved_url: []const u8) !void {
    if (client.net_guard) |ng| {
        if (!ng.isHostInScope(resolved_url)) {
            return error.UrlBlocked;
        }
    }
}

pub fn onWsConfigureConn(client: *const HttpClient, conn: *http.Connection) !void {
    const ng = client.net_guard orelse return;
    try conn.setProxy(client.http_proxy);
    try conn.setTlsVerify(client.tls_verify, client.use_proxy);
    try ng.configureConnection(conn);
}

pub fn onWsQueueMessage(client: *const HttpClient, url: []const u8, msg: anytype) bool {
    const ng = client.net_guard orelse return false;
    if (!ng.shouldBlockWsSend()) return false;
    switch (msg) {
        .close => return false,
        .text => |content| {
            ng.recordWsMutatingBlocked(url, .text, content.data);
            content.arena.release();
            return true;
        },
        .binary => |content| {
            ng.recordWsMutatingBlocked(url, .binary, content.data);
            content.arena.release();
            return true;
        },
    }
}

pub fn onWsQueuedMessage(client: *const HttpClient, url: []const u8, msg: anytype) void {
    const ng = client.net_guard orelse return;
    switch (msg) {
        .close => {},
        .text => |content| ng.recordWsFrame(url, .send, .text, content.data),
        .binary => |content| ng.recordWsFrame(url, .send, .binary, content.data),
    }
}

pub fn onWsRecv(client: *const HttpClient, url: []const u8, frame_type: libcurl.WsFrameType, data: []const u8) void {
    const ng = client.net_guard orelse return;
    const ws_type: net_guard_mod.WsFrameType = if (frame_type == .binary) .binary else .text;
    ng.recordWsFrame(url, .recv, ws_type, data);
}

pub fn formatRequestError(err: anyerror) []const u8 {
    return switch (err) {
        error.CorsBlocked, error.ModeBlocked => "net::ERR_BLOCKED_BY_CORS",
        else => blk: {
            const net_err = server_net_error.netError(err);
            if (!std.mem.eql(u8, net_err, "net::ERR_FAILED")) break :blk net_err;
            break :blk @errorName(err);
        },
    };
}

pub fn onRequestFail(ctx: *anyopaque, msg: *const Notification.RequestFail) anyerror!void {
    const ng: *net_guard_mod.NetGuard = @ptrCast(@alignCast(ctx));
    const transfer = msg.transfer;
    if (transfer.req.internal) return;
    if (msg.err == error.Shutdown) return;
    if (msg.err == error.TransferCanceled and ng.shouldBlockMutating(transfer.req.method)) return;
    ng.recordFailure(transfer, formatRequestError(msg.err));
}

const testing = @import("../testing.zig");

const EncodedLength = struct {
    reported: ?usize = null,

    fn onRequestDone(ctx: *anyopaque, msg: *const Notification.RequestDone) !void {
        const self: *EncodedLength = @ptrCast(@alignCast(ctx));
        self.reported = msg.encoded_data_length;
    }

    fn fetch(self: *EncodedLength, url: [:0]const u8, partial: ?u32) !usize {
        const notification = try Notification.init(testing.allocator);
        defer notification.deinit();
        try notification.register(.http_request_done, self, onRequestDone);

        const client = &testing.test_browser.http_client;
        self.reported = null;
        try client.request(.{
            .method = .GET,
            .url = url,
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .xhr,
            .partial = partial,
            .notification = notification,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
        for (0..250) |_| {
            if (self.reported != null) break;
            _ = try client.tick(20);
        }
        _ = try client.tick(0);
        return self.reported orelse error.NotReported;
    }
};

fn testTransfer(arena: *lp.Arena) HttpClient.Transfer {
    return .{
        .arena = arena,
        .owner = null,
        .req = .{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .no_cors,
            .resource_type = .document,
            .shutdown_callback = HttpClient.noopShutdown,
        },
        .client = undefined,
        .id = 1,
        .start_time = 0,
    };
}

test "HttpClient: guarded per-context cache stays isolated from shared cache and records hits" {
    const client = &testing.test_browser.http_client;
    const prev_cache = client.cache;
    const prev_ng = client.net_guard;
    const prev_ctx_cache = client.context_cache;
    defer {
        deinitContextCache(client);
        client.context_cache = prev_ctx_cache;
        client.cache = prev_cache;
        client.net_guard = prev_ng;
    }
    client.context_cache = null;

    const ng = try lp.zenith.NetGuard.init(testing.allocator, .{
        .allow_private_ip = true,
        .allow_mutating = false,
    });
    defer ng.deinit();

    client.net_guard = ng;
    // When pointing at shared network.cache, disableCache(false) must fail closed to noop.
    client.disableCache(false);
    try testing.expect(client.cache == &Cache.noop);

    // Enable per-context memory cache and verify disableCache(false) restores it.
    initContextCache(client, 64, 4 * 1024 * 1024, true);
    try testing.expect(client.context_cache != null);
    try testing.expect(client.cache == client.context_cache.?);
    client.disableCache(true);
    try testing.expect(client.cache == &Cache.noop);
    client.disableCache(false);
    try testing.expect(client.cache == client.context_cache.?);

    // First fetch populates context cache; second fetch hits local cache and still records in NetGuard.
    const raw = testing.raw_responses;
    var e: EncodedLength = .{};
    _ = try e.fetch("http://127.0.0.1:9582/raw/cacheable", null);
    try testing.expectEqual(raw.cacheable.body.len, try e.fetch("http://127.0.0.1:9582/raw/cacheable", null));
    try testing.expectEqual(@as(usize, 2), ng.api_requests.items.len);

    // Document requests bypass per-context cache while subresources remain cached.
    const arena = try client.arena_pool.acquire(.small, "test");
    defer arena.release();
    var doc_transfer = testTransfer(arena);
    doc_transfer.req.url = "http://127.0.0.1:9582/raw/cacheable";
    doc_transfer.req.resource_type = .document;
    try testing.expectEqual(false, try client.cacheLookup(&doc_transfer));
    try testing.expectEqual(std.meta.Tag(@TypeOf(doc_transfer._cache_intent)).none, std.meta.activeTag(doc_transfer._cache_intent));
}

const TestHTTPServer = @import("../TestHTTPServer.zig");

fn failCaptureTestHandler(req: *std.http.Server.Request) anyerror!void {
    if (std.mem.eql(u8, req.head.target, "/cors-denied")) {
        return req.respond("{\"secret\":true}", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
        });
    }
    return req.respond("{\"ok\":true}", .{
        .extra_headers = &.{.{ .name = "Content-Type", .value = "application/json" }},
    });
}

fn pumpRequestUntilDone(
    client: *HttpClient,
    notification: *Notification,
    req: HttpClient.Request,
) !void {
    const State = struct {
        finished: bool = false,
        fn onDone(transfer: *HttpClient.Transfer) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            self.finished = true;
        }
        fn onErr(ctx: *anyopaque, _: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.finished = true;
        }
        fn onShutdown(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.finished = true;
        }
    };
    var st: State = .{};
    var r = req;
    r.ctx = &st;
    r.notification = notification;
    r.done_callback = State.onDone;
    r.error_callback = State.onErr;
    r.shutdown_callback = State.onShutdown;
    try client.request(r, null);
    for (0..250) |_| {
        if (st.finished) break;
        _ = try client.tick(20);
    }
    _ = try client.tick(0);
    try testing.expect(st.finished);
}

test "zenith.net_hooks: captures scope-blocked, CORS-blocked, and failed requests in non-serve mode, skips internal/mutating, and clearNetworkLog resets api_requests" {
    var srv = TestHTTPServer.init(failCaptureTestHandler, 0);
    var wg: lp.WaitGroup = .{};
    wg.start();
    const srv_thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &srv, &wg });
    wg.wait();
    defer {
        srv.stop();
        srv_thread.join();
        srv.deinit();
    }
    const port = srv.listener.?.socket.address.getPort();

    var dead_srv = TestHTTPServer.init(failCaptureTestHandler, 0);
    var dead_wg: lp.WaitGroup = .{};
    dead_wg.start();
    const dead_thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &dead_srv, &dead_wg });
    dead_wg.wait();
    const dead_port = dead_srv.listener.?.socket.address.getPort();
    dead_srv.stop();
    dead_thread.join();
    dead_srv.deinit();

    const client = &testing.test_browser.http_client;
    const prev_ng = client.net_guard;
    const prev_serve = client.serve_mode;
    const prev_cors = client.obey_cors;
    defer {
        client.net_guard = prev_ng;
        client.serve_mode = prev_serve;
        client.obey_cors = prev_cors;
    }

    const ng = try net_guard_mod.NetGuard.init(testing.allocator, .{
        .scope_hosts = &.{"127.0.0.1"},
        .allow_private_ip = true,
        .allow_mutating = false,
    });
    defer ng.deinit();

    client.net_guard = ng;
    client.serve_mode = false;
    client.obey_cors = true;

    const notification = try Notification.init(testing.allocator);
    defer notification.deinit();
    try notification.register(.http_request_fail, ng, onRequestFail);
    defer notification.unregister(.http_request_fail, ng);

    try pumpRequestUntilDone(client, notification, .{
        .method = .GET,
        .url = "http://outside.invalid/api/leak",
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .resource_type = .fetch,
        .shutdown_callback = HttpClient.noopShutdown,
    });

    try pumpRequestUntilDone(client, notification, .{
        .method = .GET,
        .url = "http://outside.invalid/robots.txt",
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .resource_type = .fetch,
        .internal = true,
        .shutdown_callback = HttpClient.noopShutdown,
    });

    const cors_url = try std.fmt.allocPrintSentinel(testing.allocator, "http://127.0.0.1:{d}/cors-denied", .{port}, 0);
    defer testing.allocator.free(cors_url);
    try pumpRequestUntilDone(client, notification, .{
        .method = .GET,
        .url = cors_url,
        .origin = "http://other-origin.test",
        .credentials_mode = .omit,
        .request_mode = .cors,
        .resource_type = .fetch,
        .shutdown_callback = HttpClient.noopShutdown,
    });

    const dead_url = try std.fmt.allocPrintSentinel(testing.allocator, "http://127.0.0.1:{d}/down", .{dead_port}, 0);
    defer testing.allocator.free(dead_url);
    try pumpRequestUntilDone(client, notification, .{
        .method = .GET,
        .url = dead_url,
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .resource_type = .xhr,
        .shutdown_callback = HttpClient.noopShutdown,
    });

    const ok_url = try std.fmt.allocPrintSentinel(testing.allocator, "http://127.0.0.1:{d}/ok", .{port}, 0);
    defer testing.allocator.free(ok_url);
    try pumpRequestUntilDone(client, notification, .{
        .method = .POST,
        .url = ok_url,
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .navigate,
        .resource_type = .document,
        .shutdown_callback = HttpClient.noopShutdown,
    });

    try pumpRequestUntilDone(client, notification, .{
        .method = .GET,
        .url = ok_url,
        .origin = null,
        .credentials_mode = .omit,
        .request_mode = .no_cors,
        .resource_type = .fetch,
        .shutdown_callback = HttpClient.noopShutdown,
    });

    try testing.expectEqual(@as(usize, 1), ng.mutating_blocked.items.len);
    try testing.expectEqual(@as(usize, 4), ng.api_requests.items.len);

    try testing.expect(ng.api_requests.items[0].failed);
    try testing.expectString("net::ERR_BLOCKED_BY_CLIENT", ng.api_requests.items[0].error_text);
    try testing.expectEqual(@as(u16, 0), ng.api_requests.items[0].status);

    try testing.expect(ng.api_requests.items[1].failed);
    try testing.expect(std.mem.indexOf(u8, ng.api_requests.items[1].error_text, "CORS") != null);
    try testing.expectEqual(@as(u16, 0), ng.api_requests.items[1].status);
    try testing.expectString("", ng.api_requests.items[1].body_snippet);

    try testing.expect(ng.api_requests.items[2].failed);
    try testing.expectString("net::ERR_CONNECTION_REFUSED", ng.api_requests.items[2].error_text);

    var aw_fail: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw_fail.deinit();
    var jws_fail: std.json.Stringify = .{ .writer = &aw_fail.writer };
    try ng.api_requests.items[1].writeJson(testing.allocator, &jws_fail);
    const pf = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw_fail.written(), .{});
    defer pf.deinit();
    try testing.expectEqual(true, pf.value.object.get("failed").?.bool);
    try testing.expect(pf.value.object.get("error_text").?.string.len > 0);

    var aw_ok: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw_ok.deinit();
    var jws_ok: std.json.Stringify = .{ .writer = &aw_ok.writer };
    try ng.api_requests.items[3].writeJson(testing.allocator, &jws_ok);
    const po = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw_ok.written(), .{});
    defer po.deinit();
    try testing.expect(po.value.object.get("failed") == null);
    try testing.expect(po.value.object.get("error_text") == null);

    ng.clearNetworkLog();
    try testing.expectEqual(@as(usize, 0), ng.api_requests.items.len);
    try testing.expectEqual(@as(usize, 1), ng.mutating_blocked.items.len);
}

const Cookie = @import("../browser/webapi/storage/Cookie.zig");
const sys_net = @import("../sys/net.zig");

const RawHttpCapture = struct {
    buf: [4096]u8 = undefined,
    len: usize = 0,
    send_gzip: bool = false,
};

fn rawHttpCaptureServer(listen_sock: sys_net.socket_t, cap: *RawHttpCapture) void {
    const sock = sys_net.accept(listen_sock, null, null, 0) catch return;
    defer sys_net.close(sock);

    var total: usize = 0;
    while (total < cap.buf.len) {
        const n = std.posix.read(sock, cap.buf[total..]) catch break;
        if (n == 0) break;
        total += n;
        if (std.mem.find(u8, cap.buf[0..total], "\r\n\r\n") != null) break;
    }
    cap.len = total;

    if (cap.send_gzip) {
        const gzipped_hello_stealth = [_]u8{
            0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff,
            0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0xd7, 0x2d, 0x2e, 0x49, 0x4d,
            0xcc, 0x29, 0xc9, 0x00, 0x00, 0xbc, 0x07, 0x45, 0x4d, 0x0d,
            0x00, 0x00, 0x00,
        };
        const head =
            "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/html\r\n" ++
            "Content-Encoding: gzip\r\n" ++
            "Content-Length: 33\r\n" ++
            "Connection: close\r\n\r\n";
        _ = sys_net.write(sock, head) catch {};
        _ = sys_net.write(sock, &gzipped_hello_stealth) catch {};
    } else {
        const resp =
            "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/html\r\n" ++
            "Content-Length: 2\r\n" ++
            "Connection: close\r\n\r\nok";
        _ = sys_net.write(sock, resp) catch {};
    }
}

fn parseHeaderNamesFromRawRequest(allocator: std.mem.Allocator, raw: []const u8) !std.ArrayList([]const u8) {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);

    const head_end = std.mem.find(u8, raw, "\r\n\r\n") orelse raw.len;
    var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        try names.append(allocator, line[0..colon]);
    }
    return names;
}

fn findHeaderValueInRawRequest(raw: []const u8, target: []const u8) ?[]const u8 {
    const head_end = std.mem.find(u8, raw, "\r\n\r\n") orelse raw.len;
    var lines = std.mem.splitSequence(u8, raw[0..head_end], "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], target)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

const SavedClientIdentity = struct {
    client: *HttpClient,
    id: ?lp.zenith.identity.Profile,
    ng: ?*net_guard_mod.NetGuard,
    ua: ?[:0]const u8,
    al: ?lp.Config.HttpHeaders.AcceptLanguage,

    fn save(client: *HttpClient) SavedClientIdentity {
        const saved = SavedClientIdentity{
            .client = client,
            .id = client.zenith_identity,
            .ng = client.net_guard,
            .ua = client.user_agent_override,
            .al = client.accept_language_override,
        };
        client.user_agent_override = null;
        client.accept_language_override = null;
        return saved;
    }

    fn restore(self: SavedClientIdentity) void {
        self.client.clearUserAgentOverride();
        self.client.clearAcceptLanguageOverride();
        self.client.user_agent_override = self.ua;
        self.client.accept_language_override = self.al;
        self.client.zenith_identity = self.id;
        self.client.net_guard = self.ng;
    }
};

test "zenith.net_hooks: Sec-Ch-Ua* gated on trustworthy URLs, stripped on HTTPS->HTTP redirect, and Chrome nav headers attached" {
    const client = &testing.test_browser.http_client;
    const saved = SavedClientIdentity.save(client);
    defer saved.restore();

    const resolved = try lp.zenith.identity.resolve(.{});
    try lp.zenith.identity.applyToClient(resolved, client);
    client.net_guard = null;

    {
        const t = try client.newRequest(.{
            .method = .GET,
            .url = "http://example.com/",
            .origin = null,
            .credentials_mode = .include,
            .request_mode = .navigate,
            .resource_type = .document,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
        defer t.deinit();

        try testing.expectEqual(null, t.findRequestHeader("Sec-Ch-Ua"));
        try testing.expectEqual(null, t.findRequestHeader("Sec-Ch-Ua-Mobile"));
        try testing.expectEqual(null, t.findRequestHeader("Sec-Ch-Ua-Platform"));
        try testing.expectString("1", t.findRequestHeader("Upgrade-Insecure-Requests").?);
        try testing.expectString("u=0, i", t.findRequestHeader("Priority").?);
        try testing.expectString(
            "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7",
            t.findRequestHeader("Accept").?,
        );
    }

    {
        const t = try client.newRequest(.{
            .method = .GET,
            .url = "https://example.com/start",
            .origin = null,
            .credentials_mode = .include,
            .request_mode = .navigate,
            .resource_type = .document,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
        defer t.deinit();

        try testing.expect(t.findRequestHeader("Sec-Ch-Ua") != null);
        try testing.expectString("?0", t.findRequestHeader("Sec-Ch-Ua-Mobile").?);
        try testing.expectString("\"Linux\"", t.findRequestHeader("Sec-Ch-Ua-Platform").?);

        t.req.url = "http://example.com/downgrade";
        try onRedirect(t);
        try testing.expectEqual(null, t.findRequestHeader("Sec-Ch-Ua"));
        try testing.expectEqual(null, t.findRequestHeader("Sec-Ch-Ua-Mobile"));
        try testing.expectEqual(null, t.findRequestHeader("Sec-Ch-Ua-Platform"));

        t.req.url = "https://example.com/upgrade";
        try onRedirect(t);
        try testing.expect(t.findRequestHeader("Sec-Ch-Ua") != null);
        try testing.expectString("?0", t.findRequestHeader("Sec-Ch-Ua-Mobile").?);
        try testing.expectString("\"Linux\"", t.findRequestHeader("Sec-Ch-Ua-Platform").?);
    }

    const prio_cases = [_]struct { rtype: HttpClient.Request.ResourceType, mode: HttpClient.Request.RequestMode, expected: []const u8 }{
        .{ .rtype = .document, .mode = .navigate, .expected = "u=0, i" },
        .{ .rtype = .fetch, .mode = .cors, .expected = "u=1, i" },
        .{ .rtype = .xhr, .mode = .cors, .expected = "u=1, i" },
        .{ .rtype = .stylesheet, .mode = .no_cors, .expected = "u=0" },
        .{ .rtype = .script, .mode = .no_cors, .expected = "u=0" },
        .{ .rtype = .image, .mode = .no_cors, .expected = "u=4, i" },
    };
    for (prio_cases) |case| {
        const t = try client.newRequest(.{
            .method = .GET,
            .url = "https://example.com/res",
            .origin = "https://example.com",
            .credentials_mode = .same_origin,
            .request_mode = case.mode,
            .resource_type = case.rtype,
            .shutdown_callback = HttpClient.noopShutdown,
        }, null);
        defer t.deinit();
        try testing.expectString(case.expected, t.findRequestHeader("Priority").?);
        if (case.rtype != .document) {
            try testing.expectEqual(null, t.findRequestHeader("Upgrade-Insecure-Requests"));
        }
    }
}

test "zenith.net_hooks: loopback raw HTTP wire capture matches Chrome header order, ordered Cookie/Accept-Encoding, and gzip decoding" {
    const posix = std.posix;
    const listen_sock = try sys_net.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    defer sys_net.close(listen_sock);

    var addr: posix.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try sys_net.bind(listen_sock, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    try sys_net.listen(listen_sock, 4);
    const port = (try sys_net.boundAddress(listen_sock)).ip4.port;

    const client = &testing.test_browser.http_client;
    const saved = SavedClientIdentity.save(client);
    defer saved.restore();

    const resolved = try lp.zenith.identity.resolve(.{});
    try lp.zenith.identity.applyToClient(resolved, client);
    client.net_guard = null;

    const State = struct {
        done: bool = false,
        body: [64]u8 = undefined,
        body_len: usize = 0,
        fn onDone(transfer: *HttpClient.Transfer) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(transfer.req.ctx));
            const b = transfer.responseBody();
            self.body_len = @min(b.len, self.body.len);
            @memcpy(self.body[0..self.body_len], b[0..self.body_len]);
            self.done = true;
        }
        fn onErr(ctx: *anyopaque, _: anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.done = true;
        }
        fn onShutdown(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.done = true;
        }
    };

    {
        var cap: RawHttpCapture = .{ .send_gzip = true };
        const thread = try std.Thread.spawn(.{}, rawHttpCaptureServer, .{ listen_sock, &cap });

        var jar = Cookie.Jar.init(testing.allocator, null);
        defer jar.deinit();

        const url = try std.fmt.allocPrintSentinel(testing.allocator, "http://127.0.0.1:{d}/nav", .{port}, 0);
        defer testing.allocator.free(url);
        try jar.populateFromResponseInContext(url, "sid=abc123; Path=/", true);

        var st: State = .{};
        const t = try client.newRequest(.{
            .method = .GET,
            .url = url,
            .origin = null,
            .credentials_mode = .include,
            .request_mode = .navigate,
            .resource_type = .document,
            .ctx = &st,
            .done_callback = State.onDone,
            .error_callback = State.onErr,
            .shutdown_callback = State.onShutdown,
        }, null);
        t.cookie_jar = &jar;
        t.cookie_origin = .{ .url = url };
        try t.submit();

        for (0..250) |_| {
            if (st.done) break;
            _ = try client.tick(20);
        }
        _ = try client.tick(0);
        thread.join();

        try testing.expect(st.done);
        try testing.expectString("hello-stealth", st.body[0..st.body_len]);

        const raw = cap.buf[0..cap.len];
        var names = try parseHeaderNamesFromRawRequest(testing.allocator, raw);
        defer names.deinit(testing.allocator);

        const expected_order = [_][]const u8{
            "Host",
            "Sec-Ch-Ua",
            "Sec-Ch-Ua-Mobile",
            "Sec-Ch-Ua-Platform",
            "Upgrade-Insecure-Requests",
            "User-Agent",
            "Accept",
            "Sec-Fetch-Site",
            "Sec-Fetch-Mode",
            "Sec-Fetch-User",
            "Sec-Fetch-Dest",
            "Accept-Encoding",
            "Accept-Language",
            "Cookie",
            "Priority",
        };
        try testing.expectEqual(expected_order.len, names.items.len);
        for (expected_order, 0..) |exp, i| {
            try testing.expectString(exp, names.items[i]);
        }
        try testing.expectString("gzip, deflate", findHeaderValueInRawRequest(raw, "Accept-Encoding").?);
        try testing.expectString("gzip, deflate, br, zstd", acceptEncodingForUrl("https://example.com/"));
        try testing.expectString("gzip, deflate", acceptEncodingForUrl("http://example.com/"));
        try testing.expectString("sid=abc123", findHeaderValueInRawRequest(raw, "Cookie").?);
        try testing.expectString("u=0, i", findHeaderValueInRawRequest(raw, "Priority").?);
        try testing.expectString("1", findHeaderValueInRawRequest(raw, "Upgrade-Insecure-Requests").?);
    }

    {
        var cap: RawHttpCapture = .{ .send_gzip = false };
        const thread = try std.Thread.spawn(.{}, rawHttpCaptureServer, .{ listen_sock, &cap });

        const ng = try net_guard_mod.NetGuard.init(testing.allocator, .{
            .allow_private_ip = true,
            .resolve_map = &.{.{ .host = "plain.example", .port = port, .ip = "127.0.0.1" }},
        });
        defer ng.deinit();
        client.net_guard = ng;
        defer client.net_guard = null;

        const url = try std.fmt.allocPrintSentinel(testing.allocator, "http://plain.example:{d}/nav", .{port}, 0);
        defer testing.allocator.free(url);

        var st: State = .{};
        const t = try client.newRequest(.{
            .method = .GET,
            .url = url,
            .origin = null,
            .credentials_mode = .omit,
            .request_mode = .navigate,
            .resource_type = .document,
            .ctx = &st,
            .done_callback = State.onDone,
            .error_callback = State.onErr,
            .shutdown_callback = State.onShutdown,
        }, null);
        try t.submit();

        for (0..250) |_| {
            if (st.done) break;
            _ = try client.tick(20);
        }
        _ = try client.tick(0);
        thread.join();

        try testing.expect(st.done);
        try testing.expectString("ok", st.body[0..st.body_len]);

        const raw = cap.buf[0..cap.len];
        var names = try parseHeaderNamesFromRawRequest(testing.allocator, raw);
        defer names.deinit(testing.allocator);

        const expected_plain_order = [_][]const u8{
            "Host",
            "Upgrade-Insecure-Requests",
            "User-Agent",
            "Accept",
            "Accept-Encoding",
            "Accept-Language",
            "Priority",
        };
        try testing.expectEqual(expected_plain_order.len, names.items.len);
        for (expected_plain_order, 0..) |exp, i| {
            try testing.expectString(exp, names.items[i]);
        }
        try testing.expectEqual(null, findHeaderValueInRawRequest(raw, "Sec-Ch-Ua"));
        try testing.expectEqual(null, findHeaderValueInRawRequest(raw, "Sec-Ch-Ua-Mobile"));
        try testing.expectEqual(null, findHeaderValueInRawRequest(raw, "Sec-Ch-Ua-Platform"));
        try testing.expectEqual(null, findHeaderValueInRawRequest(raw, "Sec-Fetch-Site"));
    }
}

test "zenith.net_hooks: WebSocket upgrade headers omit Sec-Ch-Ua* on plaintext ws:// and include them on trustworthy ws/wss" {
    const posix = std.posix;
    const listen_sock = try sys_net.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    defer sys_net.close(listen_sock);

    var addr: posix.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try sys_net.bind(listen_sock, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    try sys_net.listen(listen_sock, 4);
    const port = (try sys_net.boundAddress(listen_sock)).ip4.port;

    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_ng = client.net_guard;
    defer {
        client.zenith_identity = prev_id;
        client.net_guard = prev_ng;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const resolved = try lp.zenith.identity.resolve(.{});
    try lp.zenith.identity.applyToClient(resolved, client);

    const ng = try net_guard_mod.NetGuard.init(testing.allocator, .{
        .allow_private_ip = true,
        .resolve_map = &.{.{ .host = "plain.example", .port = port, .ip = "127.0.0.1" }},
    });
    defer ng.deinit();
    client.net_guard = ng;

    const network = &testing.test_app.network;
    {
        var cap: RawHttpCapture = .{ .send_gzip = false };
        const thread = try std.Thread.spawn(.{}, rawHttpCaptureServer, .{ listen_sock, &cap });

        var conn = try http.Connection.init(network.certificates, network.config, null);
        defer conn.deinit();
        try onWsConfigureConn(client, &conn);
        defer onReleaseConn(client, &conn);

        const ws_url = try std.fmt.allocPrintSentinel(testing.allocator, "ws://plain.example:{d}/sock", .{port}, 0);
        defer testing.allocator.free(ws_url);
        const http_url = try std.fmt.allocPrintSentinel(testing.allocator, "http://plain.example:{d}/sock", .{port}, 0);
        defer testing.allocator.free(http_url);

        try conn.setURL(http_url);
        try conn.setTimeout(3000);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try addWebSocketBaselineHeaders(client, &conn, arena.allocator(), ws_url);
        try conn.commitHeaders();
        _ = try conn.perform();
        thread.join();

        const raw = cap.buf[0..cap.len];
        try testing.expectEqual(null, findHeaderValueInRawRequest(raw, "Sec-Ch-Ua"));
        try testing.expectEqual(null, findHeaderValueInRawRequest(raw, "Sec-Ch-Ua-Mobile"));
        try testing.expectEqual(null, findHeaderValueInRawRequest(raw, "Sec-Ch-Ua-Platform"));
        try testing.expect(findHeaderValueInRawRequest(raw, "User-Agent") != null);
        try testing.expect(findHeaderValueInRawRequest(raw, "Accept-Language") != null);
    }

    {
        var cap: RawHttpCapture = .{ .send_gzip = false };
        const thread = try std.Thread.spawn(.{}, rawHttpCaptureServer, .{ listen_sock, &cap });

        var conn = try http.Connection.init(network.certificates, network.config, null);
        defer conn.deinit();
        try onWsConfigureConn(client, &conn);
        defer onReleaseConn(client, &conn);

        const ws_url = try std.fmt.allocPrintSentinel(testing.allocator, "ws://127.0.0.1:{d}/sock", .{port}, 0);
        defer testing.allocator.free(ws_url);
        const http_url = try std.fmt.allocPrintSentinel(testing.allocator, "http://127.0.0.1:{d}/sock", .{port}, 0);
        defer testing.allocator.free(http_url);

        try conn.setURL(http_url);
        try conn.setTimeout(3000);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        try addWebSocketBaselineHeaders(client, &conn, arena.allocator(), ws_url);
        try conn.commitHeaders();
        _ = try conn.perform();
        thread.join();

        const raw = cap.buf[0..cap.len];
        try testing.expect(findHeaderValueInRawRequest(raw, "Sec-Ch-Ua") != null);
        try testing.expect(findHeaderValueInRawRequest(raw, "Sec-Ch-Ua-Mobile") != null);
        try testing.expect(findHeaderValueInRawRequest(raw, "Sec-Ch-Ua-Platform") != null);
    }
}

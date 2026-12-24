const std = @import("std");
const lp = @import("lightpanda");

const http = @import("../network/http.zig");
const IpFilter = @import("../network/IpFilter.zig");
const curl_c = @import("curl");
const libcurl = @import("../sys/libcurl.zig");
const sys_net = @import("../sys/net.zig");
const Mime = @import("../browser/Mime.zig");
const SafeString = @import("../server/cdp/SafeString.zig");
const response_rules_mod = @import("response_rules.zig");
const ResponseRules = response_rules_mod.ResponseRules;

const Allocator = std.mem.Allocator;

pub const MAX_BODY_SNIPPET: usize = 32 * 1024;
pub const MAX_POST_DATA: usize = 8192;
pub const MAX_API_REQUESTS: usize = 512;
pub const MAX_MUTATING_BLOCKED: usize = 512;
pub const MAX_CSP_HEADERS: usize = 64;
pub const MAX_WS_FRAMES: usize = 512;
pub const MAX_WS_FRAME_BYTES: usize = 8 * 1024;
const MAX_WS_BINARY_RAW_BYTES: usize = 6 * 1024;

/// Cloud metadata and hard bogon CIDRs blocked at socket layer even when
/// `allow_private_ip == true` (loopback / RFC1918 remain permitted).
pub const CLOUD_METADATA_BLOCK_CIDRS = "169.254.0.0/16,100.100.100.200/32,0.0.0.0/8,fe80::/10,fd00:ec2::254/128";

pub const ResolveEntry = struct {
    host: []const u8,
    port: u16,
    ip: []const u8,
};

pub const RuleAction = enum {
    stub,
    patch_json,
};

pub const Options = struct {
    resolve_map: []const ResolveEntry = &.{},
    scope_hosts: []const []const u8 = &.{},
    allow_private_ip: bool = false,
    allow_mutating: bool = true,
    proxy_url: ?[]const u8 = null,
    extra_headers: []const http.Header = &.{},
    header_origins: []const []const u8 = &.{},
    response_rules_json: ?[]const u8 = null,
};

pub const ApiRequest = struct {
    method: []const u8,
    url: []const u8,
    status: u16,
    content_type: []const u8,
    resource_type: []const u8,
    request_headers: []http.Header,
    response_headers: []http.Header,
    body_snippet: []const u8,
    post_data: []const u8,
    rule: ?RuleAction = null,
    failed: bool = false,
    error_text: []const u8 = "",

    pub fn deinit(self: *const ApiRequest, allocator: Allocator) void {
        allocator.free(self.method);
        allocator.free(self.url);
        allocator.free(self.content_type);
        allocator.free(self.resource_type);
        for (self.request_headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(self.request_headers);
        for (self.response_headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(self.response_headers);
        allocator.free(self.body_snippet);
        allocator.free(self.post_data);
        if (self.error_text.len > 0) allocator.free(self.error_text);
    }

    pub fn writeJson(self: *const ApiRequest, allocator: Allocator, jws: *std.json.Stringify) !void {
        try jws.beginObject();
        try jws.objectField("method");
        try jws.write(SafeString.wrap(self.method));
        try jws.objectField("url");
        try jws.write(SafeString.wrap(self.url));
        try jws.objectField("status");
        try jws.write(self.status);
        try jws.objectField("content_type");
        try jws.write(SafeString.wrap(self.content_type));
        try jws.objectField("resource_type");
        try jws.write(SafeString.wrap(self.resource_type));
        try jws.objectField("request_headers");
        try writeHeaderMapJson(allocator, self.request_headers, jws);
        try jws.objectField("response_headers");
        try writeHeaderMapJson(allocator, self.response_headers, jws);
        try jws.objectField("body_snippet");
        try jws.write(SafeString.wrap(self.body_snippet));
        try jws.objectField("post_data");
        try jws.write(SafeString.wrap(self.post_data));
        if (self.rule) |r| {
            try jws.objectField("rule");
            try jws.write(@tagName(r));
        }
        if (self.failed or self.error_text.len > 0) {
            try jws.objectField("failed");
            try jws.write(self.failed);
            try jws.objectField("error_text");
            try jws.write(SafeString.wrap(self.error_text));
        }
        try jws.endObject();
    }
};

pub const MutatingBlocked = struct {
    method: []const u8,
    url: []const u8,
    content_type: []const u8,
    headers: []http.Header,
    body_snippet: []const u8,
    source: []const u8,

    pub fn deinit(self: *const MutatingBlocked, allocator: Allocator) void {
        allocator.free(self.method);
        allocator.free(self.url);
        allocator.free(self.content_type);
        for (self.headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(self.headers);
        allocator.free(self.body_snippet);
        allocator.free(self.source);
    }

    pub fn writeJson(self: *const MutatingBlocked, allocator: Allocator, jws: *std.json.Stringify) !void {
        try jws.beginObject();
        try jws.objectField("method");
        try jws.write(SafeString.wrap(self.method));
        try jws.objectField("url");
        try jws.write(SafeString.wrap(self.url));
        try jws.objectField("content_type");
        try jws.write(SafeString.wrap(self.content_type));
        try jws.objectField("headers");
        try writeHeaderMapJson(allocator, self.headers, jws);
        try jws.objectField("body_snippet");
        try jws.write(SafeString.wrap(self.body_snippet));
        try jws.objectField("source");
        try jws.write(SafeString.wrap(self.source));
        try jws.endObject();
    }
};

pub const WsDirection = enum {
    send,
    recv,
};

pub const WsFrameType = enum {
    text,
    binary,
};

pub const WsFrame = struct {
    url: []const u8,
    direction: WsDirection,
    frame_type: WsFrameType,
    data: []const u8,
    truncated: bool,

    pub fn deinit(self: *const WsFrame, allocator: Allocator) void {
        allocator.free(self.url);
        allocator.free(self.data);
    }

    pub fn writeJson(self: *const WsFrame, jws: *std.json.Stringify) !void {
        try jws.beginObject();
        try jws.objectField("url");
        try jws.write(SafeString.wrap(self.url));
        try jws.objectField("direction");
        try jws.write(@tagName(self.direction));
        try jws.objectField("type");
        try jws.write(@tagName(self.frame_type));
        try jws.objectField("data");
        try jws.write(SafeString.wrap(self.data));
        try jws.objectField("truncated");
        try jws.write(self.truncated);
        try jws.endObject();
    }
};

var next_context_id: std.atomic.Value(u64) = .init(1);

pub const NetGuard = struct {
    allocator: Allocator,
    context_id: u64,
    ip_filter: IpFilter,
    allow_private_ip: bool,
    allow_mutating: bool,
    has_proxy: bool,
    scope_hosts: std.ArrayList([]const u8) = .empty,
    resolve_slist: ?*libcurl.CurlSList = null,
    dns_share: ?*http.DnsShare = null,
    extra_headers: std.ArrayList(http.Header) = .empty,
    header_origins: std.ArrayList([]const u8) = .empty,
    response_rules: ?ResponseRules = null,

    csp_headers: std.ArrayList([]const u8) = .empty,
    api_requests: std.ArrayList(ApiRequest) = .empty,
    mutating_blocked: std.ArrayList(MutatingBlocked) = .empty,
    ws_frames: std.ArrayList(WsFrame) = .empty,

    pub fn init(allocator: Allocator, opts: Options) !*NetGuard {
        const self = try allocator.create(NetGuard);
        errdefer allocator.destroy(self);

        const ip_filter = if (opts.allow_private_ip) blk: {
            const cidrs = try IpFilter.parseCidrList(allocator, CLOUD_METADATA_BLOCK_CIDRS);
            break :blk IpFilter.init(false, cidrs);
        } else IpFilter.init(true, null);

        self.* = .{
            .allocator = allocator,
            .context_id = next_context_id.fetchAdd(1, .monotonic),
            .ip_filter = ip_filter,
            .allow_private_ip = opts.allow_private_ip,
            .allow_mutating = opts.allow_mutating,
            .has_proxy = if (opts.proxy_url) |p| p.len > 0 else false,
        };
        errdefer self.deinitInner();

        for (opts.scope_hosts) |raw_host| {
            const norm = normalizeScopeHost(raw_host);
            if (norm.len == 0) return error.InvalidParams;
            try self.scope_hosts.append(allocator, try std.ascii.allocLowerString(allocator, norm));
        }

        if (opts.resolve_map.len > 0) {
            var slist: ?*libcurl.CurlSList = null;
            errdefer if (slist) |l| libcurl.curl_slist_free_all(l);

            for (opts.resolve_map) |entry| {
                if (entry.host.len == 0 or entry.ip.len == 0 or entry.port == 0) continue;
                const formatted = try formatResolveEntry(allocator, entry);
                defer allocator.free(formatted);
                const next = libcurl.curl_slist_append(slist, formatted.ptr) orelse return error.OutOfMemory;
                slist = next;
            }
            if (slist != null) {
                self.dns_share = try http.DnsShare.init(allocator);
                self.resolve_slist = slist;
            }
        }

        for (opts.extra_headers) |hdr| {
            if (!Mime.isHttpToken(hdr.name) or !Mime.isHttpHeaderValue(hdr.value)) continue;
            const name = try allocator.dupe(u8, hdr.name);
            errdefer allocator.free(name);
            const value = try allocator.dupe(u8, hdr.value);
            try self.extra_headers.append(allocator, .{ .name = name, .value = value });
        }

        for (opts.header_origins) |raw_origin| {
            var norm_buf: [512]u8 = undefined;
            const norm = normalizeOrigin(raw_origin, &norm_buf) orelse return error.InvalidParams;
            var dup = false;
            for (self.header_origins.items) |existing| {
                if (std.mem.eql(u8, existing, norm)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                try self.header_origins.append(allocator, try allocator.dupe(u8, norm));
            }
        }

        if (opts.response_rules_json) |rules_json| {
            self.response_rules = try ResponseRules.init(allocator, rules_json);
        }

        return self;
    }

    pub fn deinit(self: *NetGuard) void {
        const allocator = self.allocator;
        self.deinitInner();
        allocator.destroy(self);
    }

    fn deinitInner(self: *NetGuard) void {
        self.resetCapture();
        self.csp_headers.deinit(self.allocator);
        self.api_requests.deinit(self.allocator);
        self.mutating_blocked.deinit(self.allocator);
        self.ws_frames.deinit(self.allocator);

        for (self.scope_hosts.items) |h| self.allocator.free(h);
        self.scope_hosts.deinit(self.allocator);

        for (self.extra_headers.items) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.extra_headers.deinit(self.allocator);

        for (self.header_origins.items) |o| self.allocator.free(o);
        self.header_origins.deinit(self.allocator);

        if (self.resolve_slist) |list| {
            libcurl.curl_slist_free_all(list);
            self.resolve_slist = null;
        }
        if (self.dns_share) |share| {
            share.deinit(self.allocator);
            self.dns_share = null;
        }
        if (self.response_rules) |*rr| {
            rr.deinit();
            self.response_rules = null;
        }
        self.ip_filter.deinit(self.allocator);
    }

    pub fn clearNetworkLog(self: *NetGuard) void {
        for (self.api_requests.items) |*req| req.deinit(self.allocator);
        self.api_requests.clearRetainingCapacity();
    }

    pub fn resetCapture(self: *NetGuard) void {
        for (self.csp_headers.items) |h| self.allocator.free(h);
        self.csp_headers.clearRetainingCapacity();

        self.clearNetworkLog();

        for (self.mutating_blocked.items) |*m| m.deinit(self.allocator);
        self.mutating_blocked.clearRetainingCapacity();

        for (self.ws_frames.items) |*f| f.deinit(self.allocator);
        self.ws_frames.clearRetainingCapacity();
    }

    pub fn isMethodMutating(method: http.Method) bool {
        return !method.isSafe();
    }

    pub fn shouldBlockMutating(self: *const NetGuard, method: http.Method) bool {
        return !self.allow_mutating and isMethodMutating(method);
    }

    pub fn shouldBlockWsSend(self: *const NetGuard) bool {
        return !self.allow_mutating;
    }

    pub fn matchResponseRule(
        self: *const NetGuard,
        url: []const u8,
        method: http.Method,
        resource_type: lp.HttpClient.Request.ResourceType,
    ) ?*const response_rules_mod.Rule {
        const rr = &(self.response_rules orelse return null);
        return rr.match(url, @tagName(method), @tagName(resource_type));
    }

    pub fn shouldAttachExtraHeaders(self: *const NetGuard, url: []const u8) bool {
        if (self.extra_headers.items.len == 0) return false;
        if (self.header_origins.items.len == 0) return true;
        var norm_buf: [512]u8 = undefined;
        const origin = normalizeOrigin(url, &norm_buf) orelse return false;
        for (self.header_origins.items) |allowed| {
            if (std.mem.eql(u8, origin, allowed)) return true;
        }
        return false;
    }

    pub fn isHostInScope(self: *const NetGuard, url: []const u8) bool {
        if (self.scope_hosts.items.len == 0) return true;
        var host = extractAuthorityHost(url) orelse return false;
        host = std.mem.trimEnd(u8, host, ".");
        if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
            host = host[1 .. host.len - 1];
        }
        if (host.len == 0) return false;

        for (self.scope_hosts.items) |scope| {
            if (std.ascii.eqlIgnoreCase(host, scope)) return true;
            if (host.len > scope.len and
                host[host.len - scope.len - 1] == '.' and
                std.ascii.eqlIgnoreCase(host[host.len - scope.len ..], scope))
            {
                return true;
            }
        }
        return false;
    }

    /// Apply per-context curl transport guardrails (IpFilter, explicit proxy/NOPROXY
    /// isolation against ambient env vars, no libcurl redirects, isolated DnsShare
    /// + CURLOPT_RESOLVE) onto a connection before perform.
    pub fn configureConnection(self: *const NetGuard, conn: *http.Connection) !void {
        try conn.setFollowLocation(false);
        try libcurl.curl_easy_setopt(conn._easy, .opensocket_function, opensocketCallback);
        try libcurl.curl_easy_setopt(conn._easy, .opensocket_data, @constCast(&self.ip_filter));
        const noproxy: [:0]const u8 = if (self.has_proxy) "" else blk: {
            // Explicitly disable libcurl proxy lookup so ambient HTTP_PROXY /
            // HTTPS_PROXY / ALL_PROXY env vars cannot hijack direct contexts.
            try conn.setProxy("");
            break :blk "*";
        };
        if (curl_c.curl_easy_setopt(conn._easy, curl_c.CURLOPT_NOPROXY, @as(?[*]const u8, noproxy.ptr)) != curl_c.CURLE_OK) {
            return error.CurlSetOptFailed;
        }
        if (self.resolve_slist) |slist| {
            try libcurl.curl_easy_setopt(conn._easy, .resolve, slist);
            if (self.dns_share) |share| {
                try conn.setDnsShare(share);
            }
        }
    }

    fn opensocketCallback(
        clientp: ?*anyopaque,
        _: c_uint,
        addr: [*c]libcurl.CurlSockAddr,
    ) callconv(.c) libcurl.CurlSocket {
        const address: *libcurl.CurlSockAddr = @ptrCast(addr);
        const filter: *const IpFilter = @ptrCast(@alignCast(clientp orelse return libcurl.CURL_SOCKET_BAD));

        if (filter.isBlockedSockaddr(address)) {
            if (address.family == std.posix.AF.INET or address.family == std.posix.AF.INET6) {
                const ip = sys_net.addressFromSockaddr(@ptrCast(@alignCast(&address.addr)));
                lp.log.debug(.http, "blocked by IP filter", .{ .ip = ip });
            } else {
                lp.log.debug(.http, "blocked by IP filter", .{ .family = address.family });
            }
            return libcurl.CURL_SOCKET_BAD;
        }

        return sys_net.socket(
            @intCast(address.family),
            @intCast(address.socktype),
            @intCast(address.protocol),
        ) catch return libcurl.CURL_SOCKET_BAD;
    }

    /// Record a blocked mutating request (POST/PUT/DELETE/PATCH).
    pub fn recordMutatingBlocked(self: *NetGuard, transfer: *const lp.HttpClient.Transfer) void {
        if (self.mutating_blocked.items.len >= MAX_MUTATING_BLOCKED) return;
        self.recordMutatingBlockedInner(transfer) catch |err| {
            lp.log.warn(.http, "net_guard record mutating", .{ .err = err });
        };
    }

    fn recordMutatingBlockedInner(self: *NetGuard, transfer: *const lp.HttpClient.Transfer) !void {
        const method = try self.allocator.dupe(u8, @tagName(transfer.req.method));
        errdefer self.allocator.free(method);

        const url = try self.allocator.dupe(u8, transfer.req.url);
        errdefer self.allocator.free(url);

        const ct_raw = transfer.findRequestHeader("content-type") orelse "";
        const content_type = try self.allocator.dupe(u8, ct_raw);
        errdefer self.allocator.free(content_type);

        const headers = try cloneRequestHeaders(self.allocator, transfer.req_headers.items);
        errdefer freeHeaders(self.allocator, headers);

        const raw_body = transfer.req.body orelse "";
        const body_snippet = try self.allocator.dupe(u8, truncateSnippet(raw_body, MAX_BODY_SNIPPET));
        errdefer self.allocator.free(body_snippet);

        const source_str: []const u8 = switch (transfer.req.resource_type) {
            .fetch => "fetch",
            .xhr => "xhr",
            .document => "form",
            .beacon => "beacon",
            else => @tagName(transfer.req.resource_type),
        };
        const source = try self.allocator.dupe(u8, source_str);
        errdefer self.allocator.free(source);

        try self.mutating_blocked.append(self.allocator, .{
            .method = method,
            .url = url,
            .content_type = content_type,
            .headers = headers,
            .body_snippet = body_snippet,
            .source = source,
        });
    }

    /// Record a blocked outbound WebSocket application frame under allow_mutating=false.
    pub fn recordWsMutatingBlocked(
        self: *NetGuard,
        url: []const u8,
        frame_type: WsFrameType,
        payload: []const u8,
    ) void {
        if (self.mutating_blocked.items.len >= MAX_MUTATING_BLOCKED) return;
        self.recordWsMutatingBlockedInner(url, frame_type, payload) catch |err| {
            lp.log.warn(.websocket, "net_guard record ws mutating", .{ .err = err });
        };
    }

    fn recordWsMutatingBlockedInner(
        self: *NetGuard,
        url: []const u8,
        frame_type: WsFrameType,
        payload: []const u8,
    ) !void {
        const method = try self.allocator.dupe(u8, "WS_SEND");
        errdefer self.allocator.free(method);

        const owned_url = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(owned_url);

        const ct_str: []const u8 = switch (frame_type) {
            .text => "text/plain",
            .binary => "application/octet-stream",
        };
        const content_type = try self.allocator.dupe(u8, ct_str);
        errdefer self.allocator.free(content_type);

        const headers = try self.allocator.alloc(http.Header, 0);
        errdefer self.allocator.free(headers);

        const body_snippet: []u8 = switch (frame_type) {
            .text => try self.allocator.dupe(u8, truncateSnippet(payload, MAX_BODY_SNIPPET)),
            .binary => try encodeBase64Capped(self.allocator, payload, MAX_WS_BINARY_RAW_BYTES),
        };
        errdefer self.allocator.free(body_snippet);

        const source = try self.allocator.dupe(u8, "websocket");
        errdefer self.allocator.free(source);

        try self.mutating_blocked.append(self.allocator, .{
            .method = method,
            .url = owned_url,
            .content_type = content_type,
            .headers = headers,
            .body_snippet = body_snippet,
            .source = source,
        });
    }

    /// Record document CSP headers and XHR/Fetch/Script/Beacon API traffic.
    pub fn recordResponse(self: *NetGuard, transfer: *lp.HttpClient.Transfer, rule: ?RuleAction) void {
        if (transfer.req.internal) return;
        self.recordResponseInner(transfer, rule) catch |err| {
            lp.log.warn(.http, "net_guard record response", .{ .err = err });
        };
    }

    fn recordResponseInner(self: *NetGuard, transfer: *lp.HttpClient.Transfer, rule: ?RuleAction) !void {
        const rtype = transfer.req.resource_type;
        const res_headers = transfer.responseHeaders();

        if (rtype == .document) {
            for (res_headers) |hdr| {
                if (std.ascii.eqlIgnoreCase(hdr.name, "content-security-policy")) {
                    try self.appendCspHeader(hdr.value);
                }
            }
        }

        const ct_raw = transfer.contentType() orelse "";
        const should_capture = (rule != null) or switch (rtype) {
            .document, .xhr, .fetch, .script, .beacon, .eventsource, .worker => true,
            else => isInterestingContentType(ct_raw),
        };
        if (!should_capture) return;
        try self.appendCapturedTransfer(transfer, transfer.responseStatus() orelse 0, ct_raw, res_headers, transfer.res.buffer.items(), rule, false, "");
    }

    pub fn recordFailure(self: *NetGuard, transfer: *const lp.HttpClient.Transfer, error_text: []const u8) void {
        if (transfer.req.internal) return;
        self.appendCapturedTransfer(transfer, 0, "", &.{}, "", null, true, error_text) catch |err| {
            lp.log.warn(.http, "net_guard record failure", .{ .err = err });
        };
    }

    fn appendCapturedTransfer(
        self: *NetGuard,
        transfer: *const lp.HttpClient.Transfer,
        status: u16,
        ct_raw: []const u8,
        res_headers: []const http.Header,
        body: []const u8,
        rule: ?RuleAction,
        failed: bool,
        error_text: []const u8,
    ) !void {
        if (self.api_requests.items.len >= MAX_API_REQUESTS) return;
        const method = try self.allocator.dupe(u8, @tagName(transfer.req.method));
        errdefer self.allocator.free(method);
        const url = try self.allocator.dupe(u8, transfer.req.url);
        errdefer self.allocator.free(url);
        const content_type = try self.allocator.dupe(u8, ct_raw);
        errdefer self.allocator.free(content_type);
        const resource_type = try self.allocator.dupe(u8, resourceTypeName(transfer.req.resource_type));
        errdefer self.allocator.free(resource_type);
        const req_headers = try cloneRequestHeaders(self.allocator, transfer.req_headers.items);
        errdefer freeHeaders(self.allocator, req_headers);
        const resp_headers = try cloneHeaders(self.allocator, res_headers);
        errdefer freeHeaders(self.allocator, resp_headers);
        const body_snippet = try self.allocator.dupe(u8, truncateSnippet(body, MAX_BODY_SNIPPET));
        errdefer self.allocator.free(body_snippet);
        const post_data = try self.allocator.dupe(u8, truncateSnippet(transfer.req.body orelse "", MAX_POST_DATA));
        errdefer self.allocator.free(post_data);
        const owned_err = if (error_text.len > 0) try self.allocator.dupe(u8, truncateSnippet(error_text, 512)) else "";
        errdefer if (owned_err.len > 0) self.allocator.free(owned_err);

        try self.api_requests.append(self.allocator, .{
            .method = method,
            .url = url,
            .status = status,
            .content_type = content_type,
            .resource_type = resource_type,
            .request_headers = req_headers,
            .response_headers = resp_headers,
            .body_snippet = body_snippet,
            .post_data = post_data,
            .rule = rule,
            .failed = failed,
            .error_text = owned_err,
        });
    }

    pub fn appendCspHeader(self: *NetGuard, value: []const u8) !void {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.csp_headers.items.len >= MAX_CSP_HEADERS) return;
        for (self.csp_headers.items) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) return;
        }
        try self.csp_headers.append(self.allocator, try self.allocator.dupe(u8, trimmed));
    }

    /// Record a complete WebSocket text or binary message (bounded by MAX_WS_FRAMES
    /// and 8 KiB payload cap; binary payloads are base64-encoded).
    pub fn recordWsFrame(
        self: *NetGuard,
        url: []const u8,
        direction: WsDirection,
        frame_type: WsFrameType,
        payload: []const u8,
    ) void {
        if (self.ws_frames.items.len >= MAX_WS_FRAMES) return;
        self.recordWsFrameInner(url, direction, frame_type, payload) catch |err| {
            lp.log.warn(.websocket, "net_guard record ws frame", .{ .err = err });
        };
    }

    fn recordWsFrameInner(
        self: *NetGuard,
        url: []const u8,
        direction: WsDirection,
        frame_type: WsFrameType,
        payload: []const u8,
    ) !void {
        const owned_url = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(owned_url);

        var truncated = false;
        const owned_data: []u8 = switch (frame_type) {
            .text => blk: {
                truncated = payload.len > MAX_WS_FRAME_BYTES;
                break :blk try self.allocator.dupe(u8, truncateSnippet(payload, MAX_WS_FRAME_BYTES));
            },
            .binary => blk: {
                truncated = payload.len > MAX_WS_BINARY_RAW_BYTES;
                break :blk try encodeBase64Capped(self.allocator, payload, MAX_WS_BINARY_RAW_BYTES);
            },
        };
        errdefer self.allocator.free(owned_data);

        try self.ws_frames.append(self.allocator, .{
            .url = owned_url,
            .direction = direction,
            .frame_type = frame_type,
            .data = owned_data,
            .truncated = truncated,
        });
    }
};

fn resourceTypeName(rtype: lp.HttpClient.Request.ResourceType) []const u8 {
    return switch (rtype) {
        .document => "Document",
        .xhr => "xhr",
        .fetch => "fetch",
        .script => "script",
        .beacon => "beacon",
        .eventsource => "eventsource",
        .worker => "worker",
        else => @tagName(rtype),
    };
}

pub fn isInterestingContentType(content_type: []const u8) bool {
    if (content_type.len == 0) return false;
    return containsAsciiIgnoreCase(content_type, "json") or
        containsAsciiIgnoreCase(content_type, "xml") or
        containsAsciiIgnoreCase(content_type, "graphql");
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) {
            return true;
        }
    }
    return false;
}

fn encodeBase64Capped(allocator: Allocator, payload: []const u8, max_raw_bytes: usize) ![]u8 {
    const slice = if (payload.len > max_raw_bytes) payload[0..max_raw_bytes] else payload;
    const enc_len = std.base64.standard.Encoder.calcSize(slice.len);
    const buf = try allocator.alloc(u8, enc_len);
    _ = std.base64.standard.Encoder.encode(buf, slice);
    return buf;
}

/// Trim an authority slice at the first path/query/fragment/backslash/control
/// delimiter and strip optional single `userinfo@`, returning null on ambiguous
/// multi-`@` or empty authorities.
fn stripAuthorityUserinfo(after_scheme: []const u8) ?[]const u8 {
    var rest = after_scheme;
    if (std.mem.findAny(u8, rest, "/?#\\\x00\r\n\t ")) |end| {
        rest = rest[0..end];
    }
    if (std.mem.findScalar(u8, rest, '@')) |first_at| {
        const last_at = std.mem.findScalarLast(u8, rest, '@').?;
        if (first_at != last_at) return null;
        rest = rest[last_at + 1 ..];
    }
    return if (rest.len == 0) null else rest;
}

/// Extract the host portion (without port or userinfo) from a URL's authority,
/// stopping at `/`, `?`, `#`, `\`, or control/whitespace bytes and rejecting
/// ambiguous multi-`@` authorities.
fn extractAuthorityHost(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const sep = std.mem.find(u8, trimmed, "://") orelse return null;
    if (sep == 0) return null;

    const rest = stripAuthorityUserinfo(trimmed[sep + 3 ..]) orelse return null;

    if (rest[0] == '[') {
        const close = std.mem.findScalar(u8, rest, ']') orelse return null;
        if (close + 1 < rest.len) {
            if (rest[close + 1] != ':') return null;
            const port_str = rest[close + 2 ..];
            if (port_str.len == 0) return null;
            for (port_str) |c| {
                if (!std.ascii.isDigit(c)) return null;
            }
        }
        return rest[0 .. close + 1];
    }

    var host = rest;
    if (std.mem.findScalarLast(u8, rest, ':')) |colon| {
        const port_str = rest[colon + 1 ..];
        if (port_str.len == 0) return null;
        for (port_str) |c| {
            if (!std.ascii.isDigit(c)) return null;
        }
        host = rest[0..colon];
    }
    if (host.len == 0) return null;
    for (host) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '[' or c == ']' or c == ':' or c == '@') return null;
    }
    return host;
}

/// Normalize a URL or origin into canonical lowercase `scheme://host[:port]`
/// with standard ports (http:80, https:443) stripped.
pub fn normalizeOrigin(raw: []const u8, out_buf: []u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const sep = std.mem.find(u8, trimmed, "://") orelse return null;
    const scheme = trimmed[0..sep];
    if (scheme.len == 0) return null;

    const rest = stripAuthorityUserinfo(trimmed[sep + 3 ..]) orelse return null;

    var host: []const u8 = rest;
    var port_str: []const u8 = "";

    if (rest[0] == '[') {
        const close = std.mem.findScalar(u8, rest, ']') orelse return null;
        host = rest[0 .. close + 1];
        if (close + 1 < rest.len) {
            if (rest[close + 1] != ':') return null;
            port_str = rest[close + 2 ..];
        }
    } else if (std.mem.findScalarLast(u8, rest, ':')) |colon| {
        host = rest[0..colon];
        port_str = rest[colon + 1 ..];
    }
    if (host.len == 0) return null;

    var explicit_port: ?u16 = null;
    if (port_str.len > 0) {
        explicit_port = std.fmt.parseInt(u16, port_str, 10) catch return null;
    }

    const is_http = std.ascii.eqlIgnoreCase(scheme, "http");
    const is_https = std.ascii.eqlIgnoreCase(scheme, "https");
    const keep_port: ?u16 = if (explicit_port) |p| blk: {
        if ((is_http and p == 80) or (is_https and p == 443)) break :blk null;
        break :blk p;
    } else null;

    var pos: usize = 0;
    if (scheme.len + 3 + host.len + 6 > out_buf.len) return null;
    for (scheme) |c| {
        out_buf[pos] = std.ascii.toLower(c);
        pos += 1;
    }
    @memcpy(out_buf[pos .. pos + 3], "://");
    pos += 3;
    for (host) |c| {
        out_buf[pos] = std.ascii.toLower(c);
        pos += 1;
    }
    if (keep_port) |p| {
        const written = std.fmt.bufPrint(out_buf[pos..], ":{d}", .{p}) catch return null;
        pos += written.len;
    }
    return out_buf[0..pos];
}

pub fn formatResolveEntry(allocator: Allocator, entry: ResolveEntry) ![:0]const u8 {
    const is_ipv6 = std.mem.findScalar(u8, entry.ip, ':') != null and
        !(entry.ip.len >= 2 and entry.ip[0] == '[' and entry.ip[entry.ip.len - 1] == ']');
    if (is_ipv6) {
        return std.fmt.allocPrintSentinel(allocator, "{s}:{d}:[{s}]", .{ entry.host, entry.port, entry.ip }, 0);
    }
    return std.fmt.allocPrintSentinel(allocator, "{s}:{d}:{s}", .{ entry.host, entry.port, entry.ip }, 0);
}

fn normalizeScopeHost(raw: []const u8) []const u8 {
    var s = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.find(u8, s, "://")) |idx| {
        s = s[idx + 3 ..];
    }
    s = stripAuthorityUserinfo(s) orelse return "";
    if (std.mem.startsWith(u8, s, "*.")) {
        s = s[2..];
    } else if (std.mem.startsWith(u8, s, ".")) {
        s = s[1..];
    }
    if (s.len > 0 and s[0] == '[') {
        if (std.mem.findScalar(u8, s, ']')) |end| {
            s = s[1..end];
        } else {
            return "";
        }
    } else if (std.mem.findScalarLast(u8, s, ':')) |colon| {
        const after = s[colon + 1 ..];
        if (after.len > 0) {
            var all_digits = true;
            for (after) |c| {
                if (!std.ascii.isDigit(c)) {
                    all_digits = false;
                    break;
                }
            }
            if (all_digits) s = s[0..colon];
        }
    }
    return std.mem.trimEnd(u8, s, ".");
}

pub fn truncateSnippet(data: []const u8, max_bytes: usize) []const u8 {
    if (data.len <= max_bytes) return data;
    var end = max_bytes;
    var back: usize = 0;
    while (back < 3 and end > 0 and (data[end] & 0xC0) == 0x80) : (back += 1) {
        end -= 1;
    }
    if (end == 0) return data[0..max_bytes];
    return data[0..end];
}

fn cloneRequestHeaders(allocator: Allocator, src: []const lp.HttpClient.Transfer.RequestHeader) ![]http.Header {
    const out = try allocator.alloc(http.Header, src.len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(out);
    }
    for (src) |h| {
        const name = try allocator.dupe(u8, h.name);
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, h.value);
        out[count] = .{ .name = name, .value = value };
        count += 1;
    }
    return out;
}

fn cloneHeaders(allocator: Allocator, src: []const http.Header) ![]http.Header {
    const out = try allocator.alloc(http.Header, src.len);
    var count: usize = 0;
    errdefer {
        for (out[0..count]) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(out);
    }
    for (src) |h| {
        const name = try allocator.dupe(u8, h.name);
        errdefer allocator.free(name);
        const value = try allocator.dupe(u8, h.value);
        out[count] = .{ .name = name, .value = value };
        count += 1;
    }
    return out;
}

fn freeHeaders(allocator: Allocator, headers: []http.Header) void {
    for (headers) |h| {
        allocator.free(h.name);
        allocator.free(h.value);
    }
    allocator.free(headers);
}

pub fn writeHeaderMapJson(allocator: Allocator, headers: []const http.Header, jws: *std.json.Stringify) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var map: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    for (headers) |hdr| {
        const lower_name = try std.ascii.allocLowerString(a, hdr.name);
        const gop = try map.getOrPut(a, lower_name);
        if (gop.found_existing) {
            gop.value_ptr.* = try std.mem.join(a, "\n", &.{ gop.value_ptr.*, hdr.value });
        } else {
            gop.value_ptr.* = hdr.value;
        }
    }

    try jws.beginObject();
    var it = map.iterator();
    while (it.next()) |entry| {
        try SafeString.writeObjectField(jws, entry.key_ptr.*);
        try jws.write(SafeString.wrap(entry.value_ptr.*));
    }
    try jws.endObject();
}

const testing = @import("../testing.zig");

test "zenith.net_guard: scope_hosts exact and subdomain matching" {
    const ng = try NetGuard.init(testing.allocator, .{
        .scope_hosts = &.{ "example.com", "*.internal.test:8443" },
    });
    defer ng.deinit();

    try testing.expect(ng.isHostInScope("https://example.com/a"));
    try testing.expect(ng.isHostInScope("https://api.example.com:8080/v1"));
    try testing.expect(ng.isHostInScope("http://sub.a.example.com/"));
    try testing.expect(ng.isHostInScope("https://app.internal.test/"));
    try testing.expect(ng.isHostInScope("https://internal.test/"));

    try testing.expect(!ng.isHostInScope("https://notexample.com/"));
    try testing.expect(!ng.isHostInScope("https://evil-example.com/"));
    try testing.expect(!ng.isHostInScope("https://attacker.org/"));
}

test "zenith.net_guard: empty scope_hosts allows all hosts" {
    const ng = try NetGuard.init(testing.allocator, .{});
    defer ng.deinit();
    try testing.expect(ng.isHostInScope("https://anything.example.org/path"));
}

test "zenith.net_guard: mutating method blocking policy" {
    const ro = try NetGuard.init(testing.allocator, .{ .allow_mutating = false });
    defer ro.deinit();

    for (std.meta.tags(http.Method)) |m| {
        try testing.expectEqual(!m.isSafe(), NetGuard.isMethodMutating(m));
        try testing.expectEqual(!m.isSafe(), ro.shouldBlockMutating(m));
    }
    try testing.expect(!ro.shouldBlockMutating(.GET));
    try testing.expect(!ro.shouldBlockMutating(.HEAD));
    try testing.expect(!ro.shouldBlockMutating(.OPTIONS));
    try testing.expect(ro.shouldBlockMutating(.POST));
    try testing.expect(ro.shouldBlockMutating(.PUT));
    try testing.expect(ro.shouldBlockMutating(.DELETE));
    try testing.expect(ro.shouldBlockMutating(.PATCH));
    try testing.expect(ro.shouldBlockMutating(.PROPFIND));
    try testing.expect(ro.shouldBlockWsSend());

    ro.recordWsMutatingBlocked("ws://app.test/ws", .text, "mutate");
    ro.recordWsMutatingBlocked("ws://app.test/ws", .binary, &.{ 0xde, 0xad });
    try testing.expectEqual(@as(usize, 2), ro.mutating_blocked.items.len);
    try testing.expectString("WS_SEND", ro.mutating_blocked.items[0].method);
    try testing.expectString("websocket", ro.mutating_blocked.items[0].source);
    try testing.expectString("mutate", ro.mutating_blocked.items[0].body_snippet);
    try testing.expectString("3q0=", ro.mutating_blocked.items[1].body_snippet);

    const rw = try NetGuard.init(testing.allocator, .{ .allow_mutating = true });
    defer rw.deinit();
    try testing.expect(ro.context_id != 0 and rw.context_id != 0 and ro.context_id != rw.context_id);
    for (std.meta.tags(http.Method)) |m| {
        try testing.expect(!rw.shouldBlockMutating(m));
    }
    try testing.expect(!rw.shouldBlockWsSend());
}

test "zenith.net_guard: defaults to allow_mutating=true and toggles read-only live" {
    const ng = try NetGuard.init(testing.allocator, .{});
    defer ng.deinit();

    try testing.expect(ng.allow_mutating);
    try testing.expect(!ng.shouldBlockMutating(.POST));
    try testing.expect(!ng.shouldBlockMutating(.PROPFIND));
    try testing.expect(!ng.shouldBlockWsSend());

    ng.allow_mutating = false;
    try testing.expect(ng.shouldBlockMutating(.POST));
    try testing.expect(ng.shouldBlockMutating(.PROPFIND));
    try testing.expect(ng.shouldBlockWsSend());
    try testing.expect(!ng.shouldBlockMutating(.GET));

    ng.allow_mutating = true;
    try testing.expect(!ng.shouldBlockMutating(.POST));
    try testing.expect(!ng.shouldBlockWsSend());
}

fn expectFilterBlocked(filter: *const IpFilter, ip: []const u8) bool {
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

test "zenith.net_guard: private IP filter policy blocks metadata/bogons even when allow_private_ip=true" {
    const blocked = try NetGuard.init(testing.allocator, .{ .allow_private_ip = false });
    defer blocked.deinit();
    try testing.expect(blocked.ip_filter.block_private);
    try testing.expect(expectFilterBlocked(&blocked.ip_filter, "127.0.0.1"));
    try testing.expect(expectFilterBlocked(&blocked.ip_filter, "169.254.169.254"));
    try testing.expect(expectFilterBlocked(&blocked.ip_filter, "100.100.100.200"));
    try testing.expect(expectFilterBlocked(&blocked.ip_filter, "fd00:ec2::254"));

    const allowed = try NetGuard.init(testing.allocator, .{ .allow_private_ip = true });
    defer allowed.deinit();
    try testing.expect(!allowed.ip_filter.block_private);
    // Loopback & RFC1918 allowed for internal scanning
    try testing.expect(!expectFilterBlocked(&allowed.ip_filter, "127.0.0.1"));
    try testing.expect(!expectFilterBlocked(&allowed.ip_filter, "10.0.0.1"));
    try testing.expect(!expectFilterBlocked(&allowed.ip_filter, "192.168.1.10"));
    try testing.expect(!expectFilterBlocked(&allowed.ip_filter, "::1"));
    // Cloud metadata & hard bogon CIDRs remain unconditionally blocked
    try testing.expect(expectFilterBlocked(&allowed.ip_filter, "169.254.169.254"));
    try testing.expect(expectFilterBlocked(&allowed.ip_filter, "169.254.0.1"));
    try testing.expect(expectFilterBlocked(&allowed.ip_filter, "100.100.100.200"));
    try testing.expect(expectFilterBlocked(&allowed.ip_filter, "0.0.0.0"));
    try testing.expect(expectFilterBlocked(&allowed.ip_filter, "fe80::1"));
    try testing.expect(expectFilterBlocked(&allowed.ip_filter, "fd00:ec2::254"));
}

test "zenith.net_guard: header_origins isolates extra_headers by normalized origin" {
    const hdrs = [_]http.Header{.{ .name = "Authorization", .value = "Bearer tok" }};
    const scoped = try NetGuard.init(testing.allocator, .{
        .extra_headers = &hdrs,
        .header_origins = &.{ "HTTPS://App.Example.COM:443/path", "http://127.0.0.1:8080" },
    });
    defer scoped.deinit();

    try testing.expect(scoped.shouldAttachExtraHeaders("https://app.example.com/api/me"));
    try testing.expect(scoped.shouldAttachExtraHeaders("https://APP.EXAMPLE.COM:443/v2"));
    try testing.expect(scoped.shouldAttachExtraHeaders("http://127.0.0.1:8080/login"));
    try testing.expect(!scoped.shouldAttachExtraHeaders("http://app.example.com/api/me"));
    try testing.expect(!scoped.shouldAttachExtraHeaders("https://app.example.com:8443/api/me"));
    try testing.expect(!scoped.shouldAttachExtraHeaders("https://cdn.thirdparty.test/app.js"));

    const unscoped = try NetGuard.init(testing.allocator, .{
        .extra_headers = &hdrs,
    });
    defer unscoped.deinit();
    try testing.expect(unscoped.shouldAttachExtraHeaders("https://anywhere.test/"));
}

test "zenith.net_guard: interesting content types and ApiRequest post_data JSON" {
    try testing.expect(isInterestingContentType("application/json; charset=utf-8"));
    try testing.expect(isInterestingContentType("application/vnd.api+JSON"));
    try testing.expect(isInterestingContentType("application/xml"));
    try testing.expect(isInterestingContentType("application/graphql-response+json"));
    try testing.expect(!isInterestingContentType("text/html; charset=utf-8"));
    try testing.expect(!isInterestingContentType("image/png"));

    const req = ApiRequest{
        .method = try testing.allocator.dupe(u8, "POST"),
        .url = try testing.allocator.dupe(u8, "https://api.example.test/graphql"),
        .status = 200,
        .content_type = try testing.allocator.dupe(u8, "application/json"),
        .resource_type = try testing.allocator.dupe(u8, "fetch"),
        .request_headers = try testing.allocator.alloc(http.Header, 0),
        .response_headers = try testing.allocator.alloc(http.Header, 0),
        .body_snippet = try testing.allocator.dupe(u8, "{\"ok\":true}"),
        .post_data = try testing.allocator.dupe(u8, "{\"op\":\"getUser\"}"),
    };
    defer req.deinit(testing.allocator);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try req.writeJson(testing.allocator, &jws);

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    try testing.expectString("{\"op\":\"getUser\"}", parsed.value.object.get("post_data").?.string);
}

test "zenith.net_guard: resolve_map formats IPv4 and IPv6 and builds isolated DnsShare" {
    const v4 = try formatResolveEntry(testing.allocator, .{ .host = "vhost.test", .port = 443, .ip = "127.0.0.1" });
    defer testing.allocator.free(v4);
    try testing.expectString("vhost.test:443:127.0.0.1", v4);

    const v6 = try formatResolveEntry(testing.allocator, .{ .host = "vhost6.test", .port = 443, .ip = "::1" });
    defer testing.allocator.free(v6);
    try testing.expectString("vhost6.test:443:[::1]", v6);

    const ng = try NetGuard.init(testing.allocator, .{
        .resolve_map = &.{.{ .host = "vhost.test", .port = 8080, .ip = "127.0.0.1" }},
        .allow_private_ip = true,
    });
    defer ng.deinit();

    try testing.expect(ng.resolve_slist != null);
    try testing.expect(ng.dns_share != null);
}

test "zenith.net_guard: CSP deduplication and snippet truncation" {
    const ng = try NetGuard.init(testing.allocator, .{});
    defer ng.deinit();

    try ng.appendCspHeader("default-src 'self'");
    try ng.appendCspHeader("default-src 'self'");
    try ng.appendCspHeader("script-src 'nonce-abc'");
    try testing.expectEqual(2, ng.csp_headers.items.len);

    const big = "abcdefghij";
    try testing.expectString("abcde", truncateSnippet(big, 5));
    try testing.expectString(big, truncateSnippet(big, 100));
}

test "zenith.net_guard: configureConnection tracks explicit proxy vs ambient env-proxy disable" {
    const direct = try NetGuard.init(testing.allocator, .{});
    defer direct.deinit();
    try testing.expect(!direct.has_proxy);

    const proxied = try NetGuard.init(testing.allocator, .{ .proxy_url = "http://127.0.0.1:8080" });
    defer proxied.deinit();
    try testing.expect(proxied.has_proxy);
}

test "zenith.net_guard: response_rules matching, invalid JSON error, and ApiRequest rule serialization" {
    try testing.expectError(error.InvalidResponseRules, NetGuard.init(testing.allocator, .{
        .response_rules_json = "[{\"url_pattern\":\"*\",\"action\":\"bad\"}]",
    }));

    const ng = try NetGuard.init(testing.allocator, .{
        .response_rules_json = "[{\"url_pattern\":\"*/api/login\",\"methods\":[\"POST\"],\"action\":\"stub\",\"body\":{\"code\":0}}]",
    });
    defer ng.deinit();

    const hit = ng.matchResponseRule("https://app.test/api/login", .POST, .fetch);
    try testing.expect(hit != null and hit.?.action == .stub);
    try testing.expect(ng.matchResponseRule("https://app.test/api/login", .GET, .fetch) == null);
    try testing.expect(ng.matchResponseRule("https://app.test/api/login", .POST, .document) == null);

    const tagged = ApiRequest{
        .method = try testing.allocator.dupe(u8, "POST"),
        .url = try testing.allocator.dupe(u8, "https://app.test/api/login"),
        .status = 200,
        .content_type = try testing.allocator.dupe(u8, "application/json"),
        .resource_type = try testing.allocator.dupe(u8, "fetch"),
        .request_headers = try testing.allocator.alloc(http.Header, 0),
        .response_headers = try testing.allocator.alloc(http.Header, 0),
        .body_snippet = try testing.allocator.dupe(u8, "{\"code\":0}"),
        .post_data = try testing.allocator.dupe(u8, ""),
        .rule = .stub,
    };
    defer tagged.deinit(testing.allocator);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try tagged.writeJson(testing.allocator, &jws);

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    try testing.expectString("stub", parsed.value.object.get("rule").?.string);

    const untagged = ApiRequest{
        .method = try testing.allocator.dupe(u8, "GET"),
        .url = try testing.allocator.dupe(u8, "https://app.test/plain"),
        .status = 200,
        .content_type = try testing.allocator.dupe(u8, "text/plain"),
        .resource_type = try testing.allocator.dupe(u8, "fetch"),
        .request_headers = try testing.allocator.alloc(http.Header, 0),
        .response_headers = try testing.allocator.alloc(http.Header, 0),
        .body_snippet = try testing.allocator.dupe(u8, "hello"),
        .post_data = try testing.allocator.dupe(u8, ""),
    };
    defer untagged.deinit(testing.allocator);

    var aw2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw2.deinit();
    var jws2: std.json.Stringify = .{ .writer = &aw2.writer };
    try untagged.writeJson(testing.allocator, &jws2);

    const parsed2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw2.written(), .{});
    defer parsed2.deinit();
    try testing.expect(parsed2.value.object.get("rule") == null);
}

test "zenith.net_guard: ws_frames records text/binary, truncates at 8 KiB, and enforces 512 cap" {
    const ng = try NetGuard.init(testing.allocator, .{});
    defer ng.deinit();

    ng.recordWsFrame("ws://app.test/ws", .send, .text, "ping");
    ng.recordWsFrame("ws://app.test/ws", .recv, .binary, &.{ 0xde, 0xad, 0xbe, 0xef });

    const long_text = try testing.allocator.alloc(u8, MAX_WS_FRAME_BYTES + 128);
    defer testing.allocator.free(long_text);
    @memset(long_text, 'a');
    ng.recordWsFrame("ws://app.test/ws", .recv, .text, long_text);

    const long_bin = try testing.allocator.alloc(u8, MAX_WS_BINARY_RAW_BYTES + 32);
    defer testing.allocator.free(long_bin);
    @memset(long_bin, 0x55);
    ng.recordWsFrame("ws://app.test/ws", .send, .binary, long_bin);

    try testing.expectEqual(@as(usize, 4), ng.ws_frames.items.len);
    try testing.expectString("ping", ng.ws_frames.items[0].data);
    try testing.expect(!ng.ws_frames.items[0].truncated);
    try testing.expectString("3q2+7w==", ng.ws_frames.items[1].data);
    try testing.expect(!ng.ws_frames.items[1].truncated);
    try testing.expectEqual(MAX_WS_FRAME_BYTES, ng.ws_frames.items[2].data.len);
    try testing.expect(ng.ws_frames.items[2].truncated);
    try testing.expectEqual(MAX_WS_FRAME_BYTES, ng.ws_frames.items[3].data.len);
    try testing.expect(ng.ws_frames.items[3].truncated);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try ng.ws_frames.items[1].writeJson(&jws);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    try testing.expectString("ws://app.test/ws", parsed.value.object.get("url").?.string);
    try testing.expectString("recv", parsed.value.object.get("direction").?.string);
    try testing.expectString("binary", parsed.value.object.get("type").?.string);
    try testing.expectString("3q2+7w==", parsed.value.object.get("data").?.string);
    try testing.expectEqual(false, parsed.value.object.get("truncated").?.bool);

    for (0..MAX_WS_FRAMES + 10) |_| {
        ng.recordWsFrame("ws://app.test/ws", .send, .text, "x");
    }
    try testing.expectEqual(MAX_WS_FRAMES, ng.ws_frames.items.len);
}

test "zenith.net_guard: generative C2 scope_hosts and normalizeOrigin authority boundary (seed=0x5EEDC22026, cases=512)" {
    const seed: u64 = 0x5EEDC22026;
    const case_count: usize = 512;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    // Verify normalizeScopeHost strips scheme, userinfo, port, path, query, fragment, backslash, trailing dot.
    const ng_norm = try NetGuard.init(testing.allocator, .{
        .scope_hosts = &.{
            "https://user:pass@App.Example.Test:8443/path?x=1#frag",
            "*.sub.scope.test.?q=1",
            "[2001:db8::1]:8443",
        },
    });
    defer ng_norm.deinit();

    try testing.expect(ng_norm.isHostInScope("https://app.example.test/"));
    try testing.expect(ng_norm.isHostInScope("https://api.app.example.test./"));
    try testing.expect(ng_norm.isHostInScope("https://sub.scope.test/"));
    try testing.expect(ng_norm.isHostInScope("https://a.sub.scope.test:443/"));
    try testing.expect(ng_norm.isHostInScope("http://[2001:db8::1]:9000/"));
    try testing.expect(!ng_norm.isHostInScope("https://evil.test\\.app.example.test/"));
    try testing.expect(!ng_norm.isHostInScope("https://evil.test\\@app.example.test/"));
    try testing.expect(!ng_norm.isHostInScope("https://app.example.test@evil.test/"));
    try testing.expect(!ng_norm.isHostInScope("https://user@evil.test@app.example.test/"));
    try testing.expect(!ng_norm.isHostInScope("https://user@app.example.test@evil.test/"));

    // Verify normalizeOrigin rejects backslash authority confusion.
    var obuf: [512]u8 = undefined;
    try testing.expectString("http://evil.test", normalizeOrigin("http://evil.test\\@app.example.test/", &obuf).?);
    try testing.expectString("http://evil.test", normalizeOrigin("http://evil.test\\.app.example.test/", &obuf).?);

    // Generative fuzzing across 512 randomized authority shapes:
    // Every generated out-of-scope authority must be rejected; every valid in-scope authority must be accepted.
    const ng = try NetGuard.init(testing.allocator, .{
        .scope_hosts = &.{"target.test"},
    });
    defer ng.deinit();

    const schemes = [_][]const u8{ "http", "https", "HTTP", "ws", "wss" };
    const ports = [_][]const u8{ "", ":80", ":443", ":8080", ":8443" };
    const tails = [_][]const u8{ "", "/", "/a?b=1", "/@target.test", "?x=target.test", "#target.test" };
    const in_hosts = [_][]const u8{ "target.test", "TARGET.TEST", "target.test.", "api.target.test", "a.b.Target.Test." };
    const evil_hosts = [_][]const u8{
        "evil.test",
        "nottarget.test",
        "evil-target.test",
        "target.test.evil.com",
        "127.0.0.1",
        "[::1]",
    };

    var url_buf: [512]u8 = undefined;
    for (0..case_count) |i| {
        const scheme = schemes[rng.uintLessThan(usize, schemes.len)];
        const port = ports[rng.uintLessThan(usize, ports.len)];
        const tail = tails[rng.uintLessThan(usize, tails.len)];
        const kind = i % 6;
        switch (kind) {
            0 => {
                // Valid in-scope host
                const h = in_hosts[rng.uintLessThan(usize, in_hosts.len)];
                const u = try std.fmt.bufPrint(&url_buf, "{s}://{s}{s}{s}", .{ scheme, h, port, tail });
                try testing.expect(ng.isHostInScope(u));
            },
            1 => {
                // Plain out-of-scope host
                const h = evil_hosts[rng.uintLessThan(usize, evil_hosts.len)];
                const u = try std.fmt.bufPrint(&url_buf, "{s}://{s}{s}{s}", .{ scheme, h, port, tail });
                try testing.expect(!ng.isHostInScope(u));
            },
            2 => {
                // Backslash confusion: evil.test\.target.test or evil.test\@target.test
                const h = evil_hosts[rng.uintLessThan(usize, evil_hosts.len)];
                const sep: []const u8 = if (rng.boolean()) "\\." else "\\@";
                const u = try std.fmt.bufPrint(&url_buf, "{s}://{s}{s}target.test{s}{s}", .{ scheme, h, sep, port, tail });
                try testing.expect(!ng.isHostInScope(u));
            },
            3 => {
                // Userinfo confusion: target.test@evil.test
                const h = evil_hosts[rng.uintLessThan(usize, evil_hosts.len)];
                const u = try std.fmt.bufPrint(&url_buf, "{s}://target.test@{s}{s}{s}", .{ scheme, h, port, tail });
                try testing.expect(!ng.isHostInScope(u));
            },
            4 => {
                // Double-@ ambiguity: user@evil.test@target.test must be rejected as malformed authority
                const h = evil_hosts[rng.uintLessThan(usize, evil_hosts.len)];
                const u = try std.fmt.bufPrint(&url_buf, "{s}://u@{s}@target.test{s}{s}", .{ scheme, h, port, tail });
                try testing.expect(!ng.isHostInScope(u));
            },
            5 => {
                // Single userinfo with in-scope host: user:pass@sub.target.test (valid RFC 3986)
                const h = in_hosts[rng.uintLessThan(usize, in_hosts.len)];
                const u = try std.fmt.bufPrint(&url_buf, "{s}://user:pass@{s}{s}{s}", .{ scheme, h, port, tail });
                try testing.expect(ng.isHostInScope(u));
            },
            else => unreachable,
        }
    }
}

test "zenith.net_guard: CorsStore context_id isolates credentialed and non-credentialed grants" {
    const CorsStore = @import("../network/CorsStore.zig");
    var store = CorsStore.init(testing.allocator, 16);
    defer store.deinit();

    const ng1 = try NetGuard.init(testing.allocator, .{});
    defer ng1.deinit();
    const ng2 = try NetGuard.init(testing.allocator, .{});
    defer ng2.deinit();

    // Put a credentialed grant under ctx1 (covers both credentials=true and credentials=false for ctx1).
    try store.put(.{
        .context_id = ng1.context_id,
        .origin = "http://iso.test:8080",
        .target = "http://api.iso.test:8080/data",
        .credentials = true,
    }, .{
        .methods_wildcard = false,
        .methods = std.EnumSet(http.Method).initOne(.GET),
        .headers_wildcard = false,
        .headers = &.{"x-custom"},
        .expires_at = std.math.maxInt(u64),
    });

    try testing.expect(try store.coversRequest(testing.allocator, .{
        .context_id = ng1.context_id,
        .origin = "http://iso.test:8080",
        .target = "http://api.iso.test:8080/data",
        .credentials = true,
    }, .GET, &.{"x-custom"}));
    try testing.expect(try store.coversRequest(testing.allocator, .{
        .context_id = ng1.context_id,
        .origin = "http://iso.test:8080",
        .target = "http://api.iso.test:8080/data",
        .credentials = false,
    }, .GET, &.{"x-custom"}));

    // ctx2 must miss on BOTH credentials=true and credentials=false (cred_key fallback).
    try testing.expect(!try store.coversRequest(testing.allocator, .{
        .context_id = ng2.context_id,
        .origin = "http://iso.test:8080",
        .target = "http://api.iso.test:8080/data",
        .credentials = true,
    }, .GET, &.{"x-custom"}));
    try testing.expect(!try store.coversRequest(testing.allocator, .{
        .context_id = ng2.context_id,
        .origin = "http://iso.test:8080",
        .target = "http://api.iso.test:8080/data",
        .credentials = false,
    }, .GET, &.{"x-custom"}));
}

test "zenith.net_guard: invalid scope_hosts and header_origins return InvalidParams instead of failing open" {
    const hdrs = [_]http.Header{.{ .name = "Authorization", .value = "Bearer secret" }};

    const bad_scopes = [_][]const []const u8{
        &.{"[2001:db8::1"},
        &.{"https://u@a@app.test"},
        &.{""},
        &.{ "app.test", "https://u@a@app.test" },
    };
    for (bad_scopes) |hosts| {
        if (NetGuard.init(testing.allocator, .{ .scope_hosts = hosts })) |ng| {
            defer ng.deinit();
            try testing.expect(!ng.isHostInScope("http://evil.test/"));
            return error.TestExpectedError;
        } else |err| {
            try testing.expectEqual(error.InvalidParams, err);
        }
    }

    const bad_origins = [_][]const []const u8{
        &.{"https://u@a@app.test"},
        &.{"[2001:db8::1"},
        &.{""},
        &.{ "https://app.test", "not-an-origin" },
    };
    for (bad_origins) |origins| {
        if (NetGuard.init(testing.allocator, .{ .extra_headers = &hdrs, .header_origins = origins })) |ng| {
            defer ng.deinit();
            try testing.expect(!ng.shouldAttachExtraHeaders("http://evil.test/"));
            return error.TestExpectedError;
        } else |err| {
            try testing.expectEqual(error.InvalidParams, err);
        }
    }
}

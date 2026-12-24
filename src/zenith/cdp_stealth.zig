const std = @import("std");
const builtin = @import("builtin");
const js = @import("../browser/js/js.zig");
const v8 = js.v8;
const Inspector = @import("../browser/js/Inspector.zig");
const DOMException = @import("../browser/webapi/DOMException.zig");
const HttpClient = @import("../network/HttpClient.zig");
const Mime = @import("../browser/Mime.zig");
const identity = @import("identity.zig");

const Allocator = std.mem.Allocator;

pub const protocol_version = "1.3";
pub const chrome_product = "Chrome/" ++ identity.default_chrome_version;
pub const revision = "@9e6ded5ac1ff5e38d930ae52bd9aec09bd1a68e4";
pub const js_version = "15.5.35.13";
pub const webkit_version = "537.36 (" ++ revision ++ ")";

/// Host-platform Chrome UA matching real Chrome's reduced UA so CDP clients
/// select the host OS shortcut modifiers (Meta+A on macOS, Ctrl+A elsewhere)
/// while leaking zero Lightpanda tokens.
pub const default_user_agent: [:0]const u8 = "Mozilla/5.0 (" ++ switch (builtin.os.tag) {
    .macos => "Macintosh; Intel Mac OS X 10_15_7",
    .windows => "Windows NT 10.0; Win64; x64",
    else => "X11; Linux x86_64",
} ++ ") AppleWebKit/537.36 (KHTML, like Gecko) Chrome/" ++ identity.default_chrome_version ++ " Safari/537.36";

pub const UserAgentBrandVersion = identity.BrandVersion;

pub const UserAgentMetadata = struct {
    brands: ?[]const UserAgentBrandVersion = null,
    fullVersionList: ?[]const UserAgentBrandVersion = null,
    fullVersion: ?[]const u8 = null,
    platform: ?[]const u8 = null,
    platformVersion: ?[]const u8 = null,
    architecture: ?[]const u8 = null,
    model: ?[]const u8 = null,
    mobile: ?bool = null,
    bitness: ?[]const u8 = null,
    wow64: ?bool = null,
    formFactors: ?[]const []const u8 = null,
};

pub const UserAgentOverrideOptions = struct {
    user_agent: []const u8,
    platform: ?[]const u8 = null,
    user_agent_metadata: ?UserAgentMetadata = null,
};

/// Build the HTTP response for `GET /json/version` synchronized with
/// `Browser.getVersion` and zero Lightpanda identity tokens.
pub fn buildJSONVersionResponse(allocator: Allocator, ws_url: []const u8) ![]const u8 {
    const body_format =
        "{{" ++
        "\"Browser\": \"" ++ chrome_product ++ "\", " ++
        "\"Protocol-Version\": \"" ++ protocol_version ++ "\", " ++
        "\"User-Agent\": \"" ++ default_user_agent ++ "\", " ++
        "\"V8-Version\": \"" ++ js_version ++ "\", " ++
        "\"WebKit-Version\": \"" ++ webkit_version ++ "\", " ++
        "\"webSocketDebuggerUrl\": {f}" ++
        "}}";
    const url = std.json.fmt(ws_url, .{});
    const body_len = std.fmt.count(body_format, .{url});

    const response_format =
        "HTTP/1.1 200 OK\r\n" ++
        "Content-Length: {d}\r\n" ++
        "Content-Type: application/json; charset=UTF-8\r\n\r\n" ++
        body_format;
    return try allocator.print(response_format, .{ body_len, url });
}

/// Mount Zenith's default Chrome identity onto a CDP `serve` HttpClient so
/// every connection starts with full Chrome navigator/Client-Hints/WebGL/Screen
/// consistency without allocating a per-connection UA override.
pub fn attachDefaultIdentity(client: *HttpClient) void {
    const base_ua = client.network.config.userAgent() orelse default_user_agent;
    client.zenith_identity = identity.deriveProfile(base_ua, false);
}

/// Provide the static host-platform Chrome UA as the default for CDP `serve`
/// clients that have an attached `zenith_identity` and no explicit override.
pub fn defaultUserAgent(client: *const HttpClient) ?[:0]const u8 {
    if (!client.serve_mode or client.zenith_identity == null) return null;
    if (client.network.config.userAgent() != null) return null;
    return default_user_agent;
}

fn checkOptHeader(v: ?[]const u8) error{InvalidHeaderValue}!void {
    if (v) |s| {
        if (!Mime.isHttpHeaderValue(s)) return error.InvalidHeaderValue;
    }
}

fn checkBrandList(list: ?[]const UserAgentBrandVersion) error{InvalidHeaderValue}!void {
    if (list) |items| {
        for (items) |b| {
            if (!Mime.isHttpHeaderValue(b.brand) or !Mime.isHttpHeaderValue(b.version)) {
                return error.InvalidHeaderValue;
            }
        }
    }
}

/// Validate `Emulation.setUserAgentOverride` extra fields before mutating state.
pub fn validateUserAgentOverride(opts: UserAgentOverrideOptions) error{InvalidHeaderValue}!void {
    try checkOptHeader(opts.platform);
    if (opts.user_agent_metadata) |meta| {
        try checkOptHeader(meta.platform);
        try checkOptHeader(meta.platformVersion);
        try checkOptHeader(meta.architecture);
        try checkOptHeader(meta.model);
        try checkOptHeader(meta.bitness);
        try checkOptHeader(meta.fullVersion);
        try checkBrandList(meta.brands);
        try checkBrandList(meta.fullVersionList);
        if (meta.formFactors) |factors| {
            for (factors) |f| {
                if (!Mime.isHttpHeaderValue(f)) return error.InvalidHeaderValue;
            }
        }
    }
}

/// Apply `Emulation.setUserAgentOverride` (and `Network.setUserAgentOverride`)
/// to `client`, recomputing `zenith_identity` and applying explicit `platform`
/// and `userAgentMetadata` fields. An empty `user_agent` restores default Chrome
/// identity cleanly instead of leaving stale or null identity state.
pub fn applyUserAgentOverride(client: *HttpClient, opts: UserAgentOverrideOptions) !void {
    try validateUserAgentOverride(opts);

    const mobile_hint = if (opts.user_agent_metadata) |m| (m.mobile orelse false) else false;
    var profile = if (opts.user_agent.len == 0)
        identity.deriveProfile(client.network.config.userAgent() orelse default_user_agent, mobile_hint)
    else
        identity.deriveProfile(opts.user_agent, mobile_hint);

    if (opts.platform) |nav_platform| {
        if (nav_platform.len > 0) {
            profile.setNavPlatform(nav_platform);
        }
    }

    if (opts.user_agent_metadata) |meta| {
        if (meta.mobile) |m| profile.mobile = m;
        if (meta.wow64) |w| profile.wow64 = w;
        if (meta.platform) |p| {
            if (p.len > 0) profile.setUaPlatform(p);
        }
        if (meta.platformVersion) |v| profile.setPlatformVersion(v);
        if (meta.architecture) |v| profile.setArchitecture(v);
        if (meta.bitness) |v| profile.setBitness(v);
        if (meta.model) |v| profile.setModel(v);
        if (meta.fullVersion) |v| profile.setFullVersion(v);
        if (meta.brands) |brands| {
            if (brands.len > 0) profile.setCustomBrands(brands);
        }
        if (meta.fullVersionList) |list| {
            if (list.len > 0) profile.setCustomFullVersions(list);
        }
        if (meta.formFactors) |factors| {
            if (factors.len > 0) profile.setCustomFormFactors(factors);
        }
    }

    if (opts.user_agent.len == 0) {
        client.clearUserAgentOverride();
    } else {
        try client.setUserAgentOverride(opts.user_agent);
    }
    client.zenith_identity = profile;
}

threadlocal var error_desc_buf: [512]u8 = @splat(0);

/// Return `"error"` subtype for native Error objects and DOMExceptions so V8's
/// ValueMirror uses our side-effect-free description hook instead of reading
/// `err.stack` or invoking `Error.prepareStackTrace`.
pub fn inspectorValueSubtype(c_value: *const v8.Value) ?[*:0]const u8 {
    if (v8.v8__Value__IsNativeError(c_value)) {
        return "error";
    }
    if (Inspector.getTaggedOpaque(c_value)) |tao| {
        if (tao.is(DOMException)) {
            return "error";
        }
    }
    return null;
}

/// Produce a side-effect-free error description (`"Name: message"` or `"Name"`)
/// using only internal constructor names and own data properties. Never reads
/// `.stack`, never invokes JS getters, and never triggers `Error.prepareStackTrace`.
pub fn inspectorDescriptionForValueSubtype(
    v8_context: *const v8.Context,
    c_value: *const v8.Value,
) ?[*:0]const u8 {
    if (Inspector.getTaggedOpaque(c_value)) |tao| {
        if (tao.as(DOMException)) |de| {
            return formatErrorDescription(de.getName(), de._custom_message orelse "");
        }
    }
    if (!v8.v8__Value__IsNativeError(c_value)) {
        return null;
    }

    const isolate = v8.v8__Isolate__GetCurrent() orelse return formatErrorDescription("Error", "");
    var hs: v8.HandleScope = undefined;
    v8.v8__HandleScope__CONSTRUCT(&hs, isolate);
    defer v8.v8__HandleScope__DESTRUCT(&hs);

    var try_catch: v8.TryCatch = undefined;
    v8.v8__TryCatch__CONSTRUCT(&try_catch, isolate);
    defer v8.v8__TryCatch__DESTRUCT(&try_catch);

    const obj: *const v8.Object = @ptrCast(c_value);

    var name_buf: [128]u8 = undefined;
    var name: []const u8 = "Error";
    if (ownDataString(isolate, v8_context, obj, "name", &name_buf)) |own_name| {
        if (own_name.len > 0) {
            name = own_name;
        }
    } else if (v8.v8__Object__GetConstructorName(obj)) |ctor| {
        const n = v8.v8__String__WriteUtf8(ctor, isolate, &name_buf, name_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
        if (n > 0) {
            name = name_buf[0..n];
        }
    }

    var msg_buf: [360]u8 = undefined;
    const msg = ownDataString(isolate, v8_context, obj, "message", &msg_buf) orelse "";
    return formatErrorDescription(name, msg);
}

fn formatErrorDescription(name: []const u8, message: []const u8) [*:0]const u8 {
    const cap = error_desc_buf.len - 1;
    var pos: usize = 0;

    const name_len = @min(name.len, cap);
    @memcpy(error_desc_buf[0..name_len], name[0..name_len]);
    pos = name_len;

    if (message.len > 0 and pos + 2 < cap) {
        error_desc_buf[pos] = ':';
        error_desc_buf[pos + 1] = ' ';
        pos += 2;
        const msg_len = @min(message.len, cap - pos);
        @memcpy(error_desc_buf[pos .. pos + msg_len], message[0..msg_len]);
        pos += msg_len;
    }
    error_desc_buf[pos] = 0;
    return error_desc_buf[0..pos :0].ptr;
}

fn ownDataString(
    isolate: *v8.Isolate,
    v8_context: *const v8.Context,
    obj: *const v8.Object,
    key: []const u8,
    out: []u8,
) ?[]const u8 {
    const key_handle = v8.v8__String__NewFromUtf8(isolate, key.ptr, v8.kNormal, @intCast(key.len)) orelse return null;
    const descriptor = v8.v8__Object__GetOwnPropertyDescriptor(obj, v8_context, key_handle) orelse return null;
    if (!v8.v8__Value__IsObject(descriptor)) return null;

    const value_key = v8.v8__String__NewFromUtf8(isolate, "value", v8.kNormal, 5) orelse return null;
    var has: v8.MaybeBool = undefined;
    v8.v8__Object__HasOwnProperty(@ptrCast(descriptor), v8_context, value_key, &has);
    if (!has.has_value or !has.value) return null;

    const val = v8.v8__Object__Get(@ptrCast(descriptor), v8_context, value_key) orelse return null;
    if (!v8.v8__Value__IsString(val)) return null;

    const n = v8.v8__String__WriteUtf8(@ptrCast(val), isolate, out.ptr, out.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
    return out[0..n];
}

const testing = @import("../testing.zig");
const cdp_testing = @import("../server/cdp/testing.zig");
const server_http = @import("../server/http.zig");

fn lastEventParams(ctx: *cdp_testing.TestContext, method: []const u8) !std.json.ObjectMap {
    var last: ?std.json.ObjectMap = null;
    var i: usize = 0;
    while (try ctx.getSentMessage(i)) |msg| : (i += 1) {
        if (msg != .object) continue;
        const m = msg.object.get("method") orelse continue;
        if (m == .string and std.mem.eql(u8, m.string, method)) {
            last = msg.object.get("params").?.object;
        }
    }
    return last orelse error.EventNotSent;
}

test "zenith.cdp_stealth: Runtime.enable blocks err.stack and Error.prepareStackTrace side channels" {
    testing.silenceLog(&.{.js});

    var ctx = try cdp_testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-ST1", .url = "hi.html", .target_id = "FID-0000000ST1".* });
    try ctx.processMessage(.{ .id = 1, .method = "Runtime.enable" });
    try ctx.expectSentResult(null, .{ .id = 1 });

    const frame = (try cdp_testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    _ = try ls.local.exec(
        \\globalThis.stackHit = false;
        \\globalThis.probeErr = new Error('probe');
        \\Object.defineProperty(globalThis.probeErr, 'stack', {
        \\    get() { globalThis.stackHit = true; return 'leaked'; },
        \\    configurable: true,
        \\});
        \\console.log(globalThis.probeErr);
    , null);
    try testing.expectEqual(false, (try ls.local.exec("globalThis.stackHit", null)).toBool());

    const console_params = try lastEventParams(&ctx, "Runtime.consoleAPICalled");
    const err_arg = console_params.get("args").?.array.items[0].object;
    try testing.expectString("object", err_arg.get("type").?.string);
    try testing.expectString("error", err_arg.get("subtype").?.string);
    try testing.expectString("Error", err_arg.get("className").?.string);
    try testing.expectString("Error: probe", err_arg.get("description").?.string);
    const err_object_id = err_arg.get("objectId").?.string;
    try testing.expect(err_object_id.len > 0);

    try ctx.processMessage(.{
        .id = 2,
        .method = "Runtime.getProperties",
        .params = .{ .objectId = err_object_id, .ownProperties = true },
    });
    try testing.expectEqual(false, (try ls.local.exec("globalThis.stackHit", null)).toBool());

    try ctx.processMessage(.{
        .id = 3,
        .method = "Runtime.evaluate",
        .params = .{ .expression = "globalThis.probeErr" },
    });
    try ctx.expectSentResult(.{
        .result = .{ .type = "object", .subtype = "error", .className = "Error", .description = "Error: probe" },
    }, .{ .id = 3 });
    try testing.expectEqual(false, (try ls.local.exec("globalThis.stackHit", null)).toBool());

    testing.expectLog(&.{.page_error});
    _ = try ls.local.exec(
        \\globalThis.prepHit = false;
        \\Error.prepareStackTrace = () => { globalThis.prepHit = true; return ''; };
        \\class CustomErr extends Error {}
        \\const sub = new CustomErr('sub-probe');
        \\Object.defineProperty(sub, 'stack', { get() { globalThis.prepHit = true; return ''; } });
        \\console.log(new Error('probe2'));
        \\console.debug(sub);
        \\console.error(new Error('err-probe'));
        \\reportError(new TypeError('uncaught-probe'));
    , null);
    try testing.expectEqual(false, (try ls.local.exec("globalThis.prepHit", null)).toBool());
    try ctx.expectSentEvent("Runtime.exceptionThrown", .{
        .exceptionDetails = .{
            .exception = .{ .type = "object", .subtype = "error", .className = "TypeError", .description = "TypeError: uncaught-probe" },
        },
    }, .{});

    _ = try ls.local.exec(
        \\globalThis.getterHit = false;
        \\const trapped = new Error('ok');
        \\Object.defineProperty(trapped, 'name', { get() { globalThis.getterHit = true; return 'X'; } });
        \\Object.defineProperty(trapped, 'message', { get() { globalThis.getterHit = true; return 'Y'; } });
        \\const protoErr = Object.create(Error.prototype);
        \\Object.defineProperty(protoErr, 'stack', { get() { globalThis.getterHit = true; return 'Z'; } });
        \\console.log({ get a() { globalThis.getterHit = true; return 1; } }, trapped, protoErr);
    , null);
    try testing.expectEqual(false, (try ls.local.exec("globalThis.getterHit", null)).toBool());

    _ = try ls.local.exec(
        \\globalThis.domStackHit = false;
        \\const domErr = new DOMException('dom-probe', 'AbortError');
        \\Object.defineProperty(domErr, 'stack', {
        \\    get() { globalThis.domStackHit = true; return 'dom-leaked'; },
        \\    configurable: true,
        \\});
        \\console.log(domErr, document.createElement('div'));
    , null);
    try testing.expectEqual(false, (try ls.local.exec("globalThis.domStackHit", null)).toBool());
    const dom_params = try lastEventParams(&ctx, "Runtime.consoleAPICalled");
    const dom_args = dom_params.get("args").?.array.items;
    try testing.expectString("error", dom_args[0].object.get("subtype").?.string);
    try testing.expectString("DOMException", dom_args[0].object.get("className").?.string);
    try testing.expectString("AbortError: dom-probe", dom_args[0].object.get("description").?.string);
    try testing.expect(dom_args[0].object.get("objectId").?.string.len > 0);
    try testing.expectString("node", dom_args[1].object.get("subtype").?.string);
    try testing.expectString("HTMLDivElement", dom_args[1].object.get("className").?.string);
    try testing.expect(dom_args[1].object.get("objectId").?.string.len > 0);
}

test "zenith.cdp_stealth: CDP serve mounts default Chrome identity without Lightpanda leakage" {
    var ctx = try cdp_testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-ST2", .url = "hi.html", .target_id = "FID-0000000ST2".* });
    const frame = (try cdp_testing.firstTarget(bc)).mainFrame() orelse unreachable;
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const ua = try (try ls.local.exec("navigator.userAgent", null)).toStringSlice();
    try testing.expect(std.mem.find(u8, ua, "Chrome/" ++ identity.default_chrome_version) != null);
    try testing.expect(std.ascii.findIgnoreCase(ua, "lightpanda") == null);

    try testing.expectEqual(true, (try ls.local.exec(
        \\navigator.vendor === 'Google Inc.' &&
        \\navigator.pdfViewerEnabled === true &&
        \\navigator.plugins.length === 5 &&
        \\typeof window.chrome === 'object' &&
        \\typeof window.chrome.csi === 'function' &&
        \\navigator.userAgentData.brands.some(b => b.brand === 'Google Chrome' && b.version === '159') &&
        \\!navigator.userAgentData.brands.some(b => /lightpanda/i.test(b.brand))
    , null)).toBool());

    const expected_platform: []const u8 = switch (builtin.os.tag) {
        .macos => "MacIntel",
        .windows => "Win32",
        else => "Linux x86_64",
    };
    try testing.expectString(expected_platform, try (try ls.local.exec("navigator.platform", null)).toStringSlice());
}

test "zenith.cdp_stealth: /json/version and Browser.getVersion report synchronized Chrome identity" {
    const res = try server_http.buildJSONVersionResponse(testing.test_app, "ws://127.0.0.1:9222/");
    defer testing.test_app.allocator.free(res);

    try testing.expect(std.ascii.findIgnoreCase(res, "lightpanda") == null);
    const body_start = std.mem.find(u8, res, "\r\n\r\n").? + 4;
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, res[body_start..], .{});
    defer parsed.deinit();
    const obj = parsed.value.object;

    try testing.expectString(chrome_product, obj.get("Browser").?.string);
    try testing.expectString(protocol_version, obj.get("Protocol-Version").?.string);
    try testing.expectString(default_user_agent, obj.get("User-Agent").?.string);
    try testing.expectString(js_version, obj.get("V8-Version").?.string);
    try testing.expectString("ws://127.0.0.1:9222/", obj.get("webSocketDebuggerUrl").?.string);

    var ctx = try cdp_testing.context();
    defer ctx.deinit();
    try ctx.processMessage(.{ .id = 10, .method = "Browser.getVersion" });
    try ctx.expectSentResult(.{
        .protocolVersion = protocol_version,
        .product = obj.get("Browser").?.string,
        .userAgent = obj.get("User-Agent").?.string,
        .jsVersion = obj.get("V8-Version").?.string,
    }, .{ .id = 10 });
}

test "zenith.cdp_stealth: Emulation.setUserAgentOverride syncs zenith_identity, platform, and userAgentMetadata" {
    var ctx = try cdp_testing.context();
    defer ctx.deinit();

    const bc = try ctx.loadBrowserContext(.{ .id = "BID-ST3", .url = "hi.html", .target_id = "FID-0000000ST3".* });
    const frame = (try cdp_testing.firstTarget(bc)).mainFrame() orelse unreachable;

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();

        const win_ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.7103.49 Safari/537.36";
        try ctx.processMessage(.{
            .id = 1,
            .method = "Emulation.setUserAgentOverride",
            .params = .{
                .userAgent = win_ua,
                .acceptLanguage = "en-GB,en;q=0.9",
                .platform = "Win32",
                .userAgentMetadata = .{
                    .brands = &.{
                        .{ .brand = "Chromium", .version = "136" },
                        .{ .brand = "Google Chrome", .version = "136" },
                        .{ .brand = "Not.A/Brand", .version = "99" },
                    },
                    .fullVersionList = &.{
                        .{ .brand = "Chromium", .version = "136.0.7103.49" },
                        .{ .brand = "Google Chrome", .version = "136.0.7103.49" },
                        .{ .brand = "Not.A/Brand", .version = "99.0.0.0" },
                    },
                    .fullVersion = "136.0.7103.49",
                    .platform = "Windows",
                    .platformVersion = "15.0.0",
                    .architecture = "x86",
                    .model = "",
                    .mobile = false,
                    .bitness = "64",
                    .wow64 = false,
                    .formFactors = &.{"Desktop"},
                },
            },
        });
        try ctx.expectSentResult(null, .{ .id = 1 });

        try testing.expectString(win_ua, try (try ls.local.exec("navigator.userAgent", null)).toStringSlice());
        try testing.expectString("Win32", try (try ls.local.exec("navigator.platform", null)).toStringSlice());
        try testing.expectString("Windows", try (try ls.local.exec("navigator.userAgentData.platform", null)).toStringSlice());
        try testing.expectEqual(false, (try ls.local.exec("navigator.userAgentData.mobile", null)).toBool());

        _ = try ls.local.exec(
            \\globalThis.hi = null;
            \\navigator.userAgentData.getHighEntropyValues([
            \\    'architecture', 'bitness', 'model', 'platformVersion',
            \\    'uaFullVersion', 'fullVersionList', 'wow64', 'formFactors'
            \\]).then(v => { globalThis.hi = v; });
        , null);
        ls.local.runMicrotasks();
        try testing.expectEqual(true, (try ls.local.exec(
            \\globalThis.hi !== null &&
            \\globalThis.hi.architecture === 'x86' &&
            \\globalThis.hi.bitness === '64' &&
            \\globalThis.hi.platformVersion === '15.0.0' &&
            \\globalThis.hi.uaFullVersion === '136.0.7103.49' &&
            \\globalThis.hi.wow64 === false &&
            \\globalThis.hi.formFactors[0] === 'Desktop' &&
            \\globalThis.hi.fullVersionList.length === 3 &&
            \\globalThis.hi.fullVersionList[1].brand === 'Google Chrome' &&
            \\globalThis.hi.fullVersionList[1].version === '136.0.7103.49'
        , null)).toBool());

        const id = &(ctx.cdp().browser.http_client.zenith_identity orelse return error.MissingIdentity);
        try testing.expectString("\"Windows\"", id.secChUaPlatform());
        try testing.expectString("\"Chromium\";v=\"136\", \"Google Chrome\";v=\"136\", \"Not.A/Brand\";v=\"99\"", id.secChUa());

        try ctx.processMessage(.{
            .id = 2,
            .method = "Emulation.setUserAgentOverride",
            .params = .{
                .userAgent = "CustomBot/1.0",
                .userAgentMetadata = .{ .platform = "Win\r\nX-Injected: 1" },
            },
        });
        try ctx.expectSentError(-32602, "User agent metadata contains invalid header characters", .{ .id = 2 });
        try testing.expectString(win_ua, ctx.cdp().browser.http_client.getUserAgent());

        try ctx.processMessage(.{
            .id = 3,
            .method = "Emulation.setUserAgentOverride",
            .params = .{ .userAgent = "" },
        });
        try ctx.expectSentResult(null, .{ .id = 3 });
        try testing.expectString(default_user_agent, try (try ls.local.exec("navigator.userAgent", null)).toStringSlice());
        try testing.expect(ctx.cdp().browser.http_client.zenith_identity != null);

        try ctx.processMessage(.{
            .id = 4,
            .method = "Network.setUserAgentOverride",
            .params = .{
                .userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36",
                .platform = "MacIntel",
            },
        });
        try ctx.expectSentResult(null, .{ .id = 4 });
        try testing.expectString("MacIntel", try (try ls.local.exec("navigator.platform", null)).toStringSlice());
        try testing.expectString("\"macOS\"", ctx.cdp().browser.http_client.zenith_identity.?.secChUaPlatform());
    }

    try ctx.processMessage(.{
        .id = 5,
        .method = "Target.disposeBrowserContext",
        .params = .{ .browserContextId = "BID-ST3" },
    });
    try ctx.expectSentResult(null, .{ .id = 5 });
    try testing.expectString(default_user_agent, ctx.cdp().browser.http_client.getUserAgent());
    try testing.expect(ctx.cdp().browser.http_client.zenith_identity != null);
}

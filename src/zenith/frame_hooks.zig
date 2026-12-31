const std = @import("std");
const lp = @import("lightpanda");

const Frame = @import("../browser/Frame.zig");
const Session = @import("../browser/Session.zig");
const Node = @import("../browser/webapi/Node.zig");
const Element = @import("../browser/webapi/Element.zig");
const Event = @import("../browser/webapi/Event.zig");
const js = @import("../browser/js/js.zig");
const user_input = @import("../browser/frame/user_input.zig");

const csp = @import("csp.zig");
const csp_hooks = @import("csp_hooks.zig");
const synthetic_events = @import("synthetic_events.zig");

pub fn initCsp(session: *const Session) csp.CspState {
    var state = csp.CspState.init(session.browser.allocator);
    state.enabled = session.csp_enforce;
    return state;
}

pub fn onFrameInit(frame: *Frame) void {
    const session = frame._session;
    if (session.sink_observer != null or frame.csp.enabled) {
        csp_hooks.installRuntimeHooks(
            frame.js,
            session.sink_observer != null,
            !csp.hasNativeV8ModifyCodeGenCallback(),
        );
        csp_hooks.syncCodeGen(frame);
    }
}

pub fn resetCsp(frame: *Frame) void {
    frame.csp.reset();
    frame.csp.enabled = frame._session.csp_enforce;
}

pub fn runInitScripts(frame: *Frame) void {
    if (frame._zenith_init_scripts_ran) return;
    frame._zenith_init_scripts_ran = true;
    const scripts = frame._session.zenith_init_scripts;
    if (scripts.len == 0) return;
    evalInitScripts(frame.js, scripts);
}

fn evalInitScripts(ctx: *js.Context, scripts: []const []const u8) void {
    var ls: js.Local.Scope = undefined;
    ctx.localScope(&ls);
    defer ls.deinit();

    for (scripts) |script| {
        if (script.len == 0) continue;
        var try_catch: js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        ls.local.eval(script, "zenith_init_script") catch |err| {
            const caught = try_catch.caughtOrError(ctx.local_arena, err);
            lp.log.warn(.js, "zenith init_script error", .{ .err = caught });
        };
    }
}

fn openerFrame(frame: *const Frame) ?*Frame {
    const opener = frame.window._opener orelse return null;
    return opener._frame.get();
}

pub fn onSyntheticNavigation(frame: *Frame) !void {
    runInitScripts(frame);
    // Per W3C CSP Level 3 §7.2, about:blank / about:srcdoc / blob: / javascript:
    // documents inherit their creator browsing context's policy container.
    if (frame.csp.enabled) {
        if (frame.parent) |parent| {
            try frame.csp.inheritFrom(&parent.csp);
        } else if (openerFrame(frame)) |opener| {
            try frame.csp.inheritFrom(&opener.csp);
        }
        csp_hooks.syncCodeGen(frame);
    }
}

pub fn onResponseHeaders(frame: *Frame) void {
    if (frame.csp.enabled) {
        for (frame._http_headers.items) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "content-security-policy")) {
                frame.csp.addHeader(hdr.value, false, false) catch {};
            } else if (std.ascii.eqlIgnoreCase(hdr.name, "content-security-policy-report-only")) {
                frame.csp.addHeader(hdr.value, false, true) catch {};
            }
        }
        if (frame.parent) |parent| {
            if (parent.csp.sandboxBlocksScripts()) {
                frame.csp.inheritSandboxBlock();
            }
        }
    }
    runInitScripts(frame);
    if (frame.csp.enabled or frame._session.sink_observer != null) {
        csp_hooks.syncCodeGen(frame);
    }
}

fn stripJavascriptScheme(raw_url: []const u8) []const u8 {
    var i: usize = 0;
    while (i < raw_url.len and raw_url[i] <= ' ') : (i += 1) {}
    const trimmed = raw_url[i..];
    if (std.ascii.startsWithIgnoreCase(trimmed, "javascript:")) {
        return trimmed["javascript:".len..];
    }
    return trimmed;
}

fn allowsJavascriptUrl(frame: *const Frame, cross_frame_initiator: bool) bool {
    var cur: ?*const Frame = frame;
    while (cur) |f| : (cur = f.parent) {
        const iframe = f.iframe orelse continue;
        const sandbox = iframe.asElement().getAttributeSafe(comptime .wrap("sandbox")) orelse continue;
        var allow_scripts = false;
        var allow_same_origin = false;
        var it = std.mem.tokenizeAny(u8, sandbox, " \t\n\r\x0c");
        while (it.next()) |tok| {
            if (std.ascii.eqlIgnoreCase(tok, "allow-scripts")) allow_scripts = true;
            if (std.ascii.eqlIgnoreCase(tok, "allow-same-origin")) allow_same_origin = true;
        }
        if (!allow_scripts) return false;
        if (f == frame and cross_frame_initiator and !allow_same_origin) return false;
    }
    return true;
}

pub fn navigateJavascriptUrl(frame: *Frame, request_url: [:0]const u8, opts: Frame.NavigateOpts) !void {
    try frame.navigate("about:blank", opts);
    // Per WHATWG HTML §7.4.2.2, an initial javascript: navigation on a newly
    // created same-origin iframe or popup evaluates in the initial about:blank
    // document, subject to sandbox flags and inherited CSP.
    const same_origin_initiator = blk: {
        const target_origin = frame.origin orelse break :blk false;
        const init_origin = opts.initiator_origin orelse break :blk false;
        break :blk std.mem.eql(u8, target_origin, init_origin);
    };
    if (same_origin_initiator and allowsJavascriptUrl(frame, true)) {
        if (!frame.csp.enabled or frame.csp.checkJavaScriptURL(frame.origin orelse frame.url, request_url)) {
            try user_input.runJavascriptUrl(frame, stripJavascriptScheme(request_url));
        }
    }
}

pub fn runCheckedJavascriptUrl(target: *Frame, resolved_url: []const u8, cross_frame: bool) !void {
    if (!allowsJavascriptUrl(target, cross_frame)) return;
    if (target.csp.enabled and !target.csp.checkJavaScriptURL(target.origin orelse target.url, resolved_url)) return;
    try user_input.runJavascriptUrl(target, stripJavascriptScheme(resolved_url));
}

const VerifyLifecycleTask = struct {
    frame: *Frame,
    element: *Element,
    event_name: []const u8,

    fn cancelled(ctx: *anyopaque) void {
        const self: *VerifyLifecycleTask = @ptrCast(@alignCast(ctx));
        self.frame._factory.destroy(self);
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *VerifyLifecycleTask = @ptrCast(@alignCast(ctx));
        defer self.frame._factory.destroy(self);
        if (self.element.asNode().isConnected()) {
            const event = try Event.initTrusted(.wrap(self.event_name), .{}, self.frame.page);
            try self.frame._event_manager.dispatch(self.element.asEventTarget(), event);
        }
        return null;
    }
};

fn isNativeLifecycleTag(tag: []const u8) bool {
    return std.ascii.eqlIgnoreCase(tag, "img") or
        std.ascii.eqlIgnoreCase(tag, "iframe") or
        std.ascii.eqlIgnoreCase(tag, "body");
}

pub fn hasVerifyLifecycleCandidate(frame: *const Frame, el: *Element) bool {
    if (frame._session.load_mode != .verify) return false;
    const tag = el.getTagNameLower();
    if (isNativeLifecycleTag(tag)) return false;
    for (el._attributes.entries()) |*entry| {
        if (synthetic_events.shouldDispatchVerifyLifecycleEvent(.verify, tag, entry.name())) {
            return true;
        }
    }
    return false;
}

fn maybeQueueVerifyLifecycleEvents(frame: *Frame, element: *Element) void {
    const mode = frame._session.load_mode orelse return;
    if (mode != .verify) return;
    const tag = element.getTagNameLower();
    if (isNativeLifecycleTag(tag)) return;
    if (std.ascii.eqlIgnoreCase(tag, "details") and element.getAttributeSafe(comptime .wrap("open")) == null) return;

    for (element._attributes.entries()) |*entry| {
        const attr_name = entry.name();
        const kind = synthetic_events.verifyLifecycleEventKind(mode, tag, attr_name) orelse continue;
        if (element.is(Element.Html) == null and attr_name.len > 2 and std.ascii.startsWithIgnoreCase(attr_name, "on")) {
            frame._event_manager.setHandlerSource(element.asEventTarget(), attr_name[2..], entry.value()) catch {};
        }
        const ev_name: []const u8 = switch (kind) {
            .load => "load",
            .@"error" => "error",
            .toggle => "toggle",
            .pageshow => "pageshow",
            .start => "start",
        };
        const task = frame._factory.create(VerifyLifecycleTask{
            .frame = frame,
            .element = element,
            .event_name = ev_name,
        }) catch continue;
        frame.js.scheduler.add(task, VerifyLifecycleTask.run, 0, .{
            .name = "zenith.verifyLifecycle",
            .finalizer = VerifyLifecycleTask.cancelled,
        }) catch {
            frame._factory.destroy(task);
        };
    }
}

pub fn onAttributeChange(frame: *Frame, element: *Element, attr_name: []const u8) void {
    if (frame._session.load_mode == .verify and element.asNode().isConnected()) {
        const tag = element.getTagNameLower();
        if (synthetic_events.shouldDispatchVerifyLifecycleEvent(.verify, tag, attr_name) or
            (std.ascii.eqlIgnoreCase(tag, "details") and std.ascii.eqlIgnoreCase(attr_name, "open")))
        {
            maybeQueueVerifyLifecycleEvents(frame, element);
        }
    }
}

pub fn onParserElementConnected(frame: *Frame, el: *Element) void {
    if (frame._session.load_mode != .verify) return;
    if (frame._parse_mode == .fragment) return;
    if (el.asNode().getDocument(frame)._frame == null) return;
    if (!std.ascii.eqlIgnoreCase(el.getTagNameLower(), "svg")) return;
    maybeQueueVerifyLifecycleEvents(frame, el);
}

pub fn onNodeReady(frame: *Frame, node: *Node, comptime from_parser: bool) void {
    if (frame._session.load_mode != .verify) return;
    if (node.is(Element)) |el| {
        if ((comptime from_parser) and std.ascii.eqlIgnoreCase(el.getTagNameLower(), "svg")) return;
        const connected = if (comptime from_parser) node.getDocument(frame)._frame != null else node.isConnected();
        if (connected) {
            const owner = if (comptime from_parser) frame else (node.ownerFrame(frame) orelse frame);
            maybeQueueVerifyLifecycleEvents(owner, el);
        }
    }
}

pub fn handleVerifyImage(frame: *Frame, img: *Element.Html.Image, src: []const u8) !bool {
    const mode = frame._session.load_mode orelse return false;
    if (mode != .verify) return false;
    switch (synthetic_events.decideImageAction(mode, src)) {
        .skip => return true,
        .synthetic_load => {
            frame.page.status.noteSkipped(.image);
            img._complete = false;
            try frame.queueImageEvent(img, .load);
            return true;
        },
        .synthetic_error => {
            frame.page.status.noteSkipped(.image);
            img._broken = true;
            img._natural_width = 0;
            img._natural_height = 0;
            img._complete = false;
            try frame.queueImageEvent(img, .@"error");
            return true;
        },
        .fetch => return false,
    }
}

pub fn handleVerifyFragmentImage(frame: *Frame, img: *Element.Html.Image, src: []const u8) !bool {
    const mode = frame._session.load_mode orelse return false;
    if (mode != .verify) return false;
    switch (synthetic_events.decideImageAction(mode, src)) {
        .skip => return true,
        .synthetic_load, .fetch => {
            try frame.queueImageEvent(img, .load);
            return true;
        },
        .synthetic_error => {
            try frame.queueImageEvent(img, .@"error");
            return true;
        },
    }
}

const testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");

fn expectJs(frame: *Frame, expression: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    try testing.expect(value.toBool());
}

fn evalI32(frame: *Frame, expression: [:0]const u8) !i32 {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    return value.toI32();
}

const SvgParserCase = struct {
    path: []const u8,
    html: []const u8,
};

const svg_parser_cases = [_]SvgParserCase{
    .{ .path = "/svg/div/unclosed", .html = "<!doctype html><html><body><div><svg onload=\"window.__loads=(window.__loads||0)+1\"></div></body></html>" },
    .{ .path = "/svg/div/closed", .html = "<!doctype html><html><body><div><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></div></body></html>" },
    .{ .path = "/svg/div/selfclose", .html = "<!doctype html><html><body><div><svg onload=\"window.__loads=(window.__loads||0)+1\"/></div></body></html>" },
    .{ .path = "/svg/li/unclosed", .html = "<!doctype html><html><body><ul><li><svg onload=\"window.__loads=(window.__loads||0)+1\"></li></ul></body></html>" },
    .{ .path = "/svg/li/closed", .html = "<!doctype html><html><body><ul><li><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></li></ul></body></html>" },
    .{ .path = "/svg/li/selfclose", .html = "<!doctype html><html><body><ul><li><svg onload=\"window.__loads=(window.__loads||0)+1\"/></li></ul></body></html>" },
    .{ .path = "/svg/h2/unclosed", .html = "<!doctype html><html><body><h2><svg onload=\"window.__loads=(window.__loads||0)+1\"></h2></body></html>" },
    .{ .path = "/svg/h2/closed", .html = "<!doctype html><html><body><h2><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></h2></body></html>" },
    .{ .path = "/svg/h2/selfclose", .html = "<!doctype html><html><body><h2><svg onload=\"window.__loads=(window.__loads||0)+1\"/></h2></body></html>" },
    .{ .path = "/svg/section/unclosed", .html = "<!doctype html><html><body><section><svg onload=\"window.__loads=(window.__loads||0)+1\"></section></body></html>" },
    .{ .path = "/svg/section/closed", .html = "<!doctype html><html><body><section><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></section></body></html>" },
    .{ .path = "/svg/section/selfclose", .html = "<!doctype html><html><body><section><svg onload=\"window.__loads=(window.__loads||0)+1\"/></section></body></html>" },
    .{ .path = "/svg/p/unclosed", .html = "<!doctype html><html><body><p><svg onload=\"window.__loads=(window.__loads||0)+1\"></p></body></html>" },
    .{ .path = "/svg/p/closed", .html = "<!doctype html><html><body><p><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></p></body></html>" },
    .{ .path = "/svg/p/selfclose", .html = "<!doctype html><html><body><p><svg onload=\"window.__loads=(window.__loads||0)+1\"/></p></body></html>" },
    .{ .path = "/svg/td/unclosed", .html = "<!doctype html><html><body><table><tr><td><svg onload=\"window.__loads=(window.__loads||0)+1\"></td></tr></table></body></html>" },
    .{ .path = "/svg/td/closed", .html = "<!doctype html><html><body><table><tr><td><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></td></tr></table></body></html>" },
    .{ .path = "/svg/td/selfclose", .html = "<!doctype html><html><body><table><tr><td><svg onload=\"window.__loads=(window.__loads||0)+1\"/></td></tr></table></body></html>" },
};

fn svgVerifyTestHandler(req: *std.http.Server.Request) anyerror!void {
    const target = req.head.target;
    if (std.mem.eql(u8, target, "/style.css")) {
        return req.respond("body { color: #000; }", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "text/css" }},
        });
    }
    if (std.mem.eql(u8, target, "/link")) {
        return req.respond(
            "<!doctype html><html><head><link rel=\"stylesheet\" href=\"/style.css\" onload=\"window.__linkLoads=(window.__linkLoads||0)+1\" onerror=\"window.__linkErrors=(window.__linkErrors||0)+1\"></head><body>ok</body></html>",
            .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
        );
    }
    if (std.mem.eql(u8, target, "/template")) {
        return req.respond(
            "<!doctype html><html><body><template><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></template></body></html>",
            .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
        );
    }
    if (std.mem.eql(u8, target, "/csp-block")) {
        return req.respond(
            "<!doctype html><html><body><div><svg onload=\"window.__loads=(window.__loads||0)+1\"></svg></div><p><svg onload=\"window.__loads=(window.__loads||0)+1\"></p><table><tr><td><svg onload=\"window.__loads=(window.__loads||0)+1\"></td></tr></table></body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                    .{ .name = "Content-Security-Policy", .value = "script-src-attr 'none'" },
                },
            },
        );
    }
    for (svg_parser_cases) |case| {
        if (std.mem.eql(u8, target, case.path)) {
            return req.respond(case.html, .{
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }},
            });
        }
    }
    return req.respond("not found", .{ .status = .not_found });
}

const SvgTestServer = struct {
    http: TestHTTPServer,
    thread: std.Thread,
    port: u16,

    fn start(self: *SvgTestServer) !void {
        self.http = TestHTTPServer.init(svgVerifyTestHandler, 0);
        var wg: lp.WaitGroup = .{};
        wg.start();
        self.thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &self.http, &wg });
        wg.wait();
        self.port = self.http.listener.?.socket.address.getPort();
    }

    fn stop(self: *SvgTestServer) void {
        self.http.stop();
        self.thread.join();
        self.http.deinit();
    }

    fn open(self: *const SvgTestServer, path: []const u8) !Session.PageHandle {
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}{s}", .{ self.port, path }, 0);
        const page = try testing.test_session.createPage();
        errdefer page.close();
        try page.navigate(url, .{});
        var runner = testing.test_session.runner(.{});
        try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });
        return page;
    }
};

test "zenith.frame_hooks: verify parser svg onload runs once across all containers and forms" {
    var srv: SvgTestServer = undefined;
    try srv.start();
    defer srv.stop();

    const session = testing.test_session;
    const prev_mode = session.load_mode;
    const prev_csp = session.csp_enforce;
    defer {
        session.load_mode = prev_mode;
        session.csp_enforce = prev_csp;
    }

    session.load_mode = .verify;
    session.csp_enforce = false;

    const expected: [svg_parser_cases.len]i32 = @splat(1);
    var actual: [svg_parser_cases.len]i32 = @splat(0);
    for (svg_parser_cases, 0..) |case, idx| {
        const page = try srv.open(case.path);
        defer page.close();
        actual[idx] = try evalI32(page.frame().?, "window.__loads || 0");
    }
    try testing.expectEqualSlices(i32, &expected, &actual);
}

test "zenith.frame_hooks: verify parser link stylesheet fires onload once and never onerror" {
    var srv: SvgTestServer = undefined;
    try srv.start();
    defer srv.stop();

    const session = testing.test_session;
    const prev_mode = session.load_mode;
    const prev_resources = session.load_resources;
    defer {
        session.load_mode = prev_mode;
        session.load_resources = prev_resources;
    }

    session.load_mode = .verify;
    inline for (.{ true, false }) |load_stylesheet| {
        session.load_resources = prev_resources;
        session.load_resources.stylesheet = load_stylesheet;

        const page = try srv.open("/link");
        defer page.close();
        const frame = page.frame().?;
        try testing.expectEqual(@as(i32, 1), try evalI32(frame, "window.__linkLoads || 0"));
        try testing.expectEqual(@as(i32, 0), try evalI32(frame, "window.__linkErrors || 0"));
    }
}

test "zenith.frame_hooks: template, DOMParser, crawl, and full modes do not fire parser svg onload" {
    var srv: SvgTestServer = undefined;
    try srv.start();
    defer srv.stop();

    const session = testing.test_session;
    const prev_mode = session.load_mode;
    const prev_csp = session.csp_enforce;
    defer {
        session.load_mode = prev_mode;
        session.csp_enforce = prev_csp;
    }

    session.csp_enforce = false;
    session.load_mode = .verify;
    {
        const page = try srv.open("/template");
        defer page.close();
        const frame = page.frame().?;
        try expectJs(frame,
            \\(() => {
            \\  const dp = new DOMParser();
            \\  dp.parseFromString('<div><svg onload="window.__dpLoads=(window.__dpLoads||0)+1"></svg></div>', 'text/html');
            \\  dp.parseFromString('<div><svg onload="window.__dpLoads=(window.__dpLoads||0)+1"></div>', 'text/html');
            \\  return true;
            \\})()
        );
        try testing.test_browser.runMacrotasks();
        try testing.expectEqual(@as(i32, 0), try evalI32(frame, "window.__loads || 0"));
        try testing.expectEqual(@as(i32, 0), try evalI32(frame, "window.__dpLoads || 0"));
    }

    inline for (.{ lp.zenith.LoadMode.crawl, lp.zenith.LoadMode.full }) |mode| {
        session.load_mode = mode;
        inline for (.{ "/svg/div/unclosed", "/svg/p/unclosed", "/svg/td/closed" }) |path| {
            const page = try srv.open(path);
            defer page.close();
            try testing.expectEqual(@as(i32, 0), try evalI32(page.frame().?, "window.__loads || 0"));
        }
    }
}

test "zenith.frame_hooks: CSP script-src-attr none blocks parser svg onload in verify mode" {
    var srv: SvgTestServer = undefined;
    try srv.start();
    defer srv.stop();

    const session = testing.test_session;
    const prev_mode = session.load_mode;
    const prev_csp = session.csp_enforce;
    defer {
        session.load_mode = prev_mode;
        session.csp_enforce = prev_csp;
    }

    session.load_mode = .verify;
    session.csp_enforce = true;

    const page = try srv.open("/csp-block");
    defer page.close();
    const frame = page.frame().?;
    try testing.expectEqual(@as(i32, 0), try evalI32(frame, "window.__loads || 0"));
    try testing.expectEqual(@as(usize, 3), frame.csp.violations().len);
    try testing.expectString("script-src-attr", frame.csp.violations()[0].directive);
}

test "zenith.frame_hooks: init_scripts, verify synthetic events, and javascript URL CSP gating" {
    const session = testing.test_session;
    const prev_csp = session.csp_enforce;
    const prev_mode = session.load_mode;
    const prev_init = session.zenith_init_scripts;
    defer {
        session.csp_enforce = prev_csp;
        session.load_mode = prev_mode;
        session.zenith_init_scripts = prev_init;
    }

    const init_scripts = [_][]const u8{"window.__initCount = (window.__initCount || 0) + 1;"};
    session.csp_enforce = true;
    session.load_mode = .verify;
    session.zenith_init_scripts = &init_scripts;

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);

    // Session.createPage ran init_scripts once; calling again is idempotent.
    runInitScripts(frame);
    try expectJs(frame, "window.__initCount === 1");

    // Verify mode dispatches synthetic error/load events for images and lifecycle events for SVG.
    try expectJs(frame,
        \\(() => {
        \\  document.body.innerHTML =
        \\    '<img id="e" src="broken.png" onerror="window.__imgErr = true">' +
        \\    '<img id="l" src="data:image/png;base64,AAAA" onload="window.__imgLoad = true">' +
        \\    '<svg onload="window.__svgLoad = true"></svg>';
        \\  return true;
        \\})()
    );
    try testing.test_browser.runMacrotasks();
    try expectJs(frame, "window.__imgErr === true");
    try expectJs(frame, "window.__imgLoad === true");
    try expectJs(frame, "window.__svgLoad === true");

    // javascript: URL execution is gated by CSP.
    frame.url = "https://app.example.test/";
    frame.origin = "https://app.example.test";
    try frame.csp.addHeader("script-src 'self'", false, false);
    try runCheckedJavascriptUrl(frame, "javascript:window.__jsBlocked = 1", false);
    try testing.test_browser.runMacrotasks();
    try expectJs(frame, "window.__jsBlocked === undefined");

    frame.csp.reset();
    try frame.csp.addHeader("script-src 'unsafe-inline'", false, false);
    try runCheckedJavascriptUrl(frame, "  JaVaScRiPt:window.__jsAllowed = 42", false);
    try testing.test_browser.runMacrotasks();
    try expectJs(frame, "window.__jsAllowed === 42");
}

const SandboxCounters = struct {
    sandbox_ext: std.atomic.Value(usize) = .init(0),
    sandbox_mod: std.atomic.Value(usize) = .init(0),
    sandbox_modpre: std.atomic.Value(usize) = .init(0),
    sandbox_preload: std.atomic.Value(usize) = .init(0),
    sandbox_dyn: std.atomic.Value(usize) = .init(0),
    ok_script: std.atomic.Value(usize) = .init(0),
    child_ext: std.atomic.Value(usize) = .init(0),

    fn reset(self: *SandboxCounters) void {
        self.sandbox_ext.store(0, .release);
        self.sandbox_mod.store(0, .release);
        self.sandbox_modpre.store(0, .release);
        self.sandbox_preload.store(0, .release);
        self.sandbox_dyn.store(0, .release);
        self.ok_script.store(0, .release);
        self.child_ext.store(0, .release);
    }
};

var sandbox_counters: SandboxCounters = .{};

fn sandboxHttpHandler(req: *std.http.Server.Request) anyerror!void {
    const target = req.head.target;
    if (std.mem.eql(u8, target, "/sandbox-ext.js")) {
        _ = sandbox_counters.sandbox_ext.fetchAdd(1, .acq_rel);
        return req.respond("window.__ext = 1;", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/javascript" }},
        });
    }
    if (std.mem.eql(u8, target, "/sandbox-mod.js")) {
        _ = sandbox_counters.sandbox_mod.fetchAdd(1, .acq_rel);
        return req.respond("window.__mod = 1;", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/javascript" }},
        });
    }
    if (std.mem.eql(u8, target, "/sandbox-modpre.js")) {
        _ = sandbox_counters.sandbox_modpre.fetchAdd(1, .acq_rel);
        return req.respond("export const p = 1;", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/javascript" }},
        });
    }
    if (std.mem.eql(u8, target, "/sandbox-preload.js")) {
        _ = sandbox_counters.sandbox_preload.fetchAdd(1, .acq_rel);
        return req.respond("window.__pre = 1;", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/javascript" }},
        });
    }
    if (std.mem.eql(u8, target, "/sandbox-dyn.js")) {
        _ = sandbox_counters.sandbox_dyn.fetchAdd(1, .acq_rel);
        return req.respond("export const ok = 1;", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/javascript" }},
        });
    }
    if (std.mem.eql(u8, target, "/ok.js")) {
        _ = sandbox_counters.ok_script.fetchAdd(1, .acq_rel);
        return req.respond("window.__ok = 1;", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/javascript" }},
        });
    }
    if (std.mem.eql(u8, target, "/child-ext.js")) {
        _ = sandbox_counters.child_ext.fetchAdd(1, .acq_rel);
        return req.respond("window.__childExt = 1;", .{
            .extra_headers = &.{.{ .name = "Content-Type", .value = "application/javascript" }},
        });
    }
    if (std.mem.eql(u8, target, "/sandbox-all")) {
        return req.respond(
            "<!doctype html><html><head>" ++
                "<link rel=\"preload\" as=\"script\" href=\"/sandbox-preload.js\">" ++
                "<link rel=\"modulepreload\" href=\"/sandbox-modpre.js\">" ++
                "<script src=\"/sandbox-ext.js\"></script>" ++
                "<script type=\"module\" src=\"/sandbox-mod.js\"></script>" ++
                "</head><body>" ++
                "<script>window.__inline = 1;</script>" ++
                "<div id=\"btn\" onclick=\"window.__onclick = 1\"></div>" ++
                "<svg onload=\"window.__svg = 1\"></svg>" ++
                "<img src=\"broken.png\" onerror=\"window.__img = 1\">" ++
                "<iframe id=\"jsframe\" src=\"javascript:window.__jsFrame = 1\"></iframe>" ++
                "</body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                    .{ .name = "Content-Security-Policy", .value = "sandbox; script-src * 'unsafe-inline' 'unsafe-eval'" },
                },
            },
        );
    }
    if (std.mem.eql(u8, target, "/sandbox-allow")) {
        return req.respond(
            "<!doctype html><html><head><script src=\"/ok.js\"></script></head><body>" ++
                "<script>window.__inlineBlocked = 1;</script>" ++
                "</body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                    .{ .name = "Content-Security-Policy", .value = "sandbox allow-scripts; script-src 'self'" },
                },
            },
        );
    }
    if (std.mem.eql(u8, target, "/meta-sandbox")) {
        return req.respond(
            "<!doctype html><html><head><meta http-equiv=\"Content-Security-Policy\" content=\"sandbox\"></head><body>" ++
                "<script>window.__metaInline = 1;</script><svg onload=\"window.__metaSvg = 1\"></svg>" ++
                "</body></html>",
            .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
        );
    }
    if (std.mem.eql(u8, target, "/ro-sandbox")) {
        return req.respond(
            "<!doctype html><html><body>" ++
                "<script>window.__roInline = 1;</script><svg onload=\"window.__roSvg = 1\"></svg>" ++
                "</body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                    .{ .name = "Content-Security-Policy-Report-Only", .value = "sandbox" },
                },
            },
        );
    }
    if (std.mem.eql(u8, target, "/sandbox-parent")) {
        return req.respond(
            "<!doctype html><html><body>" ++
                "<iframe id=\"blank\"></iframe>" ++
                "<iframe id=\"srcdoc\" srcdoc=\"<script>window.__sd=1;</script><svg onload='window.__sdSvg=1'></svg>\"></iframe>" ++
                "<iframe id=\"http-none\" src=\"/child-no-csp\"></iframe>" ++
                "<iframe id=\"http-allow\" src=\"/child-allow-scripts\"></iframe>" ++
                "</body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                    .{ .name = "Content-Security-Policy", .value = "sandbox" },
                },
            },
        );
    }
    if (std.mem.eql(u8, target, "/child-no-csp")) {
        return req.respond(
            "<!doctype html><html><head><script src=\"/child-ext.js\"></script></head><body>" ++
                "<script>window.__c1 = 1;</script><svg onload=\"window.__c1Svg = 1\"></svg>" ++
                "<iframe id=\"gc\" src=\"/grandchild\"></iframe>" ++
                "</body></html>",
            .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
        );
    }
    if (std.mem.eql(u8, target, "/grandchild")) {
        return req.respond(
            "<!doctype html><html><head><script src=\"/child-ext.js\"></script></head><body>" ++
                "<script>window.__gc = 1;</script><svg onload=\"window.__gcSvg = 1\"></svg>" ++
                "</body></html>",
            .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
        );
    }
    if (std.mem.eql(u8, target, "/child-allow-scripts")) {
        return req.respond(
            "<!doctype html><html><head><script src=\"/child-ext.js\"></script></head><body>" ++
                "<script>window.__c2 = 1;</script><svg onload=\"window.__c2Svg = 1\"></svg>" ++
                "</body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                    .{ .name = "Content-Security-Policy", .value = "sandbox allow-scripts" },
                },
            },
        );
    }
    if (std.mem.eql(u8, target, "/sandbox-scanner")) {
        return req.respond(
            "<!doctype html><html><head><title>SandboxedPage</title></head><body>" ++
                "<script>window.__pageScript = 1;</script>" ++
                "</body></html>",
            .{
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                    .{ .name = "Content-Security-Policy", .value = "sandbox" },
                },
            },
        );
    }
    return req.respond("not found", .{ .status = .not_found });
}

const SandboxTestServer = struct {
    http: TestHTTPServer,
    thread: std.Thread,
    port: u16,

    fn start(self: *SandboxTestServer) !void {
        sandbox_counters.reset();
        self.http = TestHTTPServer.init(sandboxHttpHandler, 0);
        var wg: lp.WaitGroup = .{};
        wg.start();
        self.thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &self.http, &wg });
        wg.wait();
        self.port = self.http.listener.?.socket.address.getPort();
    }

    fn stop(self: *SandboxTestServer) void {
        self.http.stop();
        self.thread.join();
        self.http.deinit();
    }

    fn open(self: *const SandboxTestServer, path: []const u8) !Session.PageHandle {
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}{s}", .{ self.port, path }, 0);
        const page = try testing.test_session.createPage();
        errdefer page.close();
        try page.navigate(url, .{});
        var runner = testing.test_session.runner(.{});
        try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });
        return page;
    }
};

fn hasViolationDirective(frame: *const Frame, directive: []const u8) bool {
    for (frame.csp.violations()) |v| {
        if (std.mem.eql(u8, v.directive, directive)) return true;
    }
    return false;
}

test "zenith.frame_hooks: HTTP CSP sandbox blocks all script vectors and external fetches while allow-scripts/meta/report-only behave per spec" {
    const rpc_navigate = @import("rpc_navigate.zig");
    var srv: SandboxTestServer = undefined;
    try srv.start();
    defer srv.stop();

    const session = testing.test_session;
    const prev_mode = session.load_mode;
    const prev_csp = session.csp_enforce;
    const prev_resources = session.load_resources;
    defer {
        session.load_mode = prev_mode;
        session.csp_enforce = prev_csp;
        session.load_resources = prev_resources;
    }

    session.load_mode = .verify;
    session.csp_enforce = true;
    session.load_resources = prev_resources;
    session.load_resources.iframe = true;

    {
        const page = try srv.open("/sandbox-all");
        defer page.close();
        const frame = page.frame().?;

        try testing.expectEqual(@as(usize, 0), sandbox_counters.sandbox_ext.load(.acquire));
        try testing.expectEqual(@as(usize, 0), sandbox_counters.sandbox_mod.load(.acquire));
        try testing.expectEqual(@as(usize, 0), sandbox_counters.sandbox_modpre.load(.acquire));
        try testing.expectEqual(@as(usize, 0), sandbox_counters.sandbox_preload.load(.acquire));
        try expectJs(frame,
            \\window.__ext === undefined &&
            \\window.__mod === undefined &&
            \\window.__pre === undefined &&
            \\window.__inline === undefined &&
            \\window.__svg === undefined &&
            \\window.__img === undefined
        );

        try expectJs(frame, "(() => { document.getElementById('btn').click(); return window.__onclick === undefined; })()");
        try runCheckedJavascriptUrl(frame, "javascript:window.__jsUrl = 1", false);
        try testing.test_browser.runMacrotasks();
        try expectJs(frame, "window.__jsUrl === undefined");

        try expectJs(frame, "(() => { try { eval('1+1'); return false; } catch (e) { return e instanceof EvalError; } })()");
        try expectJs(frame, "(() => { try { new Function('return 2')(); return false; } catch (e) { return e instanceof EvalError; } })()");
        try expectJs(frame, "setTimeout('window.__st = 1', 0) === 0 && setInterval('window.__si = 1', 0) === 0");

        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const imp = try rpc_navigate.evalInFrame(
            arena.allocator(),
            frame,
            "import('/sandbox-dyn.js').then(() => 'loaded', () => 'rejected')",
            2000,
        );
        try testing.expect(imp.ok);
        try testing.expectString("\"rejected\"", imp.value_json);
        try testing.expectEqual(@as(usize, 0), sandbox_counters.sandbox_dyn.load(.acquire));

        try testing.expectEqual(@as(usize, 1), frame.child_frames.items.len);
        const js_child = frame.child_frames.items[0];
        try expectJs(js_child, "window.__jsFrame === undefined");
        try testing.expect(hasViolationDirective(frame, "sandbox"));
        try testing.expect(hasViolationDirective(js_child, "sandbox"));
    }

    {
        const page = try srv.open("/sandbox-allow");
        defer page.close();
        const frame = page.frame().?;
        try testing.expectEqual(@as(usize, 1), sandbox_counters.ok_script.load(.acquire));
        try expectJs(frame, "window.__ok === 1 && window.__inlineBlocked === undefined");
        try testing.expect(hasViolationDirective(frame, "script-src"));
        try testing.expect(!hasViolationDirective(frame, "sandbox"));
    }

    {
        const page = try srv.open("/meta-sandbox");
        defer page.close();
        const frame = page.frame().?;
        try expectJs(frame, "window.__metaInline === 1 && window.__metaSvg === 1");
        try testing.expectEqual(@as(usize, 0), frame.csp.violations().len);
    }

    {
        const page = try srv.open("/ro-sandbox");
        defer page.close();
        const frame = page.frame().?;
        try expectJs(frame, "window.__roInline === 1 && window.__roSvg === 1");
        try testing.expectEqual(@as(usize, 0), frame.csp.violations().len);
    }
}

test "zenith.frame_hooks: HTTP CSP sandbox inherits script blocking to about:blank, about:srcdoc, HTTP child, and grandchild iframes" {
    var srv: SandboxTestServer = undefined;
    try srv.start();
    defer srv.stop();

    const session = testing.test_session;
    const prev_mode = session.load_mode;
    const prev_csp = session.csp_enforce;
    const prev_resources = session.load_resources;
    defer {
        session.load_mode = prev_mode;
        session.csp_enforce = prev_csp;
        session.load_resources = prev_resources;
    }

    session.load_mode = .verify;
    session.csp_enforce = true;
    session.load_resources = prev_resources;
    session.load_resources.iframe = true;

    const page = try srv.open("/sandbox-parent");
    defer page.close();
    const frame = page.frame().?;

    try testing.expectEqual(@as(usize, 0), sandbox_counters.child_ext.load(.acquire));
    try testing.expectEqual(@as(usize, 4), frame.child_frames.items.len);

    var saw_blank = false;
    var saw_srcdoc = false;
    var saw_http_none = false;
    var saw_http_allow = false;

    for (frame.child_frames.items) |child| {
        if (std.mem.eql(u8, child.url, "about:blank")) {
            saw_blank = true;
            try expectJs(child,
                \\(() => {
                \\  const s = document.createElement('script');
                \\  s.textContent = 'window.__b = 1';
                \\  document.body.appendChild(s);
                \\  const d = document.createElement('div');
                \\  d.setAttribute('onclick', 'window.__bAttr = 1');
                \\  document.body.appendChild(d);
                \\  d.click();
                \\  return window.__b === undefined && window.__bAttr === undefined && setTimeout('1', 0) === 0;
                \\})()
            );
            try expectJs(child, "(() => { try { eval('1+1'); return false; } catch (e) { return e instanceof EvalError; } })()");
            try testing.expect(hasViolationDirective(child, "sandbox"));
        } else if (std.mem.eql(u8, child.url, "about:srcdoc")) {
            saw_srcdoc = true;
            try expectJs(child, "window.__sd === undefined && window.__sdSvg === undefined");
            try testing.expect(hasViolationDirective(child, "sandbox"));
        } else if (std.mem.endsWith(u8, child.url, "/child-no-csp")) {
            saw_http_none = true;
            try expectJs(child, "window.__c1 === undefined && window.__c1Svg === undefined && window.__childExt === undefined");
            try expectJs(child, "(() => { try { eval('1+1'); return false; } catch (e) { return e instanceof EvalError; } })()");
            try expectJs(child, "setTimeout('1', 0) === 0");
            try testing.expect(hasViolationDirective(child, "sandbox"));

            try testing.expectEqual(@as(usize, 1), child.child_frames.items.len);
            const gc = child.child_frames.items[0];
            try expectJs(gc, "window.__gc === undefined && window.__gcSvg === undefined && window.__childExt === undefined");
            try testing.expect(hasViolationDirective(gc, "sandbox"));
        } else if (std.mem.endsWith(u8, child.url, "/child-allow-scripts")) {
            saw_http_allow = true;
            try expectJs(child, "window.__c2 === undefined && window.__c2Svg === undefined && window.__childExt === undefined");
            try expectJs(child, "(() => { try { eval('1+1'); return false; } catch (e) { return e instanceof EvalError; } })()");
            try testing.expect(hasViolationDirective(child, "sandbox"));
        }
    }

    try testing.expect(saw_blank and saw_srcdoc and saw_http_none and saw_http_allow);

    try expectJs(frame,
        \\(() => {
        \\  const blob = new Blob(["<script>window.__blobScript=1;<\/script><svg onload='window.__blobSvg=1'></svg>"], { type: 'text/html' });
        \\  const f = document.createElement('iframe');
        \\  f.src = URL.createObjectURL(blob);
        \\  document.body.appendChild(f);
        \\  return true;
        \\})()
    );
    var runner = testing.test_session.runner(.{});
    try runner.waitForFrame(page.frame_id, 2000, .{ .until = .done });
    var saw_blob = false;
    for (frame.child_frames.items) |child| {
        if (std.mem.startsWith(u8, child.url, "blob:")) {
            saw_blob = true;
            try expectJs(child, "window.__blobScript === undefined && window.__blobSvg === undefined");
            try testing.expect(hasViolationDirective(child, "sandbox"));
        }
    }
    try testing.expect(saw_blob);
}

test "zenith.frame_hooks: scanner init_scripts and rpc_navigate.evalInFrame still execute on HTTP CSP sandbox page" {
    const rpc_navigate = @import("rpc_navigate.zig");
    var srv: SandboxTestServer = undefined;
    try srv.start();
    defer srv.stop();

    const session = testing.test_session;
    const prev_csp = session.csp_enforce;
    const prev_init = session.zenith_init_scripts;
    defer {
        session.csp_enforce = prev_csp;
        session.zenith_init_scripts = prev_init;
    }

    const init_scripts = [_][]const u8{"window.__scannerInit = 'ready';"};
    session.csp_enforce = true;
    session.zenith_init_scripts = &init_scripts;

    const page = try srv.open("/sandbox-scanner");
    defer page.close();
    const frame = page.frame().?;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const outcome = try rpc_navigate.evalInFrame(
        arena.allocator(),
        frame,
        "({ init: window.__scannerInit, page: window.__pageScript || 0, title: document.title })",
        2000,
    );
    try testing.expect(outcome.ok);
    try testing.expectString("{\"init\":\"ready\",\"page\":0,\"title\":\"SandboxedPage\"}", outcome.value_json);
    try testing.expect(hasViolationDirective(frame, "sandbox"));
}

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

pub fn onNodeReady(frame: *Frame, node: *Node, comptime from_parser: bool) void {
    if (frame._session.load_mode != .verify) return;
    if (node.is(Element)) |el| {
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

fn expectJs(frame: *Frame, expression: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    try testing.expect(value.toBool());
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

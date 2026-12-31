const std = @import("std");
const lp = @import("lightpanda");

const Frame = @import("../browser/Frame.zig");
const Element = @import("../browser/webapi/Element.zig");
const js = @import("../browser/js/js.zig");
const v8 = js.v8;

const csp = @import("csp.zig");
const sink_observer = @import("sink_observer.zig");
const sink_hooks = @import("sink_hooks.zig");

pub fn installModifyCodeGenCallback(isolate_ptr: *anyopaque) bool {
    return csp.installV8ModifyCodeGenCallback(isolate_ptr, modifyCodeGenCallback);
}

fn modifyCodeGenCallback(
    raw_ctx: *const anyopaque,
    raw_source: *const anyopaque,
    _: bool,
) callconv(.c) csp.V8ModifyCodeGenResult {
    const v8_ctx: *const v8.Context = @ptrCast(@alignCast(raw_ctx));
    const ctx = js.Context.fromC(v8_ctx) orelse return .{ .codegen_allowed = true };
    const frame = switch (ctx.global) {
        .frame => |f| f,
        .worker => return .{ .codegen_allowed = true },
    };

    const isolate = ctx.isolate.handle;
    const v8_source: *const v8.Value = @ptrCast(@alignCast(raw_source));

    var code_buf: [2048]u8 = undefined;
    var code_slice: []const u8 = "";
    if (v8.v8__Value__IsString(v8_source)) {
        const v8_str: *const v8.String = @ptrCast(v8_source);
        const n = v8.v8__String__WriteUtf8(v8_str, isolate, &code_buf, code_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
        code_slice = code_buf[0..n];
    } else if (v8.v8__Value__ToString(v8_source, v8_ctx)) |v8_str| {
        const n = v8.v8__String__WriteUtf8(v8_str, isolate, &code_buf, code_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
        code_slice = code_buf[0..n];
    }

    if (frame._session.sink_observer != null and code_slice.len > 0) {
        const sink_kind: sink_observer.SinkKind = if (std.mem.startsWith(u8, code_slice, "(function anonymous") or
            std.mem.startsWith(u8, code_slice, "(async function anonymous") or
            std.mem.startsWith(u8, code_slice, "(function* anonymous") or
            std.mem.startsWith(u8, code_slice, "function anonymous"))
            .Function
        else
            .eval;
        sink_hooks.recordSink(frame, sink_kind, code_slice);
    }

    const allowed = if (frame.csp.enabled) frame.csp.allowEval(true, code_slice) else true;
    return .{
        .codegen_allowed = allowed,
        .modified_source = null,
    };
}

fn setAllowCodeGen(ctx: *js.Context, allow: bool) bool {
    var ls: js.Local.Scope = undefined;
    ctx.localScope(&ls);
    defer ls.deinit();
    return csp.applyV8CodeGenPolicy(@ptrCast(@constCast(ls.local.handle)), allow);
}

pub fn syncCodeGen(frame: *Frame) void {
    if (csp.hasNativeV8ModifyCodeGenCallback()) {
        const intercept = frame._session.sink_observer != null or
            (frame.csp.enabled and (frame.csp.policies.items.len > 0 or frame.csp.sandboxBlocksScripts()));
        _ = setAllowCodeGen(frame.js, !intercept);
    } else {
        const allow = frame.csp.shouldAllowV8CodeGen();
        const applied = setAllowCodeGen(frame.js, allow);
        if (!applied and (!allow or frame._session.sink_observer != null)) {
            installRuntimeHooks(frame.js, frame._session.sink_observer != null, true);
        }
    }
}

pub fn installRuntimeHooks(ctx: *js.Context, install_probe: bool, install_eval_fallback: bool) void {
    var ls: js.Local.Scope = undefined;
    ctx.localScope(&ls);
    defer ls.deinit();

    const v8_ctx = ls.local.handle;
    const global_obj = v8.v8__Context__Global(v8_ctx) orelse return;

    if (install_probe and !ctx.zenith_probe_installed) {
        ctx.zenith_probe_installed = true;
        if (v8.v8__Function__New__DEFAULT2(v8_ctx, probeCallback, null)) |probe_fn| {
            const key = ctx.isolate.initStringHandle("__z_probe__") catch return;
            var out: v8.MaybeBool = undefined;
            v8.v8__Object__DefineOwnProperty(
                global_obj,
                v8_ctx,
                @ptrCast(key),
                @ptrCast(probe_fn),
                v8.ReadOnly + v8.DontEnum + v8.DontDelete,
                &out,
            );
        }
    }

    if (install_eval_fallback and !ctx.zenith_eval_gate_installed) {
        ctx.zenith_eval_gate_installed = true;
        const gate_fn = v8.v8__Function__New__DEFAULT2(v8_ctx, jsEvalGateCallback, null) orelse return;
        const wrapper_src: [:0]const u8 =
            \\(function(check){
            \\  const origEval = globalThis.eval;
            \\  const origFn = globalThis.Function;
            \\  const mk = (kind, orig) => new Proxy(orig, {
            \\    apply(t, th, args) {
            \\      const code = args.length ? String(args[args.length - 1]) : "";
            \\      if (!check(kind, code)) throw new EvalError("Refused to evaluate a string as JavaScript because 'unsafe-eval' is not an allowed source of script in the following Content Security Policy directive.");
            \\      return Reflect.apply(t, th, args);
            \\    },
            \\    construct(t, args, nt) {
            \\      const code = args.length ? String(args[args.length - 1]) : "";
            \\      if (!check(kind, code)) throw new EvalError("Refused to evaluate a string as JavaScript because 'unsafe-eval' is not an allowed source of script in the following Content Security Policy directive.");
            \\      return Reflect.construct(t, args, nt);
            \\    }
            \\  });
            \\  const wrappedFn = mk("Function", origFn);
            \\  globalThis.Function = wrappedFn;
            \\  origFn.prototype.constructor = wrappedFn;
            \\  try {
            \\    const AsyncFn = Object.getPrototypeOf(async function(){}).constructor;
            \\    AsyncFn.prototype.constructor = mk("Function", AsyncFn);
            \\  } catch (_) {}
            \\  try {
            \\    const GenFn = Object.getPrototypeOf(function*(){}).constructor;
            \\    GenFn.prototype.constructor = mk("Function", GenFn);
            \\  } catch (_) {}
            \\  globalThis.eval = function(code) {
            \\    if (typeof code === "string") {
            \\      if (!check("eval", code)) throw new EvalError("Refused to evaluate a string as JavaScript because 'unsafe-eval' is not an allowed source of script in the following Content Security Policy directive.");
            \\    }
            \\    return origEval.call(globalThis, code);
            \\  };
            \\})
        ;
        var try_catch: js.TryCatch = undefined;
        try_catch.init(&ls.local);
        defer try_catch.deinit();

        const compiled = ls.local.compileAndRun(wrapper_src, null) catch return;
        if (compiled.isFunction()) {
            var arg_handles = [_]*const v8.Value{@ptrCast(gate_fn)};
            _ = v8.v8__Function__Call(@ptrCast(compiled.handle), v8_ctx, @ptrCast(global_obj), 1, &arg_handles);
        }
    }
}

fn probeCallback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info = raw_info orelse return;
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(info) orelse return;
    const ctx_entry = js.Context.fromIsolate(.{ .handle = isolate }) orelse return;
    const ctx, const v8_ctx = ctx_entry;
    const frame = switch (ctx.global) {
        .frame => |f| f,
        .worker => return,
    };
    const obs = frame._session.sink_observer orelse return;

    const argc = v8.v8__FunctionCallbackInfo__Length(info);
    var buf: [256]u8 = undefined;
    var token: []const u8 = "1";
    if (argc > 0) {
        if (v8.v8__FunctionCallbackInfo__INDEX(info, 0)) |arg| {
            if (v8.v8__Value__ToString(arg, v8_ctx)) |str| {
                const n = v8.v8__String__WriteUtf8(str, isolate, &buf, buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
                if (n > 0) token = buf[0..n];
            }
        }
    }
    obs.recordProbeHit(token);
}

fn jsEvalGateCallback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
    const info = raw_info orelse return;
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(info) orelse return;
    const ctx_entry = js.Context.fromIsolate(.{ .handle = isolate }) orelse return;
    const ctx, const v8_ctx = ctx_entry;
    const frame = switch (ctx.global) {
        .frame => |f| f,
        .worker => return,
    };

    var kind_buf: [32]u8 = undefined;
    var kind_str: []const u8 = "eval";
    var code_buf: [2048]u8 = undefined;
    var code_str: []const u8 = "";

    const argc = v8.v8__FunctionCallbackInfo__Length(info);
    if (argc > 0) {
        if (v8.v8__FunctionCallbackInfo__INDEX(info, 0)) |arg0| {
            if (v8.v8__Value__ToString(arg0, v8_ctx)) |s0| {
                const n = v8.v8__String__WriteUtf8(s0, isolate, &kind_buf, kind_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
                if (n > 0) kind_str = kind_buf[0..n];
            }
        }
    }
    if (argc > 1) {
        if (v8.v8__FunctionCallbackInfo__INDEX(info, 1)) |arg1| {
            if (v8.v8__Value__ToString(arg1, v8_ctx)) |s1| {
                const n = v8.v8__String__WriteUtf8(s1, isolate, &code_buf, code_buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
                code_str = code_buf[0..n];
            }
        }
    }

    if (frame._session.sink_observer != null and code_str.len > 0) {
        const sink_kind: sink_observer.SinkKind = if (std.mem.eql(u8, kind_str, "Function")) .Function else .eval;
        sink_hooks.recordSink(frame, sink_kind, code_str);
    }

    const allowed = if (frame.csp.enabled) frame.csp.allowEval(true, code_str) else true;
    var rv: v8.ReturnValue = undefined;
    v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
    v8.v8__ReturnValue__Set(rv, @ptrCast(v8.v8__Boolean__New(isolate, allowed)));
}

pub fn blockDynamicImport(ctx: *js.Context, normalized_specifier: []const u8, local: *const js.Local) ?*v8.Promise {
    if (ctx.global == .frame) {
        const frame = ctx.global.frame;
        if (frame.csp.enabled and !frame.csp.checkScriptElem(
            frame.origin orelse frame.url,
            normalized_specifier,
            null,
            null,
            false,
            true,
        )) {
            return @constCast(local.rejectPromise(.{ .type_error = "Refused to load module due to Content Security Policy" }).handle);
        }
    }
    return null;
}

pub fn blockRemoteScript(
    frame: *Frame,
    script_element: *Element.Html.Script,
    remote_url: []const u8,
    from_parser: bool,
    arena: *lp.Arena,
    handover: *bool,
) !bool {
    if (!frame.csp.enabled) return false;
    const nonce = script_element.asElement().getAttributeSafe(comptime .wrap("nonce"));
    const trust_propagated = !from_parser and frame.js.local != null;
    if (!frame.csp.checkScriptElem(
        frame.origin orelse frame.url,
        remote_url,
        nonce,
        null,
        from_parser,
        trust_propagated,
    )) {
        script_element._executed = true;
        handover.* = true;
        arena.release();
        try frame.queueElementEvent(script_element.asHtml(), .@"error");
        return true;
    }
    return false;
}

pub fn blockInlineScript(
    frame: *Frame,
    script_element: *Element.Html.Script,
    source: []const u8,
    from_parser: bool,
    arena: *lp.Arena,
) bool {
    if (!frame.csp.enabled) return false;
    const nonce = script_element.asElement().getAttributeSafe(comptime .wrap("nonce"));
    if (!frame.csp.checkScriptElem(
        frame.origin orelse frame.url,
        null,
        nonce,
        source,
        from_parser,
        false,
    )) {
        script_element._executed = true;
        arena.release();
        return true;
    }
    return false;
}

pub fn blockScriptAttr(listener: anytype, ctx: *js.Context, source: []const u8) bool {
    if (ctx.global == .frame) {
        const frame = ctx.global.frame;
        if (frame.csp.enabled and !frame.csp.checkScriptAttr(frame.origin orelse frame.url, source)) {
            listener.function = .{ .handler = null };
            return true;
        }
    }
    return false;
}

pub fn blockBaseUri(owner: *Frame, resolved: []const u8) bool {
    if (owner.csp.enabled and !owner.csp.checkBaseUri(owner.origin orelse owner.url, resolved)) {
        owner.base_url = null;
        return true;
    }
    return false;
}

pub fn processMeta(meta: *Element.Html.Meta, frame: *Frame) !void {
    if (meta._csp_applied or !frame.csp.enabled) return;
    const http_equiv = meta.asElement().getAttributeSafe(comptime .wrap("http-equiv")) orelse return;
    if (!std.ascii.eqlIgnoreCase(http_equiv, "content-security-policy")) return;
    const content = meta.getContent();
    if (content.len == 0) return;
    meta._csp_applied = true;
    try frame.csp.addHeader(content, true, false);
    syncCodeGen(frame);
}

pub fn processMetaNoFail(meta: *Element.Html.Meta, frame: *Frame) void {
    processMeta(meta, frame) catch |err| {
        lp.log.debug(.frame, "frame.nodeIsReady", .{ .err = err, .element = "meta.csp", .type = frame._type, .url = frame.url });
    };
}

pub fn onMetaAttributeChange(element: *Element, frame: *Frame) !void {
    const owner = element.asNode().ownerFrame(frame) orelse return;
    if (element.asNode().isConnected()) {
        try processMeta(element.as(Element.Html.Meta), owner);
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

fn hasSinkKind(obs: *const sink_observer.SinkObserver, name: []const u8) bool {
    for (obs.sink_hits.items) |hit| {
        if (std.mem.eql(u8, hit.sink, name)) return true;
    }
    return false;
}

test "zenith.csp_hooks: meta CSP enforces eval, timers, inline scripts, handlers, base-uri, and keeps sink_observer active" {
    const session = testing.test_session;
    const prev_csp = session.csp_enforce;
    const prev_obs = session.sink_observer;
    defer {
        session.csp_enforce = prev_csp;
        session.sink_observer = prev_obs;
    }

    var obs = sink_observer.SinkObserver.init(testing.allocator, true);
    defer obs.deinit();

    session.csp_enforce = true;
    session.sink_observer = &obs;

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);

    frame.url = "https://app.example.test/";
    frame.origin = "https://app.example.test";

    try expectJs(frame, "typeof window.__z_probe__ === 'function' && (window.__z_probe__('tok-s6'), true)");
    try testing.expectEqual(@as(usize, 1), obs.probe_hits.items.len);
    try testing.expectString("tok-s6", obs.probe_hits.items[0]);

    try expectJs(frame,
        \\(() => {
        \\  const m = document.createElement('meta');
        \\  m.setAttribute('http-equiv', 'Content-Security-Policy');
        \\  m.setAttribute('content', "script-src 'self'; base-uri 'self'");
        \\  document.head.appendChild(m);
        \\  return true;
        \\})()
    );
    try testing.expectEqual(@as(usize, 1), frame.csp.rawPolicies().len);

    try expectJs(frame, "(() => { try { eval('1+1'); return false; } catch (e) { return e instanceof EvalError; } })()");
    try expectJs(frame, "(() => { try { new Function('return 2'); return false; } catch (e) { return e instanceof EvalError; } })()");
    try expectJs(frame, "setTimeout('window.__st = 1', 0) === 0");
    try expectJs(frame, "setInterval('window.__si = 1', 0) === 0");

    try expectJs(frame,
        \\(() => {
        \\  const s = document.createElement('script');
        \\  s.textContent = 'window.__inl = 1';
        \\  document.body.appendChild(s);
        \\  return window.__inl === undefined;
        \\})()
    );
    try expectJs(frame,
        \\(() => {
        \\  const d = document.createElement('div');
        \\  d.setAttribute('onclick', 'window.__attr = 1');
        \\  document.body.appendChild(d);
        \\  d.click();
        \\  return window.__attr === undefined;
        \\})()
    );
    try expectJs(frame,
        \\(() => {
        \\  const b = document.createElement('base');
        \\  b.setAttribute('href', 'https://evil.example.org/');
        \\  document.head.appendChild(b);
        \\  return true;
        \\})()
    );
    try testing.expect(frame.base_url == null);

    try testing.expect(hasSinkKind(&obs, "eval"));
    try testing.expect(hasSinkKind(&obs, "Function"));
    try testing.expect(hasSinkKind(&obs, "setTimeout.string"));
    try testing.expect(hasSinkKind(&obs, "setInterval.string"));
    try testing.expect(frame.csp.violations().len >= 6);
}

test "zenith.csp_hooks: HTTP sandbox blocks eval, timers, inline scripts, handlers, and dynamic import while meta/report-only is ignored" {
    const session = testing.test_session;
    const prev_csp = session.csp_enforce;
    defer session.csp_enforce = prev_csp;
    session.csp_enforce = true;

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        try frame.document.injectBlank(frame);
        frame.url = "https://app.example.test/";
        frame.origin = "https://app.example.test";

        try frame.csp.addHeader("sandbox; script-src * 'unsafe-inline' 'unsafe-eval'", false, false);
        syncCodeGen(frame);

        try expectJs(frame, "(() => { try { eval('1+1'); return false; } catch (e) { return e instanceof EvalError; } })()");
        try expectJs(frame, "(() => { try { new Function('return 2'); return false; } catch (e) { return e instanceof EvalError; } })()");
        try expectJs(frame, "setTimeout('window.__st = 1', 0) === 0");
        try expectJs(frame, "setInterval('window.__si = 1', 0) === 0");
        try expectJs(frame,
            \\(() => {
            \\  const s = document.createElement('script');
            \\  s.textContent = 'window.__inl = 1';
            \\  document.body.appendChild(s);
            \\  const d = document.createElement('div');
            \\  d.setAttribute('onclick', 'window.__attr = 1');
            \\  document.body.appendChild(d);
            \\  d.click();
            \\  return window.__inl === undefined && window.__attr === undefined;
            \\})()
        );

        {
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            const rej = blockDynamicImport(frame.js, "https://app.example.test/mod.js", &ls.local);
            try testing.expect(rej != null);
            (js.Promise{ .local = &ls.local, .handle = rej.? }).markAsHandled();
        }

        try testing.expect(frame.csp.violations().len >= 7);
        for (frame.csp.violations()) |v| {
            try testing.expectString("sandbox", v.directive);
        }
    }

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        try frame.document.injectBlank(frame);
        frame.url = "https://app.example.test/";
        frame.origin = "https://app.example.test";

        try frame.csp.addHeader("sandbox", false, true);
        try expectJs(frame,
            \\(() => {
            \\  const m = document.createElement('meta');
            \\  m.setAttribute('http-equiv', 'Content-Security-Policy');
            \\  m.setAttribute('content', 'sandbox');
            \\  document.head.appendChild(m);
            \\  return true;
            \\})()
        );
        syncCodeGen(frame);

        try expectJs(frame, "eval('1+1') === 2 && new Function('return 3')() === 3");
        try expectJs(frame,
            \\(() => {
            \\  const s = document.createElement('script');
            \\  s.textContent = 'window.__inlOk = 1';
            \\  document.body.appendChild(s);
            \\  const d = document.createElement('div');
            \\  d.setAttribute('onclick', 'window.__attrOk = 1');
            \\  document.body.appendChild(d);
            \\  d.click();
            \\  return window.__inlOk === 1 && window.__attrOk === 1;
            \\})()
        );
        {
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            try testing.expect(blockDynamicImport(frame.js, "https://app.example.test/mod.js", &ls.local) == null);
        }
        try testing.expectEqual(@as(usize, 0), frame.csp.violations().len);
    }

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        try frame.document.injectBlank(frame);
        frame.url = "https://app.example.test/";
        frame.origin = "https://app.example.test";

        frame.csp.inheritSandboxBlock();
        syncCodeGen(frame);

        try testing.expectEqual(@as(usize, 0), frame.csp.policies.items.len);
        try expectJs(frame, "(() => { try { eval('1+1'); return false; } catch (e) { return e instanceof EvalError; } })()");
        try expectJs(frame, "(() => { try { new Function('return 2'); return false; } catch (e) { return e instanceof EvalError; } })()");
        try expectJs(frame, "setTimeout('window.__st = 1', 0) === 0");
        try testing.expectEqual(@as(usize, 3), frame.csp.violations().len);
        for (frame.csp.violations()) |v| {
            try testing.expectString("sandbox", v.directive);
            try testing.expectString("sandbox", v.policy);
        }
    }
}

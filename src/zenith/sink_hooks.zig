const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../browser/js/js.zig");
const bridge = @import("../browser/js/bridge.zig");
const TaggedOpaque = @import("../browser/js/TaggedOpaque.zig");
const Frame = @import("../browser/Frame.zig");
const Node = @import("../browser/webapi/Node.zig");
const Element = @import("../browser/webapi/Element.zig");
const ShadowRoot = @import("../browser/webapi/ShadowRoot.zig");
const Document = @import("../browser/webapi/Document.zig");
const Range = @import("../browser/webapi/Range.zig");
const DOMParser = @import("../browser/webapi/DOMParser.zig");
const Location = @import("../browser/webapi/Location.zig");
const Window = @import("../browser/webapi/Window.zig");

const sink_observer = @import("sink_observer.zig");

const v8 = js.v8;
const CallbackFn = *const fn (?*const v8.FunctionCallbackInfo) callconv(.c) void;

const SINK_EXTRACT_BUF_BYTES: usize = sink_observer.MAX_SNIPPET_BYTES + 16;

pub fn frameId(frame: *const Frame, buf: *[32]u8) []const u8 {
    if (frame.parent == null) return "main";
    return std.fmt.bufPrint(buf, "f{d}", .{frame._frame_id}) catch "iframe";
}

pub fn captureStack(frame: *Frame, buf: []u8) []const u8 {
    const isolate = frame.js.isolate.handle;
    var hs: v8.HandleScope = undefined;
    v8.v8__HandleScope__CONSTRUCT(&hs, isolate);
    defer v8.v8__HandleScope__DESTRUCT(&hs);

    var writer: std.Io.Writer = .fixed(buf);
    if (v8.v8__StackTrace__CurrentStackTrace__STATIC(isolate, 8)) |stack_handle| {
        js.writeStackTrace(isolate, stack_handle, &writer) catch {};
    }
    return writer.buffered();
}

pub fn recordSink(frame: *Frame, kind: sink_observer.SinkKind, value: []const u8) void {
    const obs = frame._session.sink_observer orelse return;
    if (!obs.enabled or value.len == 0) return;
    var stack_buf: [sink_observer.MAX_STACK_BYTES]u8 = undefined;
    const stack = captureStack(frame, &stack_buf);
    var fid_buf: [32]u8 = undefined;
    const fid = frameId(frame, &fid_buf);
    obs.recordSink(kind, value, stack, fid);
}

pub fn onAttributeChange(frame: *Frame, element: *const Element, attr_name: []const u8, attr_val: []const u8) void {
    const obs = frame._session.sink_observer orelse return;
    if (!obs.enabled or attr_val.len == 0) return;
    if (attr_name.len > 2 and std.ascii.startsWithIgnoreCase(attr_name, "on")) {
        recordSink(frame, .@"setAttribute.event", attr_val);
        return;
    }
    if (std.ascii.eqlIgnoreCase(attr_name, "src")) {
        switch (element.getTag()) {
            .script => recordSink(frame, .@"script.src", attr_val),
            .iframe => recordSink(frame, .@"iframe.src", attr_val),
            else => recordSink(frame, .@"setAttribute.url", attr_val),
        }
        return;
    }
    if (element.getTag() == .iframe and std.ascii.eqlIgnoreCase(attr_name, "srcdoc")) {
        recordSink(frame, .@"iframe.srcdoc", attr_val);
        return;
    }
    if (std.ascii.eqlIgnoreCase(attr_name, "href") or
        std.ascii.eqlIgnoreCase(attr_name, "action") or
        std.ascii.eqlIgnoreCase(attr_name, "formaction") or
        std.ascii.eqlIgnoreCase(attr_name, "data") or
        std.ascii.eqlIgnoreCase(attr_name, "xlink:href"))
    {
        recordSink(frame, .@"setAttribute.url", attr_val);
    }
}

pub fn onNavigatedWithinDocument(ptr: *anyopaque, ev: *const lp.Notification.FrameNavigatedWithinDocument) anyerror!void {
    const obs: *sink_observer.SinkObserver = @ptrCast(@alignCast(ptr));
    obs.recordRoute(ev.url);
}

pub fn onInlineScript(frame: *Frame, source: []const u8, from_parser: bool) void {
    if (!from_parser) {
        recordSink(frame, .@"script.text", source);
    }
}

pub fn recordDynamicImport(ctx: *js.Context, specifier: []const u8) void {
    if (ctx.global == .frame) {
        recordSink(ctx.global.frame, .dynamic_import, specifier);
    }
}

const ActiveFrame = struct {
    isolate: *v8.Isolate,
    v8_ctx: *const v8.Context,
    frame: *Frame,
};

inline fn activeFrame(raw_info: ?*const v8.FunctionCallbackInfo) ?ActiveFrame {
    const info = raw_info orelse return null;
    const isolate = v8.v8__FunctionCallbackInfo__GetIsolate(info) orelse return null;
    const ctx, const v8_ctx = js.Context.fromIsolate(.{ .handle = isolate }) orelse return null;
    if (ctx.env.terminatePending()) return null;
    const frame = switch (ctx.global) {
        .frame => |f| f,
        .worker => return null,
    };
    return .{
        .isolate = isolate,
        .v8_ctx = v8_ctx,
        .frame = frame,
    };
}

inline fn activeSinkFrame(raw_info: ?*const v8.FunctionCallbackInfo) ?ActiveFrame {
    const af = activeFrame(raw_info) orelse return null;
    const obs = af.frame._session.sink_observer orelse return null;
    if (!obs.enabled) return null;
    return af;
}

const NullHandling = enum {
    stringify,
    null_is_empty,
    null_or_undef_is_empty,
};

const CoerceResult = union(enum) {
    empty,
    symbol,
    exception,
    string: struct {
        v8_str: *const v8.String,
        was_coerced: bool,
    },
};

fn coerceToV8String(
    v8_ctx: *const v8.Context,
    val: *const v8.Value,
    comptime null_handling: NullHandling,
) CoerceResult {
    switch (null_handling) {
        .stringify => {},
        .null_is_empty => if (v8.v8__Value__IsNull(val)) return .empty,
        .null_or_undef_is_empty => if (v8.v8__Value__IsNullOrUndefined(val)) return .empty,
    }
    if (v8.v8__Value__IsSymbol(val)) return .symbol;
    if (v8.v8__Value__IsString(val)) {
        return .{ .string = .{ .v8_str = @ptrCast(val), .was_coerced = false } };
    }
    const v8_str = v8.v8__Value__ToString(val, v8_ctx) orelse return .exception;
    return .{ .string = .{ .v8_str = v8_str, .was_coerced = true } };
}

inline fn readV8StringUtf8(isolate: *v8.Isolate, v8_str: *const v8.String, buf: []u8) []const u8 {
    const n = v8.v8__String__WriteUtf8(v8_str, isolate, buf.ptr, buf.len, v8.WRITE_REPLACE_INVALID_UTF8, null);
    return buf[0..n];
}

fn forwardWithArgs(
    af: ActiveFrame,
    info: *const v8.FunctionCallbackInfo,
    comptime orig: CallbackFn,
    args: []const *const v8.Value,
) void {
    const this_obj = v8.v8__FunctionCallbackInfo__This(info) orelse return;
    const data = v8.v8__FunctionCallbackInfo__Data(info);
    const orig_fn = v8.v8__Function__New__DEFAULT2(af.v8_ctx, orig, data) orelse return;
    const c_args: ?[*]const ?*v8.Value = if (args.len == 0) null else @ptrCast(args.ptr);
    if (v8.v8__Function__Call(@ptrCast(orig_fn), af.v8_ctx, @ptrCast(this_obj), @intCast(args.len), c_args)) |res| {
        var rv: v8.ReturnValue = undefined;
        v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
        v8.v8__ReturnValue__Set(rv, res);
    }
}

fn forwardWithPatchedPrefix(
    af: ActiveFrame,
    info: *const v8.FunctionCallbackInfo,
    comptime orig: CallbackFn,
    patched: []const *const v8.Value,
) void {
    const argc: usize = @intCast(@max(v8.v8__FunctionCallbackInfo__Length(info), 0));
    var stack_args: [16]*const v8.Value = undefined;
    const heap_args: ?[]*const v8.Value = if (argc > stack_args.len)
        af.frame._session.browser.allocator.alloc(*const v8.Value, argc) catch {
            orig(info);
            return;
        }
    else
        null;
    defer if (heap_args) |ha| af.frame._session.browser.allocator.free(ha);

    const args = if (heap_args) |ha| ha else stack_args[0..argc];
    for (0..argc) |i| {
        if (i < patched.len) {
            args[i] = patched[i];
        } else {
            args[i] = v8.v8__FunctionCallbackInfo__INDEX(info, @intCast(i)).?;
        }
    }
    forwardWithArgs(af, info, orig, args);
}

fn canDocumentWrite(doc: *const Document, call_frame: *const Frame) bool {
    const frame = doc._frame orelse call_frame;
    if (doc._type == .xml) return false;
    if (doc._throw_on_dynamic_markup_insertion_counter > 0) return false;
    if (doc._active_parser_aborted or doc._navigated_away) return false;
    const has_insertion_point = doc._script_created_parser != null or
        (doc._current_script != null and doc._current_script_parser_blocking and frame._load_state == .parsing);
    if (!has_insertion_point and doc._ignore_destructive_writes_counter > 0) return false;
    return true;
}

inline fn unwrapThis(comptime T: type, isolate: *v8.Isolate, info: *const v8.FunctionCallbackInfo) ?*T {
    const this_obj = v8.v8__FunctionCallbackInfo__This(info) orelse return null;
    return TaggedOpaque.fromJS(*T, isolate, this_obj) catch null;
}

fn recordAndForwardArg0(
    af: ActiveFrame,
    target_frame: *Frame,
    info: *const v8.FunctionCallbackInfo,
    comptime orig: CallbackFn,
    kind: sink_observer.SinkKind,
    comptime null_handling: NullHandling,
) void {
    const arg0 = v8.v8__FunctionCallbackInfo__INDEX(info, 0) orelse return orig(info);

    var hs: v8.HandleScope = undefined;
    v8.v8__HandleScope__CONSTRUCT(&hs, af.isolate);
    defer v8.v8__HandleScope__DESTRUCT(&hs);

    switch (coerceToV8String(af.v8_ctx, arg0, null_handling)) {
        .exception => return,
        .empty, .symbol => return orig(info),
        .string => |s| {
            var buf: [SINK_EXTRACT_BUF_BYTES]u8 = undefined;
            const text = readV8StringUtf8(af.isolate, s.v8_str, &buf);
            if (text.len > 0) {
                recordSink(target_frame, kind, text);
            }
            if (!s.was_coerced) return orig(info);
            const patched = [_]*const v8.Value{@ptrCast(s.v8_str)};
            forwardWithPatchedPrefix(af, info, orig, &patched);
        },
    }
}

fn wrapSetter(comptime acc: bridge.Accessor, comptime wrapped: CallbackFn) bridge.Accessor {
    var out = acc;
    out.setter = wrapped;
    return out;
}

fn wrapGetter(comptime acc: bridge.Accessor, comptime wrapped: CallbackFn) bridge.Accessor {
    var out = acc;
    out.getter = wrapped;
    return out;
}

fn wrapFunc(comptime func: bridge.Function, comptime wrapped: CallbackFn) bridge.Function {
    var out = func;
    out.func = wrapped;
    return out;
}

fn wrapArg0Sink(
    comptime orig: CallbackFn,
    comptime ReceiverT: ?type,
    comptime min_argc: c_int,
    comptime kind: sink_observer.SinkKind,
    comptime null_handling: NullHandling,
) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= min_argc) {
                    if (comptime ReceiverT) |RT| {
                        if (unwrapThis(RT, af.isolate, info) == null) return orig(raw_info);
                    }
                    recordAndForwardArg0(af, af.frame, info, orig, kind, null_handling);
                    return;
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapInsertAdjacentHtml(comptime orig: CallbackFn) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= 2) {
                    if (unwrapThis(Element, af.isolate, info) == null) return orig(raw_info);
                    const raw_pos = v8.v8__FunctionCallbackInfo__INDEX(info, 0) orelse return orig(raw_info);
                    const raw_html = v8.v8__FunctionCallbackInfo__INDEX(info, 1) orelse return orig(raw_info);

                    var hs: v8.HandleScope = undefined;
                    v8.v8__HandleScope__CONSTRUCT(&hs, af.isolate);
                    defer v8.v8__HandleScope__DESTRUCT(&hs);

                    // Coerce position (arg0) before html (arg1) to preserve WebIDL conversion order.
                    const pos_res = switch (coerceToV8String(af.v8_ctx, raw_pos, .stringify)) {
                        .exception => return,
                        .empty, .symbol => return orig(raw_info),
                        .string => |s| s,
                    };
                    const pos_val: *const v8.Value = @ptrCast(pos_res.v8_str);

                    switch (coerceToV8String(af.v8_ctx, raw_html, .stringify)) {
                        .exception => return,
                        .empty, .symbol => {
                            if (!pos_res.was_coerced) return orig(raw_info);
                            const patched = [_]*const v8.Value{ pos_val, raw_html };
                            forwardWithPatchedPrefix(af, info, orig, &patched);
                            return;
                        },
                        .string => |html_res| {
                            var buf: [SINK_EXTRACT_BUF_BYTES]u8 = undefined;
                            const text = readV8StringUtf8(af.isolate, html_res.v8_str, &buf);
                            if (text.len > 0) {
                                recordSink(af.frame, .insertAdjacentHTML, text);
                            }
                            if (!pos_res.was_coerced and !html_res.was_coerced) return orig(raw_info);
                            const patched = [_]*const v8.Value{ pos_val, @ptrCast(html_res.v8_str) };
                            forwardWithPatchedPrefix(af, info, orig, &patched);
                            return;
                        },
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapElementInnerHtmlSetter(comptime orig: CallbackFn) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= 1) {
                    if (unwrapThis(Element, af.isolate, info)) |el| {
                        const kind: sink_observer.SinkKind = if (el.getTag() == .script) .@"script.text" else .innerHTML;
                        recordAndForwardArg0(af, af.frame, info, orig, kind, .null_is_empty);
                        return;
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapDocumentLocationSetter(comptime orig: CallbackFn) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= 1) {
                    if (unwrapThis(Document, af.isolate, info)) |doc| {
                        if (doc._type == .html) {
                            if (doc._frame) |target_frame| {
                                recordAndForwardArg0(af, target_frame, info, orig, .@"location.href", .stringify);
                                return;
                            }
                        }
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapDocumentWrite(comptime orig: CallbackFn, comptime append_newline: bool) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (unwrapThis(Document, af.isolate, info)) |doc| {
                    if (canDocumentWrite(doc, af.frame)) {
                        const argc: usize = @intCast(@max(v8.v8__FunctionCallbackInfo__Length(info), 0));
                        var hs: v8.HandleScope = undefined;
                        v8.v8__HandleScope__CONSTRUCT(&hs, af.isolate);
                        defer v8.v8__HandleScope__DESTRUCT(&hs);

                        var stack_args: [16]*const v8.Value = undefined;
                        const heap_args: ?[]*const v8.Value = if (argc > stack_args.len)
                            af.frame._session.browser.allocator.alloc(*const v8.Value, argc) catch {
                                orig(raw_info);
                                return;
                            }
                        else
                            null;
                        defer if (heap_args) |ha| af.frame._session.browser.allocator.free(ha);
                        const coerced_args = if (heap_args) |ha| ha else stack_args[0..argc];

                        var buf: [SINK_EXTRACT_BUF_BYTES]u8 = undefined;
                        var pos: usize = 0;
                        var any_coerced = false;
                        var hit_symbol = false;
                        var i: usize = 0;
                        while (i < argc) : (i += 1) {
                            const raw_arg = v8.v8__FunctionCallbackInfo__INDEX(info, @intCast(i)).?;
                            if (hit_symbol or pos >= buf.len) {
                                coerced_args[i] = raw_arg;
                                continue;
                            }
                            switch (coerceToV8String(af.v8_ctx, raw_arg, .stringify)) {
                                .exception => return,
                                .symbol => {
                                    hit_symbol = true;
                                    coerced_args[i] = raw_arg;
                                },
                                .empty => {
                                    coerced_args[i] = raw_arg;
                                },
                                .string => |s| {
                                    coerced_args[i] = @ptrCast(s.v8_str);
                                    if (s.was_coerced) any_coerced = true;
                                    const chunk = readV8StringUtf8(af.isolate, s.v8_str, buf[pos..]);
                                    pos += chunk.len;
                                },
                            }
                        }

                        if (!hit_symbol) {
                            if (append_newline and pos < buf.len) {
                                buf[pos] = '\n';
                                pos += 1;
                            }
                            if (pos > 0) {
                                recordSink(af.frame, if (append_newline) .@"document.writeln" else .@"document.write", buf[0..pos]);
                            }
                        }
                        if (!any_coerced) return orig(raw_info);
                        forwardWithArgs(af, info, orig, coerced_args);
                        return;
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapDomParserParseFromString(comptime orig: CallbackFn) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= 2) {
                    if (unwrapThis(DOMParser, af.isolate, info)) |parser| {
                        if (parser._frame.get()) |target_frame| {
                            recordAndForwardArg0(af, target_frame, info, orig, .@"DOMParser.parseFromString", .stringify);
                            return;
                        }
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapWindowNameGetter(comptime orig: CallbackFn) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeFrame(raw_info)) |af| {
                if (unwrapThis(Window, af.isolate, raw_info.?)) |win| {
                    if (win._frame.get()) |target_frame| {
                        if (target_frame._session.sink_observer) |obs| {
                            obs.markWindowNameRead();
                        }
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapWindowTimer(comptime orig: CallbackFn, comptime is_interval: bool) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= 1) {
                    if (v8.v8__FunctionCallbackInfo__INDEX(info, 0)) |arg0| {
                        if (!v8.v8__Value__IsFunction(arg0)) {
                            const win = unwrapThis(Window, af.isolate, info) orelse return orig(raw_info);
                            const target_frame = win._frame.get() orelse return orig(raw_info);
                            const has_obs = if (target_frame._session.sink_observer) |obs| obs.enabled else false;
                            if (has_obs or target_frame.csp.enabled) {
                                var hs: v8.HandleScope = undefined;
                                v8.v8__HandleScope__CONSTRUCT(&hs, af.isolate);
                                defer v8.v8__HandleScope__DESTRUCT(&hs);

                                switch (coerceToV8String(af.v8_ctx, arg0, .stringify)) {
                                    .exception => return,
                                    .empty, .symbol => return orig(raw_info),
                                    .string => |s| {
                                        var buf: [SINK_EXTRACT_BUF_BYTES]u8 = undefined;
                                        const code_str = readV8StringUtf8(af.isolate, s.v8_str, &buf);
                                        if (has_obs and code_str.len > 0) {
                                            recordSink(target_frame, if (is_interval) .@"setInterval.string" else .@"setTimeout.string", code_str);
                                        }
                                        if (target_frame.csp.enabled and !target_frame.csp.allowEval(true, code_str)) {
                                            var rv: v8.ReturnValue = undefined;
                                            v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
                                            v8.v8__ReturnValue__Set(rv, @ptrCast(v8.v8__Integer__NewFromUnsigned(af.isolate, 0)));
                                            return;
                                        }
                                        if (!s.was_coerced) return orig(raw_info);
                                        const patched = [_]*const v8.Value{@ptrCast(s.v8_str)};
                                        forwardWithPatchedPrefix(af, info, orig, &patched);
                                        return;
                                    },
                                }
                            }
                        }
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapNodeTextContentSetter(comptime orig: CallbackFn) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= 1) {
                    if (unwrapThis(Node, af.isolate, info)) |node| {
                        if (node._type == .element and node.subtype(Element).getTag() == .script) {
                            recordAndForwardArg0(af, af.frame, info, orig, .@"script.text", .null_or_undef_is_empty);
                            return;
                        }
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

fn wrapHtmlInnerTextSetter(comptime orig: CallbackFn) CallbackFn {
    return struct {
        fn callback(raw_info: ?*const v8.FunctionCallbackInfo) callconv(.c) void {
            if (activeSinkFrame(raw_info)) |af| {
                const info = raw_info.?;
                if (v8.v8__FunctionCallbackInfo__Length(info) >= 1) {
                    if (unwrapThis(Element.Html, af.isolate, info)) |html| {
                        if (html.asElement().getTag() == .script) {
                            recordAndForwardArg0(af, af.frame, info, orig, .@"script.text", .null_is_empty);
                            return;
                        }
                    }
                }
            }
            orig(raw_info);
        }
    }.callback;
}

inline fn eql(comptime a: []const u8, comptime b: []const u8) bool {
    return comptime std.mem.eql(u8, a, b);
}

pub fn wrapMember(comptime JsApi: type, comptime decl_name: [:0]const u8, comptime value: anytype) @TypeOf(value) {
    const ValueT = @TypeOf(value);
    if (comptime ValueT != bridge.Accessor and ValueT != bridge.Function) {
        return value;
    }

    const Target = JsApi.bridge.type;

    if (comptime Target == Element) {
        if (comptime ValueT == bridge.Accessor) {
            if (comptime eql(decl_name, "innerHTML")) return wrapSetter(value, wrapElementInnerHtmlSetter(value.setter.?));
            if (comptime eql(decl_name, "outerHTML")) return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .outerHTML, .null_is_empty));
        } else {
            if (comptime eql(decl_name, "insertAdjacentHTML")) return wrapFunc(value, wrapInsertAdjacentHtml(value.func));
            if (comptime eql(decl_name, "setHTMLUnsafe")) return wrapFunc(value, wrapArg0Sink(value.func, Target, 1, .setHTMLUnsafe, .stringify));
        }
        return value;
    }

    if (comptime Target == ShadowRoot) {
        if (comptime ValueT == bridge.Accessor) {
            if (comptime eql(decl_name, "innerHTML")) return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .innerHTML, .null_is_empty));
        } else {
            if (comptime eql(decl_name, "setHTMLUnsafe")) return wrapFunc(value, wrapArg0Sink(value.func, Target, 1, .setHTMLUnsafe, .stringify));
        }
        return value;
    }

    if (comptime Target == Document) {
        if (comptime ValueT == bridge.Accessor) {
            if (comptime eql(decl_name, "location")) return wrapSetter(value, wrapDocumentLocationSetter(value.setter.?));
        } else {
            if (comptime eql(decl_name, "write")) return wrapFunc(value, wrapDocumentWrite(value.func, false));
            if (comptime eql(decl_name, "writeln")) return wrapFunc(value, wrapDocumentWrite(value.func, true));
            if (comptime eql(decl_name, "parseHTMLUnsafe")) return wrapFunc(value, wrapArg0Sink(value.func, null, 1, .document_parse_html_unsafe, .stringify));
        }
        return value;
    }

    if (comptime Target == Range) {
        if (comptime ValueT == bridge.Function and eql(decl_name, "createContextualFragment")) {
            return wrapFunc(value, wrapArg0Sink(value.func, Target, 1, .createContextualFragment, .stringify));
        }
        return value;
    }

    if (comptime Target == DOMParser) {
        if (comptime ValueT == bridge.Function and eql(decl_name, "parseFromString")) {
            return wrapFunc(value, wrapDomParserParseFromString(value.func));
        }
        return value;
    }

    if (comptime Target == Location) {
        if (comptime ValueT == bridge.Accessor) {
            if (comptime eql(decl_name, "href")) return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .@"location.href", .stringify));
        } else {
            if (comptime eql(decl_name, "assign")) return wrapFunc(value, wrapArg0Sink(value.func, Target, 1, .@"location.assign", .stringify));
            if (comptime eql(decl_name, "replace")) return wrapFunc(value, wrapArg0Sink(value.func, Target, 1, .@"location.replace", .stringify));
        }
        return value;
    }

    if (comptime Target == Window) {
        if (comptime ValueT == bridge.Accessor) {
            if (comptime eql(decl_name, "location")) return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .@"location.href", .stringify));
            if (comptime eql(decl_name, "name")) return wrapGetter(value, wrapWindowNameGetter(value.getter.?));
        } else {
            if (comptime eql(decl_name, "open")) return wrapFunc(value, wrapArg0Sink(value.func, Target, 1, .@"window.open", .null_or_undef_is_empty));
            if (comptime eql(decl_name, "setTimeout")) return wrapFunc(value, wrapWindowTimer(value.func, false));
            if (comptime eql(decl_name, "setInterval")) return wrapFunc(value, wrapWindowTimer(value.func, true));
        }
        return value;
    }

    if (comptime bridge.isCrossOrigin(JsApi) and @hasDecl(JsApi.Meta, "name")) {
        if (comptime eql(JsApi.Meta.name, "CrossOriginWindow")) {
            if (comptime ValueT == bridge.Accessor and eql(decl_name, "location")) {
                return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .@"location.href", .stringify));
            }
        } else if (comptime eql(JsApi.Meta.name, "CrossOriginLocation")) {
            if (comptime ValueT == bridge.Accessor and eql(decl_name, "href")) {
                return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .@"location.href", .stringify));
            }
            if (comptime ValueT == bridge.Function and eql(decl_name, "replace")) {
                return wrapFunc(value, wrapArg0Sink(value.func, Target, 1, .@"location.replace", .stringify));
            }
        }
        return value;
    }

    if (comptime Target == Node) {
        if (comptime ValueT == bridge.Accessor and eql(decl_name, "textContent")) {
            return wrapSetter(value, wrapNodeTextContentSetter(value.setter.?));
        }
        return value;
    }

    if (comptime Target == Element.Html.Script) {
        if (comptime ValueT == bridge.Accessor) {
            if (comptime eql(decl_name, "text")) return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .@"script.text", .stringify));
            if (comptime eql(decl_name, "innerText")) return wrapSetter(value, wrapArg0Sink(value.setter.?, Target, 1, .@"script.text", .stringify));
        }
        return value;
    }

    if (comptime Target == Element.Html) {
        if (comptime ValueT == bridge.Accessor and eql(decl_name, "innerText")) {
            return wrapSetter(value, wrapHtmlInnerTextSetter(value.setter.?));
        }
        return value;
    }

    return value;
}

const testing = @import("../testing.zig");

fn execJsBool(frame: *Frame, expression: [:0]const u8) !bool {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    return value.toBool();
}

fn hasSinkHit(obs: *const sink_observer.SinkObserver, sink_name: []const u8, needle: []const u8) bool {
    for (obs.sinkHits()) |hit| {
        if (std.mem.eql(u8, hit.sink, sink_name) and std.mem.indexOf(u8, hit.snippet, needle) != null) {
            return true;
        }
    }
    return false;
}

test "zenith.sink_hooks: comptime wrapMember pointer stability across call sites" {
    const a = wrapMember(Element.JsApi, "innerHTML", Element.JsApi.innerHTML);
    const b = wrapMember(Element.JsApi, "innerHTML", Element.JsApi.innerHTML);
    try testing.expectEqual(@intFromPtr(a.setter.?), @intFromPtr(b.setter.?));
    try testing.expect(@intFromPtr(a.setter.?) != @intFromPtr(Element.JsApi.innerHTML.setter.?));

    const la = wrapMember(Location.JsApi, "href", Location.JsApi.href);
    const lb = wrapMember(Location.JsApi, "href", Location.JsApi.href);
    try testing.expectEqual(@intFromPtr(la.setter.?), @intFromPtr(lb.setter.?));

    const untouched = wrapMember(Element.JsApi, "id", Element.JsApi.id);
    try testing.expectEqual(@intFromPtr(untouched.setter.?), @intFromPtr(Element.JsApi.id.setter.?));
}

test "zenith.sink_hooks: B5 connected empty script innerHTML executes once and fragment-parsed script stays inert" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);

    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  window.connected_inner_count = 0;
        \\  const s_conn = document.createElement('script');
        \\  document.head.appendChild(s_conn);
        \\  if (window.connected_inner_count !== 0) return false;
        \\  s_conn.innerHTML = 'window.connected_inner_count++;';
        \\  if (window.connected_inner_count !== 1) return false;
        \\  s_conn.innerHTML = 'window.connected_inner_count += 10;';
        \\  return window.connected_inner_count === 1;
        \\})()
    ));

    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  window.fragment_inert_count = 0;
        \\  const host = document.createElement('div');
        \\  document.head.appendChild(host);
        \\  host.innerHTML = '<script><' + '/script>';
        \\  const inert = host.querySelector('script');
        \\  inert.innerHTML = 'window.fragment_inert_count += 100;';
        \\  return window.fragment_inert_count === 0;
        \\})()
    ));
}

test "zenith.sink_hooks: binding layer, attributeChange funnel, route notifications, and edge cases" {
    const session = testing.test_session;
    const prev_obs = session.sink_observer;
    const prev_csp = session.csp_enforce;
    defer {
        session.sink_observer = prev_obs;
        session.csp_enforce = prev_csp;
    }

    var obs = sink_observer.SinkObserver.init(testing.allocator, true);
    defer obs.deinit();

    session.sink_observer = &obs;
    session.csp_enforce = true;
    try session.notification.register(.frame_navigated_within_document, &obs, onNavigatedWithinDocument);
    defer session.notification.unregister(.frame_navigated_within_document, &obs);

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);
    frame.url = "https://app.example.test/start";
    frame.origin = "https://app.example.test";

    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  const div = document.createElement('div');
        \\  document.body.appendChild(div);
        \\  div.innerHTML = '<span>c_inner</span>';
        \\  div.innerHTML = null;
        \\  div.insertAdjacentHTML('beforeend', '<i>c_adj</i>');
        \\  div.setHTMLUnsafe('<b>c_unsafe</b>');
        \\  const outerHost = document.createElement('p');
        \\  div.appendChild(outerHost);
        \\  outerHost.outerHTML = '<em>c_outer</em>';
        \\
        \\  const shHost = document.createElement('div');
        \\  document.body.appendChild(shHost);
        \\  const sr = shHost.attachShadow({ mode: 'open' });
        \\  sr.innerHTML = '<u>c_shadow_in</u>';
        \\  sr.setHTMLUnsafe('<s>c_shadow_u</s>');
        \\
        \\  Document.parseHTMLUnsafe('<p>c_parse_unsafe</p>');
        \\  new DOMParser().parseFromString('<p>c_domparser</p>', 'text/html');
        \\  const r = document.createRange();
        \\  r.selectNodeContents(div);
        \\  r.createContextualFragment('<p>c_range</p>');
        \\
        \\  const s1 = document.createElement('script');
        \\  s1.text = '/*c_stext*/';
        \\  const s2 = document.createElement('script');
        \\  s2.textContent = '/*c_stextc*/';
        \\  const s3 = document.createElement('script');
        \\  s3.innerHTML = '/*c_sinner*/';
        \\  const s4 = document.createElement('script');
        \\  Object.getOwnPropertyDescriptor(HTMLElement.prototype, 'innerText').set.call(s4, '/*c_html_it*/');
        \\  const s5 = document.createElement('script');
        \\  s5.src = 'https://app.example.test/c_ssrc.js';
        \\
        \\  const ifr = document.createElement('iframe');
        \\  ifr.src = 'https://app.example.test/c_ifsrc';
        \\  ifr.srcdoc = '<p>c_ifsrcdoc</p>';
        \\
        \\  const a = document.createElement('a');
        \\  const attr = document.createAttribute('href');
        \\  attr.value = 'javascript:c_attrnode';
        \\  a.setAttributeNode(attr);
        \\  a.setAttribute('onclick', 'c_onevent()');
        \\
        \\  const cloned = a.cloneNode(true);
        \\  if (!cloned) return false;
        \\
        \\  const _n = window.name;
        \\  void _n;
        \\  window.open(null);
        \\  window.open('https://app.example.test/c_wopen');
        \\
        \\  // Throwing toString must propagate exception without recording or double-invoking.
        \\  let toStringCalls = 0;
        \\  let threw = false;
        \\  try {
        \\    div.innerHTML = { toString() { toStringCalls++; throw new RangeError('boom'); } };
        \\  } catch (e) {
        \\    threw = (e instanceof RangeError) && e.message === 'boom';
        \\  }
        \\  if (!threw || toStringCalls !== 1) return false;
        \\
        \\  // Symbol argument on setTimeout throws TypeError cleanly.
        \\  let symThrew = false;
        \\  try { setTimeout(Symbol('x'), 0); } catch (e) { symThrew = (e instanceof TypeError); }
        \\  if (!symThrew) return false;
        \\
        \\  // XML document.write throws InvalidStateError and must not record a sink.
        \\  const xmlDoc = new DOMParser().parseFromString('<root/>', 'text/xml');
        \\  let xmlThrew = false;
        \\  try { xmlDoc.write('c_xml_blocked'); } catch (e) { xmlThrew = true; }
        \\  if (!xmlThrew) return false;
        \\
        \\  // History API route tracking via session.notification.
        \\  history.pushState({}, '', '/route-push');
        \\  history.replaceState({}, '', '/route-replace');
        \\
        \\  // Window.location setter records location.href.
        \\  window.location = 'https://app.example.test/c_winloc';
        \\  return true;
        \\})()
    ));

    try testing.expect(hasSinkHit(&obs, "innerHTML", "c_inner"));
    try testing.expect(!hasSinkHit(&obs, "innerHTML", "null"));
    try testing.expect(hasSinkHit(&obs, "insertAdjacentHTML", "c_adj"));
    try testing.expect(hasSinkHit(&obs, "setHTMLUnsafe", "c_unsafe"));
    try testing.expect(hasSinkHit(&obs, "outerHTML", "c_outer"));
    try testing.expect(hasSinkHit(&obs, "innerHTML", "c_shadow_in"));
    try testing.expect(hasSinkHit(&obs, "setHTMLUnsafe", "c_shadow_u"));
    try testing.expect(hasSinkHit(&obs, "Document.parseHTMLUnsafe", "c_parse_unsafe"));
    try testing.expect(hasSinkHit(&obs, "DOMParser.parseFromString", "c_domparser"));
    try testing.expect(hasSinkHit(&obs, "createContextualFragment", "c_range"));
    try testing.expect(hasSinkHit(&obs, "script.text", "c_stext"));
    try testing.expect(hasSinkHit(&obs, "script.text", "c_stextc"));
    try testing.expect(hasSinkHit(&obs, "script.text", "c_sinner"));
    try testing.expect(hasSinkHit(&obs, "script.text", "c_html_it"));
    try testing.expect(hasSinkHit(&obs, "script.src", "c_ssrc.js"));
    try testing.expect(hasSinkHit(&obs, "iframe.src", "c_ifsrc"));
    try testing.expect(hasSinkHit(&obs, "iframe.srcdoc", "c_ifsrcdoc"));
    try testing.expect(hasSinkHit(&obs, "setAttribute.url", "c_attrnode"));
    try testing.expect(hasSinkHit(&obs, "setAttribute.event", "c_onevent"));
    try testing.expect(hasSinkHit(&obs, "window.open", "c_wopen"));
    try testing.expect(!hasSinkHit(&obs, "document.write", "c_xml_blocked"));
    try testing.expect(hasSinkHit(&obs, "location.href", "c_winloc"));
    try testing.expect(obs.didReadWindowName());

    var saw_push = false;
    var saw_replace = false;
    for (obs.routeHistory()) |r| {
        if (std.mem.endsWith(u8, r, "/route-push")) saw_push = true;
        if (std.mem.endsWith(u8, r, "/route-replace")) saw_replace = true;
    }
    try testing.expect(saw_push);
    try testing.expect(saw_replace);
}

test "zenith.sink_hooks: document.write/writeln, unforgeable location methods, and cross-frame timer CSP" {
    const session = testing.test_session;
    const prev_obs = session.sink_observer;
    const prev_csp = session.csp_enforce;
    defer {
        session.sink_observer = prev_obs;
        session.csp_enforce = prev_csp;
    }

    var obs = sink_observer.SinkObserver.init(testing.allocator, true);
    defer obs.deinit();
    session.sink_observer = &obs;
    session.csp_enforce = true;

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);
    frame.url = "https://app.example.test/";
    frame.origin = "https://app.example.test";
    try frame.js.setOrigin(frame.origin);

    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  const ifr = document.createElement('iframe');
        \\  document.body.appendChild(ifr);
        \\  const idoc = ifr.contentDocument;
        \\  idoc.open();
        \\  idoc.write('<b>c_dw_', 'part2</b>');
        \\  idoc.writeln('<i>c_dwln</i>');
        \\  idoc.close();
        \\
        \\  // Cross-frame CSP on iframe blocks string setTimeout returning 0 while parent has no CSP.
        \\  const meta = idoc.createElement('meta');
        \\  meta.setAttribute('http-equiv', 'Content-Security-Policy');
        \\  meta.setAttribute('content', "script-src 'self'");
        \\  idoc.head.appendChild(meta);
        \\  if (ifr.contentWindow.setTimeout('window.__xframe_st = 1', 0) !== 0) return false;
        \\  if (ifr.contentWindow.setInterval('window.__xframe_si = 1', 0) !== 0) return false;
        \\
        \\  // Unforgeable Location methods and Document.location setter.
        \\  ifr.contentWindow.location.href = 'https://app.example.test/c_loc_href';
        \\  ifr.contentWindow.location.assign('https://app.example.test/c_loc_assign');
        \\  ifr.contentWindow.location.replace('https://app.example.test/c_loc_replace');
        \\  idoc.location = 'https://app.example.test/c_doc_loc';
        \\  return true;
        \\})()
    ));

    try testing.expect(hasSinkHit(&obs, "document.write", "<b>c_dw_part2</b>"));
    try testing.expect(hasSinkHit(&obs, "document.writeln", "<i>c_dwln</i>\n"));
    try testing.expect(hasSinkHit(&obs, "setTimeout.string", "window.__xframe_st = 1"));
    try testing.expect(hasSinkHit(&obs, "setInterval.string", "window.__xframe_si = 1"));
    try testing.expect(hasSinkHit(&obs, "location.href", "c_loc_href"));
    try testing.expect(hasSinkHit(&obs, "location.assign", "c_loc_assign"));
    try testing.expect(hasSinkHit(&obs, "location.replace", "c_loc_replace"));
    try testing.expect(hasSinkHit(&obs, "location.href", "c_doc_loc"));
}

test "zenith.sink_hooks: stateful toString is called once without TOCTOU across sinks and timers" {
    const session = testing.test_session;
    const prev_obs = session.sink_observer;
    const prev_csp = session.csp_enforce;
    defer {
        session.sink_observer = prev_obs;
        session.csp_enforce = prev_csp;
    }

    var obs = sink_observer.SinkObserver.init(testing.allocator, true);
    defer obs.deinit();
    session.sink_observer = &obs;
    session.csp_enforce = true;

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);
    frame.url = "https://app.example.test/";
    frame.origin = "https://app.example.test";
    try frame.js.setOrigin(frame.origin);

    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  const makeStateful = (first, second) => {
        \\    const st = { calls: 0 };
        \\    st.obj = { toString() { st.calls++; return st.calls === 1 ? first : second; } };
        \\    return st;
        \\  };
        \\
        \\  const div = document.createElement('div');
        \\  document.body.appendChild(div);
        \\
        \\  // innerHTML
        \\  const sInner = makeStateful('<span>inner_v1</span>', '<span>inner_v2</span>');
        \\  div.innerHTML = sInner.obj;
        \\  if (sInner.calls !== 1 || div.innerHTML !== '<span>inner_v1</span>') return false;
        \\
        \\  // innerHTML returning empty string on call 1 must still not re-invoke toString
        \\  const sEmpty = makeStateful('', '<span>empty_v2</span>');
        \\  div.innerHTML = sEmpty.obj;
        \\  if (sEmpty.calls !== 1 || div.innerHTML !== '') return false;
        \\
        \\  // outerHTML
        \\  const child = document.createElement('p');
        \\  div.appendChild(child);
        \\  const sOuter = makeStateful('<em>outer_v1</em>', '<em>outer_v2</em>');
        \\  child.outerHTML = sOuter.obj;
        \\  if (sOuter.calls !== 1 || div.innerHTML !== '<em>outer_v1</em>') return false;
        \\
        \\  // insertAdjacentHTML preserves WebIDL arg order (position before html)
        \\  const order = [];
        \\  let posCalls = 0;
        \\  let adjCalls = 0;
        \\  div.insertAdjacentHTML(
        \\    { toString() { posCalls++; order.push('pos'); return 'beforeend'; } },
        \\    { toString() { adjCalls++; order.push('html'); return adjCalls === 1 ? '<i>adj_v1</i>' : '<i>adj_v2</i>'; } }
        \\  );
        \\  if (posCalls !== 1 || adjCalls !== 1) return false;
        \\  if (order.join(',') !== 'pos,html') return false;
        \\  if (!div.innerHTML.includes('<i>adj_v1</i>') || div.innerHTML.includes('adj_v2')) return false;
        \\
        \\  // DOMParser.parseFromString
        \\  const sDp = makeStateful('<p>dp_v1</p>', '<p>dp_v2</p>');
        \\  const dpDoc = new DOMParser().parseFromString(sDp.obj, 'text/html');
        \\  if (sDp.calls !== 1 || !dpDoc.body.innerHTML.includes('dp_v1') || dpDoc.body.innerHTML.includes('dp_v2')) return false;
        \\
        \\  // Range.createContextualFragment
        \\  const r = document.createRange();
        \\  r.selectNodeContents(div);
        \\  const sRange = makeStateful('<u>rng_v1</u>', '<u>rng_v2</u>');
        \\  const frag = r.createContextualFragment(sRange.obj);
        \\  if (sRange.calls !== 1 || !frag.firstChild || frag.firstChild.textContent !== 'rng_v1') return false;
        \\
        \\  // document.write & document.writeln in iframe
        \\  const ifr = document.createElement('iframe');
        \\  document.body.appendChild(ifr);
        \\  const idoc = ifr.contentDocument;
        \\  const sDw1 = makeStateful('<b>dw1_v1_', '<b>dw1_v2_');
        \\  const sDw2 = makeStateful('dw2_v1</b>', 'dw2_v2</b>');
        \\  const sDwln = makeStateful('<i>dwln_v1</i>', '<i>dwln_v2</i>');
        \\  idoc.open();
        \\  idoc.write(sDw1.obj, sDw2.obj);
        \\  idoc.writeln(sDwln.obj);
        \\  idoc.close();
        \\  if (sDw1.calls !== 1 || sDw2.calls !== 1 || sDwln.calls !== 1) return false;
        \\  if (!idoc.body.innerHTML.includes('dw1_v1_dw2_v1') || idoc.body.innerHTML.includes('v2')) return false;
        \\
        \\  // setTimeout with stateful object + >16 extra params to cover heap arg path
        \\  const sTimer = makeStateful('/*timer_v1*/', '/*timer_v2*/');
        \\  const tid = setTimeout(sTimer.obj, 1000, 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18);
        \\  clearTimeout(tid);
        \\  if (tid === 0 || sTimer.calls !== 1) return false;
        \\
        \\  // Invalid receiver must fail without calling toString
        \\  let badRecvCalls = 0;
        \\  let badRecvThrew = false;
        \\  try {
        \\    Object.getOwnPropertyDescriptor(Element.prototype, 'outerHTML').set.call(
        \\      {},
        \\      { toString() { badRecvCalls++; return '<b>bad_recv</b>'; } }
        \\    );
        \\  } catch (e) {
        \\    badRecvThrew = (e instanceof TypeError);
        \\  }
        \\  if (!badRecvThrew || badRecvCalls !== 0) return false;
        \\
        \\  return true;
        \\})()
    ));

    try testing.expect(hasSinkHit(&obs, "innerHTML", "inner_v1"));
    try testing.expect(!hasSinkHit(&obs, "innerHTML", "inner_v2"));
    try testing.expect(hasSinkHit(&obs, "outerHTML", "outer_v1"));
    try testing.expect(!hasSinkHit(&obs, "outerHTML", "outer_v2"));
    try testing.expect(hasSinkHit(&obs, "insertAdjacentHTML", "adj_v1"));
    try testing.expect(!hasSinkHit(&obs, "insertAdjacentHTML", "adj_v2"));
    try testing.expect(hasSinkHit(&obs, "DOMParser.parseFromString", "dp_v1"));
    try testing.expect(!hasSinkHit(&obs, "DOMParser.parseFromString", "dp_v2"));
    try testing.expect(hasSinkHit(&obs, "createContextualFragment", "rng_v1"));
    try testing.expect(!hasSinkHit(&obs, "createContextualFragment", "rng_v2"));
    try testing.expect(hasSinkHit(&obs, "document.write", "<b>dw1_v1_dw2_v1</b>"));
    try testing.expect(hasSinkHit(&obs, "document.writeln", "<i>dwln_v1</i>\n"));
    try testing.expect(hasSinkHit(&obs, "setTimeout.string", "/*timer_v1*/"));
    try testing.expect(!hasSinkHit(&obs, "setTimeout.string", "/*timer_v2*/"));
    try testing.expect(!hasSinkHit(&obs, "outerHTML", "bad_recv"));
}

test "zenith.sink_hooks: detached or invalid window timers never touch toString, sinks, or parent CSP" {
    const session = testing.test_session;
    const prev_obs = session.sink_observer;
    const prev_csp = session.csp_enforce;
    defer {
        session.sink_observer = prev_obs;
        session.csp_enforce = prev_csp;
    }

    var obs = sink_observer.SinkObserver.init(testing.allocator, true);
    defer obs.deinit();
    session.sink_observer = &obs;
    session.csp_enforce = true;

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.document.injectBlank(frame);
    frame.url = "https://app.example.test/";
    frame.origin = "https://app.example.test";
    try frame.js.setOrigin(frame.origin);

    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  const meta = document.createElement('meta');
        \\  meta.setAttribute('http-equiv', 'Content-Security-Policy');
        \\  meta.setAttribute('content', "script-src 'self'");
        \\  document.head.appendChild(meta);
        \\
        \\  // Re-navigating an outer iframe tears down its nested child iframe's Frame/Context.
        \\  const outer = document.createElement('iframe');
        \\  document.body.appendChild(outer);
        \\  const inner = outer.contentDocument.createElement('iframe');
        \\  outer.contentDocument.body.appendChild(inner);
        \\  window.__detached_cw = inner.contentWindow;
        \\  outer.srcdoc = '<p>replaced</p>';
        \\  return true;
        \\})()
    ));

    _ = try frame._session.processQueuedNavigation();
    try testing.expectEqual(@as(usize, 0), frame.csp.violations().len);

    // 1. Detached global proxy & non-Window receiver must throw TypeError without
    //    invoking toString, recording a sink, or tripping parent's strict CSP.
    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  let calls = 0;
        \\  const payload = { toString() { calls++; return 'window.__bad_timer = 1'; } };
        \\  for (const recv of [window.__detached_cw, {}]) {
        \\    for (const fn of [window.setTimeout, window.setInterval]) {
        \\      let threw = false;
        \\      try {
        \\        fn.call(recv, payload, 0);
        \\      } catch (e) {
        \\        threw = (e instanceof TypeError);
        \\      }
        \\      if (!threw) return false;
        \\    }
        \\  }
        \\  return calls === 0;
        \\})()
    ));

    // 2. A Window receiver whose FrameHandle has lost its browsing context
    //    (win._frame.get() == null) must delegate to Window.setTimeout/setInterval
    //    and return 0 without invoking toString, recording a sink, or touching parent CSP.
    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  window.__outer_cw = document.querySelector('iframe').contentWindow;
        \\  return !!window.__outer_cw;
        \\})()
    ));
    try testing.expect(frame.child_frames.items.len >= 1);
    const child_frame = frame.child_frames.items[0];
    const saved_anchor_ctx = child_frame.main_js.anchor.context;
    child_frame.main_js.anchor.context = null;
    defer child_frame.main_js.anchor.context = saved_anchor_ctx;

    try testing.expect(try execJsBool(frame,
        \\(() => {
        \\  let stCalls = 0;
        \\  let siCalls = 0;
        \\  const r1 = window.setTimeout.call(
        \\    window.__outer_cw,
        \\    { toString() { stCalls++; return 'window.__detached_st = 1'; } },
        \\    0
        \\  );
        \\  const r2 = window.setInterval.call(
        \\    window.__outer_cw,
        \\    { toString() { siCalls++; return 'window.__detached_si = 1'; } },
        \\    0
        \\  );
        \\  return r1 === 0 && r2 === 0 && stCalls === 0 && siCalls === 0;
        \\})()
    ));

    try testing.expect(!hasSinkHit(&obs, "setTimeout.string", "__bad_timer"));
    try testing.expect(!hasSinkHit(&obs, "setInterval.string", "__bad_timer"));
    try testing.expect(!hasSinkHit(&obs, "setTimeout.string", "__detached_st"));
    try testing.expect(!hasSinkHit(&obs, "setInterval.string", "__detached_si"));
    try testing.expectEqual(@as(usize, 0), frame.csp.violations().len);
}

// Copyright (C) 2023-2025  Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const std = @import("std");
const lp = @import("lightpanda");

const Frame = @import("../../../Frame.zig");
const Factory = @import("../../../Factory.zig");

const Blob = @import("../../Blob.zig");
const Node = @import("../../Node.zig");
const Element = @import("../../Element.zig");

const OffscreenCanvas = @import("../../canvas/OffscreenCanvas.zig");
const WebGLRenderingContext = @import("../../canvas/WebGLRenderingContext.zig");
const WebGL2RenderingContext = @import("../../canvas/WebGL2RenderingContext.zig");
const webgl = @import("../../canvas/webgl.zig");
const CanvasRenderingContext2D = @import("../../canvas/CanvasRenderingContext2D.zig");

const HtmlElement = @import("../Html.zig");

const js = lp.js;
const log = lp.log;
const Execution = js.Execution;
const BlankPNG = OffscreenCanvas.BlankPNG;
const ffi = lp.zenith.canvas_ffi; // zenith-hook: canvas2d

const Canvas = @This();

pub const Proto = HtmlElement;
_proto_canary: if (lp.IS_DEBUG) *HtmlElement else void = undefined,
_cached: ?DrawingContext = null,

pub fn asElement(self: *Canvas) *Element {
    return Factory.protoOf(self).asElement();
}
pub fn asConstElement(self: *const Canvas) *const Element {
    return Factory.protoOf(self).asElement();
}
pub fn asNode(self: *Canvas) *Node {
    return self.asElement().asNode();
}

pub fn getWidth(self: *const Canvas) u32 {
    const attr = self.asConstElement().getAttributeInterned("width") orelse return 300;
    return std.fmt.parseUnsigned(u32, attr, 10) catch 300;
}

fn setWidth(self: *Canvas, value: u32, frame: *Frame) !void {
    const clamped: u32 = if (value > std.math.maxInt(i32)) 300 else value;
    var buf: [16]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, "{d}", .{clamped}) catch unreachable;
    try self.asElement().setAttributeSafe(comptime .wrap("width"), .wrap(str), frame);
    self.reset2DBacking();
}

pub fn getHeight(self: *const Canvas) u32 {
    const attr = self.asConstElement().getAttributeInterned("height") orelse return 150;
    return std.fmt.parseUnsigned(u32, attr, 10) catch 150;
}

fn setHeight(self: *Canvas, value: u32, frame: *Frame) !void {
    const clamped: u32 = if (value > std.math.maxInt(i32)) 150 else value;
    var buf: [16]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, "{d}", .{clamped}) catch unreachable;
    try self.asElement().setAttributeSafe(comptime .wrap("height"), .wrap(str), frame);
    self.reset2DBacking();
}

fn reset2DBacking(self: *Canvas) void {
    if (self._cached) |cached| {
        switch (cached) {
            .@"2d" => cached.@"2d"._state.resetForResize(self.getWidth(), self.getHeight()),
            .webgl => cached.webgl._fb.resetForResize(), // zenith-hook: fingerprint
            .webgl2 => cached.webgl2._fb.resetForResize(),
        }
    }
}

fn webglRgbaPixels(self: *const Canvas, w: u32, h: u32) ?[]const u8 {
    const cached = self._cached orelse return null;
    return switch (cached) {
        .@"2d" => null,
        .webgl => cached.webgl._fb.rgbaSlice(w, h),
        .webgl2 => cached.webgl2._fb.rgbaSlice(w, h),
    };
}

pub fn backendHandle2D(self: *const Canvas) ?*const ffi.Canvas2D {
    const cached = self._cached orelse return null;
    if (cached != .@"2d") return null;
    const st = &cached.@"2d"._state;
    const w = self.getWidth();
    const h = self.getHeight();
    if (st.backend_w != w or st.backend_h != h) return null;
    return st.backend;
}

const DrawingContext = union(enum) {
    @"2d": *CanvasRenderingContext2D,
    webgl: *WebGLRenderingContext,
    webgl2: *WebGL2RenderingContext,
};

fn getContext(self: *Canvas, context_type: []const u8, frame: *Frame) !?DrawingContext {
    if (self._cached) |cached| {
        const matches = switch (cached) {
            .@"2d" => std.mem.eql(u8, context_type, "2d"),
            .webgl => webglVersion(context_type) == .webgl1,
            .webgl2 => webglVersion(context_type) == .webgl2,
        };
        return if (matches) cached else null;
    }

    const drawing_context: DrawingContext = blk: {
        if (std.mem.eql(u8, context_type, "2d")) {
            const ctx = try frame._factory.create(CanvasRenderingContext2D{ ._canvas = self });
            break :blk .{ .@"2d" = ctx };
        }

        const version = webglVersion(context_type) orelse return null;
        if (frame._session.experimental_features.webgl == false and !lp.zenith.fingerprint.webglEnabled(frame._session)) { // zenith-hook: fingerprint
            frame.page.status.noteUnsupported(.webgl);
            return null;
        }
        break :blk switch (version) {
            .webgl1 => .{ .webgl = try frame._factory.create(WebGLRenderingContext{ ._canvas = .{ .canvas = self } }) },
            .webgl2 => .{ .webgl2 = try frame._factory.create(WebGL2RenderingContext{ ._canvas = .{ .canvas = self } }) },
        };
    };
    self._cached = drawing_context;
    return drawing_context;
}

pub fn webglVersion(context_type: []const u8) ?webgl.Version {
    const versions = std.StaticStringMap(webgl.Version).initComptime(.{
        .{ "webgl", .webgl1 },
        .{ "experimental-webgl", .webgl1 },
        .{ "webgl2", .webgl2 },
    });
    return versions.get(context_type);
}

fn hasBitmap(self: *const Canvas) bool {
    return BlankPNG.hasBitmap(self.getWidth(), self.getHeight());
}

fn toDataURL(self: *const Canvas, _: ?[]const u8, _: ?f64, exec: *const Execution) ![]const u8 {
    if (!self.hasBitmap()) return "data:,";
    const w = self.getWidth();
    const h = self.getHeight();
    if (self.webglRgbaPixels(w, h)) |rgba| { // zenith-hook: fingerprint
        return ffi.encodeRgbaDataURL(exec.local_arena, rgba, w, h) catch BlankPNG.data_url;
    }
    const seed = ffi.canvasSeed(exec.page.session);
    return ffi.encodeDataURL(exec.local_arena, self.backendHandle2D(), w, h, seed) catch BlankPNG.data_url;
}

pub fn toBlob(self: *const Canvas, callback: js.Function.Global, _: ?[]const u8, _: ?f64, exec: *Execution) !void {
    const alloc = exec.page.session.browser.allocator;
    const png_bytes: ?[]u8 = if (self.hasBitmap()) blk: {
        const w = self.getWidth();
        const h = self.getHeight();
        if (self.webglRgbaPixels(w, h)) |rgba| { // zenith-hook: fingerprint
            break :blk ffi.encodeRgbaPngBytes(alloc, rgba, w, h) catch null;
        }
        const seed = ffi.canvasSeed(exec.page.session);
        break :blk ffi.encodePngBytes(alloc, self.backendHandle2D(), w, h, seed) catch null;
    } else null;
    errdefer if (png_bytes) |b| alloc.free(b);

    const task = try exec._factory.create(ToBlobCallback{
        .exec = exec,
        .png_bytes = png_bytes,
        .callback = callback,
    });
    errdefer exec._factory.destroy(task);

    try exec._scheduler.add(task, ToBlobCallback.run, 0, .{
        .name = "canvas.toBlob",
        .finalizer = ToBlobCallback.cancelled,
    });
}

const ToBlobCallback = struct {
    exec: *Execution,
    png_bytes: ?[]u8,
    callback: js.Function.Global,

    fn cancelled(ctx: *anyopaque) void {
        const self: *ToBlobCallback = @ptrCast(@alignCast(ctx));
        self.deinit();
    }

    fn deinit(self: *ToBlobCallback) void {
        if (self.png_bytes) |bytes| {
            self.exec.page.session.browser.allocator.free(bytes);
        }
        self.callback.release();
        self.exec._factory.destroy(self);
    }

    fn run(ctx: *anyopaque) !?u32 {
        const self: *ToBlobCallback = @ptrCast(@alignCast(ctx));
        defer self.deinit();
        const exec = self.exec;

        var blob: ?*Blob = null;
        if (self.png_bytes) |bytes| {
            const b = try Blob.initFromBytes(bytes, "image/png", exec);
            b.acquireRef();
            blob = b;
        }
        defer if (blob) |b| {
            b.releaseRef(exec.page.group);
        };

        var ls: js.Local.Scope = undefined;
        exec.js.localScope(&ls);
        defer ls.deinit();

        ls.toLocal(self.callback).call(void, .{blob}) catch |err| {
            exec.page.recordJsError(err);
            log.debug(.js, "canvas.toBlob", .{ .err = err });
        };
        ls.local.runMicrotasks();
        return null;
    }
};

fn transferControlToOffscreen(self: *Canvas, exec: *Execution) !*OffscreenCanvas {
    const width = self.getWidth();
    const height = self.getHeight();
    return OffscreenCanvas.constructor(width, height, exec);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Canvas);

    pub const Meta = struct {
        pub const name = "HTMLCanvasElement";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const width = bridge.accessor(Canvas.getWidth, Canvas.setWidth, .{});
    pub const height = bridge.accessor(Canvas.getHeight, Canvas.setHeight, .{});
    pub const getContext = bridge.function(Canvas.getContext, .{});
    pub const toDataURL = bridge.function(Canvas.toDataURL, .{});
    pub const toBlob = bridge.function(Canvas.toBlob, .{});
    pub const transferControlToOffscreen = bridge.function(Canvas.transferControlToOffscreen, .{});
};

const testing = @import("../../../../testing.zig");
test "WebApi: HTMLCanvasElement serialization" {
    try testing.htmlRunner("canvas/canvas_serialization.html", .{});
}

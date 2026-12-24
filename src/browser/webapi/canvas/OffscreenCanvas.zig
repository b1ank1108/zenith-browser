// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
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
const js = @import("../../js/js.zig");

const Blob = @import("../Blob.zig");
const EventTarget = @import("../EventTarget.zig");
const WebGLRenderingContext = @import("WebGLRenderingContext.zig");
const WebGL2RenderingContext = @import("WebGL2RenderingContext.zig");
const Canvas = @import("../element/html/Canvas.zig");
const OffscreenCanvasRenderingContext2D = @import("OffscreenCanvasRenderingContext2D.zig");

const Execution = js.Execution;
const ffi = lp.zenith.canvas_ffi; // zenith-hook: canvas2d

const OffscreenCanvas = @This();

pub const Proto = EventTarget;

_proto: *EventTarget,
_width: u32,
_height: u32,
_cached: ?DrawingContext = null,

const DrawingContext = union(enum) {
    @"2d": *OffscreenCanvasRenderingContext2D,
    webgl: *WebGLRenderingContext,
    webgl2: *WebGL2RenderingContext,
};

pub fn constructor(width: u32, height: u32, exec: *Execution) !*OffscreenCanvas {
    return exec._factory.eventTarget(OffscreenCanvas{
        ._proto = undefined,
        ._width = width,
        ._height = height,
    });
}

pub fn getWidth(self: *const OffscreenCanvas) u32 {
    return self._width;
}

fn setWidth(self: *OffscreenCanvas, value: u32) void {
    self._width = value;
    self.reset2DBacking();
}

pub fn getHeight(self: *const OffscreenCanvas) u32 {
    return self._height;
}

fn setHeight(self: *OffscreenCanvas, value: u32) void {
    self._height = value;
    self.reset2DBacking();
}

fn reset2DBacking(self: *OffscreenCanvas) void {
    if (self._cached) |cached| {
        switch (cached) {
            .@"2d" => cached.@"2d"._state.resetForResize(self._width, self._height),
            .webgl => cached.webgl._fb.resetForResize(), // zenith-hook: fingerprint
            .webgl2 => cached.webgl2._fb.resetForResize(),
        }
    }
}

fn webglRgbaPixels(self: *const OffscreenCanvas) ?[]const u8 {
    const cached = self._cached orelse return null;
    return switch (cached) {
        .@"2d" => null,
        .webgl => cached.webgl._fb.rgbaSlice(self._width, self._height),
        .webgl2 => cached.webgl2._fb.rgbaSlice(self._width, self._height),
    };
}

pub fn backendHandle2D(self: *const OffscreenCanvas) ?*const ffi.Canvas2D {
    const cached = self._cached orelse return null;
    if (cached != .@"2d") return null;
    const st = &cached.@"2d"._state;
    if (st.backend_w != self._width or st.backend_h != self._height) return null;
    return st.backend;
}

fn getContext(self: *OffscreenCanvas, context_type: []const u8, exec: *Execution) !?DrawingContext {
    if (self._cached) |cached| {
        const matches = switch (cached) {
            .@"2d" => std.mem.eql(u8, context_type, "2d"),
            .webgl => Canvas.webglVersion(context_type) == .webgl1,
            .webgl2 => Canvas.webglVersion(context_type) == .webgl2,
        };
        return if (matches) cached else null;
    }

    if (std.mem.eql(u8, context_type, "2d")) {
        const ctx = try exec._factory.create(OffscreenCanvasRenderingContext2D{ ._canvas = self });
        self._cached = .{ .@"2d" = ctx };
        return self._cached;
    }

    const version = Canvas.webglVersion(context_type) orelse return null;
    if (exec.page.session.experimental_features.webgl == false and !lp.zenith.fingerprint.webglEnabled(exec.page.session)) { // zenith-hook: fingerprint
        exec.page.status.noteUnsupported(.webgl);
        return null;
    }
    self._cached = switch (version) {
        .webgl1 => .{ .webgl = try exec._factory.create(WebGLRenderingContext{ ._canvas = .{ .offscreen = self } }) },
        .webgl2 => .{ .webgl2 = try exec._factory.create(WebGL2RenderingContext{ ._canvas = .{ .offscreen = self } }) },
    };
    return self._cached;
}

fn convertToBlob(self: *const OffscreenCanvas, exec: *Execution) !js.Promise {
    if (!BlankPNG.hasBitmap(self._width, self._height)) {
        return error.IndexSizeError;
    }
    const png_bytes = if (self.webglRgbaPixels()) |rgba| // zenith-hook: fingerprint
        ffi.encodeRgbaPngBytes(exec.local_arena, rgba, self._width, self._height) catch &BlankPNG.bytes
    else blk: {
        const seed = ffi.canvasSeed(exec.page.session);
        break :blk ffi.encodePngBytes(exec.local_arena, self.backendHandle2D(), self._width, self._height, seed) catch &BlankPNG.bytes;
    };
    const blob = try Blob.initFromBytes(png_bytes, "image/png", exec);
    return exec.js.local.?.resolvePromise(blob);
}

fn transferToImageBitmap(_: *OffscreenCanvas) ?void {
    return null;
}

pub const BlankPNG = struct {
    const mime = "image/png";

    const base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==";

    pub const data_url = "data:" ++ mime ++ ";base64," ++ base64;

    pub const bytes = blk: {
        const decoder = std.base64.standard.Decoder;
        var buf: [decoder.calcSizeForSlice(base64) catch unreachable]u8 = undefined;
        decoder.decode(&buf, base64) catch unreachable;
        break :blk buf;
    };

    const max_area = 16384 * 16384;

    pub fn hasBitmap(width: u32, height: u32) bool {
        return width > 0 and height > 0 and @as(u64, width) * height <= max_area;
    }
};

pub const JsApi = struct {
    pub const bridge = js.Bridge(OffscreenCanvas);

    pub const Meta = struct {
        pub const name = "OffscreenCanvas";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(OffscreenCanvas.constructor, .{});
    pub const width = bridge.fastAccessor("_width", OffscreenCanvas.setWidth);
    pub const height = bridge.fastAccessor("_height", OffscreenCanvas.setHeight);
    pub const getContext = bridge.function(OffscreenCanvas.getContext, .{});
    pub const convertToBlob = bridge.function(OffscreenCanvas.convertToBlob, .{});
    pub const transferToImageBitmap = bridge.function(OffscreenCanvas.transferToImageBitmap, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: OffscreenCanvas" {
    try testing.htmlRunner("canvas/offscreen_canvas.html", .{});
}

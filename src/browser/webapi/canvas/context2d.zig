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

//! State and behaviour shared by the on-screen and offscreen 2D contexts.

const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const color = @import("../../color.zig");
const PageGroup = @import("../../PageGroup.zig");
const ImageData = @import("../ImageData.zig");
const TextMetrics = @import("TextMetrics.zig");
const CanvasGradient = @import("CanvasGradient.zig");
const CanvasPattern = @import("CanvasPattern.zig");
const Path2D = @import("Path2D.zig");
const Canvas = @import("../element/html/Canvas.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");

const Execution = js.Execution;
const ffi = lp.zenith.canvas_ffi; // zenith-hook: canvas2d

const default_font = "10px sans-serif";
const default_font_family_start: u16 = 5;

const font_capacity = 256;
const dash_capacity = 8;

pub const Style = union(enum) {
    color: color.RGBA,
    gradient: *CanvasGradient,
    pattern: *CanvasPattern,
};

pub const StyleInput = union(enum) {
    gradient: *CanvasGradient,
    pattern: *CanvasPattern,
    color: []const u8,
};

pub const StyleOutput = union(enum) {
    color: []const u8,
    gradient: *CanvasGradient,
    pattern: *CanvasPattern,
};

pub const PathOrRule = union(enum) {
    path: *Path2D,
    rule: []const u8,
};

pub const PathOrCoord = union(enum) {
    path: *Path2D,
    coord: f64,
};

pub const RuleOrCoord = union(enum) {
    rule: []const u8,
    coord: f64,
};

pub const ImageSource = union(enum) {
    canvas: *Canvas,
    offscreen: *OffscreenCanvas,
    other: js.Value,
};

const SavedState = struct {
    fill_style: Style,
    stroke_style: Style,
    font_size: f64,
    font_weight: f32,
    font_italic: bool,
    font_family_start: usize,
    font_buf: [font_capacity]u8,
    font_len: u16,
    font_overflow: ?[]const u8,
    dash_buf: [dash_capacity]f64,
    dash_len: u8,
    dash_overflow: ?[]const f64,
    line_dash_offset: f64,
    shadow_blur: f64,
    shadow_offset_x: f64,
    shadow_offset_y: f64,
    shadow_rgba: color.RGBA,
    shadow_color_raw: []const u8,
    filter: []const u8,
    image_smoothing_enabled: bool,
    image_smoothing_quality: []const u8,
    direction: []const u8,
    letter_spacing: []const u8,
    word_spacing: []const u8,
    font_kerning: []const u8,
    global_alpha: f64,
    global_composite_operation: []const u8,
    line_width: f64,
    line_cap: ffi.LineCap,
    line_join: ffi.LineJoin,
    miter_limit: f64,
    text_align: ffi.TextAlign,
    text_baseline: ffi.TextBaseline,
};

pub const State = struct {
    backend: ?*ffi.Canvas2D = null,
    backend_w: u32 = 0,
    backend_h: u32 = 0,
    saved: std.ArrayList(SavedState) = .empty,

    fill_style: Style = .{ .color = color.RGBA.Named.black },
    stroke_style: Style = .{ .color = color.RGBA.Named.black },

    font_size: f64 = 10,
    font_weight: f32 = 400.0,
    font_italic: bool = false,
    font_family_start: usize = default_font_family_start,
    font_buf: [font_capacity]u8 = default_font.* ++ @as([font_capacity - default_font.len]u8, @splat(0)),
    font_len: u16 = default_font.len,
    font_overflow: ?[]const u8 = null,

    dash_buf: [dash_capacity]f64 = undefined,
    dash_len: u8 = 0,
    dash_overflow: ?[]const f64 = null,
    line_dash_offset: f64 = 0.0,

    shadow_blur: f64 = 0.0,
    shadow_offset_x: f64 = 0.0,
    shadow_offset_y: f64 = 0.0,
    shadow_rgba: color.RGBA = color.RGBA.Named.transparent,
    shadow_color_raw: []const u8 = "rgba(0, 0, 0, 0)",

    filter: []const u8 = "none",
    image_smoothing_enabled: bool = true,
    image_smoothing_quality: []const u8 = "low",
    direction: []const u8 = "ltr",
    letter_spacing: []const u8 = "0px",
    word_spacing: []const u8 = "0px",
    font_kerning: []const u8 = "auto",
    global_alpha: f64 = 1.0,
    global_composite_operation: []const u8 = "source-over",
    line_width: f64 = 1.0,
    line_cap: ffi.LineCap = .butt,
    line_join: ffi.LineJoin = .miter,
    miter_limit: f64 = 10.0,
    text_align: ffi.TextAlign = .start,
    text_baseline: ffi.TextBaseline = .alphabetic,

    pub fn ensureBackend(self: *State, width: u32, height: u32, group: *PageGroup) ?*ffi.Canvas2D {
        if (self.backend) |h| {
            if (self.backend_w != width or self.backend_h != height) {
                self.resetForResize(width, height);
            }
            return h;
        }
        const h = ffi.createForGroup(group, width, height) catch return null;
        self.backend = h;
        self.backend_w = width;
        self.backend_h = height;
        self.syncAllToBackend(h);
        return h;
    }

    pub fn resetForResize(self: *State, width: u32, height: u32) void {
        const h = self.backend;
        self.saved.clearRetainingCapacity();
        const preserved_saved = self.saved;
        self.* = .{
            .backend = h,
            .backend_w = width,
            .backend_h = height,
            .saved = preserved_saved,
        };
        if (h) |handle| {
            ffi.zenith_canvas2d_resize(handle, width, height);
        }
    }

    fn syncAllToBackend(self: *const State, h: *ffi.Canvas2D) void {
        ffi.zenith_canvas2d_set_global_alpha(h, @floatCast(self.global_alpha));
        _ = ffi.zenith_canvas2d_set_composite_op(h, self.global_composite_operation.ptr, self.global_composite_operation.len);
        self.syncStyle(h, false);
        self.syncStyle(h, true);
        self.syncLineStyle();
        const dash = self.lineDash();
        ffi.zenith_canvas2d_set_line_dash(h, if (dash.len > 0) dash.ptr else null, dash.len);
        self.syncShadow();
        const fam = self.fontFamily();
        ffi.zenith_canvas2d_set_font(h, fam.ptr, fam.len, @floatCast(self.font_size), self.font_weight, self.font_italic);
        ffi.zenith_canvas2d_set_text_style(h, @backingInt(self.text_align), @backingInt(self.text_baseline));
    }

    fn syncStyle(self: *const State, h: *ffi.Canvas2D, is_stroke: bool) void {
        const st = if (is_stroke) self.stroke_style else self.fill_style;
        switch (st) {
            .color => |c| ffi.zenith_canvas2d_set_solid_style(h, is_stroke, c.r, c.g, c.b, c.a),
            .gradient => |g| {
                const stops = g._stops.items;
                ffi.zenith_canvas2d_set_gradient_style(
                    h,
                    is_stroke,
                    @backingInt(g._kind),
                    g._params[0],
                    g._params[1],
                    g._params[2],
                    g._params[3],
                    g._params[4],
                    g._params[5],
                    if (stops.len > 0) stops.ptr else null,
                    stops.len,
                );
            },
            .pattern => ffi.zenith_canvas2d_set_solid_style(h, is_stroke, 0, 0, 0, 255),
        }
    }

    pub fn font(self: *const State) []const u8 {
        return self.font_overflow orelse self.font_buf[0..self.font_len];
    }

    pub fn fontFamily(self: *const State) []const u8 {
        const f = self.font();
        if (self.font_family_start < f.len) {
            return f[self.font_family_start..];
        }
        return "sans-serif";
    }

    pub fn setFont(self: *State, value: []const u8, exec: *const Execution) !void {
        if (std.mem.eql(u8, value, self.font())) return;
        const parsed = ffi.parseCanvasFont(value) orelse return;
        const fam_offset = @intFromPtr(parsed.family.ptr) - @intFromPtr(value.ptr);
        if (value.len <= font_capacity) {
            @memcpy(self.font_buf[0..value.len], value);
            self.font_len = @intCast(value.len);
            self.font_overflow = null;
        } else {
            self.font_overflow = try exec.page_arena.dupe(u8, value);
        }
        self.font_size = parsed.size;
        self.font_weight = parsed.weight;
        self.font_italic = parsed.italic;
        self.font_family_start = fam_offset;
        if (self.backend) |h| {
            const fam = self.fontFamily();
            ffi.zenith_canvas2d_set_font(h, fam.ptr, fam.len, @floatCast(self.font_size), self.font_weight, self.font_italic);
        }
    }

    pub fn measureText(self: *const State, text: []const u8, exec: *const Execution) !*TextMetrics {
        const metrics = ffi.measureText(
            text,
            .{
                .family = self.fontFamily(),
                .weight = self.font_weight,
                .italic = self.font_italic,
            },
            self.font_size,
            self.text_align,
            self.text_baseline,
        );
        return TextMetrics.initFromMetrics(metrics, exec);
    }

    pub fn lineDash(self: *const State) []const f64 {
        return self.dash_overflow orelse self.dash_buf[0..self.dash_len];
    }

    pub fn setLineDash(self: *State, segments: []const f64, exec: *const Execution) !void {
        for (segments) |s| {
            if (!(s >= 0) or std.math.isInf(s)) return;
        }
        if (std.mem.eql(f64, segments, self.lineDash())) return;
        const repeat: usize = if (segments.len % 2 == 0) 1 else 2;
        const len = segments.len * repeat;
        if (len <= dash_capacity) {
            for (0..repeat) |i| @memcpy(self.dash_buf[i * segments.len ..][0..segments.len], segments);
            self.dash_len = @intCast(len);
            self.dash_overflow = null;
        } else {
            const dash = try exec.page_arena.alloc(f64, len);
            for (0..repeat) |i| @memcpy(dash[i * segments.len ..][0..segments.len], segments);
            self.dash_overflow = dash;
        }
        if (self.backend) |h| {
            const d = self.lineDash();
            ffi.zenith_canvas2d_set_line_dash(h, if (d.len > 0) d.ptr else null, d.len);
        }
    }

    pub fn setStyle(self: *State, comptime field: enum { fill, stroke }, value: StyleInput) void {
        const style: *Style = if (field == .fill) &self.fill_style else &self.stroke_style;
        switch (value) {
            .gradient => |g| style.* = .{ .gradient = g },
            .pattern => |p| style.* = .{ .pattern = p },
            .color => |c| {
                const parsed = ffi.parseCssColor(c) orelse return;
                style.* = .{ .color = parsed };
            },
        }
        if (self.backend) |h| {
            self.syncStyle(h, field == .stroke);
        }
    }

    pub fn getStyle(self: *const State, comptime field: enum { fill, stroke }, exec: *const Execution) !StyleOutput {
        const style = if (field == .fill) self.fill_style else self.stroke_style;
        switch (style) {
            .gradient => |g| return .{ .gradient = g },
            .pattern => |p| return .{ .pattern = p },
            .color => |c| {
                var w = std.Io.Writer.Allocating.init(exec.local_arena);
                try c.format(&w.writer);
                return .{ .color = w.written() };
            },
        }
    }

    pub fn setLineDashOffset(self: *State, value: f64) void {
        if (!std.math.isFinite(value)) return;
        self.line_dash_offset = value;
        self.syncLineStyle();
    }

    pub fn setShadowBlur(self: *State, value: f64) void {
        if (!std.math.isFinite(value) or value < 0) return;
        self.shadow_blur = value;
        self.syncShadow();
    }

    pub fn setShadowColor(self: *State, value: []const u8, exec: *const Execution) !void {
        const parsed = ffi.parseCssColor(value) orelse return;
        self.shadow_rgba = parsed;
        self.shadow_color_raw = try exec.page_arena.dupe(u8, value);
        self.syncShadow();
    }

    pub fn setShadowOffsetX(self: *State, value: f64) void {
        if (!std.math.isFinite(value)) return;
        self.shadow_offset_x = value;
        self.syncShadow();
    }

    pub fn setShadowOffsetY(self: *State, value: f64) void {
        if (!std.math.isFinite(value)) return;
        self.shadow_offset_y = value;
        self.syncShadow();
    }

    pub fn setFilter(self: *State, value: []const u8, exec: *const Execution) !void {
        if (value.len == 0) return;
        self.filter = try exec.page_arena.dupe(u8, value);
    }

    pub fn setImageSmoothingEnabled(self: *State, value: bool) void {
        self.image_smoothing_enabled = value;
    }

    pub fn setImageSmoothingQuality(self: *State, value: []const u8) void {
        if (std.mem.eql(u8, value, "low")) {
            self.image_smoothing_quality = "low";
        } else if (std.mem.eql(u8, value, "medium")) {
            self.image_smoothing_quality = "medium";
        } else if (std.mem.eql(u8, value, "high")) {
            self.image_smoothing_quality = "high";
        }
    }

    pub fn setDirection(self: *State, value: []const u8) void {
        if (std.mem.eql(u8, value, "ltr")) {
            self.direction = "ltr";
        } else if (std.mem.eql(u8, value, "rtl")) {
            self.direction = "rtl";
        } else if (std.mem.eql(u8, value, "inherit")) {
            self.direction = "inherit";
        }
    }

    pub fn setLetterSpacing(self: *State, value: []const u8, exec: *const Execution) !void {
        if (value.len == 0) return;
        self.letter_spacing = try exec.page_arena.dupe(u8, value);
    }

    pub fn setWordSpacing(self: *State, value: []const u8, exec: *const Execution) !void {
        if (value.len == 0) return;
        self.word_spacing = try exec.page_arena.dupe(u8, value);
    }

    pub fn setFontKerning(self: *State, value: []const u8) void {
        if (std.mem.eql(u8, value, "auto")) {
            self.font_kerning = "auto";
        } else if (std.mem.eql(u8, value, "normal")) {
            self.font_kerning = "normal";
        } else if (std.mem.eql(u8, value, "none")) {
            self.font_kerning = "none";
        }
    }

    pub fn setGlobalAlpha(self: *State, value: f64) void {
        if (!std.math.isFinite(value) or value < 0.0 or value > 1.0) return;
        self.global_alpha = value;
        if (self.backend) |h| ffi.zenith_canvas2d_set_global_alpha(h, @floatCast(value));
    }

    pub fn setGlobalCompositeOperation(self: *State, value: []const u8) void {
        const canonical = ffi.canonicalCompositeOp(value) orelse return;
        self.global_composite_operation = canonical;
        if (self.backend) |h| {
            _ = ffi.zenith_canvas2d_set_composite_op(h, canonical.ptr, canonical.len);
        }
    }

    pub fn setLineWidth(self: *State, value: f64) void {
        if (!std.math.isFinite(value) or value <= 0.0) return;
        self.line_width = value;
        self.syncLineStyle();
    }

    pub fn setLineCap(self: *State, value: []const u8) void {
        const parsed = ffi.LineCap.parse(value) orelse return;
        self.line_cap = parsed;
        self.syncLineStyle();
    }

    pub fn setLineJoin(self: *State, value: []const u8) void {
        const parsed = ffi.LineJoin.parse(value) orelse return;
        self.line_join = parsed;
        self.syncLineStyle();
    }

    pub fn setMiterLimit(self: *State, value: f64) void {
        if (!std.math.isFinite(value) or value <= 0.0) return;
        self.miter_limit = value;
        self.syncLineStyle();
    }

    pub fn setTextAlign(self: *State, value: []const u8) void {
        const parsed = ffi.TextAlign.parse(value) orelse return;
        self.text_align = parsed;
        if (self.backend) |h| ffi.zenith_canvas2d_set_text_style(h, @backingInt(self.text_align), @backingInt(self.text_baseline));
    }

    pub fn setTextBaseline(self: *State, value: []const u8) void {
        const parsed = ffi.TextBaseline.parse(value) orelse return;
        self.text_baseline = parsed;
        if (self.backend) |h| ffi.zenith_canvas2d_set_text_style(h, @backingInt(self.text_align), @backingInt(self.text_baseline));
    }

    fn syncLineStyle(self: *const State) void {
        if (self.backend) |h| {
            ffi.zenith_canvas2d_set_line_style(
                h,
                @floatCast(self.line_width),
                @backingInt(self.line_cap),
                @backingInt(self.line_join),
                @floatCast(self.miter_limit),
                @floatCast(self.line_dash_offset),
            );
        }
    }

    fn syncShadow(self: *const State) void {
        if (self.backend) |h| {
            ffi.zenith_canvas2d_set_shadow(
                h,
                @floatCast(self.shadow_blur),
                @floatCast(self.shadow_offset_x),
                @floatCast(self.shadow_offset_y),
                self.shadow_rgba.r,
                self.shadow_rgba.g,
                self.shadow_rgba.b,
                self.shadow_rgba.a,
            );
        }
    }

    pub fn save(self: *State, w: u32, h: u32, exec: *const Execution) !void {
        try self.saved.append(exec.page_arena, .{
            .fill_style = self.fill_style,
            .stroke_style = self.stroke_style,
            .font_size = self.font_size,
            .font_weight = self.font_weight,
            .font_italic = self.font_italic,
            .font_family_start = self.font_family_start,
            .font_buf = self.font_buf,
            .font_len = self.font_len,
            .font_overflow = self.font_overflow,
            .dash_buf = self.dash_buf,
            .dash_len = self.dash_len,
            .dash_overflow = self.dash_overflow,
            .line_dash_offset = self.line_dash_offset,
            .shadow_blur = self.shadow_blur,
            .shadow_offset_x = self.shadow_offset_x,
            .shadow_offset_y = self.shadow_offset_y,
            .shadow_rgba = self.shadow_rgba,
            .shadow_color_raw = self.shadow_color_raw,
            .filter = self.filter,
            .image_smoothing_enabled = self.image_smoothing_enabled,
            .image_smoothing_quality = self.image_smoothing_quality,
            .direction = self.direction,
            .letter_spacing = self.letter_spacing,
            .word_spacing = self.word_spacing,
            .font_kerning = self.font_kerning,
            .global_alpha = self.global_alpha,
            .global_composite_operation = self.global_composite_operation,
            .line_width = self.line_width,
            .line_cap = self.line_cap,
            .line_join = self.line_join,
            .miter_limit = self.miter_limit,
            .text_align = self.text_align,
            .text_baseline = self.text_baseline,
        });
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_save(handle);
        }
    }

    pub fn restore(self: *State, w: u32, h: u32, exec: *const Execution) void {
        const prev = self.saved.pop() orelse return;
        self.fill_style = prev.fill_style;
        self.stroke_style = prev.stroke_style;
        self.font_size = prev.font_size;
        self.font_weight = prev.font_weight;
        self.font_italic = prev.font_italic;
        self.font_family_start = prev.font_family_start;
        self.font_buf = prev.font_buf;
        self.font_len = prev.font_len;
        self.font_overflow = prev.font_overflow;
        self.dash_buf = prev.dash_buf;
        self.dash_len = prev.dash_len;
        self.dash_overflow = prev.dash_overflow;
        self.line_dash_offset = prev.line_dash_offset;
        self.shadow_blur = prev.shadow_blur;
        self.shadow_offset_x = prev.shadow_offset_x;
        self.shadow_offset_y = prev.shadow_offset_y;
        self.shadow_rgba = prev.shadow_rgba;
        self.shadow_color_raw = prev.shadow_color_raw;
        self.filter = prev.filter;
        self.image_smoothing_enabled = prev.image_smoothing_enabled;
        self.image_smoothing_quality = prev.image_smoothing_quality;
        self.direction = prev.direction;
        self.letter_spacing = prev.letter_spacing;
        self.word_spacing = prev.word_spacing;
        self.font_kerning = prev.font_kerning;
        self.global_alpha = prev.global_alpha;
        self.global_composite_operation = prev.global_composite_operation;
        self.line_width = prev.line_width;
        self.line_cap = prev.line_cap;
        self.line_join = prev.line_join;
        self.miter_limit = prev.miter_limit;
        self.text_align = prev.text_align;
        self.text_baseline = prev.text_baseline;
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_restore(handle);
        }
    }

    pub fn scale(self: *State, w: u32, h: u32, x: f64, y: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_scale(handle, @floatCast(x), @floatCast(y));
        }
    }

    pub fn rotate(self: *State, w: u32, h: u32, angle: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_rotate(handle, @floatCast(angle));
        }
    }

    pub fn translate(self: *State, w: u32, h: u32, x: f64, y: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_translate(handle, @floatCast(x), @floatCast(y));
        }
    }

    pub fn transform(self: *State, w: u32, h: u32, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_transform(handle, @floatCast(a), @floatCast(b), @floatCast(c), @floatCast(d), @floatCast(e), @floatCast(f));
        }
    }

    pub fn setTransform(self: *State, w: u32, h: u32, first: ?js.Value, b_: ?f64, c_: ?f64, d_: ?f64, e_: ?f64, f_: ?f64, exec: *const Execution) void {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return;
        const v = first orelse {
            ffi.zenith_canvas2d_reset_transform(handle);
            return;
        };
        if (v.isUndefined()) {
            ffi.zenith_canvas2d_reset_transform(handle);
            return;
        }
        if (v.isObject()) {
            const obj = v.toObject();
            const a = objFloat(obj, "a", 1.0);
            const b = objFloat(obj, "b", 0.0);
            const c = objFloat(obj, "c", 0.0);
            const d = objFloat(obj, "d", 1.0);
            const e = objFloat(obj, "e", 0.0);
            const f = objFloat(obj, "f", 0.0);
            ffi.zenith_canvas2d_set_transform(handle, @floatCast(a), @floatCast(b), @floatCast(c), @floatCast(d), @floatCast(e), @floatCast(f));
            return;
        }
        const a = v.toF64() catch return;
        ffi.zenith_canvas2d_set_transform(
            handle,
            @floatCast(a),
            @floatCast(b_ orelse 0),
            @floatCast(c_ orelse 0),
            @floatCast(d_ orelse 1),
            @floatCast(e_ orelse 0),
            @floatCast(f_ orelse 0),
        );
    }

    pub fn resetTransform(self: *State, w: u32, h: u32, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_reset_transform(handle);
        }
    }

    pub fn beginPath(self: *State, w: u32, h: u32, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| ffi.zenith_canvas2d_begin_path(handle);
    }

    pub fn closePath(self: *State, w: u32, h: u32, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| ffi.zenith_canvas2d_close_path(handle);
    }

    pub fn moveTo(self: *State, w: u32, h: u32, x: f64, y: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| ffi.zenith_canvas2d_move_to(handle, @floatCast(x), @floatCast(y));
    }

    pub fn lineTo(self: *State, w: u32, h: u32, x: f64, y: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| ffi.zenith_canvas2d_line_to(handle, @floatCast(x), @floatCast(y));
    }

    pub fn quadraticCurveTo(self: *State, w: u32, h: u32, cpx: f64, cpy: f64, x: f64, y: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_quad_to(handle, @floatCast(cpx), @floatCast(cpy), @floatCast(x), @floatCast(y));
        }
    }

    pub fn bezierCurveTo(self: *State, w: u32, h: u32, cp1x: f64, cp1y: f64, cp2x: f64, cp2y: f64, x: f64, y: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_bezier_to(handle, @floatCast(cp1x), @floatCast(cp1y), @floatCast(cp2x), @floatCast(cp2y), @floatCast(x), @floatCast(y));
        }
    }

    pub fn arc(self: *State, w: u32, h: u32, x: f64, y: f64, radius: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
        if (radius < 0) return error.IndexSizeError;
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_arc(handle, @floatCast(x), @floatCast(y), @floatCast(radius), @floatCast(start), @floatCast(end), ccw orelse false);
        }
    }

    pub fn arcTo(self: *State, w: u32, h: u32, x1: f64, y1: f64, x2: f64, y2: f64, radius: f64, exec: *const Execution) !void {
        if (radius < 0) return error.IndexSizeError;
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_arc_to(handle, @floatCast(x1), @floatCast(y1), @floatCast(x2), @floatCast(y2), @floatCast(radius));
        }
    }

    pub fn ellipse(self: *State, w: u32, h: u32, x: f64, y: f64, rx: f64, ry: f64, rot: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
        if (rx < 0 or ry < 0) return error.IndexSizeError;
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_ellipse(handle, @floatCast(x), @floatCast(y), @floatCast(rx), @floatCast(ry), @floatCast(rot), @floatCast(start), @floatCast(end), ccw orelse false);
        }
    }

    pub fn rect(self: *State, w: u32, h: u32, x: f64, y: f64, rw: f64, rh: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_rect(handle, @floatCast(x), @floatCast(y), @floatCast(rw), @floatCast(rh));
        }
    }

    pub fn roundRect(self: *State, w: u32, h: u32, x: f64, y: f64, rw: f64, rh: f64, radii: ?js.Value, exec: *const Execution) void {
        const r = Path2D.parseRadii(radii);
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_round_rect(handle, @floatCast(x), @floatCast(y), @floatCast(rw), @floatCast(rh), r[0], r[1], r[2], r[3]);
        }
    }

    pub fn clearRect(self: *State, w: u32, h: u32, x: f64, y: f64, rw: f64, rh: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            ffi.zenith_canvas2d_clear_rect(handle, @floatCast(x), @floatCast(y), @floatCast(rw), @floatCast(rh));
        }
    }

    pub fn fillRect(self: *State, w: u32, h: u32, x: f64, y: f64, rw: f64, rh: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            if (self.fill_style == .gradient) self.syncStyle(handle, false);
            ffi.zenith_canvas2d_fill_rect(handle, @floatCast(x), @floatCast(y), @floatCast(rw), @floatCast(rh));
        }
    }

    pub fn strokeRect(self: *State, w: u32, h: u32, x: f64, y: f64, rw: f64, rh: f64, exec: *const Execution) void {
        if (self.ensureBackend(w, h, exec.page.group)) |handle| {
            if (self.stroke_style == .gradient) self.syncStyle(handle, true);
            ffi.zenith_canvas2d_stroke_rect(handle, @floatCast(x), @floatCast(y), @floatCast(rw), @floatCast(rh));
        }
    }

    pub fn fill(self: *State, w: u32, h: u32, first: ?PathOrRule, second: ?[]const u8, exec: *const Execution) void {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return;
        if (self.fill_style == .gradient) self.syncStyle(handle, false);
        const parsed = unpackPathAndRule(first, second);
        ffi.zenith_canvas2d_fill(handle, parsed.ptr, parsed.len, @backingInt(parsed.rule));
    }

    pub fn stroke(self: *State, w: u32, h: u32, maybe_path: ?*Path2D, exec: *const Execution) void {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return;
        if (self.stroke_style == .gradient) self.syncStyle(handle, true);
        if (maybe_path) |p| {
            const c = p.cmds();
            ffi.zenith_canvas2d_stroke(handle, if (c.len > 0) c.ptr else &empty_path_cmd, c.len);
        } else {
            ffi.zenith_canvas2d_stroke(handle, null, 0);
        }
    }

    pub fn clip(self: *State, w: u32, h: u32, first: ?PathOrRule, second: ?[]const u8, exec: *const Execution) void {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return;
        const parsed = unpackPathAndRule(first, second);
        ffi.zenith_canvas2d_clip(handle, parsed.ptr, parsed.len, @backingInt(parsed.rule));
    }

    pub fn isPointInPath(self: *State, w: u32, h: u32, first: PathOrCoord, second: f64, third: ?RuleOrCoord, fourth: ?[]const u8, exec: *const Execution) bool {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return false;
        switch (first) {
            .path => |p| {
                const x = second;
                const y: f64 = if (third) |t| (switch (t) {
                    .coord => |v| v,
                    .rule => 0,
                }) else 0;
                const rule = if (fourth) |r| (ffi.FillRule.parse(r) orelse .nonzero) else .nonzero;
                const c = p.cmds();
                return ffi.zenith_canvas2d_is_point_in_path(handle, if (c.len > 0) c.ptr else &empty_path_cmd, c.len, @floatCast(x), @floatCast(y), @backingInt(rule));
            },
            .coord => |x| {
                const y = second;
                const rule = if (third) |t| (switch (t) {
                    .rule => |r| ffi.FillRule.parse(r) orelse .nonzero,
                    .coord => .nonzero,
                }) else .nonzero;
                return ffi.zenith_canvas2d_is_point_in_path(handle, null, 0, @floatCast(x), @floatCast(y), @backingInt(rule));
            },
        }
    }

    pub fn isPointInStroke(self: *State, w: u32, h: u32, first: PathOrCoord, second: f64, third: ?f64, exec: *const Execution) bool {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return false;
        switch (first) {
            .path => |p| {
                const c = p.cmds();
                return ffi.zenith_canvas2d_is_point_in_stroke(handle, if (c.len > 0) c.ptr else &empty_path_cmd, c.len, @floatCast(second), @floatCast(third orelse 0));
            },
            .coord => |x| {
                return ffi.zenith_canvas2d_is_point_in_stroke(handle, null, 0, @floatCast(x), @floatCast(second));
            },
        }
    }

    pub fn fillText(self: *State, w: u32, h: u32, text: []const u8, x: f64, y: f64, max_width: ?f64, exec: *const Execution) void {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return;
        if (self.fill_style == .gradient) self.syncStyle(handle, false);
        const mw: f32 = if (max_width) |v| @floatCast(v) else std.math.nan(f32);
        ffi.zenith_canvas2d_fill_text(handle, text.ptr, text.len, @floatCast(x), @floatCast(y), mw);
    }

    pub fn strokeText(self: *State, w: u32, h: u32, text: []const u8, x: f64, y: f64, max_width: ?f64, exec: *const Execution) void {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return;
        if (self.stroke_style == .gradient) self.syncStyle(handle, true);
        const mw: f32 = if (max_width) |v| @floatCast(v) else std.math.nan(f32);
        ffi.zenith_canvas2d_stroke_text(handle, text.ptr, text.len, @floatCast(x), @floatCast(y), mw);
    }

    pub fn putImageData(
        self: *State,
        w: u32,
        h: u32,
        image_data: *ImageData,
        dx: f64,
        dy: f64,
        dirty_x_: ?f64,
        dirty_y_: ?f64,
        dirty_w_: ?f64,
        dirty_h_: ?f64,
        exec: *const Execution,
    ) void {
        const handle = self.ensureBackend(w, h, exec.page.group) orelse return;
        const local = exec.js.local orelse return;
        const bytes = image_data._data.local(local).slice();
        const src_w = image_data._width;
        const src_h = image_data._height;
        const d_x: i32 = if (dirty_x_) |v| floatToI32(v) else 0;
        const d_y: i32 = if (dirty_y_) |v| floatToI32(v) else 0;
        const d_w: i32 = if (dirty_w_) |v| floatToI32(v) else @intCast(src_w);
        const d_h: i32 = if (dirty_h_) |v| floatToI32(v) else @intCast(src_h);
        ffi.zenith_canvas2d_put_image_data(
            handle,
            bytes.ptr,
            bytes.len,
            src_w,
            src_h,
            floatToI32(dx),
            floatToI32(dy),
            d_x,
            d_y,
            d_w,
            d_h,
        );
    }

    pub fn getImageData(
        self: *State,
        w: u32,
        h: u32,
        sx: i32,
        sy: i32,
        sw: i32,
        sh: i32,
        exec: *Execution,
    ) !*ImageData {
        if (sw <= 0 or sh <= 0) return error.IndexSizeError;
        const img = try ImageData.init(@intCast(sw), @intCast(sh), null, exec);
        if (self.backend) |handle| {
            if (self.backend_w != w or self.backend_h != h) {
                self.resetForResize(w, h);
            } else {
                const local = exec.js.local orelse return img;
                const dst = img._data.local(local).slice();
                const seed = ffi.canvasSeed(exec.page.session);
                _ = ffi.zenith_canvas2d_get_image_data(handle, sx, sy, @intCast(sw), @intCast(sh), seed, dst.ptr, dst.len);
            }
        }
        return img;
    }

    pub fn drawImage(
        self: *State,
        w: u32,
        h: u32,
        source: ImageSource,
        a1: f64,
        a2: f64,
        a3: ?f64,
        a4: ?f64,
        a5: ?f64,
        a6: ?f64,
        a7: ?f64,
        a8: ?f64,
        exec: *const Execution,
    ) void {
        const src_info: struct { handle: ?*const ffi.Canvas2D, sw: u32, sh: u32 } = switch (source) {
            .canvas => |c| .{ .handle = c.backendHandle2D(), .sw = c.getWidth(), .sh = c.getHeight() },
            .offscreen => |o| .{ .handle = o.backendHandle2D(), .sw = o.getWidth(), .sh = o.getHeight() },
            .other => return,
        };
        const src_h = src_info.handle orelse return;
        const dst_h = self.ensureBackend(w, h, exec.page.group) orelse return;
        const fsw: f64 = @floatFromInt(src_info.sw);
        const fsh: f64 = @floatFromInt(src_info.sh);

        var sx: f64 = 0;
        var sy: f64 = 0;
        var sw: f64 = fsw;
        var sh: f64 = fsh;
        var dx: f64 = a1;
        var dy: f64 = a2;
        var dw: f64 = fsw;
        var dh: f64 = fsh;

        if (a5 != null and a6 != null and a7 != null and a8 != null) {
            sx = a1;
            sy = a2;
            sw = a3 orelse 0;
            sh = a4 orelse 0;
            dx = a5.?;
            dy = a6.?;
            dw = a7.?;
            dh = a8.?;
        } else if (a3 != null and a4 != null) {
            dw = a3.?;
            dh = a4.?;
        }
        ffi.zenith_canvas2d_draw_image_canvas(
            dst_h,
            src_h,
            @floatCast(sx),
            @floatCast(sy),
            @floatCast(sw),
            @floatCast(sh),
            @floatCast(dx),
            @floatCast(dy),
            @floatCast(dw),
            @floatCast(dh),
        );
    }
};

const empty_path_cmd: [1]ffi.PathCmd = .{.{ .op = 0 }};

fn unpackPathAndRule(first: ?PathOrRule, second: ?[]const u8) struct { ptr: ?[*]const ffi.PathCmd, len: usize, rule: ffi.FillRule } {
    if (first) |f| {
        switch (f) {
            .path => |p| {
                const c = p.cmds();
                const rule = if (second) |r| (ffi.FillRule.parse(r) orelse .nonzero) else .nonzero;
                return .{ .ptr = if (c.len > 0) c.ptr else &empty_path_cmd, .len = c.len, .rule = rule };
            },
            .rule => |r| return .{ .ptr = null, .len = 0, .rule = ffi.FillRule.parse(r) orelse .nonzero },
        }
    }
    return .{ .ptr = null, .len = 0, .rule = .nonzero };
}

fn objFloat(obj: js.Object, name: [:0]const u8, default: f64) f64 {
    const val = obj.get(name) catch return default;
    if (val.isNullOrUndefined()) return default;
    const n = val.toF64() catch return default;
    return if (std.math.isFinite(n)) n else default;
}

fn floatToI32(v: f64) i32 {
    if (!std.math.isFinite(v)) return 0;
    const clamped = std.math.clamp(@trunc(v), @as(f64, std.math.minInt(i32)), @as(f64, std.math.maxInt(i32)));
    return @intFromFloat(clamped);
}

fn parseFontSize(font: []const u8) ?f64 {
    return if (ffi.parseCanvasFont(font)) |p| p.size else null;
}

const testing = std.testing;
test "context2d: parseFontSize" {
    try testing.expectEqual(10, parseFontSize("10px sans-serif").?);
    try testing.expectEqual(20, parseFontSize("italic bold 20px/1.5 Arial, sans-serif").?);
    try testing.expectEqual(16, parseFontSize("12pt serif").?);
    try testing.expectEqual(24, parseFontSize("1.5em serif").?);
    try testing.expectEqual(null, parseFontSize("bold serif"));
    try testing.expectEqual(null, parseFontSize(""));
}

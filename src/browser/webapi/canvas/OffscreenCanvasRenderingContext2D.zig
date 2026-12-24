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

const js = @import("../../js/js.zig");

const ImageData = @import("../ImageData.zig");
const context2d = @import("context2d.zig"); // zenith-hook: canvas2d
const TextMetrics = @import("TextMetrics.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");
const CanvasGradient = @import("CanvasGradient.zig");
const CanvasPattern = @import("CanvasPattern.zig");
const Path2D = @import("Path2D.zig");

const Execution = js.Execution;

const OffscreenCanvasRenderingContext2D = @This();
_canvas: *OffscreenCanvas,
_state: context2d.State = .{},

fn getCanvas(self: *const OffscreenCanvasRenderingContext2D) *OffscreenCanvas {
    return self._canvas;
}

fn getFillStyle(self: *const OffscreenCanvasRenderingContext2D, exec: *const Execution) !context2d.StyleOutput {
    return self._state.getStyle(.fill, exec);
}

fn setFillStyle(self: *OffscreenCanvasRenderingContext2D, value: context2d.StyleInput) void {
    self._state.setStyle(.fill, value);
}

fn getStrokeStyle(self: *const OffscreenCanvasRenderingContext2D, exec: *const Execution) !context2d.StyleOutput {
    return self._state.getStyle(.stroke, exec);
}

fn setStrokeStyle(self: *OffscreenCanvasRenderingContext2D, value: context2d.StyleInput) void {
    self._state.setStyle(.stroke, value);
}

fn getLineDashOffset(self: *const OffscreenCanvasRenderingContext2D) f64 {
    return self._state.line_dash_offset;
}
fn setLineDashOffset(self: *OffscreenCanvasRenderingContext2D, v: f64) void {
    self._state.setLineDashOffset(v);
}

fn getShadowBlur(self: *const OffscreenCanvasRenderingContext2D) f64 {
    return self._state.shadow_blur;
}
fn setShadowBlur(self: *OffscreenCanvasRenderingContext2D, v: f64) void {
    self._state.setShadowBlur(v);
}

fn getShadowColor(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.shadow_color_raw;
}
fn setShadowColor(self: *OffscreenCanvasRenderingContext2D, v: []const u8, exec: *const Execution) !void {
    try self._state.setShadowColor(v, exec);
}

fn getShadowOffsetX(self: *const OffscreenCanvasRenderingContext2D) f64 {
    return self._state.shadow_offset_x;
}
fn setShadowOffsetX(self: *OffscreenCanvasRenderingContext2D, v: f64) void {
    self._state.setShadowOffsetX(v);
}

fn getShadowOffsetY(self: *const OffscreenCanvasRenderingContext2D) f64 {
    return self._state.shadow_offset_y;
}
fn setShadowOffsetY(self: *OffscreenCanvasRenderingContext2D, v: f64) void {
    self._state.setShadowOffsetY(v);
}

fn getFilter(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.filter;
}
fn setFilter(self: *OffscreenCanvasRenderingContext2D, v: []const u8, exec: *const Execution) !void {
    try self._state.setFilter(v, exec);
}

fn getImageSmoothingEnabled(self: *const OffscreenCanvasRenderingContext2D) bool {
    return self._state.image_smoothing_enabled;
}
fn setImageSmoothingEnabled(self: *OffscreenCanvasRenderingContext2D, v: bool) void {
    self._state.setImageSmoothingEnabled(v);
}

fn getImageSmoothingQuality(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.image_smoothing_quality;
}
fn setImageSmoothingQuality(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setImageSmoothingQuality(v);
}

fn getDirection(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.direction;
}
fn setDirection(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setDirection(v);
}

fn getLetterSpacing(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.letter_spacing;
}
fn setLetterSpacing(self: *OffscreenCanvasRenderingContext2D, v: []const u8, exec: *const Execution) !void {
    try self._state.setLetterSpacing(v, exec);
}

fn getWordSpacing(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.word_spacing;
}
fn setWordSpacing(self: *OffscreenCanvasRenderingContext2D, v: []const u8, exec: *const Execution) !void {
    try self._state.setWordSpacing(v, exec);
}

fn getFontKerning(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.font_kerning;
}
fn setFontKerning(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setFontKerning(v);
}

fn getGlobalAlpha(self: *const OffscreenCanvasRenderingContext2D) f64 {
    return self._state.global_alpha;
}
fn setGlobalAlpha(self: *OffscreenCanvasRenderingContext2D, v: f64) void {
    self._state.setGlobalAlpha(v);
}

fn getGlobalCompositeOperation(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.global_composite_operation;
}
fn setGlobalCompositeOperation(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setGlobalCompositeOperation(v);
}

fn getLineWidth(self: *const OffscreenCanvasRenderingContext2D) f64 {
    return self._state.line_width;
}
fn setLineWidth(self: *OffscreenCanvasRenderingContext2D, v: f64) void {
    self._state.setLineWidth(v);
}

fn getLineCap(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.line_cap.asStr();
}
fn setLineCap(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setLineCap(v);
}

fn getLineJoin(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.line_join.asStr();
}
fn setLineJoin(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setLineJoin(v);
}

fn getMiterLimit(self: *const OffscreenCanvasRenderingContext2D) f64 {
    return self._state.miter_limit;
}
fn setMiterLimit(self: *OffscreenCanvasRenderingContext2D, v: f64) void {
    self._state.setMiterLimit(v);
}

fn getTextAlign(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.text_align.asStr();
}
fn setTextAlign(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setTextAlign(v);
}

fn getTextBaseline(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.text_baseline.asStr();
}
fn setTextBaseline(self: *OffscreenCanvasRenderingContext2D, v: []const u8) void {
    self._state.setTextBaseline(v);
}

const WidthOrImageData = union(enum) {
    width: u32,
    image_data: *ImageData,
};

fn createImageData(
    _: *const OffscreenCanvasRenderingContext2D,
    width_or_image_data: WidthOrImageData,
    maybe_height: ?u32,
    maybe_settings: ?ImageData.ConstructorSettings,
    exec: *Execution,
) !*ImageData {
    switch (width_or_image_data) {
        .width => |width| {
            const height = maybe_height orelse return error.TypeError;
            return ImageData.init(width, height, maybe_settings, exec);
        },
        .image_data => |image_data| {
            return ImageData.init(image_data._width, image_data._height, null, exec);
        },
    }
}

fn putImageData(self: *OffscreenCanvasRenderingContext2D, image_data: *ImageData, dx: f64, dy: f64, dirty_x: ?f64, dirty_y: ?f64, dirty_w: ?f64, dirty_h: ?f64, exec: *const Execution) void {
    painted(exec);
    self._state.putImageData(self._canvas.getWidth(), self._canvas.getHeight(), image_data, dx, dy, dirty_x, dirty_y, dirty_w, dirty_h, exec);
}

fn drawImage(self: *OffscreenCanvasRenderingContext2D, source: context2d.ImageSource, a1: f64, a2: f64, a3: ?f64, a4: ?f64, a5: ?f64, a6: ?f64, a7: ?f64, a8: ?f64, exec: *const Execution) void {
    painted(exec);
    self._state.drawImage(self._canvas.getWidth(), self._canvas.getHeight(), source, a1, a2, a3, a4, a5, a6, a7, a8, exec);
}

fn getImageData(self: *OffscreenCanvasRenderingContext2D, sx: i32, sy: i32, sw: i32, sh: i32, exec: *Execution) !*ImageData {
    return self._state.getImageData(self._canvas.getWidth(), self._canvas.getHeight(), sx, sy, sw, sh, exec);
}

fn getFont(self: *const OffscreenCanvasRenderingContext2D) []const u8 {
    return self._state.font();
}

pub fn setFont(self: *OffscreenCanvasRenderingContext2D, value: []const u8, exec: *const Execution) !void {
    return self._state.setFont(value, exec);
}

pub fn measureText(self: *const OffscreenCanvasRenderingContext2D, text: []const u8, exec: *const Execution) !*TextMetrics {
    return self._state.measureText(text, exec);
}

pub fn setLineDash(self: *OffscreenCanvasRenderingContext2D, segments: []const f64, exec: *const Execution) !void {
    return self._state.setLineDash(segments, exec);
}

fn getLineDash(self: *const OffscreenCanvasRenderingContext2D) []const f64 {
    return self._state.lineDash();
}

fn roundRect(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, w: f64, h: f64, radii: ?js.Value, exec: *const Execution) void {
    self._state.roundRect(self._canvas.getWidth(), self._canvas.getHeight(), x, y, w, h, radii, exec);
}

pub fn ellipse(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, rx: f64, ry: f64, rot: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
    try self._state.ellipse(self._canvas.getWidth(), self._canvas.getHeight(), x, y, rx, ry, rot, start, end, ccw, exec);
}

fn isPointInPath(self: *OffscreenCanvasRenderingContext2D, first: context2d.PathOrCoord, second: f64, third: ?context2d.RuleOrCoord, fourth: ?[]const u8, exec: *const Execution) bool {
    return self._state.isPointInPath(self._canvas.getWidth(), self._canvas.getHeight(), first, second, third, fourth, exec);
}

fn isPointInStroke(self: *OffscreenCanvasRenderingContext2D, first: context2d.PathOrCoord, second: f64, third: ?f64, exec: *const Execution) bool {
    return self._state.isPointInStroke(self._canvas.getWidth(), self._canvas.getHeight(), first, second, third, exec);
}

fn createLinearGradient(_: *const OffscreenCanvasRenderingContext2D, x0: f64, y0: f64, x1: f64, y1: f64, exec: *const Execution) !*CanvasGradient {
    return CanvasGradient.initLinear(x0, y0, x1, y1, exec);
}

fn createRadialGradient(_: *const OffscreenCanvasRenderingContext2D, x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64, exec: *const Execution) !*CanvasGradient {
    return CanvasGradient.initRadial(x0, y0, r0, x1, y1, r1, exec);
}

fn createConicGradient(_: *const OffscreenCanvasRenderingContext2D, start_angle: f64, x: f64, y: f64, exec: *const Execution) !*CanvasGradient {
    return CanvasGradient.initConic(start_angle, x, y, exec);
}

fn createPattern(_: *const OffscreenCanvasRenderingContext2D, _: js.Value, repetition_: ?[]const u8, exec: *const Execution) !*CanvasPattern {
    const repetition = repetition_ orelse "repeat";
    const known = [_][]const u8{ "", "repeat", "repeat-x", "repeat-y", "no-repeat" };
    for (known) |k| {
        if (std.mem.eql(u8, repetition, k)) return CanvasPattern.init(k, exec);
    }
    return error.SyntaxError;
}

pub fn save(self: *OffscreenCanvasRenderingContext2D, exec: *const Execution) !void {
    try self._state.save(self._canvas.getWidth(), self._canvas.getHeight(), exec);
}

pub fn restore(self: *OffscreenCanvasRenderingContext2D, exec: *const Execution) void {
    self._state.restore(self._canvas.getWidth(), self._canvas.getHeight(), exec);
}

pub fn scale(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, exec: *const Execution) void {
    self._state.scale(self._canvas.getWidth(), self._canvas.getHeight(), x, y, exec);
}

pub fn rotate(self: *OffscreenCanvasRenderingContext2D, angle: f64, exec: *const Execution) void {
    self._state.rotate(self._canvas.getWidth(), self._canvas.getHeight(), angle, exec);
}

pub fn translate(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, exec: *const Execution) void {
    self._state.translate(self._canvas.getWidth(), self._canvas.getHeight(), x, y, exec);
}

pub fn transform(self: *OffscreenCanvasRenderingContext2D, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64, exec: *const Execution) void {
    self._state.transform(self._canvas.getWidth(), self._canvas.getHeight(), a, b, c, d, e, f, exec);
}

fn setTransform(self: *OffscreenCanvasRenderingContext2D, first: ?js.Value, b: ?f64, c: ?f64, d: ?f64, e: ?f64, f: ?f64, exec: *const Execution) void {
    self._state.setTransform(self._canvas.getWidth(), self._canvas.getHeight(), first, b, c, d, e, f, exec);
}

fn resetTransform(self: *OffscreenCanvasRenderingContext2D, exec: *const Execution) void {
    self._state.resetTransform(self._canvas.getWidth(), self._canvas.getHeight(), exec);
}

fn clearRect(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) void {
    self._state.clearRect(self._canvas.getWidth(), self._canvas.getHeight(), x, y, w, h, exec);
}

fn fillRect(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) void {
    painted(exec);
    self._state.fillRect(self._canvas.getWidth(), self._canvas.getHeight(), x, y, w, h, exec);
}

fn strokeRect(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) void {
    painted(exec);
    self._state.strokeRect(self._canvas.getWidth(), self._canvas.getHeight(), x, y, w, h, exec);
}

fn beginPath(self: *OffscreenCanvasRenderingContext2D, exec: *const Execution) void {
    self._state.beginPath(self._canvas.getWidth(), self._canvas.getHeight(), exec);
}

fn closePath(self: *OffscreenCanvasRenderingContext2D, exec: *const Execution) void {
    self._state.closePath(self._canvas.getWidth(), self._canvas.getHeight(), exec);
}

fn moveTo(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, exec: *const Execution) void {
    self._state.moveTo(self._canvas.getWidth(), self._canvas.getHeight(), x, y, exec);
}

fn lineTo(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, exec: *const Execution) void {
    self._state.lineTo(self._canvas.getWidth(), self._canvas.getHeight(), x, y, exec);
}

fn quadraticCurveTo(self: *OffscreenCanvasRenderingContext2D, cpx: f64, cpy: f64, x: f64, y: f64, exec: *const Execution) void {
    self._state.quadraticCurveTo(self._canvas.getWidth(), self._canvas.getHeight(), cpx, cpy, x, y, exec);
}

fn bezierCurveTo(self: *OffscreenCanvasRenderingContext2D, cp1x: f64, cp1y: f64, cp2x: f64, cp2y: f64, x: f64, y: f64, exec: *const Execution) void {
    self._state.bezierCurveTo(self._canvas.getWidth(), self._canvas.getHeight(), cp1x, cp1y, cp2x, cp2y, x, y, exec);
}

pub fn arc(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, radius: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
    try self._state.arc(self._canvas.getWidth(), self._canvas.getHeight(), x, y, radius, start, end, ccw, exec);
}

fn arcTo(self: *OffscreenCanvasRenderingContext2D, x1: f64, y1: f64, x2: f64, y2: f64, radius: f64, exec: *const Execution) !void {
    try self._state.arcTo(self._canvas.getWidth(), self._canvas.getHeight(), x1, y1, x2, y2, radius, exec);
}

pub fn rect(self: *OffscreenCanvasRenderingContext2D, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) void {
    self._state.rect(self._canvas.getWidth(), self._canvas.getHeight(), x, y, w, h, exec);
}

pub fn fill(self: *OffscreenCanvasRenderingContext2D, first: ?context2d.PathOrRule, second: ?[]const u8, exec: *const Execution) void {
    painted(exec);
    self._state.fill(self._canvas.getWidth(), self._canvas.getHeight(), first, second, exec);
}

pub fn stroke(self: *OffscreenCanvasRenderingContext2D, maybe_path: ?*Path2D, exec: *const Execution) void {
    painted(exec);
    self._state.stroke(self._canvas.getWidth(), self._canvas.getHeight(), maybe_path, exec);
}

pub fn clip(self: *OffscreenCanvasRenderingContext2D, first: ?context2d.PathOrRule, second: ?[]const u8, exec: *const Execution) void {
    self._state.clip(self._canvas.getWidth(), self._canvas.getHeight(), first, second, exec);
}

fn fillText(self: *OffscreenCanvasRenderingContext2D, text: []const u8, x: f64, y: f64, max_width: ?f64, exec: *const Execution) void {
    painted(exec);
    self._state.fillText(self._canvas.getWidth(), self._canvas.getHeight(), text, x, y, max_width, exec);
}

fn strokeText(self: *OffscreenCanvasRenderingContext2D, text: []const u8, x: f64, y: f64, max_width: ?f64, exec: *const Execution) void {
    painted(exec);
    self._state.strokeText(self._canvas.getWidth(), self._canvas.getHeight(), text, x, y, max_width, exec);
}

fn painted(exec: *const Execution) void {
    exec.page.status.noteUnsupported(.canvas2d);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(OffscreenCanvasRenderingContext2D);

    pub const Meta = struct {
        pub const name = "OffscreenCanvasRenderingContext2D";

        pub var class_id: bridge.ClassId = undefined;
    };

    pub const canvas = bridge.accessor(OffscreenCanvasRenderingContext2D.getCanvas, null, .{});
    pub const font = bridge.accessor(OffscreenCanvasRenderingContext2D.getFont, OffscreenCanvasRenderingContext2D.setFont, .{});
    pub const measureText = bridge.function(OffscreenCanvasRenderingContext2D.measureText, .{});
    pub const setLineDash = bridge.function(OffscreenCanvasRenderingContext2D.setLineDash, .{});
    pub const getLineDash = bridge.function(OffscreenCanvasRenderingContext2D.getLineDash, .{});
    pub const lineDashOffset = bridge.accessor(OffscreenCanvasRenderingContext2D.getLineDashOffset, OffscreenCanvasRenderingContext2D.setLineDashOffset, .{});
    pub const roundRect = bridge.function(OffscreenCanvasRenderingContext2D.roundRect, .{});
    pub const ellipse = bridge.function(OffscreenCanvasRenderingContext2D.ellipse, .{});
    pub const isPointInPath = bridge.function(OffscreenCanvasRenderingContext2D.isPointInPath, .{});
    pub const isPointInStroke = bridge.function(OffscreenCanvasRenderingContext2D.isPointInStroke, .{});
    pub const createLinearGradient = bridge.function(OffscreenCanvasRenderingContext2D.createLinearGradient, .{});
    pub const createRadialGradient = bridge.function(OffscreenCanvasRenderingContext2D.createRadialGradient, .{});
    pub const createConicGradient = bridge.function(OffscreenCanvasRenderingContext2D.createConicGradient, .{});
    pub const createPattern = bridge.function(OffscreenCanvasRenderingContext2D.createPattern, .{});
    pub const shadowBlur = bridge.accessor(OffscreenCanvasRenderingContext2D.getShadowBlur, OffscreenCanvasRenderingContext2D.setShadowBlur, .{});
    pub const shadowColor = bridge.accessor(OffscreenCanvasRenderingContext2D.getShadowColor, OffscreenCanvasRenderingContext2D.setShadowColor, .{});
    pub const shadowOffsetX = bridge.accessor(OffscreenCanvasRenderingContext2D.getShadowOffsetX, OffscreenCanvasRenderingContext2D.setShadowOffsetX, .{});
    pub const shadowOffsetY = bridge.accessor(OffscreenCanvasRenderingContext2D.getShadowOffsetY, OffscreenCanvasRenderingContext2D.setShadowOffsetY, .{});
    pub const filter = bridge.accessor(OffscreenCanvasRenderingContext2D.getFilter, OffscreenCanvasRenderingContext2D.setFilter, .{});
    pub const imageSmoothingEnabled = bridge.accessor(OffscreenCanvasRenderingContext2D.getImageSmoothingEnabled, OffscreenCanvasRenderingContext2D.setImageSmoothingEnabled, .{});
    pub const imageSmoothingQuality = bridge.accessor(OffscreenCanvasRenderingContext2D.getImageSmoothingQuality, OffscreenCanvasRenderingContext2D.setImageSmoothingQuality, .{});
    pub const direction = bridge.accessor(OffscreenCanvasRenderingContext2D.getDirection, OffscreenCanvasRenderingContext2D.setDirection, .{});
    pub const letterSpacing = bridge.accessor(OffscreenCanvasRenderingContext2D.getLetterSpacing, OffscreenCanvasRenderingContext2D.setLetterSpacing, .{});
    pub const wordSpacing = bridge.accessor(OffscreenCanvasRenderingContext2D.getWordSpacing, OffscreenCanvasRenderingContext2D.setWordSpacing, .{});
    pub const fontKerning = bridge.accessor(OffscreenCanvasRenderingContext2D.getFontKerning, OffscreenCanvasRenderingContext2D.setFontKerning, .{});
    pub const globalAlpha = bridge.accessor(OffscreenCanvasRenderingContext2D.getGlobalAlpha, OffscreenCanvasRenderingContext2D.setGlobalAlpha, .{});
    pub const globalCompositeOperation = bridge.accessor(OffscreenCanvasRenderingContext2D.getGlobalCompositeOperation, OffscreenCanvasRenderingContext2D.setGlobalCompositeOperation, .{});
    pub const strokeStyle = bridge.accessor(OffscreenCanvasRenderingContext2D.getStrokeStyle, OffscreenCanvasRenderingContext2D.setStrokeStyle, .{});
    pub const lineWidth = bridge.accessor(OffscreenCanvasRenderingContext2D.getLineWidth, OffscreenCanvasRenderingContext2D.setLineWidth, .{});
    pub const lineCap = bridge.accessor(OffscreenCanvasRenderingContext2D.getLineCap, OffscreenCanvasRenderingContext2D.setLineCap, .{});
    pub const lineJoin = bridge.accessor(OffscreenCanvasRenderingContext2D.getLineJoin, OffscreenCanvasRenderingContext2D.setLineJoin, .{});
    pub const miterLimit = bridge.accessor(OffscreenCanvasRenderingContext2D.getMiterLimit, OffscreenCanvasRenderingContext2D.setMiterLimit, .{});
    pub const textAlign = bridge.accessor(OffscreenCanvasRenderingContext2D.getTextAlign, OffscreenCanvasRenderingContext2D.setTextAlign, .{});
    pub const textBaseline = bridge.accessor(OffscreenCanvasRenderingContext2D.getTextBaseline, OffscreenCanvasRenderingContext2D.setTextBaseline, .{});

    pub const fillStyle = bridge.accessor(OffscreenCanvasRenderingContext2D.getFillStyle, OffscreenCanvasRenderingContext2D.setFillStyle, .{});
    pub const createImageData = bridge.function(OffscreenCanvasRenderingContext2D.createImageData, .{});

    pub const putImageData = bridge.function(OffscreenCanvasRenderingContext2D.putImageData, .{});
    pub const drawImage = bridge.function(OffscreenCanvasRenderingContext2D.drawImage, .{});
    pub const getImageData = bridge.function(OffscreenCanvasRenderingContext2D.getImageData, .{});
    pub const save = bridge.function(OffscreenCanvasRenderingContext2D.save, .{});
    pub const restore = bridge.function(OffscreenCanvasRenderingContext2D.restore, .{});
    pub const scale = bridge.function(OffscreenCanvasRenderingContext2D.scale, .{});
    pub const rotate = bridge.function(OffscreenCanvasRenderingContext2D.rotate, .{});
    pub const translate = bridge.function(OffscreenCanvasRenderingContext2D.translate, .{});
    pub const transform = bridge.function(OffscreenCanvasRenderingContext2D.transform, .{});
    pub const setTransform = bridge.function(OffscreenCanvasRenderingContext2D.setTransform, .{});
    pub const resetTransform = bridge.function(OffscreenCanvasRenderingContext2D.resetTransform, .{});
    pub const clearRect = bridge.function(OffscreenCanvasRenderingContext2D.clearRect, .{});
    pub const fillRect = bridge.function(OffscreenCanvasRenderingContext2D.fillRect, .{});
    pub const strokeRect = bridge.function(OffscreenCanvasRenderingContext2D.strokeRect, .{});
    pub const beginPath = bridge.function(OffscreenCanvasRenderingContext2D.beginPath, .{});
    pub const closePath = bridge.function(OffscreenCanvasRenderingContext2D.closePath, .{});
    pub const moveTo = bridge.function(OffscreenCanvasRenderingContext2D.moveTo, .{});
    pub const lineTo = bridge.function(OffscreenCanvasRenderingContext2D.lineTo, .{});
    pub const quadraticCurveTo = bridge.function(OffscreenCanvasRenderingContext2D.quadraticCurveTo, .{});
    pub const bezierCurveTo = bridge.function(OffscreenCanvasRenderingContext2D.bezierCurveTo, .{});
    pub const arc = bridge.function(OffscreenCanvasRenderingContext2D.arc, .{});
    pub const arcTo = bridge.function(OffscreenCanvasRenderingContext2D.arcTo, .{});
    pub const rect = bridge.function(OffscreenCanvasRenderingContext2D.rect, .{});
    pub const fill = bridge.function(OffscreenCanvasRenderingContext2D.fill, .{});
    pub const stroke = bridge.function(OffscreenCanvasRenderingContext2D.stroke, .{});
    pub const clip = bridge.function(OffscreenCanvasRenderingContext2D.clip, .{});
    pub const fillText = bridge.function(OffscreenCanvasRenderingContext2D.fillText, .{});
    pub const strokeText = bridge.function(OffscreenCanvasRenderingContext2D.strokeText, .{});
};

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

const lp = @import("lightpanda");

const js = @import("../../js/js.zig");
const PageGroup = @import("../../PageGroup.zig");

const Execution = js.Execution;
const ffi = lp.zenith.canvas_ffi; // zenith-hook: canvas2d

const TextMetrics = @This();

_rc: lp.RC = .{},
_metrics: ffi.TextMetricsData,

pub fn initFromMetrics(metrics: ffi.TextMetricsData, exec: *const Execution) !*TextMetrics {
    return exec._factory.create(TextMetrics{
        ._metrics = metrics,
    });
}

pub fn deinit(self: *TextMetrics, group: *PageGroup) void {
    group.factory.destroy(self);
}

pub fn acquireRef(self: *TextMetrics) void {
    self._rc.acquire();
}

pub fn releaseRef(self: *TextMetrics, group: *PageGroup) void {
    self._rc.release(self, group);
}

fn getWidth(self: *const TextMetrics) f64 {
    return self._metrics.width;
}
fn getActualBoundingBoxLeft(self: *const TextMetrics) f64 {
    return self._metrics.actual_bounding_box_left;
}
fn getActualBoundingBoxRight(self: *const TextMetrics) f64 {
    return self._metrics.actual_bounding_box_right;
}
fn getActualBoundingBoxAscent(self: *const TextMetrics) f64 {
    return self._metrics.actual_bounding_box_ascent;
}
fn getActualBoundingBoxDescent(self: *const TextMetrics) f64 {
    return self._metrics.actual_bounding_box_descent;
}
fn getFontBoundingBoxAscent(self: *const TextMetrics) f64 {
    return self._metrics.font_bounding_box_ascent;
}
fn getFontBoundingBoxDescent(self: *const TextMetrics) f64 {
    return self._metrics.font_bounding_box_descent;
}
fn getEmHeightAscent(self: *const TextMetrics) f64 {
    return self._metrics.em_height_ascent;
}
fn getEmHeightDescent(self: *const TextMetrics) f64 {
    return self._metrics.em_height_descent;
}
fn getHangingBaseline(self: *const TextMetrics) f64 {
    return self._metrics.hanging_baseline;
}
fn getAlphabeticBaseline(self: *const TextMetrics) f64 {
    return self._metrics.alphabetic_baseline;
}
fn getIdeographicBaseline(self: *const TextMetrics) f64 {
    return self._metrics.ideographic_baseline;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(TextMetrics);

    pub const Meta = struct {
        pub const name = "TextMetrics";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const width = bridge.accessor(TextMetrics.getWidth, null, .{});
    pub const actualBoundingBoxLeft = bridge.accessor(TextMetrics.getActualBoundingBoxLeft, null, .{});
    pub const actualBoundingBoxRight = bridge.accessor(TextMetrics.getActualBoundingBoxRight, null, .{});
    pub const actualBoundingBoxAscent = bridge.accessor(TextMetrics.getActualBoundingBoxAscent, null, .{});
    pub const actualBoundingBoxDescent = bridge.accessor(TextMetrics.getActualBoundingBoxDescent, null, .{});
    pub const fontBoundingBoxAscent = bridge.accessor(TextMetrics.getFontBoundingBoxAscent, null, .{});
    pub const fontBoundingBoxDescent = bridge.accessor(TextMetrics.getFontBoundingBoxDescent, null, .{});
    pub const emHeightAscent = bridge.accessor(TextMetrics.getEmHeightAscent, null, .{});
    pub const emHeightDescent = bridge.accessor(TextMetrics.getEmHeightDescent, null, .{});
    pub const hangingBaseline = bridge.accessor(TextMetrics.getHangingBaseline, null, .{});
    pub const alphabeticBaseline = bridge.accessor(TextMetrics.getAlphabeticBaseline, null, .{});
    pub const ideographicBaseline = bridge.accessor(TextMetrics.getIdeographicBaseline, null, .{});
};

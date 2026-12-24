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

const Execution = js.Execution;
const ffi = lp.zenith.canvas_ffi; // zenith-hook: canvas2d

const CanvasGradient = @This();

_kind: ffi.GradientKind = .linear,
_params: [6]f32 = .{ 0, 0, 0, 0, 0, 0 },
_stops: std.ArrayList(ffi.GradientStop) = .empty,

pub fn initLinear(x0: f64, y0: f64, x1: f64, y1: f64, exec: *const Execution) !*CanvasGradient {
    return exec._factory.create(CanvasGradient{
        ._kind = .linear,
        ._params = .{ @floatCast(x0), @floatCast(y0), @floatCast(x1), @floatCast(y1), 0, 0 },
    });
}

pub fn initRadial(x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64, exec: *const Execution) !*CanvasGradient {
    if (r0 < 0 or r1 < 0) return error.IndexSizeError;
    return exec._factory.create(CanvasGradient{
        ._kind = .radial,
        ._params = .{ @floatCast(x0), @floatCast(y0), @floatCast(r0), @floatCast(x1), @floatCast(y1), @floatCast(r1) },
    });
}

pub fn initConic(start_angle: f64, x: f64, y: f64, exec: *const Execution) !*CanvasGradient {
    return exec._factory.create(CanvasGradient{
        ._kind = .conic,
        ._params = .{ @floatCast(start_angle), @floatCast(x), @floatCast(y), 0, 0, 0 },
    });
}

fn addColorStop(self: *CanvasGradient, offset: f64, color_str: []const u8, exec: *const Execution) !void {
    if (!(offset >= 0 and offset <= 1)) return error.IndexSizeError;
    const rgba = ffi.parseCssColor(color_str) orelse return error.SyntaxError;
    try self._stops.append(exec.page_arena, .{
        .offset = @floatCast(offset),
        .r = rgba.r,
        .g = rgba.g,
        .b = rgba.b,
        .a = rgba.a,
    });
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(CanvasGradient);

    pub const Meta = struct {
        pub const name = "CanvasGradient";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const addColorStop = bridge.function(CanvasGradient.addColorStop, .{});
};

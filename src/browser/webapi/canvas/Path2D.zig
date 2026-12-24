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

const Path2D = @This();

const Source = union(enum) {
    path: *Path2D, // must be first, anything can be coerced to a string
    svg: []const u8,
};

_cmds: std.ArrayList(ffi.PathCmd) = .empty,

pub fn cmds(self: *const Path2D) []const ffi.PathCmd {
    return self._cmds.items;
}

fn init(source: ?Source, exec: *const Execution) !js.NoIdentity(Path2D) {
    var list: std.ArrayList(ffi.PathCmd) = .empty;
    if (source) |src| {
        switch (src) {
            .path => |other| try list.appendSlice(exec.page_arena, other._cmds.items),
            .svg => {},
        }
    }
    return .wrap(try exec._factory.create(Path2D{ ._cmds = list }));
}

fn addPath(self: *Path2D, other: *Path2D, _: ?js.Value, exec: *const Execution) !void {
    try self._cmds.appendSlice(exec.page_arena, other._cmds.items);
}

fn closePath(self: *Path2D, exec: *const Execution) !void {
    try self._cmds.append(exec.page_arena, .{ .op = @backingInt(ffi.PathCmdOp.close) });
}

fn moveTo(self: *Path2D, x: f64, y: f64, exec: *const Execution) !void {
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.move_to),
        .a = @floatCast(x),
        .b = @floatCast(y),
    });
}

fn lineTo(self: *Path2D, x: f64, y: f64, exec: *const Execution) !void {
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.line_to),
        .a = @floatCast(x),
        .b = @floatCast(y),
    });
}

fn quadraticCurveTo(self: *Path2D, cpx: f64, cpy: f64, x: f64, y: f64, exec: *const Execution) !void {
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.quad_to),
        .a = @floatCast(cpx),
        .b = @floatCast(cpy),
        .c = @floatCast(x),
        .d = @floatCast(y),
    });
}

fn bezierCurveTo(self: *Path2D, cp1x: f64, cp1y: f64, cp2x: f64, cp2y: f64, x: f64, y: f64, exec: *const Execution) !void {
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.bezier_to),
        .a = @floatCast(cp1x),
        .b = @floatCast(cp1y),
        .c = @floatCast(cp2x),
        .d = @floatCast(cp2y),
        .e = @floatCast(x),
        .f = @floatCast(y),
    });
}

fn arc(self: *Path2D, x: f64, y: f64, radius: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
    if (radius < 0) return error.IndexSizeError;
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.arc),
        .flags = if (ccw orelse false) 1 else 0,
        .a = @floatCast(x),
        .b = @floatCast(y),
        .c = @floatCast(radius),
        .d = @floatCast(start),
        .e = @floatCast(end),
    });
}

fn arcTo(self: *Path2D, x1: f64, y1: f64, x2: f64, y2: f64, radius: f64, exec: *const Execution) !void {
    if (radius < 0) return error.IndexSizeError;
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.arc_to),
        .a = @floatCast(x1),
        .b = @floatCast(y1),
        .c = @floatCast(x2),
        .d = @floatCast(y2),
        .e = @floatCast(radius),
    });
}

fn ellipse(self: *Path2D, x: f64, y: f64, rx: f64, ry: f64, rot: f64, start: f64, end: f64, ccw: ?bool, exec: *const Execution) !void {
    if (rx < 0 or ry < 0) return error.IndexSizeError;
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.ellipse),
        .flags = if (ccw orelse false) 1 else 0,
        .a = @floatCast(x),
        .b = @floatCast(y),
        .c = @floatCast(rx),
        .d = @floatCast(ry),
        .e = @floatCast(rot),
        .f = @floatCast(start),
        .g = @floatCast(end),
    });
}

fn rect(self: *Path2D, x: f64, y: f64, w: f64, h: f64, exec: *const Execution) !void {
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.rect),
        .a = @floatCast(x),
        .b = @floatCast(y),
        .c = @floatCast(w),
        .d = @floatCast(h),
    });
}

fn roundRect(self: *Path2D, x: f64, y: f64, w: f64, h: f64, radii_: ?js.Value, exec: *const Execution) !void {
    const r = parseRadii(radii_);
    try self._cmds.append(exec.page_arena, .{
        .op = @backingInt(ffi.PathCmdOp.round_rect),
        .a = @floatCast(x),
        .b = @floatCast(y),
        .c = @floatCast(w),
        .d = @floatCast(h),
        .e = r[0],
        .f = r[1],
        .g = r[2],
        .h = r[3],
    });
}

pub fn parseRadii(radii_: ?js.Value) [4]f32 {
    const v = radii_ orelse return .{ 0, 0, 0, 0 };
    if (v.isNullOrUndefined()) return .{ 0, 0, 0, 0 };
    if (v.isArray()) {
        const arr = v.toArray();
        const len = arr.len();
        var vals: [4]f32 = .{ 0, 0, 0, 0 };
        var count: usize = 0;
        var i: usize = 0;
        while (i < len and count < 4) : (i += 1) {
            const elem = arr.get(@intCast(i)) catch continue;
            vals[count] = extractRadius(elem);
            count += 1;
        }
        return switch (count) {
            0 => .{ 0, 0, 0, 0 },
            1 => .{ vals[0], vals[0], vals[0], vals[0] },
            2 => .{ vals[0], vals[1], vals[0], vals[1] },
            3 => .{ vals[0], vals[1], vals[2], vals[1] },
            else => vals,
        };
    }
    const r = extractRadius(v);
    return .{ r, r, r, r };
}

fn extractRadius(v: js.Value) f32 {
    if (v.isNumber()) {
        const n = v.toF64() catch return 0;
        return if (std.math.isFinite(n) and n > 0) @floatCast(n) else 0;
    }
    if (v.isObject()) {
        const obj = v.toObject();
        const xv = obj.get("x") catch return 0;
        if (!xv.isNullOrUndefined()) {
            const n = xv.toF64() catch return 0;
            return if (std.math.isFinite(n) and n > 0) @floatCast(n) else 0;
        }
    }
    return 0;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(Path2D);

    pub const Meta = struct {
        pub const name = "Path2D";
        pub var class_id: bridge.ClassId = undefined;
        pub const optional_identity = true;
    };

    pub const constructor = bridge.constructor(Path2D.init, .{});
    pub const addPath = bridge.function(Path2D.addPath, .{});
    pub const closePath = bridge.function(Path2D.closePath, .{});
    pub const moveTo = bridge.function(Path2D.moveTo, .{});
    pub const lineTo = bridge.function(Path2D.lineTo, .{});
    pub const quadraticCurveTo = bridge.function(Path2D.quadraticCurveTo, .{});
    pub const bezierCurveTo = bridge.function(Path2D.bezierCurveTo, .{});
    pub const arc = bridge.function(Path2D.arc, .{});
    pub const arcTo = bridge.function(Path2D.arcTo, .{});
    pub const ellipse = bridge.function(Path2D.ellipse, .{});
    pub const rect = bridge.function(Path2D.rect, .{});
    pub const roundRect = bridge.function(Path2D.roundRect, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: Path2D" {
    try testing.htmlRunner("canvas/path2d.html", .{});
}

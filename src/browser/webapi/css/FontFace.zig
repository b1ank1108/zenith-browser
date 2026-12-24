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
const PageGroup = @import("../../PageGroup.zig");
const Frame = @import("../../Frame.zig");

const ffi = lp.zenith.canvas_ffi; // zenith-hook: fonts

const FontFace = @This();

pub const Status = enum {
    unloaded,
    loading,
    loaded,
    @"error",

    pub fn asStr(self: Status) []const u8 {
        return switch (self) {
            .unloaded => "unloaded",
            .loading => "loading",
            .loaded => "loaded",
            .@"error" => "error",
        };
    }
};

pub const Descriptors = struct {
    display: ?[]const u8 = null,
    featureSettings: ?[]const u8 = null,
    stretch: ?[]const u8 = null,
    style: ?[]const u8 = null,
    unicodeRange: ?[]const u8 = null,
    variant: ?[]const u8 = null,
    weight: ?[]const u8 = null,
};

_rc: lp.RC = .{},
_arena: *lp.Arena,
_family: []const u8,
_source: []const u8 = "",
_is_binary: bool = false,
_status: Status = .unloaded,
_style: []const u8 = "normal",
_weight: []const u8 = "normal",
_stretch: []const u8 = "normal",
_unicode_range: []const u8 = "U+0-10FFFF",
_variant: []const u8 = "normal",
_feature_settings: []const u8 = "normal",
_display: []const u8 = "auto",
_loaded_resolver: ?js.PromiseResolver.Global = null,

pub fn init(family: []const u8, source: js.Value, descriptors_: ?Descriptors, frame: *Frame) !*FontFace {
    const arena = try frame.getArena(.tiny, "FontFace");
    errdefer arena.release();
    const alloc = arena.allocator();

    var is_binary = false;
    var src_str: []const u8 = "";
    if (source.isArrayBuffer() or source.isArrayBufferView()) {
        is_binary = true;
    } else if (!source.isNullOrUndefined()) {
        src_str = try source.toStringSliceWithAlloc(alloc);
    }

    const d = descriptors_ orelse Descriptors{};
    const self = try arena.create(FontFace);
    self.* = .{
        ._arena = arena,
        ._family = try arena.dupe(u8, family),
        ._source = src_str,
        ._is_binary = is_binary,
        ._status = if (is_binary) .loaded else .unloaded,
        ._style = if (d.style) |v| try arena.dupe(u8, v) else "normal",
        ._weight = if (d.weight) |v| try arena.dupe(u8, v) else "normal",
        ._stretch = if (d.stretch) |v| try arena.dupe(u8, v) else "normal",
        ._unicode_range = if (d.unicodeRange) |v| try arena.dupe(u8, v) else "U+0-10FFFF",
        ._variant = if (d.variant) |v| try arena.dupe(u8, v) else "normal",
        ._feature_settings = if (d.featureSettings) |v| try arena.dupe(u8, v) else "normal",
        ._display = if (d.display) |v| try arena.dupe(u8, v) else "auto",
    };
    return self;
}

pub fn deinit(self: *FontFace, _: *PageGroup) void {
    if (self._loaded_resolver) |r| {
        r.release();
        self._loaded_resolver = null;
    }
    self._arena.release();
}

pub fn releaseRef(self: *FontFace, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *FontFace) void {
    self._rc.acquire();
}

pub fn evaluateLoad(self: *FontFace) bool {
    if (self._status == .loaded) return true;
    if (self._status == .@"error") return false;
    if (self._is_binary) {
        self._status = .loaded;
        return true;
    }
    const ok = hasAvailableLocalOrRemoteSource(self._source);
    self._status = if (ok) .loaded else .@"error";
    return ok;
}

fn hasAvailableLocalOrRemoteSource(src: []const u8) bool {
    var has_local = false;
    var has_url = false;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        if (i + 6 <= src.len and std.ascii.eqlIgnoreCase(src[i .. i + 6], "local(")) {
            has_local = true;
            const arg_start = i + 6;
            const close = std.mem.indexOfScalarPos(u8, src, arg_start, ')') orelse src.len;
            const arg = std.mem.trim(u8, src[arg_start..close], " \t\r\n");
            if (ffi.fontExists(arg)) return true;
            i = close;
        } else if (i + 4 <= src.len and std.ascii.eqlIgnoreCase(src[i .. i + 4], "url(")) {
            has_url = true;
            const close = std.mem.indexOfScalarPos(u8, src, i + 4, ')') orelse src.len;
            i = close;
        }
    }
    if (has_url or !has_local) return true;
    return false;
}

fn settlePendingLoaded(self: *FontFace, ok: bool, frame: *Frame) void {
    const g = self._loaded_resolver orelse return;
    self._loaded_resolver = null;
    defer g.release();
    const local = frame.js.local orelse return;
    const resolver = g.local(local);
    if (ok) {
        resolver.resolve("FontFace.loaded", self);
    } else {
        resolver.rejectError("FontFace.loaded", .{ .dom_exception = .{ .err = error.NetworkError } });
    }
}

pub fn loadAndSettle(self: *FontFace, frame: *Frame) bool {
    const ok = self.evaluateLoad();
    self.settlePendingLoaded(ok, frame);
    return ok;
}

pub fn load(self: *FontFace, frame: *Frame) !js.Promise {
    if (!self.loadAndSettle(frame)) return error.NetworkError;
    return frame.js.local.?.resolvePromise(self);
}

fn getLoaded(self: *FontFace, frame: *Frame) !js.Promise {
    const local = frame.js.local.?;
    switch (self._status) {
        .loaded => return local.resolvePromise(self),
        .@"error" => return local.rejectPromise(.{ .dom_exception = .{ .err = error.NetworkError } }),
        .unloaded, .loading => {
            if (self._loaded_resolver) |g| {
                return g.local(local).promise();
            }
            const resolver = local.createPromiseResolver();
            self._loaded_resolver = try resolver.persist();
            return resolver.promise();
        },
    }
}

fn getFamily(self: *const FontFace) []const u8 {
    return self._family;
}
fn setFamily(self: *FontFace, v: []const u8) !void {
    self._family = try self._arena.dupe(u8, v);
}

fn getStatus(self: *const FontFace) []const u8 {
    return self._status.asStr();
}

fn getStyle(self: *const FontFace) []const u8 {
    return self._style;
}
fn setStyle(self: *FontFace, v: []const u8) !void {
    self._style = try self._arena.dupe(u8, v);
}

fn getWeight(self: *const FontFace) []const u8 {
    return self._weight;
}
fn setWeight(self: *FontFace, v: []const u8) !void {
    self._weight = try self._arena.dupe(u8, v);
}

fn getStretch(self: *const FontFace) []const u8 {
    return self._stretch;
}
fn setStretch(self: *FontFace, v: []const u8) !void {
    self._stretch = try self._arena.dupe(u8, v);
}

fn getUnicodeRange(self: *const FontFace) []const u8 {
    return self._unicode_range;
}
fn setUnicodeRange(self: *FontFace, v: []const u8) !void {
    self._unicode_range = try self._arena.dupe(u8, v);
}

fn getVariant(self: *const FontFace) []const u8 {
    return self._variant;
}
fn setVariant(self: *FontFace, v: []const u8) !void {
    self._variant = try self._arena.dupe(u8, v);
}

fn getFeatureSettings(self: *const FontFace) []const u8 {
    return self._feature_settings;
}
fn setFeatureSettings(self: *FontFace, v: []const u8) !void {
    self._feature_settings = try self._arena.dupe(u8, v);
}

fn getDisplay(self: *const FontFace) []const u8 {
    return self._display;
}
fn setDisplay(self: *FontFace, v: []const u8) !void {
    self._display = try self._arena.dupe(u8, v);
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FontFace);

    pub const Meta = struct {
        pub const name = "FontFace";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(FontFace.init, .{});
    pub const family = bridge.accessor(FontFace.getFamily, FontFace.setFamily, .{});
    pub const status = bridge.accessor(FontFace.getStatus, null, .{});
    pub const style = bridge.accessor(FontFace.getStyle, FontFace.setStyle, .{});
    pub const weight = bridge.accessor(FontFace.getWeight, FontFace.setWeight, .{});
    pub const stretch = bridge.accessor(FontFace.getStretch, FontFace.setStretch, .{});
    pub const unicodeRange = bridge.accessor(FontFace.getUnicodeRange, FontFace.setUnicodeRange, .{});
    pub const variant = bridge.accessor(FontFace.getVariant, FontFace.setVariant, .{});
    pub const featureSettings = bridge.accessor(FontFace.getFeatureSettings, FontFace.setFeatureSettings, .{});
    pub const display = bridge.accessor(FontFace.getDisplay, FontFace.setDisplay, .{});
    pub const loaded = bridge.accessor(FontFace.getLoaded, null, .{});
    pub const load = bridge.function(FontFace.load, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: FontFace" {
    try testing.htmlRunner("css/font_face.html", .{});
}

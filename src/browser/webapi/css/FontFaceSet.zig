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

const Tokenizer = @import("../../css/Tokenizer.zig");
const EventTarget = @import("../EventTarget.zig");
const GenericIterator = @import("../collections/iterator.zig").Entry;

const FontFace = @import("FontFace.zig");

const log = lp.log;
const Execution = js.Execution;
const ffi = lp.zenith.canvas_ffi; // zenith-hook: fonts

const FontFaceSet = @This();

pub const Proto = EventTarget;

pub fn registerTypes() []const type {
    return &.{
        FontFaceSet,
        ValueIterator,
        EntryIterator,
    };
}

_rc: lp.RC = .{},
_proto: *EventTarget,
_arena: *lp.Arena,
_size: u32 = 0,
_faces: std.ArrayList(?*FontFace) = .empty,
_iterators: u32 = 0,

pub fn init(frame: *Frame) !*FontFaceSet {
    const arena = try frame.getArena(.tiny, "FontFaceSet");
    errdefer arena.release();

    return frame._factory.eventTargetWithAllocator(arena.allocator(), FontFaceSet{
        ._proto = undefined,
        ._arena = arena,
    });
}

pub fn deinit(self: *FontFaceSet, group: *PageGroup) void {
    for (self._faces.items) |maybe_face| {
        if (maybe_face) |face| {
            face.releaseRef(group);
        }
    }
    group.event_listeners.removeTarget(self.asEventTarget());
    self._arena.release();
}

pub fn releaseRef(self: *FontFaceSet, group: *PageGroup) void {
    self._rc.release(self, group);
}

pub fn acquireRef(self: *FontFaceSet) void {
    self._rc.acquire();
}

pub fn asEventTarget(self: *FontFaceSet) *EventTarget {
    return self._proto;
}

pub fn getReady(self: *FontFaceSet, frame: *Frame) !js.Promise {
    return frame.js.local.?.resolvePromise(self);
}

fn getStatus(_: *const FontFaceSet) []const u8 {
    return "loaded";
}

fn getSize(self: *const FontFaceSet) u32 {
    return self._size;
}

pub fn check(self: *const FontFaceSet, font: []const u8, _: ?[]const u8) bool {
    var it = FamilyIterator.init(font);
    if (!it.has_size) return false;

    var saw_named = false;
    var any_available = false;
    var saw_unloaded_face = false;

    while (it.next()) |family| {
        saw_named = true;
        var matched_face = false;
        var face_loaded = false;
        for (self._faces.items) |maybe_face| {
            const face = maybe_face orelse continue;
            if (!std.ascii.eqlIgnoreCase(face._family, family)) continue;
            matched_face = true;
            if (face._status == .loaded) {
                face_loaded = true;
            } else {
                saw_unloaded_face = true;
            }
        }
        if (matched_face) {
            if (face_loaded) any_available = true;
        } else if (ffi.fontExists(family)) {
            any_available = true;
        }
    }

    if (!saw_named) {
        return it.saw_generic;
    }
    if (saw_unloaded_face and !any_available) {
        return false;
    }
    return any_available;
}

pub fn load(self: *FontFaceSet, font: []const u8, _: ?[]const u8, frame: *Frame) !js.Promise {
    var matched: std.ArrayList(*FontFace) = .empty;

    var it = FamilyIterator.init(font);
    while (it.next()) |family| {
        for (self._faces.items) |maybe_face| {
            const face = maybe_face orelse continue;
            if (!std.ascii.eqlIgnoreCase(face._family, family)) continue;
            if (!face.loadAndSettle(frame)) {
                return error.NetworkError;
            }
            if (std.mem.findScalar(*FontFace, matched.items, face) == null) {
                try matched.append(frame.call_arena, face);
            }
        }
    }
    return frame.js.local.?.resolvePromise(matched.items);
}

pub fn add(self: *FontFaceSet, face: *FontFace) !*FontFaceSet {
    if (self.indexOf(face) != null) {
        return self;
    }
    if (self._iterators == 0 and self._faces.items.len > self._size) {
        self.compact();
    }
    try self._faces.append(self._arena.allocator(), face);
    face.acquireRef();
    self._size += 1;
    return self;
}

fn has(self: *const FontFaceSet, face: *FontFace) bool {
    return self.indexOf(face) != null;
}

fn delete(self: *FontFaceSet, face: *FontFace, frame: *Frame) bool {
    const idx = self.indexOf(face) orelse return false;
    self._faces.items[idx] = null;
    self._size -= 1;
    face.releaseRef(frame.page.group);
    return true;
}

fn clear(self: *FontFaceSet, frame: *Frame) void {
    for (self._faces.items) |*slot| {
        if (slot.*) |face| {
            slot.* = null;
            face.releaseRef(frame.page.group);
        }
    }
    self._size = 0;
    if (self._iterators == 0) {
        self._faces.clearRetainingCapacity();
    }
}

fn indexOf(self: *const FontFaceSet, target: *FontFace) ?usize {
    for (self._faces.items, 0..) |maybe_face, i| {
        if (maybe_face == target) return i;
    }
    return null;
}

fn compact(self: *FontFaceSet) void {
    var len: usize = 0;
    for (self._faces.items) |maybe_face| {
        if (maybe_face != null) {
            self._faces.items[len] = maybe_face;
            len += 1;
        }
    }
    self._faces.shrinkRetainingCapacity(len);
}

fn values(self: *FontFaceSet, exec: *const Execution) !*ValueIterator {
    return ValueIterator.init(.{ .set = self }, exec);
}

fn entries(self: *FontFaceSet, exec: *const Execution) !*EntryIterator {
    return EntryIterator.init(.{ .set = self }, exec);
}

fn forEach(self: *FontFaceSet, cb_: js.Function, js_this_: ?js.Object, exec: *const Execution) !void {
    const cb = if (js_this_) |js_this| try cb_.withThis(js_this) else cb_;

    var it = Iterator{ .set = self };
    it.acquireRef();
    defer it.releaseRef(exec.page.group);

    while (it.next(exec)) |entry| {
        var caught: js.TryCatch.Caught = .{};
        cb.tryCall(void, .{ entry.@"0", entry.@"1", self }, &caught) catch {
            log.debug(.js, "forEach callback", .{ .caught = caught, .source = "FontFaceSet" });
        };
    }
}

pub const Iterator = struct {
    index: u32 = 0,
    done: bool = false,
    set: *FontFaceSet,

    pub const Entry = struct { *FontFace, *FontFace };

    pub fn next(self: *Iterator, _: *const Execution) ?Iterator.Entry {
        if (self.done) return null;
        const items = self.set._faces.items;
        while (self.index < items.len) {
            const idx = self.index;
            self.index = idx + 1;
            if (items[idx]) |face| {
                return .{ face, face };
            }
        }
        self.done = true;
        return null;
    }

    pub fn acquireRef(self: *Iterator) void {
        self.set.acquireRef();
        self.set._iterators += 1;
    }

    pub fn releaseRef(self: *Iterator, group: *PageGroup) void {
        self.set._iterators -= 1;
        self.set.releaseRef(group);
    }
};

pub const ValueIterator = GenericIterator(Iterator, "0");
pub const EntryIterator = GenericIterator(Iterator, null);

const FamilyIterator = struct {
    tokenizer: Tokenizer,
    done: bool = false,
    has_size: bool = false,
    saw_generic: bool = false,

    fn init(font: []const u8) FamilyIterator {
        var tokenizer: Tokenizer = .{ .input = font };
        const has_size = skipToFamilies(&tokenizer);
        return .{ .tokenizer = tokenizer, .has_size = has_size, .done = !has_size };
    }

    fn next(self: *FamilyIterator) ?[]const u8 {
        while (self.done == false) {
            if (self.entry()) |name| {
                return name;
            }
        }
        return null;
    }

    fn entry(self: *FamilyIterator) ?[]const u8 {
        const t = &self.tokenizer;
        var string: ?[]const u8 = null;
        var idents: usize = 0;
        var start: usize = 0;
        var end: usize = 0;
        var valid = true;
        while (true) {
            const pos = t.position;
            const token = t.next() orelse {
                self.done = true;
                break;
            };
            switch (token) {
                .white_space, .comment => {},
                .comma => break,
                .string => |value| {
                    valid = valid and string == null and idents == 0;
                    string = value;
                },
                .ident => {
                    valid = valid and string == null;
                    if (idents == 0) {
                        start = pos;
                    }
                    end = t.position;
                    idents += 1;
                },
                else => valid = false,
            }
        }

        if (valid == false) {
            return null;
        }
        if (string) |value| {
            return if (value.len == 0) null else value;
        }
        if (idents == 0) {
            return null;
        }
        const name = t.input[start..end];
        if (idents == 1 and isGenericFamily(name)) {
            self.saw_generic = true;
            return null;
        }
        return name;
    }
};

fn skipToFamilies(t: *Tokenizer) bool {
    while (nextSignificant(t)) |token| {
        const is_size = switch (token) {
            .dimension, .percentage => true,
            .ident => |name| isSizeKeyword(name),
            else => false,
        };
        if (is_size == false) {
            continue;
        }

        const after_size = t.position;
        if (nextSignificant(t)) |after| {
            if (after == .delim and after.delim == '/') {
                _ = nextSignificant(t);
                return true;
            }
        }
        t.position = after_size;
        return true;
    }
    return false;
}

fn nextSignificant(t: *Tokenizer) ?Tokenizer.Token {
    while (t.next()) |token| {
        switch (token) {
            .white_space, .comment => {},
            else => return token,
        }
    }
    return null;
}

fn isSizeKeyword(name: []const u8) bool {
    const keywords = [_][]const u8{ "xx-small", "x-small", "small", "medium", "large", "x-large", "xx-large", "xxx-large", "larger", "smaller" };
    for (keywords) |keyword| {
        if (std.ascii.eqlIgnoreCase(name, keyword)) {
            return true;
        }
    }
    return false;
}

fn isGenericFamily(name: []const u8) bool {
    const generics = [_][]const u8{ "serif", "sans-serif", "cursive", "fantasy", "monospace", "system-ui", "emoji", "math", "fangsong", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded" };
    for (generics) |generic| {
        if (std.ascii.eqlIgnoreCase(name, generic)) {
            return true;
        }
    }
    return false;
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(FontFaceSet);

    pub const Meta = struct {
        pub const name = "FontFaceSet";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const size = bridge.accessor(FontFaceSet.getSize, null, .{});
    pub const status = bridge.accessor(FontFaceSet.getStatus, null, .{});
    pub const ready = bridge.accessor(FontFaceSet.getReady, null, .{});
    pub const check = bridge.function(FontFaceSet.check, .{});
    pub const load = bridge.function(FontFaceSet.load, .{});
    pub const add = bridge.function(FontFaceSet.add, .{});
    pub const has = bridge.function(FontFaceSet.has, .{});
    pub const delete = bridge.function(FontFaceSet.delete, .{});
    pub const clear = bridge.function(FontFaceSet.clear, .{});
    pub const keys = bridge.function(FontFaceSet.values, .{});
    pub const values = bridge.function(FontFaceSet.values, .{});
    pub const entries = bridge.function(FontFaceSet.entries, .{});
    pub const forEach = bridge.function(FontFaceSet.forEach, .{});
    pub const symbol_iterator = bridge.iterator(FontFaceSet.values, .{});
};

const testing = @import("../../../testing.zig");
test "WebApi: FontFaceSet" {
    try testing.htmlRunner("css/font_face_set.html", .{});
}

test "FontFaceSet: font shorthand families" {
    const cases = [_]struct { font: []const u8, families: []const []const u8 }{
        .{ .font = "16px Roboto", .families = &.{"Roboto"} },
        .{ .font = "italic bold 16px/1.5 'Open Sans', serif", .families = &.{"Open Sans"} },
        .{ .font = "normal 400 100px \"A, B\", C", .families = &.{ "A, B", "C" } },
        .{ .font = "16px / 1.5 Foo", .families = &.{"Foo"} },
        .{ .font = "16px/ 1.5 Foo", .families = &.{"Foo"} },
        .{ .font = "16px/normal Open Sans , /* c */ Foo", .families = &.{ "Open Sans", "Foo" } },
        .{ .font = "16px Foo, 12, Bar", .families = &.{ "Foo", "Bar" } },
        .{ .font = "50% Foo", .families = &.{"Foo"} },
        .{ .font = "large \"serif\", sans-serif", .families = &.{"serif"} },
        .{ .font = "16px sans-serif", .families = &.{} },
        .{ .font = "bold Roboto", .families = &.{} },
        .{ .font = "", .families = &.{} },
    };
    for (cases) |case| {
        var it = FamilyIterator.init(case.font);
        for (case.families) |expected| {
            try testing.expectEqual(expected, it.next().?);
        }
        try testing.expectEqual(null, it.next());
    }
}

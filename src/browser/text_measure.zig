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

const ffi = lp.zenith.canvas_ffi; // zenith-hook: fonts

pub const FontSpec = ffi.FontSpec;
pub const CharExtent = ffi.CharExtent;
pub const FontBox = ffi.FontBox;

pub fn utf16Length(text: []const u8) u32 {
    var iterator = std.unicode.Utf8Iterator{ .bytes = text, .i = 0 };
    var result: u32 = 0;
    while (iterator.nextCodepoint()) |codepoint| {
        result += unitLength(codepoint);
    }
    return result;
}

fn unitLength(codepoint: u21) u32 {
    return if (codepoint >= 0x10000) 2 else 1;
}

pub fn width(text: []const u8, font_size: f64) f64 {
    return widthWithFont(text, font_size, .{});
}

pub fn widthWithFont(text: []const u8, font_size: f64, font: FontSpec) f64 {
    return ffi.measureWidth(text, font, font_size);
}

pub fn substringWidth(text: []const u8, charnum: u32, nchars: u32, font_size: f64) !f64 {
    return substringWidthWithFont(text, charnum, nchars, font_size, .{});
}

pub fn substringWidthWithFont(text: []const u8, charnum: u32, nchars: u32, font_size: f64, font: FontSpec) !f64 {
    return ffi.measureSubstring(text, charnum, nchars, font, font_size);
}

pub fn charExtentWithFont(text: []const u8, charnum: u32, font_size: f64, font: FontSpec) !CharExtent {
    return ffi.charExtent(text, charnum, font, font_size);
}

pub fn fontBox(font_size: f64, font: FontSpec) FontBox {
    return ffi.fontBox(font, font_size);
}

pub const LINE_HEIGHT = 1.2;
pub const ASCENT = 0.8;
pub const DESCENT = 0.2;

pub const WhiteSpace = struct {
    wrap: bool = true,
    collapse: bool = true,
    newlines: bool = false,
};

pub const Lines = struct {
    width: f64 = 0,
    count: u32 = 0,
    line_height_px: f64 = 0,

    pub fn height(self: Lines, font_size: f64) f64 {
        if (self.count == 0 or !(font_size > 0)) return 0;
        const lh = if (self.line_height_px > 0) self.line_height_px else font_size * LINE_HEIGHT;
        return @as(f64, @floatFromInt(self.count)) * lh;
    }
};

pub fn layout(text: []const u8, font_size: f64, line_width: f64, white_space: WhiteSpace) Lines {
    return layoutWithFont(text, font_size, line_width, white_space, .{});
}

pub fn layoutWithFont(text: []const u8, font_size: f64, line_width: f64, white_space: WhiteSpace, font: FontSpec) Lines {
    var wrap: LineWrap = .{ .line_width = line_width, .font_size = font_size, .white_space = white_space, .font = font };
    wrap.add(text);
    return wrap.lines();
}

pub const LineWrap = struct {
    line_width: f64,
    font_size: f64,
    white_space: WhiteSpace = .{},
    font: FontSpec = .{},
    done: Lines = .{},
    x: f64 = 0,
    space: f64 = 0,
    open: bool = false,
    has_word: bool = false,
    in_word: bool = false,

    pub fn add(self: *LineWrap, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] == '\n' and self.white_space.newlines) {
                self.endLine();
                i += 1;
                continue;
            }
            const is_space = std.ascii.isWhitespace(text[i]);
            var end = i + 1;
            while (end < text.len and std.ascii.isWhitespace(text[end]) == is_space and text[end] != '\n') {
                end += 1;
            }
            if (is_space) {
                self.addSpace(text[i..end]);
            } else {
                self.addWord(text[i..end]);
            }
            i = end;
        }
    }

    pub fn lines(self: LineWrap) Lines {
        var copy = self;
        if (copy.open) {
            copy.endLine();
        }
        if (copy.done.count > 0 and copy.font_size > 0) {
            copy.done.line_height_px = fontBox(copy.font_size, copy.font).line_height;
        }
        return copy.done;
    }

    pub fn height(self: LineWrap) f64 {
        return self.lines().height(self.font_size);
    }

    pub fn wrappedHeight(self: LineWrap) f64 {
        return @ceil(self.height());
    }

    fn addSpace(self: *LineWrap, run: []const u8) void {
        self.in_word = false;
        if (self.white_space.collapse == false) {
            self.space += widthWithFont(run, self.font_size, self.font);
            self.open = true;
        } else if (self.has_word) {
            self.space = widthWithFont(" ", self.font_size, self.font);
        }
    }

    fn addWord(self: *LineWrap, word: []const u8) void {
        const w = widthWithFont(word, self.font_size, self.font);
        if (self.in_word) {
            self.x += w;
        } else if (self.white_space.wrap and self.has_word and self.x + self.space + w > self.line_width) {
            self.space = 0;
            self.endLine();
            self.x = w;
        } else {
            self.x += self.space + w;
        }
        self.space = 0;
        self.open = true;
        self.has_word = true;
        self.in_word = true;
    }

    fn endLine(self: *LineWrap) void {
        if (self.white_space.collapse == false) {
            self.x += self.space;
        }
        self.done.count += 1;
        self.done.width = @max(self.done.width, self.x);
        self.x = 0;
        self.space = 0;
        self.open = false;
        self.has_word = false;
        self.in_word = false;
    }
};

test "text_measure: utf-16 units, shared font metrics, and surrogate pairs" {
    try std.testing.expectEqual(@as(u32, 3), utf16Length("Aé界"));
    try std.testing.expectEqual(@as(u32, 2), utf16Length("🌍"));
    try std.testing.expect(width("A\u{0301}界", 10) > 0);
    const w_emoji_0 = try substringWidth("🌍", 0, 1, 10);
    const w_emoji_1 = try substringWidth("🌍", 1, 1, 10);
    try std.testing.expect(w_emoji_0 > 0);
    try std.testing.expectApproxEqAbs(w_emoji_0, w_emoji_1, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0), try substringWidth("A界", 1, 0, 10), 0.0001);
    try std.testing.expectError(error.IndexSizeError, substringWidth("A", 2, 1, 10));
    try std.testing.expectError(error.IndexSizeError, substringWidth("A", 1, 0, 10));
    try std.testing.expectError(error.IndexSizeError, substringWidth("", 0, 0, 10));
}

test "LineWrap: collapses whitespace and breaks between words" {
    var wrap: LineWrap = .{ .line_width = 60, .font_size = 10 };
    try std.testing.expectEqual(0, wrap.height());

    wrap.add("  aaaa \n\t  aaaa   aaaa ");
    try std.testing.expectEqual(2, wrap.lines().count);

    wrap.add("aaaa");
    try std.testing.expectEqual(2, wrap.lines().count);
    wrap.add("aaaa");
    try std.testing.expectEqual(2, wrap.lines().count);
    try std.testing.expect(wrap.height() > 20);
    wrap.add(" aaaa");
    try std.testing.expectEqual(3, wrap.lines().count);

    var narrow: LineWrap = .{ .line_width = 10, .font_size = 10 };
    narrow.add("aaaa aaaa");
    try std.testing.expectEqual(2, narrow.lines().count);
}

test "layout: white-space modes" {
    const normal: WhiteSpace = .{};
    const nowrap: WhiteSpace = .{ .wrap = false };
    const pre: WhiteSpace = .{ .collapse = false, .newlines = true, .wrap = false };
    const pre_line: WhiteSpace = .{ .newlines = true };

    var lines = layout("  ab \n\t cd  ", 10, 100, normal);
    try std.testing.expectEqual(1, lines.count);
    try std.testing.expectApproxEqAbs(width("ab cd", 10), lines.width, 0.01);

    try std.testing.expectEqual(Lines{}, layout("   ", 10, 100, normal));
    lines = layout("   ", 10, 100, pre);
    try std.testing.expectEqual(1, lines.count);
    try std.testing.expect(lines.width > 0);

    lines = layout("\u{a0}", 10, 100, normal);
    try std.testing.expectEqual(1, lines.count);
    try std.testing.expect(lines.width > 0);

    lines = layout("abc", 10, 2, normal);
    try std.testing.expectEqual(1, lines.count);
    try std.testing.expectApproxEqAbs(width("abc", 10), lines.width, 0.01);

    lines = layout("abc de", 10, 2, normal);
    try std.testing.expectEqual(2, lines.count);
    try std.testing.expectApproxEqAbs(width("abc", 10), lines.width, 0.01);
    try std.testing.expect(lines.height(10) > 20);
    try std.testing.expectEqual(1, layout("abc de", 10, 2, nowrap).count);

    try std.testing.expectEqual(3, layout("ab\n\ncd\n", 10, 100, pre).count);
    try std.testing.expectEqual(2, layout("ab  \n  cd", 10, 100, pre_line).count);
    try std.testing.expectApproxEqAbs(@max(width("ab", 10), width("cd", 10)), layout("ab  \n  cd", 10, 100, pre_line).width, 0.01);

    try std.testing.expectEqual(0, layout("abc", 0, 100, normal).height(0));
}

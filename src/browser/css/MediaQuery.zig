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

//! Media-query evaluator for inline `<style>` @media rules and
//! `window.matchMedia()`. Deliberately narrow scope: external
//! `<link rel="stylesheet">` fetch is not implemented and not in scope here.
//!
//! Spec subset (Media Queries Level 4 §3) sufficient for the responsive
//! patterns observed in agentic-AI / scraping targets:
//!   - Media types: `all`, `screen`, `print`, `speech`, `tv`
//!   - Features: `width` / `min-width` / `max-width`,
//!               `height` / `min-height` / `max-height`,
//!               `device-width` / `min-device-width` / `max-device-width`,
//!               `device-height` / `min-device-height` / `max-device-height`,
//!               `orientation` (portrait | landscape).
//!   - User preferences (Media Queries Level 5 §12), at the values of a
//!     browser with none set: `prefers-color-scheme` (light),
//!     `prefers-reduced-motion` and `prefers-contrast` (no-preference).
//!   - Range form for `width` / `height` / `device-*`: `(width >= 600px)`,
//!     `(600px < width)`, `(400px <= width < 800px)`.
//!   - Length values: `px` and the other absolute units, `em` / `rem`
//!     (1em = 16px), `vw` / `vh`, and bare `0`.
//!   - Operators: `,` (OR), `and`, `not`, `only`.
//!
//! Per spec, any unrecognized media type, unsupported feature, or malformed
//! value evaluates the containing query to `false`. The remaining
//! comma-separated branches are still evaluated independently.
//!
//! See lightpanda-io/browser#2363 sibling and the surrounding discussion
//! around C10 (inline-only narrow scope, no external CSS fetch).

const std = @import("std");

const Viewport = @import("../Viewport.zig");
const units = @import("units.zig");

const range = @import("range.zig");
const Tokenizer = @import("Tokenizer.zig");

/// Returns true if `query` matches the given viewport. Comma-separated
/// queries are evaluated independently and combined with OR.
pub fn matches(query: []const u8, viewport: Viewport) bool {
    if (hasUnterminatedComment(query)) {
        // Reject any input with an unbalanced `/* ...` before parsing. Every
        // downstream scanner is comment-aware but only on the assumption that
        // each comment is closed; an unterminated one would otherwise silently
        // swallow the rest of the input and could flip a partially-parsed query
        // to `true`.
        return false;
    }

    if (trimWsAndComments(query).len == 0) {
        // An empty media query list matches everything
        return true;
    }

    var it = ListIterator.init(query);
    while (it.next()) |piece| {
        if (matchesSingle(piece, viewport)) {
            return true;
        }
    }
    return false;
}

/// The queries of a comma-separated media query list
pub const ListIterator = struct {
    rest: []const u8,

    pub fn init(list: []const u8) ListIterator {
        return .{ .rest = list };
    }

    pub fn next(self: *ListIterator) ?[]const u8 {
        while (self.rest.len > 0) {
            const cut = nextTopLevelComma(self.rest);
            const piece = trimWsAndComments(self.rest[0..cut]);
            self.rest = if (cut == self.rest.len) "" else self.rest[cut + 1 ..];
            if (piece.len > 0) {
                return piece;
            }
        }
        return null;
    }
};

/// Returns true if `s` contains an opening `/*` without a matching `*/`.
/// Called once at the top of `matches`; lets every other scanner trust that
/// comments are balanced.
fn hasUnterminatedComment(s: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < s.len) {
        if (s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return true;
            i = close + 2;
            continue;
        }
        i += 1;
    }
    return false;
}

/// Advance `i` past any whitespace and `/* ... */` comments. Assumes
/// comments are balanced (see `hasUnterminatedComment`); an unterminated
/// comment encountered defensively returns `s.len` so the caller breaks out.
fn skipWsAndComments(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        if (std.ascii.isWhitespace(s[i])) {
            i += 1;
        } else if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
        } else break;
    }
    return i;
}

/// Strip leading and trailing whitespace and `/* ... */` comments from `s`.
/// Interior trivia is preserved; token-by-token scanners skip it as they go.
fn trimWsAndComments(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end) {
        if (std.ascii.isWhitespace(s[start])) {
            start += 1;
        } else if (start + 1 < end and s[start] == '/' and s[start + 1] == '*') {
            const close = std.mem.findPos(u8, s, start + 2, "*/") orelse return s[start..end];
            start = close + 2;
        } else break;
    }
    while (end > start) {
        if (std.ascii.isWhitespace(s[end - 1])) {
            end -= 1;
        } else if (end >= start + 2 and s[end - 1] == '/' and s[end - 2] == '*') {
            const open_rel = std.mem.findLast(u8, s[start .. end - 2], "/*") orelse return s[start..end];
            end = start + open_rel;
        } else break;
    }
    return s[start..end];
}

/// First occurrence of `needle` in `s` that is not inside a `/* ... */`
/// comment. Comments are assumed balanced (see `hasUnterminatedComment`).
fn indexOfScalarSkippingComments(s: []const u8, needle: u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == needle) return i;
        i += 1;
    }
    return null;
}

fn nextTopLevelComma(s: []const u8) usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return s.len;
            i = close + 2;
            continue;
        }
        switch (s[i]) {
            '(' => depth += 1,
            ')' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) return i,
            else => {},
        }
        i += 1;
    }
    return s.len;
}

const MediaType = enum { all, screen, print, speech, tv };

fn parseMediaType(word: []const u8) ?MediaType {
    if (std.mem.eql(u8, word, "all")) return .all;
    if (std.mem.eql(u8, word, "screen")) return .screen;
    if (std.mem.eql(u8, word, "print")) return .print;
    if (std.mem.eql(u8, word, "speech")) return .speech;
    if (std.mem.eql(u8, word, "tv")) return .tv;
    return null;
}

fn matchesSingle(query: []const u8, viewport: Viewport) bool {
    var negate = false;
    var type_set: ?MediaType = null;
    var features_match = true;
    var saw_token = false;

    var i: usize = 0;
    while (i < query.len) {
        i = skipWsAndComments(query, i);
        if (i >= query.len) break;

        if (query[i] == '(') {
            const end = findClosingParen(query, i) orelse return false;
            const inner = query[i + 1 .. end];
            if (!evalFeature(inner, viewport)) features_match = false;
            saw_token = true;
            i = end + 1;
            continue;
        }

        const start = i;
        while (i < query.len and isIdentChar(query[i])) {
            i += 1;
        }

        const len = i - start;
        if (len < 2 or len > 16) {
            return false;
        }

        var word_buf: [16]u8 = undefined;
        const word = std.ascii.lowerString(&word_buf, query[start..i]);

        saw_token = true;
        if (std.mem.eql(u8, word, "not")) {
            negate = true;
        } else if (std.mem.eql(u8, word, "only")) {
            // 'only' is a hint to legacy parsers — treat as a no-op qualifier.
        } else if (std.mem.eql(u8, word, "and")) {
            // separator between media-type and feature, or between features.
        } else if (parseMediaType(word)) |t| {
            type_set = t;
        } else {
            // Unknown ident in media-type position: per spec the whole query
            // is treated as a non-matching type.
            return false;
        }
    }

    if (!saw_token) {
        return false;
    }

    const type_matches = if (type_set) |t|
        switch (t) {
            .all, .screen => true,
            .print, .speech, .tv => false,
        }
    else
        true;

    const result = type_matches and features_match;
    return if (negate) !result else result;
}

fn findClosingParen(s: []const u8, open: usize) ?usize {
    std.debug.assert(s[open] == '(');
    var depth: usize = 1;
    var i = open + 1;
    while (i < s.len) {
        if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '*') {
            const close = std.mem.findPos(u8, s, i + 2, "*/") orelse return null;
            i = close + 2;
            continue;
        }
        if (s[i] == '(') {
            depth += 1;
        } else if (s[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
        i += 1;
    }
    return null;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

fn evalFeature(text: []const u8, viewport: Viewport) bool {
    const trimmed = trimWsAndComments(text);
    if (trimmed.len == 0) return false;

    if (indexOfScalarSkippingComments(trimmed, ':')) |colon| {
        const name = trimWsAndComments(trimmed[0..colon]);
        const value = trimWsAndComments(trimmed[colon + 1 ..]);
        return evalNameValue(name, value, viewport);
    }

    for (trimmed) |c| {
        if (!isIdentChar(c)) {
            return evalRange(trimmed, viewport);
        }
    }
    return evalBoolean(trimmed, viewport);
}

fn evalRange(text: []const u8, viewport: Viewport) bool { // zenith-hook: fingerprint
    var tokenizer: Tokenizer = .{ .input = text };
    const first = range.nextSignificant(&tokenizer) orelse return false;
    if (first == .ident) {
        const rf = rangeFeature(first.ident, viewport) orelse return false;
        const op = range.operator(&tokenizer) orelse return false;
        const rhs = parseRangeValue(&tokenizer, rf.kind, viewport) orelse return false;
        if (range.nextSignificant(&tokenizer) != null) return false;
        return compareRange(op, rf.value, rhs, rf.kind);
    }
    return evalValueFirstRange(text, viewport);
}

fn evalValueFirstRange(text: []const u8, viewport: Viewport) bool {
    var scan: Tokenizer = .{ .input = text };
    var left_val_end: usize = 0;
    var left_op: range.Op = undefined;
    while (true) {
        const before = scan;
        const tok = range.nextSignificant(&scan) orelse return false;
        if (tok == .delim and (tok.delim == '<' or tok.delim == '>' or tok.delim == '=')) {
            scan = before;
            left_val_end = before.position;
            left_op = range.operator(&scan) orelse return false;
            break;
        }
    }
    const name_tok = range.nextSignificant(&scan) orelse return false;
    if (name_tok != .ident) return false;
    const rf = rangeFeature(name_tok.ident, viewport) orelse return false;

    var lhs_tok: Tokenizer = .{ .input = text[0..left_val_end] };
    const left_val = parseRangeValue(&lhs_tok, rf.kind, viewport) orelse return false;
    if (range.nextSignificant(&lhs_tok) != null) return false;

    const left = compareRange(left_op.flip(), rf.value, left_val, rf.kind);
    var probe = scan;
    if (range.nextSignificant(&probe) == null) {
        return left;
    }

    const right_op = range.operator(&scan) orelse return false;
    if (left_op.chains(right_op) == false) return false;
    const right_val = parseRangeValue(&scan, rf.kind, viewport) orelse return false;
    if (range.nextSignificant(&scan) != null) return false;
    return left and compareRange(right_op, rf.value, right_val, rf.kind);
}

const RangeKind = enum { length, integer, resolution, ratio };

const RangeFeature = struct {
    kind: RangeKind,
    value: f64,
};

fn rangeFeature(name: []const u8, viewport: Viewport) ?RangeFeature {
    return switch (features.get(name) orelse return null) {
        .width => .{ .kind = .length, .value = @floatFromInt(viewport.width) },
        .height => .{ .kind = .length, .value = @floatFromInt(viewport.height) },
        .device_width => .{ .kind = .length, .value = @floatFromInt(viewport.screen_width orelse viewport.width) },
        .device_height => .{ .kind = .length, .value = @floatFromInt(viewport.screen_height orelse viewport.height) },
        .color => .{ .kind = .integer, .value = 8.0 },
        .monochrome => .{ .kind = .integer, .value = 0.0 },
        .resolution => .{ .kind = .resolution, .value = @as(f64, viewport.scale) },
        .aspect_ratio => {
            if (viewport.height == 0) return null;
            return .{ .kind = .ratio, .value = @as(f64, @floatFromInt(viewport.width)) / @as(f64, @floatFromInt(viewport.height)) };
        },
        .device_aspect_ratio => {
            const sw = viewport.screen_width orelse viewport.width;
            const sh = viewport.screen_height orelse viewport.height;
            if (sh == 0) return null;
            return .{ .kind = .ratio, .value = @as(f64, @floatFromInt(sw)) / @as(f64, @floatFromInt(sh)) };
        },
        else => null,
    };
}

fn parseRangeValue(tokenizer: *Tokenizer, kind: RangeKind, viewport: Viewport) ?f64 {
    return switch (kind) {
        .length => lengthPx(range.nextSignificant(tokenizer) orelse return null, viewport),
        .integer => nonNegIntToken(range.nextSignificant(tokenizer) orelse return null),
        .resolution => resolutionDppxToken(range.nextSignificant(tokenizer) orelse return null),
        .ratio => parseRatioFromTokenizer(tokenizer),
    };
}

fn compareRange(op: range.Op, actual: f64, target: f64, kind: RangeKind) bool {
    const eps: f64 = switch (kind) {
        .resolution => 1e-4,
        .ratio => 1e-9,
        .length, .integer => 0.0,
    };
    if (eps == 0.0) return op.compare(actual, target);
    return switch (op) {
        .eq => @abs(actual - target) <= eps,
        .le => actual <= target + eps,
        .ge => actual + eps >= target,
        .lt => actual < target - eps,
        .gt => actual > target + eps,
    };
}

const Feature = enum {
    width,
    min_width,
    max_width,
    device_width,
    min_device_width,
    max_device_width,
    height,
    min_height,
    max_height,
    device_height,
    min_device_height,
    max_device_height,
    orientation,
    aspect_ratio,
    min_aspect_ratio,
    max_aspect_ratio,
    device_aspect_ratio,
    min_device_aspect_ratio,
    max_device_aspect_ratio,
    resolution,
    min_resolution,
    max_resolution,
    color,
    min_color,
    max_color,
    monochrome,
    min_monochrome,
    max_monochrome,
    color_gamut,
    display_mode,
    dynamic_range,
    forced_colors,
    inverted_colors,
    hover,
    any_hover,
    pointer,
    any_pointer,
    scripting,
    update,
    overflow_block,
    overflow_inline,
    prefers_color_scheme,
    prefers_reduced_motion,
    prefers_contrast,
    prefers_reduced_transparency,
};

// zenith-hook: fingerprint
const features = std.StaticStringMapWithEql(Feature, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
    .{ "width", .width },
    .{ "min-width", .min_width },
    .{ "max-width", .max_width },
    .{ "device-width", .device_width },
    .{ "min-device-width", .min_device_width },
    .{ "max-device-width", .max_device_width },
    .{ "height", .height },
    .{ "min-height", .min_height },
    .{ "max-height", .max_height },
    .{ "device-height", .device_height },
    .{ "min-device-height", .min_device_height },
    .{ "max-device-height", .max_device_height },
    .{ "orientation", .orientation },
    .{ "aspect-ratio", .aspect_ratio },
    .{ "min-aspect-ratio", .min_aspect_ratio },
    .{ "max-aspect-ratio", .max_aspect_ratio },
    .{ "device-aspect-ratio", .device_aspect_ratio },
    .{ "min-device-aspect-ratio", .min_device_aspect_ratio },
    .{ "max-device-aspect-ratio", .max_device_aspect_ratio },
    .{ "resolution", .resolution },
    .{ "min-resolution", .min_resolution },
    .{ "max-resolution", .max_resolution },
    .{ "color", .color },
    .{ "min-color", .min_color },
    .{ "max-color", .max_color },
    .{ "monochrome", .monochrome },
    .{ "min-monochrome", .min_monochrome },
    .{ "max-monochrome", .max_monochrome },
    .{ "color-gamut", .color_gamut },
    .{ "display-mode", .display_mode },
    .{ "dynamic-range", .dynamic_range },
    .{ "forced-colors", .forced_colors },
    .{ "inverted-colors", .inverted_colors },
    .{ "hover", .hover },
    .{ "any-hover", .any_hover },
    .{ "pointer", .pointer },
    .{ "any-pointer", .any_pointer },
    .{ "scripting", .scripting },
    .{ "update", .update },
    .{ "overflow-block", .overflow_block },
    .{ "overflow-inline", .overflow_inline },
    .{ "prefers-color-scheme", .prefers_color_scheme },
    .{ "prefers-reduced-motion", .prefers_reduced_motion },
    .{ "prefers-contrast", .prefers_contrast },
    .{ "prefers-reduced-transparency", .prefers_reduced_transparency },
});

// User preferences report the values of a browser whose user has set none,
// as Chrome does by default.
fn evalNameValue(name: []const u8, value: []const u8, viewport: Viewport) bool {
    const width: f64 = @floatFromInt(viewport.width);
    const height: f64 = @floatFromInt(viewport.height);
    const dev_width: f64 = @floatFromInt(viewport.screen_width orelse viewport.width);
    const dev_height: f64 = @floatFromInt(viewport.screen_height orelse viewport.height);
    const res_dppx: f64 = @floatCast(viewport.scale);
    return switch (features.get(name) orelse return false) {
        .width => width == (parseLengthPx(value, viewport) orelse return false),
        .min_width => width >= (parseLengthPx(value, viewport) orelse return false),
        .max_width => width <= (parseLengthPx(value, viewport) orelse return false),
        .device_width => dev_width == (parseLengthPx(value, viewport) orelse return false),
        .min_device_width => dev_width >= (parseLengthPx(value, viewport) orelse return false),
        .max_device_width => dev_width <= (parseLengthPx(value, viewport) orelse return false),
        .height => height == (parseLengthPx(value, viewport) orelse return false),
        .min_height => height >= (parseLengthPx(value, viewport) orelse return false),
        .max_height => height <= (parseLengthPx(value, viewport) orelse return false),
        .device_height => dev_height == (parseLengthPx(value, viewport) orelse return false),
        .min_device_height => dev_height >= (parseLengthPx(value, viewport) orelse return false),
        .max_device_height => dev_height <= (parseLengthPx(value, viewport) orelse return false),
        .orientation => {
            if (std.ascii.eqlIgnoreCase(value, "landscape")) return viewport.width >= viewport.height;
            if (std.ascii.eqlIgnoreCase(value, "portrait")) return viewport.height > viewport.width;
            return false;
        },
        .aspect_ratio => {
            if (viewport.height == 0) return false;
            const target = parseRatio(value) orelse return false;
            return compareRange(.eq, width / height, target, .ratio);
        },
        .min_aspect_ratio => {
            if (viewport.height == 0) return false;
            const target = parseRatio(value) orelse return false;
            return compareRange(.ge, width / height, target, .ratio);
        },
        .max_aspect_ratio => {
            if (viewport.height == 0) return false;
            const target = parseRatio(value) orelse return false;
            return compareRange(.le, width / height, target, .ratio);
        },
        .device_aspect_ratio => {
            if (dev_height == 0) return false;
            const target = parseRatio(value) orelse return false;
            return compareRange(.eq, dev_width / dev_height, target, .ratio);
        },
        .min_device_aspect_ratio => {
            if (dev_height == 0) return false;
            const target = parseRatio(value) orelse return false;
            return compareRange(.ge, dev_width / dev_height, target, .ratio);
        },
        .max_device_aspect_ratio => {
            if (dev_height == 0) return false;
            const target = parseRatio(value) orelse return false;
            return compareRange(.le, dev_width / dev_height, target, .ratio);
        },
        .resolution => compareRange(.eq, res_dppx, parseResolutionDppx(value) orelse return false, .resolution),
        .min_resolution => compareRange(.ge, res_dppx, parseResolutionDppx(value) orelse return false, .resolution),
        .max_resolution => compareRange(.le, res_dppx, parseResolutionDppx(value) orelse return false, .resolution),
        .color => 8.0 == (parseNonNegInt(value) orelse return false),
        .min_color => 8.0 >= (parseNonNegInt(value) orelse return false),
        .max_color => 8.0 <= (parseNonNegInt(value) orelse return false),
        .monochrome => 0.0 == (parseNonNegInt(value) orelse return false),
        .min_monochrome => 0.0 >= (parseNonNegInt(value) orelse return false),
        .max_monochrome => 0.0 <= (parseNonNegInt(value) orelse return false),
        .color_gamut => {
            if (std.ascii.eqlIgnoreCase(value, "srgb")) return true;
            if (std.ascii.eqlIgnoreCase(value, "p3")) return viewport.color_gamut_p3;
            return false;
        },
        .display_mode => std.ascii.eqlIgnoreCase(value, "browser"),
        .dynamic_range => std.ascii.eqlIgnoreCase(value, "standard"),
        .forced_colors => std.ascii.eqlIgnoreCase(value, "none"),
        .inverted_colors => std.ascii.eqlIgnoreCase(value, "none"),
        .hover, .any_hover => std.ascii.eqlIgnoreCase(value, if (viewport.mobile) "none" else "hover"),
        .pointer, .any_pointer => std.ascii.eqlIgnoreCase(value, if (viewport.mobile) "coarse" else "fine"),
        .scripting => std.ascii.eqlIgnoreCase(value, "enabled"),
        .update => std.ascii.eqlIgnoreCase(value, "fast"),
        .overflow_block => std.ascii.eqlIgnoreCase(value, "scroll"),
        .overflow_inline => std.ascii.eqlIgnoreCase(value, "none"),
        .prefers_color_scheme => std.ascii.eqlIgnoreCase(value, "light"),
        .prefers_reduced_motion, .prefers_contrast, .prefers_reduced_transparency => std.ascii.eqlIgnoreCase(value, "no-preference"),
    };
}

fn evalBoolean(name: []const u8, viewport: Viewport) bool {
    return switch (features.get(name) orelse return false) {
        .width => viewport.width > 0,
        .height => viewport.height > 0,
        .device_width => (viewport.screen_width orelse viewport.width) > 0,
        .device_height => (viewport.screen_height orelse viewport.height) > 0,
        .aspect_ratio => viewport.width > 0 and viewport.height > 0,
        .device_aspect_ratio => (viewport.screen_width orelse viewport.width) > 0 and (viewport.screen_height orelse viewport.height) > 0,
        .resolution => viewport.scale > 0,
        .hover, .any_hover => !viewport.mobile,
        .pointer, .any_pointer, .color, .color_gamut, .display_mode, .dynamic_range, .scripting, .update, .overflow_block, .orientation, .prefers_color_scheme => true,
        // Zero / `none` / `no-preference` evaluate to false in boolean context.
        .monochrome, .forced_colors, .inverted_colors, .overflow_inline, .prefers_reduced_motion, .prefers_contrast, .prefers_reduced_transparency => false,
        // A range prefix needs a value.
        .min_width, .max_width, .min_device_width, .max_device_width, .min_height, .max_height, .min_device_height, .max_device_height, .min_aspect_ratio, .max_aspect_ratio, .min_device_aspect_ratio, .max_device_aspect_ratio, .min_resolution, .max_resolution, .min_color, .max_color, .min_monochrome, .max_monochrome => false,
    };
}

fn parseNonNegInt(value: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    var tokenizer: Tokenizer = .{ .input = trimmed };
    const n = nonNegIntToken(range.nextSignificant(&tokenizer) orelse return null) orelse return null;
    if (range.nextSignificant(&tokenizer) != null) return null;
    return n;
}

fn nonNegIntToken(token: Tokenizer.Token) ?f64 {
    return switch (token) {
        .number => |n| {
            const iv = n.int_value orelse return null;
            if (iv < 0) return null;
            return @floatFromInt(iv);
        },
        else => null,
    };
}

fn parseResolutionDppx(value: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    var tokenizer: Tokenizer = .{ .input = trimmed };
    const r = resolutionDppxToken(range.nextSignificant(&tokenizer) orelse return null) orelse return null;
    if (range.nextSignificant(&tokenizer) != null) return null;
    return r;
}

fn resolutionDppxToken(token: Tokenizer.Token) ?f64 {
    return switch (token) {
        .dimension => |d| {
            if (d.value <= 0) return null;
            const v: f64 = d.value;
            if (std.ascii.eqlIgnoreCase(d.unit, "dppx") or std.ascii.eqlIgnoreCase(d.unit, "x")) return v;
            if (std.ascii.eqlIgnoreCase(d.unit, "dpi")) return v / 96.0;
            if (std.ascii.eqlIgnoreCase(d.unit, "dpcm")) return v * 2.54 / 96.0;
            return null;
        },
        else => null,
    };
}

fn parseRatio(value: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    var tokenizer: Tokenizer = .{ .input = trimmed };
    const r = parseRatioFromTokenizer(&tokenizer) orelse return null;
    if (range.nextSignificant(&tokenizer) != null) return null;
    return r;
}

fn parseRatioFromTokenizer(tokenizer: *Tokenizer) ?f64 {
    const first = range.nextSignificant(tokenizer) orelse return null;
    const num: f64 = switch (first) {
        .number => |n| if (n.value > 0) @as(f64, n.value) else return null,
        else => return null,
    };
    var probe = tokenizer.*;
    if (range.nextSignificant(&probe)) |sep| {
        if (sep == .delim and sep.delim == '/') {
            tokenizer.* = probe;
            const second = range.nextSignificant(tokenizer) orelse return null;
            const den: f64 = switch (second) {
                .number => |n| if (n.value > 0) @as(f64, n.value) else return null,
                else => return null,
            };
            return num / den;
        }
    }
    return num;
}

/// Parse a `<length>`: a single dimension or zero number token. Negative lengths are rejected per
/// the Media Queries spec (`<length>` in media features may not be negative).
/// Returns null on any other form.
fn parseLengthPx(value: []const u8, viewport: Viewport) ?f64 {
    const trimmed = std.mem.trim(u8, value, &std.ascii.whitespace);
    var tokenizer: Tokenizer = .{ .input = trimmed };
    const px = lengthPx(tokenizer.next() orelse return null, viewport) orelse return null;
    if (tokenizer.next() != null) return null;
    return px;
}

// Viewport units resolve against the viewport (Media Queries 4 §1.3),
// font-relative ones against the initial font size.
fn lengthPx(token: Tokenizer.Token, viewport: Viewport) ?f64 {
    return switch (token) {
        .number => |n| if (n.value == 0) 0 else null,
        .dimension => |d| {
            if (d.value < 0) return null;
            const v: f64 = d.value;
            const unit = units.lookup(d.unit) orelse return null;
            return switch (unit) {
                .em, .rem => v * 16,
                .vw => v * @as(f64, @floatFromInt(viewport.width)) / 100,
                .vh => v * @as(f64, @floatFromInt(viewport.height)) / 100,
                else => v * (units.absoluteLengthFactor(unit) orelse return null),
            };
        },
        else => null,
    };
}

const testing = std.testing;

test "MediaQuery: empty query list is true" {
    try testing.expect(matches("", Viewport.default));
    try testing.expect(matches("   ", Viewport.default));
    try testing.expect(matches("/* c */", Viewport.default));
    try testing.expect(!matches(",", Viewport.default));
    try testing.expect(!matches(" , ", Viewport.default));
}

test "MediaQuery: ListIterator" {
    var it = ListIterator.init(" screen , (min-width: calc(1px, 2px)) /* c */,, print ");
    try testing.expectEqualStrings("screen", it.next().?);
    try testing.expectEqualStrings("(min-width: calc(1px, 2px))", it.next().?);
    try testing.expectEqualStrings("print", it.next().?);
    try testing.expect(it.next() == null);
}

test "MediaQuery: bare media types" {
    const v = Viewport.default;
    try testing.expect(matches("all", v));
    try testing.expect(matches("screen", v));
    try testing.expect(matches("ALL", v));
    try testing.expect(matches("Screen", v));
    try testing.expect(!matches("print", v));
    try testing.expect(!matches("speech", v));
    try testing.expect(!matches("tv", v));
}

test "MediaQuery: unknown ident is false" {
    try testing.expect(!matches("foo", Viewport.default));
    try testing.expect(!matches("braille", Viewport.default));
}

test "MediaQuery: min-width on 1920x1080 viewport" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 1px)", v));
    try testing.expect(matches("(min-width: 600px)", v));
    try testing.expect(matches("(min-width: 1920px)", v));
    try testing.expect(!matches("(min-width: 1921px)", v));
    try testing.expect(!matches("(min-width: 3000px)", v));
}

test "MediaQuery: max-width" {
    const v = Viewport.default;
    try testing.expect(matches("(max-width: 1920px)", v));
    try testing.expect(matches("(max-width: 2000px)", v));
    try testing.expect(!matches("(max-width: 1919px)", v));
    try testing.expect(!matches("(max-width: 0)", v));
}

test "MediaQuery: width (exact)" {
    const v = Viewport.default;
    try testing.expect(matches("(width: 1920px)", v));
    try testing.expect(!matches("(width: 1921px)", v));
    try testing.expect(!matches("(width: 1919px)", v));
}

test "MediaQuery: min-height / max-height / height" {
    const v = Viewport.default;
    try testing.expect(matches("(min-height: 1080px)", v));
    try testing.expect(!matches("(min-height: 1081px)", v));
    try testing.expect(matches("(max-height: 1080px)", v));
    try testing.expect(!matches("(max-height: 1079px)", v));
    try testing.expect(matches("(height: 1080px)", v));
    try testing.expect(!matches("(height: 1081px)", v));
}

test "MediaQuery: device-width / device-height" {
    const v = Viewport.default;
    try testing.expect(matches("(min-device-width: 1px)", v));
    try testing.expect(matches("(min-device-width: 1920px)", v));
    try testing.expect(!matches("(min-device-width: 1921px)", v));
    try testing.expect(matches("(max-device-width: 1920px)", v));
    try testing.expect(!matches("(max-device-width: 1919px)", v));
    try testing.expect(matches("(device-width: 1920px)", v));
    try testing.expect(!matches("(device-width: 1919px)", v));

    try testing.expect(matches("(min-device-height: 1080px)", v));
    try testing.expect(!matches("(min-device-height: 1081px)", v));
    try testing.expect(matches("(max-device-height: 1080px)", v));
    try testing.expect(!matches("(max-device-height: 1079px)", v));
    try testing.expect(matches("(device-height: 1080px)", v));
    try testing.expect(!matches("(device-height: 1081px)", v));

    // boolean form and case-insensitivity
    try testing.expect(matches("(device-width)", v));
    try testing.expect(matches("(device-height)", v));
    try testing.expect(matches("(MIN-DEVICE-WIDTH: 1px)", v));

    // same unit and malformed-value handling as the non-device features
    try testing.expect(matches("(min-device-width: 120em)", v)); // 1920px
    try testing.expect(!matches("(min-device-width: 121em)", v));
    try testing.expect(!matches("(min-device-width: -1999px)", v));
    try testing.expect(!matches("(min-device-width: foo)", v));
    try testing.expect(matches("(min-device-width: 0)", v));

    // `device-*` on a viewport smaller than the query, and combined queries
    const small = Viewport{ .width = 375, .height = 667 };
    try testing.expect(!matches("(min-device-width: 1024px)", small));
    try testing.expect(matches("(max-device-width: 480px) and (orientation: portrait)", small));
}

test "MediaQuery: orientation" {
    const v = Viewport.default;
    try testing.expect(matches("(orientation: landscape)", v));
    try testing.expect(!matches("(orientation: portrait)", v));

    const portrait: Viewport = .{ .width = 600, .height = 800 };
    try testing.expect(!matches("(orientation: landscape)", portrait));
    try testing.expect(matches("(orientation: portrait)", portrait));

    const square: Viewport = .{ .width = 500, .height = 500 };
    try testing.expect(matches("(orientation: landscape)", square));
    try testing.expect(!matches("(orientation: portrait)", square));
}

test "MediaQuery: combined with `and`" {
    const v = Viewport.default;
    try testing.expect(matches("screen and (min-width: 600px)", v));
    try testing.expect(!matches("print and (min-width: 600px)", v));
    try testing.expect(matches("(min-width: 600px) and (max-width: 2000px)", v));
    try testing.expect(!matches("(min-width: 600px) and (max-width: 1000px)", v));
    try testing.expect(matches("all and (orientation: landscape)", v));
}

test "MediaQuery: `not` negates" {
    const v = Viewport.default;
    try testing.expect(matches("not print", v));
    try testing.expect(!matches("not screen", v));
    try testing.expect(!matches("not (min-width: 600px)", v));
    try testing.expect(matches("not (min-width: 3000px)", v));
}

test "MediaQuery: comma is OR" {
    const v = Viewport.default;
    try testing.expect(matches("print, screen", v));
    try testing.expect(matches("(max-width: 100px), (min-width: 600px)", v));
    try testing.expect(!matches("(max-width: 100px), (min-width: 3000px)", v));
    try testing.expect(matches("foo, screen", v));
}

test "MediaQuery: `only` is no-op" {
    const v = Viewport.default;
    try testing.expect(matches("only screen", v));
    try testing.expect(matches("only screen and (min-width: 600px)", v));
    try testing.expect(!matches("only print", v));
}

test "MediaQuery: em units (1em=16px)" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 30em)", v)); // 480px <= 1920px
    try testing.expect(matches("(min-width: 120em)", v)); // 1920px == 1920
    try testing.expect(!matches("(min-width: 121em)", v)); // 1936px > 1920
}

test "MediaQuery: rem treated as em" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 30rem)", v));
    try testing.expect(!matches("(min-width: 121rem)", v));
}

test "MediaQuery: bare 0 is valid" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 0)", v));
    try testing.expect(!matches("(max-width: 0)", v));
}

test "MediaQuery: unknown feature is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(monochrome)", v));
    try testing.expect(!matches("(prefers-reduced-transparency: reduce)", v));
    try testing.expect(!matches("(unknown-feature: value)", v)); // zenith-hook: fingerprint
    try testing.expect(!matches("(grid)", v));
}

test "MediaQuery: user preferences report no preference" {
    const v = Viewport.default;
    try testing.expect(matches("(prefers-color-scheme: light)", v));
    try testing.expect(matches("(PREFERS-COLOR-SCHEME: Light)", v));
    try testing.expect(matches("(prefers-color-scheme)", v));
    try testing.expect(!matches("(prefers-color-scheme: dark)", v));
    try testing.expect(!matches("(prefers-color-scheme: no-preference)", v));
    try testing.expect(!matches("(prefers-color-scheme: blue)", v));
    try testing.expect(matches("not all and (prefers-color-scheme: dark)", v));
    try testing.expect(matches("screen and (prefers-color-scheme: light)", v));

    try testing.expect(matches("(prefers-reduced-motion: no-preference)", v));
    try testing.expect(!matches("(prefers-reduced-motion: reduce)", v));
    try testing.expect(!matches("(prefers-reduced-motion)", v));

    try testing.expect(matches("(prefers-contrast: no-preference)", v));
    try testing.expect(!matches("(prefers-contrast: more)", v));
    try testing.expect(!matches("(prefers-contrast)", v));
}

test "MediaQuery: malformed value is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(min-width: foo)", v));
    try testing.expect(!matches("(min-width:)", v));
    try testing.expect(!matches("(min-width: -100px)", v));
    try testing.expect(!matches("(min-width: 100xx)", v));
}

test "MediaQuery: boolean form (feature presence)" {
    const v = Viewport.default;
    try testing.expect(matches("(width)", v));
    try testing.expect(matches("(height)", v));
    try testing.expect(matches("(orientation)", v));
    try testing.expect(!matches("(monochrome)", v));
    try testing.expect(matches("(color)", v)); // zenith-hook: fingerprint
    try testing.expect(matches("(hover)", v));
    try testing.expect(matches("(pointer)", v));
    try testing.expect(!matches("(forced-colors)", v));
    try testing.expect(!matches("(inverted-colors)", v));
    try testing.expect(!matches("(overflow-inline)", v));
    try testing.expect(matches("(overflow-block)", v));
}

test "MediaQuery: desktop and mobile pointer/hover/color/resolution/aspect-ratio/device-screen" {
    const desktop = Viewport{
        .width = 1280,
        .height = 720,
        .scale = 2.0,
        .screen_width = 1920,
        .screen_height = 1080,
        .mobile = false,
        .color_gamut_p3 = true,
    };
    try testing.expect(matches("(hover: hover)", desktop));
    try testing.expect(matches("(any-hover: hover)", desktop));
    try testing.expect(!matches("(hover: none)", desktop));
    try testing.expect(matches("(pointer: fine)", desktop));
    try testing.expect(matches("(any-pointer: fine)", desktop));
    try testing.expect(!matches("(pointer: coarse)", desktop));
    try testing.expect(matches("(color: 8)", desktop));
    try testing.expect(matches("(min-color: 8)", desktop));
    try testing.expect(matches("(max-color: 8)", desktop));
    try testing.expect(matches("(color >= 8)", desktop));
    try testing.expect(!matches("(color >= 10)", desktop));
    try testing.expect(matches("(monochrome: 0)", desktop));
    try testing.expect(matches("(color-gamut: srgb)", desktop));
    try testing.expect(matches("(color-gamut: p3)", desktop));
    try testing.expect(!matches("(color-gamut: rec2020)", desktop));
    try testing.expect(matches("(display-mode: browser)", desktop));
    try testing.expect(matches("(dynamic-range: standard)", desktop));
    try testing.expect(matches("(forced-colors: none)", desktop));
    try testing.expect(matches("(inverted-colors: none)", desktop));
    try testing.expect(matches("(scripting: enabled)", desktop));
    try testing.expect(matches("(update: fast)", desktop));
    try testing.expect(matches("(overflow-block: scroll)", desktop));
    try testing.expect(matches("(overflow-inline: none)", desktop));
    try testing.expect(matches("(prefers-reduced-transparency: no-preference)", desktop));
    try testing.expect(matches("(resolution: 2dppx)", desktop));
    try testing.expect(matches("(resolution: 2x)", desktop));
    try testing.expect(matches("(resolution: 192dpi)", desktop));
    try testing.expect(matches("(min-resolution: 96dpi)", desktop));
    try testing.expect(matches("(resolution >= 2dppx)", desktop));
    try testing.expect(matches("(aspect-ratio: 16/9)", desktop));
    try testing.expect(matches("(aspect-ratio >= 16/9)", desktop));
    try testing.expect(matches("(device-width: 1920px)", desktop));
    try testing.expect(!matches("(device-width: 1280px)", desktop));
    try testing.expect(matches("(device-height: 1080px)", desktop));
    try testing.expect(matches("(device-aspect-ratio: 16/9)", desktop));

    const mobile = Viewport{ .width = 390, .height = 844, .mobile = true };
    try testing.expect(matches("(hover: none)", mobile));
    try testing.expect(!matches("(hover: hover)", mobile));
    try testing.expect(!matches("(hover)", mobile));
    try testing.expect(matches("(pointer: coarse)", mobile));
    try testing.expect(matches("(any-pointer: coarse)", mobile));
    try testing.expect(!matches("(pointer: fine)", mobile));
}

test "MediaQuery: viewport-default values" {
    const v = Viewport.default;
    try testing.expectEqual(@as(u32, 1920), v.width);
    try testing.expectEqual(@as(u32, 1080), v.height);
}

test "MediaQuery: leading whitespace and case" {
    const v = Viewport.default;
    try testing.expect(matches("  (MIN-WIDTH: 600PX)  ", v));
    try testing.expect(matches("SCREEN AND (Min-Width: 600px)", v));
}

test "MediaQuery: malformed query is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(", v));
    try testing.expect(!matches("(min-width: 600px", v));
    try testing.expect(!matches("@@@", v));
}

test "MediaQuery: not print is true on screen viewport" {
    // Common pattern: `<style media="not print">`
    const v = Viewport.default;
    try testing.expect(matches("not print", v));
}

test "MediaQuery: common responsive breakpoint" {
    // Pattern: hide one of mobile/desktop CTA duplicates above a breakpoint.
    const v = Viewport.default; // 1920×1080 — desktop side.
    try testing.expect(matches("(min-width: 768px)", v));
    try testing.expect(!matches("(max-width: 767px)", v));
}

test "MediaQuery: comments are stripped" {
    const v = Viewport.default;
    // Comment between tokens.
    try testing.expect(matches("screen and /*hidden*/ (min-width: 1px)", v));
    // Comment at the start.
    try testing.expect(matches("/* leading */ screen", v));
    // Comment that would otherwise change parens depth.
    try testing.expect(matches("(min-width: /* hi */ 600px)", v));
    // Comment containing a comma — must not split the query.
    try testing.expect(matches("screen /*, print*/", v));
    // Unclosed comment falls through to the parser, which fails closed.
    try testing.expect(!matches("/* unterminated", v));
}

test "MediaQuery: huge em / rem lengths do not wrap" {
    const v = Viewport.default;
    // 268435456 × 16 is past u32; the length stays huge instead of wrapping.
    try testing.expect(!matches("(min-width: 268435456em)", v));
    try testing.expect(!matches("(min-width: 268435456rem)", v));
    try testing.expect(matches("(max-width: 268435456em)", v));
}

test "MediaQuery: absolute and viewport units" {
    const v = Viewport.default; // 1920x1080
    try testing.expect(matches("(min-width: 5cm)", v));
    try testing.expect(matches("(min-width: 20in) and (max-width: 20in)", v));
    try testing.expect(!matches("(min-width: 21in)", v));
    try testing.expect(matches("(max-width: 51cm)", v));
    try testing.expect(!matches("(max-width: 50cm)", v));
    try testing.expect(matches("(max-width: 508mm)", v));
    try testing.expect(!matches("(max-width: 507mm)", v));
    try testing.expect(matches("(width: 1440pt)", v));
    try testing.expect(matches("(width: 120pc)", v));
    try testing.expect(matches("(width: 100vw)", v));
    try testing.expect(!matches("(min-width: 101vw)", v));
    try testing.expect(matches("(height: 100vh)", v));
    try testing.expect(matches("(50vw < width <= 100vw)", v));

    // Not lengths, or units we don't resolve: fail closed.
    try testing.expect(!matches("(min-width: 5deg)", v));
    try testing.expect(!matches("(min-width: 5%)", v));
    try testing.expect(!matches("(min-width: 5foo)", v));
    try testing.expect(!matches("(min-width: 1ex)", v));
}

test "MediaQuery: range syntax" {
    const v = Viewport.default;
    try testing.expect(matches("(width >= 600px)", v));
    try testing.expect(matches("(width >= 1920px)", v));
    try testing.expect(!matches("(width > 1920px)", v));
    try testing.expect(!matches("(width <= 600px)", v));
    try testing.expect(matches("(width <= 1920px)", v));
    try testing.expect(!matches("(width < 1920px)", v));
    try testing.expect(matches("(width = 1920px)", v));
    try testing.expect(matches("(height < 1081px)", v));
    try testing.expect(matches("(device-width > 100px)", v));

    // value on the left
    try testing.expect(matches("(600px <= width)", v));
    try testing.expect(!matches("(600px >= width)", v));
    try testing.expect(matches("(1920px = width)", v));

    // two-sided
    try testing.expect(matches("(600px <= width <= 1920px)", v));
    try testing.expect(!matches("(600px <= width < 1920px)", v));
    try testing.expect(matches("(2000px > width > 1000px)", v));
    try testing.expect(!matches("(1000px > width > 600px)", v));

    // Tailwind 4 breakpoints, whitespace, case, comments, combined
    try testing.expect(matches("(width >= 40rem)", v));
    try testing.expect(!matches("(width < 40rem)", v));
    try testing.expect(matches("(width>=40rem)", v));
    try testing.expect(matches("(WIDTH >= 40REM)", v));
    try testing.expect(matches("(width /* c */ >= 40rem)", v));
    try testing.expect(matches("screen and (width >= 40rem) and (orientation: landscape)", v));
    try testing.expect(!matches("not all and (width >= 40rem)", v));

    const small = Viewport{ .width = 375, .height = 667 };
    try testing.expect(!matches("(width >= 40rem)", small));
    try testing.expect(matches("(width < 40rem)", small));
    try testing.expect(matches("(320px <= width < 40rem)", small));
}

test "MediaQuery: malformed range syntax is false" {
    const v = Viewport.default;
    try testing.expect(!matches("(width >= )", v));
    try testing.expect(!matches("(width => 10px)", v));
    try testing.expect(!matches("(width == 1920px)", v));
    try testing.expect(!matches("(width > = 10px)", v));
    try testing.expect(!matches("(width >= 10px 20px)", v));
    try testing.expect(!matches("(width >= 10)", v));
    try testing.expect(!matches("(10px <= width >= 5px)", v));
    try testing.expect(!matches("(10px = width < 5000px)", v));
    try testing.expect(!matches("(10px <= width <= )", v));
    try testing.expect(!matches("(10px <= 20px)", v));
    try testing.expect(!matches("(10px <= color)", v));
    try testing.expect(!matches("(color >= 1px)", v));
    try testing.expect(!matches("(orientation = landscape)", v));
}

test "MediaQuery: decimal lengths" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 600.5px)", v));
    try testing.expect(matches("(min-width: .5em)", v));
    try testing.expect(matches("(width: 1920.0px)", v));
    try testing.expect(!matches("(min-width: 1920.01px)", v));
    try testing.expect(!matches("(max-width: 1919.98px)", v));
    try testing.expect(!matches("(min-width: 120.0625em)", v)); // 1921px
}

test "MediaQuery: exponent lengths" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: 1e2px)", v));
    try testing.expect(matches("(min-width: 1E2px)", v));
    try testing.expect(matches("(min-width: +1e2px)", v));
    try testing.expect(matches("(width: 1.92e3px)", v));
    try testing.expect(matches("(width: 19200e-1px)", v));
}

test "MediaQuery: malformed numbers fail closed" {
    const v = Viewport.default;
    try testing.expect(!matches("(min-width: 600.px)", v));
    try testing.expect(!matches("(min-width: 1.2.3px)", v));
    try testing.expect(!matches("(min-width: 1e)", v));
    try testing.expect(!matches("(min-width: 1e+px)", v));
    try testing.expect(!matches("(min-width: e2px)", v));
    try testing.expect(!matches("(min-width: -1e2px)", v));
    // A number, whitespace, then an ident: not a dimension.
    try testing.expect(!matches("(min-width: 600.5 px)", v));
}

test "MediaQuery: negative zero is zero" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width: -0px)", v));
    try testing.expect(matches("(min-width: -0)", v));
}

test "MediaQuery: breakpoint ranges with .98 / .02 maxima" {
    // Bootstrap writes `max-width: 767.98px`; @artsy/fresnel writes
    // `(min-width: Npx) and (max-width: M - 0.02px)`.
    const v = Viewport{ .width = 1024, .height = 768 };
    try testing.expect(matches("(min-width:1023px) and (max-width:1199.98px)", v));
    try testing.expect(!matches("(min-width:992px) and (max-width:1022.98px)", v));
}

test "MediaQuery: whitespace-tight and -loose features" {
    const v = Viewport.default;
    try testing.expect(matches("(min-width:600px)", v));
    try testing.expect(matches("( min-width : 600px )", v));
    try testing.expect(matches("(  min-width  :  600px  )", v));
}

test "MediaQuery: additional comment placements" {
    const v = Viewport.default;
    // Two adjacent comments between tokens.
    try testing.expect(matches("screen /*a*/ /*b*/ and (min-width: 1px)", v));
    // Comments on both sides of the feature content.
    try testing.expect(matches("(/*a*/ min-width: 600px /*b*/)", v));
    // Comment that contains a colon — must not be confused with the
    // feature's `:` separator.
    try testing.expect(matches("(/* foo:bar */ min-width: 600px)", v));
    // Comment that contains parens — must not derail paren matching.
    try testing.expect(matches("(min-width: 600px /* ) ( */ )", v));
}

test "MediaQuery: large lengths" {
    const v = Viewport.default;
    try testing.expect(!matches("(min-width: 4294967296px)", v));
    try testing.expect(!matches("(min-width: 9999999999px)", v));
}

test "MediaQuery: empty parens" {
    const v = Viewport.default;
    try testing.expect(!matches("()", v));
    try testing.expect(!matches("(   )", v));
    try testing.expect(!matches("screen and ()", v));
}

test "MediaQuery: long AND chains" {
    const v = Viewport.default;
    try testing.expect(matches(
        "screen and (min-width: 600px) and (max-width: 2000px) and (orientation: landscape)",
        v,
    ));
    try testing.expect(!matches(
        "screen and (min-width: 600px) and (max-width: 1000px) and (orientation: landscape)",
        v,
    ));
}

test "MediaQuery: not all is always false" {
    try testing.expect(!matches("not all", Viewport.default));
}

test "MediaQuery: not applies to the whole query" {
    const v = Viewport.default;
    // For 1920×1080: (min-width:3000px)=false, (orientation:landscape)=true.
    // Combined feature match is false; `not` flips it to true.
    try testing.expect(matches("not (min-width: 3000px) and (orientation: landscape)", v));
    // Both branches true → combined true → `not` flips to false.
    try testing.expect(!matches("not (min-width: 1px) and (orientation: landscape)", v));
}

test "MediaQuery: multibyte UTF-8 tokens fail closed" {
    const v = Viewport.default;
    // Unsupported feature name with a multi-byte character.
    try testing.expect(!matches("(café-width: 600px)", v));
    // Multi-byte identifier in media-type position.
    try testing.expect(!matches("café", v));
}

test "MediaQuery: trailing unterminated comment fails closed" {
    const v = Viewport.default;
    // A valid prefix followed by an unbalanced `/* ...` must still evaluate
    // to false. Without an explicit guard, the inline comment-skipper would
    // silently consume the rest of the input and return whatever the prefix
    // already parsed to.
    try testing.expect(!matches("screen /* unterminated", v));
    try testing.expect(!matches("(min-width: 600px) /* unterminated", v));
    // Terminated then unterminated.
    try testing.expect(!matches("screen /* a */ /* b", v));
}

const std = @import("std");

const js = @import("../browser/js/js.zig");
const Frame = @import("../browser/Frame.zig");
const layout = @import("../browser/layout.zig");
const StyleManager = @import("../browser/StyleManager.zig");
const properties = @import("../browser/css/properties.zig");
const lengths = @import("../browser/css/lengths.zig");
const units = @import("../browser/css/units.zig");

const Node = @import("../browser/webapi/Node.zig");
const Element = @import("../browser/webapi/Element.zig");
const DOMRect = @import("../browser/webapi/DOMRect.zig");
const DOMMatrixReadOnly = @import("../browser/webapi/DOMMatrixReadOnly.zig");

const Allocator = std.mem.Allocator;
const Mat4 = [16]f64;
const Vec4 = [4]f64;

const MAX_STACK_DEPTH = 64;
const MAX_TOKENS = 16;

const LengthContext = struct {
    owner: *Frame,
    arena: Allocator,
    el: *Element,
    style_manager: *StyleManager,

    pub fn em(self: LengthContext) f64 {
        return self.style_manager.cascadedFontSize(self.arena, self.el);
    }

    pub fn rem(self: LengthContext) f64 {
        const root = self.owner.document.getDocumentElement() orelse return StyleManager.DEFAULT_FONT_SIZE;
        return self.style_manager.cascadedFontSize(self.arena, root);
    }

    pub fn vw(self: LengthContext) f64 {
        return self.style_manager.viewportUnit(.width);
    }

    pub fn vh(self: LengthContext) f64 {
        return self.style_manager.viewportUnit(.height);
    }
};

/// Axis-aligned bounding box of a visible element in viewport coordinates,
/// applying CSS Transforms Level 1/2 across `el` and all ancestors.
pub fn boundingRect(el: *Element, frame: *Frame) DOMRect.Data {
    const origin = el.clientOrigin(frame);
    const raw: DOMRect.Data = .{
        .x = origin.x,
        .y = origin.y,
        .width = el.boxAxis(frame, .width),
        .height = el.boxAxis(frame, .height),
    };
    const owner = el.ownerFrame(frame) orelse return raw;
    return transformRectImpl(el, raw, true, owner, frame);
}

/// Transforms a client-space rect owned by `box` (e.g. a Range text run)
/// using `box`'s and its ancestors' CSS transforms.
pub fn transformRectForElement(box: *Element, raw_rect: DOMRect.Data, owner: *Frame, frame: *Frame) DOMRect.Data {
    return transformRectImpl(box, raw_rect, false, owner, frame);
}

fn transformRectImpl(
    box: *Element,
    raw_rect: DOMRect.Data,
    raw_is_box_rect: bool,
    owner: *Frame,
    frame: *Frame,
) DOMRect.Data {
    const style_manager = &owner._style_manager;

    var chain_buf: [MAX_STACK_DEPTH]*Element = undefined;
    var chain_list: std.ArrayList(*Element) = .empty;
    var chain_len: usize = 0;

    var cur_opt: ?*Element = box;
    while (cur_opt) |cur| : (cur_opt = cur.asNode().flatTreeParentElement(owner)) {
        if (chain_len < MAX_STACK_DEPTH) {
            chain_buf[chain_len] = cur;
            chain_len += 1;
        } else {
            if (chain_list.items.len == 0) {
                chain_list.appendSlice(frame.local_arena, chain_buf[0..chain_len]) catch return raw_rect;
            }
            chain_list.append(frame.local_arena, cur) catch return raw_rect;
            chain_len += 1;
        }
    }
    const chain: []*Element = if (chain_list.items.len > 0) chain_list.items else chain_buf[0..chain_len];

    var stack_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
    const scratch = fba.allocator();

    const has_rules = style_manager.unsynced or style_manager.cascade.sourceCount() > 0;
    var any_transform = false;
    for (chain, 0..) |el, idx| {
        fba.reset();
        if (hasPotentialTransform(el, idx > 0, has_rules, style_manager, owner, scratch)) {
            any_transform = true;
            break;
        }
    }
    if (!any_transform) {
        for (chain) |el| {
            if (el._flags.has_inline_style) {
                return stripLayoutFoldedTranslateX(box, raw_rect, owner, frame);
            }
        }
        return raw_rect;
    }

    const untransformed = stripLayoutFoldedTranslateX(box, raw_rect, owner, frame);

    var quad = rectToQuad(untransformed);
    var acc = DOMMatrixReadOnly.identity();
    var acc_active = false;

    for (chain, 0..) |el, idx| {
        fba.reset();
        var el_box: ?DOMRect.Data = if (idx == 0 and raw_is_box_rect) untransformed else null;

        if (idx > 0) {
            if (resolvedPerspective(el, has_rules, style_manager, owner, scratch)) |persp_d| {
                const rect = el_box orelse blk: {
                    const r = untransformedBoxRect(el, owner, frame);
                    el_box = r;
                    break :blk r;
                };
                const po = resolvedOrigin(
                    el,
                    .@"perspective-origin",
                    null,
                    false,
                    rect.width,
                    rect.height,
                    has_rules,
                    style_manager,
                    owner,
                    scratch,
                );
                const pm = aroundOrigin(perspectiveMatrix(persp_d), rect.x + po[0], rect.y + po[1], 0);
                acc = if (acc_active) DOMMatrixReadOnly.multiplyMatrix(pm, acc) else pm;
                acc_active = true;
            }

            if (acc_active and !isPreserve3D(el, has_rules, style_manager, owner, scratch)) {
                quad = projectQuad(quad, acc) orelse return .{};
                acc = DOMMatrixReadOnly.identity();
                acc_active = false;
            }
        }

        if (!isTransformable(style_manager, el)) {
            continue;
        }

        const rect = el_box orelse blk: {
            if (!hasOwnTransformCandidate(el, has_rules, style_manager, owner, scratch)) {
                continue;
            }
            const r = untransformedBoxRect(el, owner, frame);
            el_box = r;
            break :blk r;
        };

        if (localTransformMatrix(el, rect.width, rect.height, has_rules, style_manager, owner, scratch)) |local_m| {
            const origin = resolvedOrigin(
                el,
                .@"transform-origin",
                .@"-webkit-transform-origin",
                true,
                rect.width,
                rect.height,
                has_rules,
                style_manager,
                owner,
                scratch,
            );
            const centered = aroundOrigin(local_m, rect.x + origin[0], rect.y + origin[1], origin[2]);
            acc = if (acc_active) DOMMatrixReadOnly.multiplyMatrix(centered, acc) else centered;
            acc_active = true;
        }
    }

    if (acc_active) {
        quad = projectQuad(quad, acc) orelse return .{};
    }

    return quadBounds(quad);
}

fn stripLayoutFoldedTranslateX(box: *Element, raw_rect: DOMRect.Data, owner: *Frame, frame: *Frame) DOMRect.Data {
    return .{
        .x = raw_rect.x - layoutFoldedTranslateX(box, owner, frame),
        .y = raw_rect.y,
        .width = raw_rect.width,
        .height = raw_rect.height,
    };
}

fn untransformedBoxRect(el: *Element, owner: *Frame, frame: *Frame) DOMRect.Data {
    const origin = el.clientOrigin(frame);
    return .{
        .x = origin.x - layoutFoldedTranslateX(el, owner, frame),
        .y = origin.y,
        .width = el.boxAxis(frame, .width),
        .height = el.boxAxis(frame, .height),
    };
}

fn layoutFoldedTranslateX(el: *Element, owner: *Frame, frame: *Frame) f64 {
    var tx: f64 = 0;
    var current: ?*Node = el.asNode();
    while (current) |node| {
        if (node.is(Element)) |cur| {
            tx += cur.translateX(frame);
            if (layout.Anchor.horizontal(cur, owner)) |anchor| {
                current = if (anchor.base) |b| b.asNode() else null;
                continue;
            }
        }
        current = node.flatParent(frame);
    }
    return tx;
}

fn isTransformable(style_manager: *StyleManager, el: *Element) bool {
    if (el._type == .svg) return true;
    const tag = el.getTag();
    if (tag == .col or tag == .colgroup) return false;
    return !style_manager.isPlainInline(el);
}

fn hasPotentialTransform(
    el: *Element,
    is_ancestor: bool,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) bool {
    if (!el._flags.has_inline_style and !has_rules) return false;
    if (hasOwnTransformCandidate(el, has_rules, style_manager, owner, scratch)) return true;
    if (is_ancestor) {
        if (resolvedProperty(el, .perspective, has_rules, style_manager, owner, scratch)) |v| {
            if (!isNoneKeyword(v)) return true;
        }
    }
    return false;
}

fn hasOwnTransformCandidate(
    el: *Element,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) bool {
    if (!el._flags.has_inline_style and !has_rules) return false;
    inline for (.{ .transform, .@"-webkit-transform", .translate, .rotate, .scale }) |id| {
        if (resolvedProperty(el, id, has_rules, style_manager, owner, scratch)) |v| {
            if (!isNoneKeyword(v)) return true;
        }
    }
    return false;
}

fn isNoneKeyword(value: []const u8) bool {
    const t = std.mem.trim(u8, value, &std.ascii.whitespace);
    return t.len == 0 or std.ascii.eqlIgnoreCase(t, "none");
}

fn resolvedProperty(
    el: *Element,
    id: properties.Id,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) ?[]const u8 {
    var current: ?*Element = el;
    while (current) |cur| {
        if (cur._flags.has_inline_style or has_rules) {
            if (style_manager.cascadedValue(scratch, cur, id)) |raw| {
                const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
                if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) {
                    current = cur.asNode().flatTreeParentElement(owner);
                    continue;
                }
                if (std.ascii.eqlIgnoreCase(trimmed, "initial") or
                    std.ascii.eqlIgnoreCase(trimmed, "unset") or
                    std.ascii.eqlIgnoreCase(trimmed, "revert") or
                    std.ascii.eqlIgnoreCase(trimmed, "revert-layer"))
                {
                    return null;
                }
                return trimmed;
            }
        }
        return null;
    }
    return null;
}

fn isPreserve3D(
    el: *Element,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) bool {
    const val = resolvedProperty(el, .@"transform-style", has_rules, style_manager, owner, scratch) orelse
        resolvedProperty(el, .@"-webkit-transform-style", has_rules, style_manager, owner, scratch) orelse
        return false;
    return std.ascii.eqlIgnoreCase(val, "preserve-3d");
}

fn resolvedPerspective(
    el: *Element,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) ?f64 {
    const raw = resolvedProperty(el, .perspective, has_rules, style_manager, owner, scratch) orelse return null;
    if (isNoneKeyword(raw)) return null;
    const ctx = LengthContext{ .owner = owner, .arena = scratch, .el = el, .style_manager = style_manager };
    const px = lengths.toPx(raw, null, .standards, ctx) orelse return null;
    if (!std.math.isFinite(px) or px <= 0) return null;
    return @max(px, 1.0);
}

fn localTransformMatrix(
    el: *Element,
    box_w: f64,
    box_h: f64,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) ?Mat4 {
    const ctx = LengthContext{ .owner = owner, .arena = scratch, .el = el, .style_manager = style_manager };
    var m = DOMMatrixReadOnly.identity();
    var any = false;

    // CSS Transforms Level 2 §2.2 composition order:
    // translate -> rotate -> scale -> transform
    if (resolvedProperty(el, .translate, has_rules, style_manager, owner, scratch)) |v| {
        if (!isNoneKeyword(v)) {
            if (parseIndividualTranslate(v, box_w, box_h, ctx)) |tm| {
                m = DOMMatrixReadOnly.multiplyMatrix(m, tm);
                any = true;
            }
        }
    }
    if (resolvedProperty(el, .rotate, has_rules, style_manager, owner, scratch)) |v| {
        if (!isNoneKeyword(v)) {
            if (parseIndividualRotate(v)) |rm| {
                m = DOMMatrixReadOnly.multiplyMatrix(m, rm);
                any = true;
            }
        }
    }
    if (resolvedProperty(el, .scale, has_rules, style_manager, owner, scratch)) |v| {
        if (!isNoneKeyword(v)) {
            if (parseIndividualScale(v)) |sm| {
                m = DOMMatrixReadOnly.multiplyMatrix(m, sm);
                any = true;
            }
        }
    }

    const transform_val = resolvedProperty(el, .transform, has_rules, style_manager, owner, scratch) orelse
        resolvedProperty(el, .@"-webkit-transform", has_rules, style_manager, owner, scratch);
    if (transform_val) |v| {
        if (!isNoneKeyword(v)) {
            if (parseTransformList(v, box_w, box_h, ctx)) |tm| {
                m = DOMMatrixReadOnly.multiplyMatrix(m, tm);
                any = true;
            }
        }
    }

    return if (any) m else null;
}

fn resolvedOrigin(
    el: *Element,
    id: properties.Id,
    fallback_id: ?properties.Id,
    allow_z: bool,
    box_w: f64,
    box_h: f64,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) [3]f64 {
    const default: [3]f64 = .{ box_w * 0.5, box_h * 0.5, 0 };
    const raw = resolvedProperty(el, id, has_rules, style_manager, owner, scratch) orelse
        (if (fallback_id) |fid| resolvedProperty(el, fid, has_rules, style_manager, owner, scratch) else null) orelse
        return default;
    const ctx = LengthContext{ .owner = owner, .arena = scratch, .el = el, .style_manager = style_manager };
    return parseOrigin(raw, allow_z, box_w, box_h, ctx) orelse default;
}

fn parseOrigin(raw: []const u8, allow_z: bool, box_w: f64, box_h: f64, ctx: LengthContext) ?[3]f64 {
    var tokens: [4][]const u8 = undefined;
    const n = splitSpaceTokens(raw, &tokens) orelse return null;
    if (n == 0 or (n == 3 and !allow_z) or n > 3) return null;

    if (n == 1) {
        const t = tokens[0];
        if (std.ascii.eqlIgnoreCase(t, "left")) return .{ 0, box_h * 0.5, 0 };
        if (std.ascii.eqlIgnoreCase(t, "right")) return .{ box_w, box_h * 0.5, 0 };
        if (std.ascii.eqlIgnoreCase(t, "center")) return .{ box_w * 0.5, box_h * 0.5, 0 };
        if (std.ascii.eqlIgnoreCase(t, "top")) return .{ box_w * 0.5, 0, 0 };
        if (std.ascii.eqlIgnoreCase(t, "bottom")) return .{ box_w * 0.5, box_h, 0 };
        const ox = lengths.toPx(t, box_w, .standards, ctx) orelse return null;
        return .{ ox, box_h * 0.5, 0 };
    }

    var hx = tokens[0];
    var vy = tokens[1];
    const t0_vert_only = std.ascii.eqlIgnoreCase(hx, "top") or std.ascii.eqlIgnoreCase(hx, "bottom");
    const t1_horiz_only = std.ascii.eqlIgnoreCase(vy, "left") or std.ascii.eqlIgnoreCase(vy, "right");
    if (t0_vert_only or t1_horiz_only) {
        if (!isOriginKeyword(hx) or !isOriginKeyword(vy)) return null;
        const tmp = hx;
        hx = vy;
        vy = tmp;
    }

    const ox = parseHorizOrigin(hx, box_w, ctx) orelse return null;
    const oy = parseVertOrigin(vy, box_h, ctx) orelse return null;
    const oz = if (n == 3) (lengths.toPx(tokens[2], null, .standards, ctx) orelse return null) else 0;
    return .{ ox, oy, oz };
}

fn isOriginKeyword(token: []const u8) bool {
    return std.ascii.eqlIgnoreCase(token, "left") or
        std.ascii.eqlIgnoreCase(token, "right") or
        std.ascii.eqlIgnoreCase(token, "center") or
        std.ascii.eqlIgnoreCase(token, "top") or
        std.ascii.eqlIgnoreCase(token, "bottom");
}

fn parseHorizOrigin(token: []const u8, box_w: f64, ctx: LengthContext) ?f64 {
    if (std.ascii.eqlIgnoreCase(token, "left")) return 0;
    if (std.ascii.eqlIgnoreCase(token, "center")) return box_w * 0.5;
    if (std.ascii.eqlIgnoreCase(token, "right")) return box_w;
    if (std.ascii.eqlIgnoreCase(token, "top") or std.ascii.eqlIgnoreCase(token, "bottom")) return null;
    return lengths.toPx(token, box_w, .standards, ctx);
}

fn parseVertOrigin(token: []const u8, box_h: f64, ctx: LengthContext) ?f64 {
    if (std.ascii.eqlIgnoreCase(token, "top")) return 0;
    if (std.ascii.eqlIgnoreCase(token, "center")) return box_h * 0.5;
    if (std.ascii.eqlIgnoreCase(token, "bottom")) return box_h;
    if (std.ascii.eqlIgnoreCase(token, "left") or std.ascii.eqlIgnoreCase(token, "right")) return null;
    return lengths.toPx(token, box_h, .standards, ctx);
}

fn parseIndividualTranslate(raw: []const u8, box_w: f64, box_h: f64, ctx: LengthContext) ?Mat4 {
    var tokens: [4][]const u8 = undefined;
    const n = splitSpaceTokens(raw, &tokens) orelse return null;
    if (n < 1 or n > 3) return null;
    const tx = lengths.toPx(tokens[0], box_w, .standards, ctx) orelse return null;
    const ty = if (n >= 2) (lengths.toPx(tokens[1], box_h, .standards, ctx) orelse return null) else 0;
    const tz = if (n == 3) (lengths.toPx(tokens[2], null, .standards, ctx) orelse return null) else 0;
    return DOMMatrixReadOnly.translationMatrix(tx, ty, tz);
}

fn parseIndividualScale(raw: []const u8) ?Mat4 {
    var tokens: [4][]const u8 = undefined;
    const n = splitSpaceTokens(raw, &tokens) orelse return null;
    if (n < 1 or n > 3) return null;
    const sx = parseScaleFactor(tokens[0]) orelse return null;
    const sy = if (n >= 2) (parseScaleFactor(tokens[1]) orelse return null) else sx;
    const sz = if (n == 3) (parseScaleFactor(tokens[2]) orelse return null) else 1;
    return DOMMatrixReadOnly.scaleMatrix(sx, sy, sz);
}

fn parseIndividualRotate(raw: []const u8) ?Mat4 {
    var tokens: [5][]const u8 = undefined;
    const n = splitSpaceTokens(raw, &tokens) orelse return null;
    if (n == 1) {
        const deg = parseAngleDeg(tokens[0]) orelse return null;
        return DOMMatrixReadOnly.rotateZMatrix(deg);
    }
    if (n == 2) {
        const axis_tok, const angle_tok = if (parseAngleDeg(tokens[0]) != null)
            .{ tokens[1], tokens[0] }
        else
            .{ tokens[0], tokens[1] };
        const deg = parseAngleDeg(angle_tok) orelse return null;
        if (std.ascii.eqlIgnoreCase(axis_tok, "x")) return DOMMatrixReadOnly.rotateXMatrix(deg);
        if (std.ascii.eqlIgnoreCase(axis_tok, "y")) return DOMMatrixReadOnly.rotateYMatrix(deg);
        if (std.ascii.eqlIgnoreCase(axis_tok, "z")) return DOMMatrixReadOnly.rotateZMatrix(deg);
        return null;
    }
    if (n == 4) {
        if (parseNumber(tokens[0])) |x| {
            if (parseNumber(tokens[1])) |y| {
                if (parseNumber(tokens[2])) |z| {
                    if (parseAngleDeg(tokens[3])) |deg| {
                        return DOMMatrixReadOnly.axisAngleMatrix(x, y, z, deg);
                    }
                }
            }
        }
        const deg = parseAngleDeg(tokens[0]) orelse return null;
        const x = parseNumber(tokens[1]) orelse return null;
        const y = parseNumber(tokens[2]) orelse return null;
        const z = parseNumber(tokens[3]) orelse return null;
        return DOMMatrixReadOnly.axisAngleMatrix(x, y, z, deg);
    }
    return null;
}

fn parseTransformList(raw: []const u8, box_w: f64, box_h: f64, ctx: LengthContext) ?Mat4 {
    var acc = DOMMatrixReadOnly.identity();
    var idx: usize = 0;
    var count: usize = 0;

    while (true) {
        while (idx < raw.len and std.ascii.isWhitespace(raw[idx])) idx += 1;
        if (idx >= raw.len) break;

        const name_start = idx;
        while (idx < raw.len and (std.ascii.isAlphanumeric(raw[idx]) or raw[idx] == '-')) idx += 1;
        if (idx == name_start or idx >= raw.len or raw[idx] != '(') return null;
        const name = raw[name_start..idx];
        idx += 1;

        const args_start = idx;
        var depth: usize = 1;
        while (idx < raw.len and depth > 0) : (idx += 1) {
            switch (raw[idx]) {
                '(' => depth += 1,
                ')' => depth -= 1,
                else => {},
            }
        }
        if (depth != 0) return null;
        const args_raw = raw[args_start .. idx - 1];

        const fn_m = parseTransformFunction(name, args_raw, box_w, box_h, ctx) orelse return null;
        acc = DOMMatrixReadOnly.multiplyMatrix(acc, fn_m);
        count += 1;
    }

    return if (count > 0) acc else null;
}

fn parseTransformFunction(name: []const u8, args_raw: []const u8, box_w: f64, box_h: f64, ctx: LengthContext) ?Mat4 {
    var args: [MAX_TOKENS][]const u8 = undefined;
    const argc = splitCommaArgs(args_raw, &args) orelse return null;
    if (argc == 0) return null;

    const eq = std.ascii.eqlIgnoreCase;

    if (eq(name, "matrix")) {
        if (argc != 6) return null;
        var v: [6]f64 = undefined;
        for (0..6) |i| v[i] = parseNumber(args[i]) orelse return null;
        return .{
            v[0], v[1], 0, 0,
            v[2], v[3], 0, 0,
            0,    0,    1, 0,
            v[4], v[5], 0, 1,
        };
    }
    if (eq(name, "matrix3d")) {
        if (argc != 16) return null;
        var m: Mat4 = undefined;
        for (0..16) |i| m[i] = parseNumber(args[i]) orelse return null;
        return m;
    }

    if (eq(name, "translate")) {
        if (argc < 1 or argc > 2) return null;
        const tx = lengths.toPx(args[0], box_w, .standards, ctx) orelse return null;
        const ty = if (argc == 2) (lengths.toPx(args[1], box_h, .standards, ctx) orelse return null) else 0;
        return DOMMatrixReadOnly.translationMatrix(tx, ty, 0);
    }
    if (eq(name, "translateX")) {
        if (argc != 1) return null;
        const tx = lengths.toPx(args[0], box_w, .standards, ctx) orelse return null;
        return DOMMatrixReadOnly.translationMatrix(tx, 0, 0);
    }
    if (eq(name, "translateY")) {
        if (argc != 1) return null;
        const ty = lengths.toPx(args[0], box_h, .standards, ctx) orelse return null;
        return DOMMatrixReadOnly.translationMatrix(0, ty, 0);
    }
    if (eq(name, "translateZ")) {
        if (argc != 1) return null;
        const tz = lengths.toPx(args[0], null, .standards, ctx) orelse return null;
        return DOMMatrixReadOnly.translationMatrix(0, 0, tz);
    }
    if (eq(name, "translate3d")) {
        if (argc != 3) return null;
        const tx = lengths.toPx(args[0], box_w, .standards, ctx) orelse return null;
        const ty = lengths.toPx(args[1], box_h, .standards, ctx) orelse return null;
        const tz = lengths.toPx(args[2], null, .standards, ctx) orelse return null;
        return DOMMatrixReadOnly.translationMatrix(tx, ty, tz);
    }

    if (eq(name, "scale")) {
        if (argc < 1 or argc > 2) return null;
        const sx = parseScaleFactor(args[0]) orelse return null;
        const sy = if (argc == 2) (parseScaleFactor(args[1]) orelse return null) else sx;
        return DOMMatrixReadOnly.scaleMatrix(sx, sy, 1);
    }
    if (eq(name, "scaleX")) {
        if (argc != 1) return null;
        return DOMMatrixReadOnly.scaleMatrix(parseScaleFactor(args[0]) orelse return null, 1, 1);
    }
    if (eq(name, "scaleY")) {
        if (argc != 1) return null;
        return DOMMatrixReadOnly.scaleMatrix(1, parseScaleFactor(args[0]) orelse return null, 1);
    }
    if (eq(name, "scaleZ")) {
        if (argc != 1) return null;
        return DOMMatrixReadOnly.scaleMatrix(1, 1, parseScaleFactor(args[0]) orelse return null);
    }
    if (eq(name, "scale3d")) {
        if (argc != 3) return null;
        const sx = parseScaleFactor(args[0]) orelse return null;
        const sy = parseScaleFactor(args[1]) orelse return null;
        const sz = parseScaleFactor(args[2]) orelse return null;
        return DOMMatrixReadOnly.scaleMatrix(sx, sy, sz);
    }

    if (eq(name, "rotate") or eq(name, "rotateZ")) {
        if (argc != 1) return null;
        return DOMMatrixReadOnly.rotateZMatrix(parseAngleDeg(args[0]) orelse return null);
    }
    if (eq(name, "rotateX")) {
        if (argc != 1) return null;
        return DOMMatrixReadOnly.rotateXMatrix(parseAngleDeg(args[0]) orelse return null);
    }
    if (eq(name, "rotateY")) {
        if (argc != 1) return null;
        return DOMMatrixReadOnly.rotateYMatrix(parseAngleDeg(args[0]) orelse return null);
    }
    if (eq(name, "rotate3d")) {
        if (argc != 4) return null;
        const x = parseNumber(args[0]) orelse return null;
        const y = parseNumber(args[1]) orelse return null;
        const z = parseNumber(args[2]) orelse return null;
        const deg = parseAngleDeg(args[3]) orelse return null;
        return DOMMatrixReadOnly.axisAngleMatrix(x, y, z, deg);
    }

    if (eq(name, "skew")) {
        if (argc < 1 or argc > 2) return null;
        const ax = parseAngleDeg(args[0]) orelse return null;
        const ay = if (argc == 2) (parseAngleDeg(args[1]) orelse return null) else 0;
        return checkedMatrix(DOMMatrixReadOnly.skewMatrix(ax, ay));
    }
    if (eq(name, "skewX")) {
        if (argc != 1) return null;
        return checkedMatrix(DOMMatrixReadOnly.skewMatrix(parseAngleDeg(args[0]) orelse return null, 0));
    }
    if (eq(name, "skewY")) {
        if (argc != 1) return null;
        return checkedMatrix(DOMMatrixReadOnly.skewMatrix(0, parseAngleDeg(args[0]) orelse return null));
    }

    if (eq(name, "perspective")) {
        if (argc != 1) return null;
        if (isNoneKeyword(args[0])) return DOMMatrixReadOnly.identity();
        const d = lengths.toPx(args[0], null, .standards, ctx) orelse return null;
        if (!std.math.isFinite(d) or d < 0) return null;
        if (d == 0) return DOMMatrixReadOnly.identity();
        return perspectiveMatrix(@max(d, 1.0));
    }

    return null;
}

fn checkedMatrix(m: Mat4) ?Mat4 {
    for (m) |v| {
        if (!std.math.isFinite(v)) return null;
    }
    return m;
}

fn perspectiveMatrix(d: f64) Mat4 {
    var m = DOMMatrixReadOnly.identity();
    m[11] = -1.0 / d;
    return m;
}

fn aroundOrigin(m: Mat4, ox: f64, oy: f64, oz: f64) Mat4 {
    const pre = DOMMatrixReadOnly.translationMatrix(ox, oy, oz);
    const post = DOMMatrixReadOnly.translationMatrix(-ox, -oy, -oz);
    return DOMMatrixReadOnly.multiplyMatrix(DOMMatrixReadOnly.multiplyMatrix(pre, m), post);
}

fn parseNumber(raw: []const u8) ?f64 {
    const t = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (t.len == 0) return null;
    const v = std.fmt.parseFloat(f64, t) catch return null;
    return if (std.math.isFinite(v)) v else null;
}

fn parseScaleFactor(raw: []const u8) ?f64 {
    const parsed = units.parse(raw) catch return null;
    return switch (parsed.unit) {
        .none => parsed.value,
        .percentage => parsed.value / 100.0,
        else => null,
    };
}

fn parseAngleDeg(raw: []const u8) ?f64 {
    const parsed = units.parse(raw) catch return null;
    return switch (parsed.unit) {
        .deg => parsed.value,
        .rad => parsed.value * 180.0 / std.math.pi,
        .grad => parsed.value * 0.9,
        .turn => parsed.value * 360.0,
        .none => if (parsed.value == 0) 0 else null,
        else => null,
    };
}

fn splitCommaArgs(input: []const u8, out: [][]const u8) ?usize {
    var count: usize = 0;
    var start: usize = 0;
    var depth: usize = 0;
    for (input, 0..) |c, i| {
        switch (c) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return null;
                depth -= 1;
            },
            ',' => if (depth == 0) {
                const seg = std.mem.trim(u8, input[start..i], &std.ascii.whitespace);
                if (seg.len == 0 or count >= out.len) return null;
                out[count] = seg;
                count += 1;
                start = i + 1;
            },
            else => {},
        }
    }
    if (depth != 0) return null;
    const last = std.mem.trim(u8, input[start..], &std.ascii.whitespace);
    if (last.len == 0 or count >= out.len) return null;
    out[count] = last;
    return count + 1;
}

fn splitSpaceTokens(input: []const u8, out: [][]const u8) ?usize {
    var count: usize = 0;
    var idx: usize = 0;
    while (idx < input.len) {
        while (idx < input.len and std.ascii.isWhitespace(input[idx])) idx += 1;
        if (idx >= input.len) break;
        const start = idx;
        var depth: usize = 0;
        while (idx < input.len) : (idx += 1) {
            switch (input[idx]) {
                '(' => depth += 1,
                ')' => {
                    if (depth == 0) return null;
                    depth -= 1;
                },
                else => if (depth == 0 and std.ascii.isWhitespace(input[idx])) break,
            }
        }
        if (depth != 0 or count >= out.len) return null;
        out[count] = input[start..idx];
        count += 1;
    }
    return count;
}

fn rectToQuad(r: DOMRect.Data) [4]Vec4 {
    return .{
        .{ r.x, r.y, 0, 1 },
        .{ r.x + r.width, r.y, 0, 1 },
        .{ r.x + r.width, r.y + r.height, 0, 1 },
        .{ r.x, r.y + r.height, 0, 1 },
    };
}

fn transformVec4(m: Mat4, p: Vec4) Vec4 {
    return .{
        m[0] * p[0] + m[4] * p[1] + m[8] * p[2] + m[12] * p[3],
        m[1] * p[0] + m[5] * p[1] + m[9] * p[2] + m[13] * p[3],
        m[2] * p[0] + m[6] * p[1] + m[10] * p[2] + m[14] * p[3],
        m[3] * p[0] + m[7] * p[1] + m[11] * p[2] + m[15] * p[3],
    };
}

fn projectQuad(quad: [4]Vec4, m: Mat4) ?[4]Vec4 {
    const eps: f64 = 1e-6;
    var raw: [4]Vec4 = undefined;
    var any_front = false;
    var all_front = true;
    for (quad, 0..) |pt, i| {
        const tp = transformVec4(m, pt);
        raw[i] = tp;
        if (tp[3] > eps) {
            any_front = true;
        } else {
            all_front = false;
        }
    }
    if (!any_front) return null;

    if (all_front) {
        var out: [4]Vec4 = undefined;
        for (raw, 0..) |tp, i| {
            const inv_w = 1.0 / tp[3];
            out[i] = .{ tp[0] * inv_w, tp[1] * inv_w, 0, 1 };
        }
        return out;
    }

    return clipQuadAgainstNearPlaneBounds(raw, eps);
}

fn clipQuadAgainstNearPlaneBounds(raw: [4]Vec4, eps: f64) ?[4]Vec4 {
    var min_x: f64 = std.math.inf(f64);
    var max_x: f64 = -std.math.inf(f64);
    var min_y: f64 = std.math.inf(f64);
    var max_y: f64 = -std.math.inf(f64);
    for (0..4) |i| {
        const a = raw[i];
        const b = raw[(i + 1) % 4];
        const a_in = a[3] > eps;
        const b_in = b[3] > eps;
        if (a_in) {
            const px = a[0] / a[3];
            const py = a[1] / a[3];
            min_x = @min(min_x, px);
            max_x = @max(max_x, px);
            min_y = @min(min_y, py);
            max_y = @max(max_y, py);
        }
        if (a_in != b_in) {
            const t = (a[3] - eps) / (a[3] - b[3]);
            const ix = (a[0] + t * (b[0] - a[0])) / eps;
            const iy = (a[1] + t * (b[1] - a[1])) / eps;
            min_x = @min(min_x, ix);
            max_x = @max(max_x, ix);
            min_y = @min(min_y, iy);
            max_y = @max(max_y, iy);
        }
    }
    if (!std.math.isFinite(min_x) or !std.math.isFinite(max_x) or !std.math.isFinite(min_y) or !std.math.isFinite(max_y)) {
        return null;
    }
    return rectToQuad(.{
        .x = min_x,
        .y = min_y,
        .width = max_x - min_x,
        .height = max_y - min_y,
    });
}

fn quadBounds(quad: [4]Vec4) DOMRect.Data {
    var min_x = quad[0][0];
    var max_x = quad[0][0];
    var min_y = quad[0][1];
    var max_y = quad[0][1];
    for (quad[1..]) |pt| {
        min_x = @min(min_x, pt[0]);
        max_x = @max(max_x, pt[0]);
        min_y = @min(min_y, pt[1]);
        max_y = @max(max_y, pt[1]);
    }
    if (!std.math.isFinite(min_x) or !std.math.isFinite(max_x) or !std.math.isFinite(min_y) or !std.math.isFinite(max_y)) {
        return .{};
    }
    return .{
        .x = toBlinkFloat32(min_x),
        .y = toBlinkFloat32(min_y),
        .width = toBlinkFloat32(max_x - min_x),
        .height = toBlinkFloat32(max_y - min_y),
    };
}

// Match Blink's gfx::RectF single-precision DOMRect boundary so symmetric
// rotations produce identical x/y and width/height while preserving exact
// right - left === width in JS float64.
fn toBlinkFloat32(v: f64) f64 {
    const f: f32 = @floatCast(v);
    if (!std.math.isFinite(f)) return if (v == 0) 0 else v;
    return if (f == 0) 0 else @as(f64, f);
}

const testing = @import("../testing.zig");

fn evalString(frame: *Frame, alloc: Allocator, expression: [:0]const u8) ![]u8 {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    return try alloc.dupe(u8, try value.toStringSlice());
}

test "zenith.transform_rect: 2D rotate/scale/skew compound transform bounding box" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const make = (css) => {
        \\    const el = document.createElement('div');
        \\    el.style.cssText = 'position:absolute;left:100px;top:50px;width:100px;height:60px;' + css;
        \\    document.body.appendChild(el);
        \\    return el;
        \\  };
        \\
        \\  const sq = document.createElement('div');
        \\  sq.style.cssText = 'position:absolute;left:100px;top:50px;width:100px;height:100px;transform:rotate(45deg)';
        \\  document.body.appendChild(sq);
        \\  const r45 = sq.getBoundingClientRect();
        \\  const cr45 = sq.getClientRects()[0];
        \\  const want45 = 100 * Math.SQRT2;
        \\  if (!close(r45.width, want45) || !close(r45.height, want45)) return 'BAD_45:' + r45.width + ',' + r45.height;
        \\  if (!close(r45.x, 150 - want45 / 2) || !close(r45.y, 100 - want45 / 2)) return 'BAD_45_XY:' + r45.x + ',' + r45.y;
        \\  if (!close(cr45.width, r45.width) || !close(cr45.x, r45.x)) return 'BAD_CR45';
        \\
        \\  const r90 = make('transform:rotate(90deg)').getBoundingClientRect();
        \\  if (!close(r90.width, 60) || !close(r90.height, 100)) return 'BAD_90:' + r90.width + ',' + r90.height;
        \\  if (!close(r90.x, 120) || !close(r90.y, 30)) return 'BAD_90_XY:' + r90.x + ',' + r90.y;
        \\
        \\  const r30 = make('transform:rotate(30deg)').getBoundingClientRect();
        \\  const c30 = Math.cos(Math.PI / 6), s30 = Math.sin(Math.PI / 6);
        \\  if (!close(r30.width, 100 * c30 + 60 * s30) || !close(r30.height, 100 * s30 + 60 * c30)) return 'BAD_30';
        \\  const rTurn = make('transform:rotate(0.25turn)').getBoundingClientRect();
        \\  if (!close(rTurn.width, 60) || !close(rTurn.height, 100)) return 'BAD_TURN';
        \\  const rGrad = make('transform:rotate(100grad)').getBoundingClientRect();
        \\  if (!close(rGrad.width, 60) || !close(rGrad.height, 100)) return 'BAD_GRAD';
        \\  const rRad = make('transform:rotate(1.5707963267948966rad)').getBoundingClientRect();
        \\  if (!close(rRad.width, 60) || !close(rRad.height, 100)) return 'BAD_RAD';
        \\
        \\  const cmp = make('transform:scale(1.1) skewX(10deg) rotate(45deg)').getBoundingClientRect();
        \\  const t10 = Math.tan(10 * Math.PI / 180);
        \\  const cs = Math.SQRT1_2;
        \\  const m11 = 1.1 * (cs + t10 * cs), m12 = 1.1 * cs;
        \\  const m21 = 1.1 * (-cs + t10 * cs), m22 = 1.1 * cs;
        \\  const wantCmpW = Math.abs(m11) * 100 + Math.abs(m21) * 60;
        \\  const wantCmpH = Math.abs(m12) * 100 + Math.abs(m22) * 60;
        \\  if (!close(cmp.width, wantCmpW) || !close(cmp.height, wantCmpH)) {
        \\    return 'BAD_CMP:' + cmp.width + '!=' + wantCmpW + ',' + cmp.height + '!=' + wantCmpH;
        \\  }
        \\
        \\  const neg = make('transform-origin:0 0;transform:scale(-1, 2)').getBoundingClientRect();
        \\  if (!close(neg.x, 0) || !close(neg.width, 100) || !close(neg.y, 50) || !close(neg.height, 120)) return 'BAD_NEG';
        \\  const zero = make('transform:scale(0)').getBoundingClientRect();
        \\  if (!close(zero.x, 150) || !close(zero.y, 80) || !close(zero.width, 0) || !close(zero.height, 0)) return 'BAD_ZERO';
        \\
        \\  const skY = make('transform-origin:0 0;transform:skewY(45deg)').getBoundingClientRect();
        \\  if (!close(skY.width, 100) || !close(skY.height, 160)) return 'BAD_SKEWY:' + skY.width + ',' + skY.height;
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

test "zenith.transform_rect: translate units, calc, and no translateX double-application" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const parent = document.createElement('div');
        \\  parent.style.cssText = 'position:absolute;left:40px;top:20px;width:200px;height:100px;transform:translateX(30px)';
        \\  const child = document.createElement('div');
        \\  child.style.cssText = 'position:absolute;left:10px;top:15px;width:80px;height:40px;transform:translateX(20px)';
        \\  parent.appendChild(child);
        \\  document.body.appendChild(parent);
        \\
        \\  const pr = parent.getBoundingClientRect();
        \\  const cr = child.getBoundingClientRect();
        \\  if (!close(pr.x, 70) || !close(pr.y, 20)) return 'BAD_PARENT_TX:' + pr.x + ',' + pr.y;
        \\  if (!close(cr.x, 100) || !close(cr.y, 35)) return 'BAD_CHILD_TX:' + cr.x + ',' + cr.y;
        \\
        \\  child.style.transform = 'translate(50%, -25%)';
        \\  const pct = child.getBoundingClientRect();
        \\  if (!close(pct.x, 40 + 30 + 10 + 40) || !close(pct.y, 20 + 15 - 10)) return 'BAD_PCT:' + pct.x + ',' + pct.y;
        \\
        \\  child.style.transform = 'translate3d(calc(50% - 10px), 12px, 0)';
        \\  const calcR = child.getBoundingClientRect();
        \\  if (!close(calcR.x, 40 + 30 + 10 + 30) || !close(calcR.y, 20 + 15 + 12)) return 'BAD_CALC:' + calcR.x + ',' + calcR.y;
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

test "zenith.transform_rect: transform-origin, matrix3d, 3D rotations, perspective, flat vs preserve-3d" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const mk = (css) => {
        \\    const d = document.createElement('div');
        \\    d.style.cssText = 'position:absolute;left:100px;top:100px;width:80px;height:40px;' + css;
        \\    document.body.appendChild(d);
        \\    return d;
        \\  };
        \\
        \\  const tl = mk('transform-origin:top left;transform:scale(2)').getBoundingClientRect();
        \\  if (!close(tl.x, 100) || !close(tl.y, 100) || !close(tl.width, 160) || !close(tl.height, 80)) return 'BAD_TL';
        \\
        \\  const rb = mk('transform-origin:right bottom;transform:scale(2)').getBoundingClientRect();
        \\  if (!close(rb.x, 20) || !close(rb.y, 60) || !close(rb.width, 160) || !close(rb.height, 80)) return 'BAD_RB:' + rb.x + ',' + rb.y;
        \\
        \\  const p25 = mk('transform-origin:25% 75%;transform:scale(2)').getBoundingClientRect();
        \\  if (!close(p25.x, 80) || !close(p25.y, 70)) return 'BAD_P25:' + p25.x + ',' + p25.y;
        \\
        \\  const m2d = mk('transform-origin:0 0;transform:matrix(2, 0, 0, 3, 10, -5)').getBoundingClientRect();
        \\  if (!close(m2d.x, 110) || !close(m2d.y, 95) || !close(m2d.width, 160) || !close(m2d.height, 120)) return 'BAD_MAT2D';
        \\  const m3d = mk('transform-origin:0 0;transform:matrix3d(1,0,0,0, 0,1,0,0, 0,0,1,0, 15,25,0,1)').getBoundingClientRect();
        \\  if (!close(m3d.x, 115) || !close(m3d.y, 125) || !close(m3d.width, 80) || !close(m3d.height, 40)) return 'BAD_MAT3D';
        \\
        \\  const ry = mk('transform:rotateY(60deg)').getBoundingClientRect();
        \\  if (!close(ry.width, 40) || !close(ry.height, 40) || !close(ry.x, 120)) return 'BAD_RY:' + ry.width + ',' + ry.x;
        \\  const rx = mk('transform:rotateX(90deg)').getBoundingClientRect();
        \\  if (!close(rx.width, 80) || !close(rx.height, 0) || !close(rx.y, 120)) return 'BAD_RX:' + rx.height + ',' + rx.y;
        \\  const r3d = mk('transform:rotate3d(0, 0, 1, 90deg)').getBoundingClientRect();
        \\  if (!close(r3d.width, 40) || !close(r3d.height, 80)) return 'BAD_R3D';
        \\
        \\  const persp = mk('transform:perspective(200px) translateZ(100px)').getBoundingClientRect();
        \\  if (!close(persp.width, 160) || !close(persp.height, 80)) return 'BAD_PERSP:' + persp.width + ',' + persp.height;
        \\
        \\  const pStage = document.createElement('div');
        \\  pStage.style.cssText = 'position:absolute;left:0;top:0;width:200px;height:200px;perspective:200px;perspective-origin:0 0';
        \\  const pItem = document.createElement('div');
        \\  pItem.style.cssText = 'position:absolute;left:20px;top:10px;width:40px;height:20px;transform:translateZ(100px)';
        \\  pStage.appendChild(pItem);
        \\  document.body.appendChild(pStage);
        \\  const pir = pItem.getBoundingClientRect();
        \\  if (!close(pir.x, 40) || !close(pir.y, 20) || !close(pir.width, 80) || !close(pir.height, 40)) {
        \\    return 'BAD_ANC_PERSP:' + [pir.x, pir.y, pir.width, pir.height].join(',');
        \\  }
        \\
        \\  const indiv = mk('transform-origin:0 0;translate:10px 20px;rotate:90deg;scale:2 1').getBoundingClientRect();
        \\  if (!close(indiv.x, 70) || !close(indiv.y, 120) || !close(indiv.width, 40) || !close(indiv.height, 160)) {
        \\    return 'BAD_INDIV:' + [indiv.x, indiv.y, indiv.width, indiv.height].join(',');
        \\  }
        \\
        \\  const flatP = document.createElement('div');
        \\  flatP.style.cssText = 'position:absolute;left:0;top:0;width:100px;height:100px;transform:rotateY(60deg)';
        \\  const flatC = document.createElement('div');
        \\  flatC.style.cssText = 'width:100px;height:100px;transform:rotateY(-60deg)';
        \\  flatP.appendChild(flatC);
        \\  document.body.appendChild(flatP);
        \\  if (!close(flatC.getBoundingClientRect().width, 25)) return 'BAD_FLAT:' + flatC.getBoundingClientRect().width;
        \\  flatP.style.transformStyle = 'preserve-3d';
        \\  if (!close(flatC.getBoundingClientRect().width, 100)) return 'BAD_P3D:' + flatC.getBoundingClientRect().width;
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

test "zenith.transform_rect: stylesheet rules, ancestor cascading, Range text rects, and inline non-transformability" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const style = document.createElement('style');
        \\  style.textContent = `
        \\    :root { --rot: rotate(90deg); }
        \\    .parent-rot { position: absolute; left: 100px; top: 100px; width: 200px; height: 100px; transform-origin: 0 0; transform: var(--rot); }
        \\    .child-box { position: absolute; left: 20px; top: 10px; width: 40px; height: 20px; }
        \\    .scaled-sheet { position: absolute; left: 0; top: 0; width: 50px; height: 30px; -webkit-transform: scale(2); transform-origin: 0 0; }
        \\    .bad-tx { position: absolute; left: 10px; top: 10px; width: 50px; height: 20px; transform: translateX(30px) bogus(1); }
        \\  `;
        \\  document.head.appendChild(style);
        \\
        \\  const p = document.createElement('div');
        \\  p.className = 'parent-rot';
        \\  const c = document.createElement('div');
        \\  c.className = 'child-box';
        \\  p.appendChild(c);
        \\  document.body.appendChild(p);
        \\  const cr = c.getBoundingClientRect();
        \\  if (!close(cr.x, 70) || !close(cr.y, 120) || !close(cr.width, 20) || !close(cr.height, 40)) {
        \\    return 'BAD_CASCADE:' + [cr.x, cr.y, cr.width, cr.height].join(',');
        \\  }
        \\
        \\  const sp = document.createElement('div');
        \\  sp.style.cssText = 'position:absolute;left:0;top:0;width:100px;height:100px;transform-origin:0 0;transform:scale(2)';
        \\  const sc = document.createElement('div');
        \\  sc.style.cssText = 'position:absolute;left:10px;top:10px;width:20px;height:20px;transform:rotate(45deg)';
        \\  sp.appendChild(sc);
        \\  document.body.appendChild(sp);
        \\  const scr = sc.getBoundingClientRect();
        \\  const wantSide = 40 * Math.SQRT2;
        \\  if (!close(scr.width, wantSide) || !close(scr.height, wantSide)) return 'BAD_SC:' + scr.width;
        \\  if (!close(scr.x, 40 - wantSide / 2) || !close(scr.y, 40 - wantSide / 2)) return 'BAD_SC_XY:' + scr.x + ',' + scr.y;
        \\
        \\  const wk = document.createElement('div');
        \\  wk.className = 'scaled-sheet';
        \\  document.body.appendChild(wk);
        \\  if (!close(wk.getBoundingClientRect().width, 100)) return 'BAD_WEBKIT';
        \\  const bad = document.createElement('div');
        \\  bad.className = 'bad-tx';
        \\  document.body.appendChild(bad);
        \\  if (!close(bad.getBoundingClientRect().x, 10)) return 'BAD_INVALID:' + bad.getBoundingClientRect().x;
        \\
        \\  const txtDiv = document.createElement('div');
        \\  txtDiv.style.cssText = 'position:absolute;left:0;top:0;width:200px;height:40px;transform-origin:0 0;transform:rotate(90deg)';
        \\  txtDiv.textContent = 'Hello World';
        \\  document.body.appendChild(txtDiv);
        \\  const range = document.createRange();
        \\  range.selectNodeContents(txtDiv);
        \\  const rr = range.getBoundingClientRect();
        \\  const rcr = range.getClientRects()[0];
        \\  if (!(rr.height > rr.width && close(rr.height, rcr.height) && close(rr.width, rcr.width))) {
        \\    return 'BAD_RANGE:' + [rr.width, rr.height].join(',');
        \\  }
        \\
        \\  const plainSpan = document.createElement('span');
        \\  plainSpan.textContent = 'InlineText';
        \\  document.body.appendChild(plainSpan);
        \\  const beforeInline = plainSpan.getBoundingClientRect();
        \\  plainSpan.style.transform = 'rotate(90deg)';
        \\  const afterInline = plainSpan.getBoundingClientRect();
        \\  if (!close(beforeInline.width, afterInline.width) || !close(beforeInline.height, afterInline.height)) {
        \\    return 'INLINE_TRANSFORMED';
        \\  }
        \\  plainSpan.style.display = 'inline-block';
        \\  const inlineBlock = plainSpan.getBoundingClientRect();
        \\  if (!close(inlineBlock.height, beforeInline.width, 1.0)) {
        \\    return 'INLINE_BLOCK_NOT_TRANSFORMED:' + inlineBlock.height + '!=' + beforeInline.width;
        \\  }
        \\
        \\  const sym = document.createElement('div');
        \\  sym.style.cssText = 'position:absolute;left:0;top:0;width:100px;height:100px;transform:rotate(45deg)';
        \\  document.body.appendChild(sym);
        \\  const sr = sym.getClientRects()[0];
        \\  if (sr.x !== sr.y || sr.width !== sr.height || sr.right - sr.left !== sr.width || sr.bottom - sr.top !== sr.height) {
        \\    return 'BAD_SYM:' + [sr.x, sr.y, sr.width, sr.height].join(',');
        \\  }
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

test "zenith.transform_rect: individual rotate 4-token axis-angle order" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const mk = (css) => {
        \\    const d = document.createElement('div');
        \\    d.style.cssText = 'position:absolute;left:100px;top:100px;width:80px;height:40px;' + css;
        \\    document.body.appendChild(d);
        \\    return d.getBoundingClientRect();
        \\  };
        \\
        \\  const rz = mk('rotate:0 0 1 90deg');
        \\  if (!close(rz.width, 40) || !close(rz.height, 80) || !close(rz.x, 120) || !close(rz.y, 80)) {
        \\    return 'BAD_Z:' + [rz.x, rz.y, rz.width, rz.height].join(',');
        \\  }
        \\  const ry = mk('rotate:0 1 0 60deg');
        \\  if (!close(ry.width, 40) || !close(ry.height, 40) || !close(ry.x, 120) || !close(ry.y, 100)) {
        \\    return 'BAD_Y:' + [ry.x, ry.y, ry.width, ry.height].join(',');
        \\  }
        \\  const rx = mk('rotate:1 0 0 60deg');
        \\  if (!close(rx.width, 80) || !close(rx.height, 20) || !close(rx.x, 100) || !close(rx.y, 110)) {
        \\    return 'BAD_X:' + [rx.x, rx.y, rx.width, rx.height].join(',');
        \\  }
        \\  const rzLead = mk('rotate:90deg 0 0 1');
        \\  if (!close(rzLead.width, 40) || !close(rzLead.height, 80) || !close(rzLead.x, 120) || !close(rzLead.y, 80)) {
        \\    return 'BAD_Z_LEAD:' + [rzLead.x, rzLead.y, rzLead.width, rzLead.height].join(',');
        \\  }
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

test "zenith.transform_rect: stylesheet transform none !important overrides inline translateX" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const style = document.createElement('style');
        \\  style.textContent = `
        \\    .override-none { transform: none !important; }
        \\    .override-initial { transform: initial !important; }
        \\  `;
        \\  document.head.appendChild(style);
        \\
        \\  const el = document.createElement('div');
        \\  el.className = 'override-none';
        \\  el.style.cssText = 'position:absolute;left:100px;top:50px;width:80px;height:40px;transform:translateX(30px)';
        \\  document.body.appendChild(el);
        \\  if (!close(el.getBoundingClientRect().x, 100)) {
        \\    return 'BAD_SELF_NONE:' + el.getBoundingClientRect().x;
        \\  }
        \\
        \\  el.className = 'override-initial';
        \\  if (!close(el.getBoundingClientRect().x, 100)) {
        \\    return 'BAD_SELF_INITIAL:' + el.getBoundingClientRect().x;
        \\  }
        \\
        \\  const parent = document.createElement('div');
        \\  parent.className = 'override-none';
        \\  parent.style.cssText = 'position:absolute;left:100px;top:50px;width:200px;height:100px;transform:translateX(30px)';
        \\  const child = document.createElement('div');
        \\  child.style.cssText = 'position:absolute;left:10px;top:15px;width:80px;height:40px';
        \\  const flowChild = document.createElement('div');
        \\  flowChild.style.cssText = 'width:80px;height:40px';
        \\  parent.appendChild(flowChild);
        \\  parent.appendChild(child);
        \\  document.body.appendChild(parent);
        \\
        \\  if (!close(parent.getBoundingClientRect().x, 100)) {
        \\    return 'BAD_PARENT_NONE:' + parent.getBoundingClientRect().x;
        \\  }
        \\  if (!close(flowChild.getBoundingClientRect().x, 100)) {
        \\    return 'BAD_FLOW_CHILD:' + flowChild.getBoundingClientRect().x;
        \\  }
        \\  if (!close(child.getBoundingClientRect().x, 110)) {
        \\    return 'BAD_ABS_CHILD:' + child.getBoundingClientRect().x;
        \\  }
        \\
        \\  child.style.transform = 'translateX(20px)';
        \\  if (!close(child.getBoundingClientRect().x, 130)) {
        \\    return 'BAD_CHILD_TX:' + child.getBoundingClientRect().x;
        \\  }
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

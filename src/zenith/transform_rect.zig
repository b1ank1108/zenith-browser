const std = @import("std");

const Frame = @import("../browser/Frame.zig");
const layout = @import("../browser/layout.zig");
const StyleManager = @import("../browser/StyleManager.zig");
const properties = @import("../browser/css/properties.zig");
const lengths = @import("../browser/css/lengths.zig");
const units = @import("../browser/css/units.zig");
const DeclarationBlock = @import("../browser/css/DeclarationBlock.zig");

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

const FixedBoxSize = struct {
    w: f64,
    h: f64,

    fn resolveX(self: *const FixedBoxSize, raw: []const u8, ctx: LengthContext) ?f64 {
        return lengths.toPx(raw, self.w, .standards, ctx);
    }

    fn resolveY(self: *const FixedBoxSize, raw: []const u8, ctx: LengthContext) ?f64 {
        return lengths.toPx(raw, self.h, .standards, ctx);
    }
};

const LazyBoxSize = struct {
    el: *Element,
    owner: *Frame,
    w: ?f64 = null,
    h: ?f64 = null,

    fn width(self: *LazyBoxSize) f64 {
        if (self.w) |v| return v;
        const v = layout.boxWidth(self.el, self.owner);
        self.w = v;
        return v;
    }

    fn height(self: *LazyBoxSize) f64 {
        if (self.h) |v| return v;
        const v = layout.boxHeight(self.el, self.owner);
        self.h = v;
        return v;
    }

    fn resolveX(self: *LazyBoxSize, raw: []const u8, ctx: LengthContext) ?f64 {
        const base: ?f64 = if (std.mem.indexOfScalar(u8, raw, '%') != null) self.width() else null;
        return lengths.toPx(raw, base, .standards, ctx);
    }

    fn resolveY(self: *LazyBoxSize, raw: []const u8, ctx: LengthContext) ?f64 {
        const base: ?f64 = if (std.mem.indexOfScalar(u8, raw, '%') != null) self.height() else null;
        return lengths.toPx(raw, base, .standards, ctx);
    }
};

/// Returns whether a CSS declaration block contains any property that can
/// contribute to or override layout-folded translation.
pub fn blockHasTranslate(block: *const DeclarationBlock) bool {
    for (block.entries()) |*entry| {
        switch (entry._id) {
            .transform, .@"-webkit-transform", .translate, .all => return true,
            else => {},
        }
    }
    return false;
}

/// Resolves the X/Y translation folded into layout coordinates from both
/// standalone `translate` and `transform`/`-webkit-transform` (inline and
/// cascaded stylesheet rules), resolving percentage X/Y against border-box
/// width/height lazily.
pub fn layoutTranslate(el: *Element, frame: *Frame) layout.Origin {
    const owner = el.ownerFrame(frame) orelse return .{};
    const style_manager = &owner._style_manager;
    const has_rules = style_manager.hasTranslateRules();
    if (!el._flags.has_inline_style and !has_rules) return .{};
    if (!has_rules) {
        const inline_style = el.inlineStyle(owner) orelse return .{};
        if (!blockHasTranslate(inline_style.asCSSStyleDeclaration().declarationBlock())) return .{};
    }
    if (!isTransformable(style_manager, el)) return .{};

    var stack_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
    const scratch = fba.allocator();
    const ctx = LengthContext{ .owner = owner, .arena = scratch, .el = el, .style_manager = style_manager };
    var box_size: LazyBoxSize = .{ .el = el, .owner = owner };

    var out: layout.Origin = .{};
    if (resolvedPropertyFast(el, .translate, has_rules, style_manager, owner, scratch)) |v| {
        if (!isNoneKeyword(v)) {
            if (parseIndividualTranslate(v, &box_size, ctx)) |tm| {
                out.x += tm[12];
                out.y += tm[13];
            }
        }
    }

    fba.reset();
    const transform_val = resolvedPropertyFast(el, .transform, has_rules, style_manager, owner, scratch) orelse
        resolvedPropertyFast(el, .@"-webkit-transform", has_rules, style_manager, owner, scratch);
    if (transform_val) |v| {
        if (!isNoneKeyword(v)) {
            if (parseTransformListTranslate(v, &box_size, ctx)) |tr| {
                out.x += tr.x;
                out.y += tr.y;
            }
        }
    }

    if (!std.math.isFinite(out.x)) out.x = 0;
    if (!std.math.isFinite(out.y)) out.y = 0;
    return out;
}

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
        return raw_rect;
    }

    const untransformed = stripLayoutFoldedTranslate(box, raw_rect, owner, frame);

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

fn stripLayoutFoldedTranslate(box: *Element, raw_rect: DOMRect.Data, owner: *Frame, frame: *Frame) DOMRect.Data {
    const folded = layoutFoldedTranslate(box, owner, frame);
    return .{
        .x = raw_rect.x - folded.x,
        .y = raw_rect.y - folded.y,
        .width = raw_rect.width,
        .height = raw_rect.height,
    };
}

fn untransformedBoxRect(el: *Element, owner: *Frame, frame: *Frame) DOMRect.Data {
    const origin = el.clientOrigin(frame);
    const folded = layoutFoldedTranslate(el, owner, frame);
    return .{
        .x = origin.x - folded.x,
        .y = origin.y - folded.y,
        .width = el.boxAxis(frame, .width),
        .height = el.boxAxis(frame, .height),
    };
}

fn nextLayoutAncestor(cur: *Element, comptime axis: layout.Axis, owner: *Frame) ?*Element {
    const anchor = switch (axis) {
        .horizontal => layout.Anchor.horizontal(cur, owner),
        .vertical => layout.Anchor.vertical(cur, owner),
    };
    return if (anchor) |a| a.base else cur.asNode().flatTreeParentElement(owner);
}

fn layoutFoldedTranslate(el: *Element, owner: *Frame, frame: *Frame) layout.Origin {
    var out: layout.Origin = .{};
    var cur_x: ?*Element = el;
    var cur_y: ?*Element = el;
    while (cur_x != null or cur_y != null) {
        if (cur_x != null and cur_x == cur_y) {
            const cur = cur_x.?;
            const tr = layoutTranslate(cur, frame);
            out.x += tr.x;
            out.y += tr.y;
            cur_x = nextLayoutAncestor(cur, .horizontal, owner);
            cur_y = nextLayoutAncestor(cur, .vertical, owner);
        } else {
            if (cur_x) |cur| {
                out.x += layoutTranslate(cur, frame).x;
                cur_x = nextLayoutAncestor(cur, .horizontal, owner);
            }
            if (cur_y) |cur| {
                out.y += layoutTranslate(cur, frame).y;
                cur_y = nextLayoutAncestor(cur, .vertical, owner);
            }
        }
    }
    return out;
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

fn isResetKeyword(trimmed: []const u8) bool {
    return std.ascii.eqlIgnoreCase(trimmed, "initial") or
        std.ascii.eqlIgnoreCase(trimmed, "unset") or
        std.ascii.eqlIgnoreCase(trimmed, "revert") or
        std.ascii.eqlIgnoreCase(trimmed, "revert-layer");
}

fn containsVar(raw: []const u8) bool {
    if (raw.len < 4) return false;
    var i: usize = 0;
    while (i + 4 <= raw.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(raw[i .. i + 4], "var(")) return true;
    }
    return false;
}

fn resolvedPropertyFast(
    el: *Element,
    id: properties.Id,
    has_rules: bool,
    style_manager: *StyleManager,
    owner: *Frame,
    scratch: Allocator,
) ?[]const u8 {
    if (has_rules) {
        return resolvedProperty(el, id, true, style_manager, owner, scratch);
    }
    var current: ?*Element = el;
    while (current) |cur| {
        const inline_style = cur.inlineStyle(owner) orelse return null;
        const block = inline_style.asCSSStyleDeclaration().declarationBlock();
        if (block.find(.all) != null) {
            style_manager.markInlineTranslateVar();
            return resolvedProperty(cur, id, false, style_manager, owner, scratch);
        }
        const entry = block.find(id) orelse return null;
        const trimmed = std.mem.trim(u8, entry.value(), &std.ascii.whitespace);
        if (containsVar(trimmed)) {
            style_manager.markInlineTranslateVar();
            return resolvedProperty(cur, id, false, style_manager, owner, scratch);
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) {
            current = cur.asNode().flatTreeParentElement(owner);
            continue;
        }
        if (isResetKeyword(trimmed)) return null;
        return trimmed;
    }
    return null;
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
                if (isResetKeyword(trimmed)) return null;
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
    const box_size: FixedBoxSize = .{ .w = box_w, .h = box_h };
    var m = DOMMatrixReadOnly.identity();
    var any = false;

    // CSS Transforms Level 2 §2.2 composition order:
    // translate -> rotate -> scale -> transform
    if (resolvedProperty(el, .translate, has_rules, style_manager, owner, scratch)) |v| {
        if (!isNoneKeyword(v)) {
            if (parseIndividualTranslate(v, &box_size, ctx)) |tm| {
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

fn parseIndividualTranslate(raw: []const u8, box_size: anytype, ctx: LengthContext) ?Mat4 {
    var tokens: [4][]const u8 = undefined;
    const n = splitSpaceTokens(raw, &tokens) orelse return null;
    if (n < 1 or n > 3) return null;
    const tx = box_size.resolveX(tokens[0], ctx) orelse return null;
    const ty = if (n >= 2) (box_size.resolveY(tokens[1], ctx) orelse return null) else 0;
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

const TransformFnIter = struct {
    raw: []const u8,
    idx: usize = 0,

    const Item = struct { name: []const u8, args: []const u8 };

    fn next(self: *TransformFnIter) union(enum) { item: Item, done, invalid } {
        while (self.idx < self.raw.len and std.ascii.isWhitespace(self.raw[self.idx])) self.idx += 1;
        if (self.idx >= self.raw.len) return .done;

        const name_start = self.idx;
        while (self.idx < self.raw.len and (std.ascii.isAlphanumeric(self.raw[self.idx]) or self.raw[self.idx] == '-')) self.idx += 1;
        if (self.idx == name_start or self.idx >= self.raw.len or self.raw[self.idx] != '(') return .invalid;
        const name = self.raw[name_start..self.idx];
        self.idx += 1;

        const args_start = self.idx;
        var depth: usize = 1;
        while (self.idx < self.raw.len and depth > 0) : (self.idx += 1) {
            switch (self.raw[self.idx]) {
                '(' => depth += 1,
                ')' => depth -= 1,
                else => {},
            }
        }
        if (depth != 0) return .invalid;
        return .{ .item = .{ .name = name, .args = self.raw[args_start .. self.idx - 1] } };
    }
};

fn parseTransformList(raw: []const u8, box_w: f64, box_h: f64, ctx: LengthContext) ?Mat4 {
    const box_size: FixedBoxSize = .{ .w = box_w, .h = box_h };
    var iter: TransformFnIter = .{ .raw = raw };
    var acc = DOMMatrixReadOnly.identity();
    var count: usize = 0;

    while (true) {
        const item = switch (iter.next()) {
            .item => |it| it,
            .done => break,
            .invalid => return null,
        };
        const fn_m = parseTransformFunction(item.name, item.args, &box_size, ctx) orelse return null;
        acc = DOMMatrixReadOnly.multiplyMatrix(acc, fn_m);
        count += 1;
    }

    return if (count > 0) acc else null;
}

fn parseTransformListTranslate(raw: []const u8, box_size: *LazyBoxSize, ctx: LengthContext) ?layout.Origin {
    var iter: TransformFnIter = .{ .raw = raw };
    var acc: layout.Origin = .{};
    var count: usize = 0;

    while (true) {
        const item = switch (iter.next()) {
            .item => |it| it,
            .done => break,
            .invalid => return null,
        };
        const fn_m = parseTransformFunction(item.name, item.args, box_size, ctx) orelse return null;
        acc.x += fn_m[12];
        acc.y += fn_m[13];
        count += 1;
    }

    return if (count > 0) acc else null;
}

fn parseTransformFunction(name: []const u8, args_raw: []const u8, box_size: anytype, ctx: LengthContext) ?Mat4 {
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
        const tx = box_size.resolveX(args[0], ctx) orelse return null;
        const ty = if (argc == 2) (box_size.resolveY(args[1], ctx) orelse return null) else 0;
        return DOMMatrixReadOnly.translationMatrix(tx, ty, 0);
    }
    if (eq(name, "translateX")) {
        if (argc != 1) return null;
        const tx = box_size.resolveX(args[0], ctx) orelse return null;
        return DOMMatrixReadOnly.translationMatrix(tx, 0, 0);
    }
    if (eq(name, "translateY")) {
        if (argc != 1) return null;
        const ty = box_size.resolveY(args[0], ctx) orelse return null;
        return DOMMatrixReadOnly.translationMatrix(0, ty, 0);
    }
    if (eq(name, "translateZ")) {
        if (argc != 1) return null;
        const tz = lengths.toPx(args[0], null, .standards, ctx) orelse return null;
        return DOMMatrixReadOnly.translationMatrix(0, 0, tz);
    }
    if (eq(name, "translate3d")) {
        if (argc != 3) return null;
        const tx = box_size.resolveX(args[0], ctx) orelse return null;
        const ty = box_size.resolveY(args[1], ctx) orelse return null;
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

test {
    _ = @import("transform_rect_test.zig");
}

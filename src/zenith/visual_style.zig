const std = @import("std");

const Frame = @import("../browser/Frame.zig");
const RenderTree = @import("../browser/RenderTree.zig");
const StyleManager = @import("../browser/StyleManager.zig");
const page_layout = @import("../browser/layout.zig");
const color = @import("../browser/color.zig");
const properties = @import("../browser/css/properties.zig");
const lengths = @import("../browser/css/lengths.zig");

const Node = @import("../browser/webapi/Node.zig");
const Document = @import("../browser/webapi/Document.zig");
const Element = @import("../browser/webapi/Element.zig");

const canvas_ffi = @import("canvas_ffi.zig");

const Allocator = std.mem.Allocator;

pub const TEXT_ALIGN_LEFT: u8 = 0;
pub const TEXT_ALIGN_CENTER: u8 = 1;
pub const TEXT_ALIGN_RIGHT: u8 = 2;

pub const DEFAULT_TEXT_COLOR: color.RGBA = .{ .r = 0x1f, .g = 0x1f, .b = 0x1f, .a = 0xff };

pub const CanvasBackground = struct {
    color: u32 = 0,
    source: ?*Element = null,
};

pub const Inherited = struct {
    color: color.RGBA = DEFAULT_TEXT_COLOR,
    has_author_color: bool = false,
    link_color_overridden: bool = false,
    opacity: f32 = 1.0,
    own_opacity: f32 = 1.0,
    text_align: u8 = TEXT_ALIGN_LEFT,
    css_bold: ?bool = null,
    css_italic: ?bool = null,
    suppress_link_underline: bool = false,
    css_underline: bool = false,
    css_strike: bool = false,

    pub fn isBold(self: Inherited) bool {
        return self.css_bold orelse false;
    }

    pub fn isItalic(self: Inherited) bool {
        return self.css_italic orelse false;
    }
};

pub const SpanStyle = struct {
    flags: u32,
    color: u32,
};

pub const BoxVisual = struct {
    bg_color: u32 = 0,
    border_radius: f32 = 0,
    border_width: [4]f32 = .{ 0, 0, 0, 0 },
    border_color: [4]u32 = .{ 0, 0, 0, 0 },
    pad_top: f32 = 0,
    pad_right: f32 = 0,
    pad_bottom: f32 = 0,
    pad_left: f32 = 0,
    opacity: f32 = 1.0,
    text_align: u8 = TEXT_ALIGN_LEFT,
};

pub const ContextKey = struct {
    level: i64,
    dom_index: u32,
};

pub const PaintKey = struct {
    contexts: []const ContextKey = &.{},
    level: i64 = -1,
    anchor_dom_index: u32 = 0,
    dom_index: u32 = 0,
};

pub const StackingState = struct {
    contexts: []const ContextKey = &.{},
    anchor_dom_index: u32 = 0,
    is_positioned_anchor: bool = false,
};

pub const StackingStep = struct {
    state: StackingState,
    key: PaintKey,
    non_trivial: bool,
};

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

pub fn packArgb(c: color.RGBA) u32 {
    if (c.a == 0) return 0;
    return (@as(u32, c.a) << 24) | (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | @as(u32, c.b);
}

fn scaleAlphaByte(a: u8, factor: f32) u8 {
    if (a == 0 or !(factor > 0.0)) return 0;
    if (factor >= 1.0) return a;
    const scaled = @round(@as(f32, @floatFromInt(a)) * factor);
    return @intFromFloat(std.math.clamp(scaled, 0.0, 255.0));
}

fn scaleRgbWithAlpha(rgb: u32, factor: f32) u32 {
    const base_a: u8 = blk: {
        const a: u8 = @intCast((rgb >> 24) & 0xff);
        break :blk if (a == 0) 0xff else a;
    };
    const eff_a = scaleAlphaByte(base_a, factor);
    if (eff_a == 0) return 0;
    return (@as(u32, eff_a) << 24) | (rgb & 0x00ff_ffff);
}

fn finiteNonNeg(value: f64) f32 {
    const v: f32 = @floatCast(value);
    if (!std.math.isFinite(v) or v <= 0) return 0;
    return v;
}

fn canvasBgFrom(el: *Element, inh: Inherited, owner: *Frame, scratch: Allocator) ?CanvasBackground {
    const bg = resolvedBackgroundColor(el, inh.color, owner, scratch) orelse return null;
    const eff_a = scaleAlphaByte(bg.a, inh.opacity);
    if (eff_a == 0) return null;
    return .{
        .color = packArgb(.{ .r = bg.r, .g = bg.g, .b = bg.b, .a = eff_a }),
        .source = el,
    };
}

/// Propagates the document root (`<html>`) or `<body>` background-color to the
/// canvas per CSS Backgrounds & Borders Level 3 §2.11.2, returning both the
/// packed canvas ARGB and the element whose box background should be skipped to
/// avoid double-blending alpha backgrounds.
pub fn resolveCanvasBackground(state: RenderTree.State, frame: *Frame) CanvasBackground {
    const doc = state.root.is(Document) orelse return .{};
    const root_el = doc.getDocumentElement() orelse return .{};
    const owner = root_el.ownerFrame(frame) orelse frame;
    const style_manager = &owner._style_manager;
    if (style_manager.hasDisplayNone(root_el)) return .{};

    var stack_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);

    const root_inh = stepInherited(.{}, root_el, root_el.getTag(), owner);
    if (canvasBgFrom(root_el, root_inh, owner, fba.allocator())) |bg| return bg;

    var child = root_el.asNode().firstChild();
    while (child) |node| : (child = node.nextSibling()) {
        const el = node.is(Element) orelse continue;
        if (el.getTag() != .body) continue;
        if (style_manager.hasDisplayNone(el)) return .{};
        fba.reset();
        const body_inh = stepInherited(root_inh, el, .body, owner);
        return canvasBgFrom(el, body_inh, owner, fba.allocator()) orelse .{};
    }
    return .{};
}

/// Computes the inherited visual state entering `root` from its ancestors (for
/// element-scoped screenshots).
pub fn initialInherited(root: *Node, frame: *Frame) Inherited {
    if (root._type == .document or root._type == .document_fragment) return .{};
    var chain: [64]*Element = undefined;
    var len: usize = 0;
    var cur = root.flatTreeParentElement(frame);
    while (cur) |el| : (cur = el.asNode().flatTreeParentElement(frame)) {
        if (len < chain.len) {
            chain[len] = el;
            len += 1;
        }
    }
    var state: Inherited = .{};
    var i = len;
    while (i > 0) {
        i -= 1;
        const el = chain[i];
        const owner = el.ownerFrame(frame) orelse frame;
        state = stepInherited(state, el, el.getTag(), owner);
    }
    return state;
}

/// Steps inherited visual state (`color`, `opacity`, `text-align`, `font-weight`,
/// `font-style`, `text-decoration`) from `parent` to child element `el`.
pub fn stepInherited(parent: Inherited, el: *Element, tag: Element.Tag, owner: *Frame) Inherited {
    var out = parent;
    const is_link = tag == .a and el.getAttributeInterned("href") != null;
    if (is_link) {
        out.color = .{ .r = 0x1a, .g = 0x0d, .b = 0xab, .a = 0xff };
        out.link_color_overridden = false;
        out.suppress_link_underline = false;
    }

    const tag_bold = switch (tag) {
        .b, .strong, .th, .h1, .h2, .h3, .h4, .h5, .h6 => true,
        else => false,
    };
    const tag_italic = switch (tag) {
        .i, .em, .dfn => true,
        else => false,
    };
    const tag_center = tag == .center or tag == .button;

    const style_manager = &owner._style_manager;
    const has_rules = style_manager.unsynced or style_manager.cascade.sourceCount() > 0;
    if (!el._flags.has_inline_style and !has_rules) {
        if (tag_bold) out.css_bold = true;
        if (tag_italic) out.css_italic = true;
        if (tag_center) out.text_align = TEXT_ALIGN_CENTER;
        out.own_opacity = 1.0;
        return out;
    }

    var stack_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);

    if (style_manager.cascadedValue(fba.allocator(), el, .color)) |raw| {
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit") or std.ascii.eqlIgnoreCase(trimmed, "unset") or std.ascii.eqlIgnoreCase(trimmed, "currentcolor")) {
            if (parent.has_author_color) {
                out.color = parent.color;
                out.has_author_color = true;
                out.link_color_overridden = true;
            } else if (is_link and std.ascii.eqlIgnoreCase(trimmed, "inherit")) {
                out.color = DEFAULT_TEXT_COLOR;
                out.has_author_color = true;
                out.link_color_overridden = true;
            }
        } else if (isInitialKeyword(trimmed)) {
            out.color = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
            out.has_author_color = true;
            out.link_color_overridden = true;
        } else if (parseColor(trimmed, parent.color, fba.allocator())) |parsed| {
            out.color = parsed;
            out.has_author_color = true;
            out.link_color_overridden = true;
        }
    }

    fba.reset();
    var own_opacity: f32 = 1.0;
    if (style_manager.cascadedValue(fba.allocator(), el, .opacity)) |raw| {
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) {
            own_opacity = parent.own_opacity;
        } else if (isResetNonInheritedKeyword(trimmed)) {
            own_opacity = 1.0;
        } else if (parseOpacity(trimmed)) |op| {
            own_opacity = op;
        }
    }
    out.own_opacity = own_opacity;
    out.opacity = std.math.clamp(parent.opacity * own_opacity, 0.0, 1.0);

    fba.reset();
    if (style_manager.cascadedValue(fba.allocator(), el, .@"text-align")) |raw| {
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit") or std.ascii.eqlIgnoreCase(trimmed, "unset")) {
            out.text_align = parent.text_align;
        } else if (isInitialKeyword(trimmed)) {
            out.text_align = TEXT_ALIGN_LEFT;
        } else if (parseTextAlign(trimmed)) |align_val| {
            out.text_align = align_val;
        } else if (tag_center) {
            out.text_align = TEXT_ALIGN_CENTER;
        }
    } else if (tag_center) {
        out.text_align = TEXT_ALIGN_CENTER;
    }

    fba.reset();
    if (style_manager.cascadedValue(fba.allocator(), el, .@"font-weight")) |raw| {
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit") or std.ascii.eqlIgnoreCase(trimmed, "unset")) {
            out.css_bold = parent.css_bold;
        } else if (isInitialKeyword(trimmed)) {
            out.css_bold = false;
        } else if (parseFontWeightBold(trimmed)) |b| {
            out.css_bold = b;
        } else if (tag_bold) {
            out.css_bold = true;
        }
    } else if (tag_bold) {
        out.css_bold = true;
    }

    fba.reset();
    if (style_manager.cascadedValue(fba.allocator(), el, .@"font-style")) |raw| {
        const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(trimmed, "inherit") or std.ascii.eqlIgnoreCase(trimmed, "unset")) {
            out.css_italic = parent.css_italic;
        } else if (isInitialKeyword(trimmed)) {
            out.css_italic = false;
        } else if (parseFontStyleItalic(trimmed)) |it| {
            out.css_italic = it;
        } else if (tag_italic) {
            out.css_italic = true;
        }
    } else if (tag_italic) {
        out.css_italic = true;
    }

    fba.reset();
    const deco_raw = style_manager.cascadedValue(fba.allocator(), el, .@"text-decoration-line") orelse
        style_manager.cascadedValue(fba.allocator(), el, .@"text-decoration");
    if (deco_raw) |raw| {
        applyTextDecoration(&out, raw, is_link);
    }

    return out;
}

pub fn resolveSpanStyle(
    inherited: Inherited,
    box_opacity: f32,
    in_link: bool,
    in_mono: bool,
    hidden: bool,
    link_color: u32,
    span_bold: u32,
    span_italic: u32,
    span_underline: u32,
    span_mono: u32,
    span_strike: u32,
    span_has_color: u32,
    span_hidden: u32,
) SpanStyle {
    var flags: u32 = 0;
    if (inherited.isBold()) flags |= span_bold;
    if (inherited.isItalic()) flags |= span_italic;
    if ((in_link and !inherited.suppress_link_underline) or inherited.css_underline) flags |= span_underline;
    if (inherited.css_strike) flags |= span_strike;
    if (in_mono) flags |= span_mono;
    if (hidden) flags |= span_hidden;

    const rel_op: f32 = if (box_opacity > 0.0) std.math.clamp(inherited.opacity / box_opacity, 0.0, 1.0) else 0.0;
    var span_color: u32 = 0;
    if (!(rel_op > 0.0)) {
        flags |= span_hidden;
    } else if (in_link and !inherited.link_color_overridden) {
        flags |= span_has_color;
        span_color = if (rel_op < 1.0) scaleRgbWithAlpha(link_color, rel_op) else link_color;
    } else if (inherited.has_author_color) {
        const eff_a = scaleAlphaByte(inherited.color.a, rel_op);
        if (eff_a == 0) {
            flags |= span_hidden;
        } else {
            flags |= span_has_color;
            span_color = packArgb(.{ .r = inherited.color.r, .g = inherited.color.g, .b = inherited.color.b, .a = eff_a });
        }
    } else if (rel_op < 1.0) {
        const eff_a = scaleAlphaByte(DEFAULT_TEXT_COLOR.a, rel_op);
        if (eff_a == 0) {
            flags |= span_hidden;
        } else {
            flags |= span_has_color;
            span_color = packArgb(.{ .r = DEFAULT_TEXT_COLOR.r, .g = DEFAULT_TEXT_COLOR.g, .b = DEFAULT_TEXT_COLOR.b, .a = eff_a });
        }
    }

    return .{ .flags = flags, .color = span_color };
}

/// Resolves per-box visual style (`background-color`, `border-*`, `border-radius`,
/// `padding-*`, `opacity`, `text-align`) for an element that owns an `LpBox`.
pub fn resolveBoxVisual(
    el: *Element,
    width: f32,
    height: f32,
    inherited: Inherited,
    canvas_bg_source: ?*Element,
    hidden: bool,
    owner: *Frame,
) BoxVisual {
    var out: BoxVisual = .{
        .opacity = inherited.opacity,
        .text_align = inherited.text_align,
    };

    const style_manager = &owner._style_manager;
    const has_rules = style_manager.unsynced or style_manager.cascade.sourceCount() > 0;
    if (!el._flags.has_inline_style and !has_rules) {
        return out;
    }

    const pads = style_manager.paddingSides(el);
    var cb_w: ?f64 = null;
    inline for (.{ "pad_top", "pad_right", "pad_bottom", "pad_left" }, 0..) |field, i| {
        const p = pads[i];
        if (p.fraction != 0) {
            const w = cb_w orelse blk: {
                const cw = page_layout.containingBlockWidth(el, owner);
                cb_w = cw;
                break :blk cw;
            };
            @field(out, field) = finiteNonNeg(p.of(w));
        } else if (p.px != 0) {
            @field(out, field) = finiteNonNeg(p.px);
        }
    }

    if (hidden) {
        return out;
    }

    var stack_buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);

    if (el != canvas_bg_source) {
        if (resolvedBackgroundColor(el, inherited.color, owner, fba.allocator())) |bg| {
            out.bg_color = packArgb(bg);
        }
    }

    const SideProps = struct { style: properties.Id, width: properties.Id, color: properties.Id };
    const sides = [4]SideProps{
        .{ .style = .@"border-top-style", .width = .@"border-top-width", .color = .@"border-top-color" },
        .{ .style = .@"border-right-style", .width = .@"border-right-width", .color = .@"border-right-color" },
        .{ .style = .@"border-bottom-style", .width = .@"border-bottom-width", .color = .@"border-bottom-color" },
        .{ .style = .@"border-left-style", .width = .@"border-left-width", .color = .@"border-left-color" },
    };
    for (sides, 0..) |side, i| {
        fba.reset();
        const bstyle = resolvedInheritedOrOwn(el, side.style, owner, fba.allocator()) orelse continue;
        if (!isVisibleBorderStyle(bstyle)) continue;

        fba.reset();
        const ctx: LengthContext = .{
            .owner = owner,
            .arena = fba.allocator(),
            .el = el,
            .style_manager = style_manager,
        };
        const bw = resolveBorderWidth(el, side.width, ctx, owner, fba.allocator());
        if (!(bw > 0)) continue;

        fba.reset();
        const bcol = resolveBorderColor(el, side.color, inherited.color, owner, fba.allocator());
        const packed_col = packArgb(bcol);
        if (packed_col == 0) continue;

        out.border_width[i] = bw;
        out.border_color[i] = packed_col;
    }

    fba.reset();
    const radius_ctx: LengthContext = .{
        .owner = owner,
        .arena = fba.allocator(),
        .el = el,
        .style_manager = style_manager,
    };
    out.border_radius = resolveBorderRadius(el, width, height, radius_ctx, owner, fba.allocator());
    return out;
}

/// Computes the CSS 2.1 Appendix E stacking state and total-order `PaintKey`
/// for `el`, combining `StyleManager.hitFacts`/`zIndex` with `opacity < 1`
/// stacking context creation and flex/grid item `z-index`.
pub fn stepStacking(
    arena: Allocator,
    above: StackingState,
    el: *Element,
    facts: StyleManager.HitFacts,
    own_opacity: f32,
    dom_index: u32,
    style_manager: *StyleManager,
) Allocator.Error!StackingStep {
    const is_doc_root = if (el.asNode().parentNode()) |p| p._type == .document else false;
    if (is_doc_root) {
        return .{
            .state = .{},
            .key = .{
                .contexts = &.{},
                .level = std.math.minInt(i64),
                .anchor_dom_index = 0,
                .dom_index = dom_index,
            },
            .non_trivial = false,
        };
    }

    const is_flex_or_grid_item = if (style_manager.boxParent(el)) |p| switch (style_manager.display(p)) {
        .flex, .grid => true,
        .none, .other => false,
    } else false;
    const z_applies = facts.positioned() or (!facts.contents and is_flex_or_grid_item);
    const z: StyleManager.ZIndex = if (z_applies) style_manager.zIndex(el) else .auto;
    const creates_context = !facts.contents and (z != .auto or own_opacity < 1.0);

    if (creates_context) {
        const ctx_level: i64 = if (z != .auto) 2 * @as(i64, @backingInt(z)) else 0;
        const contexts = try arena.alloc(ContextKey, above.contexts.len + 1);
        @memcpy(contexts[0..above.contexts.len], above.contexts);
        contexts[above.contexts.len] = .{ .level = ctx_level, .dom_index = dom_index };
        return .{
            .state = .{
                .contexts = contexts,
                .anchor_dom_index = 0,
                .is_positioned_anchor = false,
            },
            .key = .{
                .contexts = contexts,
                .level = std.math.minInt(i64),
                .anchor_dom_index = 0,
                .dom_index = dom_index,
            },
            .non_trivial = true,
        };
    }

    if (facts.positioned()) {
        return .{
            .state = .{
                .contexts = above.contexts,
                .anchor_dom_index = dom_index,
                .is_positioned_anchor = true,
            },
            .key = .{
                .contexts = above.contexts,
                .level = 0,
                .anchor_dom_index = dom_index,
                .dom_index = dom_index,
            },
            .non_trivial = true,
        };
    }

    return .{
        .state = .{
            .contexts = above.contexts,
            .anchor_dom_index = above.anchor_dom_index,
            .is_positioned_anchor = above.is_positioned_anchor,
        },
        .key = .{
            .contexts = above.contexts,
            .level = if (above.is_positioned_anchor) 0 else -1,
            .anchor_dom_index = above.anchor_dom_index,
            .dom_index = dom_index,
        },
        .non_trivial = false,
    };
}

/// PaintKey for an anonymous text box emitted inside an already-open box's
/// stacking context.
pub fn anonymousBoxKey(state: StackingState, dom_index: u32) PaintKey {
    return .{
        .contexts = state.contexts,
        .level = if (state.is_positioned_anchor) 0 else -1,
        .anchor_dom_index = state.anchor_dom_index,
        .dom_index = dom_index,
    };
}

/// Stably sorts `boxes` in place according to their finalized `keys` (bottom-most
/// painted first, topmost painted last).
pub fn sortBoxes(comptime BoxT: type, arena: Allocator, boxes: []BoxT, keys: []const PaintKey) Allocator.Error!void {
    std.debug.assert(boxes.len == keys.len);
    if (boxes.len <= 1) return;

    const order = try arena.alloc(usize, boxes.len);
    for (order, 0..) |*slot, i| slot.* = i;
    std.sort.block(usize, order, keys, indexLessThan);

    var changed = false;
    for (order, 0..) |src, dst| {
        if (src != dst) {
            changed = true;
            break;
        }
    }
    if (!changed) return;

    const copy = try arena.dupe(BoxT, boxes);
    for (order, 0..) |src, dst| {
        boxes[dst] = copy[src];
    }
}

fn indexLessThan(keys: []const PaintKey, a_idx: usize, b_idx: usize) bool {
    return compareKeys(keys[a_idx], keys[b_idx]) == .lt;
}

fn compareKeys(a: PaintKey, b: PaintKey) std.math.Order {
    var i: usize = 0;
    while (true) : (i += 1) {
        const a_has = i < a.contexts.len;
        const b_has = i < b.contexts.len;
        const a_level = if (a_has) a.contexts[i].level else a.level;
        const b_level = if (b_has) b.contexts[i].level else b.level;
        if (a_level != b_level) {
            return std.math.order(a_level, b_level);
        }
        if (a_has and b_has) {
            if (a.contexts[i].dom_index != b.contexts[i].dom_index) {
                return std.math.order(a.contexts[i].dom_index, b.contexts[i].dom_index);
            }
            continue;
        }
        const a_group: u32 = if (a_has) a.contexts[i].dom_index else a.anchor_dom_index;
        const b_group: u32 = if (b_has) b.contexts[i].dom_index else b.anchor_dom_index;
        if (a_group != b_group) {
            return std.math.order(a_group, b_group);
        }
        return std.math.order(a.dom_index, b.dom_index);
    }
}

// ---------------------------------------------------------------------------
// CSS value parsers

fn isInitialKeyword(trimmed: []const u8) bool {
    return std.ascii.eqlIgnoreCase(trimmed, "initial") or
        std.ascii.eqlIgnoreCase(trimmed, "revert") or
        std.ascii.eqlIgnoreCase(trimmed, "revert-layer");
}

fn isResetNonInheritedKeyword(trimmed: []const u8) bool {
    return std.ascii.eqlIgnoreCase(trimmed, "initial") or
        std.ascii.eqlIgnoreCase(trimmed, "unset") or
        std.ascii.eqlIgnoreCase(trimmed, "revert") or
        std.ascii.eqlIgnoreCase(trimmed, "revert-layer");
}

fn resolvedInheritedOrOwn(el: *Element, id: properties.Id, owner: *Frame, scratch: Allocator) ?[]const u8 {
    const style_manager = &owner._style_manager;
    const has_rules = style_manager.unsynced or style_manager.cascade.sourceCount() > 0;
    var cur_opt: ?*Element = el;
    while (cur_opt) |cur| {
        if (cur._flags.has_inline_style or has_rules) {
            if (style_manager.cascadedValue(scratch, cur, id)) |raw| {
                const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
                if (std.ascii.eqlIgnoreCase(trimmed, "inherit")) {
                    cur_opt = cur.asNode().flatTreeParentElement(owner);
                    continue;
                }
                if (isResetNonInheritedKeyword(trimmed)) return null;
                return trimmed;
            }
        }
        return null;
    }
    return null;
}

fn resolvedBackgroundColor(el: *Element, current_color: color.RGBA, owner: *Frame, scratch: Allocator) ?color.RGBA {
    const raw = resolvedInheritedOrOwn(el, .@"background-color", owner, scratch) orelse return null;
    return parseColor(raw, current_color, scratch);
}

pub fn parseColor(raw: []const u8, current_color: color.RGBA, scratch: Allocator) ?color.RGBA {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "currentcolor")) return current_color;
    if (std.ascii.eqlIgnoreCase(trimmed, "transparent")) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    if (canvas_ffi.parseCssColor(trimmed)) |rgba| {
        return rgba;
    }

    const parsed = color.parse(scratch, trimmed) catch return null;
    const val = switch (parsed) {
        .value => |v| v,
        .invalid, .unsupported => return null,
    };
    var aw: std.Io.Writer.Allocating = .init(scratch);
    val.writeComputed(&aw.writer) catch return null;
    const computed = aw.written();
    if (canvas_ffi.parseCssColor(computed)) |rgba| {
        return rgba;
    }
    return parseColorSrgbFn(computed);
}

fn parseColorSrgbFn(raw: []const u8) ?color.RGBA {
    const prefix = "color(srgb ";
    if (!std.ascii.startsWithIgnoreCase(raw, prefix) or raw[raw.len - 1] != ')') return null;
    const inner = std.mem.trim(u8, raw[prefix.len .. raw.len - 1], &std.ascii.whitespace);
    const slash = std.mem.indexOfScalar(u8, inner, '/');
    const rgb_part = std.mem.trim(u8, if (slash) |s| inner[0..s] else inner, &std.ascii.whitespace);
    var it = std.mem.tokenizeAny(u8, rgb_part, &std.ascii.whitespace);
    var ch: [3]u8 = undefined;
    for (&ch) |*out| {
        const tok = it.next() orelse return null;
        if (std.ascii.eqlIgnoreCase(tok, "none")) {
            out.* = 0;
            continue;
        }
        const f = std.fmt.parseFloat(f64, tok) catch return null;
        if (!std.math.isFinite(f)) return null;
        out.* = @intFromFloat(@round(std.math.clamp(f, 0.0, 1.0) * 255.0));
    }
    if (it.next() != null) return null;
    var alpha: u8 = 255;
    if (slash) |s| {
        const a_tok = std.mem.trim(u8, inner[s + 1 ..], &std.ascii.whitespace);
        if (std.ascii.eqlIgnoreCase(a_tok, "none")) {
            alpha = 0;
        } else {
            const f = std.fmt.parseFloat(f64, a_tok) catch return null;
            if (!std.math.isFinite(f)) return null;
            alpha = @intFromFloat(@round(std.math.clamp(f, 0.0, 1.0) * 255.0));
        }
    }
    return .{ .r = ch[0], .g = ch[1], .b = ch[2], .a = alpha };
}

pub fn parseOpacity(raw: []const u8) ?f32 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    if (trimmed[trimmed.len - 1] == '%') {
        const p = std.fmt.parseFloat(f64, trimmed[0 .. trimmed.len - 1]) catch return null;
        if (!std.math.isFinite(p)) return null;
        return @floatCast(std.math.clamp(p / 100.0, 0.0, 1.0));
    }
    const v = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(v)) return null;
    return @floatCast(std.math.clamp(v, 0.0, 1.0));
}

pub fn parseTextAlign(raw: []const u8) ?u8 {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (std.ascii.eqlIgnoreCase(trimmed, "left") or
        std.ascii.eqlIgnoreCase(trimmed, "start") or
        std.ascii.eqlIgnoreCase(trimmed, "-webkit-left") or
        std.ascii.eqlIgnoreCase(trimmed, "justify"))
    {
        return TEXT_ALIGN_LEFT;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "center") or
        std.ascii.eqlIgnoreCase(trimmed, "-webkit-center"))
    {
        return TEXT_ALIGN_CENTER;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "right") or
        std.ascii.eqlIgnoreCase(trimmed, "end") or
        std.ascii.eqlIgnoreCase(trimmed, "-webkit-right"))
    {
        return TEXT_ALIGN_RIGHT;
    }
    return null;
}

fn parseFontWeightBold(raw: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(raw, "bold") or std.ascii.eqlIgnoreCase(raw, "bolder")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "normal") or std.ascii.eqlIgnoreCase(raw, "lighter")) return false;
    const n = std.fmt.parseFloat(f64, raw) catch return null;
    if (!std.math.isFinite(n) or n < 1 or n > 1000) return null;
    return n >= 600.0;
}

fn parseFontStyleItalic(raw: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(raw, "normal")) return false;
    if (std.ascii.eqlIgnoreCase(raw, "italic")) return true;
    if (std.ascii.startsWithIgnoreCase(raw, "oblique")) return true;
    return null;
}

fn applyTextDecoration(out: *Inherited, raw: []const u8, is_link: bool) void {
    var saw_none = false;
    var saw_underline = false;
    var saw_strike = false;
    var it = std.mem.tokenizeAny(u8, raw, &std.ascii.whitespace);
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "none")) {
            saw_none = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "underline")) {
            saw_underline = true;
        } else if (std.ascii.eqlIgnoreCase(tok, "line-through")) {
            saw_strike = true;
        }
    }
    if (saw_underline) {
        out.css_underline = true;
        out.suppress_link_underline = false;
    } else if (saw_none and is_link) {
        out.suppress_link_underline = true;
    }
    if (saw_strike) {
        out.css_strike = true;
    }
}

fn isVisibleBorderStyle(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (trimmed.len == 0 or lengths.isNoLine(trimmed)) return false;
    for ([_][]const u8{ "solid", "dashed", "dotted", "double", "groove", "ridge", "inset", "outset" }) |kw| {
        if (std.ascii.eqlIgnoreCase(trimmed, kw)) return true;
    }
    return false;
}

fn resolveBorderWidth(el: *Element, id: properties.Id, ctx: LengthContext, owner: *Frame, scratch: Allocator) f32 {
    const raw = resolvedInheritedOrOwn(el, id, owner, scratch) orelse return 3.0;
    if (std.ascii.eqlIgnoreCase(raw, "thin")) return 1.0;
    if (std.ascii.eqlIgnoreCase(raw, "medium")) return 3.0;
    if (std.ascii.eqlIgnoreCase(raw, "thick")) return 5.0;
    const px = lengths.toPx(raw, null, .standards, ctx) orelse return 3.0;
    return finiteNonNeg(px);
}

fn resolveBorderColor(el: *Element, id: properties.Id, current_color: color.RGBA, owner: *Frame, scratch: Allocator) color.RGBA {
    const raw = resolvedInheritedOrOwn(el, id, owner, scratch) orelse return current_color;
    return parseColor(raw, current_color, scratch) orelse current_color;
}

fn resolveBorderRadius(el: *Element, width: f32, height: f32, ctx: LengthContext, owner: *Frame, scratch: Allocator) f32 {
    const max_r: f32 = if (width > 0 and height > 0) @min(width, height) * 0.5 else 0;
    if (max_r <= 0) return 0;
    const percent_base: f64 = @min(width, height);

    const shorthand = resolvedInheritedOrOwn(el, .@"border-radius", owner, scratch) orelse
        resolvedInheritedOrOwn(el, .@"-webkit-border-radius", owner, scratch);
    if (shorthand) |raw| {
        if (parseBorderRadiusShorthand(raw, percent_base, ctx)) |r| {
            return @min(r, max_r);
        }
        return 0;
    }

    var best: f32 = 0;
    const corners = [_]properties.Id{
        .@"border-top-left-radius",
        .@"border-top-right-radius",
        .@"border-bottom-right-radius",
        .@"border-bottom-left-radius",
    };
    for (corners) |cid| {
        const raw = resolvedInheritedOrOwn(el, cid, owner, scratch) orelse continue;
        if (parseBorderRadiusCorner(raw, percent_base, ctx)) |r| {
            best = @max(best, r);
        }
    }
    return @min(best, max_r);
}

fn parseBorderRadiusShorthand(raw: []const u8, percent_base: f64, ctx: LengthContext) ?f32 {
    const slash = std.mem.indexOfScalar(u8, raw, '/');
    const h_part = std.mem.trim(u8, if (slash) |s| raw[0..s] else raw, &std.ascii.whitespace);
    const rx = parseRadiusTokenList(h_part, percent_base, ctx) orelse return null;
    if (slash) |s| {
        const v_part = std.mem.trim(u8, raw[s + 1 ..], &std.ascii.whitespace);
        const ry = parseRadiusTokenList(v_part, percent_base, ctx) orelse return null;
        return @min(rx, ry);
    }
    return rx;
}

fn parseBorderRadiusCorner(raw: []const u8, percent_base: f64, ctx: LengthContext) ?f32 {
    var tokens: [2][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeAny(u8, raw, &std.ascii.whitespace);
    while (it.next()) |tok| {
        if (count >= 2) return null;
        tokens[count] = tok;
        count += 1;
    }
    if (count == 0) return null;
    const rx = parseNonNegLength(tokens[0], percent_base, ctx) orelse return null;
    if (count == 2) {
        const ry = parseNonNegLength(tokens[1], percent_base, ctx) orelse return null;
        return @min(rx, ry);
    }
    return rx;
}

fn parseRadiusTokenList(raw: []const u8, percent_base: f64, ctx: LengthContext) ?f32 {
    var count: usize = 0;
    var best: f32 = 0;
    var pos: usize = 0;
    while (pos < raw.len) {
        while (pos < raw.len and std.ascii.isWhitespace(raw[pos])) pos += 1;
        if (pos >= raw.len) break;
        const start = pos;
        var depth: usize = 0;
        while (pos < raw.len) : (pos += 1) {
            if (raw[pos] == '(') {
                depth += 1;
            } else if (raw[pos] == ')') {
                depth -|= 1;
            } else if (depth == 0 and std.ascii.isWhitespace(raw[pos])) {
                break;
            }
        }
        if (count >= 4) return null;
        const val = parseNonNegLength(raw[start..pos], percent_base, ctx) orelse return null;
        best = @max(best, val);
        count += 1;
    }
    return if (count > 0) best else null;
}

fn parseNonNegLength(tok: []const u8, percent_base: f64, ctx: LengthContext) ?f32 {
    const px = lengths.toPx(tok, percent_base, .standards, ctx) orelse return null;
    if (!std.math.isFinite(px) or px < 0) return null;
    return @floatCast(px);
}

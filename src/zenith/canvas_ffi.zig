const std = @import("std");

const color = @import("../browser/color.zig");
const Frame = @import("../browser/Frame.zig");
const PageGroup = @import("../browser/PageGroup.zig");
const Session = @import("../browser/Session.zig");
const StyleManager = @import("../browser/StyleManager.zig");
const properties = @import("../browser/css/properties.zig");
const shorthands = @import("../browser/css/shorthands.zig");
const CSSStyleDeclaration = @import("../browser/webapi/css/CSSStyleDeclaration.zig");
const Element = @import("../browser/webapi/Element.zig");
const Allocator = std.mem.Allocator;

pub const Canvas2D = opaque {};

pub const WriteFn = *const fn (?*anyopaque, [*]const u8, usize) callconv(.c) bool;

pub const TextAlign = enum(u8) {
    start = 0,
    end = 1,
    left = 2,
    right = 3,
    center = 4,

    pub fn parse(s: []const u8) ?TextAlign {
        return std.meta.stringToEnum(TextAlign, s);
    }

    pub fn asStr(self: TextAlign) []const u8 {
        return @tagName(self);
    }
};

pub const TextBaseline = enum(u8) {
    alphabetic = 0,
    top = 1,
    hanging = 2,
    middle = 3,
    ideographic = 4,
    bottom = 5,

    pub fn parse(s: []const u8) ?TextBaseline {
        return std.meta.stringToEnum(TextBaseline, s);
    }

    pub fn asStr(self: TextBaseline) []const u8 {
        return @tagName(self);
    }
};

pub const LineCap = enum(u8) {
    butt = 0,
    round = 1,
    square = 2,

    pub fn parse(s: []const u8) ?LineCap {
        return std.meta.stringToEnum(LineCap, s);
    }

    pub fn asStr(self: LineCap) []const u8 {
        return @tagName(self);
    }
};

pub const LineJoin = enum(u8) {
    miter = 0,
    round = 1,
    bevel = 2,

    pub fn parse(s: []const u8) ?LineJoin {
        return std.meta.stringToEnum(LineJoin, s);
    }

    pub fn asStr(self: LineJoin) []const u8 {
        return @tagName(self);
    }
};

pub const FillRule = enum(u8) {
    nonzero = 0,
    evenodd = 1,

    pub fn parse(s: []const u8) ?FillRule {
        return std.meta.stringToEnum(FillRule, s);
    }
};

pub const GradientKind = enum(u8) {
    linear = 0,
    radial = 1,
    conic = 2,
};

pub const GradientStop = extern struct {
    offset: f32,
    r: u8,
    g: u8,
    b: u8,
    a: u8,
};

pub const PathCmdOp = enum(u8) {
    close = 0,
    move_to = 1,
    line_to = 2,
    quad_to = 3,
    bezier_to = 4,
    rect = 5,
    arc = 6,
    arc_to = 7,
    ellipse = 8,
    round_rect = 9,
};

pub const PathCmd = extern struct {
    op: u8,
    flags: u8 = 0,
    _pad: u16 = 0,
    a: f32 = 0,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 0,
    e: f32 = 0,
    f: f32 = 0,
    g: f32 = 0,
    h: f32 = 0,
};

pub const TextMetricsData = extern struct {
    width: f64 = 0,
    actual_bounding_box_left: f64 = 0,
    actual_bounding_box_right: f64 = 0,
    actual_bounding_box_ascent: f64 = 0,
    actual_bounding_box_descent: f64 = 0,
    font_bounding_box_ascent: f64 = 0,
    font_bounding_box_descent: f64 = 0,
    em_height_ascent: f64 = 0,
    em_height_descent: f64 = 0,
    hanging_baseline: f64 = 0,
    alphabetic_baseline: f64 = 0,
    ideographic_baseline: f64 = 0,
    line_height: f64 = 0,
};

pub const CharExtent = extern struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,
    ascent: f64 = 0,
    descent: f64 = 0,
};

pub const FontSpec = struct {
    family: []const u8 = "sans-serif",
    weight: f32 = 400.0,
    italic: bool = false,
};

pub const ResolvedFont = struct {
    bold: bool = false,
    italic: bool = false,
    mono: bool = false,
};

pub const ParsedFont = struct {
    size: f64,
    weight: f32 = 400.0,
    italic: bool = false,
    family: []const u8 = "sans-serif",
};

pub extern "c" fn zenith_font_exists(name_ptr: [*]const u8, name_len: usize) bool;
pub extern "c" fn zenith_font_is_monospace(family_ptr: [*]const u8, family_len: usize) bool;
pub extern "c" fn zenith_font_system_ui_family(
    out_ptr: *[*]const u8,
    out_len: *usize,
) bool;
pub extern "c" fn zenith_font_measure_text(
    text_ptr: [*]const u8,
    text_len: usize,
    family_ptr: [*]const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    text_align: u8,
    text_baseline: u8,
    out: *TextMetricsData,
) bool;
pub extern "c" fn zenith_font_measure_width(
    text_ptr: [*]const u8,
    text_len: usize,
    family_ptr: [*]const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
) f64;
pub extern "c" fn zenith_font_measure_substring(
    text_ptr: [*]const u8,
    text_len: usize,
    charnum: u32,
    nchars: u32,
    family_ptr: [*]const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    out_width: *f64,
) bool;
pub extern "c" fn zenith_font_char_extent(
    text_ptr: [*]const u8,
    text_len: usize,
    charnum: u32,
    family_ptr: [*]const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    out: *CharExtent,
) bool;
pub extern "c" fn zenith_font_box_metrics(
    family_ptr: [*]const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    out_ascent: *f64,
    out_descent: *f64,
    out_line_height: *f64,
) void;

pub extern "c" fn zenith_canvas2d_create(width: u32, height: u32) ?*Canvas2D;
pub extern "c" fn zenith_canvas2d_destroy(c: *Canvas2D) void;
pub extern "c" fn zenith_canvas2d_backing_bytes(c: *const Canvas2D) usize;
pub extern "c" fn zenith_canvas2d_resize(c: *Canvas2D, width: u32, height: u32) void;
pub extern "c" fn zenith_canvas2d_save(c: *Canvas2D) void;
pub extern "c" fn zenith_canvas2d_restore(c: *Canvas2D) void;
pub extern "c" fn zenith_canvas2d_reset_transform(c: *Canvas2D) void;
pub extern "c" fn zenith_canvas2d_set_transform(c: *Canvas2D, a: f32, b: f32, cc: f32, d: f32, e: f32, f: f32) void;
pub extern "c" fn zenith_canvas2d_transform(c: *Canvas2D, a: f32, b: f32, cc: f32, d: f32, e: f32, f: f32) void;
pub extern "c" fn zenith_canvas2d_translate(c: *Canvas2D, x: f32, y: f32) void;
pub extern "c" fn zenith_canvas2d_scale(c: *Canvas2D, x: f32, y: f32) void;
pub extern "c" fn zenith_canvas2d_rotate(c: *Canvas2D, angle_rad: f32) void;
pub extern "c" fn zenith_canvas2d_set_global_alpha(c: *Canvas2D, alpha: f32) void;
pub extern "c" fn zenith_canvas2d_set_composite_op(c: *Canvas2D, name_ptr: [*]const u8, name_len: usize) bool;
pub extern "c" fn zenith_canvas2d_set_solid_style(c: *Canvas2D, is_stroke: bool, r: u8, g: u8, b: u8, a: u8) void;
pub extern "c" fn zenith_canvas2d_set_gradient_style(
    c: *Canvas2D,
    is_stroke: bool,
    kind: u8,
    p0: f32,
    p1: f32,
    p2: f32,
    p3: f32,
    p4: f32,
    p5: f32,
    stops_ptr: ?[*]const GradientStop,
    stops_len: usize,
) void;
pub extern "c" fn zenith_canvas2d_set_line_style(c: *Canvas2D, line_width: f32, line_cap: u8, line_join: u8, miter_limit: f32, dash_offset: f32) void;
pub extern "c" fn zenith_canvas2d_set_line_dash(c: *Canvas2D, dash_ptr: ?[*]const f64, dash_len: usize) void;
pub extern "c" fn zenith_canvas2d_set_shadow(c: *Canvas2D, blur: f32, offset_x: f32, offset_y: f32, r: u8, g: u8, b: u8, a: u8) void;
pub extern "c" fn zenith_canvas2d_set_font(c: *Canvas2D, family_ptr: [*]const u8, family_len: usize, font_size: f32, weight: f32, italic: bool) void;
pub extern "c" fn zenith_canvas2d_set_text_style(c: *Canvas2D, text_align: u8, text_baseline: u8) void;
pub extern "c" fn zenith_canvas2d_begin_path(c: *Canvas2D) void;
pub extern "c" fn zenith_canvas2d_close_path(c: *Canvas2D) void;
pub extern "c" fn zenith_canvas2d_move_to(c: *Canvas2D, x: f32, y: f32) void;
pub extern "c" fn zenith_canvas2d_line_to(c: *Canvas2D, x: f32, y: f32) void;
pub extern "c" fn zenith_canvas2d_quad_to(c: *Canvas2D, cpx: f32, cpy: f32, x: f32, y: f32) void;
pub extern "c" fn zenith_canvas2d_bezier_to(c: *Canvas2D, cp1x: f32, cp1y: f32, cp2x: f32, cp2y: f32, x: f32, y: f32) void;
pub extern "c" fn zenith_canvas2d_arc(c: *Canvas2D, x: f32, y: f32, radius: f32, start: f32, end: f32, ccw: bool) void;
pub extern "c" fn zenith_canvas2d_arc_to(c: *Canvas2D, x1: f32, y1: f32, x2: f32, y2: f32, radius: f32) void;
pub extern "c" fn zenith_canvas2d_ellipse(c: *Canvas2D, x: f32, y: f32, rx: f32, ry: f32, rotation: f32, start: f32, end: f32, ccw: bool) void;
pub extern "c" fn zenith_canvas2d_rect(c: *Canvas2D, x: f32, y: f32, w: f32, h: f32) void;
pub extern "c" fn zenith_canvas2d_round_rect(c: *Canvas2D, x: f32, y: f32, w: f32, h: f32, r0: f32, r1: f32, r2: f32, r3: f32) void;
pub extern "c" fn zenith_canvas2d_clear_rect(c: *Canvas2D, x: f32, y: f32, w: f32, h: f32) void;
pub extern "c" fn zenith_canvas2d_fill_rect(c: *Canvas2D, x: f32, y: f32, w: f32, h: f32) void;
pub extern "c" fn zenith_canvas2d_stroke_rect(c: *Canvas2D, x: f32, y: f32, w: f32, h: f32) void;
pub extern "c" fn zenith_canvas2d_fill(c: *Canvas2D, cmds_ptr: ?[*]const PathCmd, cmds_len: usize, fill_rule: u8) void;
pub extern "c" fn zenith_canvas2d_stroke(c: *Canvas2D, cmds_ptr: ?[*]const PathCmd, cmds_len: usize) void;
pub extern "c" fn zenith_canvas2d_clip(c: *Canvas2D, cmds_ptr: ?[*]const PathCmd, cmds_len: usize, fill_rule: u8) void;
pub extern "c" fn zenith_canvas2d_is_point_in_path(c: *const Canvas2D, cmds_ptr: ?[*]const PathCmd, cmds_len: usize, x: f32, y: f32, fill_rule: u8) bool;
pub extern "c" fn zenith_canvas2d_is_point_in_stroke(c: *const Canvas2D, cmds_ptr: ?[*]const PathCmd, cmds_len: usize, x: f32, y: f32) bool;
pub extern "c" fn zenith_canvas2d_fill_text(c: *Canvas2D, text_ptr: [*]const u8, text_len: usize, x: f32, y: f32, max_width: f32) void;
pub extern "c" fn zenith_canvas2d_stroke_text(c: *Canvas2D, text_ptr: [*]const u8, text_len: usize, x: f32, y: f32, max_width: f32) void;
pub extern "c" fn zenith_canvas2d_put_image_data(
    c: *Canvas2D,
    rgba_ptr: [*]const u8,
    rgba_len: usize,
    src_w: u32,
    src_h: u32,
    dx: i32,
    dy: i32,
    dirty_x: i32,
    dirty_y: i32,
    dirty_w: i32,
    dirty_h: i32,
) void;
pub extern "c" fn zenith_canvas2d_get_image_data(
    c: *const Canvas2D,
    sx: i32,
    sy: i32,
    sw: u32,
    sh: u32,
    seed: u64,
    out_ptr: [*]u8,
    out_len: usize,
) bool;
pub extern "c" fn zenith_canvas2d_draw_image_canvas(
    dst: *Canvas2D,
    src: *const Canvas2D,
    sx: f32,
    sy: f32,
    sw: f32,
    sh: f32,
    dx: f32,
    dy: f32,
    dw: f32,
    dh: f32,
) void;
pub extern "c" fn zenith_canvas2d_to_png(c: *const Canvas2D, seed: u64, ctx: ?*anyopaque, write: WriteFn) i32;
pub extern "c" fn zenith_canvas2d_blank_png(width: u32, height: u32, ctx: ?*anyopaque, write: WriteFn) i32;

pub const max_group_backing_bytes: usize = 64 * 1024 * 1024;

pub fn groupBackingBytes(group: *const PageGroup) usize {
    var total: usize = 0;
    for (group._zenith_canvases.items) |h| {
        total +|= zenith_canvas2d_backing_bytes(h);
    }
    return total;
}

pub fn createForGroup(group: *PageGroup, width: u32, height: u32) !*Canvas2D {
    const used = groupBackingBytes(group);
    const area = std.math.mul(u64, @as(u64, width), @as(u64, height)) catch return error.OutOfMemory;
    const requested = std.math.mul(u64, area, 5) catch return error.OutOfMemory;
    if (used >= max_group_backing_bytes or requested > max_group_backing_bytes - used) {
        return error.OutOfMemory;
    }
    const handle = zenith_canvas2d_create(width, height) orelse return error.OutOfMemory;
    errdefer zenith_canvas2d_destroy(handle);
    try group._zenith_canvases.append(group.arena, handle);
    return handle;
}

pub fn destroyAll(handles: []*Canvas2D) void {
    for (handles) |h| {
        zenith_canvas2d_destroy(h);
    }
}

/// Deterministic canvas perturbation seed hook populated from the active
/// `fingerprint.Profile`. Default 0 (exact rendered pixels).
pub fn canvasSeed(session: *const Session) u64 {
    const fp = @import("fingerprint.zig").active(session) orelse return 0;
    return fp.canvas_seed;
}

pub fn fontExists(name: []const u8) bool {
    if (name.len == 0) return false;
    return zenith_font_exists(name.ptr, name.len);
}

pub fn isMonospaceFamily(family: []const u8) bool {
    const trimmed = std.mem.trim(u8, family, &std.ascii.whitespace);
    if (trimmed.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(trimmed, "monospace") or std.ascii.eqlIgnoreCase(trimmed, "ui-monospace")) {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "sans-serif") or
        std.ascii.eqlIgnoreCase(trimmed, "serif") or
        std.ascii.eqlIgnoreCase(trimmed, "system-ui"))
    {
        return false;
    }
    return zenith_font_is_monospace(trimmed.ptr, trimmed.len);
}

pub fn isBoldWeight(weight: f32) bool {
    return weight >= 600.0;
}

/// HTML UA stylesheet defaults for font properties, shared by `getComputedStyle`,
/// layout text measurement, and screenshot rendering.
pub fn uaDefaultFontProp(el: *const Element, id: properties.Id) ?[]const u8 {
    if (el._type != .html) return null;
    return switch (id) {
        .@"font-weight" => switch (el.getTag()) {
            .b, .strong, .th, .h1, .h2, .h3, .h4, .h5, .h6 => "700",
            else => null,
        },
        .@"font-style" => switch (el.getTag()) {
            .i, .em, .dfn => "italic",
            else => null,
        },
        .@"font-family" => switch (el.getTag()) {
            .code, .kbd, .samp, .pre, .tt => "monospace",
            else => null,
        },
        else => null,
    };
}

pub fn systemUiFontFamily() []const u8 {
    var ptr: [*]const u8 = undefined;
    var len: usize = 0;
    if (!zenith_font_system_ui_family(&ptr, &len) or len == 0) {
        return "sans-serif";
    }
    return ptr[0..len];
}

pub fn systemFontLonghand(id: properties.Id) ?[]const u8 {
    return switch (id) {
        .@"font-family" => systemUiFontFamily(),
        .@"font-size" => "16px",
        else => null,
    };
}

pub fn computedFontShorthand(style: *const CSSStyleDeclaration, frame: *Frame) []const u8 {
    const font_style = style.getKnownPropertyValue(.@"font-style", frame);
    const font_variant = style.getKnownPropertyValue(.@"font-variant-caps", frame);
    const font_weight = style.getKnownPropertyValue(.@"font-weight", frame);
    const font_stretch = style.getKnownPropertyValue(.@"font-stretch", frame);
    const font_size = style.getKnownPropertyValue(.@"font-size", frame);
    const line_height = style.getKnownPropertyValue(.@"line-height", frame);
    const font_family = style.getKnownPropertyValue(.@"font-family", frame);

    var buf = std.Io.Writer.Allocating.init(frame.local_arena);
    const w = &buf.writer;
    if (font_style.len > 0 and !std.ascii.eqlIgnoreCase(font_style, "normal")) {
        w.writeAll(font_style) catch return "";
        w.writeByte(' ') catch return "";
    }
    if (font_variant.len > 0 and !std.ascii.eqlIgnoreCase(font_variant, "normal")) {
        w.writeAll(font_variant) catch return "";
        w.writeByte(' ') catch return "";
    }
    if (font_weight.len > 0 and !std.ascii.eqlIgnoreCase(font_weight, "normal") and !std.mem.eql(u8, font_weight, "400")) {
        w.writeAll(font_weight) catch return "";
        w.writeByte(' ') catch return "";
    }
    if (font_stretch.len > 0 and !std.ascii.eqlIgnoreCase(font_stretch, "normal") and !std.mem.eql(u8, font_stretch, "100%")) {
        w.writeAll(font_stretch) catch return "";
        w.writeByte(' ') catch return "";
    }
    w.writeAll(font_size) catch return "";
    if (line_height.len > 0 and !std.ascii.eqlIgnoreCase(line_height, "normal")) {
        w.writeAll(" / ") catch return "";
        w.writeAll(line_height) catch return "";
    }
    if (font_family.len > 0) {
        w.writeByte(' ') catch return "";
        w.writeAll(font_family) catch return "";
    }
    return buf.written();
}

pub fn measureText(
    text: []const u8,
    font: FontSpec,
    font_size: f64,
    text_align: TextAlign,
    text_baseline: TextBaseline,
) TextMetricsData {
    var out: TextMetricsData = .{};
    const fam = if (font.family.len > 0) font.family else "sans-serif";
    _ = zenith_font_measure_text(
        text.ptr,
        text.len,
        fam.ptr,
        fam.len,
        font_size,
        font.weight,
        font.italic,
        @backingInt(text_align),
        @backingInt(text_baseline),
        &out,
    );
    return out;
}

pub fn measureWidth(text: []const u8, font: FontSpec, font_size: f64) f64 {
    if (text.len == 0 or !(font_size > 0) or !std.math.isFinite(font_size)) return 0;
    const fam = if (font.family.len > 0) font.family else "sans-serif";
    return zenith_font_measure_width(text.ptr, text.len, fam.ptr, fam.len, font_size, font.weight, font.italic);
}

pub fn measureSubstring(text: []const u8, charnum: u32, nchars: u32, font: FontSpec, font_size: f64) error{IndexSizeError}!f64 {
    const fam = if (font.family.len > 0) font.family else "sans-serif";
    var w: f64 = 0;
    if (!zenith_font_measure_substring(text.ptr, text.len, charnum, nchars, fam.ptr, fam.len, font_size, font.weight, font.italic, &w)) {
        return error.IndexSizeError;
    }
    return w;
}

pub fn charExtent(text: []const u8, charnum: u32, font: FontSpec, font_size: f64) error{IndexSizeError}!CharExtent {
    const fam = if (font.family.len > 0) font.family else "sans-serif";
    var out: CharExtent = .{};
    if (!zenith_font_char_extent(text.ptr, text.len, charnum, fam.ptr, fam.len, font_size, font.weight, font.italic, &out)) {
        return error.IndexSizeError;
    }
    return out;
}

pub const FontBox = struct {
    ascent: f64,
    descent: f64,
    line_height: f64,
};

pub fn fontBox(font: FontSpec, font_size: f64) FontBox {
    if (!(font_size > 0) or !std.math.isFinite(font_size)) {
        return .{ .ascent = 0, .descent = 0, .line_height = 0 };
    }
    const fam = if (font.family.len > 0) font.family else "sans-serif";
    var a: f64 = 0;
    var d: f64 = 0;
    var lh: f64 = 0;
    zenith_font_box_metrics(fam.ptr, fam.len, font_size, font.weight, font.italic, &a, &d, &lh);
    return .{ .ascent = a, .descent = d, .line_height = lh };
}

const BufferSink = struct {
    allocator: Allocator,
    buf: std.ArrayList(u8) = .empty,
    oom: bool = false,

    fn write(ctx: ?*anyopaque, data: [*]const u8, len: usize) callconv(.c) bool {
        const self: *BufferSink = @ptrCast(@alignCast(ctx.?));
        self.buf.appendSlice(self.allocator, data[0..len]) catch {
            self.oom = true;
            return false;
        };
        return true;
    }
};

pub fn encodePngBytes(
    allocator: Allocator,
    handle: ?*const Canvas2D,
    width: u32,
    height: u32,
    seed: u64,
) ![]u8 {
    var sink: BufferSink = .{ .allocator = allocator };
    errdefer sink.buf.deinit(allocator);

    const rc = if (handle) |h|
        zenith_canvas2d_to_png(h, seed, &sink, BufferSink.write)
    else
        zenith_canvas2d_blank_png(width, height, &sink, BufferSink.write);

    if (sink.oom) return error.OutOfMemory;
    if (rc != 0) return error.EncodeFailed;
    return sink.buf.toOwnedSlice(allocator);
}

pub fn encodeDataURL(
    allocator: Allocator,
    handle: ?*const Canvas2D,
    width: u32,
    height: u32,
    seed: u64,
) ![]u8 {
    const png_bytes = try encodePngBytes(allocator, handle, width, height, seed);
    defer allocator.free(png_bytes);
    return encodePngSliceAsDataURL(allocator, png_bytes);
}

pub fn encodeRgbaPngBytes(
    allocator: Allocator,
    rgba: []const u8,
    width: u32,
    height: u32,
) ![]u8 {
    if (width == 0 or height == 0 or rgba.len < @as(usize, width) * height * 4) {
        return encodePngBytes(allocator, null, width, height, 0);
    }
    const handle = zenith_canvas2d_create(width, height) orelse return error.OutOfMemory;
    defer zenith_canvas2d_destroy(handle);
    zenith_canvas2d_put_image_data(
        handle,
        rgba.ptr,
        rgba.len,
        width,
        height,
        0,
        0,
        0,
        0,
        @intCast(width),
        @intCast(height),
    );
    return encodePngBytes(allocator, handle, width, height, 0);
}

pub fn encodeRgbaDataURL(
    allocator: Allocator,
    rgba: []const u8,
    width: u32,
    height: u32,
) ![]u8 {
    const png_bytes = try encodeRgbaPngBytes(allocator, rgba, width, height);
    defer allocator.free(png_bytes);
    return encodePngSliceAsDataURL(allocator, png_bytes);
}

fn encodePngSliceAsDataURL(allocator: Allocator, png_bytes: []const u8) ![]u8 {
    const prefix = "data:image/png;base64,";
    const encoded_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
    const out = try allocator.alloc(u8, prefix.len + encoded_len);
    @memcpy(out[0..prefix.len], prefix);
    _ = std.base64.standard.Encoder.encode(out[prefix.len..], png_bytes);
    return out;
}

fn lookupInlineFontProp(el: *Element, style_manager: *StyleManager, comptime prop: properties.Id) ?[]const u8 {
    if (style_manager.inlineStyleValue(el, prop)) |v| return v;
    if (style_manager.inlineStyleValue(el, .font)) |shorthand_val| {
        return shorthands.longhand(.font, prop, shorthand_val);
    }
    return null;
}

const FontPropStep = union(enum) {
    inherit,
    initial,
    value: []const u8,
};

fn resolveOwnFontProp(
    el: *Element,
    owner: *Frame,
    allocator: Allocator,
    use_cascade: bool,
    comptime prop: properties.Id,
    comptime attr_name: []const u8,
) FontPropStep {
    const style_manager = &owner._style_manager;
    const has_css = el._flags.has_inline_style or (use_cascade and (style_manager.unsynced or style_manager.cascade.sourceCount() > 0));
    const raw = (if (has_css)
        (if (use_cascade)
            style_manager.cascadedValue(allocator, el, prop)
        else
            lookupInlineFontProp(el, style_manager, prop))
    else
        null) orelse
        if (el._namespace == .svg) el.getAttributeSafe(comptime .wrap(attr_name)) else null;
    if (raw) |v| {
        const trimmed = std.mem.trim(u8, v, &std.ascii.whitespace);
        if (trimmed.len > 0) {
            if (isInheritKeyword(trimmed)) return .inherit;
            if (std.ascii.eqlIgnoreCase(trimmed, "initial")) return .initial;
            if (std.ascii.eqlIgnoreCase(trimmed, "revert") or std.ascii.eqlIgnoreCase(trimmed, "revert-layer")) {
                if (uaDefaultFontProp(el, prop)) |ua| return .{ .value = ua };
                return .inherit;
            }
            return .{ .value = trimmed };
        }
    }
    if (uaDefaultFontProp(el, prop)) |ua| return .{ .value = ua };
    return .inherit;
}

fn resolveOwnWeight(el: *Element, owner: *Frame, allocator: Allocator, use_cascade: bool) ?f32 {
    return switch (resolveOwnFontProp(el, owner, allocator, use_cascade, .@"font-weight", "font-weight")) {
        .inherit => null,
        .initial => 400.0,
        .value => |trimmed| parseFontWeight(trimmed) orelse
            if (uaDefaultFontProp(el, .@"font-weight")) |ua| parseFontWeight(ua) else null,
    };
}

fn resolveOwnStyle(el: *Element, owner: *Frame, allocator: Allocator, use_cascade: bool) ?bool {
    return switch (resolveOwnFontProp(el, owner, allocator, use_cascade, .@"font-style", "font-style")) {
        .inherit => null,
        .initial => false,
        .value => |trimmed| parseFontStyle(trimmed) orelse
            if (uaDefaultFontProp(el, .@"font-style")) |ua| parseFontStyle(ua) else null,
    };
}

pub fn elementFontSpec(element: *Element, owner: *Frame) FontSpec {
    var spec: FontSpec = .{};
    var has_family = false;
    var has_weight = false;
    var has_style = false;

    const use_cascade = !owner._style_manager.unsynced;
    var stack_buf: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack_buf);

    var current: ?*Element = element;
    var hops: usize = 0;
    while (current) |el| : (hops += 1) {
        if (hops >= 64 or (has_family and has_weight and has_style)) break;

        if (!has_family) {
            switch (resolveOwnFontProp(el, owner, owner.local_arena, use_cascade, .@"font-family", "font-family")) {
                .inherit => {},
                .initial => has_family = true,
                .value => |trimmed| {
                    spec.family = trimmed;
                    has_family = true;
                },
            }
        }

        if (!has_weight) {
            fba.reset();
            if (resolveOwnWeight(el, owner, fba.allocator(), use_cascade)) |w| {
                spec.weight = w;
                has_weight = true;
            }
        }

        if (!has_style) {
            fba.reset();
            if (resolveOwnStyle(el, owner, fba.allocator(), use_cascade)) |it| {
                spec.italic = it;
                has_style = true;
            }
        }

        current = el.asNode().flatTreeParentElement(owner);
    }
    return spec;
}

pub fn stepElementFont(
    parent: ResolvedFont,
    el: *Element,
    owner: *Frame,
    scratch: *std.heap.FixedBufferAllocator,
) ResolvedFont {
    var out = parent;

    scratch.reset();
    switch (resolveOwnFontProp(el, owner, scratch.allocator(), true, .@"font-family", "font-family")) {
        .inherit => {},
        .initial => out.mono = false,
        .value => |trimmed| out.mono = isMonospaceFamily(trimmed),
    }

    scratch.reset();
    if (resolveOwnWeight(el, owner, scratch.allocator(), true)) |w| {
        out.bold = isBoldWeight(w);
    }

    scratch.reset();
    if (resolveOwnStyle(el, owner, scratch.allocator(), true)) |it| {
        out.italic = it;
    }

    return out;
}

fn isInheritKeyword(v: []const u8) bool {
    return std.ascii.eqlIgnoreCase(v, "inherit") or std.ascii.eqlIgnoreCase(v, "unset");
}

fn parseFontWeight(v: []const u8) ?f32 {
    if (std.ascii.eqlIgnoreCase(v, "normal") or std.ascii.eqlIgnoreCase(v, "initial")) return 400.0;
    if (std.ascii.eqlIgnoreCase(v, "bold") or std.ascii.eqlIgnoreCase(v, "bolder")) return 700.0;
    if (std.ascii.eqlIgnoreCase(v, "lighter")) return 300.0;
    const n = std.fmt.parseFloat(f32, v) catch return null;
    if (n >= 1.0 and n <= 1000.0) return n;
    return null;
}

fn parseFontStyle(v: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(v, "normal") or std.ascii.eqlIgnoreCase(v, "initial")) return false;
    if (std.ascii.eqlIgnoreCase(v, "italic") or std.ascii.startsWithIgnoreCase(v, "oblique")) return true;
    return null;
}

fn skipOptionalLineHeight(input: []const u8, token: []const u8, idx: usize) usize {
    var rest_i = idx;
    while (rest_i < input.len and std.ascii.isWhitespace(input[rest_i])) : (rest_i += 1) {}
    if (rest_i < input.len and input[rest_i] == '/') {
        rest_i += 1;
        while (rest_i < input.len and std.ascii.isWhitespace(input[rest_i])) : (rest_i += 1) {}
        while (rest_i < input.len and !std.ascii.isWhitespace(input[rest_i])) : (rest_i += 1) {}
        while (rest_i < input.len and std.ascii.isWhitespace(input[rest_i])) : (rest_i += 1) {}
    } else if (std.mem.endsWith(u8, token, "/")) {
        while (rest_i < input.len and !std.ascii.isWhitespace(input[rest_i])) : (rest_i += 1) {}
        while (rest_i < input.len and std.ascii.isWhitespace(input[rest_i])) : (rest_i += 1) {}
    }
    return rest_i;
}

pub fn parseCanvasFont(raw: []const u8) ?ParsedFont {
    const input = std.mem.trim(u8, raw, " \t\n\r");
    if (input.len == 0) return null;

    var weight: f32 = 400.0;
    var italic = false;

    var i: usize = 0;
    while (i < input.len) {
        while (i < input.len and std.ascii.isWhitespace(input[i])) : (i += 1) {}
        if (i >= input.len) break;
        const start = i;
        while (i < input.len and !std.ascii.isWhitespace(input[i])) : (i += 1) {}
        const token = input[start..i];

        if (parseFontSizeToken(token)) |size| {
            const rest_i = skipOptionalLineHeight(input, token, i);
            const family = std.mem.trim(u8, input[rest_i..], " \t\n\r");
            if (family.len == 0) return null;
            return .{
                .size = size,
                .weight = weight,
                .italic = italic,
                .family = family,
            };
        }

        if (std.ascii.eqlIgnoreCase(token, "italic") or std.ascii.eqlIgnoreCase(token, "oblique")) {
            italic = true;
        } else if (parseFontWeight(token)) |w| {
            weight = w;
        }
    }
    return null;
}

fn parseFontSizeToken(raw: []const u8) ?f64 {
    const token = raw[0 .. std.mem.findScalar(u8, raw, '/') orelse raw.len];
    if (token.len == 0) return null;

    const kw = std.StaticStringMapWithEql(f64, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
        .{ "xx-small", 9 },
        .{ "x-small", 10 },
        .{ "small", 13 },
        .{ "medium", 16 },
        .{ "large", 18 },
        .{ "x-large", 24 },
        .{ "xx-large", 32 },
        .{ "xxx-large", 48 },
        .{ "smaller", 10 },
        .{ "larger", 12 },
    });
    if (kw.get(token)) |px| return px;

    const units = [_]struct { suffix: []const u8, px: f64 }{
        .{ .suffix = "px", .px = 1 },
        .{ .suffix = "pt", .px = 4.0 / 3.0 },
        .{ .suffix = "pc", .px = 16 },
        .{ .suffix = "in", .px = 96 },
        .{ .suffix = "cm", .px = 96.0 / 2.54 },
        .{ .suffix = "mm", .px = 96.0 / 25.4 },
        .{ .suffix = "rem", .px = 16 },
        .{ .suffix = "em", .px = 16 },
        .{ .suffix = "ex", .px = 8 },
        .{ .suffix = "ch", .px = 8 },
        .{ .suffix = "%", .px = 0.16 },
    };
    for (units) |unit| {
        if (!std.ascii.endsWithIgnoreCase(token, unit.suffix)) continue;
        const number = std.fmt.parseFloat(f64, token[0 .. token.len - unit.suffix.len]) catch continue;
        if (number < 0 or !std.math.isFinite(number)) return null;
        return number * unit.px;
    }
    return null;
}

pub fn parseCssColor(raw: []const u8) ?color.RGBA {
    const input = std.mem.trim(u8, raw, " \t\n\r");
    if (input.len == 0) return null;

    if (input[0] == '#') {
        return color.RGBA.parse(input) catch null;
    }

    if (std.mem.findScalar(u8, input, '(')) |lparen| {
        if (input[input.len - 1] != ')') return null;
        const func = std.mem.trim(u8, input[0..lparen], " \t\n\r");
        const args = std.mem.trim(u8, input[lparen + 1 .. input.len - 1], " \t\n\r");
        if (std.ascii.eqlIgnoreCase(func, "rgb") or std.ascii.eqlIgnoreCase(func, "rgba")) {
            return parseRgbArgs(args);
        }
        if (std.ascii.eqlIgnoreCase(func, "hsl") or std.ascii.eqlIgnoreCase(func, "hsla")) {
            return parseHslArgs(args);
        }
        return null;
    }

    if (input.len <= 32) {
        var lower: [32]u8 = undefined;
        for (input, 0..) |c, idx| {
            lower[idx] = std.ascii.toLower(c);
        }
        return color.RGBA.parse(lower[0..input.len]) catch null;
    }
    return null;
}

fn splitColorArgs(args: []const u8, out: *[4][]const u8) ?usize {
    const has_comma = std.mem.findScalar(u8, args, ',') != null;
    var count: usize = 0;
    if (has_comma) {
        var it = std.mem.splitScalar(u8, args, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t\n\r");
            if (trimmed.len == 0 or count >= 4) return null;
            out[count] = trimmed;
            count += 1;
        }
        if (count != 3 and count != 4) return null;
        return count;
    }

    const slash = std.mem.findScalar(u8, args, '/');
    const main_part = std.mem.trim(u8, if (slash) |s| args[0..s] else args, " \t\n\r");
    var it = std.mem.tokenizeAny(u8, main_part, " \t\n\r");
    while (it.next()) |tok| {
        if (count >= 3) return null;
        out[count] = tok;
        count += 1;
    }
    if (count != 3) return null;
    if (slash) |s| {
        const alpha_part = std.mem.trim(u8, args[s + 1 ..], " \t\n\r");
        if (alpha_part.len == 0) return null;
        out[3] = alpha_part;
        count = 4;
    }
    return count;
}

fn parseRgbChannel(tok: []const u8) ?u8 {
    if (std.mem.endsWith(u8, tok, "%")) {
        const p = std.fmt.parseFloat(f64, tok[0 .. tok.len - 1]) catch return null;
        if (!std.math.isFinite(p)) return null;
        return @intFromFloat(@round(std.math.clamp(p * 2.55, 0.0, 255.0)));
    }
    const v = std.fmt.parseFloat(f64, tok) catch return null;
    if (!std.math.isFinite(v)) return null;
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 255.0)));
}

fn parseAlphaChannel(tok: []const u8) ?u8 {
    if (std.mem.endsWith(u8, tok, "%")) {
        const p = std.fmt.parseFloat(f64, tok[0 .. tok.len - 1]) catch return null;
        if (!std.math.isFinite(p)) return null;
        return @intFromFloat(@round(std.math.clamp(p / 100.0, 0.0, 1.0) * 255.0));
    }
    const v = std.fmt.parseFloat(f64, tok) catch return null;
    if (!std.math.isFinite(v)) return null;
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}

fn parseRgbArgs(args: []const u8) ?color.RGBA {
    var parts: [4][]const u8 = undefined;
    const count = splitColorArgs(args, &parts) orelse return null;
    const r = parseRgbChannel(parts[0]) orelse return null;
    const g = parseRgbChannel(parts[1]) orelse return null;
    const b = parseRgbChannel(parts[2]) orelse return null;
    const a: u8 = if (count == 4) (parseAlphaChannel(parts[3]) orelse return null) else 255;
    return .{ .r = r, .g = g, .b = b, .a = a };
}

fn parseHueDeg(tok: []const u8) ?f64 {
    const units = [_]struct { suffix: []const u8, scale: f64 }{
        .{ .suffix = "deg", .scale = 1.0 },
        .{ .suffix = "grad", .scale = 0.9 },
        .{ .suffix = "rad", .scale = 180.0 / std.math.pi },
        .{ .suffix = "turn", .scale = 360.0 },
    };
    var val: f64 = undefined;
    var matched = false;
    for (units) |u| {
        if (std.ascii.endsWithIgnoreCase(tok, u.suffix)) {
            val = (std.fmt.parseFloat(f64, tok[0 .. tok.len - u.suffix.len]) catch return null) * u.scale;
            matched = true;
            break;
        }
    }
    if (!matched) {
        val = std.fmt.parseFloat(f64, tok) catch return null;
    }
    if (!std.math.isFinite(val)) return null;
    return @mod(val, 360.0);
}

fn parsePercent01(tok: []const u8) ?f64 {
    if (!std.mem.endsWith(u8, tok, "%")) return null;
    const p = std.fmt.parseFloat(f64, tok[0 .. tok.len - 1]) catch return null;
    if (!std.math.isFinite(p)) return null;
    return std.math.clamp(p / 100.0, 0.0, 1.0);
}

fn parseHslArgs(args: []const u8) ?color.RGBA {
    var parts: [4][]const u8 = undefined;
    const count = splitColorArgs(args, &parts) orelse return null;
    const h = parseHueDeg(parts[0]) orelse return null;
    const s = parsePercent01(parts[1]) orelse return null;
    const l = parsePercent01(parts[2]) orelse return null;
    const a: u8 = if (count == 4) (parseAlphaChannel(parts[3]) orelse return null) else 255;

    const c = (1.0 - @abs(2.0 * l - 1.0)) * s;
    const x = c * (1.0 - @abs(@mod(h / 60.0, 2.0) - 1.0));
    const m = l - c * 0.5;
    var r1: f64 = 0;
    var g1: f64 = 0;
    var b1: f64 = 0;
    if (h < 60.0) {
        r1 = c;
        g1 = x;
    } else if (h < 120.0) {
        r1 = x;
        g1 = c;
    } else if (h < 180.0) {
        g1 = c;
        b1 = x;
    } else if (h < 240.0) {
        g1 = x;
        b1 = c;
    } else if (h < 300.0) {
        r1 = x;
        b1 = c;
    } else {
        r1 = c;
        b1 = x;
    }
    return .{
        .r = @intFromFloat(@round(std.math.clamp((r1 + m) * 255.0, 0.0, 255.0))),
        .g = @intFromFloat(@round(std.math.clamp((g1 + m) * 255.0, 0.0, 255.0))),
        .b = @intFromFloat(@round(std.math.clamp((b1 + m) * 255.0, 0.0, 255.0))),
        .a = a,
    };
}

pub fn canonicalCompositeOp(op: []const u8) ?[]const u8 {
    const valid = std.StaticStringMap([]const u8).initComptime(.{
        .{ "source-over", "source-over" },
        .{ "source-in", "source-in" },
        .{ "source-out", "source-out" },
        .{ "source-atop", "source-atop" },
        .{ "destination-over", "destination-over" },
        .{ "destination-in", "destination-in" },
        .{ "destination-out", "destination-out" },
        .{ "destination-atop", "destination-atop" },
        .{ "lighter", "lighter" },
        .{ "copy", "copy" },
        .{ "xor", "xor" },
        .{ "multiply", "multiply" },
        .{ "screen", "screen" },
        .{ "overlay", "overlay" },
        .{ "darken", "darken" },
        .{ "lighten", "lighten" },
        .{ "color-dodge", "color-dodge" },
        .{ "color-burn", "color-burn" },
        .{ "hard-light", "hard-light" },
        .{ "soft-light", "soft-light" },
        .{ "difference", "difference" },
        .{ "exclusion", "exclusion" },
        .{ "hue", "hue" },
        .{ "saturation", "saturation" },
        .{ "color", "color" },
        .{ "luminosity", "luminosity" },
    });
    return valid.get(op);
}

const testing = @import("../testing.zig");
const std_testing = std.testing;
const js = @import("../browser/js/js.zig");

fn expectJs(frame: *Frame, expression: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    try testing.expect(value.toBool());
}

fn runMicrotasks(frame: *Frame) void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    ls.local.runMicrotasks();
}

test "zenith.canvas_ffi: parseCssColor handles hex, named, rgb/rgba, hsl/hsla" {
    try std_testing.expectEqual(color.RGBA{ .r = 255, .g = 0, .b = 0, .a = 255 }, parseCssColor("RED").?);
    try std_testing.expectEqual(color.RGBA{ .r = 255, .g = 102, .b = 0, .a = 255 }, parseCssColor("#f60").?);
    try std_testing.expectEqual(color.RGBA{ .r = 255, .g = 0, .b = 255, .a = 255 }, parseCssColor("rgb(255, 0, 255)").?);
    try std_testing.expectEqual(color.RGBA{ .r = 102, .g = 204, .b = 0, .a = 128 }, parseCssColor("rgba(102, 204, 0, 0.5)").?);
    try std_testing.expectEqual(color.RGBA{ .r = 0, .g = 255, .b = 128, .a = 128 }, parseCssColor("rgb(0 255 128 / 50%)").?);
    try std_testing.expectEqual(color.RGBA{ .r = 0, .g = 255, .b = 0, .a = 255 }, parseCssColor("hsl(120, 100%, 50%)").?);
    try std_testing.expectEqual(color.RGBA{ .r = 0, .g = 0, .b = 255, .a = 128 }, parseCssColor("hsla(240deg 100% 50% / 50%)").?);
    try std_testing.expectEqual(@as(?color.RGBA, null), parseCssColor("not-a-color"));
}

test "zenith.canvas_ffi: parseCanvasFont extracts size, weight, italic, family" {
    const f1 = parseCanvasFont("italic bold 20px/1.5 'DejaVu Sans', sans-serif").?;
    try std_testing.expectEqual(@as(f64, 20), f1.size);
    try std_testing.expectEqual(@as(f32, 700), f1.weight);
    try std_testing.expect(f1.italic);
    try std_testing.expectEqualStrings("'DejaVu Sans', sans-serif", f1.family);

    const f2 = parseCanvasFont("12pt serif").?;
    try std_testing.expectEqual(@as(f64, 16), f2.size);
    try std_testing.expectEqualStrings("serif", f2.family);

    try std_testing.expectEqual(@as(?ParsedFont, null), parseCanvasFont("bold serif"));
    try std_testing.expectEqual(@as(?ParsedFont, null), parseCanvasFont("16px"));
    try std_testing.expectEqual(@as(?ParsedFont, null), parseCanvasFont(""));
}

test "zenith.canvas_ffi: Rust FFI font metrics and Canvas2D roundtrip" {
    try std_testing.expect(fontExists("DejaVu Sans"));
    try std_testing.expect(!fontExists("FakeFont12345"));

    const m_sans = measureText("mmmmmmmmmmlli", .{ .family = "DejaVu Sans" }, 24.0, .left, .alphabetic);
    const m_mono = measureText("mmmmmmmmmmlli", .{ .family = "DejaVu Sans Mono" }, 24.0, .left, .alphabetic);
    try std_testing.expect(m_sans.width > 0);
    try std_testing.expect(m_mono.width > 0);
    try std_testing.expect(@abs(m_sans.width - m_mono.width) > 2.0);

    const h = zenith_canvas2d_create(32, 32).?;
    defer zenith_canvas2d_destroy(h);
    zenith_canvas2d_set_solid_style(h, false, 10, 20, 30, 255);
    zenith_canvas2d_fill_rect(h, 4, 4, 8, 8);

    var buf: [32 * 32 * 4]u8 = undefined;
    try std_testing.expect(zenith_canvas2d_get_image_data(h, 0, 0, 32, 32, 99999, &buf, buf.len));
    const idx = (5 * 32 + 5) * 4;
    try std_testing.expectEqualSlices(u8, &.{ 10, 20, 30, 255 }, buf[idx .. idx + 4]);

    const url = try encodeDataURL(std_testing.allocator, h, 32, 32, 99999);
    defer std_testing.allocator.free(url);
    try std_testing.expect(std.mem.startsWith(u8, url, "data:image/png;base64,iVBORw0KGgo"));
}

test "zenith.canvas_ffi: backing_bytes and 64 MiB PageGroup canvas budget" {
    const oversized = zenith_canvas2d_create(4096, 4096).?;
    defer zenith_canvas2d_destroy(oversized);
    zenith_canvas2d_fill_rect(oversized, 0, 0, 8, 8);
    try std_testing.expectEqual(@as(usize, 0), zenith_canvas2d_backing_bytes(oversized));

    const small = zenith_canvas2d_create(64, 32).?;
    defer zenith_canvas2d_destroy(small);
    try std_testing.expectEqual(@as(usize, 0), zenith_canvas2d_backing_bytes(small));
    zenith_canvas2d_fill_rect(small, 0, 0, 4, 4);
    try std_testing.expectEqual(@as(usize, 64 * 32 * 5), zenith_canvas2d_backing_bytes(small));
    zenith_canvas2d_resize(small, 0, 0);
    try std_testing.expectEqual(@as(usize, 0), zenith_canvas2d_backing_bytes(small));

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const group = frame.page_group;

    for (0..3) |_| {
        const h = try createForGroup(group, 2048, 2048);
        zenith_canvas2d_fill_rect(h, 0, 0, 1, 1);
    }
    try std_testing.expectEqual(@as(usize, 3 * 2048 * 2048 * 5), groupBackingBytes(group));
    try std_testing.expectError(error.OutOfMemory, createForGroup(group, 2048, 2048));
    try std_testing.expectError(error.OutOfMemory, createForGroup(group, 4096, 4096));

    const small_h = try createForGroup(group, 64, 64);
    zenith_canvas2d_fill_rect(small_h, 0, 0, 2, 2);
    try std_testing.expect(groupBackingBytes(group) <= max_group_backing_bytes);

    try expectJs(frame,
        \\(() => {
        \\  const c = document.createElement('canvas');
        \\  c.width = 2048; c.height = 2048;
        \\  const ctx = c.getContext('2d');
        \\  if (!ctx) return false;
        \\  ctx.fillStyle = '#ff0000';
        \\  ctx.fillRect(0, 0, 10, 10);
        \\  const px = ctx.getImageData(0, 0, 1, 1).data;
        \\  return px.length === 4 && px[0] === 0 && px[3] === 0;
        \\})()
    );
}

test "zenith.canvas_ffi: JS WebAPI Canvas 2D, FontFace/FontFaceSet, DOMRect, and SVG metrics" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try expectJs(frame,
        \\(() => {
        \\  const ctxProps = ['lineDashOffset','shadowBlur','shadowColor','shadowOffsetX','shadowOffsetY',
        \\    'filter','imageSmoothingEnabled','imageSmoothingQuality','direction','letterSpacing','wordSpacing',
        \\    'fontKerning','globalAlpha','globalCompositeOperation','lineWidth','lineCap','lineJoin',
        \\    'miterLimit','textAlign','textBaseline','fillStyle','strokeStyle','font'];
        \\  for (const p of ctxProps) {
        \\    const d1 = Object.getOwnPropertyDescriptor(CanvasRenderingContext2D.prototype, p);
        \\    const d2 = Object.getOwnPropertyDescriptor(OffscreenCanvasRenderingContext2D.prototype, p);
        \\    if (!d1 || typeof d1.get !== 'function' || typeof d1.set !== 'function' || ('value' in d1)) return false;
        \\    if (!d2 || typeof d2.get !== 'function' || typeof d2.set !== 'function' || ('value' in d2)) return false;
        \\  }
        \\  const tmProps = ['width','actualBoundingBoxLeft','actualBoundingBoxRight','actualBoundingBoxAscent',
        \\    'actualBoundingBoxDescent','fontBoundingBoxAscent','fontBoundingBoxDescent','emHeightAscent',
        \\    'emHeightDescent','hangingBaseline','alphabeticBaseline','ideographicBaseline'];
        \\  for (const p of tmProps) {
        \\    const d = Object.getOwnPropertyDescriptor(TextMetrics.prototype, p);
        \\    if (!d || typeof d.get !== 'function' || ('value' in d)) return false;
        \\  }
        \\  return true;
        \\})()
    );

    try expectJs(frame,
        \\(() => {
        \\  const c = document.createElement('canvas');
        \\  c.width = 64; c.height = 32;
        \\  const ctx = c.getContext('2d');
        \\  const blankUrl = c.toDataURL();
        \\  ctx.fillStyle = 'rgb(12, 34, 56)';
        \\  ctx.fillRect(2, 2, 10, 10);
        \\  const px = ctx.getImageData(5, 5, 1, 1).data;
        \\  if (px[0] !== 12 || px[1] !== 34 || px[2] !== 56 || px[3] !== 255) return false;
        \\  const img = ctx.createImageData(2, 1);
        \\  img.data.set([99, 88, 77, 128, 1, 2, 3, 255]);
        \\  ctx.putImageData(img, 20, 4);
        \\  const back = ctx.getImageData(20, 4, 2, 1).data;
        \\  if (back[0] !== 99 || back[1] !== 88 || back[2] !== 77 || back[3] !== 128 || back[4] !== 1 || back[7] !== 255) return false;
        \\  ctx.save();
        \\  ctx.fillStyle = 'hsl(120, 100%, 50%)';
        \\  ctx.globalAlpha = 0.5;
        \\  ctx.restore();
        \\  if (ctx.fillStyle !== '#0c2238' || ctx.globalAlpha !== 1) return false;
        \\  ctx.beginPath();
        \\  ctx.rect(0, 0, 20, 20);
        \\  ctx.rect(5, 5, 10, 10);
        \\  if (ctx.isPointInPath(10, 10, 'nonzero') !== true) return false;
        \\  if (ctx.isPointInPath(10, 10, 'evenodd') !== false) return false;
        \\  ctx.font = '16px DejaVu Sans';
        \\  ctx.fillText('Hello', 4, 24);
        \\  const drawnUrl = c.toDataURL();
        \\  if (!drawnUrl.startsWith('data:image/png;base64,iVBORw0KGgo')) return false;
        \\  if (drawnUrl === blankUrl) return false;
        \\  return true;
        \\})()
    );

    try expectJs(frame,
        \\(() => {
        \\  const ffProps = ['family','status','style','weight','stretch','unicodeRange','variant','featureSettings','display','loaded'];
        \\  for (const p of ffProps) {
        \\    const d = Object.getOwnPropertyDescriptor(FontFace.prototype, p);
        \\    if (!d || typeof d.get !== 'function' || ('value' in d)) return false;
        \\  }
        \\  const ffsStatus = Object.getOwnPropertyDescriptor(FontFaceSet.prototype, 'status');
        \\  if (!ffsStatus || typeof ffsStatus.get !== 'function' || ('value' in ffsStatus)) return false;
        \\
        \\  const okFace = new FontFace('DejaVu Sans', 'local("DejaVu Sans")', { weight: '700', style: 'italic', display: 'swap' });
        \\  if (okFace.weight !== '700' || okFace.style !== 'italic' || okFace.display !== 'swap') return false;
        \\  window.__ff_res = null;
        \\  okFace.load().then(f => { window.__ff_res = (f === okFace && f.family === 'DejaVu Sans' && f.status === 'loaded'); });
        \\
        \\  const badFace = new FontFace('FakeFont12345', 'local("FakeFont12345")');
        \\  window.__ff_err = false;
        \\  badFace.load().catch(e => { window.__ff_err = (e && e.name === 'NetworkError' && badFace.status === 'error'); });
        \\
        \\  window.__ffs_ready = false;
        \\  document.fonts.ready.then(s => { window.__ffs_ready = (s === document.fonts); });
        \\
        \\  if (document.fonts.check('16px sans-serif') !== true) return false;
        \\  if (document.fonts.check('16px DejaVu Sans') !== true) return false;
        \\  if (document.fonts.check('16px FakeFont12345') !== false) return false;
        \\
        \\  document.fonts.add(okFace);
        \\  if (!document.fonts.has(okFace) || document.fonts.size !== 1) return false;
        \\  if ([...document.fonts].length !== 1 || [...document.fonts][0] !== okFace) return false;
        \\  let seen = 0;
        \\  document.fonts.forEach((v, k, s) => { if (v === okFace && k === okFace && s === document.fonts) seen++; });
        \\  if (seen !== 1) return false;
        \\  if (document.fonts.delete(okFace) !== true || document.fonts.size !== 0) return false;
        \\  return true;
        \\})()
    );
    runMicrotasks(frame);
    try expectJs(frame, "window.__ff_res === true && window.__ff_err === true && window.__ffs_ready === true");

    try expectJs(frame,
        \\(() => {
        \\  const c = document.createElement('canvas').getContext('2d');
        \\  const sample = 'mmmmmmmmmmlli';
        \\  c.font = '40px monospace';
        \\  const cwMono = c.measureText(sample).width;
        \\  c.font = "40px 'FakeFont12345', monospace";
        \\  const cwFake = c.measureText(sample).width;
        \\  c.font = "40px 'DejaVu Sans', monospace";
        \\  const cwSans = c.measureText(sample).width;
        \\  if (Math.abs(cwFake - cwMono) > 0.01) return false;
        \\  if (Math.abs(cwSans - cwMono) < 5) return false;
        \\
        \\  const root = document.body || document.documentElement || document.appendChild(document.createElement('html'));
        \\  const host = document.createElement('div');
        \\  host.innerHTML =
        \\    `<span id="s1" style="font-family: monospace; font-size: 40px">${sample}</span>` +
        \\    `<span id="s2" style="font-family: 'FakeFont12345', monospace; font-size: 40px">${sample}</span>` +
        \\    `<span id="s3" style="font-family: 'DejaVu Sans', monospace; font-size: 40px">${sample}</span>`;
        \\  root.appendChild(host);
        \\  const r1 = document.getElementById('s1').getBoundingClientRect().width;
        \\  const r2 = document.getElementById('s2').getBoundingClientRect().width;
        \\  const r3 = document.getElementById('s3').getBoundingClientRect().width;
        \\  if (Math.abs(r1 - r2) > 0.05) return false;
        \\  if (Math.abs(r3 - r1) < 5) return false;
        \\  if (Math.abs(r3 - cwSans) > 0.5) return false;
        \\
        \\  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
        \\  const t = document.createElementNS('http://www.w3.org/2000/svg', 'text');
        \\  t.setAttribute('style', "font-family: 'DejaVu Sans'; font-size: 40px");
        \\  t.textContent = 'Hi🌍';
        \\  svg.appendChild(t);
        \\  root.appendChild(svg);
        \\  const e0 = t.getExtentOfChar(0);
        \\  const e1 = t.getExtentOfChar(1);
        \\  const e2 = t.getExtentOfChar(2);
        \\  const e3 = t.getExtentOfChar(3);
        \\  if (!(e0 instanceof SVGRect) || !(e0.width > 0) || !(e0.height > 20)) return false;
        \\  if (Math.abs(e1.x - e0.width) > 0.1) return false;
        \\  if (Math.abs(e2.x - e3.x) > 0.01 || Math.abs(e2.width - e3.width) > 0.01) return false;
        \\  const pStart = t.getStartPositionOfChar(1);
        \\  const pEnd = t.getEndPositionOfChar(0);
        \\  if (Math.abs(pStart.x - pEnd.x) > 0.1) return false;
        \\  host.remove();
        \\  svg.remove();
        \\  return true;
        \\})()
    );
}

test "zenith.canvas_ffi: Liberation baseline triad and CSS system font resolution" {
    const sys_fam = systemUiFontFamily();
    try std_testing.expect(sys_fam.len > 0);
    try std_testing.expect(fontExists(sys_fam));
    var lower_buf: [128]u8 = undefined;
    const lower_len = @min(sys_fam.len, lower_buf.len);
    const sys_lower = std.ascii.lowerString(lower_buf[0..lower_len], sys_fam[0..lower_len]);
    try std_testing.expect(std.mem.find(u8, sys_lower, "times new roman") == null);

    for ([_][]const u8{ "caption", "icon", "menu", "message-box", "small-caption", "status-bar" }) |kw| {
        try std_testing.expectEqualStrings(sys_fam, shorthands.longhand(.font, .@"font-family", kw).?);
        try std_testing.expectEqualStrings("16px", shorthands.longhand(.font, .@"font-size", kw).?);
        try std_testing.expectEqualStrings("normal", shorthands.longhand(.font, .@"font-style", kw).?);
        try std_testing.expectEqualStrings("400", shorthands.longhand(.font, .@"font-weight", kw).?);
    }
    try std_testing.expectEqual(@as(?[]const u8, null), shorthands.longhand(.font, .@"font-family", "caption extra"));

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try expectJs(frame,
        \\(() => {
        \\  for (const fam of ['Liberation Sans', 'Liberation Serif', 'Liberation Mono']) {
        \\    if (document.fonts.check(`16px "${fam}"`) !== true) return false;
        \\  }
        \\  if (document.fonts.check('16px "FakeFont12345"') !== false) return false;
        \\
        \\  window.__lib_loaded = 0;
        \\  for (const fam of ['Liberation Sans', 'Liberation Serif', 'Liberation Mono']) {
        \\    const face = new FontFace(fam, `local("${fam}")`);
        \\    face.load().then(f => { if (f === face && f.status === 'loaded') window.__lib_loaded++; });
        \\  }
        \\
        \\  const ctx = document.createElement('canvas').getContext('2d');
        \\  const sample = 'mmmmmmmmmmlli';
        \\  ctx.font = '72px "DejaVu Sans"';
        \\  const wDejaVu = ctx.measureText(sample).width;
        \\  ctx.font = '72px "Liberation Sans"';
        \\  const wLibSans = ctx.measureText(sample).width;
        \\  ctx.font = '72px "Liberation Serif"';
        \\  const wLibSerif = ctx.measureText(sample).width;
        \\  ctx.font = '72px "Liberation Mono"';
        \\  const wLibMono = ctx.measureText(sample).width;
        \\  if (Math.abs(wLibSans - wDejaVu) < 10) return false;
        \\  if (Math.abs(wLibSerif - wLibSans) < 5) return false;
        \\  if (Math.abs(wLibMono - wLibSans) < 10) return false;
        \\
        \\  const root = document.body || document.documentElement || document.appendChild(document.createElement('html'));
        \\  const host = document.createElement('div');
        \\  host.style.cssText = 'font-family: monospace; font-size: 32px; font-style: italic; font-weight: 700;';
        \\  root.appendChild(host);
        \\
        \\  const plain = document.createElement('div');
        \\  root.appendChild(plain);
        \\  const plainCs = getComputedStyle(plain);
        \\  if (!plainCs.fontFamily || plainCs.fontFamily.toLowerCase().includes('times new roman')) return false;
        \\  if (document.fonts.check(`16px ${plainCs.fontFamily}`) !== true) return false;
        \\  if (plainCs.font !== `16px ${plainCs.fontFamily}`) return false;
        \\
        \\  const keywords = ['caption', 'icon', 'menu', 'message-box', 'small-caption', 'status-bar', 'CAPTION'];
        \\  for (const kw of keywords) {
        \\    const el = document.createElement('span');
        \\    el.textContent = 'System UI Sample';
        \\    el.style.font = kw;
        \\    host.appendChild(el);
        \\    const cs = getComputedStyle(el);
        \\    if (!cs.fontFamily || cs.fontFamily.toLowerCase().includes('times new roman')) return false;
        \\    if (cs.fontFamily === 'monospace') return false;
        \\    if (document.fonts.check(`16px ${cs.fontFamily}`) !== true) return false;
        \\    if (cs.fontSize !== '16px') return false;
        \\    if (cs.fontStyle !== 'normal' || cs.fontWeight !== '400') return false;
        \\    if (cs.font !== `16px ${cs.fontFamily}`) return false;
        \\
        \\    const rootSpan = document.createElement('span');
        \\    rootSpan.textContent = 'System UI Sample';
        \\    rootSpan.style.font = kw;
        \\    root.appendChild(rootSpan);
        \\    ctx.font = `${cs.fontSize} ${cs.fontFamily}`;
        \\    const expectedW = ctx.measureText(rootSpan.textContent).width;
        \\    if (Math.abs(rootSpan.getBoundingClientRect().width - expectedW) > 0.5) return false;
        \\    rootSpan.remove();
        \\  }
        \\
        \\  const styleEl = document.createElement('style');
        \\  styleEl.textContent = '#sys-sheet { font: menu; }';
        \\  root.appendChild(styleEl);
        \\  const sheetEl = document.createElement('div');
        \\  sheetEl.id = 'sys-sheet';
        \\  host.appendChild(sheetEl);
        \\  const sheetCs = getComputedStyle(sheetEl);
        \\  if (!sheetCs.fontFamily || sheetCs.fontFamily.toLowerCase().includes('times new roman')) return false;
        \\  if (sheetCs.fontSize !== '16px' || sheetCs.font !== `16px ${sheetCs.fontFamily}`) return false;
        \\
        \\  const invalid = document.createElement('div');
        \\  invalid.style.font = '14px serif';
        \\  invalid.style.font = 'caption bogus';
        \\  if (getComputedStyle(invalid).fontFamily !== 'serif') return false;
        \\
        \\  styleEl.remove();
        \\  host.remove();
        \\  plain.remove();
        \\  return true;
        \\})()
    );
    runMicrotasks(frame);
    try expectJs(frame, "window.__lib_loaded === 3");
}

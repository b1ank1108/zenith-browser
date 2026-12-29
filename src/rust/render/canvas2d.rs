use std::borrow::Cow;
use std::f32::consts::{PI, TAU};
use std::io::Write;
use std::os::raw::c_void;

use parley::{
    FontContext, FontFamily, FontStyle, FontWeight, LayoutContext, LineHeight,
    PositionedLayoutItem, TextStyle, WhiteSpaceCollapse,
};
use skrifa::bitmap::{BitmapData, BitmapStrikes};
use skrifa::instance::{LocationRef, Size};
use skrifa::outline::{DrawSettings, OutlinePen};
use skrifa::{GlyphId, MetadataProvider};
use tiny_skia::{
    BlendMode, Color, ColorU8, FillRule, FilterQuality, GradientStop, IntSize, LineCap, LineJoin,
    LinearGradient, Mask, Paint, Path, PathBuilder, Pixmap, PixmapPaint, Point, RadialGradient,
    Shader, SpreadMode, Stroke, StrokeDash, Transform,
};

use crate::font_metrics::{
    self, TEXT_ALIGN_CENTER, TEXT_ALIGN_END, TEXT_ALIGN_RIGHT, TEXT_ALIGN_START,
    TEXT_BASELINE_ALPHABETIC,
};
use crate::{LpWriteFn, RC_ENCODE_FAILED, RC_INVALID, RC_OK, RC_PANIC, RC_WRITE_REFUSED};

const MAX_CANVAS_DIM: u32 = 4096;
const MAX_CANVAS_AREA: u64 = 2048 * 2048;

fn try_vec_filled<T: Copy>(val: T, len: usize) -> Option<Vec<T>> {
    let mut v = Vec::new();
    v.try_reserve_exact(len).ok()?;
    v.resize(len, val);
    Some(v)
}

fn try_vec_zeroed(len: usize) -> Option<Vec<u8>> {
    try_vec_filled(0u8, len)
}

fn try_clone_slice<T: Copy>(src: &[T]) -> Option<Vec<T>> {
    let mut v = Vec::new();
    v.try_reserve_exact(src.len()).ok()?;
    v.extend_from_slice(src);
    Some(v)
}

fn try_pixmap(width: u32, height: u32) -> Option<Pixmap> {
    let size = IntSize::from_wh(width, height)?;
    let byte_len = (width as usize).checked_mul(height as usize)?.checked_mul(4)?;
    let buf = try_vec_zeroed(byte_len)?;
    Pixmap::from_vec(buf, size)
}

fn try_mask(width: u32, height: u32) -> Option<Mask> {
    let size = IntSize::from_wh(width, height)?;
    let byte_len = (width as usize).checked_mul(height as usize)?;
    let buf = try_vec_zeroed(byte_len)?;
    Mask::from_vec(buf, size)
}

fn try_clone_mask(mask: &Mask) -> Option<Mask> {
    let size = IntSize::from_wh(mask.width(), mask.height())?;
    let buf = try_clone_slice(mask.data())?;
    Mask::from_vec(buf, size)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct DirtyRect {
    x0: u32,
    y0: u32,
    x1: u32,
    y1: u32,
}

impl DirtyRect {
    fn full(w: u32, h: u32) -> Self {
        Self { x0: 0, y0: 0, x1: w, y1: h }
    }

    fn from_f32_bounds(min_x: f32, min_y: f32, max_x: f32, max_y: f32, cw: u32, ch: u32) -> Option<Self> {
        if cw == 0 || ch == 0 {
            return None;
        }
        if ![min_x, min_y, max_x, max_y].iter().all(|v| v.is_finite()) {
            return Some(Self::full(cw, ch));
        }
        let x0 = (min_x.floor() - 1.0).clamp(0.0, cw as f32) as u32;
        let y0 = (min_y.floor() - 1.0).clamp(0.0, ch as f32) as u32;
        let x1 = (max_x.ceil() + 1.0).clamp(0.0, cw as f32) as u32;
        let y1 = (max_y.ceil() + 1.0).clamp(0.0, ch as f32) as u32;
        if x0 >= x1 || y0 >= y1 {
            None
        } else {
            Some(Self { x0, y0, x1, y1 })
        }
    }

    fn width(self) -> u32 {
        self.x1.saturating_sub(self.x0)
    }

    fn height(self) -> u32 {
        self.y1.saturating_sub(self.y0)
    }
}

fn is_unbounded_blend(mode: BlendMode) -> bool {
    matches!(
        mode,
        BlendMode::Clear
            | BlendMode::Source
            | BlendMode::SourceIn
            | BlendMode::SourceOut
            | BlendMode::DestinationIn
            | BlendMode::DestinationAtop
    )
}

fn map_rect_bounds(t: Transform, left: f32, top: f32, right: f32, bottom: f32) -> Option<(f32, f32, f32, f32)> {
    let mut corners = [
        Point::from_xy(left, top),
        Point::from_xy(right, top),
        Point::from_xy(left, bottom),
        Point::from_xy(right, bottom),
    ];
    for p in &mut corners {
        t.map_point(p);
        if !p.x.is_finite() || !p.y.is_finite() {
            return None;
        }
    }
    let min_x = corners.iter().map(|p| p.x).fold(f32::INFINITY, f32::min);
    let min_y = corners.iter().map(|p| p.y).fold(f32::INFINITY, f32::min);
    let max_x = corners.iter().map(|p| p.x).fold(f32::NEG_INFINITY, f32::max);
    let max_y = corners.iter().map(|p| p.y).fold(f32::NEG_INFINITY, f32::max);
    Some((min_x, min_y, max_x, max_y))
}

pub const FILL_RULE_NONZERO: u8 = 0;
pub const FILL_RULE_EVENODD: u8 = 1;

pub const GRADIENT_LINEAR: u8 = 0;
pub const GRADIENT_RADIAL: u8 = 1;
pub const GRADIENT_CONIC: u8 = 2;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZenithGradientStop {
    pub offset: f32,
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZenithPathCmd {
    pub op: u8,
    pub flags: u8,
    pub _pad: u16,
    pub a: f32,
    pub b: f32,
    pub c: f32,
    pub d: f32,
    pub e: f32,
    pub f: f32,
    pub g: f32,
    pub h: f32,
}

pub const PATH_CMD_CLOSE: u8 = 0;
pub const PATH_CMD_MOVE_TO: u8 = 1;
pub const PATH_CMD_LINE_TO: u8 = 2;
pub const PATH_CMD_QUAD_TO: u8 = 3;
pub const PATH_CMD_BEZIER_TO: u8 = 4;
pub const PATH_CMD_RECT: u8 = 5;
pub const PATH_CMD_ARC: u8 = 6;
pub const PATH_CMD_ARC_TO: u8 = 7;
pub const PATH_CMD_ELLIPSE: u8 = 8;
pub const PATH_CMD_ROUND_RECT: u8 = 9;

#[derive(Clone)]
enum PaintStyle {
    Solid([u8; 4]),
    Linear {
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        stops: Vec<(f32, [u8; 4])>,
    },
    Radial {
        x0: f32,
        y0: f32,
        r0: f32,
        x1: f32,
        y1: f32,
        r1: f32,
        stops: Vec<(f32, [u8; 4])>,
    },
    Conic {
        start_angle: f32,
        cx: f32,
        cy: f32,
        stops: Vec<(f32, [u8; 4])>,
    },
}

impl PaintStyle {
    fn is_solid(&self) -> bool {
        matches!(self, PaintStyle::Solid(_))
    }

    fn is_conic(&self) -> bool {
        matches!(self, PaintStyle::Conic { .. })
    }

    fn try_clone(&self) -> Option<Self> {
        Some(match self {
            PaintStyle::Solid(c) => PaintStyle::Solid(*c),
            PaintStyle::Linear { x0, y0, x1, y1, stops } => PaintStyle::Linear {
                x0: *x0,
                y0: *y0,
                x1: *x1,
                y1: *y1,
                stops: try_clone_slice(stops)?,
            },
            PaintStyle::Radial { x0, y0, r0, x1, y1, r1, stops } => PaintStyle::Radial {
                x0: *x0,
                y0: *y0,
                r0: *r0,
                x1: *x1,
                y1: *y1,
                r1: *r1,
                stops: try_clone_slice(stops)?,
            },
            PaintStyle::Conic { start_angle, cx, cy, stops } => PaintStyle::Conic {
                start_angle: *start_angle,
                cx: *cx,
                cy: *cy,
                stops: try_clone_slice(stops)?,
            },
        })
    }

    fn make_paint(&self, global_alpha: f32, blend_mode: BlendMode, transform: Transform) -> Option<Paint<'static>> {
        let alpha_scale = global_alpha.clamp(0.0, 1.0);
        let mut paint = Paint::default();
        paint.anti_alias = true;
        paint.blend_mode = blend_mode;

        match self {
            PaintStyle::Solid([r, g, b, a]) => {
                let fa = (*a as f32 / 255.0) * alpha_scale;
                paint.shader = Shader::SolidColor(Color::from_rgba(
                    *r as f32 / 255.0,
                    *g as f32 / 255.0,
                    *b as f32 / 255.0,
                    fa,
                )?);
                Some(paint)
            }
            PaintStyle::Linear { x0, y0, x1, y1, stops } => {
                let gstops = build_gradient_stops(stops, alpha_scale);
                if gstops.is_empty() {
                    return None;
                }
                let shader = LinearGradient::new(
                    Point::from_xy(*x0, *y0),
                    Point::from_xy(*x1, *y1),
                    gstops,
                    SpreadMode::Pad,
                    transform,
                )?;
                paint.shader = shader;
                Some(paint)
            }
            PaintStyle::Radial { x0, y0, r0, x1, y1, r1, stops } => {
                let gstops = build_gradient_stops(stops, alpha_scale);
                if gstops.is_empty() {
                    return None;
                }
                let shader = RadialGradient::new(
                    Point::from_xy(*x0, *y0),
                    r0.max(0.0),
                    Point::from_xy(*x1, *y1),
                    r1.max(0.0),
                    gstops,
                    SpreadMode::Pad,
                    transform,
                )?;
                paint.shader = shader;
                Some(paint)
            }
            PaintStyle::Conic { stops, .. } => {
                let (_, [r, g, b, a]) = stops.first().copied().unwrap_or((0.0, [0, 0, 0, 255]));
                let fa = (a as f32 / 255.0) * alpha_scale;
                paint.shader = Shader::SolidColor(Color::from_rgba(
                    r as f32 / 255.0,
                    g as f32 / 255.0,
                    b as f32 / 255.0,
                    fa,
                )?);
                Some(paint)
            }
        }
    }
}

fn build_gradient_stops(stops: &[(f32, [u8; 4])], alpha_scale: f32) -> Vec<GradientStop> {
    let mut sorted = Vec::new();
    if sorted.try_reserve_exact(stops.len()).is_err() {
        return Vec::new();
    }
    for &(o, c) in stops {
        if o.is_finite() && (0.0..=1.0).contains(&o) {
            sorted.push((o, c));
        }
    }
    sorted.sort_by(|a, b| a.0.total_cmp(&b.0));
    let mut out = Vec::new();
    if out.try_reserve_exact(sorted.len()).is_err() {
        return Vec::new();
    }
    for (offset, [r, g, b, a]) in sorted {
        if let Some(color) = Color::from_rgba(
            r as f32 / 255.0,
            g as f32 / 255.0,
            b as f32 / 255.0,
            (a as f32 / 255.0) * alpha_scale,
        ) {
            out.push(GradientStop::new(offset, color));
        }
    }
    out
}

#[derive(Clone)]
struct DrawState {
    transform: Transform,
    global_alpha: f32,
    blend_mode: BlendMode,
    fill_style: PaintStyle,
    stroke_style: PaintStyle,
    line_width: f32,
    line_cap: LineCap,
    line_join: LineJoin,
    miter_limit: f32,
    line_dash: Vec<f32>,
    line_dash_offset: f32,
    shadow_blur: f32,
    shadow_color: [u8; 4],
    shadow_offset_x: f32,
    shadow_offset_y: f32,
    font_family: String,
    font_size: f32,
    font_weight: f32,
    font_italic: bool,
    text_align: u8,
    text_baseline: u8,
    clip_mask: Option<Mask>,
}

impl Default for DrawState {
    fn default() -> Self {
        Self {
            transform: Transform::identity(),
            global_alpha: 1.0,
            blend_mode: BlendMode::SourceOver,
            fill_style: PaintStyle::Solid([0, 0, 0, 255]),
            stroke_style: PaintStyle::Solid([0, 0, 0, 255]),
            line_width: 1.0,
            line_cap: LineCap::Butt,
            line_join: LineJoin::Miter,
            miter_limit: 10.0,
            line_dash: Vec::new(),
            line_dash_offset: 0.0,
            shadow_blur: 0.0,
            shadow_color: [0, 0, 0, 0],
            shadow_offset_x: 0.0,
            shadow_offset_y: 0.0,
            font_family: "sans-serif".to_owned(),
            font_size: 10.0,
            font_weight: 400.0,
            font_italic: false,
            text_align: TEXT_ALIGN_START,
            text_baseline: TEXT_BASELINE_ALPHABETIC,
            clip_mask: None,
        }
    }
}

impl DrawState {
    fn make_stroke(&self) -> Stroke {
        let mut s = Stroke {
            width: self.line_width,
            miter_limit: self.miter_limit,
            line_cap: self.line_cap,
            line_join: self.line_join,
            dash: None,
        };
        if !self.line_dash.is_empty() && self.line_dash.iter().any(|&v| v > 0.0) {
            if let Some(dash) = try_clone_slice(&self.line_dash) {
                s.dash = StrokeDash::new(dash, self.line_dash_offset);
            }
        }
        s
    }

    fn try_clone(&self) -> Option<Self> {
        let mut font_family = String::new();
        font_family.try_reserve_exact(self.font_family.len()).ok()?;
        font_family.push_str(&self.font_family);
        let clip_mask = match &self.clip_mask {
            Some(m) => Some(try_clone_mask(m)?),
            None => None,
        };
        Some(Self {
            transform: self.transform,
            global_alpha: self.global_alpha,
            blend_mode: self.blend_mode,
            fill_style: self.fill_style.try_clone()?,
            stroke_style: self.stroke_style.try_clone()?,
            line_width: self.line_width,
            line_cap: self.line_cap,
            line_join: self.line_join,
            miter_limit: self.miter_limit,
            line_dash: try_clone_slice(&self.line_dash)?,
            line_dash_offset: self.line_dash_offset,
            shadow_blur: self.shadow_blur,
            shadow_color: self.shadow_color,
            shadow_offset_x: self.shadow_offset_x,
            shadow_offset_y: self.shadow_offset_y,
            font_family,
            font_size: self.font_size,
            font_weight: self.font_weight,
            font_italic: self.font_italic,
            text_align: self.text_align,
            text_baseline: self.text_baseline,
            clip_mask,
        })
    }

    fn has_shadow(&self) -> bool {
        self.shadow_color[3] > 0
            && (self.shadow_blur > 0.0 || self.shadow_offset_x != 0.0 || self.shadow_offset_y != 0.0)
    }
}

#[derive(Clone, Copy)]
enum PathVerb {
    MoveTo(f32, f32),
    LineTo(f32, f32),
    QuadTo(f32, f32, f32, f32),
    CubicTo(f32, f32, f32, f32, f32, f32),
    Close,
}

#[derive(Default, Clone)]
struct PathAcc {
    verbs: Vec<PathVerb>,
    current: Option<(f32, f32)>,
    subpath_start: Option<(f32, f32)>,
    has_curves: bool,
}

impl PathAcc {
    fn clear(&mut self) {
        self.verbs.clear();
        self.current = None;
        self.subpath_start = None;
        self.has_curves = false;
    }

    fn map_pt(t: Transform, x: f32, y: f32) -> (f32, f32) {
        let mut p = Point::from_xy(x, y);
        t.map_point(&mut p);
        (p.x, p.y)
    }

    fn move_to(&mut self, t: Transform, x: f32, y: f32) {
        if !x.is_finite() || !y.is_finite() {
            return;
        }
        let (px, py) = Self::map_pt(t, x, y);
        self.verbs.push(PathVerb::MoveTo(px, py));
        self.current = Some((px, py));
        self.subpath_start = Some((px, py));
    }

    fn line_to(&mut self, t: Transform, x: f32, y: f32) {
        if !x.is_finite() || !y.is_finite() {
            return;
        }
        let (px, py) = Self::map_pt(t, x, y);
        if self.current.is_none() {
            self.verbs.push(PathVerb::MoveTo(px, py));
            self.subpath_start = Some((px, py));
        } else {
            self.verbs.push(PathVerb::LineTo(px, py));
        }
        self.current = Some((px, py));
    }

    fn quad_to(&mut self, t: Transform, cpx: f32, cpy: f32, x: f32, y: f32) {
        if ![cpx, cpy, x, y].iter().all(|v| v.is_finite()) {
            return;
        }
        let (p_cpx, p_cpy) = Self::map_pt(t, cpx, cpy);
        let (px, py) = Self::map_pt(t, x, y);
        if self.current.is_none() {
            self.verbs.push(PathVerb::MoveTo(p_cpx, p_cpy));
            self.subpath_start = Some((p_cpx, p_cpy));
        }
        self.verbs.push(PathVerb::QuadTo(p_cpx, p_cpy, px, py));
        self.current = Some((px, py));
        self.has_curves = true;
    }

    fn cubic_to(&mut self, t: Transform, cp1x: f32, cp1y: f32, cp2x: f32, cp2y: f32, x: f32, y: f32) {
        if ![cp1x, cp1y, cp2x, cp2y, x, y].iter().all(|v| v.is_finite()) {
            return;
        }
        let (p1x, p1y) = Self::map_pt(t, cp1x, cp1y);
        let (p2x, p2y) = Self::map_pt(t, cp2x, cp2y);
        let (px, py) = Self::map_pt(t, x, y);
        if self.current.is_none() {
            self.verbs.push(PathVerb::MoveTo(p1x, p1y));
            self.subpath_start = Some((p1x, p1y));
        }
        self.verbs.push(PathVerb::CubicTo(p1x, p1y, p2x, p2y, px, py));
        self.current = Some((px, py));
        self.has_curves = true;
    }

    fn close(&mut self) {
        if let Some(start) = self.subpath_start {
            self.verbs.push(PathVerb::Close);
            self.current = Some(start);
        }
    }

    fn rect(&mut self, t: Transform, x: f32, y: f32, w: f32, h: f32) {
        if ![x, y, w, h].iter().all(|v| v.is_finite()) {
            return;
        }
        self.move_to(t, x, y);
        self.line_to(t, x + w, y);
        self.line_to(t, x + w, y + h);
        self.line_to(t, x, y + h);
        self.close();
    }

    fn round_rect(&mut self, t: Transform, x: f32, y: f32, w: f32, h: f32, radii: [f32; 4]) {
        if ![x, y, w, h].iter().all(|v| v.is_finite()) {
            return;
        }
        let max_r = (w.abs().min(h.abs())) * 0.5;
        let [tl, tr, br, bl] = radii.map(|r| if r.is_finite() && r > 0.0 { r.min(max_r) } else { 0.0 });
        if tl == 0.0 && tr == 0.0 && br == 0.0 && bl == 0.0 {
            self.rect(t, x, y, w, h);
            return;
        }
        let x0 = x.min(x + w);
        let y0 = y.min(y + h);
        let aw = w.abs();
        let ah = h.abs();
        self.move_to(t, x0 + tl, y0);
        self.line_to(t, x0 + aw - tr, y0);
        if tr > 0.0 {
            self.ellipse(t, x0 + aw - tr, y0 + tr, tr, tr, 0.0, -PI * 0.5, 0.0, false);
        }
        self.line_to(t, x0 + aw, y0 + ah - br);
        if br > 0.0 {
            self.ellipse(t, x0 + aw - br, y0 + ah - br, br, br, 0.0, 0.0, PI * 0.5, false);
        }
        self.line_to(t, x0 + bl, y0 + ah);
        if bl > 0.0 {
            self.ellipse(t, x0 + bl, y0 + ah - bl, bl, bl, 0.0, PI * 0.5, PI, false);
        }
        self.line_to(t, x0, y0 + tl);
        if tl > 0.0 {
            self.ellipse(t, x0 + tl, y0 + tl, tl, tl, 0.0, PI, PI * 1.5, false);
        }
        self.close();
        self.has_curves = true;
    }

    fn arc(&mut self, t: Transform, cx: f32, cy: f32, radius: f32, start: f32, end: f32, ccw: bool) {
        if radius < 0.0 {
            return;
        }
        self.ellipse(t, cx, cy, radius, radius, 0.0, start, end, ccw);
    }

    fn ellipse(
        &mut self,
        t: Transform,
        cx: f32,
        cy: f32,
        rx: f32,
        ry: f32,
        rotation: f32,
        start_angle: f32,
        end_angle: f32,
        ccw: bool,
    ) {
        if ![cx, cy, rx, ry, rotation, start_angle, end_angle]
            .iter()
            .all(|v| v.is_finite())
            || rx < 0.0
            || ry < 0.0
        {
            return;
        }
        let mut sweep = end_angle - start_angle;
        if ccw {
            if sweep <= -TAU {
                sweep = -TAU;
            } else {
                while sweep > 0.0 {
                    sweep -= TAU;
                }
                if sweep == 0.0 && end_angle != start_angle {
                    sweep = -TAU;
                }
            }
        } else if sweep >= TAU {
            sweep = TAU;
        } else {
            while sweep < 0.0 {
                sweep += TAU;
            }
            if sweep == 0.0 && end_angle != start_angle {
                sweep = TAU;
            }
        }

        let (rot_sin, rot_cos) = rotation.sin_cos();
        let ellipse_pt = |angle: f32| -> (f32, f32) {
            let (s, c) = angle.sin_cos();
            let lx = rx * c;
            let ly = ry * s;
            (cx + lx * rot_cos - ly * rot_sin, cy + lx * rot_sin + ly * rot_cos)
        };
        let ellipse_tan = |angle: f32| -> (f32, f32) {
            let (s, c) = angle.sin_cos();
            let dx = -rx * s;
            let dy = ry * c;
            (dx * rot_cos - dy * rot_sin, dx * rot_sin + dy * rot_cos)
        };

        let (sx, sy) = ellipse_pt(start_angle);
        if self.current.is_none() {
            self.move_to(t, sx, sy);
        } else {
            self.line_to(t, sx, sy);
        }

        if sweep.abs() < 1e-6 || (rx == 0.0 && ry == 0.0) {
            return;
        }

        let segs = ((sweep.abs() / (PI * 0.5)).ceil() as usize).clamp(1, 8);
        let delta = sweep / segs as f32;
        let alpha = (4.0 / 3.0) * (delta * 0.25).tan();
        let mut a0 = start_angle;
        for _ in 0..segs {
            let a1 = a0 + delta;
            let (x0, y0) = ellipse_pt(a0);
            let (x1, y1) = ellipse_pt(a1);
            let (tx0, ty0) = ellipse_tan(a0);
            let (tx1, ty1) = ellipse_tan(a1);
            self.cubic_to(
                t,
                x0 + alpha * tx0,
                y0 + alpha * ty0,
                x1 - alpha * tx1,
                y1 - alpha * ty1,
                x1,
                y1,
            );
            a0 = a1;
        }
        self.has_curves = true;
    }

    fn arc_to(&mut self, t: Transform, x1: f32, y1: f32, x2: f32, y2: f32, radius: f32) {
        if ![x1, y1, x2, y2, radius].iter().all(|v| v.is_finite()) || radius < 0.0 {
            return;
        }
        let inv = match t.invert() {
            Some(inv) => inv,
            None => return,
        };
        let Some((cur_dx, cur_dy)) = self.current else {
            self.move_to(t, x1, y1);
            return;
        };
        let mut p0 = Point::from_xy(cur_dx, cur_dy);
        inv.map_point(&mut p0);
        let (x0, y0) = (p0.x, p0.y);

        let v0x = x0 - x1;
        let v0y = y0 - y1;
        let v1x = x2 - x1;
        let v1y = y2 - y1;
        let len0 = v0x.hypot(v0y);
        let len1 = v1x.hypot(v1y);
        if len0 < 1e-6 || len1 < 1e-6 || radius == 0.0 {
            self.line_to(t, x1, y1);
            return;
        }
        let u0x = v0x / len0;
        let u0y = v0y / len0;
        let u1x = v1x / len1;
        let u1y = v1y / len1;
        let cross = u0x * u1y - u0y * u1x;
        if cross.abs() < 1e-6 {
            self.line_to(t, x1, y1);
            return;
        }
        let dot = (u0x * u1x + u0y * u1y).clamp(-1.0, 1.0);
        let half_angle = dot.acos() * 0.5;
        let dist = radius / half_angle.tan();
        let t0x = x1 + u0x * dist;
        let t0y = y1 + u0y * dist;
        let t1x = x1 + u1x * dist;
        let t1y = y1 + u1y * dist;

        let sign = if cross > 0.0 { -1.0 } else { 1.0 };
        let cx = t0x + (-u0y * sign) * radius;
        let cy = t0y + (u0x * sign) * radius;
        let start_angle = (t0y - cy).atan2(t0x - cx);
        let end_angle = (t1y - cy).atan2(t1x - cx);
        self.line_to(t, t0x, t0y);
        self.arc(t, cx, cy, radius, start_angle, end_angle, cross > 0.0);
    }

    fn replay_cmds(&mut self, t: Transform, cmds: &[ZenithPathCmd]) {
        for cmd in cmds {
            match cmd.op {
                PATH_CMD_CLOSE => self.close(),
                PATH_CMD_MOVE_TO => self.move_to(t, cmd.a, cmd.b),
                PATH_CMD_LINE_TO => self.line_to(t, cmd.a, cmd.b),
                PATH_CMD_QUAD_TO => self.quad_to(t, cmd.a, cmd.b, cmd.c, cmd.d),
                PATH_CMD_BEZIER_TO => self.cubic_to(t, cmd.a, cmd.b, cmd.c, cmd.d, cmd.e, cmd.f),
                PATH_CMD_RECT => self.rect(t, cmd.a, cmd.b, cmd.c, cmd.d),
                PATH_CMD_ARC => self.arc(t, cmd.a, cmd.b, cmd.c, cmd.d, cmd.e, cmd.flags != 0),
                PATH_CMD_ARC_TO => self.arc_to(t, cmd.a, cmd.b, cmd.c, cmd.d, cmd.e),
                PATH_CMD_ELLIPSE => {
                    self.ellipse(t, cmd.a, cmd.b, cmd.c, cmd.d, cmd.e, cmd.f, cmd.g, cmd.flags != 0)
                }
                PATH_CMD_ROUND_RECT => {
                    self.round_rect(t, cmd.a, cmd.b, cmd.c, cmd.d, [cmd.e, cmd.f, cmd.g, cmd.h])
                }
                _ => {}
            }
        }
    }

    fn to_tiny_path(&self) -> Option<Path> {
        let mut pb = PathBuilder::new();
        for &v in &self.verbs {
            match v {
                PathVerb::MoveTo(x, y) => pb.move_to(x, y),
                PathVerb::LineTo(x, y) => pb.line_to(x, y),
                PathVerb::QuadTo(cx, cy, x, y) => pb.quad_to(cx, cy, x, y),
                PathVerb::CubicTo(c1x, c1y, c2x, c2y, x, y) => pb.cubic_to(c1x, c1y, c2x, c2y, x, y),
                PathVerb::Close => pb.close(),
            }
        }
        pb.finish()
    }

    fn flatten(&self) -> Vec<((f32, f32), (f32, f32))> {
        let mut segs = Vec::new();
        let mut start: Option<(f32, f32)> = None;
        let mut cur: Option<(f32, f32)> = None;
        for &v in &self.verbs {
            match v {
                PathVerb::MoveTo(x, y) => {
                    if let (Some(c), Some(s)) = (cur, start) {
                        if (c.0 - s.0).abs() > 1e-5 || (c.1 - s.1).abs() > 1e-5 {
                            segs.push((c, s));
                        }
                    }
                    start = Some((x, y));
                    cur = Some((x, y));
                }
                PathVerb::LineTo(x, y) => {
                    if let Some(c) = cur {
                        segs.push((c, (x, y)));
                    }
                    cur = Some((x, y));
                }
                PathVerb::QuadTo(cx, cy, x, y) => {
                    if let Some((x0, y0)) = cur {
                        let mut prev = (x0, y0);
                        for i in 1..=16 {
                            let t = i as f32 / 16.0;
                            let mt = 1.0 - t;
                            let px = mt * mt * x0 + 2.0 * mt * t * cx + t * t * x;
                            let py = mt * mt * y0 + 2.0 * mt * t * cy + t * t * y;
                            segs.push((prev, (px, py)));
                            prev = (px, py);
                        }
                    }
                    cur = Some((x, y));
                }
                PathVerb::CubicTo(c1x, c1y, c2x, c2y, x, y) => {
                    if let Some((x0, y0)) = cur {
                        let mut prev = (x0, y0);
                        for i in 1..=20 {
                            let t = i as f32 / 20.0;
                            let mt = 1.0 - t;
                            let px = mt * mt * mt * x0
                                + 3.0 * mt * mt * t * c1x
                                + 3.0 * mt * t * t * c2x
                                + t * t * t * x;
                            let py = mt * mt * mt * y0
                                + 3.0 * mt * mt * t * c1y
                                + 3.0 * mt * t * t * c2y
                                + t * t * t * y;
                            segs.push((prev, (px, py)));
                            prev = (px, py);
                        }
                    }
                    cur = Some((x, y));
                }
                PathVerb::Close => {
                    if let (Some(c), Some(s)) = (cur, start) {
                        segs.push((c, s));
                        cur = Some(s);
                    }
                }
            }
        }
        if let (Some(c), Some(s)) = (cur, start) {
            if (c.0 - s.0).abs() > 1e-5 || (c.1 - s.1).abs() > 1e-5 {
                segs.push((c, s));
            }
        }
        segs
    }

    fn contains_point(&self, px: f32, py: f32, even_odd: bool) -> bool {
        if !px.is_finite() || !py.is_finite() || self.verbs.is_empty() {
            return false;
        }
        let segs = self.flatten();
        let mut winding: i32 = 0;
        for ((x0, y0), (x1, y1)) in segs {
            if y0 <= py {
                if y1 > py && is_left(x0, y0, x1, y1, px, py) > 0.0 {
                    winding += 1;
                }
            } else if y1 <= py && is_left(x0, y0, x1, y1, px, py) < 0.0 {
                winding -= 1;
            }
        }
        if even_odd {
            (winding & 1) != 0
        } else {
            winding != 0
        }
    }

    fn stroke_contains_point(&self, px: f32, py: f32, half_width: f32) -> bool {
        if !px.is_finite() || !py.is_finite() || self.verbs.is_empty() || !(half_width > 0.0) {
            return false;
        }
        let max_d2 = half_width * half_width;
        for ((x0, y0), (x1, y1)) in self.flatten() {
            if dist_sq_point_segment(px, py, x0, y0, x1, y1) <= max_d2 {
                return true;
            }
        }
        false
    }
}

fn is_left(x0: f32, y0: f32, x1: f32, y1: f32, px: f32, py: f32) -> f32 {
    (x1 - x0) * (py - y0) - (px - x0) * (y1 - y0)
}

fn dist_sq_point_segment(px: f32, py: f32, x0: f32, y0: f32, x1: f32, y1: f32) -> f32 {
    let dx = x1 - x0;
    let dy = y1 - y0;
    let len2 = dx * dx + dy * dy;
    if len2 < 1e-12 {
        return (px - x0) * (px - x0) + (py - y0) * (py - y0);
    }
    let t = (((px - x0) * dx + (py - y0) * dy) / len2).clamp(0.0, 1.0);
    let qx = x0 + t * dx;
    let qy = y0 + t * dy;
    (px - qx) * (px - qx) + (py - qy) * (py - qy)
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum PixelPerturb {
    Protected,
    Eligible,
}

pub struct Canvas2D {
    width: u32,
    height: u32,
    pixmap: Option<Pixmap>,
    perturbable: Vec<PixelPerturb>,
    put_exact: Option<Vec<u8>>,
    put_mask: Vec<u8>,
    state: DrawState,
    stack: Vec<DrawState>,
    path: PathAcc,
    fcx: Option<FontContext>,
    lcx: LayoutContext<[u8; 4]>,
}

impl Canvas2D {
    pub fn new(width: u32, height: u32) -> Self {
        Self {
            width,
            height,
            pixmap: None,
            perturbable: Vec::new(),
            put_exact: None,
            put_mask: Vec::new(),
            state: DrawState::default(),
            stack: Vec::new(),
            path: PathAcc::default(),
            fcx: None,
            lcx: LayoutContext::new(),
        }
    }

    fn has_valid_bitmap(&self) -> bool {
        self.width > 0
            && self.height > 0
            && self.width <= MAX_CANVAS_DIM
            && self.height <= MAX_CANVAS_DIM
            && (self.width as u64) * (self.height as u64) <= MAX_CANVAS_AREA
    }

    pub fn backing_bytes(&self) -> usize {
        let pixmap_bytes = self.pixmap.as_ref().map_or(0, |pm| pm.data().len());
        let perturb_bytes = self.perturbable.len() * std::mem::size_of::<PixelPerturb>();
        let put_exact_bytes = self.put_exact.as_ref().map_or(0, Vec::len);
        let put_mask_bytes = self.put_mask.len();
        pixmap_bytes
            .saturating_add(perturb_bytes)
            .saturating_add(put_exact_bytes)
            .saturating_add(put_mask_bytes)
    }

    fn ensure_pixmap(&mut self) -> bool {
        if !self.has_valid_bitmap() {
            return false;
        }
        if self.pixmap.is_none() {
            let Some(npx) = (self.width as usize).checked_mul(self.height as usize) else {
                return false;
            };
            let Some(pm) = try_pixmap(self.width, self.height) else {
                return false;
            };
            let Some(perturbable) = try_vec_filled(PixelPerturb::Protected, npx) else {
                return false;
            };
            self.pixmap = Some(pm);
            self.perturbable = perturbable;
            self.put_exact = None;
            self.put_mask = Vec::new();
        }
        true
    }

    pub fn resize(&mut self, width: u32, height: u32) {
        self.width = width;
        self.height = height;
        self.pixmap = None;
        self.perturbable = Vec::new();
        self.put_exact = None;
        self.put_mask = Vec::new();
        self.state = DrawState::default();
        self.stack.clear();
        self.path.clear();
    }

    fn stroke_padding(&self) -> f32 {
        let half_w = self.state.line_width.max(0.0) * 0.5;
        let join_pad = match self.state.line_join {
            LineJoin::Miter | LineJoin::MiterClip => half_w * self.state.miter_limit.max(1.0),
            LineJoin::Round | LineJoin::Bevel => half_w,
        };
        let cap_pad = match self.state.line_cap {
            LineCap::Square => half_w * std::f32::consts::SQRT_2,
            LineCap::Round | LineCap::Butt => half_w,
        };
        join_pad.max(cap_pad)
    }

    fn shadow_blur_radius(&self) -> usize {
        if self.state.shadow_blur > 0.5 {
            (self.state.shadow_blur * 0.5).clamp(1.0, 16.0) as usize
        } else {
            0
        }
    }

    fn dirty_rect_for_bounds(
        &self,
        min_x: f32,
        min_y: f32,
        max_x: f32,
        max_y: f32,
        is_stroke: bool,
        allow_shadow: bool,
        is_conic: bool,
    ) -> Option<DirtyRect> {
        if (is_conic || (allow_shadow && self.state.has_shadow()))
            && is_unbounded_blend(self.state.blend_mode)
        {
            return Some(DirtyRect::full(self.width, self.height));
        }
        if ![min_x, min_y, max_x, max_y].iter().all(|v| v.is_finite()) {
            return Some(DirtyRect::full(self.width, self.height));
        }
        let mut x0 = min_x;
        let mut y0 = min_y;
        let mut x1 = max_x;
        let mut y1 = max_y;

        if is_stroke {
            let pad = self.stroke_padding();
            x0 -= pad;
            y0 -= pad;
            x1 += pad;
            y1 += pad;
        }

        if allow_shadow && self.state.has_shadow() {
            let blur_rad = self.shadow_blur_radius() as f32;
            let sx0 = x0 + self.state.shadow_offset_x - blur_rad;
            let sy0 = y0 + self.state.shadow_offset_y - blur_rad;
            let sx1 = x1 + self.state.shadow_offset_x + blur_rad;
            let sy1 = y1 + self.state.shadow_offset_y + blur_rad;
            x0 = x0.min(sx0);
            y0 = y0.min(sy0);
            x1 = x1.max(sx1);
            y1 = y1.max(sy1);
        }

        DirtyRect::from_f32_bounds(x0, y0, x1, y1, self.width, self.height)
    }

    fn shadow_region_for_path(&self, path: &Path, is_stroke: bool) -> Option<DirtyRect> {
        if is_unbounded_blend(self.state.blend_mode) {
            return Some(DirtyRect::full(self.width, self.height));
        }
        let b = path.bounds();
        let stroke_pad = if is_stroke { self.stroke_padding() } else { 0.0 };
        let blur_margin = (self.shadow_blur_radius() as f32) * 2.0;
        let pad = stroke_pad + blur_margin;
        DirtyRect::from_f32_bounds(
            b.left() + self.state.shadow_offset_x - pad,
            b.top() + self.state.shadow_offset_y - pad,
            b.right() + self.state.shadow_offset_x + pad,
            b.bottom() + self.state.shadow_offset_y + pad,
            self.width,
            self.height,
        )
    }

    fn snapshot_region(&self, rect: DirtyRect) -> Option<Vec<u8>> {
        let pm = self.pixmap.as_ref()?;
        let rw = rect.width() as usize;
        let rh = rect.height() as usize;
        if rw == 0 || rh == 0 {
            return None;
        }
        let byte_len = rw.checked_mul(rh)?.checked_mul(4)?;
        let mut buf = try_vec_zeroed(byte_len)?;
        let src = pm.data();
        let src_stride = self.width as usize * 4;
        let row_bytes = rw * 4;
        for row in 0..rh {
            let sy = rect.y0 as usize + row;
            let so = sy * src_stride + rect.x0 as usize * 4;
            let doff = row * row_bytes;
            buf[doff..doff + row_bytes].copy_from_slice(&src[so..so + row_bytes]);
        }
        Some(buf)
    }

    fn mark_after_draw_region(&mut self, rect: DirtyRect, before: &[u8], mode: PixelPerturb) {
        let Some(pm) = self.pixmap.as_ref() else {
            return;
        };
        let rw = rect.width() as usize;
        let rh = rect.height() as usize;
        let after = pm.data();
        let canvas_w = self.width as usize;
        let has_put = self.put_exact.is_some();
        for row in 0..rh {
            let y = rect.y0 as usize + row;
            let base_idx = y * canvas_w + rect.x0 as usize;
            let before_row = row * rw * 4;
            for col in 0..rw {
                let idx = base_idx + col;
                let ao = idx * 4;
                let bo = before_row + col * 4;
                if after[ao..ao + 4] != before[bo..bo + 4] {
                    if has_put && idx < self.put_mask.len() {
                        self.put_mask[idx] = 0;
                    }
                    self.perturbable[idx] = if after[ao + 3] == 0 {
                        PixelPerturb::Protected
                    } else {
                        mode
                    };
                }
            }
        }
    }

    fn draw_shadow_if_needed(&mut self, path: &Path, is_stroke: bool, rule: FillRule) {
        if !self.state.has_shadow() {
            return;
        }
        let Some(sr) = self.shadow_region_for_path(path, is_stroke) else {
            return;
        };
        let Some(mut tmp) = try_pixmap(sr.width(), sr.height()) else {
            return;
        };
        let [sr_r, sg, sb, sa] = self.state.shadow_color;
        let fa = (sa as f32 / 255.0) * self.state.global_alpha.clamp(0.0, 1.0);
        let Some(sc) = Color::from_rgba(
            sr_r as f32 / 255.0,
            sg as f32 / 255.0,
            sb as f32 / 255.0,
            fa,
        ) else {
            return;
        };
        let mut paint = Paint::default();
        paint.anti_alias = true;
        paint.shader = Shader::SolidColor(sc);
        let offset = Transform::from_translate(
            self.state.shadow_offset_x - sr.x0 as f32,
            self.state.shadow_offset_y - sr.y0 as f32,
        );
        if is_stroke {
            let stroke = self.state.make_stroke();
            tmp.stroke_path(path, &paint, &stroke, offset, None);
        } else {
            tmp.fill_path(path, &paint, rule, offset, None);
        }
        let blur_rad = self.shadow_blur_radius();
        if blur_rad > 0 {
            box_blur_premul(&mut tmp, blur_rad);
        }
        if let Some(pm) = self.pixmap.as_mut() {
            let pp = PixmapPaint {
                opacity: 1.0,
                blend_mode: self.state.blend_mode,
                quality: FilterQuality::Nearest,
            };
            pm.draw_pixmap(
                sr.x0 as i32,
                sr.y0 as i32,
                tmp.as_ref(),
                &pp,
                Transform::identity(),
                self.state.clip_mask.as_ref(),
            );
        }
    }

    fn fill_conic_path(&mut self, path: &Path, rule: FillRule, region: DirtyRect) {
        let PaintStyle::Conic { start_angle, cx, cy, ref stops } = self.state.fill_style else {
            return;
        };
        if stops.is_empty() {
            return;
        }
        let mut sorted = Vec::new();
        if sorted.try_reserve_exact(stops.len()).is_err() {
            return;
        }
        for &(o, c) in stops {
            if o.is_finite() && (0.0..=1.0).contains(&o) {
                sorted.push((o, c));
            }
        }
        sorted.sort_by(|a, b| a.0.total_cmp(&b.0));
        if sorted.is_empty() {
            return;
        }
        let rw = region.width();
        let rh = region.height();
        let Some(mut mask) = try_mask(rw, rh) else {
            return;
        };
        mask.fill_path(
            path,
            rule,
            true,
            Transform::from_translate(-(region.x0 as f32), -(region.y0 as f32)),
        );
        let Some(mut layer) = try_pixmap(rw, rh) else {
            return;
        };
        let inv = self.state.transform.invert().unwrap_or_else(Transform::identity);
        let alpha_scale = self.state.global_alpha.clamp(0.0, 1.0);
        let mdata = mask.data();
        let lpixels = layer.pixels_mut();
        for ry in 0..rh {
            let y = region.y0 + ry;
            for rx in 0..rw {
                let idx = (ry * rw + rx) as usize;
                let cov = mdata[idx];
                if cov == 0 {
                    continue;
                }
                let x = region.x0 + rx;
                let mut pt = Point::from_xy(x as f32 + 0.5, y as f32 + 0.5);
                inv.map_point(&mut pt);
                let mut ang = (pt.y - cy).atan2(pt.x - cx) - start_angle;
                while ang < 0.0 {
                    ang += TAU;
                }
                while ang >= TAU {
                    ang -= TAU;
                }
                let t = ang / TAU;
                let [r, g, b, a] = sample_stops(&sorted, t);
                let fa = ((a as f32 / 255.0) * alpha_scale * (cov as f32 / 255.0)).clamp(0.0, 1.0);
                let au8 = (fa * 255.0).round() as u8;
                lpixels[idx] = ColorU8::from_rgba(r, g, b, au8).premultiply();
            }
        }
        if let Some(pm) = self.pixmap.as_mut() {
            let pp = PixmapPaint {
                opacity: 1.0,
                blend_mode: self.state.blend_mode,
                quality: FilterQuality::Nearest,
            };
            pm.draw_pixmap(
                region.x0 as i32,
                region.y0 as i32,
                layer.as_ref(),
                &pp,
                Transform::identity(),
                self.state.clip_mask.as_ref(),
            );
        }
    }

    pub fn clear_rect(&mut self, x: f32, y: f32, w: f32, h: f32) {
        if ![x, y, w, h].iter().all(|v| v.is_finite()) || w == 0.0 || h == 0.0 {
            return;
        }
        if !self.ensure_pixmap() {
            return;
        }
        let mut acc = PathAcc::default();
        acc.rect(self.state.transform, x, y, w, h);
        let Some(path) = acc.to_tiny_path() else {
            return;
        };
        let b = path.bounds();
        let Some(dirty) = DirtyRect::from_f32_bounds(b.left(), b.top(), b.right(), b.bottom(), self.width, self.height) else {
            return;
        };
        let Some(before) = self.snapshot_region(dirty) else {
            return;
        };
        let mut paint = Paint::default();
        paint.anti_alias = false;
        paint.blend_mode = BlendMode::Clear;
        paint.shader = Shader::SolidColor(Color::TRANSPARENT);
        if let Some(pm) = self.pixmap.as_mut() {
            pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), self.state.clip_mask.as_ref());
        }
        self.mark_after_draw_region(dirty, &before, PixelPerturb::Protected);
    }

    pub fn fill_rect(&mut self, x: f32, y: f32, w: f32, h: f32) {
        if ![x, y, w, h].iter().all(|v| v.is_finite()) || w == 0.0 || h == 0.0 {
            return;
        }
        if !self.ensure_pixmap() {
            return;
        }
        let mut acc = PathAcc::default();
        acc.rect(self.state.transform, x, y, w, h);
        let Some(path) = acc.to_tiny_path() else {
            return;
        };
        let b = path.bounds();
        let is_conic = self.state.fill_style.is_conic();
        let Some(dirty) = self.dirty_rect_for_bounds(b.left(), b.top(), b.right(), b.bottom(), false, true, is_conic) else {
            return;
        };
        let is_gradient = !self.state.fill_style.is_solid();
        let perturb = if is_gradient || self.state.has_shadow() {
            PixelPerturb::Eligible
        } else {
            PixelPerturb::Protected
        };
        let Some(before) = self.snapshot_region(dirty) else {
            return;
        };
        self.draw_shadow_if_needed(&path, false, FillRule::Winding);
        if is_conic {
            self.fill_conic_path(&path, FillRule::Winding, dirty);
        } else if let Some(mut paint) = self.state.fill_style.make_paint(
            self.state.global_alpha,
            self.state.blend_mode,
            self.state.transform,
        ) {
            if !is_gradient && is_axis_aligned_int_rect(self.state.transform, x, y, w, h) {
                paint.anti_alias = false;
            }
            if let Some(pm) = self.pixmap.as_mut() {
                pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), self.state.clip_mask.as_ref());
            }
        }
        self.mark_after_draw_region(dirty, &before, perturb);
    }

    pub fn stroke_rect(&mut self, x: f32, y: f32, w: f32, h: f32) {
        if ![x, y, w, h].iter().all(|v| v.is_finite()) || (w == 0.0 && h == 0.0) {
            return;
        }
        if !self.ensure_pixmap() {
            return;
        }
        let mut acc = PathAcc::default();
        acc.rect(self.state.transform, x, y, w, h);
        let Some(path) = acc.to_tiny_path() else {
            return;
        };
        let b = path.bounds();
        let Some(dirty) = self.dirty_rect_for_bounds(b.left(), b.top(), b.right(), b.bottom(), true, true, false) else {
            return;
        };
        let perturb = if self.state.stroke_style.is_solid() && !self.state.has_shadow() {
            PixelPerturb::Protected
        } else {
            PixelPerturb::Eligible
        };
        let Some(before) = self.snapshot_region(dirty) else {
            return;
        };
        self.draw_shadow_if_needed(&path, true, FillRule::Winding);
        if let Some(paint) = self.state.stroke_style.make_paint(
            self.state.global_alpha,
            self.state.blend_mode,
            self.state.transform,
        ) {
            let stroke = self.state.make_stroke();
            if let Some(pm) = self.pixmap.as_mut() {
                pm.stroke_path(&path, &paint, &stroke, Transform::identity(), self.state.clip_mask.as_ref());
            }
        }
        self.mark_after_draw_region(dirty, &before, perturb);
    }

    fn build_tiny_path(&self, custom_cmds: Option<&[ZenithPathCmd]>) -> Option<(Path, bool)> {
        if let Some(cmds) = custom_cmds {
            let mut acc = PathAcc::default();
            acc.replay_cmds(self.state.transform, cmds);
            return acc.to_tiny_path().map(|p| (p, acc.has_curves));
        }
        self.path.to_tiny_path().map(|p| (p, self.path.has_curves))
    }

    pub fn fill_path(&mut self, custom_cmds: Option<&[ZenithPathCmd]>, fill_rule: u8) {
        if !self.ensure_pixmap() {
            return;
        }
        let Some((path, has_curves)) = self.build_tiny_path(custom_cmds) else {
            return;
        };
        let b = path.bounds();
        let is_conic = self.state.fill_style.is_conic();
        let Some(dirty) = self.dirty_rect_for_bounds(b.left(), b.top(), b.right(), b.bottom(), false, true, is_conic) else {
            return;
        };
        let rule = if fill_rule == FILL_RULE_EVENODD {
            FillRule::EvenOdd
        } else {
            FillRule::Winding
        };
        let perturb = if has_curves || !self.state.fill_style.is_solid() || self.state.has_shadow() {
            PixelPerturb::Eligible
        } else {
            PixelPerturb::Protected
        };
        let Some(before) = self.snapshot_region(dirty) else {
            return;
        };
        self.draw_shadow_if_needed(&path, false, rule);
        if is_conic {
            self.fill_conic_path(&path, rule, dirty);
        } else if let Some(paint) = self.state.fill_style.make_paint(
            self.state.global_alpha,
            self.state.blend_mode,
            self.state.transform,
        ) {
            if let Some(pm) = self.pixmap.as_mut() {
                pm.fill_path(&path, &paint, rule, Transform::identity(), self.state.clip_mask.as_ref());
            }
        }
        self.mark_after_draw_region(dirty, &before, perturb);
    }

    pub fn stroke_path(&mut self, custom_cmds: Option<&[ZenithPathCmd]>) {
        if !self.ensure_pixmap() {
            return;
        }
        let Some((path, has_curves)) = self.build_tiny_path(custom_cmds) else {
            return;
        };
        let b = path.bounds();
        let Some(dirty) = self.dirty_rect_for_bounds(b.left(), b.top(), b.right(), b.bottom(), true, true, false) else {
            return;
        };
        let perturb = if has_curves || !self.state.stroke_style.is_solid() || self.state.has_shadow() {
            PixelPerturb::Eligible
        } else {
            PixelPerturb::Protected
        };
        let Some(before) = self.snapshot_region(dirty) else {
            return;
        };
        self.draw_shadow_if_needed(&path, true, FillRule::Winding);
        if let Some(paint) = self.state.stroke_style.make_paint(
            self.state.global_alpha,
            self.state.blend_mode,
            self.state.transform,
        ) {
            let stroke = self.state.make_stroke();
            if let Some(pm) = self.pixmap.as_mut() {
                pm.stroke_path(&path, &paint, &stroke, Transform::identity(), self.state.clip_mask.as_ref());
            }
        }
        self.mark_after_draw_region(dirty, &before, perturb);
    }

    pub fn clip_path(&mut self, custom_cmds: Option<&[ZenithPathCmd]>, fill_rule: u8) {
        if !self.has_valid_bitmap() {
            return;
        }
        let Some((path, _)) = self.build_tiny_path(custom_cmds) else {
            return;
        };
        let rule = if fill_rule == FILL_RULE_EVENODD {
            FillRule::EvenOdd
        } else {
            FillRule::Winding
        };
        if let Some(mask) = self.state.clip_mask.as_mut() {
            mask.intersect_path(&path, rule, true, Transform::identity());
        } else if let Some(mut mask) = try_mask(self.width, self.height) {
            mask.fill_path(&path, rule, true, Transform::identity());
            self.state.clip_mask = Some(mask);
        }
    }

    pub fn draw_text(&mut self, text: &str, x: f32, y: f32, max_width: f32, is_stroke: bool) {
        if text.is_empty() || !x.is_finite() || !y.is_finite() || !(self.state.font_size > 0.0) {
            return;
        }
        if max_width.is_finite() && max_width <= 0.0 {
            return;
        }
        if !self.ensure_pixmap() {
            return;
        }

        let fcx = self.fcx.get_or_insert_with(font_metrics::new_font_context);
        let families = font_metrics::build_family_list(&self.state.font_family);
        let style = TextStyle {
            font_family: FontFamily::List(Cow::Owned(families)),
            font_size: self.state.font_size,
            font_weight: FontWeight::new(self.state.font_weight),
            font_style: if self.state.font_italic {
                FontStyle::Italic
            } else {
                FontStyle::Normal
            },
            line_height: LineHeight::MetricsRelative(1.0),
            brush: [0, 0, 0, 255],
            ..Default::default()
        };
        let mut builder = self.lcx.tree_builder(fcx, 1.0, false, &style);
        builder.set_white_space_mode(WhiteSpaceCollapse::Preserve);
        builder.push_text(text);
        let mut layout = builder.build().0;
        layout.break_all_lines(None);

        let Some(line) = layout.lines().next() else {
            return;
        };
        let advance = line.metrics().advance;
        let x_scale = if max_width.is_finite() && max_width > 0.0 && advance > max_width {
            max_width / advance
        } else {
            1.0
        };
        let drawn_w = advance * x_scale;
        let align_dx = match self.state.text_align {
            TEXT_ALIGN_RIGHT | TEXT_ALIGN_END => -drawn_w,
            TEXT_ALIGN_CENTER => -drawn_w * 0.5,
            _ => 0.0,
        };

        let mut font_ascent = self.state.font_size * 0.8;
        let mut font_descent = self.state.font_size * 0.2;
        for item in line.items() {
            if let PositionedLayoutItem::GlyphRun(gr) = item {
                let rm = gr.run().metrics();
                font_ascent = rm.ascent.abs();
                font_descent = rm.descent.abs();
                break;
            }
        }
        let baseline_dy = font_metrics::baseline_offset_y(
            self.state.text_baseline,
            font_ascent as f64,
            font_descent as f64,
        ) as f32;

        let paint_style = if is_stroke {
            &self.state.stroke_style
        } else {
            &self.state.fill_style
        };
        let Some(paint) = paint_style.make_paint(
            self.state.global_alpha,
            self.state.blend_mode,
            self.state.transform,
        ) else {
            return;
        };

        let base_transform = self
            .state
            .transform
            .pre_translate(x + align_dx, y + baseline_dy)
            .pre_scale(x_scale, 1.0);
        let stroke_cfg = if is_stroke {
            Some(self.state.make_stroke())
        } else {
            None
        };

        let mut vector_paths: Vec<(Path, Transform)> = Vec::new();
        let mut bitmap_draws: Vec<(Pixmap, Transform)> = Vec::new();

        for item in line.items() {
            let PositionedLayoutItem::GlyphRun(gr) = item else {
                continue;
            };
            let run = gr.run();
            let font = run.font();
            let run_size = run.font_size();
            let Ok(font_ref) = skrifa::FontRef::from_index(font.data.as_ref(), font.index) else {
                continue;
            };
            let location = font_metrics::run_location(run.normalized_coords());
            let loc_ref = LocationRef::from(&location);
            let outlines = font_ref.outline_glyphs();
            let upem = font_ref
                .metrics(Size::unscaled(), loc_ref)
                .units_per_em as f32;
            let scale = if upem > 0.0 { run_size / upem } else { 0.0 };
            let skew = run
                .synthesis()
                .skew()
                .map(|deg| deg.to_radians().tan())
                .unwrap_or(0.0);
            let bitmap_strikes = BitmapStrikes::new(&font_ref);

            let mut pen_x = gr.offset();
            for glyph in gr.glyphs() {
                let gx = pen_x + glyph.x;
                let gy = -glyph.y;
                pen_x += glyph.advance;

                let gid = GlyphId::new(glyph.id);
                if scale > 0.0 {
                    if let Some(og) = outlines.get(gid) {
                        let mut pen = PathPen(PathBuilder::new());
                        if og
                            .draw(
                                DrawSettings::unhinted(Size::unscaled(), loc_ref),
                                &mut pen,
                            )
                            .is_ok()
                        {
                            if let Some(path) = pen.0.finish() {
                                let gt = Transform::from_row(
                                    scale,
                                    0.0,
                                    skew * scale,
                                    -scale,
                                    gx,
                                    gy,
                                );
                                vector_paths.push((path, base_transform.pre_concat(gt)));
                                continue;
                            }
                        }
                    }
                }
                if !bitmap_strikes.is_empty() {
                    if let Some(bg) = bitmap_strikes.glyph_for_size(Size::new(run_size), gid) {
                        if let BitmapData::Png(png_bytes) = bg.data {
                            if let Ok(emoji_pm) = Pixmap::decode_png(png_bytes) {
                                if bg.ppem_y > 0.0 {
                                    let bscale = run_size / bg.ppem_y;
                                    let top_y = gy - font_ascent;
                                    let bt = base_transform
                                        .pre_translate(gx, top_y)
                                        .pre_scale(bscale, bscale);
                                    bitmap_draws.push((emoji_pm, bt));
                                }
                            }
                        }
                    }
                }
            }
        }

        let mut min_x = f32::INFINITY;
        let mut min_y = f32::INFINITY;
        let mut max_x = f32::NEG_INFINITY;
        let mut max_y = f32::NEG_INFINITY;
        for (path, tf) in &vector_paths {
            let pb = path.bounds();
            if let Some((lx, ly, rx, ry)) = map_rect_bounds(*tf, pb.left(), pb.top(), pb.right(), pb.bottom()) {
                min_x = min_x.min(lx);
                min_y = min_y.min(ly);
                max_x = max_x.max(rx);
                max_y = max_y.max(ry);
            }
        }
        for (emoji_pm, tf) in &bitmap_draws {
            if let Some((lx, ly, rx, ry)) =
                map_rect_bounds(*tf, 0.0, 0.0, emoji_pm.width() as f32, emoji_pm.height() as f32)
            {
                min_x = min_x.min(lx);
                min_y = min_y.min(ly);
                max_x = max_x.max(rx);
                max_y = max_y.max(ry);
            }
        }
        if !(min_x <= max_x && min_y <= max_y) {
            return;
        }
        let Some(dirty) = self.dirty_rect_for_bounds(min_x, min_y, max_x, max_y, is_stroke, true, false) else {
            return;
        };
        let Some(before) = self.snapshot_region(dirty) else {
            return;
        };

        if self.state.has_shadow() {
            for (path, tf) in &vector_paths {
                if let Some(tpath) = path.clone().transform(*tf) {
                    self.draw_shadow_if_needed(&tpath, is_stroke, FillRule::Winding);
                }
            }
        }

        if let Some(pm) = self.pixmap.as_mut() {
            let clip = self.state.clip_mask.as_ref();
            for (path, tf) in &vector_paths {
                if let Some(ref stroke) = stroke_cfg {
                    if let Some(tpath) = path.clone().transform(*tf) {
                        pm.stroke_path(&tpath, &paint, stroke, Transform::identity(), clip);
                    }
                } else {
                    pm.fill_path(path, &paint, FillRule::Winding, *tf, clip);
                }
            }
            for (emoji_pm, tf) in &bitmap_draws {
                let pp = PixmapPaint {
                    opacity: self.state.global_alpha.clamp(0.0, 1.0),
                    blend_mode: self.state.blend_mode,
                    quality: FilterQuality::Bilinear,
                };
                pm.draw_pixmap(0, 0, emoji_pm.as_ref(), &pp, *tf, clip);
            }
        }
        self.mark_after_draw_region(dirty, &before, PixelPerturb::Eligible);
    }

    pub fn put_image_data(
        &mut self,
        rgba: &[u8],
        src_w: u32,
        src_h: u32,
        dx: i32,
        dy: i32,
        dirty_x: i32,
        dirty_y: i32,
        dirty_w: i32,
        dirty_h: i32,
    ) {
        if src_w == 0 || src_h == 0 || rgba.len() < (src_w as usize) * (src_h as usize) * 4 {
            return;
        }
        if !self.ensure_pixmap() {
            return;
        }

        // Normalize negative dirty rect per HTML Canvas 2D spec.
        let (mut d_x, mut d_w) = (dirty_x, dirty_w);
        if d_w < 0 {
            d_x = d_x.saturating_add(d_w);
            d_w = -d_w;
        }
        let (mut d_y, mut d_h) = (dirty_y, dirty_h);
        if d_h < 0 {
            d_y = d_y.saturating_add(d_h);
            d_h = -d_h;
        }

        let sx0 = d_x.max(0);
        let sy0 = d_y.max(0);
        let sx1 = d_x.saturating_add(d_w).min(src_w as i32);
        let sy1 = d_y.saturating_add(d_h).min(src_h as i32);
        if sx0 >= sx1 || sy0 >= sy1 {
            return;
        }

        let Some(npx) = (self.width as usize).checked_mul(self.height as usize) else {
            return;
        };
        if self.put_exact.is_none() || self.put_mask.len() != npx {
            let exact_buf = if self.put_exact.is_none() {
                let Some(byte_len) = npx.checked_mul(4) else {
                    return;
                };
                let Some(buf) = try_vec_zeroed(byte_len) else {
                    return;
                };
                Some(buf)
            } else {
                None
            };
            let mask_buf = if self.put_mask.len() != npx {
                let Some(buf) = try_vec_zeroed(npx) else {
                    return;
                };
                Some(buf)
            } else {
                None
            };
            if let Some(buf) = exact_buf {
                self.put_exact = Some(buf);
            }
            if let Some(buf) = mask_buf {
                self.put_mask = buf;
            }
        }
        let Some(exact) = self.put_exact.as_mut() else {
            return;
        };
        let Some(pm) = self.pixmap.as_mut() else {
            return;
        };
        let pixels = pm.pixels_mut();

        for sy in sy0..sy1 {
            let ty = dy.saturating_add(sy);
            if ty < 0 || ty >= self.height as i32 {
                continue;
            }
            for sx in sx0..sx1 {
                let tx = dx.saturating_add(sx);
                if tx < 0 || tx >= self.width as i32 {
                    continue;
                }
                let si = ((sy as usize) * (src_w as usize) + (sx as usize)) * 4;
                let ti = (ty as usize) * (self.width as usize) + (tx as usize);
                let r = rgba[si];
                let g = rgba[si + 1];
                let b = rgba[si + 2];
                let a = rgba[si + 3];
                pixels[ti] = ColorU8::from_rgba(r, g, b, a).premultiply();
                self.perturbable[ti] = PixelPerturb::Protected;
                exact[ti * 4] = r;
                exact[ti * 4 + 1] = g;
                exact[ti * 4 + 2] = b;
                exact[ti * 4 + 3] = a;
                self.put_mask[ti] = 1;
            }
        }
    }

    fn read_pixel_straight(&self, x: u32, y: u32, seed: u64) -> [u8; 4] {
        let Some(pm) = self.pixmap.as_ref() else {
            return [0, 0, 0, 0];
        };
        let idx = (y as usize) * (self.width as usize) + (x as usize);
        if let Some(exact) = self.put_exact.as_ref() {
            if idx < self.put_mask.len() && self.put_mask[idx] != 0 {
                let o = idx * 4;
                return [exact[o], exact[o + 1], exact[o + 2], exact[o + 3]];
            }
        }
        let c = pm.pixels()[idx].demultiply();
        let rgba = [c.red(), c.green(), c.blue(), c.alpha()];
        let pert = self.perturbable.get(idx).copied().unwrap_or(PixelPerturb::Protected);
        perturb_pixel(seed, x, y, rgba, pert)
    }

    pub fn get_image_data(&self, sx: i32, sy: i32, sw: u32, sh: u32, seed: u64, out: &mut [u8]) {
        let needed = (sw as usize).saturating_mul(sh as usize).saturating_mul(4);
        if out.len() < needed {
            return;
        }
        out[..needed].fill(0);
        if self.pixmap.is_none() {
            return;
        }
        for row in 0..sh {
            let cy = sy.saturating_add(row as i32);
            if cy < 0 || cy >= self.height as i32 {
                continue;
            }
            for col in 0..sw {
                let cx = sx.saturating_add(col as i32);
                if cx < 0 || cx >= self.width as i32 {
                    continue;
                }
                let px = self.read_pixel_straight(cx as u32, cy as u32, seed);
                let di = ((row as usize) * (sw as usize) + (col as usize)) * 4;
                out[di..di + 4].copy_from_slice(&px);
            }
        }
    }

    pub fn draw_image_canvas(
        &mut self,
        src: &Canvas2D,
        sx: f32,
        sy: f32,
        sw: f32,
        sh: f32,
        dx: f32,
        dy: f32,
        dw: f32,
        dh: f32,
    ) {
        if ![sx, sy, sw, sh, dx, dy, dw, dh].iter().all(|v| v.is_finite())
            || sw == 0.0
            || sh == 0.0
            || dw == 0.0
            || dh == 0.0
        {
            return;
        }
        let Some(src_pm) = src.pixmap.as_ref() else {
            return;
        };
        self.draw_pixmap_rect(src_pm, sx, sy, sw, sh, dx, dy, dw, dh);
    }

    pub fn draw_image_self(
        &mut self,
        sx: f32,
        sy: f32,
        sw: f32,
        sh: f32,
        dx: f32,
        dy: f32,
        dw: f32,
        dh: f32,
    ) {
        if ![sx, sy, sw, sh, dx, dy, dw, dh].iter().all(|v| v.is_finite())
            || sw == 0.0
            || sh == 0.0
            || dw == 0.0
            || dh == 0.0
        {
            return;
        }
        let Some(crop) = self.pixmap.as_ref().and_then(|pm| {
            let (x0, y0, x1, y1) = clamped_source_rect(pm, sx, sy, sw, sh)?;
            copy_pixmap_subrect(pm, x0, y0, x1, y1)
        }) else {
            return;
        };
        self.draw_cropped_pixmap(&crop, dx, dy, dw, dh);
    }

    fn draw_pixmap_rect(
        &mut self,
        src_pm: &Pixmap,
        sx: f32,
        sy: f32,
        sw: f32,
        sh: f32,
        dx: f32,
        dy: f32,
        dw: f32,
        dh: f32,
    ) {
        let Some((x0, y0, x1, y1)) = clamped_source_rect(src_pm, sx, sy, sw, sh) else {
            return;
        };
        if x0 == 0 && y0 == 0 && x1 == src_pm.width() && y1 == src_pm.height() {
            self.draw_cropped_pixmap(src_pm, dx, dy, dw, dh);
            return;
        }
        let Some(crop) = copy_pixmap_subrect(src_pm, x0, y0, x1, y1) else {
            return;
        };
        self.draw_cropped_pixmap(&crop, dx, dy, dw, dh);
    }

    fn draw_cropped_pixmap(&mut self, src_crop: &Pixmap, dx: f32, dy: f32, dw: f32, dh: f32) {
        if !self.ensure_pixmap() {
            return;
        }
        let cw = src_crop.width();
        let ch = src_crop.height();
        if cw == 0 || ch == 0 {
            return;
        }
        let tf = self
            .state
            .transform
            .pre_translate(dx, dy)
            .pre_scale(dw / cw as f32, dh / ch as f32);
        let Some((min_x, min_y, max_x, max_y)) = map_rect_bounds(tf, 0.0, 0.0, cw as f32, ch as f32) else {
            return;
        };
        let Some(dirty) = DirtyRect::from_f32_bounds(min_x, min_y, max_x, max_y, self.width, self.height) else {
            return;
        };
        let Some(before) = self.snapshot_region(dirty) else {
            return;
        };
        let pp = PixmapPaint {
            opacity: self.state.global_alpha.clamp(0.0, 1.0),
            blend_mode: self.state.blend_mode,
            quality: FilterQuality::Bilinear,
        };
        if let Some(pm) = self.pixmap.as_mut() {
            pm.draw_pixmap(0, 0, src_crop.as_ref(), &pp, tf, self.state.clip_mask.as_ref());
        }
        self.mark_after_draw_region(dirty, &before, PixelPerturb::Protected);
    }

    pub fn encode_png(&self, seed: u64, sink: &mut impl Write) -> i32 {
        if !self.has_valid_bitmap() {
            return RC_INVALID;
        }
        encode_rgba_png(self.width, self.height, sink, |y, row_buf| {
            if self.pixmap.is_none() {
                row_buf.fill(0);
            } else {
                for x in 0..self.width {
                    let px = self.read_pixel_straight(x, y, seed);
                    let o = (x as usize) * 4;
                    row_buf[o..o + 4].copy_from_slice(&px);
                }
            }
        })
    }
}

fn clamped_source_rect(src_pm: &Pixmap, sx: f32, sy: f32, sw: f32, sh: f32) -> Option<(u32, u32, u32, u32)> {
    let x0 = sx.min(sx + sw).floor().max(0.0) as u32;
    let y0 = sy.min(sy + sh).floor().max(0.0) as u32;
    let x1 = sx.max(sx + sw).ceil().min(src_pm.width() as f32) as u32;
    let y1 = sy.max(sy + sh).ceil().min(src_pm.height() as f32) as u32;
    if x0 >= x1 || y0 >= y1 {
        None
    } else {
        Some((x0, y0, x1, y1))
    }
}

fn copy_pixmap_subrect(src_pm: &Pixmap, x0: u32, y0: u32, x1: u32, y1: u32) -> Option<Pixmap> {
    let cw = x1 - x0;
    let ch = y1 - y0;
    let mut crop = try_pixmap(cw, ch)?;
    let src_stride = src_pm.width() as usize * 4;
    let dst_stride = cw as usize * 4;
    for row in 0..ch as usize {
        let so = (y0 as usize + row) * src_stride + x0 as usize * 4;
        let doff = row * dst_stride;
        crop.data_mut()[doff..doff + dst_stride]
            .copy_from_slice(&src_pm.data()[so..so + dst_stride]);
    }
    Some(crop)
}

fn encode_rgba_png(
    width: u32,
    height: u32,
    sink: &mut impl Write,
    mut fill_row: impl FnMut(u32, &mut [u8]),
) -> i32 {
    if width == 0
        || height == 0
        || width > MAX_CANVAS_DIM
        || height > MAX_CANVAS_DIM
        || (width as u64) * (height as u64) > MAX_CANVAS_AREA
    {
        return RC_INVALID;
    }
    let Some(mut row) = (width as usize).checked_mul(4).and_then(try_vec_zeroed) else {
        return RC_INVALID;
    };
    let mut enc = png::Encoder::new(sink, width, height);
    enc.set_color(png::ColorType::Rgba);
    enc.set_depth(png::BitDepth::Eight);
    enc.set_deflate_compression(png::DeflateCompression::Level(2));
    enc.set_filter(png::Filter::Adaptive);
    let res = (|| -> Result<(), png::EncodingError> {
        let mut writer = enc.write_header()?;
        let mut sw = writer.stream_writer()?;
        for y in 0..height {
            fill_row(y, &mut row);
            sw.write_all(&row)?;
        }
        sw.finish()?;
        writer.finish()
    })();
    if res.is_ok() {
        RC_OK
    } else {
        RC_ENCODE_FAILED
    }
}

fn sample_stops(sorted: &[(f32, [u8; 4])], t: f32) -> [u8; 4] {
    if t <= sorted[0].0 {
        return sorted[0].1;
    }
    let last = sorted[sorted.len() - 1];
    if t >= last.0 {
        return last.1;
    }
    for win in sorted.windows(2) {
        let (t0, c0) = win[0];
        let (t1, c1) = win[1];
        if t >= t0 && t <= t1 {
            let span = (t1 - t0).max(1e-6);
            let f = ((t - t0) / span).clamp(0.0, 1.0);
            return [
                (c0[0] as f32 + (c1[0] as f32 - c0[0] as f32) * f).round() as u8,
                (c0[1] as f32 + (c1[1] as f32 - c0[1] as f32) * f).round() as u8,
                (c0[2] as f32 + (c1[2] as f32 - c0[2] as f32) * f).round() as u8,
                (c0[3] as f32 + (c1[3] as f32 - c0[3] as f32) * f).round() as u8,
            ];
        }
    }
    last.1
}

fn is_axis_aligned_int_rect(t: Transform, x: f32, y: f32, w: f32, h: f32) -> bool {
    if t.kx.abs() > 1e-5 || t.ky.abs() > 1e-5 {
        return false;
    }
    let x0 = x * t.sx + t.tx;
    let y0 = y * t.sy + t.ty;
    let x1 = (x + w) * t.sx + t.tx;
    let y1 = (y + h) * t.sy + t.ty;
    (x0 - x0.round()).abs() < 1e-4
        && (y0 - y0.round()).abs() < 1e-4
        && (x1 - x1.round()).abs() < 1e-4
        && (y1 - y1.round()).abs() < 1e-4
}

fn box_blur_premul(pm: &mut Pixmap, radius: usize) {
    let w = pm.width() as usize;
    let h = pm.height() as usize;
    if w == 0 || h == 0 || radius == 0 {
        return;
    }
    let Some(mut tmp) = w.checked_mul(h).and_then(|n| n.checked_mul(4)).and_then(try_vec_zeroed) else {
        return;
    };
    let src = pm.data();
    for y in 0..h {
        for x in 0..w {
            let x0 = x.saturating_sub(radius);
            let x1 = (x + radius).min(w - 1);
            let count = (x1 - x0 + 1) as u32;
            let mut sum = [0u32; 4];
            for xi in x0..=x1 {
                let o = (y * w + xi) * 4;
                for c in 0..4 {
                    sum[c] += src[o + c] as u32;
                }
            }
            let o = (y * w + x) * 4;
            for c in 0..4 {
                tmp[o + c] = (sum[c] / count) as u8;
            }
        }
    }
    let dst = pm.data_mut();
    for y in 0..h {
        let y0 = y.saturating_sub(radius);
        let y1 = (y + radius).min(h - 1);
        let count = (y1 - y0 + 1) as u32;
        for x in 0..w {
            let mut sum = [0u32; 4];
            for yi in y0..=y1 {
                let o = (yi * w + x) * 4;
                for c in 0..4 {
                    sum[c] += tmp[o + c] as u32;
                }
            }
            let o = (y * w + x) * 4;
            let a = (sum[3] / count) as u8;
            let r = ((sum[0] / count) as u8).min(a);
            let g = ((sum[1] / count) as u8).min(a);
            let b = ((sum[2] / count) as u8).min(a);
            dst[o] = r;
            dst[o + 1] = g;
            dst[o + 2] = b;
            dst[o + 3] = a;
        }
    }
}

#[inline]
fn splitmix64(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9e3779b97f4a7c15);
    x = (x ^ (x >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94d049bb133111eb);
    x ^ (x >> 31)
}

#[inline]
fn perturb_pixel(seed: u64, x: u32, y: u32, mut rgba: [u8; 4], mode: PixelPerturb) -> [u8; 4] {
    if seed == 0 || mode == PixelPerturb::Protected || rgba[3] == 0 {
        return rgba;
    }
    let packed = u32::from_le_bytes(rgba) as u64;
    let key = seed ^ ((x as u64) << 32) ^ (y as u64) ^ packed.wrapping_mul(0x9e3779b9);
    let h = splitmix64(key);
    if (h & 7) != 0 {
        return rgba;
    }
    let ch = ((h >> 3) % 3) as usize;
    let delta: i16 = if (h & 64) != 0 { 1 } else { -1 };
    let v = (rgba[ch] as i16 + delta).clamp(0, 255) as u8;
    rgba[ch] = v;
    rgba
}

struct PathPen(PathBuilder);

impl OutlinePen for PathPen {
    fn move_to(&mut self, x: f32, y: f32) {
        self.0.move_to(x, y);
    }
    fn line_to(&mut self, x: f32, y: f32) {
        self.0.line_to(x, y);
    }
    fn quad_to(&mut self, cx0: f32, cy0: f32, x: f32, y: f32) {
        self.0.quad_to(cx0, cy0, x, y);
    }
    fn curve_to(&mut self, cx0: f32, cy0: f32, cx1: f32, cy1: f32, x: f32, y: f32) {
        self.0.cubic_to(cx0, cy0, cx1, cy1, x, y);
    }
    fn close(&mut self) {
        self.0.close();
    }
}

fn parse_blend_mode(name: &str) -> Option<BlendMode> {
    match name {
        "source-over" => Some(BlendMode::SourceOver),
        "source-in" => Some(BlendMode::SourceIn),
        "source-out" => Some(BlendMode::SourceOut),
        "source-atop" => Some(BlendMode::SourceAtop),
        "destination-over" => Some(BlendMode::DestinationOver),
        "destination-in" => Some(BlendMode::DestinationIn),
        "destination-out" => Some(BlendMode::DestinationOut),
        "destination-atop" => Some(BlendMode::DestinationAtop),
        "lighter" => Some(BlendMode::Plus),
        "copy" => Some(BlendMode::Source),
        "xor" => Some(BlendMode::Xor),
        "multiply" => Some(BlendMode::Multiply),
        "screen" => Some(BlendMode::Screen),
        "overlay" => Some(BlendMode::Overlay),
        "darken" => Some(BlendMode::Darken),
        "lighten" => Some(BlendMode::Lighten),
        "color-dodge" => Some(BlendMode::ColorDodge),
        "color-burn" => Some(BlendMode::ColorBurn),
        "hard-light" => Some(BlendMode::HardLight),
        "soft-light" => Some(BlendMode::SoftLight),
        "difference" => Some(BlendMode::Difference),
        "exclusion" => Some(BlendMode::Exclusion),
        "hue" => Some(BlendMode::Hue),
        "saturation" => Some(BlendMode::Saturation),
        "color" => Some(BlendMode::Color),
        "luminosity" => Some(BlendMode::Luminosity),
        _ => None,
    }
}

struct WriteSink {
    ctx: *mut c_void,
    write: LpWriteFn,
    failed: bool,
}

impl Write for WriteSink {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        if self.failed || !(self.write)(self.ctx, buf.as_ptr(), buf.len()) {
            self.failed = true;
            return Err(std::io::ErrorKind::Other.into());
        }
        Ok(buf.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

unsafe fn slice_str<'a>(ptr: *const u8, len: usize) -> &'a str {
    if ptr.is_null() || len == 0 {
        return "";
    }
    std::str::from_utf8(std::slice::from_raw_parts(ptr, len)).unwrap_or("")
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_create(width: u32, height: u32) -> *mut Canvas2D {
    match std::panic::catch_unwind(|| Canvas2D::new(width, height)) {
        Ok(c) => Box::into_raw(Box::new(c)),
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_destroy(c: *mut Canvas2D) {
    if !c.is_null() {
        drop(Box::from_raw(c));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_backing_bytes(c: *const Canvas2D) -> usize {
    match c.as_ref() {
        Some(c) => c.backing_bytes(),
        None => 0,
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_resize(c: *mut Canvas2D, width: u32, height: u32) {
    if let Some(c) = c.as_mut() {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| c.resize(width, height)));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_save(c: *mut Canvas2D) {
    if let Some(c) = c.as_mut() {
        if let Some(cloned) = c.state.try_clone() {
            if c.stack.try_reserve(1).is_ok() {
                c.stack.push(cloned);
            }
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_restore(c: *mut Canvas2D) {
    if let Some(c) = c.as_mut() {
        if let Some(prev) = c.stack.pop() {
            c.state = prev;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_reset_transform(c: *mut Canvas2D) {
    if let Some(c) = c.as_mut() {
        c.state.transform = Transform::identity();
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_transform(
    c: *mut Canvas2D,
    a: f32,
    b: f32,
    cc: f32,
    d: f32,
    e: f32,
    f: f32,
) {
    if let Some(c) = c.as_mut() {
        if [a, b, cc, d, e, f].iter().all(|v| v.is_finite()) {
            c.state.transform = Transform::from_row(a, b, cc, d, e, f);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_transform(
    c: *mut Canvas2D,
    a: f32,
    b: f32,
    cc: f32,
    d: f32,
    e: f32,
    f: f32,
) {
    if let Some(c) = c.as_mut() {
        if [a, b, cc, d, e, f].iter().all(|v| v.is_finite()) {
            c.state.transform = c.state.transform.pre_concat(Transform::from_row(a, b, cc, d, e, f));
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_translate(c: *mut Canvas2D, x: f32, y: f32) {
    if let Some(c) = c.as_mut() {
        if x.is_finite() && y.is_finite() {
            c.state.transform = c.state.transform.pre_translate(x, y);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_scale(c: *mut Canvas2D, x: f32, y: f32) {
    if let Some(c) = c.as_mut() {
        if x.is_finite() && y.is_finite() {
            c.state.transform = c.state.transform.pre_scale(x, y);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_rotate(c: *mut Canvas2D, angle_rad: f32) {
    if let Some(c) = c.as_mut() {
        if angle_rad.is_finite() {
            let (s, cs) = angle_rad.sin_cos();
            c.state.transform = c.state.transform.pre_concat(Transform::from_row(cs, s, -s, cs, 0.0, 0.0));
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_global_alpha(c: *mut Canvas2D, alpha: f32) {
    if let Some(c) = c.as_mut() {
        if alpha.is_finite() && (0.0..=1.0).contains(&alpha) {
            c.state.global_alpha = alpha;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_composite_op(
    c: *mut Canvas2D,
    name_ptr: *const u8,
    name_len: usize,
) -> bool {
    let Some(c) = c.as_mut() else {
        return false;
    };
    if let Some(bm) = parse_blend_mode(slice_str(name_ptr, name_len)) {
        c.state.blend_mode = bm;
        true
    } else {
        false
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_solid_style(
    c: *mut Canvas2D,
    is_stroke: bool,
    r: u8,
    g: u8,
    b: u8,
    a: u8,
) {
    if let Some(c) = c.as_mut() {
        let style = PaintStyle::Solid([r, g, b, a]);
        if is_stroke {
            c.state.stroke_style = style;
        } else {
            c.state.fill_style = style;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_gradient_style(
    c: *mut Canvas2D,
    is_stroke: bool,
    kind: u8,
    p0: f32,
    p1: f32,
    p2: f32,
    p3: f32,
    p4: f32,
    p5: f32,
    stops_ptr: *const ZenithGradientStop,
    stops_len: usize,
) {
    let Some(c) = c.as_mut() else {
        return;
    };
    let mut stops = Vec::new();
    if !stops_ptr.is_null() && stops_len > 0 {
        if stops.try_reserve_exact(stops_len).is_err() {
            return;
        }
        for s in std::slice::from_raw_parts(stops_ptr, stops_len) {
            stops.push((s.offset, [s.r, s.g, s.b, s.a]));
        }
    }
    let style = match kind {
        GRADIENT_LINEAR => PaintStyle::Linear { x0: p0, y0: p1, x1: p2, y1: p3, stops },
        GRADIENT_RADIAL => PaintStyle::Radial { x0: p0, y0: p1, r0: p2, x1: p3, y1: p4, r1: p5, stops },
        GRADIENT_CONIC => PaintStyle::Conic { start_angle: p0, cx: p1, cy: p2, stops },
        _ => return,
    };
    if is_stroke {
        c.state.stroke_style = style;
    } else {
        c.state.fill_style = style;
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_line_style(
    c: *mut Canvas2D,
    line_width: f32,
    line_cap: u8,
    line_join: u8,
    miter_limit: f32,
    dash_offset: f32,
) {
    if let Some(c) = c.as_mut() {
        if line_width.is_finite() && line_width > 0.0 {
            c.state.line_width = line_width;
        }
        c.state.line_cap = match line_cap {
            1 => LineCap::Round,
            2 => LineCap::Square,
            _ => LineCap::Butt,
        };
        c.state.line_join = match line_join {
            1 => LineJoin::Round,
            2 => LineJoin::Bevel,
            _ => LineJoin::Miter,
        };
        if miter_limit.is_finite() && miter_limit > 0.0 {
            c.state.miter_limit = miter_limit;
        }
        if dash_offset.is_finite() {
            c.state.line_dash_offset = dash_offset;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_line_dash(
    c: *mut Canvas2D,
    dash_ptr: *const f64,
    dash_len: usize,
) {
    if let Some(c) = c.as_mut() {
        if dash_ptr.is_null() || dash_len == 0 {
            c.state.line_dash.clear();
        } else {
            let mut dash = Vec::new();
            if dash.try_reserve_exact(dash_len).is_err() {
                return;
            }
            for &v in std::slice::from_raw_parts(dash_ptr, dash_len) {
                dash.push(v as f32);
            }
            c.state.line_dash = dash;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_shadow(
    c: *mut Canvas2D,
    blur: f32,
    offset_x: f32,
    offset_y: f32,
    r: u8,
    g: u8,
    b: u8,
    a: u8,
) {
    if let Some(c) = c.as_mut() {
        if blur.is_finite() && blur >= 0.0 {
            c.state.shadow_blur = blur;
        }
        if offset_x.is_finite() {
            c.state.shadow_offset_x = offset_x;
        }
        if offset_y.is_finite() {
            c.state.shadow_offset_y = offset_y;
        }
        c.state.shadow_color = [r, g, b, a];
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_font(
    c: *mut Canvas2D,
    family_ptr: *const u8,
    family_len: usize,
    font_size: f32,
    weight: f32,
    italic: bool,
) {
    if let Some(c) = c.as_mut() {
        c.state.font_family = slice_str(family_ptr, family_len).to_owned();
        if font_size.is_finite() && font_size >= 0.0 {
            c.state.font_size = font_size;
        }
        if weight.is_finite() && weight > 0.0 {
            c.state.font_weight = weight;
        }
        c.state.font_italic = italic;
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_set_text_style(
    c: *mut Canvas2D,
    text_align: u8,
    text_baseline: u8,
) {
    if let Some(c) = c.as_mut() {
        c.state.text_align = text_align;
        c.state.text_baseline = text_baseline;
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_begin_path(c: *mut Canvas2D) {
    if let Some(c) = c.as_mut() {
        c.path.clear();
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_close_path(c: *mut Canvas2D) {
    if let Some(c) = c.as_mut() {
        c.path.close();
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_move_to(c: *mut Canvas2D, x: f32, y: f32) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.move_to(t, x, y);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_line_to(c: *mut Canvas2D, x: f32, y: f32) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.line_to(t, x, y);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_quad_to(
    c: *mut Canvas2D,
    cpx: f32,
    cpy: f32,
    x: f32,
    y: f32,
) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.quad_to(t, cpx, cpy, x, y);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_bezier_to(
    c: *mut Canvas2D,
    cp1x: f32,
    cp1y: f32,
    cp2x: f32,
    cp2y: f32,
    x: f32,
    y: f32,
) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.cubic_to(t, cp1x, cp1y, cp2x, cp2y, x, y);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_arc(
    c: *mut Canvas2D,
    x: f32,
    y: f32,
    radius: f32,
    start: f32,
    end: f32,
    ccw: bool,
) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.arc(t, x, y, radius, start, end, ccw);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_arc_to(
    c: *mut Canvas2D,
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
    radius: f32,
) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.arc_to(t, x1, y1, x2, y2, radius);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_ellipse(
    c: *mut Canvas2D,
    x: f32,
    y: f32,
    rx: f32,
    ry: f32,
    rotation: f32,
    start: f32,
    end: f32,
    ccw: bool,
) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.ellipse(t, x, y, rx, ry, rotation, start, end, ccw);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_rect(c: *mut Canvas2D, x: f32, y: f32, w: f32, h: f32) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.rect(t, x, y, w, h);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_round_rect(
    c: *mut Canvas2D,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    r0: f32,
    r1: f32,
    r2: f32,
    r3: f32,
) {
    if let Some(c) = c.as_mut() {
        let t = c.state.transform;
        c.path.round_rect(t, x, y, w, h, [r0, r1, r2, r3]);
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_clear_rect(c: *mut Canvas2D, x: f32, y: f32, w: f32, h: f32) {
    if let Some(c) = c.as_mut() {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| c.clear_rect(x, y, w, h)));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_fill_rect(c: *mut Canvas2D, x: f32, y: f32, w: f32, h: f32) {
    if let Some(c) = c.as_mut() {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| c.fill_rect(x, y, w, h)));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_stroke_rect(c: *mut Canvas2D, x: f32, y: f32, w: f32, h: f32) {
    if let Some(c) = c.as_mut() {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| c.stroke_rect(x, y, w, h)));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_fill(
    c: *mut Canvas2D,
    cmds_ptr: *const ZenithPathCmd,
    cmds_len: usize,
    fill_rule: u8,
) {
    if let Some(c) = c.as_mut() {
        let custom = if !cmds_ptr.is_null() {
            Some(std::slice::from_raw_parts(cmds_ptr, cmds_len))
        } else {
            None
        };
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            c.fill_path(custom, fill_rule)
        }));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_stroke(
    c: *mut Canvas2D,
    cmds_ptr: *const ZenithPathCmd,
    cmds_len: usize,
) {
    if let Some(c) = c.as_mut() {
        let custom = if !cmds_ptr.is_null() {
            Some(std::slice::from_raw_parts(cmds_ptr, cmds_len))
        } else {
            None
        };
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| c.stroke_path(custom)));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_clip(
    c: *mut Canvas2D,
    cmds_ptr: *const ZenithPathCmd,
    cmds_len: usize,
    fill_rule: u8,
) {
    if let Some(c) = c.as_mut() {
        let custom = if !cmds_ptr.is_null() {
            Some(std::slice::from_raw_parts(cmds_ptr, cmds_len))
        } else {
            None
        };
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            c.clip_path(custom, fill_rule)
        }));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_is_point_in_path(
    c: *const Canvas2D,
    cmds_ptr: *const ZenithPathCmd,
    cmds_len: usize,
    x: f32,
    y: f32,
    fill_rule: u8,
) -> bool {
    let Some(c) = c.as_ref() else {
        return false;
    };
    let even_odd = fill_rule == FILL_RULE_EVENODD;
    if !cmds_ptr.is_null() {
        let cmds = std::slice::from_raw_parts(cmds_ptr, cmds_len);
        let mut acc = PathAcc::default();
        acc.replay_cmds(c.state.transform, cmds);
        acc.contains_point(x, y, even_odd)
    } else {
        c.path.contains_point(x, y, even_odd)
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_is_point_in_stroke(
    c: *const Canvas2D,
    cmds_ptr: *const ZenithPathCmd,
    cmds_len: usize,
    x: f32,
    y: f32,
) -> bool {
    let Some(c) = c.as_ref() else {
        return false;
    };
    let half_w = c.state.line_width * 0.5;
    if !cmds_ptr.is_null() {
        let cmds = std::slice::from_raw_parts(cmds_ptr, cmds_len);
        let mut acc = PathAcc::default();
        acc.replay_cmds(c.state.transform, cmds);
        acc.stroke_contains_point(x, y, half_w)
    } else {
        c.path.stroke_contains_point(x, y, half_w)
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_fill_text(
    c: *mut Canvas2D,
    text_ptr: *const u8,
    text_len: usize,
    x: f32,
    y: f32,
    max_width: f32,
) {
    if let Some(c) = c.as_mut() {
        let text = slice_str(text_ptr, text_len);
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            c.draw_text(text, x, y, max_width, false)
        }));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_stroke_text(
    c: *mut Canvas2D,
    text_ptr: *const u8,
    text_len: usize,
    x: f32,
    y: f32,
    max_width: f32,
) {
    if let Some(c) = c.as_mut() {
        let text = slice_str(text_ptr, text_len);
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            c.draw_text(text, x, y, max_width, true)
        }));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_put_image_data(
    c: *mut Canvas2D,
    rgba_ptr: *const u8,
    rgba_len: usize,
    src_w: u32,
    src_h: u32,
    dx: i32,
    dy: i32,
    dirty_x: i32,
    dirty_y: i32,
    dirty_w: i32,
    dirty_h: i32,
) {
    if let Some(c) = c.as_mut() {
        if rgba_ptr.is_null() || rgba_len == 0 {
            return;
        }
        let rgba = std::slice::from_raw_parts(rgba_ptr, rgba_len);
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            c.put_image_data(rgba, src_w, src_h, dx, dy, dirty_x, dirty_y, dirty_w, dirty_h)
        }));
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_get_image_data(
    c: *const Canvas2D,
    sx: i32,
    sy: i32,
    sw: u32,
    sh: u32,
    seed: u64,
    out_ptr: *mut u8,
    out_len: usize,
) -> bool {
    let Some(c) = c.as_ref() else {
        return false;
    };
    if out_ptr.is_null() || out_len == 0 {
        return false;
    }
    let out = std::slice::from_raw_parts_mut(out_ptr, out_len);
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        c.get_image_data(sx, sy, sw, sh, seed, out)
    }))
    .is_ok()
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_draw_image_canvas(
    dst: *mut Canvas2D,
    src: *const Canvas2D,
    sx: f32,
    sy: f32,
    sw: f32,
    sh: f32,
    dx: f32,
    dy: f32,
    dw: f32,
    dh: f32,
) {
    if dst.is_null() || src.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if std::ptr::eq(dst as *const Canvas2D, src) {
            (*dst).draw_image_self(sx, sy, sw, sh, dx, dy, dw, dh);
        } else {
            (*dst).draw_image_canvas(&*src, sx, sy, sw, sh, dx, dy, dw, dh);
        }
    }));
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_to_png(
    c: *const Canvas2D,
    seed: u64,
    ctx: *mut c_void,
    write: LpWriteFn,
) -> i32 {
    let Some(c) = c.as_ref() else {
        return RC_INVALID;
    };
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let mut sink = WriteSink {
            ctx,
            write,
            failed: false,
        };
        let rc = c.encode_png(seed, &mut sink);
        if sink.failed {
            RC_WRITE_REFUSED
        } else {
            rc
        }
    }))
    .unwrap_or(RC_PANIC)
}

#[no_mangle]
pub unsafe extern "C" fn zenith_canvas2d_blank_png(
    width: u32,
    height: u32,
    ctx: *mut c_void,
    write: LpWriteFn,
) -> i32 {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let mut sink = WriteSink {
            ctx,
            write,
            failed: false,
        };
        let rc = encode_rgba_png(width, height, &mut sink, |_, row| row.fill(0));
        if sink.failed {
            RC_WRITE_REFUSED
        } else {
            rc
        }
    }))
    .unwrap_or(RC_PANIC)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn put_image_data_and_solid_fill_rect_roundtrip_even_with_seed() {
        let mut c = Canvas2D::new(16, 16);
        c.state.fill_style = PaintStyle::Solid([123, 45, 201, 255]);
        c.fill_rect(2.0, 2.0, 6.0, 6.0);

        let put = [77u8, 88, 99, 128, 11, 22, 33, 1];
        c.put_image_data(&put, 2, 1, 10, 10, 0, 0, 2, 1);

        let mut out_zero = vec![0u8; 16 * 16 * 4];
        let mut out_seed = vec![0u8; 16 * 16 * 4];
        c.get_image_data(0, 0, 16, 16, 0, &mut out_zero);
        c.get_image_data(0, 0, 16, 16, 0xdead_beef_cafe_babe, &mut out_seed);

        assert_eq!(out_zero, out_seed);

        let solid_idx = (3 * 16 + 3) * 4;
        assert_eq!(&out_seed[solid_idx..solid_idx + 4], &[123, 45, 201, 255]);
        let put0 = (10 * 16 + 10) * 4;
        let put1 = (10 * 16 + 11) * 4;
        assert_eq!(&out_seed[put0..put0 + 4], &[77, 88, 99, 128]);
        assert_eq!(&out_seed[put1..put1 + 4], &[11, 22, 33, 1]);
    }

    #[test]
    fn text_and_gradient_render_real_png_and_seed_is_deterministic() {
        let draw_scene = || {
            let mut c = Canvas2D::new(220, 60);
            c.state.fill_style = PaintStyle::Linear {
                x0: 0.0,
                y0: 0.0,
                x1: 220.0,
                y1: 0.0,
                stops: vec![(0.0, [255, 102, 0, 255]), (1.0, [0, 102, 204, 255])],
            };
            c.fill_rect(0.0, 0.0, 220.0, 60.0);
            c.state.font_family = "sans-serif".to_owned();
            c.state.font_size = 18.0;
            c.state.fill_style = PaintStyle::Solid([20, 40, 60, 255]);
            c.draw_text("Cwm fjordbank glyphs vext quiz", 4.0, 34.0, f32::NAN, false);
            c
        };

        let c1 = draw_scene();
        let c2 = draw_scene();

        let mut png1_s1 = Vec::new();
        let mut png2_s1 = Vec::new();
        let mut png1_s2 = Vec::new();
        assert_eq!(c1.encode_png(12345, &mut png1_s1), RC_OK);
        assert_eq!(c2.encode_png(12345, &mut png2_s1), RC_OK);
        assert_eq!(c1.encode_png(67890, &mut png1_s2), RC_OK);

        assert_eq!(&png1_s1[0..8], &[137, 80, 78, 71, 13, 10, 26, 10]);
        assert!(png1_s1.len() > 500, "real canvas PNG should be >500 bytes, got {}", png1_s1.len());
        assert_eq!(png1_s1, png2_s1);
        assert_ne!(png1_s1, png1_s2);

        let dec = png::Decoder::new(std::io::Cursor::new(&png1_s1));
        let mut reader = dec.read_info().unwrap();
        assert_eq!(reader.info().width, 220);
        assert_eq!(reader.info().height, 60);
        let mut decoded = vec![0u8; reader.output_buffer_size().unwrap()];
        let info = reader.next_frame(&mut decoded).unwrap();
        let mut readback = vec![0u8; 220 * 60 * 4];
        c1.get_image_data(0, 0, 220, 60, 12345, &mut readback);
        assert_eq!(&decoded[..info.buffer_size()], &readback[..]);
    }

    #[test]
    fn path_winding_even_odd_and_is_point_in_path() {
        let mut c = Canvas2D::new(100, 100);
        let t = Transform::identity();
        c.path.rect(t, 0.0, 0.0, 40.0, 40.0);
        c.path.rect(t, 10.0, 10.0, 20.0, 20.0);
        assert!(c.path.contains_point(5.0, 5.0, false));
        assert!(c.path.contains_point(5.0, 5.0, true));
        assert!(c.path.contains_point(20.0, 20.0, false));
        assert!(!c.path.contains_point(20.0, 20.0, true));
        assert!(!c.path.contains_point(50.0, 50.0, false));
    }

    #[test]
    fn save_restore_clip_blend_and_draw_image() {
        let mut src = Canvas2D::new(20, 20);
        src.state.fill_style = PaintStyle::Solid([255, 0, 0, 255]);
        src.fill_rect(0.0, 0.0, 20.0, 20.0);

        let mut dst = Canvas2D::new(20, 20);
        dst.state.fill_style = PaintStyle::Solid([0, 0, 255, 255]);
        dst.fill_rect(0.0, 0.0, 20.0, 20.0);

        dst.stack.push(dst.state.clone());
        dst.path.rect(Transform::identity(), 0.0, 0.0, 10.0, 20.0);
        dst.clip_path(None, FILL_RULE_NONZERO);
        dst.state.blend_mode = BlendMode::Plus;
        dst.draw_image_canvas(&src, 0.0, 0.0, 20.0, 20.0, 0.0, 0.0, 20.0, 20.0);
        dst.state = dst.stack.pop().unwrap();

        let mut px = vec![0u8; 20 * 20 * 4];
        dst.get_image_data(0, 0, 20, 20, 0, &mut px);
        let i_in = (5 * 20 + 5) * 4;
        assert_eq!(&px[i_in..i_in + 4], &[255, 0, 255, 255]);
        let i_out = (5 * 20 + 15) * 4;
        assert_eq!(&px[i_out..i_out + 4], &[0, 0, 255, 255]);
    }

    #[test]
    fn oversized_canvas_rejected_without_allocation() {
        for (w, h) in [(16384u32, 16384u32), (4096, 4096), (4097, 100), (100, 4097)] {
            let mut c = Canvas2D::new(w, h);
            assert!(!c.has_valid_bitmap(), "{w}x{h} should exceed canvas cap");
            c.state.fill_style = PaintStyle::Solid([255, 0, 0, 255]);
            c.fill_rect(0.0, 0.0, 16.0, 16.0);
            assert!(c.pixmap.is_none());
            assert_eq!(c.backing_bytes(), 0);
            let mut png_out = Vec::new();
            assert_eq!(c.encode_png(0, &mut png_out), RC_INVALID);
        }

        let mut ok = Canvas2D::new(4096, 1024);
        assert!(ok.has_valid_bitmap());
        assert_eq!(ok.backing_bytes(), 0);
        ok.state.fill_style = PaintStyle::Solid([10, 20, 30, 255]);
        ok.fill_rect(0.0, 0.0, 2.0, 2.0);
        assert_eq!(ok.backing_bytes(), 4096 * 1024 * 5);
        ok.resize(0, 0);
        assert_eq!(ok.backing_bytes(), 0);
    }

    #[test]
    fn dirty_rect_large_canvas_fast_and_tracks_perturb_and_put_mask() {
        let mut c = Canvas2D::new(2048, 2048);
        let mut patch = [0u8; 4 * 4 * 4];
        for px in patch.chunks_exact_mut(4) {
            px.copy_from_slice(&[10, 20, 30, 128]);
        }
        c.put_image_data(&patch, 4, 4, 100, 100, 0, 0, 4, 4);
        assert_eq!(c.backing_bytes(), 2048 * 2048 * 10);

        let started = std::time::Instant::now();
        c.state.fill_style = PaintStyle::Solid([200, 100, 50, 255]);
        c.fill_rect(100.0, 100.0, 1.0, 1.0);

        c.state.fill_style = PaintStyle::Linear {
            x0: 0.0,
            y0: 0.0,
            x1: 2048.0,
            y1: 0.0,
            stops: vec![(0.0, [255, 0, 0, 255]), (1.0, [0, 0, 255, 255])],
        };
        for i in 0..49u32 {
            c.fill_rect((200 + i * 2) as f32, 200.0, 1.0, 1.0);
        }
        let elapsed = started.elapsed();
        assert!(
            elapsed < std::time::Duration::from_millis(500),
            "50x 1x1 fill_rect on 2048x2048 took {:?}, expected fast dirty-rect path",
            elapsed
        );

        let mut overwritten = [0u8; 4];
        c.get_image_data(100, 100, 1, 1, 0x1234, &mut overwritten);
        assert_eq!(overwritten, [200, 100, 50, 255]);
        assert_eq!(c.put_mask[100 * 2048 + 100], 0);
        assert_eq!(c.perturbable[100 * 2048 + 100], PixelPerturb::Protected);

        let mut untouched = [0u8; 4];
        c.get_image_data(101, 101, 1, 1, 0x1234, &mut untouched);
        assert_eq!(untouched, [10, 20, 30, 128]);
        assert_eq!(c.put_mask[101 * 2048 + 101], 1);

        for i in 0..49usize {
            let x = 200 + i * 2;
            assert_eq!(c.perturbable[200 * 2048 + x], PixelPerturb::Eligible);
            assert_eq!(c.perturbable[200 * 2048 + x + 1], PixelPerturb::Protected);
        }
    }

    #[test]
    fn draw_image_self_and_ops_with_dirty_rect_are_exact() {
        let mut src = Canvas2D::new(32, 32);
        src.state.fill_style = PaintStyle::Solid([40, 180, 90, 255]);
        src.fill_rect(4.0, 4.0, 12.0, 12.0);

        let mut dst = Canvas2D::new(64, 64);
        dst.draw_image_canvas(&src, 4.0, 4.0, 12.0, 12.0, 2.0, 2.0, 12.0, 12.0);
        let mut px = [0u8; 4];
        dst.get_image_data(6, 6, 1, 1, 0, &mut px);
        assert_eq!(px, [40, 180, 90, 255]);

        dst.draw_image_self(2.0, 2.0, 12.0, 12.0, 8.0, 8.0, 12.0, 12.0);
        dst.get_image_data(18, 18, 1, 1, 0, &mut px);
        assert_eq!(px, [40, 180, 90, 255]);

        let put = [9, 8, 7, 200];
        dst.put_image_data(&put, 1, 1, 30, 30, 0, 0, 1, 1);
        dst.get_image_data(30, 30, 1, 1, 0, &mut px);
        assert_eq!(px, [9, 8, 7, 200]);
        dst.clear_rect(30.0, 30.0, 1.0, 1.0);
        dst.get_image_data(30, 30, 1, 1, 0, &mut px);
        assert_eq!(px, [0, 0, 0, 0]);
        assert_eq!(dst.put_mask[30 * 64 + 30], 0);

        dst.state.fill_style = PaintStyle::Solid([200, 30, 30, 255]);
        dst.state.shadow_color = [0, 0, 0, 255];
        dst.state.shadow_offset_x = 10.0;
        dst.state.shadow_offset_y = 0.0;
        dst.state.shadow_blur = 2.0;
        dst.path.clear();
        dst.path.arc(Transform::identity(), 36.0, 48.0, 5.0, 0.0, TAU, false);
        dst.fill_path(None, FILL_RULE_NONZERO);
        assert_eq!(dst.perturbable[48 * 64 + 36], PixelPerturb::Eligible);
        assert_eq!(dst.perturbable[48 * 64 + 46], PixelPerturb::Eligible);

        dst.state.shadow_color = [0, 0, 0, 0];
        dst.state.font_family = "sans-serif".to_owned();
        dst.state.font_size = 14.0;
        dst.state.fill_style = PaintStyle::Solid([15, 25, 35, 255]);
        dst.draw_text("Hi", 2.0, 58.0, f32::NAN, false);

        let mut png_bytes = Vec::new();
        assert_eq!(dst.encode_png(777, &mut png_bytes), RC_OK);
        let dec = png::Decoder::new(std::io::Cursor::new(&png_bytes));
        let mut reader = dec.read_info().unwrap();
        let mut decoded = vec![0u8; reader.output_buffer_size().unwrap()];
        let info = reader.next_frame(&mut decoded).unwrap();
        let mut readback = vec![0u8; 64 * 64 * 4];
        dst.get_image_data(0, 0, 64, 64, 777, &mut readback);
        assert_eq!(&decoded[..info.buffer_size()], &readback[..]);
    }

    #[test]
    fn canvas2d_variable_font_bold_cjk_is_heavier_than_regular() {
        let render_weight = |weight: f32| -> u64 {
            let mut c = Canvas2D::new(260, 96);
            c.state.font_family = "'Noto Sans SC', sans-serif".to_owned();
            c.state.font_size = 48.0;
            c.state.font_weight = weight;
            c.state.fill_style = PaintStyle::Solid([0, 0, 0, 255]);
            c.draw_text("中永国龘", 8.0, 64.0, f32::NAN, false);
            let mut rgba = vec![0u8; 260 * 96 * 4];
            c.get_image_data(0, 0, 260, 96, 0, &mut rgba);
            rgba.chunks_exact(4).map(|px| px[3] as u64).sum()
        };

        let regular_alpha = render_weight(400.0);
        let bold_alpha = render_weight(700.0);
        assert!(regular_alpha > 20_000, "regular CJK alpha too light: {regular_alpha}");
        assert!(
            bold_alpha > regular_alpha * 115 / 100,
            "expected bold CJK ({bold_alpha}) to be visibly heavier than regular ({regular_alpha})"
        );
    }
}

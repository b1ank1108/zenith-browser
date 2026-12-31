use std::borrow::Cow;
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use fontique::{Blob, Collection, CollectionOptions, FamilyId, GenericFamily, SourceCache};
use parley::{
    FontContext, FontFamily, FontFamilyName, FontStyle, FontWeight, Layout, LayoutContext,
    LineHeight, PositionedLayoutItem, TextStyle, WhiteSpaceCollapse,
};
use skrifa::instance::{Location, LocationRef, NormalizedCoord, Size};
use skrifa::outline::{DrawSettings, OutlinePen};
use skrifa::raw::TableProvider;
use skrifa::{GlyphId, MetadataProvider, Tag};

use crate::FONTS;

#[repr(C)]
#[derive(Clone, Copy, Default, Debug)]
pub struct ZenithTextMetrics {
    pub width: f64,
    pub actual_bounding_box_left: f64,
    pub actual_bounding_box_right: f64,
    pub actual_bounding_box_ascent: f64,
    pub actual_bounding_box_descent: f64,
    pub font_bounding_box_ascent: f64,
    pub font_bounding_box_descent: f64,
    pub em_height_ascent: f64,
    pub em_height_descent: f64,
    pub hanging_baseline: f64,
    pub alphabetic_baseline: f64,
    pub ideographic_baseline: f64,
    pub line_height: f64,
}

#[repr(C)]
#[derive(Clone, Copy, Default, Debug)]
pub struct ZenithCharExtent {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
    pub ascent: f64,
    pub descent: f64,
}

pub const TEXT_ALIGN_START: u8 = 0;
pub const TEXT_ALIGN_END: u8 = 1;
pub const TEXT_ALIGN_LEFT: u8 = 2;
pub const TEXT_ALIGN_RIGHT: u8 = 3;
pub const TEXT_ALIGN_CENTER: u8 = 4;

pub const TEXT_BASELINE_ALPHABETIC: u8 = 0;
pub const TEXT_BASELINE_TOP: u8 = 1;
pub const TEXT_BASELINE_HANGING: u8 = 2;
pub const TEXT_BASELINE_MIDDLE: u8 = 3;
pub const TEXT_BASELINE_IDEOGRAPHIC: u8 = 4;
pub const TEXT_BASELINE_BOTTOM: u8 = 5;

struct SharedFontBase {
    collection: Collection,
    source_cache: SourceCache,
    known_families: HashSet<String>,
    system_ui_family: String,
    system_ui_css_family: String,
}

static SHARED_FONTS: OnceLock<SharedFontBase> = OnceLock::new();

fn system_font_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    #[cfg(target_os = "macos")]
    {
        for p in ["/System/Library/Fonts", "/Library/Fonts"] {
            let pb = PathBuf::from(p);
            if pb.exists() {
                dirs.push(pb);
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            let pb = Path::new(&home).join("Library/Fonts");
            if pb.exists() {
                dirs.push(pb);
            }
        }
    }
    #[cfg(target_os = "windows")]
    {
        let pb = PathBuf::from(r"C:\Windows\Fonts");
        if pb.exists() {
            dirs.push(pb);
        }
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        for p in ["/usr/share/fonts", "/usr/local/share/fonts"] {
            let pb = PathBuf::from(p);
            if pb.exists() {
                dirs.push(pb);
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            for rel in [".local/share/fonts", ".fonts"] {
                let pb = Path::new(&home).join(rel);
                if pb.exists() {
                    dirs.push(pb);
                }
            }
        }
    }
    dirs
}

fn find_families(collection: &mut Collection, names: &[&str]) -> Vec<FamilyId> {
    let mut out = Vec::new();
    for name in names {
        if let Some(id) = collection.family_id(name) {
            if !out.contains(&id) {
                out.push(id);
            }
        }
    }
    out
}

struct BundledFamilies {
    sans: Option<FamilyId>,
    serif: Option<FamilyId>,
    mono: Option<FamilyId>,
    cjk: Option<FamilyId>,
}

pub(crate) fn run_location(coords: &[i16]) -> Location {
    if coords.iter().all(|&c| c == 0) {
        return Location::default();
    }
    let mut loc = Location::new(coords.len());
    for (dst, &bits) in loc.coords_mut().iter_mut().zip(coords) {
        *dst = NormalizedCoord::from_bits(bits);
    }
    loc
}

struct GlyfStats {
    points: u16,
    contours: u16,
    xmin: i16,
    ymin: i16,
    xmax: i16,
    ymax: i16,
}

#[derive(Default)]
struct TtfGlyfPen {
    contours: Vec<Vec<(i16, i16, bool)>>,
    current: Vec<(i16, i16, bool)>,
    cur_pt: (f32, f32),
}

impl TtfGlyfPen {
    fn quantize(v: f32) -> i16 {
        v.round().clamp(-16384.0, 16383.0) as i16
    }

    fn finish_contour(&mut self) {
        if self.current.len() >= 2 {
            let first = self.current[0];
            if let Some(&last) = self.current.last() {
                if first.2 && last.2 && first.0 == last.0 && first.1 == last.1 {
                    self.current.pop();
                }
            }
        }
        if self.current.len() >= 2 {
            self.contours.push(std::mem::take(&mut self.current));
        } else {
            self.current.clear();
        }
    }

    fn encode_into(&mut self, out: &mut Vec<u8>) -> Option<GlyfStats> {
        self.finish_contour();
        if self.contours.is_empty() {
            return None;
        }
        let total_points: usize = self.contours.iter().map(Vec::len).sum();
        if total_points == 0
            || total_points > u16::MAX as usize
            || self.contours.len() > i16::MAX as usize
        {
            return None;
        }
        let (mut xmin, mut ymin, mut xmax, mut ymax) = (i16::MAX, i16::MAX, i16::MIN, i16::MIN);
        for c in &self.contours {
            for &(x, y, _) in c {
                xmin = xmin.min(x);
                ymin = ymin.min(y);
                xmax = xmax.max(x);
                ymax = ymax.max(y);
            }
        }
        out.extend_from_slice(&(self.contours.len() as i16).to_be_bytes());
        out.extend_from_slice(&xmin.to_be_bytes());
        out.extend_from_slice(&ymin.to_be_bytes());
        out.extend_from_slice(&xmax.to_be_bytes());
        out.extend_from_slice(&ymax.to_be_bytes());

        let mut end_pt: u16 = 0;
        for c in &self.contours {
            end_pt += c.len() as u16;
            out.extend_from_slice(&(end_pt - 1).to_be_bytes());
        }
        out.extend_from_slice(&0u16.to_be_bytes());

        for c in &self.contours {
            for &(_, _, on_curve) in c {
                out.push(if on_curve { 0x01 } else { 0x00 });
            }
        }
        let mut prev_x: i16 = 0;
        for c in &self.contours {
            for &(x, _, _) in c {
                out.extend_from_slice(&(x - prev_x).to_be_bytes());
                prev_x = x;
            }
        }
        let mut prev_y: i16 = 0;
        for c in &self.contours {
            for &(_, y, _) in c {
                out.extend_from_slice(&(y - prev_y).to_be_bytes());
                prev_y = y;
            }
        }
        Some(GlyfStats {
            points: total_points as u16,
            contours: self.contours.len() as u16,
            xmin,
            ymin,
            xmax,
            ymax,
        })
    }
}

impl OutlinePen for TtfGlyfPen {
    fn move_to(&mut self, x: f32, y: f32) {
        self.finish_contour();
        self.cur_pt = (x, y);
        self.current.push((Self::quantize(x), Self::quantize(y), true));
    }

    fn line_to(&mut self, x: f32, y: f32) {
        self.cur_pt = (x, y);
        let pt = (Self::quantize(x), Self::quantize(y), true);
        if self.current.last() != Some(&pt) {
            self.current.push(pt);
        }
    }

    fn quad_to(&mut self, cx0: f32, cy0: f32, x: f32, y: f32) {
        self.cur_pt = (x, y);
        self.current.push((Self::quantize(cx0), Self::quantize(cy0), false));
        self.current.push((Self::quantize(x), Self::quantize(y), true));
    }

    fn curve_to(&mut self, cx0: f32, cy0: f32, cx1: f32, cy1: f32, x: f32, y: f32) {
        let (x0, y0) = self.cur_pt;
        let (ax, ay) = ((x0 + cx0) * 0.5, (y0 + cy0) * 0.5);
        let (mx, my) = ((cx0 + cx1) * 0.5, (cy0 + cy1) * 0.5);
        let (dx, dy) = ((cx1 + x) * 0.5, (cy1 + y) * 0.5);
        let (bx, by) = ((ax + mx) * 0.5, (ay + my) * 0.5);
        let (cx, cy) = ((mx + dx) * 0.5, (my + dy) * 0.5);
        let (midx, midy) = ((bx + cx) * 0.5, (by + cy) * 0.5);
        let (q1x, q1y) = (
            (3.0 * (ax + bx) - (x0 + midx)) * 0.25,
            (3.0 * (ay + by) - (y0 + midy)) * 0.25,
        );
        let (q2x, q2y) = (
            (3.0 * (cx + dx) - (midx + x)) * 0.25,
            (3.0 * (cy + dy) - (midy + y)) * 0.25,
        );
        self.quad_to(q1x, q1y, midx, midy);
        self.quad_to(q2x, q2y, x, y);
    }

    fn close(&mut self) {
        self.finish_contour();
    }
}

fn unmap_avar(font_ref: &skrifa::FontRef, axis_index: usize, norm: f32) -> f32 {
    let Ok(avar) = font_ref.avar() else {
        return norm;
    };
    let Some(Ok(seg)) = avar.axis_segment_maps().get(axis_index) else {
        return norm;
    };
    let maps = seg.axis_value_maps();
    if maps.len() < 2 {
        return norm;
    }
    if norm <= maps[0].to_coordinate().to_f32() {
        return maps[0].from_coordinate().to_f32();
    }
    for pair in maps.windows(2) {
        let t0 = pair[0].to_coordinate().to_f32();
        let t1 = pair[1].to_coordinate().to_f32();
        if norm <= t1 {
            let f0 = pair[0].from_coordinate().to_f32();
            let f1 = pair[1].from_coordinate().to_f32();
            return if (t1 - t0).abs() > 1e-6 {
                f0 + (norm - t0) * (f1 - f0) / (t1 - t0)
            } else {
                f0
            };
        }
    }
    maps[maps.len() - 1].from_coordinate().to_f32()
}

fn resolve_weight_class(font_ref: &skrifa::FontRef, coords: &[i16]) -> Option<u16> {
    let axis = font_ref.axes().get_by_tag(Tag::new(b"wght"))?;
    let raw = *coords.get(axis.index())?;
    let norm = raw as f32 / 16384.0;
    let u = unmap_avar(font_ref, axis.index(), norm).clamp(-1.0, 1.0);
    let user = if u >= 0.0 {
        axis.default_value() + u * (axis.max_value() - axis.default_value())
    } else {
        axis.default_value() + u * (axis.default_value() - axis.min_value())
    };
    Some(user.round().clamp(1.0, 1000.0) as u16)
}

fn pick_instance_name(
    base_name: &str,
    weight: Option<u16>,
    used_names: &mut HashSet<String>,
) -> Box<str> {
    let preferred = match weight {
        Some(w) if (350..=550).contains(&w) && !used_names.contains(base_name) => {
            base_name.to_string()
        }
        Some(w) if (600..=750).contains(&w) && !used_names.contains(&format!("{base_name}-Bold")) => {
            format!("{base_name}-Bold")
        }
        Some(w) => format!("{base_name}-w{w}"),
        None => format!("{base_name}-Var"),
    };
    if used_names.insert(preferred.clone()) {
        return preferred.into_boxed_str();
    }
    for n in 2u32.. {
        let candidate = format!("{preferred}-{n}");
        if used_names.insert(candidate.clone()) {
            return candidate.into_boxed_str();
        }
    }
    unreachable!()
}

fn sfnt_checksum(data: &[u8]) -> u32 {
    let mut sum: u32 = 0;
    for chunk in data.chunks(4) {
        let mut word = [0u8; 4];
        word[..chunk.len()].copy_from_slice(chunk);
        sum = sum.wrapping_add(u32::from_be_bytes(word));
    }
    sum
}

fn assemble_sfnt(mut tables: Vec<([u8; 4], Vec<u8>)>) -> Box<[u8]> {
    tables.sort_by_key(|(tag, _)| *tag);
    let count = tables.len() as u16;
    let entry_selector = (count as u32).ilog2() as u16;
    let search_range = (1u16 << entry_selector) * 16;
    let range_shift = count * 16 - search_range;

    let dir_len = 12 + 16 * tables.len();
    let total_body: usize = tables.iter().map(|(_, d)| (d.len() + 3) & !3).sum();
    let mut out = Vec::with_capacity(dir_len + total_body);
    out.extend_from_slice(&0x0001_0000u32.to_be_bytes());
    out.extend_from_slice(&count.to_be_bytes());
    out.extend_from_slice(&search_range.to_be_bytes());
    out.extend_from_slice(&entry_selector.to_be_bytes());
    out.extend_from_slice(&range_shift.to_be_bytes());

    let mut offset = dir_len;
    let mut head_offset = 0usize;
    for (tag, data) in &tables {
        if tag == b"head" {
            head_offset = offset;
        }
        out.extend_from_slice(tag);
        out.extend_from_slice(&sfnt_checksum(data).to_be_bytes());
        out.extend_from_slice(&(offset as u32).to_be_bytes());
        out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        offset += (data.len() + 3) & !3;
    }
    for (_, data) in &tables {
        out.extend_from_slice(data);
        while out.len() % 4 != 0 {
            out.push(0);
        }
    }
    let adjust = 0xB1B0_AFBA_u32.wrapping_sub(sfnt_checksum(&out));
    out[head_offset + 8..head_offset + 12].copy_from_slice(&adjust.to_be_bytes());
    out.into_boxed_slice()
}

pub(crate) fn instantiate_static_ttf(
    raw: &[u8],
    face_index: u32,
    coords: &[i16],
    used_gids: &[u32],
    base_name: &str,
    used_names: &mut HashSet<String>,
) -> Option<(Box<[u8]>, Box<str>)> {
    let font_ref = skrifa::FontRef::from_index(raw, face_index).ok()?;
    if font_ref.glyf().is_err() || font_ref.fvar().is_err() {
        return None;
    }
    let head_raw = font_ref.data_for_tag(Tag::new(b"head"))?.as_bytes();
    let hhea_raw = font_ref.data_for_tag(Tag::new(b"hhea"))?.as_bytes();
    let num_glyphs = font_ref.maxp().ok()?.num_glyphs() as usize;
    if head_raw.len() < 54 || hhea_raw.len() < 36 || num_glyphs == 0 {
        return None;
    }

    let location = run_location(coords);
    let loc_ref = LocationRef::from(&location);
    let weight_class = resolve_weight_class(&font_ref, coords);
    let name = pick_instance_name(base_name, weight_class, used_names);

    let mut used_mask = vec![false; num_glyphs];
    used_mask[0] = true;
    for &gid in used_gids {
        if (gid as usize) < num_glyphs {
            used_mask[gid as usize] = true;
        }
    }

    let outlines = font_ref.outline_glyphs();
    let metrics = font_ref.glyph_metrics(Size::unscaled(), loc_ref);
    let mut glyf_buf = Vec::new();
    let mut loca_buf = Vec::with_capacity((num_glyphs + 1) * 4);
    let mut hmtx_buf = vec![0u8; num_glyphs * 4];
    let mut max_points: u16 = 0;
    let mut max_contours: u16 = 0;
    let mut font_xmin = i16::from_be_bytes([head_raw[36], head_raw[37]]);
    let mut font_ymin = i16::from_be_bytes([head_raw[38], head_raw[39]]);
    let mut font_xmax = i16::from_be_bytes([head_raw[40], head_raw[41]]);
    let mut font_ymax = i16::from_be_bytes([head_raw[42], head_raw[43]]);

    for (gid, &used) in used_mask.iter().enumerate() {
        loca_buf.extend_from_slice(&(glyf_buf.len() as u32).to_be_bytes());
        if !used {
            continue;
        }
        let gid_t = GlyphId::new(gid as u32);
        let adv = metrics
            .advance_width(gid_t)
            .unwrap_or(0.0)
            .round()
            .clamp(0.0, u16::MAX as f32) as u16;
        let lsb = metrics
            .left_side_bearing(gid_t)
            .unwrap_or(0.0)
            .round()
            .clamp(i16::MIN as f32, i16::MAX as f32) as i16;
        hmtx_buf[gid * 4..gid * 4 + 2].copy_from_slice(&adv.to_be_bytes());
        hmtx_buf[gid * 4 + 2..gid * 4 + 4].copy_from_slice(&lsb.to_be_bytes());

        if let Some(og) = outlines.get(gid_t) {
            let mut pen = TtfGlyfPen::default();
            if og
                .draw(DrawSettings::unhinted(Size::unscaled(), loc_ref), &mut pen)
                .is_ok()
            {
                if let Some(stats) = pen.encode_into(&mut glyf_buf) {
                    max_points = max_points.max(stats.points);
                    max_contours = max_contours.max(stats.contours);
                    font_xmin = font_xmin.min(stats.xmin);
                    font_ymin = font_ymin.min(stats.ymin);
                    font_xmax = font_xmax.max(stats.xmax);
                    font_ymax = font_ymax.max(stats.ymax);
                    while glyf_buf.len() % 4 != 0 {
                        glyf_buf.push(0);
                    }
                }
            }
        }
    }
    loca_buf.extend_from_slice(&(glyf_buf.len() as u32).to_be_bytes());
    if glyf_buf.is_empty() {
        glyf_buf.resize(4, 0);
    }

    let mut head_buf = head_raw.to_vec();
    head_buf[8..12].fill(0);
    head_buf[36..38].copy_from_slice(&font_xmin.to_be_bytes());
    head_buf[38..40].copy_from_slice(&font_ymin.to_be_bytes());
    head_buf[40..42].copy_from_slice(&font_xmax.to_be_bytes());
    head_buf[42..44].copy_from_slice(&font_ymax.to_be_bytes());
    head_buf[50..52].copy_from_slice(&1u16.to_be_bytes());

    let mut hhea_buf = hhea_raw.to_vec();
    hhea_buf[34..36].copy_from_slice(&(num_glyphs as u16).to_be_bytes());

    let mut maxp_buf = vec![0u8; 32];
    maxp_buf[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
    maxp_buf[4..6].copy_from_slice(&(num_glyphs as u16).to_be_bytes());
    maxp_buf[6..8].copy_from_slice(&max_points.to_be_bytes());
    maxp_buf[8..10].copy_from_slice(&max_contours.to_be_bytes());
    maxp_buf[14..16].copy_from_slice(&2u16.to_be_bytes());

    let mut tables = vec![
        (*b"glyf", glyf_buf),
        (*b"head", head_buf),
        (*b"hhea", hhea_buf),
        (*b"hmtx", hmtx_buf),
        (*b"loca", loca_buf),
        (*b"maxp", maxp_buf),
    ];
    if let Some(os2_data) = font_ref.data_for_tag(Tag::new(b"OS/2")) {
        let mut os2_buf = os2_data.as_bytes().to_vec();
        if os2_buf.len() >= 6 {
            if let Some(w) = weight_class {
                os2_buf[4..6].copy_from_slice(&w.to_be_bytes());
            }
        }
        tables.push((*b"OS/2", os2_buf));
    }

    Some((assemble_sfnt(tables), name))
}

fn register_bundled_baseline_fonts(collection: &mut Collection) -> BundledFamilies {
    let mut out = BundledFamilies {
        sans: None,
        serif: None,
        mono: None,
        cjk: None,
    };
    for (idx, (bytes, name, is_mono)) in FONTS.iter().enumerate() {
        let registered = collection.register_fonts(Blob::new(Arc::new(*bytes)), None);
        if let Some((fam_id, _)) = registered.first() {
            if idx == 0 && !is_mono {
                out.sans = Some(*fam_id);
            } else if *is_mono && out.mono.is_none() {
                out.mono = Some(*fam_id);
            } else if name.contains("Serif") && out.serif.is_none() {
                out.serif = Some(*fam_id);
            } else if name.contains("NotoSansSC") && out.cjk.is_none() {
                out.cjk = Some(*fam_id);
            }
        }
    }
    out
}

fn is_simple_css_ident(name: &str) -> bool {
    let mut chars = name.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    if !(first.is_ascii_alphabetic() || first == '_') {
        return false;
    }
    chars.all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

fn format_css_font_family(name: &str) -> String {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return "sans-serif".to_owned();
    }
    if is_simple_css_ident(trimmed) {
        return trimmed.to_owned();
    }
    let mut out = String::with_capacity(trimmed.len() + 2);
    out.push('"');
    for ch in trimmed.chars() {
        if ch == '\\' || ch == '"' {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('"');
    out
}

fn preferred_sans_candidates() -> &'static [&'static str] {
    #[cfg(target_os = "macos")]
    {
        &[
            "Helvetica Neue",
            "Helvetica",
            "Arial",
            "DejaVu Sans",
            "Liberation Sans",
            "FreeSans",
            "Noto Sans",
        ]
    }
    #[cfg(target_os = "windows")]
    {
        &[
            "Segoe UI",
            "Arial",
            "DejaVu Sans",
            "Liberation Sans",
            "FreeSans",
            "Noto Sans",
        ]
    }
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    {
        &[
            "DejaVu Sans",
            "Liberation Sans",
            "Noto Sans",
            "Ubuntu",
            "FreeSans",
            "Arial",
            "Helvetica",
        ]
    }
}

impl SharedFontBase {
    fn init_with_dirs(dirs: &[PathBuf]) -> Self {
        let mut collection = Collection::new(CollectionOptions {
            shared: true,
            system_fonts: false,
        });

        let bundled = register_bundled_baseline_fonts(&mut collection);

        if !dirs.is_empty() {
            collection.load_fonts_from_paths(dirs);
        }

        let known_families: HashSet<String> = collection
            .family_names()
            .map(|n| n.trim().to_ascii_lowercase())
            .collect();

        let emoji_ids = find_families(
            &mut collection,
            &[
                "Noto Color Emoji",
                "Apple Color Emoji",
                "Segoe UI Emoji",
                "Twemoji Mozilla",
                "Symbola",
            ],
        );
        let mut cjk_ids = find_families(
            &mut collection,
            &[
                "Noto Sans SC",
                "Noto Sans CJK SC",
                "Noto Sans CJK JP",
                "Noto Serif CJK SC",
                "Droid Sans Fallback",
            ],
        );
        if let Some(id) = bundled.cjk {
            if !cjk_ids.contains(&id) {
                cjk_ids.insert(0, id);
            }
        }

        let mut sans_ids = find_families(&mut collection, preferred_sans_candidates());
        if let Some(id) = bundled.sans {
            if !sans_ids.contains(&id) {
                sans_ids.insert(0, id);
            }
        }
        for id in emoji_ids.iter().chain(cjk_ids.iter()) {
            if !sans_ids.contains(id) {
                sans_ids.push(*id);
            }
        }

        let mut serif_ids = find_families(
            &mut collection,
            &[
                "DejaVu Serif",
                "Liberation Serif",
                "FreeSerif",
                "Noto Serif",
                "Times New Roman",
                "Georgia",
            ],
        );
        if let Some(id) = bundled.serif {
            if !serif_ids.contains(&id) {
                serif_ids.insert(0, id);
            }
        }
        for id in sans_ids.iter() {
            if !serif_ids.contains(id) {
                serif_ids.push(*id);
            }
        }

        let mut mono_ids = find_families(
            &mut collection,
            &[
                "DejaVu Sans Mono",
                "Liberation Mono",
                "FreeMono",
                "Noto Sans Mono",
                "Ubuntu Mono",
                "Courier New",
            ],
        );
        if let Some(id) = bundled.mono {
            if !mono_ids.contains(&id) {
                mono_ids.insert(0, id);
            }
        }
        for id in emoji_ids.iter().chain(cjk_ids.iter()) {
            if !mono_ids.contains(id) {
                mono_ids.push(*id);
            }
        }

        let system_ui_family = sans_ids
            .first()
            .and_then(|&id| collection.family_name(id))
            .map(str::to_owned)
            .unwrap_or_else(|| "sans-serif".to_owned());
        let system_ui_css_family = format_css_font_family(&system_ui_family);

        collection.set_generic_families(GenericFamily::SansSerif, sans_ids.iter().copied());
        collection.set_generic_families(GenericFamily::SystemUi, sans_ids.iter().copied());
        collection.set_generic_families(GenericFamily::UiSansSerif, sans_ids.iter().copied());
        collection.set_generic_families(GenericFamily::UiRounded, sans_ids.iter().copied());
        collection.set_generic_families(GenericFamily::Serif, serif_ids.iter().copied());
        collection.set_generic_families(GenericFamily::UiSerif, serif_ids.iter().copied());
        collection.set_generic_families(GenericFamily::Cursive, serif_ids.iter().copied());
        collection.set_generic_families(GenericFamily::Fantasy, sans_ids.iter().copied());
        collection.set_generic_families(GenericFamily::Monospace, mono_ids.iter().copied());
        collection.set_generic_families(GenericFamily::UiMonospace, mono_ids.iter().copied());
        collection.set_generic_families(GenericFamily::Math, serif_ids.iter().copied());
        collection.set_generic_families(GenericFamily::FangSong, serif_ids.iter().copied());
        if !emoji_ids.is_empty() {
            collection.set_generic_families(GenericFamily::Emoji, emoji_ids.iter().copied());
        } else {
            collection.set_generic_families(GenericFamily::Emoji, sans_ids.iter().copied());
        }

        SharedFontBase {
            collection,
            source_cache: SourceCache::new_shared(),
            known_families,
            system_ui_family,
            system_ui_css_family,
        }
    }
}

fn shared_fonts() -> &'static SharedFontBase {
    SHARED_FONTS.get_or_init(|| SharedFontBase::init_with_dirs(&system_font_dirs()))
}

pub fn system_ui_family() -> &'static str {
    shared_fonts().system_ui_family.as_str()
}

pub fn system_ui_css_family() -> &'static str {
    shared_fonts().system_ui_css_family.as_str()
}

pub(crate) fn new_font_context() -> FontContext {
    let base = shared_fonts();
    FontContext {
        collection: base.collection.clone(),
        source_cache: base.source_cache.clone(),
    }
}

pub(crate) fn build_family_list(css_family_list: &str) -> Vec<FontFamilyName<'static>> {
    let mut families: Vec<FontFamilyName<'static>> = Vec::new();
    let trimmed = css_family_list.trim();
    if !trimmed.is_empty() {
        for item in FontFamilyName::parse_css_list(trimmed) {
            if let Ok(entry) = item {
                let owned = match entry {
                    FontFamilyName::Named(name) => FontFamilyName::Named(Cow::Owned(name.into_owned())),
                    FontFamilyName::Generic(g) => FontFamilyName::Generic(g),
                };
                families.push(owned);
            }
        }
    }
    if families.is_empty() {
        families.push(FontFamilyName::Generic(GenericFamily::SansSerif));
    }
    if !families
        .iter()
        .any(|f| matches!(f, FontFamilyName::Generic(GenericFamily::Emoji)))
    {
        families.push(FontFamilyName::Generic(GenericFamily::Emoji));
    }
    if !families
        .iter()
        .any(|f| matches!(f, FontFamilyName::Generic(GenericFamily::SansSerif)))
    {
        families.push(FontFamilyName::Generic(GenericFamily::SansSerif));
    }
    families
}

pub fn font_exists(raw_name: &str) -> bool {
    let trimmed = raw_name.trim();
    let unquoted = if trimmed.len() >= 2
        && ((trimmed.starts_with('"') && trimmed.ends_with('"'))
            || (trimmed.starts_with('\'') && trimmed.ends_with('\'')))
    {
        trimmed[1..trimmed.len() - 1].trim()
    } else {
        trimmed
    };
    if unquoted.is_empty() {
        return false;
    }
    let lower = unquoted.to_ascii_lowercase();
    let known = &shared_fonts().known_families;
    if known.contains(&lower) {
        return true;
    }

    const STYLE_SUFFIXES: [&str; 12] = [
        " bold italic",
        " bold oblique",
        " regular",
        " bold",
        " italic",
        " oblique",
        " medium",
        " semibold",
        " light",
        " thin",
        " black",
        " normal",
    ];
    for suffix in STYLE_SUFFIXES {
        if let Some(stem) = lower.strip_suffix(suffix) {
            if known.contains(stem.trim()) {
                return true;
            }
        }
    }
    false
}

#[derive(Hash, PartialEq, Eq)]
struct WidthCacheKey {
    family: String,
    weight_x10: u16,
    italic: bool,
    size_bits: u32,
    text: String,
}

const WIDTH_CACHE_MAX: usize = 2048;

struct MetricsEngine {
    fcx: FontContext,
    lcx: LayoutContext<[u8; 4]>,
    width_cache: HashMap<WidthCacheKey, f64>,
    mono_cache: HashMap<String, bool>,
}

impl MetricsEngine {
    fn new() -> Self {
        Self {
            fcx: new_font_context(),
            lcx: LayoutContext::new(),
            width_cache: HashMap::new(),
            mono_cache: HashMap::new(),
        }
    }

    fn is_monospace(&mut self, family: &str) -> bool {
        let trimmed = family.trim();
        if trimmed.is_empty() {
            return false;
        }
        if trimmed.len() <= 128 {
            if let Some(&cached) = self.mono_cache.get(trimmed) {
                return cached;
            }
        }
        let layout = self.shape_single_line("iM", trimmed, 16.0, 400.0, false);
        let mut is_mono = false;
        if let Some(line) = layout.lines().next() {
            for item in line.items() {
                if let PositionedLayoutItem::GlyphRun(gr) = item {
                    let font = gr.run().font();
                    if let Ok(font_ref) =
                        skrifa::FontRef::from_index(font.data.as_ref(), font.index)
                    {
                        if let Ok(post) = font_ref.post() {
                            is_mono = post.is_fixed_pitch() != 0;
                            break;
                        }
                    }
                    let mut glyphs = gr.glyphs();
                    if let (Some(g0), Some(g1)) = (glyphs.next(), glyphs.next()) {
                        is_mono = (g0.advance - g1.advance).abs() < 0.01;
                    }
                    break;
                }
            }
        }
        if trimmed.len() <= 128 {
            if self.mono_cache.len() >= 256 {
                self.mono_cache.clear();
            }
            self.mono_cache.insert(trimmed.to_owned(), is_mono);
        }
        is_mono
    }

    fn shape_single_line(
        &mut self,
        text: &str,
        family: &str,
        font_size: f32,
        weight: f32,
        italic: bool,
    ) -> Layout<[u8; 4]> {
        let families = build_family_list(family);
        let style = TextStyle {
            font_family: FontFamily::List(Cow::Owned(families)),
            font_size,
            font_weight: FontWeight::new(weight),
            font_style: if italic {
                FontStyle::Italic
            } else {
                FontStyle::Normal
            },
            line_height: LineHeight::MetricsRelative(1.0),
            brush: [0, 0, 0, 255],
            ..Default::default()
        };
        let mut builder = self.lcx.tree_builder(&mut self.fcx, 1.0, false, &style);
        builder.set_white_space_mode(WhiteSpaceCollapse::Preserve);
        builder.push_text(text);
        let mut layout = builder.build().0;
        layout.break_all_lines(None);
        layout
    }

    fn font_box_metrics(&mut self, family: &str, font_size: f32, weight: f32, italic: bool) -> (f64, f64, f64) {
        let layout = self.shape_single_line("M", family, font_size, weight, italic);
        if let Some(line) = layout.lines().next() {
            for item in line.items() {
                if let PositionedLayoutItem::GlyphRun(gr) = item {
                    let m = gr.run().metrics();
                    let ascent = (m.ascent as f64).abs();
                    let descent = (m.descent as f64).abs();
                    let leading = (m.leading as f64).max(0.0);
                    let line_h = (ascent + descent + leading).max(font_size as f64 * 1.2);
                    return (ascent, descent, line_h);
                }
            }
        }
        let fs = font_size as f64;
        (fs * 0.8, fs * 0.2, fs * 1.2)
    }

    fn measure_text(
        &mut self,
        text: &str,
        family: &str,
        font_size: f64,
        weight: f32,
        italic: bool,
        text_align: u8,
        text_baseline: u8,
    ) -> ZenithTextMetrics {
        if !(font_size > 0.0) || !font_size.is_finite() {
            return ZenithTextMetrics::default();
        }
        let fs = font_size as f32;
        let (default_ascent, default_descent, default_lh) =
            self.font_box_metrics(family, fs, weight, italic);

        if text.is_empty() {
            return apply_baseline_and_align(
                ZenithTextMetrics {
                    width: 0.0,
                    actual_bounding_box_left: 0.0,
                    actual_bounding_box_right: 0.0,
                    actual_bounding_box_ascent: 0.0,
                    actual_bounding_box_descent: 0.0,
                    font_bounding_box_ascent: default_ascent,
                    font_bounding_box_descent: default_descent,
                    em_height_ascent: default_ascent,
                    em_height_descent: default_descent,
                    hanging_baseline: default_ascent * 0.8,
                    alphabetic_baseline: 0.0,
                    ideographic_baseline: -default_descent,
                    line_height: default_lh,
                },
                text_align,
                text_baseline,
                false,
            );
        }

        let layout = self.shape_single_line(text, family, fs, weight, italic);
        let mut advance: f64 = 0.0;
        let mut font_ascent: f64 = 0.0;
        let mut font_descent: f64 = 0.0;
        let mut line_h: f64 = default_lh;
        let mut min_x = f64::INFINITY;
        let mut max_x = f64::NEG_INFINITY;
        let mut max_ascent = f64::NEG_INFINITY;
        let mut max_descent = f64::NEG_INFINITY;

        if let Some(line) = layout.lines().next() {
            advance = line.metrics().advance as f64;
            let mut pen_x: f64 = 0.0;
            for item in line.items() {
                if let PositionedLayoutItem::GlyphRun(gr) = item {
                    let run = gr.run();
                    let rm = run.metrics();
                    font_ascent = font_ascent.max((rm.ascent as f64).abs());
                    font_descent = font_descent.max((rm.descent as f64).abs());
                    let leading = (rm.leading as f64).max(0.0);
                    line_h = line_h.max(font_ascent + font_descent + leading);

                    let font = run.font();
                    let run_size = run.font_size();
                    let font_ref =
                        skrifa::FontRef::from_index(font.data.as_ref(), font.index).ok();
                    let run_loc = run_location(run.normalized_coords());
                    let glyph_metrics = font_ref
                        .as_ref()
                        .map(|f| f.glyph_metrics(Size::new(run_size), LocationRef::from(&run_loc)));
                    let bitmap_strikes = font_ref
                        .as_ref()
                        .map(skrifa::bitmap::BitmapStrikes::new)
                        .filter(|s| !s.is_empty());

                    pen_x = gr.offset() as f64;
                    for glyph in gr.glyphs() {
                        let gx = pen_x + glyph.x as f64;
                        let gy = glyph.y as f64;
                        let gid = GlyphId::new(glyph.id);
                        if let Some(bb) = glyph_metrics.as_ref().and_then(|gm| gm.bounds(gid)) {
                            if bb.x_max > bb.x_min || bb.y_max > bb.y_min {
                                min_x = min_x.min(gx + bb.x_min as f64);
                                max_x = max_x.max(gx + bb.x_max as f64);
                                max_ascent = max_ascent.max(gy + bb.y_max as f64);
                                max_descent = max_descent.max(-(gy + bb.y_min as f64));
                            }
                        } else if let Some(bg) = bitmap_strikes
                            .as_ref()
                            .and_then(|s| s.glyph_for_size(Size::new(run_size), gid))
                        {
                            if bg.width > 0 && bg.height > 0 && bg.ppem_y > 0.0 {
                                let scale = run_size as f64 / bg.ppem_y as f64;
                                let bw = bg.width as f64 * scale;
                                let bh = bg.height as f64 * scale;
                                min_x = min_x.min(gx);
                                max_x = max_x.max(gx + bw);
                                max_ascent = max_ascent.max(bh * 0.85);
                                max_descent = max_descent.max(bh * 0.15);
                            }
                        }
                        pen_x += glyph.advance as f64;
                    }
                }
            }
            if advance == 0.0 && pen_x > 0.0 {
                advance = pen_x;
            }
        }

        if font_ascent == 0.0 {
            font_ascent = default_ascent;
            font_descent = default_descent;
        }

        let has_ink = min_x.is_finite() && max_x.is_finite();
        let (bb_left, bb_right, bb_ascent, bb_descent) = if has_ink {
            (-min_x, max_x, max_ascent.max(0.0), max_descent.max(0.0))
        } else {
            (0.0, 0.0, 0.0, 0.0)
        };

        apply_baseline_and_align(
            ZenithTextMetrics {
                width: advance,
                actual_bounding_box_left: bb_left,
                actual_bounding_box_right: bb_right,
                actual_bounding_box_ascent: bb_ascent,
                actual_bounding_box_descent: bb_descent,
                font_bounding_box_ascent: font_ascent,
                font_bounding_box_descent: font_descent,
                em_height_ascent: font_ascent,
                em_height_descent: font_descent,
                hanging_baseline: font_ascent * 0.8,
                alphabetic_baseline: 0.0,
                ideographic_baseline: -font_descent,
                line_height: line_h,
            },
            text_align,
            text_baseline,
            has_ink,
        )
    }

    fn measure_width(
        &mut self,
        text: &str,
        family: &str,
        font_size: f64,
        weight: f32,
        italic: bool,
    ) -> f64 {
        if text.is_empty() || !(font_size > 0.0) || !font_size.is_finite() {
            return 0.0;
        }
        let clean: Cow<'_, str> = if text.as_bytes().iter().any(|&b| b == b'\n' || b == b'\r') {
            Cow::Owned(
                text.chars()
                    .filter(|&c| c != '\n' && c != '\r')
                    .collect::<String>(),
            )
        } else {
            Cow::Borrowed(text)
        };
        if clean.is_empty() {
            return 0.0;
        }

        let cache_key = if clean.len() <= 128 && family.len() <= 128 {
            let key = WidthCacheKey {
                family: family.to_owned(),
                weight_x10: (weight.clamp(1.0, 1000.0) * 10.0) as u16,
                italic,
                size_bits: (font_size as f32).to_bits(),
                text: clean.as_ref().to_owned(),
            };
            if let Some(&cached) = self.width_cache.get(&key) {
                return cached;
            }
            Some(key)
        } else {
            None
        };

        let layout = self.shape_single_line(clean.as_ref(), family, font_size as f32, weight, italic);
        let w = layout
            .lines()
            .next()
            .map_or(0.0, |l| l.metrics().advance as f64);
        if let Some(key) = cache_key {
            if self.width_cache.len() >= WIDTH_CACHE_MAX {
                self.width_cache.clear();
            }
            self.width_cache.insert(key, w);
        }
        w
    }

    fn measure_char_extent(
        &mut self,
        text: &str,
        charnum_utf16: u32,
        family: &str,
        font_size: f64,
        weight: f32,
        italic: bool,
    ) -> Option<ZenithCharExtent> {
        let (char_start, char_end) = utf16_char_byte_span(text, charnum_utf16)?;
        if !(font_size > 0.0) || !font_size.is_finite() {
            return Some(ZenithCharExtent::default());
        }
        let prefix = &text[..char_start];
        let upto = &text[..char_end];
        let x = self.measure_width(prefix, family, font_size, weight, italic);
        let x_end = self.measure_width(upto, family, font_size, weight, italic);
        let mut width = (x_end - x).max(0.0);
        if width == 0.0 && char_end > char_start {
            width = self.measure_width(&text[char_start..char_end], family, font_size, weight, italic);
        }
        let (ascent, descent, _) = self.font_box_metrics(family, font_size as f32, weight, italic);
        Some(ZenithCharExtent {
            x,
            y: -ascent,
            width,
            height: ascent + descent,
            ascent,
            descent,
        })
    }
}

fn apply_baseline_and_align(
    mut m: ZenithTextMetrics,
    text_align: u8,
    text_baseline: u8,
    has_ink: bool,
) -> ZenithTextMetrics {
    if has_ink {
        let align_shift = match text_align {
            TEXT_ALIGN_RIGHT | TEXT_ALIGN_END => m.width,
            TEXT_ALIGN_CENTER => m.width * 0.5,
            _ => 0.0,
        };
        m.actual_bounding_box_left += align_shift;
        m.actual_bounding_box_right -= align_shift;
    }

    let baseline_shift = baseline_offset_y(
        text_baseline,
        m.font_bounding_box_ascent,
        m.font_bounding_box_descent,
    );
    if has_ink {
        m.actual_bounding_box_ascent -= baseline_shift;
        m.actual_bounding_box_descent += baseline_shift;
    }
    m.font_bounding_box_ascent -= baseline_shift;
    m.font_bounding_box_descent += baseline_shift;
    m.em_height_ascent -= baseline_shift;
    m.em_height_descent += baseline_shift;
    m.hanging_baseline -= baseline_shift;
    m.alphabetic_baseline -= baseline_shift;
    m.ideographic_baseline -= baseline_shift;
    // Blink/Chromium rounds pixel bounding boxes in TextMetrics to integer CSS pixels.
    m.actual_bounding_box_left = m.actual_bounding_box_left.round();
    m.actual_bounding_box_right = m.actual_bounding_box_right.round();
    m.actual_bounding_box_ascent = m.actual_bounding_box_ascent.round();
    m.actual_bounding_box_descent = m.actual_bounding_box_descent.round();
    m.font_bounding_box_ascent = m.font_bounding_box_ascent.round();
    m.font_bounding_box_descent = m.font_bounding_box_descent.round();
    m
}

pub(crate) fn baseline_offset_y(text_baseline: u8, ascent: f64, descent: f64) -> f64 {
    match text_baseline {
        TEXT_BASELINE_TOP => ascent,
        TEXT_BASELINE_HANGING => ascent * 0.8,
        TEXT_BASELINE_MIDDLE => (ascent - descent) * 0.5,
        TEXT_BASELINE_IDEOGRAPHIC => -descent,
        TEXT_BASELINE_BOTTOM => -descent,
        _ => 0.0,
    }
}

// Addressing either half of a surrogate pair returns the full scalar's byte range,
// matching Chrome's SVGTextContentElement UTF-16 indexing behavior.
fn utf16_char_byte_span(text: &str, target_unit: u32) -> Option<(usize, usize)> {
    let mut unit: u32 = 0;
    for (byte_idx, ch) in text.char_indices() {
        let units = ch.len_utf16() as u32;
        if target_unit < unit + units {
            return Some((byte_idx, byte_idx + ch.len_utf8()));
        }
        unit += units;
    }
    None
}

fn utf16_substring_byte_span(text: &str, charnum: u32, nchars: u32) -> Option<(usize, usize)> {
    let mut total_units: u32 = 0;
    for ch in text.chars() {
        total_units += ch.len_utf16() as u32;
    }
    if charnum >= total_units {
        return None;
    }
    if nchars == 0 {
        return Some((0, 0));
    }
    let end_unit = charnum.saturating_add(nchars);
    let mut start_byte: Option<usize> = None;
    let mut end_byte: usize = 0;
    let mut unit: u32 = 0;
    for (byte_idx, ch) in text.char_indices() {
        let units = ch.len_utf16() as u32;
        if unit >= end_unit {
            break;
        }
        if unit + units > charnum {
            if start_byte.is_none() {
                start_byte = Some(byte_idx);
            }
            end_byte = byte_idx + ch.len_utf8();
        }
        unit += units;
    }
    Some((start_byte.unwrap_or(0), end_byte))
}

thread_local! {
    static METRICS_ENGINE: RefCell<MetricsEngine> = RefCell::new(MetricsEngine::new());
}

unsafe fn slice_str<'a>(ptr: *const u8, len: usize) -> &'a str {
    if ptr.is_null() || len == 0 {
        return "";
    }
    let bytes = std::slice::from_raw_parts(ptr, len);
    std::str::from_utf8(bytes).unwrap_or("")
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_exists(name_ptr: *const u8, name_len: usize) -> bool {
    let name = slice_str(name_ptr, name_len);
    std::panic::catch_unwind(|| font_exists(name)).unwrap_or(false)
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_is_monospace(
    family_ptr: *const u8,
    family_len: usize,
) -> bool {
    let family = slice_str(family_ptr, family_len);
    std::panic::catch_unwind(|| {
        METRICS_ENGINE.with(|cell| cell.borrow_mut().is_monospace(family))
    })
    .unwrap_or(false)
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_system_ui_family(
    out_ptr: *mut *const u8,
    out_len: *mut usize,
) -> bool {
    if out_ptr.is_null() || out_len.is_null() {
        return false;
    }
    match std::panic::catch_unwind(system_ui_css_family) {
        Ok(s) => {
            *out_ptr = s.as_ptr();
            *out_len = s.len();
            true
        }
        Err(_) => {
            let fallback = b"sans-serif";
            *out_ptr = fallback.as_ptr();
            *out_len = fallback.len();
            false
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_measure_text(
    text_ptr: *const u8,
    text_len: usize,
    family_ptr: *const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    text_align: u8,
    text_baseline: u8,
    out: *mut ZenithTextMetrics,
) -> bool {
    if out.is_null() {
        return false;
    }
    let text = slice_str(text_ptr, text_len);
    let family = slice_str(family_ptr, family_len);
    let res = std::panic::catch_unwind(|| {
        METRICS_ENGINE.with(|cell| {
            cell.borrow_mut().measure_text(
                text,
                family,
                font_size,
                weight,
                italic,
                text_align,
                text_baseline,
            )
        })
    });
    match res {
        Ok(m) => {
            *out = m;
            true
        }
        Err(_) => false,
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_measure_width(
    text_ptr: *const u8,
    text_len: usize,
    family_ptr: *const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
) -> f64 {
    let text = slice_str(text_ptr, text_len);
    let family = slice_str(family_ptr, family_len);
    std::panic::catch_unwind(|| {
        METRICS_ENGINE.with(|cell| {
            cell.borrow_mut()
                .measure_width(text, family, font_size, weight, italic)
        })
    })
    .unwrap_or(0.0)
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_measure_substring(
    text_ptr: *const u8,
    text_len: usize,
    charnum: u32,
    nchars: u32,
    family_ptr: *const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    out_width: *mut f64,
) -> bool {
    if out_width.is_null() {
        return false;
    }
    let text = slice_str(text_ptr, text_len);
    let family = slice_str(family_ptr, family_len);
    let res = std::panic::catch_unwind(|| {
        let Some((start, end)) = utf16_substring_byte_span(text, charnum, nchars) else {
            return None;
        };
        if start == end {
            return Some(0.0);
        }
        METRICS_ENGINE.with(|cell| {
            let mut eng = cell.borrow_mut();
            let before = eng.measure_width(&text[..start], family, font_size, weight, italic);
            let upto = eng.measure_width(&text[..end], family, font_size, weight, italic);
            let mut w = (upto - before).max(0.0);
            if w == 0.0 {
                w = eng.measure_width(&text[start..end], family, font_size, weight, italic);
            }
            Some(w)
        })
    });
    match res {
        Ok(Some(w)) => {
            *out_width = w;
            true
        }
        _ => false,
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_char_extent(
    text_ptr: *const u8,
    text_len: usize,
    charnum: u32,
    family_ptr: *const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    out: *mut ZenithCharExtent,
) -> bool {
    if out.is_null() {
        return false;
    }
    let text = slice_str(text_ptr, text_len);
    let family = slice_str(family_ptr, family_len);
    let res = std::panic::catch_unwind(|| {
        METRICS_ENGINE.with(|cell| {
            cell.borrow_mut()
                .measure_char_extent(text, charnum, family, font_size, weight, italic)
        })
    });
    match res {
        Ok(Some(ext)) => {
            *out = ext;
            true
        }
        _ => false,
    }
}

#[no_mangle]
pub unsafe extern "C" fn zenith_font_box_metrics(
    family_ptr: *const u8,
    family_len: usize,
    font_size: f64,
    weight: f32,
    italic: bool,
    out_ascent: *mut f64,
    out_descent: *mut f64,
    out_line_height: *mut f64,
) {
    if !(font_size > 0.0) || !font_size.is_finite() {
        if !out_ascent.is_null() {
            *out_ascent = 0.0;
        }
        if !out_descent.is_null() {
            *out_descent = 0.0;
        }
        if !out_line_height.is_null() {
            *out_line_height = 0.0;
        }
        return;
    }
    let family = slice_str(family_ptr, family_len);
    let (a, d, lh) = std::panic::catch_unwind(|| {
        METRICS_ENGINE.with(|cell| {
            cell.borrow_mut()
                .font_box_metrics(family, font_size as f32, weight, italic)
        })
    })
    .unwrap_or((font_size * 0.8, font_size * 0.2, font_size * 1.2));
    if !out_ascent.is_null() {
        *out_ascent = a;
    }
    if !out_descent.is_null() {
        *out_descent = d;
    }
    if !out_line_height.is_null() {
        *out_line_height = lh;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundled_fonts_exist_and_bogus_do_not() {
        assert!(font_exists("DejaVu Sans"));
        assert!(font_exists("dejavu sans"));
        assert!(font_exists("'DejaVu Sans Mono'"));
        assert!(font_exists("DejaVu Sans Bold"));
        assert!(!font_exists("FakeFont12345"));
        assert!(!font_exists("LightpandaMissingFont"));
        assert!(!font_exists(""));
    }

    #[test]
    fn bundled_baseline_includes_liberation_triad_without_system_dirs() {
        let mut collection = Collection::new(CollectionOptions {
            shared: true,
            system_fonts: false,
        });
        let _ = register_bundled_baseline_fonts(&mut collection);
        let names: HashSet<String> = collection
            .family_names()
            .map(|n| n.trim().to_ascii_lowercase())
            .collect();
        for required in [
            "dejavu sans",
            "dejavu sans mono",
            "liberation sans",
            "liberation serif",
            "liberation mono",
        ] {
            assert!(
                names.contains(required),
                "bundled baseline missing {required}; got {names:?}"
            );
        }
        assert!(!names.contains("times new roman"));
        assert!(!names.contains("fakefont12345"));
    }

    #[test]
    fn bundled_only_base_resolves_serif_and_distinct_liberation_metrics() {
        let base = SharedFontBase::init_with_dirs(&[]);
        assert_eq!(base.system_ui_family, "DejaVu Sans");
        assert_eq!(base.system_ui_css_family, "\"DejaVu Sans\"");

        let mut eng = MetricsEngine {
            fcx: FontContext {
                collection: base.collection.clone(),
                source_cache: base.source_cache.clone(),
            },
            lcx: LayoutContext::new(),
            width_cache: HashMap::new(),
            mono_cache: HashMap::new(),
        };

        let sample = "mmmmmmmmmmlli";
        let w_dejavu = eng.measure_width(sample, "'DejaVu Sans'", 72.0, 400.0, false);
        let w_lib_sans = eng.measure_width(sample, "'Liberation Sans'", 72.0, 400.0, false);
        let w_lib_serif = eng.measure_width(sample, "'Liberation Serif'", 72.0, 400.0, false);
        let w_lib_mono = eng.measure_width(sample, "'Liberation Mono'", 72.0, 400.0, false);
        let w_serif_generic = eng.measure_width(sample, "serif", 72.0, 400.0, false);

        assert!((w_lib_sans - w_dejavu).abs() > 10.0, "Liberation Sans ({w_lib_sans}) must differ from DejaVu Sans ({w_dejavu})");
        assert!((w_lib_serif - w_lib_sans).abs() > 5.0, "Liberation Serif ({w_lib_serif}) must differ from Liberation Sans ({w_lib_sans})");
        assert!((w_serif_generic - w_lib_serif).abs() < 0.01, "bundled-only generic serif ({w_serif_generic}) must resolve to Liberation Serif ({w_lib_serif})");

        let m_mono = eng.measure_width("m", "'Liberation Mono'", 24.0, 400.0, false);
        let i_mono = eng.measure_width("i", "'Liberation Mono'", 24.0, 400.0, false);
        assert!((m_mono - i_mono).abs() < 0.01, "Liberation Mono must be fixed-pitch: m={m_mono}, i={i_mono}");
        assert!((w_lib_mono - w_lib_sans).abs() > 10.0);
    }

    #[test]
    fn bundled_only_base_resolves_cjk_fallback_without_system_dirs() {
        let base = SharedFontBase::init_with_dirs(&[]);
        assert!(
            base.known_families.contains("noto sans sc"),
            "bundled-only font base missing noto sans sc; got {:?}",
            base.known_families
        );
        let mut eng = MetricsEngine {
            fcx: FontContext {
                collection: base.collection.clone(),
                source_cache: base.source_cache.clone(),
            },
            lcx: LayoutContext::new(),
            width_cache: HashMap::new(),
            mono_cache: HashMap::new(),
        };

        let sample = "简体繁體龘齉";
        for family in ["sans-serif", "serif", "monospace"] {
            let layout = eng.shape_single_line(sample, family, 24.0, 400.0, false);
            let mut gids = Vec::new();
            for line in layout.lines() {
                for item in line.items() {
                    if let PositionedLayoutItem::GlyphRun(gr) = item {
                        gids.extend(gr.glyphs().map(|g| g.id));
                    }
                }
            }
            assert_eq!(gids.len(), sample.chars().count(), "family={family}");
            assert!(
                gids.iter().all(|&id| id != 0),
                "expected bundled CJK fallback for {family}, got gids={gids:?}"
            );
        }

        let reg = eng.measure_text(
            "中永国龘",
            "sans-serif",
            48.0,
            400.0,
            false,
            TEXT_ALIGN_LEFT,
            TEXT_BASELINE_ALPHABETIC,
        );
        let bold = eng.measure_text(
            "中永国龘",
            "sans-serif",
            48.0,
            700.0,
            false,
            TEXT_ALIGN_LEFT,
            TEXT_BASELINE_ALPHABETIC,
        );
        assert!(reg.width > 48.0 * 3.5, "unexpected CJK advance width: {}", reg.width);
        assert!(reg.actual_bounding_box_ascent > 20.0);
        assert!(bold.actual_bounding_box_ascent >= reg.actual_bounding_box_ascent);
    }

    #[test]
    fn system_ui_family_and_ffi_resolve_loaded_sans_font() {
        let fam = system_ui_family();
        let css = system_ui_css_family();
        assert!(!fam.is_empty());
        assert!(font_exists(fam), "system_ui_family {fam:?} must be loaded");
        assert!(font_exists(css), "system_ui_css_family {css:?} must be loaded");
        assert!(!fam.eq_ignore_ascii_case("times new roman"));
        assert!(!css.to_ascii_lowercase().contains("times new roman"));

        assert_eq!(format_css_font_family("DejaVu Sans"), "\"DejaVu Sans\"");
        assert_eq!(format_css_font_family("Ubuntu"), "Ubuntu");
        assert_eq!(format_css_font_family("sans-serif"), "sans-serif");
        assert_eq!(format_css_font_family(""), "sans-serif");

        let mut ptr: *const u8 = std::ptr::null();
        let mut len: usize = 0;
        let ok = unsafe { zenith_font_system_ui_family(&mut ptr, &mut len) };
        assert!(ok);
        assert!(!ptr.is_null() && len > 0);
        let ffi_slice = unsafe { std::str::from_utf8(std::slice::from_raw_parts(ptr, len)).unwrap() };
        assert_eq!(ffi_slice, css);
        assert!(!unsafe { zenith_font_system_ui_family(std::ptr::null_mut(), &mut len) });
    }

    #[test]
    fn proportional_vs_monospace_and_fallback_metrics() {
        METRICS_ENGINE.with(|cell| {
            let mut eng = cell.borrow_mut();
            let m_sans = eng.measure_width("m", "sans-serif", 20.0, 400.0, false);
            let i_sans = eng.measure_width("i", "sans-serif", 20.0, 400.0, false);
            assert!(m_sans > i_sans * 2.0, "expected proportional m ({m_sans}) > 2*i ({i_sans})");

            let m_mono = eng.measure_width("m", "monospace", 20.0, 400.0, false);
            let i_mono = eng.measure_width("i", "monospace", 20.0, 400.0, false);
            assert!((m_mono - i_mono).abs() < 0.01, "expected monospace m ({m_mono}) == i ({i_mono})");

            let sample = "mmmmmmmmmmlli";
            let w_mono = eng.measure_width(sample, "monospace", 72.0, 400.0, false);
            let w_fake = eng.measure_width(sample, "'FakeFont12345', monospace", 72.0, 400.0, false);
            let w_real = eng.measure_width(sample, "'DejaVu Sans', monospace", 72.0, 400.0, false);
            assert!((w_fake - w_mono).abs() < 0.001, "fake ({w_fake}) must match fallback ({w_mono})");
            assert!((w_real - w_mono).abs() > 10.0, "real ({w_real}) must differ from monospace ({w_mono})");
        });
    }

    #[test]
    fn text_metrics_bounding_box_and_descenders() {
        METRICS_ENGINE.with(|cell| {
            let mut eng = cell.borrow_mut();
            let cap = eng.measure_text("H", "sans-serif", 20.0, 400.0, false, TEXT_ALIGN_LEFT, TEXT_BASELINE_ALPHABETIC);
            let desc = eng.measure_text("g", "sans-serif", 20.0, 400.0, false, TEXT_ALIGN_LEFT, TEXT_BASELINE_ALPHABETIC);
            let empty = eng.measure_text("", "sans-serif", 20.0, 400.0, false, TEXT_ALIGN_LEFT, TEXT_BASELINE_ALPHABETIC);
            assert!(cap.width > 0.0);
            assert!(cap.actual_bounding_box_ascent > 10.0);
            assert!(cap.actual_bounding_box_descent < 1.0);
            assert!(desc.actual_bounding_box_descent > 2.0, "g descent={}", desc.actual_bounding_box_descent);
            assert_eq!(empty.width, 0.0);
            assert_eq!(empty.actual_bounding_box_right, 0.0);
            assert!(empty.font_bounding_box_ascent > 10.0);
            for m in [&cap, &desc, &empty] {
                for v in [
                    m.actual_bounding_box_left,
                    m.actual_bounding_box_right,
                    m.actual_bounding_box_ascent,
                    m.actual_bounding_box_descent,
                    m.font_bounding_box_ascent,
                    m.font_bounding_box_descent,
                ] {
                    assert_eq!(v.fract(), 0.0, "TextMetrics bounding box must be integer px, got {v}");
                }
            }
        });
    }

    #[test]
    fn char_extent_handles_ascii_and_surrogate_pairs() {
        METRICS_ENGINE.with(|cell| {
            let mut eng = cell.borrow_mut();
            let text = "Hi🌍";
            let e0 = eng.measure_char_extent(text, 0, "sans-serif", 20.0, 400.0, false).unwrap();
            let e1 = eng.measure_char_extent(text, 1, "sans-serif", 20.0, 400.0, false).unwrap();
            let e2 = eng.measure_char_extent(text, 2, "sans-serif", 20.0, 400.0, false).unwrap();
            let e3 = eng.measure_char_extent(text, 3, "sans-serif", 20.0, 400.0, false).unwrap();
            assert!(eng.measure_char_extent(text, 4, "sans-serif", 20.0, 400.0, false).is_none());
            assert_eq!(e0.x, 0.0);
            assert!(e0.width > 0.0);
            assert!((e1.x - e0.width).abs() < 0.05);
            assert!((e2.x - e3.x).abs() < 0.001, "both UTF-16 halves map to same emoji");
            assert!((e2.width - e3.width).abs() < 0.001);
            assert!(e2.width > 0.0);
            assert!(e2.height > 15.0);
        });
    }

    extern "C" fn collect_png_bytes(
        ctx: *mut std::os::raw::c_void,
        data: *const u8,
        len: usize,
    ) -> bool {
        let out = unsafe { &mut *(ctx as *mut Vec<u8>) };
        let slice = unsafe { std::slice::from_raw_parts(data, len) };
        out.extend_from_slice(slice);
        true
    }

    fn render_box_rgba(
        r: *mut crate::Renderer,
        text: &str,
        flags: u32,
        color: u32,
        font_size: f32,
        width: u32,
        height: u32,
    ) -> Vec<u8> {
        let span = crate::LpSpan {
            text: text.as_ptr(),
            len: text.len(),
            flags,
            color,
            href: b"".as_ptr(),
            href_len: 0,
        };
        let box_item = crate::LpBox {
            x: 8.0,
            y: 8.0,
            width: (width - 16) as f32,
            height: (height - 16) as f32,
            spans: &span,
            spans_len: 1,
            font_size,
            flags: 0,
            bg_color: 0,
            border_radius: 0.0,
            border_width: [0.0; 4],
            border_color: [0; 4],
            pad_top: 0.0,
            pad_right: 0.0,
            pad_bottom: 0.0,
            pad_left: 0.0,
            opacity: 1.0,
            text_align: crate::TEXT_ALIGN_LEFT,
        };
        let opts = crate::LpRenderOpts {
            width,
            height,
            clip_x: 0.0,
            clip_y: 0.0,
            clip_w: 0.0,
            clip_h: 0.0,
            scale: 1.0,
            flags: 0,
            bg_color: 0,
        };
        let mut content_h: u32 = 0;
        let mut png_bytes = Vec::new();
        let rc = unsafe {
            crate::lp_render_boxes_png(
                r,
                &box_item,
                1,
                opts,
                &mut content_h,
                (&mut png_bytes as *mut Vec<u8>).cast(),
                collect_png_bytes,
            )
        };
        assert_eq!(rc, crate::RC_OK);
        let dec = png::Decoder::new(std::io::Cursor::new(&png_bytes));
        let mut reader = dec.read_info().unwrap();
        let mut rgba = vec![0u8; reader.output_buffer_size().unwrap()];
        let info = reader.next_frame(&mut rgba).unwrap();
        rgba.truncate(info.buffer_size());
        rgba
    }

    fn total_darkness(rgba: &[u8]) -> u64 {
        rgba.chunks_exact(4)
            .map(|px| (255 - px[0]) as u64 + (255 - px[1]) as u64 + (255 - px[2]) as u64)
            .sum()
    }

    #[test]
    fn renderer_renders_bundled_cjk_simplified_traditional_and_rare_without_tofu() {
        let r = unsafe { crate::lp_render_new(std::ptr::null(), 0) };
        assert!(!r.is_null());

        let sample = "简体中文繁體臺灣瀏覽器龘靐齉饕餮䶮";
        let span = crate::LpSpan {
            text: sample.as_ptr(),
            len: sample.len(),
            flags: 0,
            color: 0,
            href: b"".as_ptr(),
            href_len: 0,
        };
        let block = crate::LpBlock {
            spans: &span,
            spans_len: 1,
            marker: b"".as_ptr(),
            marker_len: 0,
            kind: 0,
            level: 0,
            list_depth: 0,
            quote_depth: 0,
            flags: 0,
        };
        let mut layout = std::mem::MaybeUninit::<crate::LpLayout>::uninit();
        let handle = unsafe { crate::lp_layout_new(r, &block, 1, 600.0, 16.0, layout.as_mut_ptr()) };
        assert!(!handle.is_null());
        let layout = unsafe { layout.assume_init() };
        let glyphs = unsafe { std::slice::from_raw_parts(layout.glyphs, layout.glyphs_len) };
        assert_eq!(glyphs.len(), sample.chars().count());
        assert!(
            glyphs.iter().all(|g| g.id != 0),
            "expected all CJK glyphs (simplified/traditional/rare) to map non-zero gid, got {:?}",
            glyphs.iter().map(|g| g.id).collect::<Vec<_>>()
        );
        let fonts = unsafe { std::slice::from_raw_parts(layout.fonts, layout.fonts_len) };
        let has_noto = fonts.iter().any(|f| {
            let name = unsafe { std::slice::from_raw_parts(f.name, f.name_len) };
            name == b"NotoSansSC"
        });
        assert!(has_noto, "expected bundled NotoSansSC face in layout fonts");
        unsafe { crate::lp_layout_free(handle) };

        for text in ["简体中文", "繁體臺灣", "龘靐齉饕餮"] {
            let rgba = render_box_rgba(r, text, 0, 0, 32.0, 240, 80);
            let dark_pixels = rgba
                .chunks_exact(4)
                .filter(|px| px[0] < 200 || px[1] < 200 || px[2] < 200)
                .count();
            assert!(
                dark_pixels > 100,
                "expected non-empty rendered pixels for {text:?}, got {dark_pixels}"
            );
        }

        unsafe { crate::lp_render_free(r) };
    }

    #[test]
    fn renderer_bold_cjk_is_heavier_than_regular_with_shared_glyph_cache() {
        let r = unsafe { crate::lp_render_new(std::ptr::null(), 0) };
        assert!(!r.is_null());

        let reg1 = render_box_rgba(r, "中永国龘", 0, 0, 48.0, 260, 96);
        let bold = render_box_rgba(r, "中永国龘", crate::SPAN_BOLD, 0, 48.0, 260, 96);
        let reg2 = render_box_rgba(r, "中永国龘", 0, 0, 48.0, 260, 96);

        let reg1_ink = total_darkness(&reg1);
        let bold_ink = total_darkness(&bold);
        let reg2_ink = total_darkness(&reg2);

        assert!(reg1_ink > 50_000, "regular CJK ink too light: {reg1_ink}");
        assert!(
            bold_ink > reg1_ink * 115 / 100,
            "expected bold CJK ({bold_ink}) to be visibly heavier than regular ({reg1_ink})"
        );
        assert_eq!(reg1_ink, reg2_ink, "glyph cache leaked bold outline into regular draw");

        unsafe { crate::lp_render_free(r) };
    }

    #[test]
    fn renderer_applies_text_color_alpha_and_preserves_legacy_rgb() {
        let r = unsafe { crate::lp_render_new(std::ptr::null(), 0) };
        assert!(!r.is_null());

        let opaque = render_box_rgba(
            r,
            "MMMM",
            crate::SPAN_HAS_COLOR | crate::SPAN_UNDERLINE,
            0x00ff_0000,
            48.0,
            260,
            96,
        );
        let semi = render_box_rgba(
            r,
            "MMMM",
            crate::SPAN_HAS_COLOR | crate::SPAN_UNDERLINE,
            0x80ff_0000,
            48.0,
            260,
            96,
        );

        let opaque_min_g = opaque.chunks_exact(4).map(|px| px[1]).min().unwrap();
        let semi_min_g = semi.chunks_exact(4).map(|px| px[1]).min().unwrap();
        assert!(opaque_min_g <= 10, "expected opaque red core pixel, min_g={opaque_min_g}");
        assert!(
            (115..=140).contains(&semi_min_g),
            "expected 50% alpha red blended over white (~127), min_g={semi_min_g}"
        );

        unsafe { crate::lp_render_free(r) };
    }

    fn render_boxes_rgba(
        r: *mut crate::Renderer,
        boxes: &[crate::LpBox],
        opts: crate::LpRenderOpts,
    ) -> Vec<u8> {
        let mut content_h: u32 = 0;
        let mut png_bytes = Vec::new();
        let rc = unsafe {
            crate::lp_render_boxes_png(
                r,
                boxes.as_ptr(),
                boxes.len(),
                opts,
                &mut content_h,
                (&mut png_bytes as *mut Vec<u8>).cast(),
                collect_png_bytes,
            )
        };
        assert_eq!(rc, crate::RC_OK);
        let dec = png::Decoder::new(std::io::Cursor::new(&png_bytes));
        let mut reader = dec.read_info().unwrap();
        let mut rgba = vec![0u8; reader.output_buffer_size().unwrap()];
        let info = reader.next_frame(&mut rgba).unwrap();
        rgba.truncate(info.buffer_size());
        rgba
    }

    fn pixel_at(rgba: &[u8], width: u32, x: u32, y: u32) -> [u8; 4] {
        let i = ((y * width + x) * 4) as usize;
        [rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]
    }

    fn ink_bounds_x(rgba: &[u8], width: u32, y0: u32, y1: u32) -> Option<(u32, u32)> {
        let mut min_x = u32::MAX;
        let mut max_x = 0;
        for y in y0..y1 {
            for x in 0..width {
                let px = pixel_at(rgba, width, x, y);
                if px[0] < 220 || px[1] < 220 || px[2] < 220 {
                    min_x = min_x.min(x);
                    max_x = max_x.max(x);
                }
            }
        }
        if min_x <= max_x {
            Some((min_x, max_x))
        } else {
            None
        }
    }

    fn plain_box(x: f32, y: f32, width: f32, height: f32) -> crate::LpBox {
        crate::LpBox {
            x,
            y,
            width,
            height,
            spans: std::ptr::null(),
            spans_len: 0,
            font_size: 16.0,
            flags: 0,
            bg_color: 0,
            border_radius: 0.0,
            border_width: [0.0; 4],
            border_color: [0; 4],
            pad_top: 0.0,
            pad_right: 0.0,
            pad_bottom: 0.0,
            pad_left: 0.0,
            opacity: 1.0,
            text_align: crate::TEXT_ALIGN_LEFT,
        }
    }

    fn plain_opts(width: u32, height: u32, bg_color: u32) -> crate::LpRenderOpts {
        crate::LpRenderOpts {
            width,
            height,
            clip_x: 0.0,
            clip_y: 0.0,
            clip_w: 0.0,
            clip_h: 0.0,
            scale: 1.0,
            flags: 0,
            bg_color,
        }
    }

    #[test]
    fn render_boxes_paints_canvas_bg_rounded_rect_border_alpha_and_opacity() {
        let r = unsafe { crate::lp_render_new(std::ptr::null(), 0) };
        assert!(!r.is_null());

        let mut card = plain_box(20.0, 20.0, 80.0, 60.0);
        card.bg_color = 0xffff_0000;
        card.border_radius = 12.0;
        card.border_width = [4.0, 4.0, 4.0, 4.0];
        card.border_color = [0xff00_ff00; 4];

        let mut overlay = plain_box(40.0, 30.0, 40.0, 40.0);
        overlay.bg_color = 0x8000_0000;
        overlay.opacity = 1.0;

        let mut faded = plain_box(110.0, 20.0, 30.0, 30.0);
        faded.bg_color = 0xff00_0000;
        faded.opacity = 0.5;

        let mut invisible = plain_box(110.0, 55.0, 30.0, 25.0);
        invisible.bg_color = 0xffff_ff00;
        invisible.opacity = 0.0;

        let rgba = render_boxes_rgba(
            r,
            &[card, overlay, faded, invisible],
            plain_opts(160, 100, 0x8000_00ff),
        );

        let bg_px = pixel_at(&rgba, 160, 5, 5);
        assert!((126..=130).contains(&bg_px[0]), "bg r={}", bg_px[0]);
        assert!((126..=130).contains(&bg_px[1]), "bg g={}", bg_px[1]);
        assert_eq!(bg_px[2], 255);
        assert_eq!(bg_px[3], 255);

        assert_eq!(pixel_at(&rgba, 160, 20, 20), bg_px);

        assert_eq!(pixel_at(&rgba, 160, 60, 22), [0, 255, 0, 255]);

        assert_eq!(pixel_at(&rgba, 160, 30, 50), [255, 0, 0, 255]);

        let over_px = pixel_at(&rgba, 160, 60, 50);
        assert!((125..=130).contains(&over_px[0]), "overlay r={}", over_px[0]);
        assert_eq!(over_px[1], 0);
        assert_eq!(over_px[2], 0);

        let fade_px = pixel_at(&rgba, 160, 125, 35);
        assert!((60..=68).contains(&fade_px[0]), "faded r={}", fade_px[0]);
        assert!((124..=132).contains(&fade_px[2]), "faded b={}", fade_px[2]);

        assert_eq!(pixel_at(&rgba, 160, 125, 65), bg_px);

        unsafe { crate::lp_render_free(r) };
    }

    #[test]
    fn render_boxes_honors_padding_border_inset_and_text_align() {
        let r = unsafe { crate::lp_render_new(std::ptr::null(), 0) };
        assert!(!r.is_null());

        let text = "AB";
        let span = crate::LpSpan {
            text: text.as_ptr(),
            len: text.len(),
            flags: 0,
            color: 0,
            href: b"".as_ptr(),
            href_len: 0,
        };

        let mut left_box = plain_box(10.0, 10.0, 180.0, 40.0);
        left_box.spans = &span;
        left_box.spans_len = 1;
        left_box.border_width = [2.0, 2.0, 2.0, 4.0];
        left_box.pad_left = 20.0;
        left_box.pad_right = 20.0;
        left_box.pad_top = 8.0;
        left_box.text_align = crate::TEXT_ALIGN_LEFT;

        let mut center_box = left_box;
        center_box.text_align = crate::TEXT_ALIGN_CENTER;

        let mut right_box = left_box;
        right_box.text_align = crate::TEXT_ALIGN_RIGHT;

        let mut nowrap_center = center_box;
        nowrap_center.flags = crate::BOX_NOWRAP;

        let rgba_left = render_boxes_rgba(r, &[left_box], plain_opts(200, 60, 0));
        let rgba_center = render_boxes_rgba(r, &[center_box], plain_opts(200, 60, 0));
        let rgba_right = render_boxes_rgba(r, &[right_box], plain_opts(200, 60, 0));
        let rgba_nowrap_center = render_boxes_rgba(r, &[nowrap_center], plain_opts(200, 60, 0));

        let (lx0, lx1) = ink_bounds_x(&rgba_left, 200, 10, 50).expect("left ink");
        let (cx0, cx1) = ink_bounds_x(&rgba_center, 200, 10, 50).expect("center ink");
        let (rx0, rx1) = ink_bounds_x(&rgba_right, 200, 10, 50).expect("right ink");
        let (ncx0, ncx1) = ink_bounds_x(&rgba_nowrap_center, 200, 10, 50).expect("nowrap center ink");

        assert!(lx0 >= 33 && lx0 <= 38, "left inset failed: lx0={lx0}");
        assert!(rx1 >= 162 && rx1 <= 170, "right align failed: rx1={rx1}");
        let center_mid = (cx0 + cx1) / 2;
        assert!(cx0 > lx0 + 40 && cx1 < rx1 - 40, "center bounds wrong: ({cx0},{cx1}) vs ({lx0},{lx1})..({rx0},{rx1})");
        assert!((96..=106).contains(&center_mid), "center mid={center_mid}");
        assert!((ncx0 as i32 - cx0 as i32).abs() <= 2 && (ncx1 as i32 - cx1 as i32).abs() <= 2,
            "nowrap center mismatch: ({ncx0},{ncx1}) vs ({cx0},{cx1})");

        unsafe { crate::lp_render_free(r) };
    }

    #[test]
    fn render_boxes_paints_per_side_borders_scales_text_opacity_and_rejects_nan() {
        let r = unsafe { crate::lp_render_new(std::ptr::null(), 0) };
        assert!(!r.is_null());

        let mut box_sides = plain_box(10.0, 10.0, 60.0, 40.0);
        box_sides.border_width = [4.0, 4.0, 4.0, 4.0];
        box_sides.border_color = [
            0xffff_0000,
            0xff00_ff00,
            0xff00_00ff,
            0xffff_ff00,
        ];
        let rgba = render_boxes_rgba(r, &[box_sides], plain_opts(80, 60, 0));
        assert_eq!(pixel_at(&rgba, 80, 40, 11), [255, 0, 0, 255]);
        assert_eq!(pixel_at(&rgba, 80, 68, 30), [0, 255, 0, 255]);
        assert_eq!(pixel_at(&rgba, 80, 40, 48), [0, 0, 255, 255]);
        assert_eq!(pixel_at(&rgba, 80, 11, 30), [255, 255, 0, 255]);

        let text = "MMMM";
        let span = crate::LpSpan {
            text: text.as_ptr(),
            len: text.len(),
            flags: crate::SPAN_HAS_COLOR,
            color: 0xff00_0000,
            href: b"".as_ptr(),
            href_len: 0,
        };
        let mut solid_txt = plain_box(4.0, 4.0, 150.0, 50.0);
        solid_txt.spans = &span;
        solid_txt.spans_len = 1;
        solid_txt.font_size = 36.0;
        let mut half_txt = solid_txt;
        half_txt.opacity = 0.5;
        let solid_rgba = render_boxes_rgba(r, &[solid_txt], plain_opts(160, 60, 0));
        let half_rgba = render_boxes_rgba(r, &[half_txt], plain_opts(160, 60, 0));
        let solid_min = solid_rgba.chunks_exact(4).map(|p| p[0]).min().unwrap();
        let half_min = half_rgba.chunks_exact(4).map(|p| p[0]).min().unwrap();
        assert!(solid_min <= 10, "solid_min={solid_min}");
        assert!((118..=138).contains(&half_min), "half_min={half_min}");

        let mut bad = plain_box(0.0, 0.0, 20.0, 20.0);
        bad.opacity = f32::NAN;
        let mut content_h = 0;
        let mut sink_buf = Vec::new();
        let rc = unsafe {
            crate::lp_render_boxes_png(
                r,
                &bad,
                1,
                plain_opts(40, 40, 0),
                &mut content_h,
                (&mut sink_buf as *mut Vec<u8>).cast(),
                collect_png_bytes,
            )
        };
        assert_eq!(rc, crate::RC_INVALID);

        unsafe { crate::lp_render_free(r) };
    }

    fn outline_bbox_height(font_ref: &skrifa::FontRef, gid: GlyphId) -> f32 {
        struct BoundsPen {
            min_y: f32,
            max_y: f32,
        }
        impl BoundsPen {
            fn point(&mut self, y: f32) {
                self.min_y = self.min_y.min(y);
                self.max_y = self.max_y.max(y);
            }
        }
        impl skrifa::outline::OutlinePen for BoundsPen {
            fn move_to(&mut self, _x: f32, y: f32) {
                self.point(y);
            }
            fn line_to(&mut self, _x: f32, y: f32) {
                self.point(y);
            }
            fn quad_to(&mut self, _cx0: f32, cy0: f32, _x: f32, y: f32) {
                self.point(cy0);
                self.point(y);
            }
            fn curve_to(&mut self, _cx0: f32, cy0: f32, _cx1: f32, cy1: f32, _x: f32, y: f32) {
                self.point(cy0);
                self.point(cy1);
                self.point(y);
            }
            fn close(&mut self) {}
        }

        let mut pen = BoundsPen {
            min_y: f32::INFINITY,
            max_y: f32::NEG_INFINITY,
        };
        let og = font_ref.outline_glyphs().get(gid).expect("glyph outline");
        og.draw(
            skrifa::outline::DrawSettings::unhinted(Size::unscaled(), LocationRef::default()),
            &mut pen,
        )
        .expect("draw outline");
        pen.max_y - pen.min_y
    }

    #[test]
    fn is_monospace_resolves_css_family_lists() {
        let mut eng = MetricsEngine::new();
        assert!(eng.is_monospace("monospace"));
        assert!(eng.is_monospace("ui-monospace"));
        assert!(eng.is_monospace("'FakeFont12345', monospace"));
        assert!(eng.is_monospace("'DejaVu Sans Mono', sans-serif"));
        assert!(eng.is_monospace("'Liberation Mono'"));
        assert!(!eng.is_monospace("sans-serif"));
        assert!(!eng.is_monospace("serif"));
        assert!(!eng.is_monospace("'DejaVu Sans', monospace"));
        assert!(!eng.is_monospace(""));
    }

    #[test]
    fn layout_exports_distinct_static_ttf_instances_for_regular_and_bold_cjk() {
        use skrifa::raw::TableProvider;

        let r = unsafe { crate::lp_render_new(std::ptr::null(), 0) };
        assert!(!r.is_null());

        let text = "一永国龘";
        let reg_span = crate::LpSpan {
            text: text.as_ptr(),
            len: text.len(),
            flags: 0,
            color: 0,
            href: b"".as_ptr(),
            href_len: 0,
        };
        let bold_span = crate::LpSpan {
            text: text.as_ptr(),
            len: text.len(),
            flags: crate::SPAN_BOLD,
            color: 0,
            href: b"".as_ptr(),
            href_len: 0,
        };
        let blocks = [
            crate::LpBlock {
                spans: &reg_span,
                spans_len: 1,
                marker: b"".as_ptr(),
                marker_len: 0,
                kind: 0,
                level: 0,
                list_depth: 0,
                quote_depth: 0,
                flags: 0,
            },
            crate::LpBlock {
                spans: &bold_span,
                spans_len: 1,
                marker: b"".as_ptr(),
                marker_len: 0,
                kind: crate::BLOCK_HEADING,
                level: 1,
                list_depth: 0,
                quote_depth: 0,
                flags: 0,
            },
        ];
        let mut layout = std::mem::MaybeUninit::<crate::LpLayout>::uninit();
        let handle = unsafe {
            crate::lp_layout_new(
                r,
                blocks.as_ptr(),
                blocks.len(),
                600.0,
                16.0,
                layout.as_mut_ptr(),
            )
        };
        assert!(!handle.is_null());
        let layout = unsafe { layout.assume_init() };
        let fonts = unsafe { std::slice::from_raw_parts(layout.fonts, layout.fonts_len) };
        let runs = unsafe { std::slice::from_raw_parts(layout.runs, layout.runs_len) };
        let clusters = unsafe { std::slice::from_raw_parts(layout.clusters, layout.clusters_len) };
        let glyphs = unsafe { std::slice::from_raw_parts(layout.glyphs, layout.glyphs_len) };

        let cjk_fonts: Vec<(usize, &str)> = fonts
            .iter()
            .enumerate()
            .filter_map(|(i, f)| {
                let name = std::str::from_utf8(unsafe {
                    std::slice::from_raw_parts(f.name, f.name_len)
                })
                .ok()?;
                name.starts_with("NotoSansSC").then_some((i, name))
            })
            .collect();
        assert!(
            cjk_fonts.len() >= 2,
            "expected >= 2 distinct NotoSansSC LpFont entries, got {cjk_fonts:?}"
        );
        assert_eq!(runs.len(), 2);
        assert_ne!(runs[0].font, runs[1].font);
        assert_eq!(clusters[0].font, runs[0].font);
        assert_eq!(clusters[text.chars().count()].font, runs[1].font);

        let reg_font = &fonts[runs[0].font as usize];
        let bold_font = &fonts[runs[1].font as usize];
        let reg_bytes = unsafe { std::slice::from_raw_parts(reg_font.data, reg_font.data_len) };
        let bold_bytes = unsafe { std::slice::from_raw_parts(bold_font.data, bold_font.data_len) };

        let reg_ref = skrifa::FontRef::new(reg_bytes).expect("parse regular static TTF");
        let bold_ref = skrifa::FontRef::new(bold_bytes).expect("parse bold static TTF");
        assert!(reg_ref.fvar().is_err(), "regular exported TTF must omit fvar");
        assert!(bold_ref.fvar().is_err(), "bold exported TTF must omit fvar");

        let yi_gid = GlyphId::new(glyphs[runs[0].glyphs as usize].id);
        let reg_h = outline_bbox_height(&reg_ref, yi_gid);
        let bold_h = outline_bbox_height(&bold_ref, yi_gid);
        assert!(
            reg_h > 60.0,
            "regular U+4E00 stroke height should exceed 60 units (not Thin 33), got {reg_h}"
        );
        assert!(
            bold_h > reg_h * 1.2,
            "bold U+4E00 stroke height ({bold_h}) should exceed 120% of regular ({reg_h})"
        );

        unsafe {
            crate::lp_layout_free(handle);
            crate::lp_render_free(r);
        }
    }
}

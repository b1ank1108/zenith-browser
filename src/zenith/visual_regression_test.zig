const std = @import("std");

const js = @import("../browser/js/js.zig");
const Frame = @import("../browser/Frame.zig");
const pdf = @import("../browser/pdf.zig");
const screenshot = @import("../browser/screenshot.zig");
const testing = @import("../testing.zig");
const visual_style_test = @import("visual_style_test.zig");

const std_testing = std.testing;
const Allocator = std.mem.Allocator;
const DecodedPng = visual_style_test.DecodedPng;

const InkStats = struct {
    dark_pixels: u32,
    ink_mass: u64,
};

fn renderPreparedPng(arena: Allocator, frame: *Frame, opts: screenshot.Opts) !DecodedPng {
    const prepared = try screenshot.preparePng(arena, .{ .root = frame.document.asNode() }, opts, frame);
    var aw: std.Io.Writer.Allocating = .init(arena);
    _ = try prepared.write(&aw.writer);
    return visual_style_test.decodeRgbaPng(arena, aw.written());
}

fn expectRectNear(
    frame: *Frame,
    arena: Allocator,
    id: []const u8,
    want_x: f64,
    want_y: f64,
    want_w: f64,
    want_h: f64,
) !void {
    const expr = try std.fmt.allocPrintSentinel(
        arena,
        "(() => {{ const r = document.getElementById('{s}').getBoundingClientRect(); return `${{r.x}},${{r.y}},${{r.width}},${{r.height}}`; }})()",
        .{id},
        0,
    );
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const val = try ls.local.exec(expr, null);
    const raw = try val.toStringSlice();
    var it = std.mem.splitScalar(u8, raw, ',');
    const got_x = try std.fmt.parseFloat(f64, it.next().?);
    const got_y = try std.fmt.parseFloat(f64, it.next().?);
    const got_w = try std.fmt.parseFloat(f64, it.next().?);
    const got_h = try std.fmt.parseFloat(f64, it.next().?);
    try testing.expectDelta(want_x, got_x, 1.0);
    try testing.expectDelta(want_y, got_y, 1.0);
    try testing.expectDelta(want_w, got_w, 1.0);
    try testing.expectDelta(want_h, got_h, 1.0);
}

fn measureDarkInk(img: DecodedPng, x0: u32, y0: u32, x1: u32, y1: u32) InkStats {
    var dark: u32 = 0;
    var mass: u64 = 0;
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            const lum: u32 = (@as(u32, p[0]) + @as(u32, p[1]) + @as(u32, p[2])) / 3;
            if (lum < 245) mass += 255 - lum;
            if (lum < 200) dark += 1;
        }
    }
    return .{ .dark_pixels = dark, .ink_mass = mass };
}

fn countColorDiffPixels(img: DecodedPng, x0: u32, y0: u32, x1: u32, y1: u32, bg: [4]u8, min_delta: u16) u32 {
    var count: u32 = 0;
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            const dr: u16 = if (p[0] >= bg[0]) p[0] - bg[0] else bg[0] - p[0];
            const dg: u16 = if (p[1] >= bg[1]) p[1] - bg[1] else bg[1] - p[1];
            const db: u16 = if (p[2] >= bg[2]) p[2] - bg[2] else bg[2] - p[2];
            if (dr + dg + db >= min_delta) count += 1;
        }
    }
    return count;
}

fn expectSolidRegion(img: DecodedPng, x0: u32, y0: u32, x1: u32, y1: u32, want: [4]u8) !void {
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            try std_testing.expectEqual(want, img.pixel(@intCast(x), @intCast(y)));
        }
    }
}

test "zenith.visual_regression: CJK simplified, traditional, rare glyphs and bold stroke density" {
    var arena = std.heap.ArenaAllocator.init(std_testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const browser = frame.page.session.browser;
    browser.setViewportOverride(.{ .width = 640, .height = 240, .scale = 1 });
    defer browser.setViewportOverride(null);

    _ = try visual_style_test.setupDoc(frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #ffffff; color: #000000; }
        \\.cell { position: absolute; width: 48px; height: 48px; font-size: 32px; color: #000000; }
        \\.bold { font-weight: 700; }
        \\.mixed { position: absolute; left: 20px; top: 156px; width: 580px; height: 48px; font-size: 26px; color: #0f172a; }
    ,
        \\<div id="r0" class="cell" style="left:20px;top:20px">简</div>
        \\<div id="r1" class="cell" style="left:80px;top:20px">体</div>
        \\<div id="r2" class="cell" style="left:140px;top:20px">繁</div>
        \\<div id="r3" class="cell" style="left:200px;top:20px">體</div>
        \\<div id="r4" class="cell" style="left:260px;top:20px">龘</div>
        \\<div id="r5" class="cell" style="left:320px;top:20px">齉</div>
        \\<div id="b0" class="cell bold" style="left:20px;top:88px">简</div>
        \\<div id="b1" class="cell bold" style="left:80px;top:88px">体</div>
        \\<div id="b2" class="cell bold" style="left:140px;top:88px">繁</div>
        \\<div id="b3" class="cell bold" style="left:200px;top:88px">體</div>
        \\<div id="b4" class="cell bold" style="left:260px;top:88px">龘</div>
        \\<div id="b5" class="cell bold" style="left:320px;top:88px">齉</div>
        \\<div id="mixed" class="mixed">Zenith 简体繁體龘齉 2026</div>
    );

    try expectRectNear(frame, aa, "r0", 20, 20, 48, 48);
    try expectRectNear(frame, aa, "r5", 320, 20, 48, 48);
    try expectRectNear(frame, aa, "b0", 20, 88, 48, 48);
    try expectRectNear(frame, aa, "b5", 320, 88, 48, 48);
    try expectRectNear(frame, aa, "mixed", 20, 156, 580, 48);

    const img = try renderPreparedPng(aa, frame, .{ .width = 640, .height = 240, .mode = .layout });
    try std_testing.expectEqual(@as(u32, 640), img.width);
    try std_testing.expectEqual(@as(u32, 240), img.height);

    var reg_total: u64 = 0;
    var bold_total: u64 = 0;
    var reg_masses: [6]u64 = undefined;
    for (0..6) |i| {
        const x0: u32 = 20 + @as(u32, @intCast(i)) * 60;
        const reg = measureDarkInk(img, x0, 20, x0 + 48, 68);
        const bold = measureDarkInk(img, x0, 88, x0 + 48, 136);
        try testing.expect(reg.dark_pixels >= 30);
        try testing.expect(bold.dark_pixels >= 40);
        try testing.expect(bold.ink_mass > reg.ink_mass);
        reg_masses[i] = reg.ink_mass;
        reg_total += reg.ink_mass;
        bold_total += bold.ink_mass;
    }
    try testing.expect(bold_total * 100 > reg_total * 115);
    try testing.expect(reg_masses[4] > reg_masses[1]);

    const mixed_latin = measureDarkInk(img, 20, 156, 110, 204);
    const mixed_cjk = measureDarkInk(img, 110, 156, 320, 204);
    try testing.expect(mixed_latin.dark_pixels >= 40);
    try testing.expect(mixed_cjk.dark_pixels >= 120);
}

test "zenith.visual_regression: realistic Chinese card with canvas bg, rounded border, padding, alignment, and broken img alt" {
    var arena = std.heap.ArenaAllocator.init(std_testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const browser = frame.page.session.browser;
    browser.setViewportOverride(.{ .width = 800, .height = 340, .scale = 1 });
    defer browser.setViewportOverride(null);

    _ = try visual_style_test.setupDoc(frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #f1f5f9; color: #0f172a; }
        \\.card {
        \\  position: absolute; left: 40px; top: 30px; width: 360px; height: 240px;
        \\  background: #ffffff; border: 4px solid #2563eb; border-radius: 16px;
        \\  padding: 20px 24px;
        \\}
        \\.card-title {
        \\  height: 36px; margin-bottom: 16px;
        \\  text-align: center; font-size: 22px; font-weight: 700; color: #0f172a;
        \\}
        \\.card-meta {
        \\  height: 32px;
        \\  text-align: right; font-size: 18px; color: #dc2626;
        \\}
        \\.padded-copy {
        \\  position: absolute; left: 440px; top: 30px; width: 320px; height: 96px;
        \\  background: #ffffff; border: 3px solid #0f766e; border-radius: 12px;
        \\  padding: 20px 16px 12px 36px; color: #0f766e; font-size: 20px;
        \\}
        \\.broken {
        \\  position: absolute; left: 440px; top: 150px; width: 160px; height: 52px;
        \\  background: #e2e8f0; border: 2px solid #64748b; padding: 6px 8px;
        \\  color: #334155; font-size: 16px;
        \\}
    ,
        \\<div id="card" class="card">
        \\  <div id="card-title" class="card-title">安全概览</div>
        \\  <div id="card-meta" class="card-meta">已验证</div>
        \\</div>
        \\<div id="padded-copy" class="padded-copy">内边距验证</div>
        \\<img id="broken-img" class="broken" alt="资产拓扑图占位说明超长文本不会溢出边框外">
    );

    try expectRectNear(frame, aa, "card", 40, 30, 360, 240);
    try expectRectNear(frame, aa, "card-title", 64, 50, 312, 36);
    try expectRectNear(frame, aa, "card-meta", 64, 102, 312, 32);
    try expectRectNear(frame, aa, "padded-copy", 440, 30, 320, 96);
    try expectRectNear(frame, aa, "broken-img", 440, 150, 160, 52);

    const img = try renderPreparedPng(aa, frame, .{ .width = 800, .height = 340, .mode = .layout });

    const canvas_bg = [4]u8{ 0xf1, 0xf5, 0xf9, 0xff };
    const white = [4]u8{ 0xff, 0xff, 0xff, 0xff };
    try std_testing.expectEqual(canvas_bg, img.pixel(10, 10));
    try std_testing.expectEqual(canvas_bg, img.pixel(790, 330));

    try std_testing.expectEqual(canvas_bg, img.pixel(40, 30));
    try std_testing.expectEqual(canvas_bg, img.pixel(399, 30));
    try std_testing.expectEqual([4]u8{ 0x25, 0x63, 0xeb, 0xff }, img.pixel(220, 31));
    try std_testing.expectEqual(white, img.pixel(220, 240));

    try expectSolidRegion(img, 50, 50, 130, 86, white);
    try expectSolidRegion(img, 310, 50, 390, 86, white);
    const title_ink = measureDarkInk(img, 145, 50, 295, 86);
    try testing.expect(title_ink.dark_pixels >= 80);

    var red_left: u32 = 0;
    var red_right: u32 = 0;
    for (102..134) |y| {
        for (64..220) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] > 180 and p[1] < 100 and p[2] < 100) red_left += 1;
        }
        for (260..380) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] > 180 and p[1] < 100 and p[2] < 100) red_right += 1;
        }
    }
    try std_testing.expectEqual(@as(u32, 0), red_left);
    try testing.expect(red_right >= 40);

    try std_testing.expectEqual(canvas_bg, img.pixel(440, 30));
    try std_testing.expectEqual([4]u8{ 0x0f, 0x76, 0x6e, 0xff }, img.pixel(600, 31));
    try expectSolidRegion(img, 452, 34, 748, 51, white);
    try expectSolidRegion(img, 444, 42, 476, 114, white);
    const padded_ink = countColorDiffPixels(img, 479, 53, 620, 96, white, 90);
    try testing.expect(padded_ink >= 60);

    const img_bg = [4]u8{ 0xe2, 0xe8, 0xf0, 0xff };
    try std_testing.expectEqual([4]u8{ 0x64, 0x74, 0x8b, 0xff }, img.pixel(520, 151));
    try std_testing.expectEqual(img_bg, img.pixel(445, 197));
    const alt_ink = countColorDiffPixels(img, 446, 156, 594, 196, img_bg, 80);
    try testing.expect(alt_ink >= 50);
    try expectSolidRegion(img, 603, 150, 760, 202, canvas_bg);
}

test "zenith.visual_regression: stacked stylesheet modals centered by transform, standalone translate, and inset auto-margin" {
    var arena = std.heap.ArenaAllocator.init(std_testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const browser = frame.page.session.browser;
    browser.setViewportOverride(.{ .width = 800, .height = 600, .scale = 1 });
    defer browser.setViewportOverride(null);

    _ = try visual_style_test.setupDoc(frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #ffffff; }
        \\.backdrop {
        \\  position: fixed; left: 0; top: 0; width: 800px; height: 600px;
        \\  background: rgba(0, 0, 0, 0.5); z-index: 10;
        \\}
        \\.modal-transform {
        \\  position: fixed; left: 50%; top: 50%; width: 460px; height: 320px;
        \\  transform: translate(-50%, -50%);
        \\  background: #dbeafe; border: 3px solid #1d4ed8; border-radius: 12px;
        \\  z-index: 20;
        \\}
        \\.modal-translate {
        \\  position: fixed; left: 50%; top: 50%; width: 340px; height: 220px;
        \\  translate: -50% -50%;
        \\  background: #dcfce7; border: 3px solid #15803d; border-radius: 12px;
        \\  z-index: 30;
        \\}
        \\.modal-inset {
        \\  position: fixed; inset: 0; margin: auto; width: 220px; height: 120px;
        \\  background: #fef3c7; border: 3px solid #b45309; border-radius: 12px;
        \\  padding: 18px 16px; text-align: center; color: #7c2d12;
        \\  font-size: 20px; font-weight: 700;
        \\  z-index: 40;
        \\}
    ,
        \\<div id="modal-inset" class="modal-inset">确认操作</div>
        \\<div id="modal-translate" class="modal-translate"></div>
        \\<div id="modal-transform" class="modal-transform"></div>
        \\<div id="backdrop" class="backdrop"></div>
    );

    try expectRectNear(frame, aa, "backdrop", 0, 0, 800, 600);
    try expectRectNear(frame, aa, "modal-transform", 170, 140, 460, 320);
    try expectRectNear(frame, aa, "modal-translate", 230, 190, 340, 220);
    try expectRectNear(frame, aa, "modal-inset", 290, 240, 220, 120);

    const img = try renderPreparedPng(aa, frame, .{ .width = 800, .height = 600, .mode = .layout });

    for ([_][2]u32{ .{ 20, 20 }, .{ 780, 580 }, .{ 170, 140 } }) |pt| {
        const px = img.pixel(pt[0], pt[1]);
        try visual_style_test.expectChannelNear(128, px[0], 3);
        try visual_style_test.expectChannelNear(128, px[1], 3);
        try visual_style_test.expectChannelNear(128, px[2], 3);
    }

    const tf_bg = [4]u8{ 0xdb, 0xea, 0xfe, 0xff };
    try std_testing.expectEqual([4]u8{ 0x1d, 0x4e, 0xd8, 0xff }, img.pixel(400, 141));
    try std_testing.expectEqual(tf_bg, img.pixel(185, 160));
    try std_testing.expectEqual(tf_bg, img.pixel(615, 440));

    const tr_bg = [4]u8{ 0xdc, 0xfc, 0xe7, 0xff };
    try std_testing.expectEqual(tf_bg, img.pixel(230, 190));
    try std_testing.expectEqual([4]u8{ 0x15, 0x80, 0x3d, 0xff }, img.pixel(400, 191));
    try std_testing.expectEqual(tr_bg, img.pixel(245, 210));
    try std_testing.expectEqual(tr_bg, img.pixel(555, 390));

    const inset_bg = [4]u8{ 0xfe, 0xf3, 0xc7, 0xff };
    try std_testing.expectEqual(tr_bg, img.pixel(290, 240));
    try std_testing.expectEqual([4]u8{ 0xb4, 0x53, 0x09, 0xff }, img.pixel(400, 241));
    try std_testing.expectEqual(inset_bg, img.pixel(305, 345));
    try expectSolidRegion(img, 294, 258, 306, 300, inset_bg);
    try expectSolidRegion(img, 494, 258, 506, 300, inset_bg);
    const modal_ink = countColorDiffPixels(img, 330, 258, 470, 308, inset_bg, 120);
    try testing.expect(modal_ink >= 60);
}

fn renderReaderInk(arena: Allocator, body_html: []const u8) !InkStats {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    _ = try visual_style_test.setupDoc(frame, "", body_html);
    const img = try renderPreparedPng(arena, frame, .{ .width = 480, .mode = .reader });
    try std_testing.expectEqual(@as(u32, 480), img.width);
    try testing.expect(img.height >= 24);
    return measureDarkInk(img, 0, 0, img.width, img.height);
}

test "zenith.visual_regression: reader mode renders CJK simplified, traditional, rare, and bold text" {
    var arena = std.heap.ArenaAllocator.init(std_testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const reg_ink = try renderReaderInk(aa, "<p>简体繁體龘齉</p>");
    const bold_ink = try renderReaderInk(aa, "<p><b>简体繁體龘齉</b></p>");

    try testing.expect(reg_ink.dark_pixels >= 120);
    try testing.expect(bold_ink.dark_pixels >= 150);
    try testing.expect(bold_ink.ink_mass * 100 > reg_ink.ink_mass * 115);

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        _ = try visual_style_test.setupDoc(frame, "",
            \\<h1>中文视觉回归标题</h1>
            \\<p>常规混合 English 简体繁體龘齉</p>
            \\<p><b>粗体强调 简体繁體龘齉</b></p>
        );
        const img = try renderPreparedPng(aa, frame, .{ .width = 480, .mode = .reader });
        try std_testing.expectEqual(@as(u32, 480), img.width);
        try testing.expect(img.height >= 100);
        const third = img.height / 3;
        try testing.expect(measureDarkInk(img, 0, 0, img.width, third).dark_pixels >= 80);
        try testing.expect(measureDarkInk(img, 0, third, img.width, third * 2).dark_pixels >= 80);
        try testing.expect(measureDarkInk(img, 0, third * 2, img.width, img.height).dark_pixels >= 80);
    }
}

test "zenith.visual_regression: PDF embeds distinct regular and bold CJK font subsets" {
    var arena = std.heap.ArenaAllocator.init(std_testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    _ = try visual_style_test.setupDoc(frame, "", "<h1>一永国</h1><p>一永国</p>");

    var aw: std.Io.Writer.Allocating = .init(aa);
    try pdf.print(aa, .{ .root = frame.document.asNode() }, .{}, &aw.writer, frame);
    const out = aw.written();

    try testing.expectEqual("%PDF-1.4\n", out[0..9]);
    try testing.expectEqual("%%EOF\n", out[out.len - 6 ..]);
    try std_testing.expect(std.mem.find(u8, out, "/BaseFont /LPSUBS+NotoSansSC ") != null);
    try std_testing.expect(std.mem.find(u8, out, "/BaseFont /LPSUBS+NotoSansSC-Bold ") != null);
    try std_testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "/FontFile2"));
    try std_testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "/Subtype /Type0"));
    try std_testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, "/ToUnicode"));
    try testing.expect(out.len < 60_000);
}

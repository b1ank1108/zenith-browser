const std = @import("std");

const js = @import("../browser/js/js.zig");
const Frame = @import("../browser/Frame.zig");
const Element = @import("../browser/webapi/Element.zig");
const screenshot = @import("../browser/screenshot.zig");
const testing = @import("../testing.zig");
const std_testing = std.testing;

const Allocator = std.mem.Allocator;

pub const DecodedPng = struct {
    width: u32,
    height: u32,
    rgba: []u8,

    pub fn pixel(self: DecodedPng, x: u32, y: u32) [4]u8 {
        const idx = (@as(usize, y) * self.width + x) * 4;
        return self.rgba[idx..][0..4].*;
    }
};

fn paethPredictor(a: u8, b: u8, c: u8) u8 {
    const ia: i32 = a;
    const ib: i32 = b;
    const ic: i32 = c;
    const p = ia + ib - ic;
    const pa = @abs(p - ia);
    const pb = @abs(p - ib);
    const pc = @abs(p - ic);
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}

pub fn decodeRgbaPng(arena: Allocator, png_bytes: []const u8) !DecodedPng {
    if (png_bytes.len < 33 or !std.mem.eql(u8, png_bytes[0..8], "\x89PNG\r\n\x1a\n")) {
        return error.InvalidPng;
    }
    const width = std.mem.readInt(u32, png_bytes[16..20], .big);
    const height = std.mem.readInt(u32, png_bytes[20..24], .big);
    if (png_bytes[24] != 8 or png_bytes[25] != 6) return error.UnsupportedPngFormat;

    var idat: std.ArrayList(u8) = .empty;
    var pos: usize = 8;
    while (pos + 12 <= png_bytes.len) {
        const chunk_len = std.mem.readInt(u32, png_bytes[pos..][0..4], .big);
        const chunk_type = png_bytes[pos + 4 ..][0..4];
        const data_start = pos + 8;
        const data_end = data_start + chunk_len;
        if (data_end + 4 > png_bytes.len) return error.InvalidPng;
        if (std.mem.eql(u8, chunk_type, "IDAT")) {
            try idat.appendSlice(arena, png_bytes[data_start..data_end]);
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            break;
        }
        pos = data_end + 4;
    }

    var in_reader = std.Io.Reader.fixed(idat.items);
    const window_buf = try arena.alloc(u8, std.compress.flate.max_window_len);
    var decomp = std.compress.flate.Decompress.init(&in_reader, .zlib, window_buf);
    var raw_out: std.Io.Writer.Allocating = .init(arena);
    _ = try decomp.reader.streamRemaining(&raw_out.writer);
    const raw = raw_out.written();

    const bpp: usize = 4;
    const stride = @as(usize, width) * bpp;
    if (raw.len != @as(usize, height) * (stride + 1)) return error.InvalidPng;

    const rgba = try arena.alloc(u8, @as(usize, height) * stride);
    for (0..height) |y| {
        const filter = raw[y * (stride + 1)];
        const src = raw[y * (stride + 1) + 1 ..][0..stride];
        const dst = rgba[y * stride ..][0..stride];
        const prev: ?[]const u8 = if (y > 0) rgba[(y - 1) * stride ..][0..stride] else null;
        for (0..stride) |x| {
            const left: u8 = if (x >= bpp) dst[x - bpp] else 0;
            const up: u8 = if (prev) |p| p[x] else 0;
            const up_left: u8 = if (prev) |p| (if (x >= bpp) p[x - bpp] else 0) else 0;
            dst[x] = switch (filter) {
                0 => src[x],
                1 => src[x] +% left,
                2 => src[x] +% up,
                3 => src[x] +% @as(u8, @intCast((@as(u16, left) + @as(u16, up)) / 2)),
                4 => src[x] +% paethPredictor(left, up, up_left),
                else => return error.InvalidPng,
            };
        }
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

pub fn setupDoc(frame: *Frame, css: []const u8, body_html: []const u8) !*Element {
    const doc = frame.document;
    const root = (try doc.createElement("html", null, frame)).asNode();
    _ = try doc.asNode().appendChild(root, frame);
    if (css.len > 0) {
        const head = (try doc.createElement("head", null, frame)).asNode();
        _ = try root.appendChild(head, frame);
        const style_el = (try doc.createElement("style", null, frame)).asNode();
        try style_el.setTextContent(css, frame);
        _ = try head.appendChild(style_el, frame);
    }
    const body_el = try doc.createElement("body", null, frame);
    _ = try root.appendChild(body_el.asNode(), frame);
    if (body_html.len > 0) {
        try Frame.parse.htmlAsChildren(frame, body_el.asNode(), body_html);
    }
    return body_el;
}

fn renderDocPng(arena: Allocator, frame: *Frame, css: []const u8, body_html: []const u8, width: u32, height: u32) !DecodedPng {
    _ = try setupDoc(frame, css, body_html);

    const browser = frame.page.session.browser;
    browser.setViewportOverride(.{ .width = width, .height = height, .scale = 1 });
    defer browser.setViewportOverride(null);

    var aw: std.Io.Writer.Allocating = .init(arena);
    _ = try screenshot.png(arena, .{ .root = frame.document.asNode() }, .{
        .width = width,
        .height = height,
        .mode = .layout,
    }, &aw.writer, frame);
    return decodeRgbaPng(arena, aw.written());
}

pub fn expectChannelNear(expected: u8, actual: u8, tol: u8) !void {
    const diff = if (expected >= actual) expected - actual else actual - expected;
    if (diff > tol) {
        std.debug.print("channel mismatch: expected {d} (+/-{d}), got {d}\n", .{ expected, tol, actual });
        return error.TestExpectedEqual;
    }
}

test "zenith.visual_style: canvas background propagation from body and html" {
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        const img = try renderDocPng(
            testing.arena_allocator,
            frame,
            "body { margin: 0; background-color: #102030; }",
            "<div style=\"height: 20px\"></div>",
            120,
            100,
        );
        try std_testing.expectEqual([4]u8{ 0x10, 0x20, 0x30, 0xff }, img.pixel(60, 80));
        try std_testing.expectEqual([4]u8{ 0x10, 0x20, 0x30, 0xff }, img.pixel(10, 10));
    }
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        const img = try renderDocPng(
            testing.arena_allocator,
            frame,
            "html { background: #112233; } body { margin: 0; height: 30px; background: #445566; }",
            "",
            120,
            100,
        );
        try std_testing.expectEqual([4]u8{ 0x44, 0x55, 0x66, 0xff }, img.pixel(60, 15));
        try std_testing.expectEqual([4]u8{ 0x11, 0x22, 0x33, 0xff }, img.pixel(60, 80));
    }
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        const img = try renderDocPng(
            testing.arena_allocator,
            frame,
            "body { margin: 0; height: 40px; background: rgba(0, 0, 0, 0.5); }",
            "",
            100,
            80,
        );
        const inside_body = img.pixel(50, 20);
        const outside_body = img.pixel(50, 65);
        try std_testing.expectEqual(outside_body, inside_body);
        try expectChannelNear(128, inside_body[0], 3);
    }
}

test "zenith.visual_style: background, border, border-radius, none/hidden border, and opacity" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\* { box-sizing: border-box; }
        \\:root { --brand: #2563eb; }
        \\body { margin: 0; background: #ffffff; }
        \\.card { position: absolute; left: 20px; top: 20px; width: 100px; height: 60px;
        \\        background-color: var(--brand); border: 4px solid #1e3a8a; border-radius: 14px; }
        \\.noborder { position: absolute; left: 140px; top: 20px; width: 40px; height: 40px;
        \\            background: #10b981; border-width: 6px; border-color: #ef4444; border-style: none; }
        \\.outer { position: absolute; left: 20px; top: 100px; width: 80px; height: 40px; opacity: 0.5; }
        \\.inner { width: 80px; height: 40px; background: #000000; opacity: 0.5; }
    ,
        \\<div class="card"></div>
        \\<div class="noborder"></div>
        \\<div class="outer"><div class="inner"></div></div>
    ,
        220,
        160,
    );

    try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(20, 20));
    try std_testing.expectEqual([4]u8{ 0x1e, 0x3a, 0x8a, 0xff }, img.pixel(70, 22));
    try std_testing.expectEqual([4]u8{ 0x25, 0x63, 0xeb, 0xff }, img.pixel(70, 50));
    try std_testing.expectEqual([4]u8{ 0x10, 0xb9, 0x81, 0xff }, img.pixel(141, 21));

    const nested = img.pixel(60, 120);
    try expectChannelNear(191, nested[0], 4);
    try expectChannelNear(191, nested[1], 4);
    try expectChannelNear(191, nested[2], 4);
}

test "zenith.visual_style: text color, link override, padding inset, and text-align" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #ffffff; }
        \\.pad { position: absolute; left: 0; top: 0; width: 220px; height: 48px;
        \\       padding: 12px 24px 8px 40px; color: #dc2626; font-size: 20px; }
        \\.right { position: absolute; left: 0; top: 56px; width: 220px; height: 40px;
        \\         padding: 4px 16px; text-align: right; color: #000000; font-size: 20px; }
        \\.btn { position: absolute; left: 10px; top: 104px; width: 140px; height: 36px;
        \\       background: #000000; color: #ffffff; text-decoration: none; text-align: center;
        \\       padding-top: 8px; font-size: 18px; display: inline-block; }
    ,
        \\<div class="pad">MM</div>
        \\<div class="right">MM</div>
        \\<a class="btn" href="/go">MM</a>
    ,
        240,
        150,
    );

    for (0..46) |y| {
        for (0..38) |x| {
            try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(@intCast(x), @intCast(y)));
        }
    }
    for (0..11) |y| {
        for (0..220) |x| {
            try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(@intCast(x), @intCast(y)));
        }
    }
    var red_ink: u32 = 0;
    for (12..44) |y| {
        for (40..120) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] > 180 and p[1] < 100 and p[2] < 100) red_ink += 1;
        }
    }
    try testing.expect(red_ink > 20);

    var right_ink_left_half: u32 = 0;
    var right_ink_right_half: u32 = 0;
    for (56..96) |y| {
        for (0..100) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] < 200) right_ink_left_half += 1;
        }
        for (130..210) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] < 200) right_ink_right_half += 1;
        }
    }
    try testing.expectEqual(@as(u32, 0), right_ink_left_half);
    try testing.expect(right_ink_right_half > 20);

    var white_ink: u32 = 0;
    var blue_ink: u32 = 0;
    for (110..136) |y| {
        for (40..120) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] > 200 and p[1] > 200 and p[2] > 200) white_ink += 1;
            if (p[2] > 120 and p[0] < 60) blue_ink += 1;
        }
    }
    try testing.expect(white_ink > 15);
    try testing.expectEqual(@as(u32, 0), blue_ink);
}

test "zenith.visual_style: z-index stacking order places modal above later backdrop and isolates stacking contexts" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\body { margin: 0; background: #ffffff; }
        \\.modal { position: fixed; left: 40px; top: 30px; width: 120px; height: 60px;
        \\         background: #ffffff; border: 2px solid #2563eb; z-index: 20; }
        \\.backdrop { position: fixed; left: 0; top: 0; width: 200px; height: 120px;
        \\            background: rgba(0, 0, 0, 0.5); z-index: 10; }
        \\.trap-a { position: absolute; left: 10px; top: 130px; width: 80px; height: 40px;
        \\          background: #22c55e; z-index: 1; }
        \\.trap-a-high { position: absolute; left: 0; top: 0; width: 80px; height: 40px;
        \\               background: #ef4444; z-index: 9999; }
        \\.trap-b { position: absolute; left: 10px; top: 130px; width: 80px; height: 40px;
        \\          background: #3b82f6; z-index: 2; }
        \\.neg { position: absolute; left: 120px; top: 130px; width: 60px; height: 40px;
        \\       background: #f59e0b; z-index: -1; }
        \\.flow-over { position: static; margin-left: 120px; margin-top: 130px; width: 60px; height: 40px;
        \\             background: #8b5cf6; }
    ,
        \\<div class="modal"></div>
        \\<div class="backdrop"></div>
        \\<div class="trap-a"><div class="trap-a-high"></div></div>
        \\<div class="trap-b"></div>
        \\<div class="neg"></div>
        \\<div class="flow-over"></div>
    ,
        200,
        180,
    );

    const mask_px = img.pixel(10, 10);
    try expectChannelNear(128, mask_px[0], 3);
    try expectChannelNear(128, mask_px[1], 3);
    try expectChannelNear(128, mask_px[2], 3);

    try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(100, 60));
    try std_testing.expectEqual([4]u8{ 0x25, 0x63, 0xeb, 0xff }, img.pixel(100, 31));
    try std_testing.expectEqual([4]u8{ 0x3b, 0x82, 0xf6, 0xff }, img.pixel(50, 150));
    try std_testing.expectEqual([4]u8{ 0x8b, 0x5c, 0xf6, 0xff }, img.pixel(150, 150));
}

test "zenith.visual_style: multi-span colors, transparent text, percentage padding, border-radius 50%, hidden and default-width borders" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #ffffff; }
        \\.row { position: absolute; left: 0; top: 0; width: 200px; height: 40px; font-size: 20px; }
        \\.red { color: #ff0000; }
        \\.ghost { color: transparent; }
        \\.blue { color: #0000ff; }
        \\.circle { position: absolute; left: 10px; top: 50px; width: 60px; height: 60px;
        \\          color: #16a34a; border: 4px solid; border-radius: 50%; background: #dcfce7; }
        \\.pct-pad { position: absolute; left: 90px; top: 50px; width: 100px; height: 50px;
        \\           padding-left: 10%; color: #000000; font-size: 16px; }
        \\.hidden-border { position: absolute; left: 90px; top: 110px; width: 40px; height: 30px;
        \\                 background: #fbbf24; border-width: 5px; border-color: #000000; border-style: hidden; }
        \\.med-border { position: absolute; left: 140px; top: 110px; width: 40px; height: 30px;
        \\              background: #ffffff; border-style: solid; border-color: #dc2626; }
    ,
        \\<div class="row"><span class="red">M</span><span class="ghost">MMMM</span><span class="blue">M</span></div>
        \\<div class="circle"></div>
        \\<div class="pct-pad">M</div>
        \\<div class="hidden-border"></div>
        \\<div class="med-border"></div>
    ,
        200,
        150,
    );

    var red_x_max: u32 = 0;
    var blue_x_min: u32 = 200;
    for (0..32) |y| {
        for (0..200) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] > 200 and p[1] < 80 and p[2] < 80) red_x_max = @max(red_x_max, @as(u32, @intCast(x)));
            if (p[2] > 200 and p[0] < 80 and p[1] < 80) blue_x_min = @min(blue_x_min, @as(u32, @intCast(x)));
        }
    }
    try testing.expect(red_x_max > 5 and red_x_max < 35);
    try testing.expect(blue_x_min > red_x_max + 35);

    try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(12, 52));
    try std_testing.expectEqual([4]u8{ 0x16, 0xa3, 0x4a, 0xff }, img.pixel(40, 51));
    try std_testing.expectEqual([4]u8{ 0xdc, 0xfc, 0xe7, 0xff }, img.pixel(40, 80));

    for (50..90) |y| {
        for (90..108) |x| {
            try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(@intCast(x), @intCast(y)));
        }
    }

    try std_testing.expectEqual([4]u8{ 0xfb, 0xbf, 0x24, 0xff }, img.pixel(91, 111));
    try std_testing.expectEqual([4]u8{ 0xdc, 0x26, 0x26, 0xff }, img.pixel(160, 112));
    try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, img.pixel(160, 125));
}

test "zenith.visual_style: tag weight/style overrides, inline opacity, link inheritance, and element-scoped capture" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const body = try setupDoc(
        frame,
        "body { margin: 0; background: #112233; }",
        \\<p id="overrides"><b style="font-weight: normal">plain</b><i style="font-style: normal">upright</i><span style="font-weight: 700">bold</span><span style="opacity: 0.5">half</span></p>
        \\<div id="links" style="color: #dc2626"><a href="/a">default</a><a href="/b" style="color: inherit">inh</a></div>
        ,
    );

    const p = body.asNode().firstChild().?.as(Element);
    const boxes = try screenshot.collectBoxes(testing.arena_allocator, .{ .root = p.asNode() }, .{ .width = 200, .mode = .layout }, frame);
    try testing.expectEqual(@as(usize, 1), boxes.len);
    try testing.expectEqual(@as(usize, 3), boxes[0].spans_len);
    try testing.expectEqual(@as(u32, 0), boxes[0].spans[0].flags);
    try testing.expectEqual(@as(u32, 1 << 0), boxes[0].spans[1].flags);
    try testing.expectEqual(@as(u32, 1 << 5), boxes[0].spans[2].flags);
    try expectChannelNear(128, @intCast((boxes[0].spans[2].color >> 24) & 0xff), 2);

    const links = body.asNode().lastChild().?.as(Element);
    const link_boxes = try screenshot.collectBoxes(testing.arena_allocator, .{ .root = links.asNode() }, .{ .width = 200, .mode = .layout }, frame);
    try testing.expectEqual(@as(usize, 1), link_boxes.len);
    try testing.expectEqual(@as(usize, 2), link_boxes[0].spans_len);
    try testing.expectEqual(@as(u32, 0x1a0dab), link_boxes[0].spans[0].color);
    try testing.expectEqual(@as(u32, 0xffdc2626), link_boxes[0].spans[1].color);

    var aw: std.Io.Writer.Allocating = .init(testing.arena_allocator);
    _ = try screenshot.png(testing.arena_allocator, .{ .root = links.asNode() }, .{
        .width = 120,
        .height = 40,
        .mode = .layout,
    }, &aw.writer, frame);
    const scoped = try decodeRgbaPng(testing.arena_allocator, aw.written());
    try std_testing.expectEqual([4]u8{ 255, 255, 255, 255 }, scoped.pixel(115, 35));
}

test "zenith.visual_style: opacity stacking context traps children while z-index auto does not" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\body { margin: 0; background: #ffffff; }
        \\.auto-wrap { position: relative; left: 10px; top: 10px; width: 60px; height: 40px; background: #94a3b8; }
        \\.auto-esc { position: absolute; left: 0; top: 0; width: 60px; height: 40px; background: #ef4444; z-index: 10; }
        \\.sib-mid { position: absolute; left: 10px; top: 10px; width: 60px; height: 40px; background: #3b82f6; z-index: 2; }
        \\.op-wrap { position: absolute; left: 90px; top: 10px; width: 60px; height: 40px; opacity: 0.9; }
        \\.op-child { position: absolute; left: 0; top: 0; width: 60px; height: 40px; background: #ef4444; z-index: 100; }
        \\.op-over { position: absolute; left: 90px; top: 10px; width: 60px; height: 40px; background: #10b981; z-index: 1; }
    ,
        \\<div class="auto-wrap"><div class="auto-esc"></div></div>
        \\<div class="sib-mid"></div>
        \\<div class="op-wrap"><div class="op-child"></div></div>
        \\<div class="op-over"></div>
    ,
        160,
        60,
    );

    try std_testing.expectEqual([4]u8{ 0xef, 0x44, 0x44, 0xff }, img.pixel(40, 30));
    try std_testing.expectEqual([4]u8{ 0x10, 0xb9, 0x81, 0xff }, img.pixel(120, 30));
}

test "zenith.visual_style: unstyled link with near-zero opacity child paints hidden rather than opaque black" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        "body { margin: 0; background: #ffffff; font-size: 24px; }",
        \\<a href="/x"><span style="opacity: 0.001">隐形链接</span></a>
    ,
        160,
        60,
    );

    var non_white: u32 = 0;
    for (0..img.height) |y| {
        for (0..img.width) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] < 250 or p[1] < 250 or p[2] < 250) non_white += 1;
        }
    }
    try std_testing.expectEqual(@as(u32, 0), non_white);
}

fn countDarkPixels(img: DecodedPng, x0: u32, y0: u32, x1: u32, y1: u32) u32 {
    var count: u32 = 0;
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            const p = img.pixel(@intCast(x), @intCast(y));
            if (p[0] < 180 and p[1] < 180 and p[2] < 180) count += 1;
        }
    }
    return count;
}

fn expectSolidRect(img: DecodedPng, x0: u32, y0: u32, x1: u32, y1: u32, want: [4]u8) !void {
    for (y0..y1) |y| {
        for (x0..x1) |x| {
            try std_testing.expectEqual(want, img.pixel(@intCast(x), @intCast(y)));
        }
    }
}

test "zenith.visual_style: overflow-x hidden clips nowrap title and continuation text inside column" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #ffffff; }
        \\.row { display: flex; width: 232px; }
        \\.row2 { display: flex; width: 232px; margin-top: 12px; }
        \\.col-left { width: 100px; height: 40px; border-right: 4px solid #2563eb; padding: 6px 8px;
        \\            overflow-x: hidden; white-space: nowrap; font-size: 16px; color: #000000; }
        \\.col-cont { width: 100px; height: 64px; border-right: 4px solid #2563eb; padding: 6px 8px;
        \\            overflow-x: hidden; white-space: nowrap; font-size: 16px; color: #000000; }
        \\.col-right { width: 120px; height: 40px; margin-left: 12px; background: #f8fafc; }
        \\.col-right-tall { width: 120px; height: 64px; margin-left: 12px; background: #f8fafc; }
    ,
        \\<div class="row"><div class="col-left">VeryLongProjectTitleThatMustNotSpillIntoNextColumn</div><div class="col-right"></div></div>
        \\<div class="row2"><div class="col-cont"><div style="height: 18px"></div>TrailingContinuationTextMustAlsoClipCleanly</div><div class="col-right-tall"></div></div>
    ,
        240,
        130,
    );

    const border_blue = [4]u8{ 0x25, 0x63, 0xeb, 0xff };
    const white = [4]u8{ 0xff, 0xff, 0xff, 0xff };
    const col_bg = [4]u8{ 0xf8, 0xfa, 0xfc, 0xff };

    try testing.expect(countDarkPixels(img, 8, 6, 96, 38) > 30);
    try expectSolidRect(img, 96, 0, 100, 40, border_blue);
    try expectSolidRect(img, 100, 0, 112, 40, white);
    try expectSolidRect(img, 112, 0, 232, 40, col_bg);

    try testing.expect(countDarkPixels(img, 8, 74, 96, 114) > 30);
    try expectSolidRect(img, 96, 52, 100, 116, border_blue);
    try expectSolidRect(img, 112, 52, 232, 116, col_bg);
}

test "zenith.visual_style: overflow-x clip clips horizontally without clipping multi-line vertical overflow" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #ffffff; }
        \\.clip-x { position: absolute; left: 10px; top: 10px; width: 60px; height: 24px;
        \\          overflow-x: clip; white-space: nowrap; font-size: 16px; color: #000000; }
    ,
        \\<div class="clip-x">MMMMMMMMMMMM<br>MM<br>MM<br>MM<br>MM<br>MM<br>MM<br>MM</div>
    ,
        240,
        220,
    );

    try testing.expect(countDarkPixels(img, 10, 10, 70, 34) > 30);
    try std_testing.expectEqual(@as(u32, 0), countDarkPixels(img, 70, 10, 235, 200));
    try testing.expect(countDarkPixels(img, 10, 34, 70, 60) > 20);
    try testing.expect(countDarkPixels(img, 10, 140, 70, 185) > 20);
}

test "zenith.visual_style: overflow-y clip clips vertically without clipping horizontal overflow" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const img = try renderDocPng(
        testing.arena_allocator,
        frame,
        \\* { box-sizing: border-box; }
        \\body { margin: 0; background: #ffffff; }
        \\.clip-y { position: absolute; left: 10px; top: 10px; width: 60px; height: 28px;
        \\          overflow-y: clip; white-space: nowrap; font-size: 16px; color: #000000; }
    ,
        \\<div class="clip-y">MMMMMMMMMMMM<br>MMMM<br>MMMM</div>
    ,
        240,
        120,
    );

    try testing.expect(countDarkPixels(img, 10, 10, 70, 38) > 30);
    try testing.expect(countDarkPixels(img, 74, 10, 200, 38) > 30);
    try std_testing.expectEqual(@as(u32, 0), countDarkPixels(img, 0, 40, 240, 115));
}

fn renderDocPngBytes(arena: Allocator, css: []const u8, body_html: []const u8, width: u32, height: u32) ![]const u8 {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    _ = try setupDoc(frame, css, body_html);

    const browser = frame.page.session.browser;
    browser.setViewportOverride(.{ .width = width, .height = height, .scale = 1 });
    defer browser.setViewportOverride(null);

    var aw: std.Io.Writer.Allocating = .init(arena);
    _ = try screenshot.png(arena, .{ .root = frame.document.asNode() }, .{
        .width = width,
        .height = height,
        .mode = .layout,
    }, &aw.writer, frame);
    return aw.written();
}

fn evalRectWidth(frame: *Frame, arena: Allocator, id: []const u8) !f64 {
    const expr = try std.fmt.allocPrintSentinel(
        arena,
        "document.getElementById('{s}').getBoundingClientRect().width",
        .{id},
        0,
    );
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const val = try ls.local.exec(expr, null);
    return try val.toZig(f64);
}

test "zenith.visual_style: default-bold and monospace text in content-sized nowrap boxes match visible under overflow hidden" {
    var arena = std.heap.ArenaAllocator.init(std_testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const cases = [_]struct { name: []const u8, before: []const u8, after: []const u8 }{
        .{ .name = "h1", .before = "<h1 style=\"", .after = "\">Plain heading that fits</h1>" },
        .{ .name = "h2", .before = "<h2 style=\"", .after = "\">Plain heading that fits</h2>" },
        .{ .name = "h3_zh", .before = "<h3 style=\"", .after = "\">今日要闻 Apple 发布会</h3>" },
        .{ .name = "th", .before = "<table><tr><th style=\"", .after = "\">Total amount</th></tr></table>" },
        .{ .name = "a_b", .before = "<a href=\"x\" style=\"", .after = "\">Read <b>more about it</b></a>" },
        .{ .name = "strong", .before = "<strong style=\"", .after = "\">Important notice</strong>" },
        .{ .name = "span_strong", .before = "<span style=\"", .after = "\"><strong>Important notice</strong></span>" },
        .{ .name = "span_code", .before = "<span style=\"", .after = "\">Run <code>make test</code> now</span>" },
        .{ .name = "code_i", .before = "<code style=\"", .after = "\">iiiiiiiiii</code>" },
        .{ .name = "pre_i", .before = "<pre style=\"", .after = "\">iiiiiiiiii</pre>" },
        .{ .name = "kbd_i", .before = "<kbd style=\"", .after = "\">iiiiiiiiii</kbd>" },
        .{ .name = "samp_i", .before = "<samp style=\"", .after = "\">iiiiiiiiii</samp>" },
        .{ .name = "css_mono_m", .before = "<span style=\"font-family:monospace;", .after = "\">MMMMMMMMMM</span>" },
        .{ .name = "code_sans_m", .before = "<code style=\"font-family:sans-serif;", .after = "\">MMMMMMMMMM</code>" },
    };

    const box_modes = [_]struct { name: []const u8, style: []const u8, wrap_flex: bool }{
        .{ .name = "inline-block", .style = "display:inline-block;margin:0;white-space:nowrap;", .wrap_flex = false },
        .{ .name = "flex", .style = "margin:0;white-space:nowrap;", .wrap_flex = true },
        .{ .name = "float", .style = "float:left;margin:0;white-space:nowrap;", .wrap_flex = false },
        .{ .name = "abs", .style = "position:absolute;margin:0;white-space:nowrap;", .wrap_flex = false },
    };

    for (box_modes) |bm| {
        for (cases) |c| {
            _ = arena.reset(.retain_capacity);
            var pngs: [3][]const u8 = undefined;
            const overflows = [_][]const u8{ "overflow:visible", "overflow:hidden", "overflow-x:hidden" };
            for (overflows, 0..) |ov, idx| {
                const inner = try std.fmt.allocPrint(aa, "{s}{s}{s}{s}", .{ c.before, bm.style, ov, c.after });
                const body = if (bm.wrap_flex)
                    try std.fmt.allocPrint(aa, "<div style=\"display:flex\">{s}</div>", .{inner})
                else
                    inner;
                pngs[idx] = try renderDocPngBytes(aa, "body { margin: 8px; background: #ffffff; }", body, 320, 64);
            }
            if (!std.mem.eql(u8, pngs[0], pngs[1]) or !std.mem.eql(u8, pngs[0], pngs[2])) {
                std.debug.print("ink clipped under overflow hidden for {s} / {s}\n", .{ bm.name, c.name });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "zenith.visual_style: default-bold heading and strong layout width match explicit font-weight bold" {
    var arena = std.heap.ArenaAllocator.init(std_testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    const base = "position:absolute;left:0;top:0;margin:0;white-space:nowrap;font-size:18px";
    _ = try setupDoc(
        frame,
        "body { margin: 0; }",
        \\<h2 id="h2" style="
        ++ base ++
            \\">Plain heading that fits</h2>
            \\<h2 id="h2-bold" style="
        ++ base ++
            \\;font-weight:bold">Plain heading that fits</h2>
            \\<h2 id="h2-norm" style="
        ++ base ++
            \\;font-weight:normal">Plain heading that fits</h2>
            \\<span id="span-strong" style="
        ++ base ++
            \\"><strong>Plain heading that fits</strong></span>
            \\<span id="span-plain" style="
        ++ base ++
            \\">Plain heading that fits</span>
            \\<code id="code-i" style="
        ++ base ++
            \\">iiiiiiiiii</code>
            \\<span id="span-mono-i" style="
        ++ base ++
            \\;font-family:monospace">iiiiiiiiii</span>
        ,
    );

    const w_h2 = try evalRectWidth(frame, aa, "h2");
    const w_h2_bold = try evalRectWidth(frame, aa, "h2-bold");
    const w_h2_norm = try evalRectWidth(frame, aa, "h2-norm");
    const w_span_strong = try evalRectWidth(frame, aa, "span-strong");
    const w_span_plain = try evalRectWidth(frame, aa, "span-plain");
    const w_code_i = try evalRectWidth(frame, aa, "code-i");
    const w_span_mono_i = try evalRectWidth(frame, aa, "span-mono-i");

    try testing.expectDelta(w_h2_bold, w_h2, 0.5);
    try testing.expectDelta(w_h2_bold, w_span_strong, 0.5);
    try testing.expect(w_h2 > w_span_plain + 10.0);
    try testing.expectDelta(w_span_plain, w_h2_norm, 0.5);
    try testing.expectDelta(w_span_mono_i, w_code_i, 0.5);

    {
        var ls: js.Local.Scope = undefined;
        frame.js.localScope(&ls);
        defer ls.deinit();
        const ok = try ls.local.exec(
            \\(() => {
            \\  const h2 = document.getElementById('h2');
            \\  const code = document.getElementById('code-i');
            \\  if (getComputedStyle(h2).fontWeight !== '700') return false;
            \\  if (getComputedStyle(code).fontFamily !== 'monospace') return false;
            \\  h2.style.fontWeight = 'normal';
            \\  const after = h2.getBoundingClientRect().width;
            \\  const plain = document.getElementById('span-plain').getBoundingClientRect().width;
            \\  return Math.abs(after - plain) < 0.5;
            \\})()
        , null);
        try testing.expect(ok.toBool());
    }
}

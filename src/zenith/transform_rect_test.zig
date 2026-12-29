const std = @import("std");

const js = @import("../browser/js/js.zig");
const Frame = @import("../browser/Frame.zig");
const layout = @import("../browser/layout.zig");
const testing = @import("../testing.zig");

const Allocator = std.mem.Allocator;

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

test "zenith.transform_rect: layout inset 0 margin auto vertical and horizontal centering" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const browser = page.session.browser;
    browser.setViewportOverride(.{ .width = 1280, .height = 720, .scale = 1 });
    defer browser.setViewportOverride(null);

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const style = document.createElement('style');
        \\  style.textContent = `
        \\    .fixed-modal { position: fixed; inset: 0; width: 400px; height: 240px; margin: auto; }
        \\    .cb { position: relative; left: 50px; top: 40px; width: 600px; height: 400px; }
        \\    .abs-modal { position: absolute; inset: 0; width: 200px; height: 100px; margin: auto; }
        \\  `;
        \\  document.head.appendChild(style);
        \\
        \\  const fixed = document.createElement('div');
        \\  fixed.id = 'fixed-modal';
        \\  fixed.className = 'fixed-modal';
        \\  document.body.appendChild(fixed);
        \\  const fr = fixed.getBoundingClientRect();
        \\  if (!close(fr.x, 440) || !close(fr.y, 240) || !close(fr.width, 400) || !close(fr.height, 240)) {
        \\    return 'BAD_FIXED:' + [fr.x, fr.y, fr.width, fr.height].join(',');
        \\  }
        \\  if (document.elementFromPoint(640, 360) !== fixed) {
        \\    return 'BAD_FIXED_HIT';
        \\  }
        \\
        \\  const cb = document.createElement('div');
        \\  cb.className = 'cb';
        \\  const abs = document.createElement('div');
        \\  abs.id = 'abs-modal';
        \\  abs.className = 'abs-modal';
        \\  cb.appendChild(abs);
        \\
        \\  const asym = document.createElement('div');
        \\  asym.style.cssText = 'position:absolute;top:20px;bottom:40px;left:10px;right:30px;width:200px;height:100px;margin:auto';
        \\  cb.appendChild(asym);
        \\
        \\  const bottomPinned = document.createElement('div');
        \\  bottomPinned.style.cssText = 'position:absolute;top:20px;bottom:40px;left:0;width:100px;height:100px;margin-top:auto;margin-bottom:10px';
        \\  cb.appendChild(bottomPinned);
        \\
        \\  const topPinned = document.createElement('div');
        \\  topPinned.style.cssText = 'position:absolute;top:20px;bottom:40px;left:0;width:100px;height:100px;margin-top:10px;margin-bottom:auto';
        \\  cb.appendChild(topPinned);
        \\
        \\  const over = document.createElement('div');
        \\  over.style.cssText = 'position:absolute;inset:10px;width:700px;height:500px;margin:auto';
        \\  cb.appendChild(over);
        \\
        \\  document.body.appendChild(cb);
        \\  const cbr = cb.getBoundingClientRect();
        \\  const ar = abs.getBoundingClientRect();
        \\  if (!close(ar.x - cbr.x, 200) || !close(ar.y - cbr.y, 150)) {
        \\    return 'BAD_ABS:' + [ar.x - cbr.x, ar.y - cbr.y].join(',');
        \\  }
        \\  const asr = asym.getBoundingClientRect();
        \\  if (!close(asr.x - cbr.x, 190) || !close(asr.y - cbr.y, 140)) {
        \\    return 'BAD_ASYM:' + [asr.x - cbr.x, asr.y - cbr.y].join(',');
        \\  }
        \\  const bpr = bottomPinned.getBoundingClientRect();
        \\  if (!close(bpr.y - cbr.y, 250)) {
        \\    return 'BAD_BOTTOM_PIN:' + (bpr.y - cbr.y);
        \\  }
        \\  const tpr = topPinned.getBoundingClientRect();
        \\  if (!close(tpr.y - cbr.y, 30)) {
        \\    return 'BAD_TOP_PIN:' + (tpr.y - cbr.y);
        \\  }
        \\  const or = over.getBoundingClientRect();
        \\  if (!close(or.x - cbr.x, 10) || !close(or.y - cbr.y, 10)) {
        \\    return 'BAD_OVER:' + [or.x - cbr.x, or.y - cbr.y].join(',');
        \\  }
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);

    const fixed_el = frame.document.getElementById("fixed-modal").?;
    try testing.expectEqual(@as(f64, 440), fixed_el.horizontalPosition(frame));
    try testing.expectEqual(@as(f64, 240), layout.boxTop(fixed_el, frame));
    const fixed_origin = layout.boxOrigin(fixed_el, frame, frame);
    try testing.expectEqual(@as(f64, 440), fixed_origin.x);
    try testing.expectEqual(@as(f64, 240), fixed_origin.y);
}

test "zenith.transform_rect: layout translate(-50%, -50%) and standalone translate centering" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const browser = page.session.browser;
    browser.setViewportOverride(.{ .width = 1280, .height = 720, .scale = 1 });
    defer browser.setViewportOverride(null);

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const style = document.createElement('style');
        \\  style.textContent = `
        \\    .modal-tf { position: fixed; left: 50%; top: 50%; width: 320px; height: 160px; transform: translate(-50%, -50%); }
        \\    .modal-tr { position: absolute; left: 50%; top: 50%; width: 200px; height: 100px; translate: -50% -50%; }
        \\    .modal-wk { position: fixed; left: 50%; top: 50%; width: 240px; height: 120px; -webkit-transform: translate(-50%, -50%); }
        \\    .modal-3d { position: fixed; left: 50%; top: 50%; width: 200px; height: 80px; transform: translate3d(-50%, -50%, 0); }
        \\    .modal-xy { position: fixed; left: 50%; top: 50%; width: 180px; height: 60px; transform: translateX(-50%) translateY(-50%); }
        \\    .modal-both { position: fixed; left: 50%; top: 50%; width: 200px; height: 100px; translate: 20px -10px; transform: translate(-50%, -50%); }
        \\    .cb { position: relative; left: 40px; top: 30px; width: 600px; height: 400px; }
        \\    .bad-tf { position: absolute; left: 10px; top: 20px; width: 100px; height: 50px; transform: translate(-50%, -50%) bogus(1); }
        \\    .bad-tr { position: absolute; left: 10px; top: 20px; width: 100px; height: 50px; translate: 10px 20px 50%; }
        \\  `;
        \\  document.head.appendChild(style);
        \\
        \\  const inlineTf = document.createElement('div');
        \\  inlineTf.id = 'inline-tf';
        \\  inlineTf.style.cssText = 'position:fixed;left:50%;top:50%;width:300px;height:200px;transform:translate(-50%, -50%)';
        \\  document.body.appendChild(inlineTf);
        \\
        \\  const inlineTr = document.createElement('div');
        \\  inlineTr.id = 'inline-tr';
        \\  inlineTr.style.cssText = 'position:fixed;left:50%;top:50%;width:300px;height:200px;translate:-50% -50%';
        \\  document.body.appendChild(inlineTr);
        \\
        \\  const sheetTf = document.createElement('div');
        \\  sheetTf.id = 'sheet-tf';
        \\  sheetTf.className = 'modal-tf';
        \\  document.body.appendChild(sheetTf);
        \\
        \\  const cb = document.createElement('div');
        \\  cb.id = 'cb';
        \\  cb.className = 'cb';
        \\  const sheetTr = document.createElement('div');
        \\  sheetTr.id = 'sheet-tr';
        \\  sheetTr.className = 'modal-tr';
        \\  const childInSheetTr = document.createElement('div');
        \\  childInSheetTr.id = 'child-in-sheet-tr';
        \\  childInSheetTr.style.cssText = 'width:80px;height:40px;translate:25% 50%';
        \\  sheetTr.appendChild(childInSheetTr);
        \\  cb.appendChild(sheetTr);
        \\  document.body.appendChild(cb);
        \\
        \\  const check = (name, el, wantX, wantY) => {
        \\    const r = el.getBoundingClientRect();
        \\    if (!close(r.x, wantX) || !close(r.y, wantY)) {
        \\      return `BAD_RECT_${name}:${r.x},${r.y}!=${wantX},${wantY}`;
        \\    }
        \\    if (!close(el.offsetLeft, wantX) || !close(el.offsetTop, wantY)) {
        \\      return `BAD_OFFSET_${name}:${el.offsetLeft},${el.offsetTop}!=${wantX},${wantY}`;
        \\    }
        \\    return null;
        \\  };
        \\
        \\  let err = check('INLINE_TF', inlineTf, 490, 260) ||
        \\    check('INLINE_TR', inlineTr, 490, 260) ||
        \\    check('SHEET_TF', sheetTf, 480, 280);
        \\  if (err) return err;
        \\
        \\  const cbr = cb.getBoundingClientRect();
        \\  err = check('SHEET_TR', sheetTr, cbr.x + 200, cbr.y + 150) ||
        \\    check('CHILD_TR', childInSheetTr, cbr.x + 220, cbr.y + 170);
        \\  if (err) return err;
        \\
        \\  for (const [cls, wx, wy] of [
        \\    ['modal-wk', 520, 300],
        \\    ['modal-3d', 540, 320],
        \\    ['modal-xy', 550, 330],
        \\    ['modal-both', 560, 300],
        \\  ]) {
        \\    const el = document.createElement('div');
        \\    el.className = cls;
        \\    document.body.appendChild(el);
        \\    err = check(cls, el, wx, wy);
        \\    if (err) return err;
        \\  }
        \\
        \\  const oneTok = document.createElement('div');
        \\  oneTok.style.cssText = 'position:fixed;left:50%;top:100px;width:200px;height:60px;translate:-50%';
        \\  document.body.appendChild(oneTok);
        \\  err = check('ONE_TOK', oneTok, 540, 100);
        \\  if (err) return err;
        \\
        \\  const calcTr = document.createElement('div');
        \\  calcTr.style.cssText = 'position:fixed;left:50%;top:50%;width:200px;height:100px;translate:calc(-50% + 10px) calc(-50% - 20px)';
        \\  document.body.appendChild(calcTr);
        \\  err = check('CALC_TR', calcTr, 550, 290);
        \\  if (err) return err;
        \\
        \\  const combo = document.createElement('div');
        \\  combo.style.cssText = 'position:fixed;inset:0;width:200px;height:100px;margin:auto;transform:translate(15px, -25px)';
        \\  document.body.appendChild(combo);
        \\  err = check('INSET_COMBO', combo, 555, 285);
        \\  if (err) return err;
        \\
        \\  const rot = document.createElement('div');
        \\  rot.style.cssText = 'position:fixed;left:50%;top:50%;width:100px;height:60px;transform:translate(-50%, -50%) rotate(90deg)';
        \\  document.body.appendChild(rot);
        \\  const rr = rot.getBoundingClientRect();
        \\  if (!close(rr.x, 610) || !close(rr.y, 310) || !close(rr.width, 60) || !close(rr.height, 100)) {
        \\    return 'BAD_ROT:' + [rr.x, rr.y, rr.width, rr.height].join(',');
        \\  }
        \\
        \\  const midWrap = document.createElement('div');
        \\  midWrap.style.cssText = 'position:relative;left:100px;top:100px;width:300px;height:200px';
        \\  const mid = document.createElement('div');
        \\  mid.style.cssText = 'width:100px;height:50px;transform:translate(10px, 30px)';
        \\  const singleAxis = document.createElement('div');
        \\  singleAxis.style.cssText = 'position:absolute;left:20px;width:40px;height:20px;translate:0 -50%';
        \\  mid.appendChild(singleAxis);
        \\  midWrap.appendChild(mid);
        \\  document.body.appendChild(midWrap);
        \\  const mwr = midWrap.getBoundingClientRect();
        \\  const sar = singleAxis.getBoundingClientRect();
        \\  if (!close(sar.x, mwr.x + 20 + 10) || !close(sar.y, mwr.y + 30 - 10)) {
        \\    return 'BAD_SINGLE_AXIS:' + [sar.x - mwr.x, sar.y - mwr.y].join(',');
        \\  }
        \\
        \\  const placedEl = document.createElement('div');
        \\  placedEl.style.cssText = 'position:absolute;bottom:20px;left:0;width:80px;height:100px;transform:translateY(-50%)';
        \\  cb.appendChild(placedEl);
        \\  if (getComputedStyle(placedEl).top !== '280px') {
        \\    return 'BAD_PLACED_TOP:' + getComputedStyle(placedEl).top;
        \\  }
        \\
        \\  const plainSpan = document.createElement('span');
        \\  plainSpan.textContent = 'inline';
        \\  document.body.appendChild(plainSpan);
        \\  const sb = plainSpan.getBoundingClientRect();
        \\  plainSpan.style.translate = '50px 50px';
        \\  const sa = plainSpan.getBoundingClientRect();
        \\  if (!close(sb.x, sa.x) || !close(sb.y, sa.y)) {
        \\    return 'BAD_PLAIN_SPAN:' + [sa.x - sb.x, sa.y - sb.y].join(',');
        \\  }
        \\
        \\  const badTf = document.createElement('div');
        \\  badTf.className = 'bad-tf';
        \\  cb.appendChild(badTf);
        \\  err = check('BAD_TF', badTf, cbr.x + 10, cbr.y + 20);
        \\  if (err) return err;
        \\
        \\  const badTr = document.createElement('div');
        \\  badTr.className = 'bad-tr';
        \\  cb.appendChild(badTr);
        \\  err = check('BAD_TR', badTr, cbr.x + 10, cbr.y + 20);
        \\  if (err) return err;
        \\
        \\  const hitTarget = document.createElement('div');
        \\  hitTarget.style.cssText = 'position:fixed;left:50%;top:50%;width:120px;height:80px;translate:-50% -50%;z-index:99';
        \\  document.body.appendChild(hitTarget);
        \\  if (document.elementFromPoint(600, 330) !== hitTarget) {
        \\    return 'BAD_HIT_CENTERED';
        \\  }
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);

    const inline_tf = frame.document.getElementById("inline-tf").?;
    try testing.expectEqual(@as(f64, 490), inline_tf.horizontalPosition(frame));
    try testing.expectEqual(@as(f64, 260), layout.boxTop(inline_tf, frame));
    const inline_tr = frame.document.getElementById("inline-tr").?;
    try testing.expectEqual(@as(f64, 490), inline_tr.horizontalPosition(frame));
    try testing.expectEqual(@as(f64, 260), layout.boxTop(inline_tr, frame));
    const sheet_tf = frame.document.getElementById("sheet-tf").?;
    try testing.expectEqual(@as(f64, 480), sheet_tf.horizontalPosition(frame));
    try testing.expectEqual(@as(f64, 280), layout.boxTop(sheet_tf, frame));
    const sheet_tr = frame.document.getElementById("sheet-tr").?;
    const cb_el = frame.document.getElementById("cb").?;
    const cb_origin = layout.boxOrigin(cb_el, frame, frame);
    try testing.expectEqual(cb_origin.x + 200, sheet_tr.horizontalPosition(frame));
    try testing.expectEqual(cb_origin.y + 150, layout.boxTop(sheet_tr, frame));
    const child_el = frame.document.getElementById("child-in-sheet-tr").?;
    try testing.expectEqual(cb_origin.x + 220, child_el.horizontalPosition(frame));
    try testing.expectEqual(cb_origin.y + 170, layout.boxTop(child_el, frame));
}

test "zenith.transform_rect: layout stylesheet translate dynamic class, inline, and insertRule invalidation" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const browser = page.session.browser;
    browser.setViewportOverride(.{ .width = 1280, .height = 720, .scale = 1 });
    defer browser.setViewportOverride(null);

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  const style = document.createElement('style');
        \\  style.textContent = `
        \\    :root { --ty: -50%; }
        \\    .modal { position: fixed; left: 50%; top: 50%; width: 200px; height: 100px; }
        \\    .centered { translate: -50% var(--ty); }
        \\    .force-none { transform: none !important; }
        \\  `;
        \\  document.head.appendChild(style);
        \\
        \\  const modal = document.createElement('div');
        \\  modal.className = 'modal';
        \\  const inner = document.createElement('div');
        \\  inner.style.cssText = 'width:80px;height:40px';
        \\  modal.appendChild(inner);
        \\  document.body.appendChild(modal);
        \\
        \\  if (!close(inner.offsetLeft, 640) || !close(inner.offsetTop, 360)) return 'BAD_INIT';
        \\  if (document.elementFromPoint(650, 370) !== inner) return 'BAD_INIT_HIT';
        \\
        \\  modal.classList.add('centered');
        \\  const r1 = inner.getBoundingClientRect();
        \\  if (!close(r1.x, 540) || !close(r1.y, 310) || !close(inner.offsetLeft, 540) || !close(inner.offsetTop, 310)) {
        \\    return 'BAD_CLASS_ADD:' + [r1.x, r1.y, inner.offsetLeft, inner.offsetTop].join(',');
        \\  }
        \\  if (document.elementFromPoint(550, 320) !== inner) return 'BAD_CLASS_HIT';
        \\
        \\  document.documentElement.style.setProperty('--ty', '-25%');
        \\  const r2 = modal.getBoundingClientRect();
        \\  if (!close(r2.y, 335) || !close(modal.offsetTop, 335)) {
        \\    return 'BAD_VAR_UPDATE:' + [r2.y, modal.offsetTop].join(',');
        \\  }
        \\
        \\  modal.classList.remove('centered');
        \\  if (!close(inner.offsetLeft, 640) || !close(inner.offsetTop, 360)) return 'BAD_CLASS_RM';
        \\
        \\  modal.style.transform = 'translateY(100px)';
        \\  if (!close(modal.offsetTop, 460) || !close(modal.getBoundingClientRect().y, 460)) return 'BAD_INLINE_TY';
        \\  if (document.elementFromPoint(650, 470) !== inner) return 'BAD_INLINE_TY_HIT';
        \\
        \\  modal.classList.add('force-none');
        \\  if (!close(modal.offsetTop, 360) || !close(modal.getBoundingClientRect().y, 360)) {
        \\    return 'BAD_IMPORTANT_NONE:' + [modal.offsetTop, modal.getBoundingClientRect().y].join(',');
        \\  }
        \\  modal.classList.remove('force-none');
        \\  modal.style.transform = '';
        \\
        \\  modal.className = 'modal late-rule';
        \\  if (!close(inner.offsetTop, 360)) return 'BAD_PRE_INSERT';
        \\  style.sheet.insertRule('.late-rule { transform: translate(-50%, -50%); }', style.sheet.cssRules.length);
        \\  if (!close(inner.offsetLeft, 540) || !close(inner.offsetTop, 310)) {
        \\    return 'BAD_INSERT_RULE:' + [inner.offsetLeft, inner.offsetTop].join(',');
        \\  }
        \\  if (document.elementFromPoint(550, 320) !== inner) return 'BAD_INSERT_RULE_HIT';
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

test "zenith.transform_rect: inline translate and transform var(--*) invalidation without stylesheet translate rules" {
    const page = try testing.pageTest("runner/runner1.html", .{});
    defer page.close();
    const frame = page.frame().?;
    const browser = page.session.browser;
    browser.setViewportOverride(.{ .width = 1280, .height = 720, .scale = 1 });
    defer browser.setViewportOverride(null);

    const result = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const close = (a, b, tol = 1e-3) => Math.abs(a - b) <= tol;
        \\  document.documentElement.style.setProperty('--ty', '-50%');
        \\
        \\  const modal = document.createElement('div');
        \\  modal.style.cssText = 'position:fixed; top:50%; left:50%; translate:-50% var(--ty); width:200px; height:100px';
        \\  const inner = document.createElement('div');
        \\  inner.style.cssText = 'width:100px; height:50px';
        \\  modal.appendChild(inner);
        \\  document.body.appendChild(modal);
        \\
        \\  if (!close(modal.offsetTop, 310) || !close(modal.getBoundingClientRect().top, 310)) {
        \\    return 'BAD_INIT:' + [modal.offsetTop, modal.getBoundingClientRect().top].join(',');
        \\  }
        \\  if (!close(inner.offsetTop, 310) || document.elementFromPoint(560, 330) !== inner) {
        \\    return 'BAD_INIT_INNER:' + inner.offsetTop;
        \\  }
        \\
        \\  document.documentElement.style.setProperty('--ty', '200px');
        \\  const r1 = modal.getBoundingClientRect();
        \\  if (!close(modal.offsetTop, 560) || !close(r1.top, 560) || !close(inner.offsetTop, 560)) {
        \\    return 'BAD_SET_PROP:' + [modal.offsetTop, r1.top, inner.offsetTop].join(',');
        \\  }
        \\  if (document.elementFromPoint(560, 330) === inner) return 'BAD_OLD_HIT';
        \\  if (document.elementFromPoint(560, 580) !== inner) return 'BAD_NEW_HIT';
        \\
        \\  document.documentElement.style.removeProperty('--ty');
        \\  const style = document.createElement('style');
        \\  style.textContent = ':root { --ty: 200px; } .shifted { --ty: 120px; }';
        \\  document.head.appendChild(style);
        \\  modal.style.cssText = 'position:fixed; top:50%; left:50%; transform:translate(-50%, var(--ty)); width:200px; height:100px';
        \\  if (!close(inner.offsetTop, 560) || document.elementFromPoint(560, 580) !== inner) {
        \\    return 'BAD_TF_INIT:' + inner.offsetTop;
        \\  }
        \\
        \\  document.documentElement.classList.add('shifted');
        \\  const r2 = modal.getBoundingClientRect();
        \\  if (!close(modal.offsetTop, 480) || !close(r2.top, 480) || !close(inner.offsetTop, 480)) {
        \\    return 'BAD_CLASS_VAR:' + [modal.offsetTop, r2.top, inner.offsetTop].join(',');
        \\  }
        \\  if (document.elementFromPoint(560, 580) === inner) return 'BAD_CLASS_OLD_HIT';
        \\  if (document.elementFromPoint(560, 500) !== inner) return 'BAD_CLASS_NEW_HIT';
        \\
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(result);
    try testing.expectString("OK", result);
}

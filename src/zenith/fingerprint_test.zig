const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../browser/js/js.zig");
const Frame = @import("../browser/Frame.zig");
const identity = @import("identity.zig");
const fingerprint = @import("fingerprint.zig");
const testing = @import("../testing.zig");

fn expectJs(frame: *Frame, expression: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    try testing.expect(value.toBool());
}

fn evalString(frame: *Frame, alloc: std.mem.Allocator, expression: [:0]const u8) ![]u8 {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    return try alloc.dupe(u8, try value.toStringSlice());
}

fn runMicrotasks(frame: *Frame) void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    ls.local.runMicrotasks();
}

test "zenith.fingerprint: Screen accessors, Window geometry, clientInformation, speechSynthesis" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        testing.test_browser.setViewportOverride(null);
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    fingerprint.setSeed(testing.test_session, 12345);
    testing.test_browser.setViewportOverride(.{ .width = 1366, .height = 768 });

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();

        try expectJs(frame,
            \\(() => {
            \\  const props = ['width','height','availWidth','availHeight','colorDepth','pixelDepth','availLeft','availTop','isExtended'];
            \\  return props.every(p => {
            \\    const d = Object.getOwnPropertyDescriptor(Screen.prototype, p);
            \\    return d && typeof d.get === 'function' && d.value === undefined && !Object.hasOwn(screen, p);
            \\  });
            \\})()
        );
        try expectJs(frame, "screen.width === 1920 && screen.height === 1080 && screen.availWidth === 1920");
        try expectJs(frame, "screen.availHeight > 0 && screen.availHeight < screen.height && screen.availHeight <= screen.height");
        try expectJs(frame, "screen.availLeft === 0 && screen.availTop === 0 && screen.isExtended === false");
        try expectJs(frame, "screen.colorDepth === 24 && screen.pixelDepth === 24");

        try expectJs(frame, "window.innerWidth === 1366 && window.innerHeight === 768");
        try expectJs(frame, "window.outerWidth === window.innerWidth && window.outerHeight >= window.innerHeight + 85 && window.outerHeight <= screen.availHeight");
        try expectJs(frame, "window.screenX > 0 && window.screenY > 0 && window.screenLeft === window.screenX && window.screenTop === window.screenY");
        try expectJs(frame, "window.screenX + window.outerWidth <= screen.availWidth && window.screenY + window.outerHeight <= screen.availHeight");
        try expectJs(frame, "matchMedia('(device-width: 1920px)').matches === true && matchMedia('(device-height: 1080px)').matches === true");
        try expectJs(frame, "window.clientInformation === window.navigator");

        try expectJs(frame, "window.speechSynthesis instanceof SpeechSynthesis && window.speechSynthesis instanceof EventTarget");
        try expectJs(frame, "Array.isArray(window.speechSynthesis.getVoices()) && window.speechSynthesis.speaking === false && window.speechSynthesis.pending === false && window.speechSynthesis.paused === false && window.speechSynthesis.onvoiceschanged === null");
    }

    const mobile = try identity.resolve(.{ .mobile = true });
    try identity.applyToClient(mobile, client);
    fingerprint.setSeed(testing.test_session, 12345);
    testing.test_browser.setViewportOverride(.{ .width = 390, .height = 844 });
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();

        try expectJs(frame, "screen.height === 844 && screen.availHeight === 844");
        try expectJs(frame, "window.outerHeight === window.innerHeight && window.screenX === 0 && window.screenY === 0");
        try expectJs(frame, "navigator.maxTouchPoints === 5 && navigator.pdfViewerEnabled === false");
    }
}

test "zenith.fingerprint: Navigator Chrome surface, hidden GPC, chrome object, memory, permissions, storage" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    fingerprint.setSeed(testing.test_session, 777);

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try expectJs(frame, "!('globalPrivacyControl' in navigator) && Object.getOwnPropertyDescriptor(Navigator.prototype, 'globalPrivacyControl') === undefined");
    try expectJs(frame, "navigator.pdfViewerEnabled === true && navigator.maxTouchPoints === 0");
    try expectJs(frame, "[4, 8, 12, 16].includes(navigator.hardwareConcurrency) && [4, 8].includes(navigator.deviceMemory)");

    try expectJs(frame, "navigator.connection instanceof NetworkInformation && navigator.connection instanceof EventTarget && navigator.connection === navigator.connection");
    try expectJs(frame, "navigator.connection.effectiveType === '4g' && navigator.connection.rtt === 50 && navigator.connection.downlink === 10 && navigator.connection.saveData === false && navigator.connection.onchange === null");

    try expectJs(frame, "performance.memory === performance.memory && Object.prototype.toString.call(performance.memory) === '[object MemoryInfo]'");
    try expectJs(frame, "performance.memory.usedJSHeapSize > 0 && performance.memory.totalJSHeapSize >= performance.memory.usedJSHeapSize && performance.memory.jsHeapSizeLimit >= performance.memory.totalJSHeapSize");

    try expectJs(frame, "typeof window.chrome === 'object' && typeof window.chrome.app === 'object' && window.chrome.app.isInstalled === false");
    try expectJs(frame, "window.chrome.app.getDetails() === null && window.chrome.app.getIsInstalled() === false && window.chrome.app.runningState() === 'cannot_run'");
    try expectJs(frame, "Function.prototype.toString.call(window.chrome.csi).includes('[native code]') && Function.prototype.toString.call(window.chrome.loadTimes).includes('[native code]')");
    try expectJs(frame, "(() => { const c = window.chrome.csi(); const l = window.chrome.loadTimes(); return typeof c.startE === 'number' && c.tran === 15 && typeof l.requestTime === 'number' && typeof l.connectionInfo === 'string'; })()");
    try expectJs(frame, "typeof window.chrome.runtime === 'object' && window.chrome.runtime.PlatformOs.LINUX === 'linux'");

    try expectJs(frame,
        \\(() => {
        \\  window.__res = {};
        \\  navigator.getBattery().then(b => {
        \\    window.__res.battery = (b instanceof BatteryManager) && b.charging === true && b.chargingTime === 0 && b.dischargingTime === Infinity && b.level === 1;
        \\  });
        \\  navigator.mediaDevices.enumerateDevices().then(devs => {
        \\    window.__res.devices = Array.isArray(devs) && devs.length === 3 &&
        \\      devs[0].kind === 'audioinput' && devs[1].kind === 'videoinput' && devs[2].kind === 'audiooutput' &&
        \\      devs.every(d => d.label === '' && d instanceof MediaDeviceInfo);
        \\  });
        \\  navigator.storage.estimate().then(est => {
        \\    window.__res.storage = Object.prototype.toString.call(est) === '[object Object]' &&
        \\      est.usage === 0 && est.quota >= 250 * 1024 * 1024 * 1024 &&
        \\      typeof est.usageDetails === 'object' && est.usageDetails !== null;
        \\  });
        \\  navigator.permissions.query({ name: 'background-sync' }).then(s => { window.__res.permGranted = s.state === 'granted'; });
        \\  navigator.permissions.query({ name: 'notifications' }).then(s => { window.__res.permPrompt = s.state === 'prompt'; });
        \\  navigator.permissions.query({ name: 'push', userVisibleOnly: true }).then(s => { window.__res.permPush = s.state === 'prompt'; });
        \\  navigator.permissions.query({ name: 'not-a-real-permission' }).then(
        \\    () => { window.__res.permBad = false; },
        \\    e => { window.__res.permBad = e instanceof TypeError; }
        \\  );
        \\  return true;
        \\})()
    );
    runMicrotasks(frame);

    try expectJs(frame, "window.__res.battery === true");
    try expectJs(frame, "window.__res.devices === true");
    try expectJs(frame, "window.__res.storage === true");
    try expectJs(frame, "window.__res.permGranted === true && window.__res.permPrompt === true && window.__res.permPush === true && window.__res.permBad === true");
    try expectJs(frame, "navigator.mediaDevices.getSupportedConstraints().echoCancellation === true");
}

test "zenith.fingerprint: WebGL 1/2 native enablement, ANGLE parameters, extensions, and deterministic pixels" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    fingerprint.setSeed(testing.test_session, 101);

    const script: [:0]const u8 =
        \\(() => {
        \\  const c = document.createElement('canvas');
        \\  c.width = 32; c.height = 32;
        \\  const gl = c.getContext('webgl');
        \\  if (!gl) return 'NO_WEBGL';
        \\  const dbg = gl.getExtension('WEBGL_debug_renderer_info');
        \\  if (!dbg) return 'NO_DBG_EXT';
        \\  const v = gl.getParameter(gl.VENDOR);
        \\  const r = gl.getParameter(gl.RENDERER);
        \\  const ver = gl.getParameter(gl.VERSION);
        \\  const glsl = gl.getParameter(gl.SHADING_LANGUAGE_VERSION);
        \\  const uv = gl.getParameter(dbg.UNMASKED_VENDOR_WEBGL);
        \\  const ur = gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL);
        \\  if ([v, r, ver, glsl, uv, ur].some(s => String(s).toLowerCase().includes('lightpanda'))) return 'LEAK';
        \\  if (v !== 'WebKit' || r !== 'WebKit WebGL') return 'BAD_MASKED:' + v + '/' + r;
        \\  if (!ver.includes('Chromium') || !glsl.includes('Chromium')) return 'BAD_VER';
        \\  if (!ur.includes('ANGLE (')) return 'BAD_UNMASKED:' + ur;
        \\  const exts = gl.getSupportedExtensions();
        \\  if (!Array.isArray(exts) || exts.length < 20 || !exts.includes('WEBGL_debug_renderer_info')) return 'BAD_EXTS';
        \\  const hiInt = gl.getShaderPrecisionFormat(gl.FRAGMENT_SHADER, gl.HIGH_INT);
        \\  const hiFlt = gl.getShaderPrecisionFormat(gl.FRAGMENT_SHADER, gl.HIGH_FLOAT);
        \\  if (hiInt.precision !== 0 || hiInt.rangeMin !== 31 || hiInt.rangeMax !== 30) return 'BAD_INT_PREC';
        \\  if (hiFlt.precision !== 23 || hiFlt.rangeMin !== 127) return 'BAD_FLT_PREC';
        \\  gl.clearColor(0.2, 0.4, 0.6, 1.0);
        \\  gl.clear(gl.COLOR_BUFFER_BIT);
        \\  const sh = gl.createShader(gl.FRAGMENT_SHADER);
        \\  gl.shaderSource(sh, 'precision highp float; void main() { gl_FragColor = vec4(1.0); }');
        \\  gl.drawArrays(gl.TRIANGLES, 0, 3);
        \\  const px = new Uint8Array(32 * 32 * 4);
        \\  gl.readPixels(0, 0, 32, 32, gl.RGBA, gl.UNSIGNED_BYTE, px);
        \\  let nonClear = 0;
        \\  for (let i = 0; i < px.length; i += 4) {
        \\    if (px[i] !== 51 || px[i+1] !== 102 || px[i+2] !== 153) nonClear++;
        \\  }
        \\  if (nonClear === 0) return 'ALL_CLEAR';
        \\  const url = c.toDataURL();
        \\  if (!url.startsWith('data:image/png;base64,') || url.length < 150) return 'BAD_URL:' + url.length;
        \\  return url;
        \\})()
    ;

    var url_s1_a: []u8 = undefined;
    var url_s1_b: []u8 = undefined;
    var url_s2: []u8 = undefined;

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        url_s1_a = try evalString(frame, testing.allocator, script);
    }
    defer testing.allocator.free(url_s1_a);
    try testing.expect(std.mem.startsWith(u8, url_s1_a, "data:image/png;base64,"));

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        url_s1_b = try evalString(frame, testing.allocator, script);
    }
    defer testing.allocator.free(url_s1_b);
    try testing.expectString(url_s1_a, url_s1_b);

    fingerprint.setSeed(testing.test_session, 202);
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        url_s2 = try evalString(frame, testing.allocator, script);
    }
    defer testing.allocator.free(url_s2);
    try testing.expect(std.mem.startsWith(u8, url_s2, "data:image/png;base64,"));
    try testing.expect(!std.mem.eql(u8, url_s1_a, url_s2));
}

test "zenith.fingerprint: WebAudio AnalyserNode and CSS MediaQuery stealth alignment" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        testing.test_browser.setViewportOverride(null);
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    fingerprint.setSeed(testing.test_session, 42);
    testing.test_browser.setViewportOverride(.{
        .width = 1280,
        .height = 720,
        .scale = 2.0,
        .screen_width = 1920,
        .screen_height = 1080,
    });

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try expectJs(frame, "matchMedia('(hover: hover)').matches === true && matchMedia('(any-hover: hover)').matches === true");
    try expectJs(frame, "matchMedia('(pointer: fine)').matches === true && matchMedia('(any-pointer: fine)').matches === true");
    try expectJs(frame, "matchMedia('(color: 8)').matches === true && matchMedia('(min-color: 8)').matches === true && matchMedia('(color)').matches === true");
    try expectJs(frame, "matchMedia('(monochrome: 0)').matches === true && matchMedia('(monochrome)').matches === false");
    try expectJs(frame, "matchMedia('(color-gamut: srgb)').matches === true && matchMedia('(display-mode: browser)').matches === true");
    try expectJs(frame, "matchMedia('(dynamic-range: standard)').matches === true && matchMedia('(forced-colors: none)').matches === true && matchMedia('(inverted-colors: none)').matches === true");
    try expectJs(frame, "matchMedia('(scripting: enabled)').matches === true && matchMedia('(update: fast)').matches === true");
    try expectJs(frame, "matchMedia('(overflow-block: scroll)').matches === true && matchMedia('(overflow-inline: none)').matches === true");
    try expectJs(frame, "matchMedia('(prefers-reduced-transparency: no-preference)').matches === true");
    try expectJs(frame, "matchMedia('(resolution: 2dppx)').matches === true && matchMedia('(resolution: 192dpi)').matches === true");
    try expectJs(frame, "matchMedia('(aspect-ratio: 16/9)').matches === true && matchMedia('(device-width: 1920px)').matches === true && matchMedia('(device-height: 1080px)').matches === true");

    try expectJs(frame,
        \\(() => {
        \\  const ctx = new OfflineAudioContext(1, 2048, 44100);
        \\  const osc = ctx.createOscillator();
        \\  osc.type = 'triangle';
        \\  osc.frequency.value = 1000;
        \\  const comp = ctx.createDynamicsCompressor();
        \\  const analyser = ctx.createAnalyser();
        \\  window.__analyserOk = (analyser instanceof AnalyserNode) &&
        \\    analyser.fftSize === 2048 && analyser.frequencyBinCount === 1024 &&
        \\    analyser.minDecibels === -100 && analyser.maxDecibels === -30 &&
        \\    analyser.smoothingTimeConstant === 0.8;
        \\  osc.connect(comp);
        \\  comp.connect(analyser);
        \\  analyser.connect(ctx.destination);
        \\  osc.start(0);
        \\  window.__audioDone = false;
        \\  ctx.startRendering().then(() => {
        \\    const freqF = new Float32Array(analyser.frequencyBinCount);
        \\    const freqB = new Uint8Array(analyser.frequencyBinCount);
        \\    const timeF = new Float32Array(analyser.fftSize);
        \\    const timeB = new Uint8Array(analyser.fftSize);
        \\    analyser.getFloatFrequencyData(freqF);
        \\    analyser.getByteFrequencyData(freqB);
        \\    analyser.getFloatTimeDomainData(timeF);
        \\    analyser.getByteTimeDomainData(timeB);
        \\    const hasFiniteFreq = freqF.some(v => Number.isFinite(v) && v > -100);
        \\    const hasByteFreq = freqB.some(v => v > 0);
        \\    const hasTime = timeF.some(v => Math.abs(v) > 0.01) && timeB.some(v => v !== 128);
        \\    window.__audioDone = hasFiniteFreq && hasByteFreq && hasTime;
        \\  });
        \\  return true;
        \\})()
    );
    var runner = testing.test_session.runner(.{});
    try runner.waitForFrame(frame._frame_id, 2000, .{ .until = .done });
    try expectJs(frame, "window.__analyserOk === true && window.__audioDone === true");
}

test "zenith.fingerprint: Canvas 2D seed wiring, UA-CH hint filtering, push permission, 60Hz rAF, and OS voices/GPU" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const win_id = try identity.resolve(.{
        .user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36",
    });
    try identity.applyToClient(win_id, client);
    fingerprint.setSeed(testing.test_session, 555);
    try testing.expect(lp.zenith.canvas_ffi.canvasSeed(testing.test_session) != 0);

    const canvas_script: [:0]const u8 =
        \\(() => {
        \\  const c = document.createElement('canvas');
        \\  c.width = 160; c.height = 48;
        \\  const ctx = c.getContext('2d');
        \\  const g = ctx.createLinearGradient(0, 0, 160, 0);
        \\  g.addColorStop(0, '#ff6600'); g.addColorStop(1, '#0066cc');
        \\  ctx.fillStyle = g;
        \\  ctx.fillRect(0, 0, 160, 48);
        \\  ctx.fillStyle = 'rgb(12, 34, 56)';
        \\  ctx.fillRect(4, 4, 8, 8);
        \\  ctx.font = '16px sans-serif';
        \\  ctx.fillStyle = '#ffffff';
        \\  ctx.fillText('CreepJS', 20, 30);
        \\  const known = ctx.getImageData(6, 6, 1, 1).data;
        \\  if (known[0] !== 12 || known[1] !== 34 || known[2] !== 56 || known[3] !== 255) return 'KNOWN_MISMATCH';
        \\  return c.toDataURL();
        \\})()
    ;

    var c2d_s1: []u8 = undefined;
    var c2d_s2: []u8 = undefined;
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();

        c2d_s1 = try evalString(frame, testing.allocator, canvas_script);
        errdefer testing.allocator.free(c2d_s1);

        const env_check = try evalString(frame, testing.allocator,
            \\(() => {
            \\  const gl2 = document.createElement('canvas').getContext('webgl2');
            \\  const dbg = gl2.getExtension('WEBGL_debug_renderer_info');
            \\  const ur = gl2.getParameter(dbg.UNMASKED_RENDERER_WEBGL);
            \\  const voices = speechSynthesis.getVoices();
            \\  if (!ur.includes('Direct3D11')) return 'BAD_UR:' + ur;
            \\  if (!gl2.getSupportedExtensions().includes('EXT_color_buffer_float')) return 'BAD_EXT';
            \\  if (voices.length < 2 || !voices[0].name.includes('Microsoft')) return 'BAD_VOICES:' + voices.length;
            \\  return 'OK';
            \\})()
        );
        defer testing.allocator.free(env_check);
        try testing.expectString("OK", env_check);

        try expectJs(frame,
            \\(() => {
            \\  window.__chk = {};
            \\  navigator.userAgentData.getHighEntropyValues([]).then(v => {
            \\    window.__chk.lowOnly = ('brands' in v) && !('architecture' in v) && !('bitness' in v);
            \\  });
            \\  navigator.userAgentData.getHighEntropyValues(['architecture']).then(v => {
            \\    window.__chk.archOnly = v.architecture === 'x86' && !('bitness' in v);
            \\  });
            \\  navigator.permissions.query({ name: 'push' }).then(
            \\    () => { window.__chk.pushReject = 'resolved'; },
            \\    e => { window.__chk.pushReject = e.name; }
            \\  );
            \\  return true;
            \\})()
        );
        runMicrotasks(frame);
        const chk_str = try evalString(frame, testing.allocator, "JSON.stringify(window.__chk)");
        defer testing.allocator.free(chk_str);
        try testing.expectString("{\"lowOnly\":true,\"archOnly\":true,\"pushReject\":\"NotSupportedError\"}", chk_str);
    }
    defer testing.allocator.free(c2d_s1);

    {
        const page = try testing.pageTest("hi.html", .{});
        defer page.close();
        const pframe = page.frame().?;
        try expectJs(pframe,
            \\(() => {
            \\  window.__rafDelta = -1;
            \\  const t0 = performance.now();
            \\  requestAnimationFrame(t1 => {
            \\    window.__rafDelta = t1 - t0;
            \\  });
            \\  return true;
            \\})()
        );
        const queued_ms = testing.test_browser.msToNextTask() orelse return error.MissingRafTask;
        try testing.expect(queued_ms >= 12 and queued_ms <= 16);
        var runner = page.session.runner(.{});
        try runner.waitForScript(page.frame_id, "window.__rafDelta >= 0", 500);
        const raf_delta = try evalString(pframe, testing.allocator, "String(Math.round(window.__rafDelta))");
        defer testing.allocator.free(raf_delta);
        const raf_ms = try std.fmt.parseInt(i64, raf_delta, 10);
        try testing.expect(raf_ms >= 12);
    }

    fingerprint.setSeed(testing.test_session, 666);
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        c2d_s2 = try evalString(frame, testing.allocator, canvas_script);
    }
    defer testing.allocator.free(c2d_s2);
    try testing.expect(std.mem.startsWith(u8, c2d_s1, "data:image/png;base64,"));
    try testing.expect(std.mem.startsWith(u8, c2d_s2, "data:image/png;base64,"));
    try testing.expect(!std.mem.eql(u8, c2d_s1, c2d_s2));
}

test "zenith.fingerprint: WorkerNavigator hides GPC and matches profile hardwareConcurrency/deviceMemory/connection" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    fingerprint.setSeed(testing.test_session, 42);

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();
    try frame.navigate("http://localhost:9582/", .{});
    try testing.waitForFrame();

    const worker = try @import("../browser/webapi/Worker.zig").init("http://localhost:9582/src/browser/tests/testing.js", null, frame);
    var ls: js.Local.Scope = undefined;
    worker._worker_scope.?._proto.js.localScope(&ls);
    defer ls.deinit();

    const fp = fingerprint.active(testing.test_session).?;
    try testing.expect((try ls.local.exec("!('globalPrivacyControl' in navigator)", null)).toBool());
    try testing.expect((try ls.local.exec("navigator.connection instanceof NetworkInformation && navigator.connection.effectiveType === '4g'", null)).toBool());
    try testing.expectEqual(@as(i32, @intCast(fp.hardware_concurrency)), try (try ls.local.exec("navigator.hardwareConcurrency", null)).toI32());
    try testing.expectEqual(@as(i32, @intFromFloat(fp.device_memory)), try (try ls.local.exec("navigator.deviceMemory", null)).toI32());
}

test "zenith.fingerprint: computed CSSStyleDeclaration enumerates Chrome longhand properties" {
    const page = try testing.pageTest("hi.html", .{});
    defer page.close();
    const frame = page.frame().?;

    const check = try evalString(frame, testing.allocator,
        \\(() => {
        \\  const cs = getComputedStyle(document.documentElement);
        \\  if (cs.length < 400) return 'SHORT_LEN:' + cs.length;
        \\  const arr = Array.from(cs);
        \\  const vals = Object.values(cs);
        \\  if (arr.length !== cs.length || vals.length !== cs.length) return 'ITER_MISMATCH:' + arr.length + '/' + vals.length;
        \\  if (cs.item(0) === '' || cs.item(0) !== cs[0]) return 'BAD_ITEM0:' + cs.item(0);
        \\  if (cs.item(cs.length) !== '' || cs[cs.length] !== undefined) return 'BAD_OOB';
        \\  if (!arr.includes('-webkit-border-image')) return 'MISSING_WEBKIT_BORDER_IMAGE';
        \\  if (!arr.includes('-webkit-font-smoothing')) return 'MISSING_WEBKIT_FONT_SMOOTHING';
        \\  if (!arr.includes('display')) return 'MISSING_DISPLAY';
        \\  const div = document.createElement('div');
        \\  if (div.style.length !== 0) return 'INLINE_NOT_EMPTY:' + div.style.length;
        \\  div.style.color = 'red';
        \\  if (div.style.length !== 1 || div.style.item(0) !== 'color') return 'INLINE_BROKEN:' + div.style.length;
        \\  return 'OK';
        \\})()
    );
    defer testing.allocator.free(check);
    try testing.expectString("OK", check);
}

test "zenith.fingerprint: WebGL2 vertex buffer rasterizer, exact const gl_FragColor, and varying seed determinism" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    fingerprint.setSeed(testing.test_session, 101);

    const red_script: [:0]const u8 =
        \\(() => {
        \\  const c = document.createElement('canvas');
        \\  c.width = 41; c.height = 41;
        \\  const gl = c.getContext('webgl2');
        \\  if (!gl) return 'NO_WEBGL2';
        \\  const fragVec = gl.getParameter(gl.MAX_FRAGMENT_UNIFORM_VECTORS);
        \\  const fragComp = gl.getParameter(gl.MAX_FRAGMENT_UNIFORM_COMPONENTS);
        \\  const varVec = gl.getParameter(gl.MAX_VARYING_VECTORS);
        \\  const varComp = gl.getParameter(gl.MAX_VARYING_COMPONENTS);
        \\  if (fragComp !== fragVec * 4) return 'FRAG_COMP_MISMATCH:' + fragComp + '!=' + (fragVec * 4);
        \\  if (varComp !== varVec * 4) return 'VAR_COMP_MISMATCH:' + varComp + '!=' + (varVec * 4);
        \\  const vs = gl.createShader(gl.VERTEX_SHADER);
        \\  gl.shaderSource(vs, 'attribute vec2 attrVertex; void main() { gl_Position = vec4(attrVertex, 0, 1); }');
        \\  gl.compileShader(vs);
        \\  const fs = gl.createShader(gl.FRAGMENT_SHADER);
        \\  gl.shaderSource(fs, 'precision mediump float; void main() { gl_FragColor = vec4(1, 0, 0, 1); }');
        \\  gl.compileShader(fs);
        \\  const prog = gl.createProgram();
        \\  gl.attachShader(prog, vs); gl.attachShader(prog, fs);
        \\  gl.linkProgram(prog); gl.useProgram(prog);
        \\  const buf = gl.createBuffer();
        \\  gl.bindBuffer(gl.ARRAY_BUFFER, buf);
        \\  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, 1, -1, -1, 1, -1]), gl.STATIC_DRAW);
        \\  const loc = gl.getAttribLocation(prog, 'attrVertex');
        \\  gl.enableVertexAttribArray(loc);
        \\  gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
        \\  gl.drawArrays(gl.TRIANGLES, 0, 3);
        \\  const px = new Uint8Array(41 * 41 * 4);
        \\  gl.readPixels(0, 0, 41, 41, gl.RGBA, gl.UNSIGNED_BYTE, px);
        \\  const at = (x, y) => {
        \\    const i = (y * 41 + x) * 4;
        \\    return [px[i], px[i + 1], px[i + 2], px[i + 3]].join(',');
        \\  };
        \\  if (at(1, 0) !== '255,0,0,255') return 'BAD_1_0:' + at(1, 0);
        \\  if (at(20, 20) !== '255,0,0,255') return 'BAD_20_20:' + at(20, 20);
        \\  if (at(0, 40) !== '0,0,0,0') return 'BAD_0_40:' + at(0, 40);
        \\  if (!(px[0] > 0 && px[0] < 255 && px[1] === 0 && px[2] === 0 && px[3] === px[0])) return 'NO_EDGE_AA:' + at(0, 0);
        \\  const dbg = gl.getExtension('WEBGL_debug_renderer_info');
        \\  const t0 = performance.now();
        \\  let calls = 0;
        \\  while (performance.now() - t0 < 5) {
        \\    gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL);
        \\    gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL);
        \\    calls += 2;
        \\  }
        \\  const dt = Math.max(performance.now() - t0, 1);
        \\  const rate = Math.round(calls / dt);
        \\  if (rate > 100) return 'TOO_FAST_GPU_IPC:' + rate;
        \\  gl.shaderSource(fs, 'precision mediump float; varying vec2 v; void main() { gl_FragColor = vec4(v, 0, 1); }');
        \\  gl.uniform2fv(gl.getUniformLocation(prog, 'u'), [0.5, 0.5]);
        \\  gl.clearColor(0, 0, 0, 0);
        \\  gl.clear(gl.COLOR_BUFFER_BIT);
        \\  gl.drawArrays(gl.TRIANGLES, 0, 3);
        \\  gl.readPixels(0, 0, 41, 41, gl.RGBA, gl.UNSIGNED_BYTE, px);
        \\  const mid = (20 * 41 + 20) * 4;
        \\  if (px[mid] === 255 && px[mid + 1] === 0) return 'STALE_CONST_COLOR';
        \\  if (px[mid + 1] < 100 || px[mid + 3] !== 255) return 'BAD_DYNAMIC_MID:' + at(20, 20);
        \\  return 'OK';
        \\})()
    ;

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        const res = try evalString(frame, testing.allocator, red_script);
        defer testing.allocator.free(res);
        try testing.expectString("OK", res);
    }

    const varying_script: [:0]const u8 =
        \\(() => {
        \\  const c = document.createElement('canvas');
        \\  c.width = 300; c.height = 300;
        \\  const gl = c.getContext('webgl2');
        \\  const vs = gl.createShader(gl.VERTEX_SHADER);
        \\  gl.shaderSource(vs, 'attribute vec2 attrVertex; varying vec2 varyinTexCoordinate; uniform vec2 uniformOffset; void main() { varyinTexCoordinate = attrVertex + uniformOffset; gl_Position = vec4(attrVertex, 0, 1); }');
        \\  const fs = gl.createShader(gl.FRAGMENT_SHADER);
        \\  gl.shaderSource(fs, 'precision mediump float; varying vec2 varyinTexCoordinate; void main() { gl_FragColor = vec4(varyinTexCoordinate, 0, 1); }');
        \\  const prog = gl.createProgram();
        \\  gl.attachShader(prog, vs); gl.attachShader(prog, fs);
        \\  gl.linkProgram(prog); gl.useProgram(prog);
        \\  const buf = gl.createBuffer();
        \\  gl.bindBuffer(gl.ARRAY_BUFFER, buf);
        \\  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-0.2, -0.9, 0, 0.4, -0.26, 0, 0, 0.8, 0]), gl.STATIC_DRAW);
        \\  const loc = gl.getAttribLocation(prog, 'attrVertex');
        \\  gl.vertexAttribPointer(loc, 3, gl.FLOAT, false, 0, 0);
        \\  gl.uniform2f(gl.getUniformLocation(prog, 'uniformOffset'), 1, 1);
        \\  gl.drawArrays(gl.TRIANGLE_STRIP, 0, 3);
        \\  const px = new Uint8Array(300 * 300 * 4);
        \\  gl.readPixels(0, 0, 300, 300, gl.RGBA, gl.UNSIGNED_BYTE, px);
        \\  const corner = px[0] + px[1] + px[2] + px[3];
        \\  if (corner !== 0) return 'CORNER_NONZERO:' + corner;
        \\  const mid = (150 * 300 + 150) * 4;
        \\  if (px[mid] === 0 || px[mid + 1] === 0 || px[mid + 2] !== 0 || px[mid + 3] !== 255) {
        \\    return 'BAD_MID:' + [px[mid], px[mid + 1], px[mid + 2], px[mid + 3]].join(',');
        \\  }
        \\  let hash = 2166136261 >>> 0;
        \\  for (let i = 0; i < px.length; i += 16) {
        \\    hash = Math.imul(hash ^ px[i] ^ (px[i + 1] << 8), 16777619) >>> 0;
        \\  }
        \\  return String(hash) + ':' + c.toDataURL();
        \\})()
    ;

    var s1_a: []u8 = undefined;
    var s1_b: []u8 = undefined;
    var s2: []u8 = undefined;

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        s1_a = try evalString(frame, testing.allocator, varying_script);
    }
    defer testing.allocator.free(s1_a);
    try testing.expect(std.mem.find(u8, s1_a, ":data:image/png;base64,") != null);

    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        s1_b = try evalString(frame, testing.allocator, varying_script);
    }
    defer testing.allocator.free(s1_b);
    try testing.expectString(s1_a, s1_b);

    fingerprint.setSeed(testing.test_session, 202);
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();
        s2 = try evalString(frame, testing.allocator, varying_script);
    }
    defer testing.allocator.free(s2);
    try testing.expect(std.mem.find(u8, s2, ":data:image/png;base64,") != null);
    try testing.expect(!std.mem.eql(u8, s1_a, s2));
}

test "zenith.fingerprint: WebAudio BiquadFilterNode offline rendering and frequency response" {
    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    try expectJs(frame,
        \\(() => {
        \\  const ctx = new OfflineAudioContext(1, 2048, 44100);
        \\  const osc = ctx.createOscillator();
        \\  osc.type = 'triangle';
        \\  osc.frequency.value = 1000;
        \\  const biquad = ctx.createBiquadFilter();
        \\  const comp = ctx.createDynamicsCompressor();
        \\  const analyser = ctx.createAnalyser();
        \\  window.__biquadMeta = (biquad instanceof BiquadFilterNode) &&
        \\    (biquad instanceof AudioNode) &&
        \\    biquad.type === 'lowpass' &&
        \\    biquad.frequency.value === 350 &&
        \\    biquad.frequency.minValue === 0 &&
        \\    biquad.frequency.maxValue === 22050 &&
        \\    biquad.detune.value === 0 &&
        \\    biquad.Q.value === 1 &&
        \\    biquad.gain.value === 0;
        \\  const freqs = new Float32Array([10, 350, 10000, -1, 30000]);
        \\  const mag = new Float32Array(freqs.length);
        \\  const phase = new Float32Array(freqs.length);
        \\  biquad.getFrequencyResponse(freqs, mag, phase);
        \\  window.__biquadResp = Number.isFinite(mag[0]) && mag[0] > 0.99 && mag[0] < 1.01 &&
        \\    Number.isFinite(mag[1]) && mag[1] > 0.5 &&
        \\    Number.isFinite(mag[2]) && mag[2] > 0 && mag[2] < 0.01 &&
        \\    Number.isFinite(phase[1]) && phase[1] < 0 &&
        \\    Number.isNaN(mag[3]) && Number.isNaN(phase[3]) &&
        \\    Number.isNaN(mag[4]) && Number.isNaN(phase[4]);
        \\  biquad.frequency.value = 800;
        \\  osc.connect(biquad);
        \\  biquad.connect(comp);
        \\  comp.connect(analyser);
        \\  analyser.connect(ctx.destination);
        \\  osc.start(0);
        \\  window.__biquadRender = false;
        \\  ctx.startRendering().then(buf => {
        \\    const ch = buf.getChannelData(0);
        \\    let nonZero = 0;
        \\    let allFinite = true;
        \\    for (let i = 0; i < ch.length; i++) {
        \\      if (!Number.isFinite(ch[i])) allFinite = false;
        \\      if (Math.abs(ch[i]) > 1e-4) nonZero++;
        \\    }
        \\    const freqF = new Float32Array(analyser.frequencyBinCount);
        \\    analyser.getFloatFrequencyData(freqF);
        \\    const hasFreq = freqF.some(v => Number.isFinite(v) && v > -100);
        \\    window.__biquadRender = allFinite && nonZero > 100 && hasFreq;
        \\  });
        \\  return true;
        \\})()
    );
    var runner = testing.test_session.runner(.{});
    try runner.waitForFrame(frame._frame_id, 2000, .{ .until = .done });
    try expectJs(frame, "window.__biquadMeta === true && window.__biquadResp === true && window.__biquadRender === true");
}

const std = @import("std");
const lp = @import("lightpanda");

const Session = @import("../browser/Session.zig");
const Viewport = @import("../browser/Viewport.zig");
const Frame = @import("../browser/Frame.zig");
const Node = @import("../browser/webapi/Node.zig");
const Element = @import("../browser/webapi/Element.zig");
const Event = @import("../browser/webapi/Event.zig");
const keyboard = @import("../browser/frame/keyboard.zig");
const user_input = @import("../browser/frame/user_input.zig");
const fingerprint = @import("fingerprint.zig");

pub const Point = struct {
    x: f64,
    y: f64,
};

pub const Rect = struct {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
};

pub const Mode = enum {
    auto,
    fast,
    human,

    pub fn parse(raw: []const u8) ?Mode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "auto")) return .auto;
        if (std.ascii.eqlIgnoreCase(trimmed, "fast")) return .fast;
        if (std.ascii.eqlIgnoreCase(trimmed, "human")) return .human;
        return null;
    }

    pub fn asStr(self: Mode) []const u8 {
        return @tagName(self);
    }
};

pub const EffectiveMode = enum {
    fast,
    human,
};

pub const max_trajectory_steps: usize = 32;

pub const Trajectory = struct {
    points: [max_trajectory_steps]Point = undefined,
    len: usize = 0,

    pub fn slice(self: *const Trajectory) []const Point {
        return self.points[0..self.len];
    }
};

var action_seq: std.atomic.Value(u64) = .init(1);

pub fn screenOffset(session: *const Session, vp: Viewport) Point {
    const sx: f64 = @floatFromInt(fingerprint.screenX(session, vp));
    const sy: f64 = @floatFromInt(fingerprint.screenY(session, vp));
    const chrome_top: f64 = @floatFromInt(fingerprint.outerHeight(session, vp) -| vp.height);
    return .{ .x = sx, .y = sy + chrome_top };
}

pub fn isCrawlOrVerify(session: *const Session) bool {
    const lm = session.load_mode orelse return false;
    return lm == .crawl or lm == .verify;
}

pub fn resolveEffectiveMode(mode: Mode, frame_url: []const u8, is_crawl_or_verify: bool) EffectiveMode {
    return switch (mode) {
        .fast => .fast,
        .human => .human,
        .auto => if (is_crawl_or_verify or isLocalOrNonPublicUrl(frame_url)) .fast else .human,
    };
}

pub fn effectiveModeForFrame(frame: *const Frame) EffectiveMode {
    const session = frame._session;
    return resolveEffectiveMode(session.zenith_input_mode, frame.page.frame.url, isCrawlOrVerify(session));
}

pub fn isLocalOrNonPublicUrl(raw_url: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw_url, " \t\r\n");
    if (trimmed.len == 0) return true;

    const rest = if (std.ascii.startsWithIgnoreCase(trimmed, "https://"))
        trimmed["https://".len..]
    else if (std.ascii.startsWithIgnoreCase(trimmed, "http://"))
        trimmed["http://".len..]
    else
        return true;

    const auth_end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
    var authority = rest[0..auth_end];
    if (std.mem.findScalarLast(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }
    if (authority.len == 0) return true;

    var host: []const u8 = authority;
    var bracketed = false;
    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return true;
        host = authority[1..close];
        bracketed = true;
        if (std.mem.findScalar(u8, host, '%')) |pct| {
            host = host[0..pct];
        }
    } else if (std.mem.findScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
    }

    while (host.len > 0 and host[host.len - 1] == '.') {
        host = host[0 .. host.len - 1];
    }
    if (host.len == 0) return true;

    if (!bracketed) {
        if (std.ascii.eqlIgnoreCase(host, "localhost") or
            endsWithIgnoreCase(host, ".localhost") or
            endsWithIgnoreCase(host, ".local"))
        {
            return true;
        }
        if (std.Io.net.IpAddress.parseIp4(host, 0)) |v4| {
            return isPrivateIpv4(v4.ip4.bytes);
        } else |_| {}
    }

    if (bracketed or std.mem.findScalar(u8, host, ':') != null) {
        if (std.Io.net.IpAddress.parseIp6(host, 0)) |v6| {
            return isPrivateIpv6(v6.ip6.bytes);
        } else |_| {
            return true;
        }
    }

    return false;
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

fn isPrivateIpv4(b: [4]u8) bool {
    if (b[0] == 0 or b[0] == 10 or b[0] == 127) return true;
    if (b[0] == 100 and (b[1] & 0xc0) == 64) return true;
    if (b[0] == 169 and b[1] == 254) return true;
    if (b[0] == 172 and b[1] >= 16 and b[1] <= 31) return true;
    if (b[0] == 192 and b[1] == 168) return true;
    return false;
}

fn isPrivateIpv6(b: [16]u8) bool {
    const all_zero_prefix = std.mem.allEqual(u8, b[0..15], 0);
    if (all_zero_prefix and (b[15] == 0 or b[15] == 1)) return true;
    if ((b[0] & 0xfe) == 0xfc) return true;
    if (b[0] == 0xfe and (b[1] & 0xc0) == 0x80) return true;
    if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) {
        return isPrivateIpv4(b[12..16].*);
    }
    return false;
}

const Rng = struct {
    state: u64,

    fn init(seed: u64) Rng {
        return .{ .state = if (seed == 0) 0x9e3779b9_7f4a7c15 else seed };
    }

    fn nextU64(self: *Rng) u64 {
        self.state = fingerprint.splitmix64(self.state);
        return self.state;
    }

    fn unitF64(self: *Rng) f64 {
        const mantissa = self.nextU64() >> 11;
        return @as(f64, @floatFromInt(mantissa)) * (1.0 / 9007199254740992.0);
    }

    fn signedTriangular(self: *Rng) f64 {
        return self.unitF64() + self.unitF64() - 1.0;
    }

    fn rangeU32(self: *Rng, min_val: u32, max_val: u32) u32 {
        if (max_val <= min_val) return min_val;
        const span = max_val - min_val + 1;
        return min_val + @as(u32, @intCast(self.nextU64() % span));
    }
};

pub fn jitterTargetPoint(rect: Rect, seed: u64) Point {
    const cx = rect.x + rect.width * 0.5;
    const cy = rect.y + rect.height * 0.5;
    if (rect.width <= 0.0 or rect.height <= 0.0) {
        return .{ .x = cx, .y = cy };
    }

    var rng = Rng.init(seed);
    const margin_x = @min(2.0, rect.width * 0.25);
    const margin_y = @min(2.0, rect.height * 0.25);
    const min_x = rect.x + margin_x;
    const max_x = rect.x + rect.width - margin_x;
    const min_y = rect.y + margin_y;
    const max_y = rect.y + rect.height - margin_y;

    const px = if (max_x > min_x) blk: {
        const rx = @min((max_x - min_x) * 0.5, @min(rect.width * 0.25, 28.0));
        break :blk std.math.clamp(cx + rng.signedTriangular() * rx, min_x, max_x);
    } else cx;

    const py = if (max_y > min_y) blk: {
        const ry = @min((max_y - min_y) * 0.5, @min(rect.height * 0.25, 18.0));
        break :blk std.math.clamp(cy + rng.signedTriangular() * ry, min_y, max_y);
    } else cy;

    return .{ .x = px, .y = py };
}

fn initialEntryPoint(target: Point, vp_w: f64, vp_h: f64, seed: u64) Point {
    const w = @max(vp_w, 1.0);
    const h = @max(vp_h, 1.0);
    const pad_x = @min(24.0, w * 0.1);
    const pad_y = @min(24.0, h * 0.1);
    const min_x = pad_x;
    const max_x = @max(pad_x, w - pad_x);
    const min_y = pad_y;
    const max_y = @max(pad_y, h - pad_y);

    var rng = Rng.init(seed);
    const angle = rng.unitF64() * (2.0 * std.math.pi);
    const radius = 90.0 + rng.unitF64() * 170.0;
    const ox = @cos(angle) * radius;
    const oy = @sin(angle) * radius;

    var sx = std.math.clamp(target.x + ox, min_x, max_x);
    var sy = std.math.clamp(target.y + oy, min_y, max_y);
    if (std.math.hypot(sx - target.x, sy - target.y) < @min(48.0, @min(w, h) * 0.25)) {
        sx = std.math.clamp(target.x - ox, min_x, max_x);
        sy = std.math.clamp(target.y - oy, min_y, max_y);
    }
    return .{ .x = sx, .y = sy };
}

fn minimumJerk(u: f64) f64 {
    const c = std.math.clamp(u, 0.0, 1.0);
    return c * c * c * (10.0 + c * (-15.0 + 6.0 * c));
}

pub fn buildTrajectory(start: Point, end: Point, seed: u64) Trajectory {
    var traj: Trajectory = .{};
    const dx = end.x - start.x;
    const dy = end.y - start.y;
    const dist = std.math.hypot(dx, dy);

    if (dist < 1.0) {
        traj.points[0] = end;
        traj.len = 1;
        return traj;
    }

    var rng = Rng.init(seed);
    const n_f = std.math.clamp(@round(6.0 + @sqrt(dist) * 0.65), 6.0, 26.0);
    const n: usize = @intFromFloat(n_f);
    const nx = -dy / dist;
    const ny = dx / dist;

    const sign: f64 = if ((rng.nextU64() & 1) == 0) 1.0 else -1.0;
    const arch_mag = if (dist >= 4.0)
        std.math.clamp(dist * (0.10 + rng.unitF64() * 0.14), 6.0, 90.0)
    else
        dist * 0.2;
    const arch = sign * arch_mag;

    const t1 = 0.22 + rng.unitF64() * 0.16;
    const t2 = 0.64 + rng.unitF64() * 0.18;
    const p1 = Point{
        .x = start.x + dx * t1 + nx * arch * (0.75 + rng.unitF64() * 0.35),
        .y = start.y + dy * t1 + ny * arch * (0.75 + rng.unitF64() * 0.35),
    };
    const p2 = Point{
        .x = start.x + dx * t2 + nx * arch * (0.45 + rng.unitF64() * 0.45),
        .y = start.y + dy * t2 + ny * arch * (0.45 + rng.unitF64() * 0.45),
    };

    const tremor = @min(1.0, dist / 60.0) * 0.35;
    for (0..n) |i| {
        if (i + 1 == n) {
            traj.points[i] = end;
        } else {
            const u = @as(f64, @floatFromInt(i + 1)) / @as(f64, @floatFromInt(n));
            const s = minimumJerk(u);
            const omt = 1.0 - s;
            const omt2 = omt * omt;
            const s2 = s * s;
            const bx = omt2 * omt * start.x + 3.0 * omt2 * s * p1.x + 3.0 * omt * s2 * p2.x + s2 * s * end.x;
            const by = omt2 * omt * start.y + 3.0 * omt2 * s * p1.y + 3.0 * omt * s2 * p2.y + s2 * s * end.y;
            traj.points[i] = .{
                .x = bx + rng.signedTriangular() * tremor,
                .y = by + rng.signedTriangular() * tremor,
            };
        }
    }
    traj.len = n;
    return traj;
}

pub const TypingScheduler = struct {
    start_ms: u64,
    budget_ms: u32,
    scale: f64,
    frac_ms: f64 = 0.0,
    rng: Rng,

    pub fn init(total_chars: usize, budget_ms: u32, start_ms: u64, seed: u64) TypingScheduler {
        const expected = @as(f64, @floatFromInt(total_chars)) * 92.0;
        const budget_f: f64 = @floatFromInt(budget_ms);
        const scale = if (expected > budget_f and expected > 0.0) budget_f / expected else 1.0;
        return .{
            .start_ms = start_ms,
            .budget_ms = budget_ms,
            .scale = scale,
            .rng = Rng.init(seed),
        };
    }

    pub fn nextDwellMs(self: *TypingScheduler, now_ms: u64) u32 {
        const natural: f64 = @floatFromInt(self.rng.rangeU32(22, 56));
        return self.allocate(natural, now_ms);
    }

    pub fn nextGapMs(self: *TypingScheduler, now_ms: u64, cp: u21, prev_cp: ?u21) u32 {
        var natural: f64 = @floatFromInt(self.rng.rangeU32(32, 92));
        if (prev_cp) |p| {
            if (p == cp) natural *= 0.78;
            if (p == ' ' or p == '.' or p == ',' or p == '@' or p == '-') natural *= 1.18;
        }
        return self.allocate(natural, now_ms);
    }

    fn allocate(self: *TypingScheduler, natural_ms: f64, now_ms: u64) u32 {
        if (self.budget_ms == 0) return 0;
        const elapsed: u32 = @intCast(@min(now_ms -| self.start_ms, std.math.maxInt(u32)));
        if (elapsed >= self.budget_ms) return 0;
        const remaining = self.budget_ms - elapsed;
        const raw = natural_ms * self.scale + self.frac_ms;
        const whole_f = @floor(raw);
        const whole: u32 = @intFromFloat(@max(0.0, whole_f));
        const clamped = @min(whole, remaining);
        self.frac_ms = raw - @as(f64, @floatFromInt(clamped));
        return clamped;
    }
};

fn resolveMotionBudget(wait_ms: u32) u32 {
    if (wait_ms == 0) return 160;
    return std.math.clamp(wait_ms / 4, 120, 260);
}

fn resolveDwellBudget(wait_ms: u32) u32 {
    if (wait_ms == 0) return 70;
    return std.math.clamp(wait_ms / 8, 45, 90);
}

fn resolveTypingBudget(wait_ms: u32) u32 {
    if (wait_ms == 0) return 900;
    return std.math.clamp((wait_ms * 2) / 3, 500, 1400);
}

fn nextActionSeed(frame: *const Frame, x: f64, y: f64) u64 {
    const seq = action_seq.fetchAdd(1, .monotonic);
    const fp_seed: u64 = if (fingerprint.active(frame._session)) |fp| fp.seed else 0;
    const xb: u64 = @bitCast(x);
    const yb: u64 = @bitCast(y);
    return fingerprint.splitmix64(fp_seed ^ (seq *% 0x9e3779b9_7f4a7c15) ^ xb ^ (yb *% 0xbf58476d_1ce4e5b9));
}

fn aborted(frame: *const Frame) bool {
    return frame._session.isCancelled() or frame._session.browser.env.terminatePending();
}

fn humanSleepMs(frame: *Frame, ms: u32) void {
    if (ms == 0 or aborted(frame)) return;
    const hb = &frame._session.browser.http_client.heartbeat;
    hb.enterWait();
    defer hb.exitWait();
    lp.io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn movePointerTo(target: *Element, frame: *Frame, buttons_down: u16, wait_ms: u32) !Point {
    const owner = target.ownerFrame(frame) orelse frame;
    const mode = effectiveModeForFrame(frame);

    if (mode == .fast) {
        const pt = user_input.gesturePoint(frame, target);
        try user_input.moveSequence(owner, target, .{ .buttons_down = buttons_down, .x = pt.x, .y = pt.y });
        return .{ .x = pt.x, .y = pt.y };
    }

    const rect = target.boundingClientRectValues(owner);
    const seed = nextActionSeed(frame, rect.x, rect.y);
    const local_end = jitterTargetPoint(.{
        .x = rect.x,
        .y = rect.y,
        .width = rect.width,
        .height = rect.height,
    }, seed);
    const top_end_ui = user_input.topViewportPoint(owner, local_end.x, local_end.y);
    const top_end = Point{ .x = top_end_ui.x, .y = top_end_ui.y };

    const pointer = &owner.page.input_pointer;
    const vp = owner.page.getViewport();
    const vp_w: f64 = @floatFromInt(@max(vp.width, 1));
    const vp_h: f64 = @floatFromInt(@max(vp.height, 1));

    const top_start = if (pointer.has_cursor)
        Point{ .x = pointer.last_x, .y = pointer.last_y }
    else blk: {
        const entry = initialEntryPoint(top_end, vp_w, vp_h, seed ^ 0x55aa_55aa_55aa_55aa);
        pointer.setCursor(.{ .x = entry.x, .y = entry.y });
        break :blk entry;
    };

    const traj = buildTrajectory(top_start, top_end, seed ^ 0xaa55_aa55_aa55_aa55);
    const points = traj.slice();
    const budget = resolveMotionBudget(wait_ms);
    const start_ms = lp.datetime.milliTimestamp(.boot);
    var rng = Rng.init(seed ^ 0x1357_9bdf_2468_ace0);
    const root_frame = &owner.page.frame;

    const intermediate = if (points.len > 1) points.len - 1 else 0;
    const per_step_cap: u32 = if (intermediate > 0) @max(1, budget / @as(u32, @intCast(intermediate))) else 0;
    for (points[0..intermediate], 0..) |pt, idx| {
        if (owner.window._closed or !target.asNode().isConnected() or aborted(frame)) break;
        const cx = std.math.clamp(pt.x, 0.0, @max(0.0, vp_w - 1.0));
        const cy = std.math.clamp(pt.y, 0.0, @max(0.0, vp_h - 1.0));
        const hit = try user_input.mouseHitTest(root_frame, cx, cy);
        if (hit.target) |hit_el| {
            try user_input.moveSequence(hit.frame, hit_el, .{
                .buttons_down = buttons_down,
                .x = hit.x,
                .y = hit.y,
            });
        } else if (root_frame.document.getDocumentElement()) |doc_el| {
            try user_input.moveSequence(root_frame, doc_el, .{
                .buttons_down = buttons_down,
                .x = cx,
                .y = cy,
            });
        } else {
            const local_pt = user_input.pointInFrame(root_frame, owner, cx, cy);
            try user_input.moveSequence(owner, target, .{
                .buttons_down = buttons_down,
                .x = local_pt.x,
                .y = local_pt.y,
            });
        }

        const elapsed: u32 = @intCast(@min(lp.datetime.milliTimestamp(.boot) -| start_ms, std.math.maxInt(u32)));
        if (elapsed < budget) {
            const remaining = budget - elapsed;
            const u = @as(f64, @floatFromInt(idx + 1)) / @as(f64, @floatFromInt(intermediate));
            const bell = 1.0 - 0.45 * @sin(u * std.math.pi);
            const natural: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(rng.rangeU32(6, 15))) * bell));
            const delay = @min(@min(natural, per_step_cap), remaining);
            humanSleepMs(frame, delay);
        }
    }

    if (!owner.window._closed and target.asNode().isConnected()) {
        try user_input.moveSequence(owner, target, .{
            .buttons_down = buttons_down,
            .x = local_end.x,
            .y = local_end.y,
        });
    }
    return local_end;
}

pub fn click(el: *Element, frame: *Frame, button: i32, clicks: u32, wait_ms: u32) !void {
    const owner = el.ownerFrame(frame) orelse frame;
    el.scrollIntoViewIfNeeded(true, owner);
    const mode = effectiveModeForFrame(frame);
    const pt = try movePointerTo(el, frame, 0, wait_ms);

    var rng = Rng.init(nextActionSeed(frame, pt.x, pt.y));
    const dwell_max = resolveDwellBudget(wait_ms);
    var ptr: user_input.PointerButtons = .{};
    for (1..clicks + 1) |count| {
        if (count > 1) {
            if (!el.asNode().isConnected() or owner.window._closed or aborted(frame)) break;
            if (mode == .human) {
                humanSleepMs(frame, rng.rangeU32(@min(35, dwell_max), dwell_max));
            }
        }
        const p = if (count == 1) pt else blk: {
            if (mode == .human) {
                const r = el.boundingClientRectValues(owner);
                if (r.width > 0 and r.height > 0 and pt.x >= r.x and pt.x <= r.x + r.width and pt.y >= r.y and pt.y <= r.y + r.height) {
                    break :blk pt;
                }
            }
            const g = user_input.gesturePoint(frame, el);
            break :blk Point{ .x = g.x, .y = g.y };
        };
        try ptr.press(frame, el, .{ .button = button, .click_count = @intCast(count), .x = p.x, .y = p.y });
        if (mode == .human) {
            humanSleepMs(frame, rng.rangeU32(@min(35, dwell_max), dwell_max));
        }
        if (!owner.window._closed) {
            _ = try ptr.release(frame, el, .{ .button = button, .click_count = @intCast(count), .x = p.x, .y = p.y });
        }
    }
}

pub fn hover(el: *Element, frame: *Frame, wait_ms: u32) !void {
    const owner = el.ownerFrame(frame) orelse frame;
    el.scrollIntoViewIfNeeded(true, owner);
    _ = try movePointerTo(el, frame, 0, wait_ms);
}

pub fn setChecked(el: *Element, checked: bool, frame: *Frame, wait_ms: u32) !void {
    const input = el.is(Element.Html.Input) orelse return error.InvalidNodeType;
    if (input._input_type != .checkbox and input._input_type != .radio) {
        return error.InvalidNodeType;
    }
    if (input.getChecked() == checked) return;
    if (input._input_type == .radio and !checked) return error.ActionRefused;

    try click(el, frame, user_input.mouse_button.main, 1, wait_ms);
    if (input.getChecked() != checked) return error.ActionRefused;
}

pub fn drag(src_el: *Element, src_frame: *Frame, dst_el: *Element, dst_frame: *Frame, wait_ms: u32) !void {
    const src_owner = src_el.ownerFrame(src_frame) orelse src_frame;
    const dst_owner = dst_el.ownerFrame(dst_frame) orelse dst_frame;
    src_el.scrollIntoViewIfNeeded(true, src_owner);
    const mode = effectiveModeForFrame(src_frame);

    if (mode == .fast) {
        const src_pt = user_input.gesturePoint(src_frame, src_el);
        try user_input.moveSequence(src_owner, src_el, .{ .x = src_pt.x, .y = src_pt.y });

        var ptr: user_input.PointerButtons = .{};
        try ptr.press(src_frame, src_el, .{ .click_count = 1, .x = src_pt.x, .y = src_pt.y });

        const dst_pt = user_input.gesturePoint(dst_frame, dst_el);
        const mid_x = (src_pt.x + dst_pt.x) * 0.5;
        const mid_y = (src_pt.y + dst_pt.y) * 0.5;
        if (src_el != dst_el or mid_x != dst_pt.x or mid_y != dst_pt.y) {
            try user_input.moveSequence(dst_owner, dst_el, .{ .buttons_down = 1, .x = mid_x, .y = mid_y });
        }
        try user_input.moveSequence(dst_owner, dst_el, .{ .buttons_down = 1, .x = dst_pt.x, .y = dst_pt.y });
        _ = try ptr.release(dst_frame, dst_el, .{ .click_count = 1, .x = dst_pt.x, .y = dst_pt.y });
        return;
    }

    const src_pt = try movePointerTo(src_el, src_frame, 0, wait_ms);
    var rng = Rng.init(nextActionSeed(src_frame, src_pt.x, src_pt.y));
    var ptr: user_input.PointerButtons = .{};
    try ptr.press(src_frame, src_el, .{ .click_count = 1, .x = src_pt.x, .y = src_pt.y });
    humanSleepMs(src_frame, rng.rangeU32(20, 45));

    dst_el.scrollIntoViewIfNeeded(true, dst_owner);
    const dst_pt = try movePointerTo(dst_el, dst_frame, 1, wait_ms);
    humanSleepMs(dst_frame, rng.rangeU32(15, 35));
    if (!dst_owner.window._closed) {
        _ = try ptr.release(dst_frame, dst_el, .{ .click_count = 1, .x = dst_pt.x, .y = dst_pt.y });
    }
}

pub fn fill(el: *Element, text: []const u8, frame: *Frame, wait_ms: u32) !void {
    const mode = effectiveModeForFrame(frame);

    if (el.is(Element.Html.Input)) |inp| {
        if (mode == .fast) return lp.actions.fill(el.asNode(), text, frame);
        return humanFillControl(inp, text, frame, wait_ms, false);
    }
    if (el.is(Element.Html.TextArea)) |ta| {
        if (mode == .fast) return lp.actions.fill(el.asNode(), text, frame);
        return humanFillControl(ta, text, frame, wait_ms, true);
    }

    const host = user_input.outermostEditingHost(el) orelse return error.NotEditable;
    const owner = host.ownerFrame(frame) orelse frame;
    if (mode == .human) {
        try click(el, frame, user_input.mouse_button.main, 1, wait_ms);
    }
    host.focus(owner) catch {};
    try owner.document._selection.selectAllChildren(host.asNode(), owner);
    if (text.len == 0) {
        const deleted = try user_input.deleteAtSelection(owner, host, false, "deleteContentBackward");
        if (!deleted and host.asNode().firstChild() != null) {
            try host.asNode().setTextContent("", owner);
            const ev: *Event = try .initTrusted(comptime .wrap("input"), .{ .bubbles = true, .composed = true }, owner.page);
            owner._event_manager.dispatch(host.asEventTarget(), ev) catch {};
        }
        return;
    }
    if (mode == .fast) {
        if (owner.document._active_element == host) {
            try user_input.insertText(owner, text);
        } else {
            try user_input.insertAtSelection(owner, host, text);
        }
        return;
    }
    _ = try typeCodepointsWithBudget(owner, host, text, resolveTypingBudget(wait_ms), true);
}

fn humanFillControl(ctl: anytype, text: []const u8, frame: *Frame, wait_ms: u32, allow_newline: bool) !void {
    const el = ctl.asElement();
    if (!ctl.acceptsTextEntry()) return error.InvalidNodeType;
    if (!user_input.acceptsEdit(el)) return error.ActionRefused;

    const owner = el.ownerFrame(frame) orelse frame;
    if (!ctl.tracksSelection()) {
        try click(el, frame, user_input.mouse_button.main, 1, wait_ms);
        return lp.actions.fill(el.asNode(), text, frame);
    }

    _ = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    try click(el, frame, user_input.mouse_button.main, 1, wait_ms);
    el.focus(owner) catch {};
    try ctl.select(owner);

    const typed = if (text.len > 0)
        try typeCodepointsWithBudget(owner, el, text, resolveTypingBudget(wait_ms), allow_newline)
    else
        0;

    if (typed == 0) {
        const bs = keyboard.named("Backspace");
        try keyboard.dispatch(owner, el, .down, &bs, &.{});
        _ = try user_input.applyEdit(owner, ctl, .{ .insert = "" });
        if (el.asNode().isConnected() and !owner.window._closed) {
            try keyboard.dispatch(owner, el, .up, &bs, &.{});
        }
    }
    if (el.asNode().isConnected() and !owner.window._closed) {
        try ctl.dispatchChangeIfEdited(owner);
    }
}

pub fn typeText(target_node: ?*Node, text: []const u8, frame: *Frame, wait_ms: u32) !void {
    _ = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;
    const mode = effectiveModeForFrame(frame);

    const type_el: *Element = if (target_node) |n| blk: {
        const el = n.is(Element) orelse return error.InvalidNodeType;
        const owner = el.ownerFrame(frame) orelse frame;
        el.scrollIntoViewIfNeeded(true, owner);
        const focus_target = user_input.outermostEditingHost(el) orelse el;
        const was_active = owner.document._active_element == focus_target;
        if (mode == .human and !was_active) {
            try click(el, frame, user_input.mouse_button.main, 1, wait_ms);
        }
        focus_target.focus(owner) catch {};
        if (!was_active) {
            if (focus_target.is(Element.Html.Input)) |inp| {
                inp.setSelectionRange(std.math.maxInt(u32), std.math.maxInt(u32), null, owner) catch {};
            } else if (focus_target.is(Element.Html.TextArea)) |ta| {
                ta.setSelectionRange(std.math.maxInt(u32), std.math.maxInt(u32), null, owner) catch {};
            }
        }
        break :blk focus_target;
    } else (user_input.focusedElement(frame) orelse return error.ActionRefused);

    const owner = type_el.ownerFrame(frame) orelse frame;
    const budget: ?u32 = if (mode == .human) resolveTypingBudget(wait_ms) else null;
    _ = try typeCodepointsWithBudget(owner, type_el, text, budget, true);
}

fn typeCodepointsWithBudget(
    owner: *Frame,
    type_el: *Element,
    text: []const u8,
    budget_ms: ?u32,
    allow_newline: bool,
) !usize {
    const view = std.unicode.Utf8View.init(text) catch return error.InvalidUtf8;

    var total: usize = 0;
    var sched: ?TypingScheduler = null;
    if (budget_ms) |budget| {
        var count_it = view.iterator();
        while (count_it.nextCodepoint()) |cp| {
            if (cp == '\r' and count_it.i < count_it.bytes.len and count_it.bytes[count_it.i] == '\n') continue;
            if (!allow_newline and (cp == '\n' or cp == '\r')) continue;
            total += 1;
        }
        if (total == 0) return 0;
        const start_ms = lp.datetime.milliTimestamp(.boot);
        const seed = nextActionSeed(owner, @floatFromInt(total), @floatFromInt(budget));
        sched = TypingScheduler.init(total, budget, start_ms, seed);
    }

    var typed: usize = 0;
    var prev_cp: ?u21 = null;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (!type_el.asNode().isConnected() or owner.window._closed or aborted(owner)) break;
        if (cp == '\r' and it.i < it.bytes.len and it.bytes[it.i] == '\n') continue;
        if (!allow_newline and (cp == '\n' or cp == '\r')) continue;

        const info = if (cp == '\n' or cp == '\r')
            keyboard.named("Enter")
        else
            keyboard.webdriverKey(cp, false);

        try keyboard.dispatch(owner, type_el, .down, &info, &.{});
        typed += 1;

        if (sched) |*s| {
            humanSleepMs(owner, s.nextDwellMs(lp.datetime.milliTimestamp(.boot)));
        }

        if (type_el.asNode().isConnected() and !owner.window._closed) {
            try keyboard.dispatch(owner, type_el, .up, &info, &.{});
        }
        if (sched) |*s| {
            if (typed < total) {
                humanSleepMs(owner, s.nextGapMs(lp.datetime.milliTimestamp(.boot), cp, prev_cp));
            }
        }
        prev_cp = cp;
    }
    return typed;
}

const testing = @import("../testing.zig");
const identity = @import("identity.zig");

fn execJs(frame: *Frame, code: [:0]const u8) !bool {
    var ls: lp.js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const val = try ls.local.exec(code, null);
    return val.toBool();
}

test "zenith.human_input: mode parsing and auto URL classification" {
    try testing.expectEqual(@as(?Mode, .auto), Mode.parse("auto"));
    try testing.expectEqual(@as(?Mode, .fast), Mode.parse(" FAST "));
    try testing.expectEqual(@as(?Mode, .human), Mode.parse("Human"));
    try testing.expectEqual(@as(?Mode, null), Mode.parse("turbo"));
    try testing.expectString("auto", Mode.auto.asStr());
    try testing.expectString("fast", Mode.fast.asStr());
    try testing.expectString("human", Mode.human.asStr());

    try testing.expectEqual(EffectiveMode.fast, resolveEffectiveMode(.fast, "https://example.com/login", false));
    try testing.expectEqual(EffectiveMode.human, resolveEffectiveMode(.human, "http://127.0.0.1:8080/login", true));
    try testing.expectEqual(EffectiveMode.human, resolveEffectiveMode(.human, "about:blank", true));

    try testing.expectEqual(EffectiveMode.fast, resolveEffectiveMode(.auto, "https://example.com/login", true));

    for ([_][]const u8{
        "",
        "about:blank",
        "data:text/html,<h1>hi</h1>",
        "file:///tmp/index.html",
        "http://localhost:3000/app",
        "https://sub.localhost/login",
        "http://localhost./test",
        "http://127.0.0.1:18090/xss",
        "http://127.42.0.9/a",
        "http://[::1]:8080/test",
        "http://[fe80::1%25eth0]/a",
        "http://[fc00::1]/a",
        "http://[fd12:3456::1]/a",
        "http://[::ffff:127.0.0.1]/a",
        "http://[::ffff:192.168.1.5]/a",
        "http://10.0.0.1/admin",
        "http://172.16.0.1/admin",
        "http://172.31.255.254/admin",
        "http://192.168.1.100/login",
        "http://169.254.169.254/latest/meta-data/",
        "http://100.64.0.1/internal",
        "http://user:pass@127.0.0.1:8080/form",
    }) |url| {
        try testing.expectEqual(EffectiveMode.fast, resolveEffectiveMode(.auto, url, false));
    }

    for ([_][]const u8{
        "https://example.com/login",
        "http://shop.example.org:8080/checkout",
        "https://1.1.1.1/",
        "https://172.15.255.255/login",
        "https://172.32.0.1/login",
        "https://192.167.1.1/login",
        "https://[2606:4700:4700::1111]/",
        "https://[::ffff:1.1.1.1]/",
    }) |url| {
        try testing.expectEqual(EffectiveMode.human, resolveEffectiveMode(.auto, url, false));
    }
}

test "zenith.human_input: Bezier minimum-jerk trajectory curvature, monotonicity, and bounded target jitter" {
    const rects = [_]Rect{
        .{ .x = 10, .y = 20, .width = 120, .height = 40 },
        .{ .x = 5, .y = 5, .width = 2, .height = 2 },
        .{ .x = 0, .y = 0, .width = 800, .height = 500 },
        .{ .x = 50, .y = 60, .width = 0.5, .height = 0.5 },
    };
    for (rects) |r| {
        for (1..16) |s| {
            const p = jitterTargetPoint(r, @as(u64, s) * 97);
            try testing.expect(p.x >= r.x and p.x <= r.x + r.width);
            try testing.expect(p.y >= r.y and p.y <= r.y + r.height);
        }
    }
    const j1 = jitterTargetPoint(rects[0], 11);
    const j2 = jitterTargetPoint(rects[0], 29);
    try testing.expect(j1.x != j2.x or j1.y != j2.y);

    const z = jitterTargetPoint(.{ .x = 12, .y = 34, .width = 0, .height = 0 }, 7);
    try testing.expectEqual(@as(f64, 12), z.x);
    try testing.expectEqual(@as(f64, 34), z.y);

    const start = Point{ .x = 50, .y = 60 };
    const end = Point{ .x = 450, .y = 310 };
    const traj = buildTrajectory(start, end, 4242);
    const pts = traj.slice();
    try testing.expect(pts.len >= 8 and pts.len <= max_trajectory_steps);
    try testing.expectEqual(end.x, pts[pts.len - 1].x);
    try testing.expectEqual(end.y, pts[pts.len - 1].y);

    const dx = end.x - start.x;
    const dy = end.y - start.y;
    const dist = std.math.hypot(dx, dy);
    var prev_proj: f64 = -1.0;
    var max_perp: f64 = 0.0;
    for (pts) |p| {
        const vx = p.x - start.x;
        const vy = p.y - start.y;
        const proj = (vx * dx + vy * dy) / dist;
        const perp = @abs((vx * dy - vy * dx) / dist);
        try testing.expect(proj >= prev_proj - 1.0);
        prev_proj = proj;
        if (perp > max_perp) max_perp = perp;
    }
    try testing.expect(max_perp >= 5.0);
    const first_step = std.math.hypot(pts[0].x - start.x, pts[0].y - start.y);
    const mid = pts.len / 2;
    const mid_step = std.math.hypot(pts[mid].x - pts[mid - 1].x, pts[mid].y - pts[mid - 1].y);
    try testing.expect(mid_step > first_step);
}

test "zenith.human_input: full-path MouseEvent and PointerEvent geometry, movement, and pressure" {
    const session = testing.test_session;
    const prev_id = session.browser.http_client.zenith_identity;
    const prev_fp = session.zenith_fingerprint;
    const prev_mode = session.zenith_input_mode;
    defer {
        session.browser.http_client.zenith_identity = prev_id;
        session.zenith_fingerprint = prev_fp;
        session.zenith_input_mode = prev_mode;
        testing.test_browser.setViewportOverride(null);
        session.closeAllPages();
    }
    session.browser.http_client.zenith_identity = identity.deriveProfile(identity.default_desktop_ua, false);
    fingerprint.setSeed(session, 42);
    session.zenith_input_mode = .fast;
    testing.test_browser.setViewportOverride(.{ .width = 1366, .height = 768 });

    const frame = try testing.createFrame();
    try frame.document.injectBlank(frame);
    _ = try execJs(frame,
        \\document.body.style.margin = '0';
        \\document.body.innerHTML =
        \\  '<button id="b1" style="position:absolute;left:40px;top:60px;width:100px;height:40px">B1</button>' +
        \\  '<button id="b2" style="position:absolute;left:220px;top:150px;width:100px;height:40px">B2</button>';
        \\window.__ev = [];
        \\for (const id of ['b1', 'b2']) {
        \\  const el = document.getElementById(id);
        \\  for (const t of ['pointerover', 'mouseover', 'pointermove', 'mousemove', 'pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
        \\    el.addEventListener(t, e => window.__ev.push({
        \\      id, type: t, trusted: e.isTrusted,
        \\      cx: e.clientX, cy: e.clientY,
        \\      sx: e.screenX, sy: e.screenY,
        \\      mx: e.movementX, my: e.movementY,
        \\      buttons: e.buttons,
        \\      pressure: 'pressure' in e ? e.pressure : null,
        \\    }));
        \\  }
        \\}
        \\true
    );

    const b1 = frame.document.getElementById("b1").?;
    const b2 = frame.document.getElementById("b2").?;
    try click(b1, frame, user_input.mouse_button.main, 1, 0);
    try click(b2, frame, user_input.mouse_button.main, 1, 0);

    try testing.expect(try execJs(frame,
        \\(() => {
        \\  const descX = Object.getOwnPropertyDescriptor(MouseEvent.prototype, 'movementX');
        \\  const descY = Object.getOwnPropertyDescriptor(MouseEvent.prototype, 'movementY');
        \\  if (!descX || typeof descX.get !== 'function' || !descY || typeof descY.get !== 'function') return false;
        \\  const mInit = new MouseEvent('mousemove', { movementX: 12.7, movementY: -4.2 });
        \\  const pInit = new PointerEvent('pointermove', { movementX: 12.7, movementY: -4.2 });
        \\  if (mInit.movementX !== 12 || mInit.movementY !== -5) return false;
        \\  if (pInit.movementX !== 12.7 || pInit.movementY !== -4.2) return false;
        \\  const chromeTop = window.outerHeight - window.innerHeight;
        \\  const ev = window.__ev;
        \\  if (ev.length < 18) return false;
        \\  if (!ev.every(e => e.trusted === true)) return false;
        \\  if (!ev.every(e => e.sx === e.cx + window.screenX && e.sy === e.cy + window.screenY + chromeTop)) return false;
        \\  const pOver1 = ev.find(e => e.id === 'b1' && e.type === 'pointerover');
        \\  const pDown1 = ev.find(e => e.id === 'b1' && e.type === 'pointerdown');
        \\  const pUp1 = ev.find(e => e.id === 'b1' && e.type === 'pointerup');
        \\  const pMove2 = ev.find(e => e.id === 'b2' && e.type === 'pointermove');
        \\  const mMove2 = ev.find(e => e.id === 'b2' && e.type === 'mousemove');
        \\  if (!pOver1 || pOver1.pressure !== 0 || pOver1.mx !== 0 || pOver1.my !== 0) return false;
        \\  if (!pDown1 || pDown1.pressure !== 0.5 || pDown1.mx !== 0 || pDown1.my !== 0) return false;
        \\  if (!pUp1 || pUp1.pressure !== 0 || pUp1.mx !== 0 || pUp1.my !== 0) return false;
        \\  if (!pMove2 || pMove2.mx !== 180 || pMove2.my !== 90) return false;
        \\  if (!mMove2 || mMove2.mx !== 180 || mMove2.my !== 90) return false;
        \\  return true;
        \\})()
    ));

    const handle2 = try session.createPage();
    const frame2 = handle2.frame().?;
    try testing.expect(!frame2.page.input_pointer.has_cursor);
    try testing.expect(frame.page.input_pointer.has_cursor);
}

test "zenith.human_input: human click trajectory, per-tab cursor continuity, and drag pressure" {
    const session = testing.test_session;
    const prev_id = session.browser.http_client.zenith_identity;
    const prev_fp = session.zenith_fingerprint;
    const prev_mode = session.zenith_input_mode;
    defer {
        session.browser.http_client.zenith_identity = prev_id;
        session.zenith_fingerprint = prev_fp;
        session.zenith_input_mode = prev_mode;
        testing.test_browser.setViewportOverride(null);
        session.closeAllPages();
    }
    session.browser.http_client.zenith_identity = identity.deriveProfile(identity.default_desktop_ua, false);
    fingerprint.setSeed(session, 77);
    session.zenith_input_mode = .human;
    testing.test_browser.setViewportOverride(.{ .width = 1366, .height = 768 });

    const frame = try testing.createFrame();
    try frame.document.injectBlank(frame);
    _ = try execJs(frame,
        \\document.body.style.margin = '0';
        \\document.body.style.height = '768px';
        \\document.body.innerHTML =
        \\  '<button id="b1" style="position:absolute;left:80px;top:90px;width:100px;height:40px">B1</button>' +
        \\  '<button id="b2" style="position:absolute;left:420px;top:280px;width:100px;height:40px">B2</button>';
        \\window.__moves = [];
        \\window.__clicks = [];
        \\document.addEventListener('pointermove', e => window.__moves.push({
        \\  x: e.clientX, y: e.clientY, mx: e.movementX, my: e.movementY,
        \\  sx: e.screenX, sy: e.screenY, buttons: e.buttons, pressure: e.pressure, trusted: e.isTrusted
        \\}));
        \\for (const id of ['b1', 'b2']) {
        \\  const el = document.getElementById(id);
        \\  el.addEventListener('pointerdown', e => window.__clicks.push({ id, t: 'down', x: e.clientX, y: e.clientY, p: e.pressure }));
        \\  el.addEventListener('pointerup', e => window.__clicks.push({ id, t: 'up', x: e.clientX, y: e.clientY, p: e.pressure }));
        \\}
        \\true
    );

    const b1 = frame.document.getElementById("b1").?;
    const b2 = frame.document.getElementById("b2").?;
    try click(b1, frame, user_input.mouse_button.main, 1, 0);
    const cursor_after_b1 = Point{ .x = frame.page.input_pointer.last_x, .y = frame.page.input_pointer.last_y };
    const moves_after_b1 = try execJs(frame, "window.__moves.length >= 6");
    try testing.expect(moves_after_b1);

    try click(b2, frame, user_input.mouse_button.main, 1, 0);
    try testing.expect(frame.page.input_pointer.has_cursor);
    try testing.expect(frame.page.input_pointer.last_x > cursor_after_b1.x + 200.0);
    try testing.expect(frame.page.input_pointer.last_y > cursor_after_b1.y + 100.0);

    try drag(b1, frame, b2, frame, 0);

    try testing.expect(try execJs(frame,
        \\(() => {
        \\  const moves = window.__moves;
        \\  const clicks = window.__clicks;
        \\  if (moves.length < 20) return false;
        \\  if (!moves.every(m => m.trusted && m.sx > m.x && m.sy > m.y)) return false;
        \\  const nonZeroMove = moves.filter(m => m.mx !== 0 || m.my !== 0);
        \\  if (nonZeroMove.length < 15) return false;
        \\  const pressedMoves = moves.filter(m => m.buttons === 1);
        \\  if (pressedMoves.length < 6 || !pressedMoves.every(m => m.pressure === 0.5)) return false;
        \\  const unpressedMoves = moves.filter(m => m.buttons === 0);
        \\  if (unpressedMoves.length < 10 || !unpressedMoves.every(m => m.pressure === 0)) return false;
        \\  const r1 = document.getElementById('b1').getBoundingClientRect();
        \\  const r2 = document.getElementById('b2').getBoundingClientRect();
        \\  const c1 = clicks.find(c => c.id === 'b1' && c.t === 'down');
        \\  const c2 = clicks.find(c => c.id === 'b2' && c.t === 'down');
        \\  if (!c1 || c1.p !== 0.5 || c1.x < r1.left || c1.x > r1.right || c1.y < r1.top || c1.y > r1.bottom) return false;
        \\  if (!c2 || c2.p !== 0.5 || c2.x < r2.left || c2.x > r2.right || c2.y < r2.top || c2.y > r2.bottom) return false;
        \\  return true;
        \\})()
    ));
}

test "zenith.human_input: human typing cadence, fill replacement, and tight budget compression" {
    const session = testing.test_session;
    const prev_mode = session.zenith_input_mode;
    defer {
        session.zenith_input_mode = prev_mode;
        session.closeAllPages();
    }
    session.zenith_input_mode = .human;

    const frame = try testing.createFrame();
    try frame.document.injectBlank(frame);
    _ = try execJs(frame,
        \\document.body.innerHTML = '<input id="u" value="stale"><div id="ed" contenteditable="true">old</div><input id="cb" type="checkbox"><input id="long">';
        \\window.__kd = 0; window.__in = 0; window.__ku = 0; window.__chg = 0;
        \\const u = document.getElementById('u');
        \\u.addEventListener('keydown', () => window.__kd++);
        \\u.addEventListener('input', () => window.__in++);
        \\u.addEventListener('keyup', () => window.__ku++);
        \\u.addEventListener('change', () => window.__chg++);
        \\const l = document.getElementById('long');
        \\window.__lkd = 0; window.__lin = 0; window.__lku = 0;
        \\l.addEventListener('keydown', () => window.__lkd++);
        \\l.addEventListener('input', () => window.__lin++);
        \\l.addEventListener('keyup', () => window.__lku++);
        \\true
    );

    const u = frame.document.getElementById("u").?;
    try fill(u, "alice", frame, 0);
    try testing.expect(try execJs(frame,
        \\document.getElementById('u').value === 'alice' &&
        \\window.__kd === 5 && window.__in === 5 && window.__ku === 5 && window.__chg === 1
    ));

    try fill(u, "", frame, 0);
    try testing.expect(try execJs(frame, "document.getElementById('u').value === ''"));

    const ed = frame.document.getElementById("ed").?;
    try fill(ed, "Rich", frame, 0);
    try testing.expect(try execJs(frame, "document.getElementById('ed').textContent === 'Rich'"));

    const cb = frame.document.getElementById("cb").?;
    try setChecked(cb, true, frame, 0);
    try testing.expect(try execJs(frame, "document.getElementById('cb').checked === true"));

    const l = frame.document.getElementById("long").?;
    l.focus(frame) catch {};
    const payload = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefgh";
    const t0 = lp.datetime.milliTimestamp(.boot);
    const typed = try typeCodepointsWithBudget(frame, l, payload, 120, false);
    const elapsed = lp.datetime.milliTimestamp(.boot) -| t0;
    try testing.expectEqual(payload.len, typed);
    try testing.expect(elapsed < 450);
    try testing.expect(try execJs(frame,
        \\document.getElementById('long').value.length === 80 &&
        \\window.__lkd === 80 && window.__lin === 80 && window.__lku === 80
    ));
}

const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const WorkerRuntime = context_pool.WorkerRuntime;
const parseParams = context_pool.parseParams;
const csp_mod = @import("csp.zig");
const sink_observer_mod = @import("sink_observer.zig");
const domxss_runner = @import("domxss_runner.zig");
const rpc_navigate = @import("rpc_navigate.zig");

const Allocator = std.mem.Allocator;

// ── Method 8: Zenith.runDOMXSSProbe (Full M2 Phase A + Phase B) ──────────────

fn cloneSinkHitsToArena(arena: Allocator, hits: []const sink_observer_mod.SinkHit) ![]sink_observer_mod.SinkHit {
    const out = try arena.alloc(sink_observer_mod.SinkHit, hits.len);
    for (hits, 0..) |h, i| {
        out[i] = .{
            .sink = try arena.dupe(u8, h.sink),
            .snippet = try arena.dupe(u8, h.snippet),
            .stack = try arena.dupe(u8, h.stack),
            .frame_id = try arena.dupe(u8, h.frame_id),
        };
    }
    return out;
}

fn navigateProbeAndSettle(
    rt: *WorkerRuntime,
    arena: Allocator,
    target_url: []const u8,
    timeout_ms: u32,
    preset_window_name: ?[]const u8,
    preset_referer: ?[]const u8,
) !*lp.Frame {
    const nav_out = try rpc_navigate.navigateToUrl(rt, arena, target_url, "balanced", timeout_ms, false, preset_window_name, preset_referer);
    var runner = rt.session.runner(.{});
    _ = runner.waitForFrameResult(rt.page_handle.frame_id, @min(timeout_ms, 500), .{ .until = .done }) catch |err| switch (err) {
        error.ExecutionTerminated => return error.ExecutionTerminated,
        else => {},
    };
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    return rt.page_handle.frame() orelse nav_out.frame;
}

fn runSingleDomXssInjection(
    rt: *WorkerRuntime,
    arena: Allocator,
    base_url: []const u8,
    vec: domxss_runner.ProbeVector,
    param: []const u8,
    value: []const u8,
    postmessage_templates: []const []const u8,
    timeout_ms: u32,
) !*lp.Frame {
    const wd = rt.enterWatchdogScope(@max(timeout_ms, 3000) +| 3000);
    defer wd.exit();

    // Start each Phase A/B injection from a clean blank page so `#fragment`
    // probes perform a full document load (rather than a same-document scroll)
    // and residual redirects/timers from prior loads cannot pollute this probe.
    rt.clearLastSnapshot();
    rt.clearFrameMap();
    rt.session.closeAllPages();
    rt.page_handle = rt.session.createPage() catch |err| {
        rt.poisoned = true;
        return err;
    };
    rt.snapshot_generation += 1;

    if (rt.sink_observer) |obs| {
        obs.resetProbeWindow();
    }

    switch (vec) {
        .query, .raw_search, .fragment, .fragment_kv, .pathname => {
            const target_url = try domxss_runner.buildInjectedURL(arena, base_url, vec, param, value);
            return navigateProbeAndSettle(rt, arena, target_url, timeout_ms, null, null);
        },
        .window_name => {
            return navigateProbeAndSettle(rt, arena, base_url, timeout_ms, value, null);
        },
        .referer => {
            const ref_url = try domxss_runner.buildRefererURL(arena, base_url, value);
            return navigateProbeAndSettle(rt, arena, base_url, timeout_ms, null, ref_url);
        },
        .postmessage => {
            const nav_out = try rpc_navigate.navigateToUrl(rt, arena, base_url, "balanced", timeout_ms, false, null, null);
            const frame = rt.page_handle.frame() orelse nav_out.frame;
            const dispatch_js = try domxss_runner.buildPostMessageDispatchJS(arena, value, postmessage_templates);
            _ = try rpc_navigate.evalInFrame(arena, frame, dispatch_js, @min(timeout_ms, 1500));
            var runner = rt.session.runner(.{});
            _ = runner.waitForFrameResult(rt.page_handle.frame_id, @min(timeout_ms, 600), .{ .until = .done }) catch |err| switch (err) {
                error.ExecutionTerminated => return error.ExecutionTerminated,
                else => {},
            };
            if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
            return rt.page_handle.frame() orelse frame;
        },
    }
}

fn evalReturnsPositiveCount(ok: bool, value_json: []const u8) bool {
    if (!ok) return false;
    const trimmed = std.mem.trim(u8, value_json, " \t\r\n");
    const n = std.fmt.parseInt(i64, trimmed, 10) catch return false;
    return n > 0;
}

fn settleProbeBrief(rt: *WorkerRuntime, settle_ms: u32) !*lp.Frame {
    var runner = rt.session.runner(.{});
    _ = runner.waitForFrameResult(rt.page_handle.frame_id, settle_ms, .{ .until = .done }) catch |err| switch (err) {
        error.ExecutionTerminated => return error.ExecutionTerminated,
        else => {},
    };
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    rt.session.processDestroyQueues();
    return rt.page_handle.frame() orelse return error.FrameClosed;
}

fn runSafeClicksAndSettle(rt: *WorkerRuntime, arena: Allocator, frame: *lp.Frame, timeout_ms: u32) !struct { clicked: bool, frame: *lp.Frame } {
    const wd = rt.enterWatchdogScope(@max(timeout_ms, 3000) +| 3000);
    defer wd.exit();

    const outcome = try rpc_navigate.evalInFrame(arena, frame, domxss_runner.SAFE_INTERACT_PROBE_JS, 500);
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    if (!evalReturnsPositiveCount(outcome.ok, outcome.value_json)) {
        return .{ .clicked = false, .frame = rt.page_handle.frame() orelse frame };
    }
    const next_frame = settleProbeBrief(rt, 300) catch |err| switch (err) {
        error.ExecutionTerminated => return error.ExecutionTerminated,
        else => frame,
    };
    return .{ .clicked = true, .frame = next_frame };
}

fn activateTokenEventsAndSettle(rt: *WorkerRuntime, arena: Allocator, frame: *lp.Frame, token: []const u8, timeout_ms: u32) !struct { fired: bool, frame: *lp.Frame } {
    if (token.len == 0) return .{ .fired = false, .frame = frame };
    const wd = rt.enterWatchdogScope(@max(timeout_ms, 3000) +| 3000);
    defer wd.exit();

    const act_js = try domxss_runner.buildTokenEventActivationJS(arena, token);
    const outcome = try rpc_navigate.evalInFrame(arena, frame, act_js, 500);
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
    if (!evalReturnsPositiveCount(outcome.ok, outcome.value_json)) {
        return .{ .fired = false, .frame = rt.page_handle.frame() orelse frame };
    }
    const next_frame = settleProbeBrief(rt, 300) catch |err| switch (err) {
        error.ExecutionTerminated => return error.ExecutionTerminated,
        else => frame,
    };
    return .{ .fired = true, .frame = next_frame };
}

fn appendUniqueCspViolations(
    arena: Allocator,
    frame: *lp.Frame,
    out: *std.ArrayList(domxss_runner.CspViolation),
) void {
    var fresh: std.ArrayList(domxss_runner.CspViolation) = .empty;
    rpc_navigate.collectCspViolationsRecursive(arena, frame, &fresh);
    for (fresh.items) |cand| {
        var dup = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.directive, cand.directive) and
                std.mem.eql(u8, existing.blocked_uri, cand.blocked_uri) and
                std.mem.eql(u8, existing.sample, cand.sample))
            {
                dup = true;
                break;
            }
        }
        if (!dup and out.items.len < csp_mod.MAX_VIOLATIONS) {
            out.append(arena, cand) catch {};
        }
    }
}

pub fn handleRunDomXssProbe(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(domxss_runner.ProbeParams, arena, params_json);
    if (params.url.len == 0) return error.InvalidParams;

    const vec = if (params.postmessage_mode)
        domxss_runner.ProbeVector.postmessage
    else
        domxss_runner.ProbeVector.parse(params.vector) orelse .query;

    const timeout_ms = if (params.per_case_timeout_ms > 0) params.per_case_timeout_ms else 3500;

    rt.net_guard.resetCapture();
    if (rt.sink_observer) |obs| obs.resetForNavigation();

    var all_violations: std.ArrayList(domxss_runner.CspViolation) = .empty;
    var phase_a_hits: []sink_observer_mod.SinkHit = &.{};
    var needed_click = false;

    // Phase A: Canary taint probe (when canary is non-empty).
    if (params.canary.len > 0) {
        var frame = try runSingleDomXssInjection(
            rt,
            arena,
            params.url,
            vec,
            params.param,
            params.canary,
            params.postmessage_templates,
            timeout_ms,
        );
        rpc_navigate.mergeFrameCspHeaders(rt, frame);
        appendUniqueCspViolations(arena, frame, &all_violations);

        if (rt.sink_observer) |obs| {
            const matched = try domxss_runner.filterCanarySinkHits(arena, obs.sinkHits(), params.canary);
            phase_a_hits = try cloneSinkHitsToArena(arena, matched);

            // Delayed-sink discovery: if no sink hit immediately and non-postMessage,
            // click up to 3 safe benign controls and re-evaluate canary sink hits.
            if (phase_a_hits.len == 0 and vec != .postmessage) {
                const click_res = try runSafeClicksAndSettle(rt, arena, frame, timeout_ms);
                frame = click_res.frame;
                if (click_res.clicked) {
                    rpc_navigate.mergeFrameCspHeaders(rt, frame);
                    appendUniqueCspViolations(arena, frame, &all_violations);
                    const post_click_matched = try domxss_runner.filterCanarySinkHits(arena, obs.sinkHits(), params.canary);
                    if (post_click_matched.len > 0) {
                        phase_a_hits = try cloneSinkHitsToArena(arena, post_click_matched);
                        needed_click = true;
                    }
                }
            }
        }
    }

    var probe_confirmed = false;
    var matched_token: []const u8 = "";
    var matched_payload: []const u8 = "";
    var matched_sink: []const u8 = "";
    var matched_snippet: []const u8 = "";
    var matched_stack: []const u8 = "";
    var final_hits: []const sink_observer_mod.SinkHit = phase_a_hits;

    // Phase B: Execute payload verification when Phase A hit a dangerous sink,
    // or when caller directly supplied payloads (without canary) or CSP already tripped.
    const should_run_phase_b = params.payloads.len > 0 and
        (params.canary.len == 0 or phase_a_hits.len > 0 or all_violations.items.len > 0);

    if (should_run_phase_b) {
        for (params.payloads) |pcase| {
            var frame = try runSingleDomXssInjection(
                rt,
                arena,
                params.url,
                vec,
                params.param,
                pcase.payload,
                params.postmessage_templates,
                timeout_ms,
            );
            rpc_navigate.mergeFrameCspHeaders(rt, frame);
            appendUniqueCspViolations(arena, frame, &all_violations);

            if (rt.sink_observer) |obs| {
                var matched_tok_opt = domxss_runner.defaultProbeTokenMatch(obs.probeHits(), pcase.token);

                // If Phase A required safe-click interaction to reach the sink, replay it here.
                if (matched_tok_opt == null and needed_click and vec != .postmessage) {
                    const click_res = try runSafeClicksAndSettle(rt, arena, frame, timeout_ms);
                    frame = click_res.frame;
                    if (click_res.clicked) {
                        rpc_navigate.mergeFrameCspHeaders(rt, frame);
                        appendUniqueCspViolations(arena, frame, &all_violations);
                        matched_tok_opt = domxss_runner.defaultProbeTokenMatch(obs.probeHits(), pcase.token);
                    }
                }

                // Activate inline `on*` event attributes and `javascript:` links carrying pcase.token
                // (still gated by Lightpanda's native CSP `script-src-attr` / `javascript:` checks).
                if (matched_tok_opt == null and pcase.token.len > 0) {
                    const act_res = try activateTokenEventsAndSettle(rt, arena, frame, pcase.token, timeout_ms);
                    frame = act_res.frame;
                    if (act_res.fired) {
                        rpc_navigate.mergeFrameCspHeaders(rt, frame);
                        appendUniqueCspViolations(arena, frame, &all_violations);
                        matched_tok_opt = domxss_runner.defaultProbeTokenMatch(obs.probeHits(), pcase.token);
                    }
                }

                const live_hits = obs.sinkHits();
                if (live_hits.len > 0) {
                    final_hits = try cloneSinkHitsToArena(arena, live_hits);
                }

                if (matched_tok_opt) |tok| {
                    probe_confirmed = true;
                    matched_token = try arena.dupe(u8, tok);
                    matched_payload = pcase.payload;
                    matched_sink = pcase.sink;

                    // Pick the best matching sink hit for snippet & stack attribution.
                    var chosen: ?sink_observer_mod.SinkHit = null;
                    for (final_hits) |h| {
                        if (pcase.sink.len > 0 and std.ascii.eqlIgnoreCase(h.sink, pcase.sink)) {
                            chosen = h;
                            break;
                        }
                        if (domxss_runner.isDangerousSink(h.sink)) {
                            chosen = h;
                        }
                    }
                    if (chosen == null and phase_a_hits.len > 0) {
                        chosen = phase_a_hits[0];
                    }
                    if (chosen) |c| {
                        if (matched_sink.len == 0) matched_sink = c.sink;
                        matched_snippet = c.snippet;
                        matched_stack = c.stack;
                    }
                    break;
                }
            }
        }
    } else if (params.canary.len == 0 and params.payloads.len == 0) {
        // Bare URL probe (collect CSP headers & baseline sinks).
        const nav_out = try rpc_navigate.navigateToUrl(rt, arena, params.url, "balanced", timeout_ms, false, null, null);
        rpc_navigate.mergeFrameCspHeaders(rt, nav_out.frame);
        appendUniqueCspViolations(arena, nav_out.frame, &all_violations);
        if (rt.sink_observer) |obs| {
            final_hits = try cloneSinkHitsToArena(arena, obs.sinkHits());
        }
    }

    const csp_raw = if (rt.net_guard.csp_headers.items.len > 0)
        try std.mem.join(arena, ", ", rt.net_guard.csp_headers.items)
    else
        "";

    const result = domxss_runner.ProbeResult{
        .sink_hits = final_hits,
        .probe_confirmed = probe_confirmed,
        .matched_token = matched_token,
        .matched_payload = matched_payload,
        .matched_sink = matched_sink,
        .snippet = matched_snippet,
        .stack = matched_stack,
        .csp_violations = all_violations.items,
        .csp_raw = csp_raw,
    };

    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try result.writeJson(&jws);
    return try aw.toOwnedSlice();
}

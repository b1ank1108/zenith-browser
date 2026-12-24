const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const WorkerRuntime = context_pool.WorkerRuntime;
const parseParams = context_pool.parseParams;
const runner_hooks = @import("runner_hooks.zig");
const human_input = @import("human_input.zig");
const snapshot_locator = @import("snapshot_locator.zig");
const rpc_navigate = @import("rpc_navigate.zig");
const rpc_snapshot = @import("rpc_snapshot.zig");

const Node = @import("../browser/webapi/Node.zig");
const Element = @import("../browser/webapi/Element.zig");
const TreeWalker = @import("../browser/webapi/TreeWalker.zig");
const Selector = @import("../browser/webapi/selector/Selector.zig");
const SelectorPath = @import("../browser/SelectorPath.zig");
const SafeString = @import("../server/cdp/SafeString.zig");
const xpath_ast = @import("../browser/xpath/ast.zig");
const xpath_parser = @import("../browser/xpath/Parser.zig");
const xpath_eval = @import("../browser/xpath/Evaluator.zig");

const Allocator = std.mem.Allocator;

const MAX_DOM_WALK_DEPTH: u32 = rpc_snapshot.MAX_DOM_WALK_DEPTH;
const MAX_IFRAME_DEPTH: u32 = 8;

// ── Method 6: Zenith.discoverEvents ──────────────────────────────────────────

const DiscoverEventsParams = struct {
    context_id: []const u8 = "",
    max_events: u32 = 40,
};

pub fn handleDiscoverEvents(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const timings = rpc_navigate.RpcTimings.start(rt);
    const params = try parseParams(DiscoverEventsParams, arena, params_json);
    const frame = rt.activeFrame() orelse return error.FrameClosed;
    const max_events: usize = @max(params.max_events, 1);

    const elements = try lp.interactive.collectInteractiveElements(frame.window._document.asNode(), arena, frame);
    const sp = SelectorPath.init(arena, frame);

    const serialize_start_us = lp.datetime.microTimestamp(.boot);
    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };

    try jws.beginObject();
    try jws.objectField("events");
    try jws.beginArray();

    const count = @min(elements.len, max_events);
    for (elements[0..count], 0..) |elem, idx| {
        const el = elem.node.is(Element) orelse continue;
        const selector = (sp.build(el) catch null) orelse elem.tag_name;
        const xpath = try buildXPath(arena, el);

        const ev_id = if (elem.id) |id_val|
            if (id_val.len > 0) id_val else try std.fmt.allocPrint(arena, "evt-{d}", .{idx + 1})
        else
            try std.fmt.allocPrint(arena, "evt-{d}", .{idx + 1});

        const tag = elem.tag_name;
        const event_name: []const u8 = if (elem.listener_types.len > 0)
            elem.listener_types[0]
        else if (std.mem.eql(u8, tag, "form"))
            "submit"
        else if (std.mem.eql(u8, tag, "input") or std.mem.eql(u8, tag, "textarea") or std.mem.eql(u8, tag, "select"))
            "input"
        else
            "click";

        const action_name: []const u8 = if (std.mem.eql(u8, tag, "input") or std.mem.eql(u8, tag, "textarea"))
            "fill"
        else if (std.mem.eql(u8, tag, "select"))
            "select"
        else if (std.mem.eql(u8, tag, "form"))
            "submit"
        else
            "click";

        const bucket: []const u8 = if (elem.href != null)
            "navigation"
        else if (std.mem.eql(u8, tag, "input") or std.mem.eql(u8, tag, "textarea") or std.mem.eql(u8, tag, "select") or std.mem.eql(u8, tag, "form"))
            "form"
        else
            "interactive";

        try jws.beginObject();
        try jws.objectField("id");
        try jws.write(SafeString.wrap(ev_id));
        try jws.objectField("selector");
        try jws.write(SafeString.wrap(selector));
        try jws.objectField("xpath");
        try jws.write(SafeString.wrap(xpath));
        try jws.objectField("tag");
        try jws.write(SafeString.wrap(tag));
        try jws.objectField("text");
        try jws.write(SafeString.wrap(elem.name orelse ""));
        try jws.objectField("href");
        try jws.write(SafeString.wrap(elem.href orelse ""));
        try jws.objectField("event");
        try jws.write(SafeString.wrap(event_name));
        try jws.objectField("action");
        try jws.write(SafeString.wrap(action_name));
        try jws.objectField("source");
        try jws.write(@tagName(elem.interactivity_type));
        try jws.objectField("bucket");
        try jws.write(bucket);

        try jws.objectField("attrs");
        try jws.beginObject();
        try writeOptAttr(&jws, "id", elem.id);
        try writeOptAttr(&jws, "class", elem.class);
        try writeOptAttr(&jws, "name", elem.element_name);
        try writeOptAttr(&jws, "type", elem.input_type);
        try writeOptAttr(&jws, "role", elem.role);
        try writeOptAttr(&jws, "placeholder", elem.placeholder);
        try jws.endObject();

        try jws.objectField("bounds");
        try jws.write(.{ .x = 0, .y = 0, .w = 0, .h = 0 });
        try jws.endObject();
    }

    try jws.endArray();
    try timings.write(&jws, serialize_start_us);
    try jws.endObject();
    return try aw.toOwnedSlice();
}

fn writeOptAttr(jws: *std.json.Stringify, key: []const u8, val: ?[]const u8) !void {
    if (val) |v| {
        try jws.objectField(key);
        try jws.write(SafeString.wrap(v));
    }
}

const DispatchActionParams = struct {
    context_id: []const u8 = "",
    action: []const u8,
    target: []const u8 = "",
    value: []const u8 = "",
    dest_target: []const u8 = "",
    wait_ms: u32 = 1500,
    auto_wait_ms: u32 = 0,
    checked: ?bool = null,
    x: ?i32 = null,
    y: ?i32 = null,
    delta_x: ?i32 = null,
    delta_y: ?i32 = null,
};

pub const FoundTarget = struct {
    node: *Node,
    frame: *lp.Frame,
};

pub const ResolvedTarget = union(enum) {
    found: FoundTarget,
    failed: struct {
        kind: snapshot_locator.ErrorKind,
        code: []const u8,
        message: []const u8,
    },
};

pub fn tryFallbackLocId(arena: Allocator, root_frame: *lp.Frame, raw_target: []const u8) !?FoundTarget {
    const spec = snapshot_locator.parseTargetSpec(arena, raw_target) catch return null;
    defer spec.deinit(arena);
    const unwrapped = spec.unwrapNth();
    if (unwrapped.base != .loc_id) return null;
    return try queryIdAcrossFrames(arena, root_frame, unwrapped.base.loc_id, unwrapped.index);
}

fn isElementDisabled(el: *Element) bool {
    return el.getAttributeSafe(comptime .wrap("disabled")) != null or
        std.ascii.eqlIgnoreCase(el.getAttributeSafe(.wrap("aria-disabled")) orelse "", "true");
}

fn checkLiveLocIdHit(hit: FoundTarget, allow_disabled: bool) ResolvedTarget {
    if (!allow_disabled) {
        if (hit.node.is(Element)) |el| if (isElementDisabled(el)) return .{ .failed = .{
            .kind = .permanent,
            .code = "element_not_interactable",
            .message = "matched element is disabled and not interactable",
        } };
    }
    return .{ .found = hit };
}

pub fn resolveTargetCrossFrame(rt: *WorkerRuntime, arena: Allocator, root_frame: *lp.Frame, raw_target: []const u8, allow_disabled: bool) !ResolvedTarget {
    if (rt.last_snapshot) |*snap| {
        const outcome = try snap.resolveTarget(arena, raw_target, .{
            .current_generation = rt.snapshot_generation,
            .allow_disabled = allow_disabled,
        });
        defer outcome.deinit(arena);

        switch (outcome) {
            .matched => |ref_entry| {
                const target_frame = rt.findLiveFrameByIdStr(ref_entry.frame_id) orelse {
                    return .{ .failed = .{ .kind = .transient, .code = "frame_not_ready", .message = "target iframe is no longer mounted" } };
                };
                const entry = rt.node_registry.lookup_by_id.get(@intCast(ref_entry.backend_node_id)) orelse {
                    if (try tryFallbackLocId(arena, root_frame, raw_target)) |hit| return checkLiveLocIdHit(hit, allow_disabled);
                    return .{ .failed = .{ .kind = .permanent, .code = "element_detached", .message = "target node is no longer in registry; re-snapshot" } };
                };
                if (!entry.dom.isConnected()) {
                    if (try tryFallbackLocId(arena, root_frame, raw_target)) |hit| return checkLiveLocIdHit(hit, allow_disabled);
                    return .{ .failed = .{ .kind = .permanent, .code = "element_detached", .message = "target element is detached from DOM; re-snapshot" } };
                }
                return .{ .found = .{ .node = entry.dom, .frame = target_frame } };
            },
            .needs_dom_query => |spec| return try queryTargetSpecAcrossFrames(arena, root_frame, spec),
            .failed => |fail| {
                if (fail.code == .element_not_found_yet or fail.code == .element_not_interactable) {
                    if (try tryFallbackLocId(arena, root_frame, raw_target)) |hit| return checkLiveLocIdHit(hit, allow_disabled);
                }
                return .{ .failed = .{ .kind = fail.kind, .code = fail.code.asStr(), .message = fail.message } };
            },
        }
    }

    const spec = snapshot_locator.parseTargetSpec(arena, raw_target) catch |err| {
        return .{ .failed = .{ .kind = .permanent, .code = "invalid_selector", .message = snapshot_locator.targetParseErrorMessage(err) } };
    };
    defer spec.deinit(arena);

    const unwrapped = spec.unwrapNth();
    switch (unwrapped.base) {
        .ref => return .{ .failed = .{ .kind = .permanent, .code = "ref_not_found", .message = "no snapshot captured yet; call snapshot() before using @N refs" } },
        .loc_id => |id_val| {
            if (try queryIdAcrossFrames(arena, root_frame, id_val, unwrapped.index)) |hit| return checkLiveLocIdHit(hit, allow_disabled);
            return .{ .failed = .{ .kind = .transient, .code = "element_not_found_yet", .message = "element with id not found yet" } };
        },
        .loc_role, .loc_href, .loc_text, .loc_label, .loc_placeholder => {
            _ = try rpc_snapshot.captureSnapshotAndCache(rt, arena, .{ .include_iframes = true });
            return resolveTargetCrossFrame(rt, arena, root_frame, raw_target, allow_disabled);
        },
        .loc_css, .raw_css, .xpath => return try queryTargetSpecAcrossFrames(arena, root_frame, spec),
        .nth => unreachable,
    }
}

const LiveQuery = union(enum) {
    id: struct { value: []const u8, fast_first: bool },
    css: []const u8,
    xpath: struct { doc: *const xpath_ast.Expr, shadow: *const xpath_ast.Expr },
};

fn collectQueryAcrossFrames(
    arena: Allocator,
    frame: *lp.Frame,
    query: LiveQuery,
    wanted: usize,
    matches: *std.ArrayList(FoundTarget),
    iframe_depth: u32,
) !void {
    if (matches.items.len > wanted) return;
    try collectQueryInTree(arena, frame.window._document.asNode(), frame, query, false, wanted, matches, 0);
    if (matches.items.len > wanted or iframe_depth >= MAX_IFRAME_DEPTH) return;
    for (frame.child_frames.items) |child| {
        try collectQueryAcrossFrames(arena, child, query, wanted, matches, iframe_depth + 1);
        if (matches.items.len > wanted) return;
    }
}

fn collectQueryInTree(
    arena: Allocator,
    root: *Node,
    frame: *lp.Frame,
    query: LiveQuery,
    in_shadow: bool,
    wanted: usize,
    matches: *std.ArrayList(FoundTarget),
    depth: u32,
) !void {
    if (depth > MAX_DOM_WALK_DEPTH or matches.items.len > wanted) return;
    switch (query) {
        .id => |q| {
            if (q.fast_first) {
                if (lp.Frame.getElementByIdFromNode(root, q.value)) |el| {
                    try matches.append(arena, .{ .node = el.asNode(), .frame = frame });
                    return;
                }
            } else {
                var tw = TreeWalker.FullExcludeSelf.init(root, .{});
                while (tw.next()) |n| {
                    const el = n.is(Element) orelse continue;
                    const eid = el.getId() orelse continue;
                    if (std.mem.eql(u8, eid, q.value)) {
                        try matches.append(arena, .{ .node = n, .frame = frame });
                        if (matches.items.len > wanted) return;
                    }
                }
            }
        },
        .css => |css| {
            if (Selector.querySelectorAll(root, css, frame)) |list| {
                defer list.deinit(frame.page_group);
                for (list._nodes) |n| {
                    try matches.append(arena, .{ .node = n, .frame = frame });
                    if (matches.items.len > wanted) return;
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        },
        .xpath => |xp| {
            const expr = if (in_shadow) xp.shadow else xp.doc;
            if (xpath_eval.evaluate(arena, expr, root, frame)) |res| {
                switch (res) {
                    .node_set => |nodes| {
                        for (nodes) |n| {
                            try matches.append(arena, .{ .node = n, .frame = frame });
                            if (matches.items.len > wanted) return;
                        }
                    },
                    else => {},
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        },
    }

    var tw_shadow = TreeWalker.FullExcludeSelf.init(root, .{});
    while (tw_shadow.next()) |n| {
        const el = n.is(Element) orelse continue;
        if (el.hostedShadowRoot(frame)) |shadow| {
            try collectQueryInTree(arena, shadow.asNode(), frame, query, true, wanted, matches, depth + 1);
            if (matches.items.len > wanted) return;
        }
    }
}

fn queryIdAcrossFrames(arena: Allocator, root_frame: *lp.Frame, id_val: []const u8, nth: ?usize) !?FoundTarget {
    const wanted = nth orelse 0;
    var matches: std.ArrayList(FoundTarget) = .empty;
    try collectQueryAcrossFrames(arena, root_frame, .{ .id = .{ .value = id_val, .fast_first = nth == null } }, wanted, &matches, 0);
    return if (wanted < matches.items.len) matches.items[wanted] else null;
}

const LiveQueryResult = union(enum) {
    found: FoundTarget,
    not_found,
    invalid_selector: []const u8,
};

fn queryCssAcrossFrames(arena: Allocator, root_frame: *lp.Frame, css: []const u8, nth: ?usize) !LiveQueryResult {
    _ = Selector.cachedParse(root_frame._session.browser, css) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid_selector = "invalid CSS selector syntax" },
    };
    const wanted = nth orelse 0;
    var matches: std.ArrayList(FoundTarget) = .empty;
    try collectQueryAcrossFrames(arena, root_frame, .{ .css = css }, wanted, &matches, 0);
    return if (wanted < matches.items.len) .{ .found = matches.items[wanted] } else .not_found;
}

fn makeShadowRelativeXPath(arena: Allocator, expr: *const xpath_ast.Expr) !*const xpath_ast.Expr {
    switch (expr.*) {
        .path => |p| {
            if (!p.absolute) return expr;
            const copy = try arena.create(xpath_ast.Expr);
            copy.* = .{ .path = .{ .absolute = false, .steps = p.steps } };
            return copy;
        },
        .filter_path => |fp| {
            const inner = try makeShadowRelativeXPath(arena, fp.filter);
            if (inner == fp.filter) return expr;
            const copy = try arena.create(xpath_ast.Expr);
            copy.* = .{ .filter_path = .{ .filter = @constCast(inner), .steps = fp.steps } };
            return copy;
        },
        .filter => |f| {
            const inner = try makeShadowRelativeXPath(arena, f.expr);
            if (inner == f.expr) return expr;
            const copy = try arena.create(xpath_ast.Expr);
            copy.* = .{ .filter = .{ .expr = @constCast(inner), .predicate = f.predicate } };
            return copy;
        },
        .binop => |bo| {
            if (bo.op != .union_) return expr;
            const left = try makeShadowRelativeXPath(arena, bo.left);
            const right = try makeShadowRelativeXPath(arena, bo.right);
            if (left == bo.left and right == bo.right) return expr;
            const copy = try arena.create(xpath_ast.Expr);
            copy.* = .{ .binop = .{ .op = bo.op, .left = @constCast(left), .right = @constCast(right) } };
            return copy;
        },
        else => return expr,
    }
}

fn queryXPathAcrossFrames(arena: Allocator, root_frame: *lp.Frame, expr_str: []const u8, nth: ?usize) !LiveQueryResult {
    const expr = xpath_parser.parse(arena, expr_str) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid_selector = "invalid XPath expression syntax" },
    };
    const shadow_expr = try makeShadowRelativeXPath(arena, expr);
    const wanted = nth orelse 0;
    var matches: std.ArrayList(FoundTarget) = .empty;
    try collectQueryAcrossFrames(arena, root_frame, .{ .xpath = .{ .doc = expr, .shadow = shadow_expr } }, wanted, &matches, 0);
    return if (wanted < matches.items.len) .{ .found = matches.items[wanted] } else .not_found;
}

fn queryTargetSpecAcrossFrames(arena: Allocator, root_frame: *lp.Frame, spec: snapshot_locator.TargetSpec) !ResolvedTarget {
    const unwrapped = spec.unwrapNth();
    const res: LiveQueryResult = switch (unwrapped.base) {
        .loc_css => |css| try queryCssAcrossFrames(arena, root_frame, css, unwrapped.index),
        .raw_css => |css| try queryCssAcrossFrames(arena, root_frame, css, unwrapped.index),
        .xpath => |xp| try queryXPathAcrossFrames(arena, root_frame, xp, unwrapped.index),
        .loc_id => |id_val| if (try queryIdAcrossFrames(arena, root_frame, id_val, unwrapped.index)) |hit| .{ .found = hit } else .not_found,
        else => .not_found,
    };
    return switch (res) {
        .found => |hit| .{ .found = hit },
        .invalid_selector => |msg| .{ .failed = .{
            .kind = .permanent,
            .code = "invalid_selector",
            .message = msg,
        } },
        .not_found => .{ .failed = .{
            .kind = .transient,
            .code = "element_not_found_yet",
            .message = if (unwrapped.index != null)
                "nth index exceeds currently matched elements"
            else
                "selector did not match any element yet",
        } },
    };
}

pub const ActionExecOpts = struct {
    wait_ms: u32 = 1500,
    auto_wait_ms: u32 = 0,
    dest_target: []const u8 = "",
    checked: ?bool = null,
    scroll_x: ?i32 = null,
    scroll_y: ?i32 = null,
    delta_x: ?i32 = null,
    delta_y: ?i32 = null,
};

pub const ActionExecOutcome = struct {
    ok: bool,
    error_kind: []const u8 = "",
    error_code: []const u8 = "",
    error_msg: []const u8 = "",
    before_url: []const u8 = "",
    after_url: []const u8 = "",
    scroll_x: ?u32 = null,
    scroll_y: ?u32 = null,

    fn fail(kind: []const u8, code: []const u8, msg: []const u8, url: []const u8) ActionExecOutcome {
        return .{ .ok = false, .error_kind = kind, .error_code = code, .error_msg = msg, .before_url = url, .after_url = url };
    }
};

const ActionKind = enum {
    click,
    dblclick,
    right_click,
    fill,
    type_text,
    hover,
    press,
    select,
    check,
    uncheck,
    set_checked,
    scroll,
    scroll_into_view,
    drag,
    submit,

    fn parse(raw: []const u8) ?ActionKind {
        const Map = std.StaticStringMap(ActionKind).initComptime(.{
            .{ "click", .click },
            .{ "dblclick", .dblclick },
            .{ "double_click", .dblclick },
            .{ "doubleclick", .dblclick },
            .{ "right_click", .right_click },
            .{ "rightclick", .right_click },
            .{ "fill", .fill },
            .{ "type", .type_text },
            .{ "hover", .hover },
            .{ "press", .press },
            .{ "select", .select },
            .{ "check", .check },
            .{ "uncheck", .uncheck },
            .{ "set_checked", .set_checked },
            .{ "setchecked", .set_checked },
            .{ "scroll", .scroll },
            .{ "scroll_into_view", .scroll_into_view },
            .{ "scrollintoview", .scroll_into_view },
            .{ "drag", .drag },
            .{ "submit", .submit },
        });
        var lower_buf: [32]u8 = undefined;
        if (raw.len == 0 or raw.len > lower_buf.len) return null;
        for (raw, 0..) |c, i| lower_buf[i] = std.ascii.toLower(c);
        return Map.get(lower_buf[0..raw.len]);
    }

    fn needsTarget(self: ActionKind) bool {
        return switch (self) {
            .press, .type_text, .scroll => false,
            else => true,
        };
    }

    fn requiresVisible(self: ActionKind) bool {
        return switch (self) {
            .click, .dblclick, .right_click, .check, .uncheck, .set_checked, .drag => true,
            else => false,
        };
    }
};

pub fn isSnapshotBackedTarget(arena: Allocator, raw_target: []const u8) bool {
    const spec = snapshot_locator.parseTargetSpec(arena, raw_target) catch return false;
    defer spec.deinit(arena);
    return switch (spec.unwrapNth().base) {
        .loc_role, .loc_href, .loc_text, .loc_label, .loc_placeholder => true,
        else => false,
    };
}

pub fn isElementVisible(el: *Element, frame: *lp.Frame) bool {
    const owner = el.ownerFrame(frame) orelse frame;
    return owner._style_manager.rendering(el) == .visible;
}

fn isRefTarget(arena: Allocator, raw_target: []const u8) bool {
    const spec = snapshot_locator.parseTargetSpec(arena, raw_target) catch return false;
    defer spec.deinit(arena);
    return spec.unwrapNth().base == .ref;
}

pub fn resolveTargetLive(
    rt: *WorkerRuntime,
    arena: Allocator,
    root_frame: *lp.Frame,
    raw_target: []const u8,
    refresh_snapshot_on_miss: bool,
    allow_disabled: bool,
) !ResolvedTarget {
    const first = try resolveTargetCrossFrame(rt, arena, root_frame, raw_target, allow_disabled);
    if (!refresh_snapshot_on_miss or first == .found) return first;
    const f = first.failed;
    const retryable_snap_miss = std.mem.eql(u8, f.code, "element_not_found_yet") or
        std.mem.eql(u8, f.code, "element_detached") or
        std.mem.eql(u8, f.code, "element_not_interactable") or
        std.mem.eql(u8, f.code, "frame_not_ready");
    if (!retryable_snap_miss or !isSnapshotBackedTarget(arena, raw_target)) return first;

    _ = try rpc_snapshot.captureSnapshotAndCache(rt, arena, .{ .include_iframes = true });
    return try resolveTargetCrossFrame(rt, arena, rt.activeFrame() orelse root_frame, raw_target, allow_disabled);
}

fn checkTargetVisibility(hit: FoundTarget, require_visible: bool) ?ResolvedTarget {
    if (!require_visible) return null;
    const el = hit.node.is(Element) orelse return .{ .failed = .{
        .kind = .permanent,
        .code = "element_not_interactable",
        .message = "target node is not an element",
    } };
    if (!isElementVisible(el, hit.frame)) {
        return .{ .failed = .{
            .kind = .permanent,
            .code = "element_not_interactable",
            .message = "target element is not visible",
        } };
    }
    return null;
}

fn copyResolvedToArena(arena: Allocator, res: ResolvedTarget) !ResolvedTarget {
    return switch (res) {
        .found => res,
        .failed => |f| .{ .failed = .{
            .kind = f.kind,
            .code = try arena.dupe(u8, f.code),
            .message = try arena.dupe(u8, f.message),
        } },
    };
}

fn waitForTargetPolling(
    rt: *WorkerRuntime,
    arena: Allocator,
    frame: *lp.Frame,
    target: []const u8,
    max_wait_ms: u32,
    require_visible: bool,
    stop_when_idle: bool,
) !ResolvedTarget {
    var runner = rt.session.runner(.{});
    const start_ms = lp.datetime.milliTimestamp(.boot);
    rt.browser.http_client.setWaitDeadline(start_ms + @max(max_wait_ms, 5000));
    defer rt.browser.http_client.setWaitDeadline(null);

    var poll_arena_inst = std.heap.ArenaAllocator.init(rt.allocator);
    defer poll_arena_inst.deinit();

    while (true) {
        _ = poll_arena_inst.reset(.retain_capacity);
        const poll_arena = poll_arena_inst.allocator();
        const handle = rt.activePageHandle();
        const cur_frame = handle.frame() orelse frame;
        var resolved = try resolveTargetLive(rt, poll_arena, cur_frame, target, true, false);
        var last_failure: ResolvedTarget = resolved;
        var vis_failed = false;
        if (resolved == .found) {
            if (checkTargetVisibility(resolved.found, require_visible)) |vis_fail| {
                last_failure = vis_fail;
                vis_failed = true;
                if (isSnapshotBackedTarget(poll_arena, target)) {
                    _ = try rpc_snapshot.captureSnapshotAndCache(rt, poll_arena, .{ .include_iframes = true });
                    resolved = try resolveTargetCrossFrame(rt, poll_arena, rt.activeFrame() orelse cur_frame, target, false);
                    if (resolved == .found) {
                        if (checkTargetVisibility(resolved.found, require_visible)) |vf2| {
                            last_failure = vf2;
                        } else return resolved;
                    } else {
                        last_failure = resolved;
                        vis_failed = false;
                    }
                }
            } else return resolved;
        }
        if (last_failure == .failed) {
            const f = last_failure.failed;
            const waitable_interactable = !stop_when_idle and std.mem.eql(u8, f.code, "element_not_interactable") and (vis_failed or !isRefTarget(poll_arena, target));
            if (f.kind == .permanent and !waitable_interactable) return try copyResolvedToArena(arena, last_failure);
        }
        if (stop_when_idle) {
            const still_loading = cur_frame._load_state != .complete or
                cur_frame.page.settle.pending != 0 or
                !rt.browser.http_client.activity().idle();
            if (!still_loading) return try copyResolvedToArena(arena, last_failure);
        }

        const elapsed: u32 = @intCast(lp.datetime.milliTimestamp(.boot) -| start_ms);
        if (elapsed >= max_wait_ms) return try copyResolvedToArena(arena, last_failure);

        const slice = @min(max_wait_ms - elapsed, 50);
        const until: lp.Config.WaitUntil = if (stop_when_idle) .settled else .done;
        const ticked = runner.tickForFrame(handle.frame_id, slice, .{ .until = until }) catch |err| switch (err) {
            error.ExecutionTerminated => return error.ExecutionTerminated,
            else => return try copyResolvedToArena(arena, last_failure),
        };
        if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;
        rt.session.processDestroyQueues();
        switch (ticked) {
            .done => {
                if (stop_when_idle) {
                    const final = try resolveTargetLive(rt, poll_arena, rt.activeFrame() orelse cur_frame, target, true, false);
                    if (final == .found) {
                        if (checkTargetVisibility(final.found, require_visible)) |vf| return try copyResolvedToArena(arena, vf);
                        return final;
                    }
                    return try copyResolvedToArena(arena, final);
                }
                const sleep_ms = @min(slice, 25);
                if (sleep_ms > 0) lp.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch {};
            },
            .ok => |next_ms| {
                const sleep_ms = @min(slice, next_ms);
                if (sleep_ms > 0) lp.io.sleep(.fromMilliseconds(sleep_ms), .awake) catch {};
            },
        }
    }
}

fn resolveTargetForAction(
    rt: *WorkerRuntime,
    arena: Allocator,
    frame: *lp.Frame,
    target: []const u8,
    wait_ms: u32,
    auto_wait_ms: u32,
    require_visible: bool,
) !ResolvedTarget {
    if (auto_wait_ms > 0) {
        return try waitForTargetPolling(rt, arena, frame, target, auto_wait_ms, require_visible, false);
    }
    const resolved = try resolveTargetCrossFrame(rt, arena, frame, target, false);
    if (resolved == .failed and std.mem.eql(u8, resolved.failed.code, "element_not_found_yet") and wait_ms > 0 and rt.hydrated_for_generation != rt.snapshot_generation) {
        const still_loading = frame._load_state != .complete or
            frame.page.settle.pending != 0 or
            !rt.browser.http_client.activity().idle();
        if (still_loading) {
            rt.hydrated_for_generation = rt.snapshot_generation;
            return try waitForTargetPolling(rt, arena, frame, target, @min(wait_ms, 300), require_visible, true);
        }
    }
    if (resolved == .found) {
        if (checkTargetVisibility(resolved.found, require_visible)) |vis_fail| return vis_fail;
    }
    return resolved;
}

pub fn executeActionInternal(
    rt: *WorkerRuntime,
    arena: Allocator,
    action: []const u8,
    target: []const u8,
    value: []const u8,
    wait_ms: u32,
) !ActionExecOutcome {
    return executeActionWithOpts(rt, arena, action, target, value, .{ .wait_ms = wait_ms });
}

pub fn executeActionWithOpts(
    rt: *WorkerRuntime,
    arena: Allocator,
    action: []const u8,
    target: []const u8,
    value: []const u8,
    opts: ActionExecOpts,
) !ActionExecOutcome {
    const wd = rt.enterWatchdogScope(@max(opts.wait_ms +| opts.auto_wait_ms, 3000) +| 3000);
    defer wd.exit();

    const handle = rt.activePageHandle();
    const before_frame = handle.frame() orelse return error.FrameClosed;
    const before_url = try arena.dupe(u8, before_frame.url);

    const kind = ActionKind.parse(action) orelse
        return ActionExecOutcome.fail("permanent", "unsupported_action", "unsupported action", before_url);

    var target_node: ?*Node = null;
    var target_frame: *lp.Frame = before_frame;
    if (target.len > 0) {
        switch (try resolveTargetForAction(rt, arena, before_frame, target, opts.wait_ms, opts.auto_wait_ms, kind.requiresVisible())) {
            .found => |hit| {
                target_node = hit.node;
                target_frame = hit.frame;
            },
            .failed => |f| return ActionExecOutcome.fail(f.kind.asStr(), f.code, f.message, before_url),
        }
    } else if (kind.needsTarget()) {
        return ActionExecOutcome.fail("permanent", "invalid_selector", "target locator must not be empty", before_url);
    }

    var dest_hit: ?FoundTarget = null;
    if (kind == .drag) {
        const dest_raw = if (opts.dest_target.len > 0) opts.dest_target else value;
        if (dest_raw.len == 0) {
            return ActionExecOutcome.fail("permanent", "invalid_selector", "drag requires a non-empty destination target", before_url);
        }
        switch (try resolveTargetForAction(rt, arena, rt.activeFrame() orelse before_frame, dest_raw, opts.wait_ms, opts.auto_wait_ms, true)) {
            .found => |hit| dest_hit = hit,
            .failed => |f| return ActionExecOutcome.fail(f.kind.asStr(), f.code, f.message, before_url),
        }
    }

    var ok = true;
    var err_kind: []const u8 = "";
    var err_code: []const u8 = "";
    var err_msg: []const u8 = "";
    var scroll_x: ?u32 = null;
    var scroll_y: ?u32 = null;

    const pre_tag_id = rt.browser.env.attribution.last_id;
    {
        const action_scope = target_frame.js.attribution.enter(
            target_frame.js.attribution.begin(.event, .{ .root = true, .label = action }),
        );
        defer action_scope.exit();

        performAction(arena, kind, target_node, target_frame, dest_hit, value, opts, &scroll_x, &scroll_y) catch |err| {
            ok = false;
            err_kind = "permanent";
            err_code = switch (err) {
                error.InvalidNodeType, error.ActionRefused, error.NotInForm, error.NotEditable, error.OptionNotFound => "element_not_interactable",
                error.InvalidUtf8, error.InvalidScrollValue => "invalid_params",
                else => "action_failed",
            };
            err_msg = @errorName(err);
        };
    }
    const post_tag_id = rt.browser.env.attribution.last_id;

    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;

    if (ok and opts.wait_ms > 0) {
        var runner = rt.session.runner(.{});
        _ = runner_hooks.waitForAction(&runner, handle.frame_id, opts.wait_ms, pre_tag_id, post_tag_id) catch |err| switch (err) {
            error.ExecutionTerminated => return error.ExecutionTerminated,
            else => {},
        };
    }
    if (rt.browser.env.terminatePending()) return error.ExecutionTerminated;

    rt.session.processDestroyQueues();
    const after_frame = rt.activeFrame() orelse before_frame;
    const after_url = after_frame.url;
    rt.recordRoute(after_url);
    if (!std.mem.eql(u8, before_url, after_url)) {
        rt.snapshot_generation += 1;
    }

    return .{
        .ok = ok,
        .error_kind = err_kind,
        .error_code = err_code,
        .error_msg = err_msg,
        .before_url = before_url,
        .after_url = after_url,
        .scroll_x = scroll_x,
        .scroll_y = scroll_y,
    };
}

fn performAction(
    arena: Allocator,
    kind: ActionKind,
    target_node: ?*Node,
    target_frame: *lp.Frame,
    dest_hit: ?FoundTarget,
    value: []const u8,
    opts: ActionExecOpts,
    out_scroll_x: *?u32,
    out_scroll_y: *?u32,
) !void {
    switch (kind) {
        .click => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            try human_input.click(el, target_frame, lp.Frame.user_input.mouse_button.main, 1, opts.wait_ms);
        },
        .dblclick => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            try human_input.click(el, target_frame, lp.Frame.user_input.mouse_button.main, 2, opts.wait_ms);
        },
        .right_click => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            try human_input.click(el, target_frame, lp.Frame.user_input.mouse_button.secondary, 1, opts.wait_ms);
        },
        .fill => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            if (el.is(Element.Html.Select) != null) {
                try selectOptionMatching(arena, el, value, target_frame);
            } else {
                try human_input.fill(el, value, target_frame, opts.wait_ms);
            }
        },
        .type_text => try human_input.typeText(target_node, value, target_frame, opts.wait_ms),
        .hover => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            try human_input.hover(el, target_frame, opts.wait_ms);
        },
        .press => {
            const key = if (value.len > 0) value else "Enter";
            try lp.actions.press(target_node, key, target_frame);
        },
        .select => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            try selectOptionMatching(arena, el, value, target_frame);
        },
        .check, .uncheck, .set_checked => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            el.scrollIntoViewIfNeeded(true, target_frame);
            const want: bool = switch (kind) {
                .check => true,
                .uncheck => false,
                .set_checked => opts.checked orelse parseBoolDefaultTrue(value),
                else => unreachable,
            };
            try human_input.setChecked(el, want, target_frame, opts.wait_ms);
        },
        .scroll => {
            const sres = try performScroll(target_node, target_frame, value, opts);
            out_scroll_x.* = sres.x;
            out_scroll_y.* = sres.y;
        },
        .scroll_into_view => {
            const el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            const owner = el.ownerFrame(target_frame) orelse target_frame;
            el.scrollIntoViewIfNeeded(true, owner);
            out_scroll_x.* = owner.window.getScrollX();
            out_scroll_y.* = owner.window.getScrollY();
        },
        .drag => {
            const src_el = target_node.?.is(Element) orelse return error.InvalidNodeType;
            const dst = dest_hit orelse return error.InvalidNodeType;
            const dst_el = dst.node.is(Element) orelse return error.InvalidNodeType;
            try human_input.drag(src_el, target_frame, dst_el, dst.frame, opts.wait_ms);
        },
        .submit => {
            const form = findEnclosingForm(target_node.?) orelse return error.NotInForm;
            try target_frame.submitForm(null, form, .{ .fire_event = true });
        },
    }
}

fn selectOptionMatching(arena: Allocator, el: *Element, wanted: []const u8, frame: *lp.Frame) !void {
    const select = el.is(Element.Html.Select) orelse return error.InvalidNodeType;
    var exact_val_idx: ?i32 = null;
    var exact_cs_idx: ?i32 = null;
    var exact_ci_idx: ?i32 = null;
    const wanted_norm = try snapshot_locator.normalizeNameAlloc(arena, wanted);

    var idx: i32 = 0;
    var tw = TreeWalker.FullExcludeSelf.init(select.asNode(), .{});
    while (tw.next()) |n| {
        const opt = n.is(Element.Html.Option) orelse continue;
        const parent = n.parentNode() orelse continue;
        const pos = Element.Html.Select.listPosition(parent) orelse continue;
        if (pos.select != select) continue;
        defer idx += 1;

        if (std.mem.eql(u8, opt.getValue(frame), wanted)) {
            exact_val_idx = idx;
            break;
        }
        if (wanted_norm.len == 0) continue;

        const candidates = [2]?[]const u8{
            opt.asElement().getAttributeSafe(comptime .wrap("label")),
            opt.getText(frame),
        };
        for (candidates) |cand_opt| {
            const cand = cand_opt orelse continue;
            const norm = try snapshot_locator.normalizeNameAlloc(arena, cand);
            if (norm.len == 0) continue;
            if (exact_cs_idx == null and std.mem.eql(u8, norm, wanted_norm)) exact_cs_idx = idx;
            if (exact_ci_idx == null and std.ascii.eqlIgnoreCase(norm, wanted_norm)) exact_ci_idx = idx;
        }
    }

    const chosen = exact_val_idx orelse exact_cs_idx orelse exact_ci_idx orelse return error.OptionNotFound;
    try select.setSelectedIndex(chosen, frame);
    try lp.actions.dispatchInputAndChangeEvents(el, frame);
}

fn performScroll(target_node: ?*Node, frame: *lp.Frame, value: []const u8, opts: ActionExecOpts) !lp.actions.ScrollResult {
    var x = opts.scroll_x;
    var y = opts.scroll_y;
    var dx = opts.delta_x;
    var dy = opts.delta_y;
    if (x == null and y == null and dx == null and dy == null and value.len > 0) {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        const vp = frame.page.getViewport();
        const vp_w: i32 = @intCast(@max(vp.width, 1));
        const vp_h: i32 = @intCast(@max(vp.height, 1));
        if (std.ascii.eqlIgnoreCase(trimmed, "top")) {
            y = 0;
        } else if (std.ascii.eqlIgnoreCase(trimmed, "bottom")) {
            y = std.math.maxInt(i32) / 2;
        } else if (std.ascii.eqlIgnoreCase(trimmed, "down")) {
            dy = vp_h;
        } else if (std.ascii.eqlIgnoreCase(trimmed, "up")) {
            dy = -vp_h;
        } else if (std.ascii.eqlIgnoreCase(trimmed, "right")) {
            dx = vp_w;
        } else if (std.ascii.eqlIgnoreCase(trimmed, "left")) {
            dx = -vp_w;
        } else if (std.mem.findScalar(u8, trimmed, ',')) |comma| {
            x = std.fmt.parseInt(i32, std.mem.trim(u8, trimmed[0..comma], " \t"), 10) catch return error.InvalidScrollValue;
            y = std.fmt.parseInt(i32, std.mem.trim(u8, trimmed[comma + 1 ..], " \t"), 10) catch return error.InvalidScrollValue;
        } else {
            y = std.fmt.parseInt(i32, trimmed, 10) catch return error.InvalidScrollValue;
        }
    }

    if (dx != null or dy != null) {
        var cur_x: i32 = 0;
        var cur_y: i32 = 0;
        if (target_node) |n| {
            const el = n.is(Element) orelse return error.InvalidNodeType;
            const scroller = switch (el.scrollContainer(.{ .x = dx != null, .y = dy != null }, frame)) {
                .container => |c| c,
                .viewport => el,
            };
            cur_x = @intCast(scroller.getScrollLeft(frame));
            cur_y = @intCast(scroller.getScrollTop(frame));
        } else {
            cur_x = @intCast(frame.window.getScrollX());
            cur_y = @intCast(frame.window.getScrollY());
        }
        if (x == null and dx != null) x = @max(@as(i32, 0), cur_x +| dx.?);
        if (y == null and dy != null) y = @max(@as(i32, 0), cur_y +| dy.?);
    }

    return lp.actions.scroll(target_node, x, y, frame);
}

fn parseBoolDefaultTrue(raw: []const u8) bool {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(t, "false") or std.mem.eql(u8, t, "0")) return false;
    return true;
}

pub fn handleDispatchAction(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    var timings = rpc_navigate.RpcTimings.start(rt);
    const params = try parseParams(DispatchActionParams, arena, params_json);
    const before_frame = rt.activeFrame() orelse return error.FrameClosed;

    const before_api_len = rt.net_guard.api_requests.items.len;
    const before_mut_len = rt.net_guard.mutating_blocked.items.len;
    const before_sink_len = if (rt.sink_observer) |obs| obs.sinkHits().len else 0;
    const before_links_list = (try rpc_navigate.collectDomAssets(arena, before_frame)).links;

    var before_links_set: std.StringHashMapUnmanaged(void) = .empty;
    for (before_links_list) |l| {
        try before_links_set.put(arena, l, {});
    }

    const act = blk: {
        timings.sample(.dispatch);
        timings.observeTicks();
        defer timings.stopTicks();
        break :blk try executeActionWithOpts(rt, arena, params.action, params.target, params.value, .{
            .wait_ms = params.wait_ms,
            .auto_wait_ms = params.auto_wait_ms,
            .dest_target = params.dest_target,
            .checked = params.checked,
            .scroll_x = params.x,
            .scroll_y = params.y,
            .delta_x = params.delta_x,
            .delta_y = params.delta_y,
        });
    };

    const after_frame = rt.activeFrame() orelse before_frame;
    const after_links = (try rpc_navigate.collectDomAssets(arena, after_frame)).links;
    var new_links: std.ArrayList([]const u8) = .empty;
    for (after_links) |l| {
        if (!before_links_set.contains(l)) {
            try new_links.append(arena, l);
        }
    }

    const serialize_start_us = lp.datetime.microTimestamp(.boot);
    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };

    try jws.beginObject();
    try writeField(&jws, "ok", act.ok);
    try writeField(&jws, "error_kind", SafeString.wrap(act.error_kind));
    if (act.error_code.len > 0) try writeField(&jws, "error_code", SafeString.wrap(act.error_code));
    try writeField(&jws, "error", SafeString.wrap(act.error_msg));
    try writeField(&jws, "before_url", SafeString.wrap(act.before_url));
    try writeField(&jws, "after_url", SafeString.wrap(act.after_url));
    if (act.scroll_x) |sx| try writeField(&jws, "scroll_x", sx);
    if (act.scroll_y) |sy| try writeField(&jws, "scroll_y", sy);

    try jws.objectField("new_apis");
    try jws.beginArray();
    if (rt.net_guard.api_requests.items.len > before_api_len) {
        for (rt.net_guard.api_requests.items[before_api_len..]) |*req| {
            try req.writeJson(arena, &jws);
        }
    }
    try jws.endArray();

    try jws.objectField("new_links");
    try jws.beginArray();
    for (new_links.items) |l| {
        try jws.write(SafeString.wrap(l));
    }
    try jws.endArray();

    try jws.objectField("new_sink_hits");
    try jws.beginArray();
    if (rt.sink_observer) |obs| {
        const hits = obs.sinkHits();
        if (hits.len > before_sink_len) {
            for (hits[before_sink_len..]) |*h| {
                try h.writeJson(&jws);
            }
        }
    }
    try jws.endArray();

    try jws.objectField("new_mutating");
    try jws.beginArray();
    if (rt.net_guard.mutating_blocked.items.len > before_mut_len) {
        for (rt.net_guard.mutating_blocked.items[before_mut_len..]) |*m| {
            try m.writeJson(arena, &jws);
        }
    }
    try jws.endArray();

    try timings.write(&jws, serialize_start_us);
    try jws.endObject();
    return try aw.toOwnedSlice();
}

fn writeField(jws: *std.json.Stringify, key: []const u8, val: anytype) !void {
    try jws.objectField(key);
    try jws.write(val);
}

fn findEnclosingForm(node: *Node) ?*Element.Html.Form {
    var cur: ?*Element = node.is(Element);
    while (cur) |el| : (cur = el.parentElement()) {
        if (el.is(Element.Html.Form)) |form| return form;
    }
    return null;
}

fn buildXPath(arena: Allocator, target: *Element) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var cur: ?*Element = target;
    while (cur) |el| : (cur = el.parentElement()) {
        const tag = el.getTagNameLower();
        var index: usize = 1;
        var prev = el.previousElementSibling();
        while (prev) |p| : (prev = p.previousElementSibling()) {
            if (std.mem.eql(u8, p.getTagNameLower(), tag)) index += 1;
        }
        const seg = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ tag, index });
        try parts.append(arena, seg);
    }

    var aw: std.Io.Writer.Allocating = .init(arena);
    var i: usize = parts.items.len;
    while (i > 0) {
        i -= 1;
        try aw.writer.writeByte('/');
        try aw.writer.writeAll(parts.items[i]);
    }
    return aw.written();
}

const testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");

fn actionsTestHandler(req: *std.http.Server.Request) anyerror!void {
    const target = req.head.target;
    if (std.mem.eql(u8, target, "/shadow")) {
        const body =
            \\<!doctype html><html><body>
            \\<div id="log"></div>
            \\<button id="dup-id" class="dup-btn" onclick="record('light-0')">Light0</button>
            \\<button class="dup-btn" onclick="record('light-1')">Light1</button>
            \\<div id="open-host"></div>
            \\<div id="closed-host"></div>
            \\<script>
            \\window.__hits = [];
            \\function record(name) { window.__hits.push(name); }
            \\const openRoot = document.getElementById('open-host').attachShadow({ mode: 'open' });
            \\openRoot.innerHTML = '<button id="open-btn" class="open-action">Open</button><div id="nested-host"></div>';
            \\openRoot.getElementById('open-btn').addEventListener('click', () => record('open'));
            \\const nestedClosed = openRoot.getElementById('nested-host').attachShadow({ mode: 'closed' });
            \\nestedClosed.innerHTML = '<button id="nested-btn">Nested</button>';
            \\nestedClosed.getElementById('nested-btn').addEventListener('click', () => record('nested'));
            \\const closedRoot = document.getElementById('closed-host').attachShadow({ mode: 'closed' });
            \\closedRoot.innerHTML = '<button id="closed-btn" class="closed-action">Closed</button><button id="dup-id" class="dup-btn">ShadowDup</button>';
            \\closedRoot.getElementById('closed-btn').addEventListener('click', () => record('closed'));
            \\closedRoot.getElementById('dup-id').addEventListener('click', () => record('shadow-dup'));
            \\</script>
            \\</body></html>
        ;
        try req.respond(body, .{
            .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
        });
        return;
    }
    if (std.mem.eql(u8, target, "/actions")) {
        const body =
            \\<!doctype html><html><body style="margin:0;height:3000px">
            \\<button id="hid-none" style="display:none" onclick="window.__ev.push('hid-none')">H1</button>
            \\<button id="hid-vis" style="visibility:hidden" onclick="window.__ev.push('hid-vis')">H2</button>
            \\<button id="dbl-btn">Dbl</button>
            \\<button id="ctx-btn">Ctx</button>
            \\<div id="editor" contenteditable="true">Old text</div>
            \\<input id="type-in" value="hi ">
            \\<select id="country"><option value="us">United States</option><option value="cn">  Zhong  Guo </option></select>
            \\<input id="cb" type="checkbox">
            \\<div id="drag-src" style="width:40px;height:40px">Src</div>
            \\<div id="drag-dst" style="width:40px;height:40px">Dst</div>
            \\<button id="spawn-late" onclick="setTimeout(() => { const b = document.createElement('button'); b.textContent = 'LateBtn'; b.onclick = () => window.__ev.push('late-clicked'); document.body.appendChild(b); }, 100)">Spawn</button>
            \\<div style="height:1800px"></div>
            \\<button id="far-btn" style="display:block;height:40px" onclick="window.__ev.push('far:' + (window.scrollY > 0))">Far</button>
            \\<script>
            \\window.__ev = [];
            \\document.getElementById('dbl-btn').addEventListener('dblclick', e => window.__ev.push('dbl:' + e.detail));
            \\document.getElementById('ctx-btn').addEventListener('contextmenu', e => { e.preventDefault(); window.__ev.push('ctx:' + e.button); });
            \\document.getElementById('editor').addEventListener('input', () => window.__ev.push('ed-in:' + document.getElementById('editor').textContent));
            \\const ti = document.getElementById('type-in');
            \\ti.addEventListener('keydown', e => window.__ev.push('kd:' + e.key));
            \\ti.addEventListener('input', () => window.__ev.push('in:' + ti.value));
            \\ti.addEventListener('keyup', e => window.__ev.push('ku:' + e.key));
            \\const sel = document.getElementById('country');
            \\sel.addEventListener('change', () => window.__ev.push('sel:' + sel.value));
            \\document.getElementById('drag-src').addEventListener('mousedown', e => window.__ev.push('drag-down:' + e.buttons));
            \\document.getElementById('drag-dst').addEventListener('mousemove', e => { if (e.buttons === 1 && !window.__ev.includes('drag-move:1')) window.__ev.push('drag-move:' + e.buttons); });
            \\document.getElementById('drag-dst').addEventListener('mouseup', () => window.__ev.push('drag-up'));
            \\</script>
            \\</body></html>
        ;
        try req.respond(body, .{
            .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
        });
        return;
    }
    try req.respond("not found", .{ .status = .not_found });
}

fn dispatchJson(pool: *context_pool.ContextPool, ctx_id: []const u8, method: context_pool.Method, params: []const u8) !std.json.Parsed(std.json.Value) {
    const res = pool.dispatch(ctx_id, method, params);
    defer res.deinit(pool.allocator);
    const bytes = switch (res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    return std.json.parseFromSlice(std.json.Value, testing.allocator, bytes, .{});
}

const ActionTestHarness = struct {
    srv: TestHTTPServer,
    srv_thread: std.Thread,
    port: u16,
    pool: context_pool.ContextPool,
    ctx_id: []const u8,

    fn start(self: *ActionTestHarness, create_json: []const u8) !void {
        self.srv = TestHTTPServer.init(actionsTestHandler, 0);
        var wg: lp.WaitGroup = .{};
        wg.start();
        self.srv_thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &self.srv, &wg });
        wg.wait();
        self.port = self.srv.listener.?.socket.address.getPort();
        self.pool = context_pool.ContextPool.init(testing.test_app, 1);
        const created = self.pool.createContext(create_json);
        defer created.deinit(self.pool.allocator);
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, created.ok, .{});
        defer parsed.deinit();
        self.ctx_id = try testing.allocator.dupe(u8, parsed.value.object.get("context_id").?.string);
    }

    fn deinit(self: *ActionTestHarness) void {
        const d = self.pool.disposeContext(self.ctx_id);
        d.deinit(self.pool.allocator);
        testing.allocator.free(self.ctx_id);
        self.pool.deinit();
        self.srv.stop();
        self.srv_thread.join();
        self.srv.deinit();
    }

    fn navigate(self: *ActionTestHarness, path: []const u8) !void {
        const p = try std.fmt.allocPrint(testing.allocator, "{{\"context_id\":\"{s}\",\"url\":\"http://127.0.0.1:{d}{s}\",\"wait_mode\":\"balanced\"}}", .{ self.ctx_id, self.port, path });
        defer testing.allocator.free(p);
        var r = try dispatchJson(&self.pool, self.ctx_id, .navigate, p);
        r.deinit();
    }

    fn dispatchActionTail(self: *ActionTestHarness, tail: []const u8) !std.json.Parsed(std.json.Value) {
        const p = try std.fmt.allocPrint(testing.allocator, "{{\"context_id\":\"{s}\",{s}}}", .{ self.ctx_id, tail });
        defer testing.allocator.free(p);
        return dispatchJson(&self.pool, self.ctx_id, .dispatch_action, p);
    }

    fn evalStr(self: *ActionTestHarness, expr: []const u8) !std.json.Parsed(std.json.Value) {
        const p = try std.fmt.allocPrint(testing.allocator, "{{\"context_id\":\"{s}\",\"expression\":{f}}}", .{ self.ctx_id, std.json.fmt(expr, .{}) });
        defer testing.allocator.free(p);
        return dispatchJson(&self.pool, self.ctx_id, .eval, p);
    }
};

test "zenith.rpc_actions: Shadow DOM open/closed piercing and nth=k for id, css, and xpath" {
    var h: ActionTestHarness = undefined;
    try h.start("{\"allow_private_ip\":true}");
    defer h.deinit();
    try h.navigate("/shadow");

    for ([_][]const u8{
        "loc=id:open-btn",
        "loc=css:#closed-btn",
        "xpath=//button[@class='closed-action']",
        "loc=css:#nested-btn",
        "xpath=//button[@id='nested-btn']",
        "loc=css:.dup-btn >> nth=1",
        "xpath=//button[@class='dup-btn'] >> nth=2",
        "loc=id:dup-id >> nth=1",
    }) |tgt| {
        const tail = try std.fmt.allocPrint(testing.allocator, "\"action\":\"click\",\"target\":{f},\"wait_ms\":0", .{std.json.fmt(tgt, .{})});
        defer testing.allocator.free(tail);
        var r = try h.dispatchActionTail(tail);
        defer r.deinit();
        try testing.expect(r.value.object.get("ok").?.bool);
    }

    var eval_r = try h.evalStr("window.__hits.join(',')");
    defer eval_r.deinit();
    try testing.expectString("open,closed,closed,nested,nested,light-1,shadow-dup,shadow-dup", eval_r.value.object.get("value").?.string);
}

test "zenith.rpc_actions: new actions, click visibility/scroll, contenteditable, select text, and auto_wait_ms" {
    var h: ActionTestHarness = undefined;
    try h.start("{\"allow_private_ip\":true,\"load_mode\":\"full\"}");
    defer h.deinit();
    try h.navigate("/actions");

    for ([_][]const u8{ "\"action\":\"click\",\"target\":\"#hid-none\",\"wait_ms\":0", "\"action\":\"click\",\"target\":\"#hid-vis\",\"wait_ms\":0" }) |tail| {
        var r = try h.dispatchActionTail(tail);
        defer r.deinit();
        try testing.expect(!r.value.object.get("ok").?.bool);
        try testing.expectString("permanent", r.value.object.get("error_kind").?.string);
        try testing.expectString("element_not_interactable", r.value.object.get("error_code").?.string);
    }

    for ([_][]const u8{
        "\"action\":\"dblclick\",\"target\":\"#dbl-btn\",\"wait_ms\":0",
        "\"action\":\"right_click\",\"target\":\"#ctx-btn\",\"wait_ms\":0",
        "\"action\":\"fill\",\"target\":\"#editor\",\"value\":\"Hello Rich\",\"wait_ms\":0",
        "\"action\":\"fill\",\"target\":\"#editor\",\"value\":\"\",\"wait_ms\":0",
        "\"action\":\"fill\",\"target\":\"#editor\",\"value\":\"Final\",\"wait_ms\":0",
        "\"action\":\"type\",\"target\":\"#type-in\",\"value\":\"A你\",\"wait_ms\":0",
        "\"action\":\"select\",\"target\":\"#country\",\"value\":\"Zhong Guo\",\"wait_ms\":0",
        "\"action\":\"check\",\"target\":\"#cb\",\"wait_ms\":0",
        "\"action\":\"uncheck\",\"target\":\"#cb\",\"wait_ms\":0",
        "\"action\":\"set_checked\",\"target\":\"#cb\",\"checked\":true,\"wait_ms\":0",
        "\"action\":\"drag\",\"target\":\"#drag-src\",\"dest_target\":\"#drag-dst\",\"wait_ms\":0",
        "\"action\":\"scroll\",\"y\":250,\"wait_ms\":0",
        "\"action\":\"scroll\",\"y\":0,\"wait_ms\":0",
        "\"action\":\"click\",\"target\":\"#far-btn\",\"wait_ms\":0",
    }) |tail| {
        var r = try h.dispatchActionTail(tail);
        defer r.deinit();
        try testing.expect(r.value.object.get("ok").?.bool);
    }

    {
        var r0 = try h.dispatchActionTail("\"action\":\"scroll\",\"y\":0,\"wait_ms\":0");
        r0.deinit();
        var r1 = try h.dispatchActionTail("\"action\":\"scroll_into_view\",\"target\":\"#far-btn\",\"wait_ms\":0");
        defer r1.deinit();
        try testing.expect(r1.value.object.get("ok").?.bool);
        try testing.expect(r1.value.object.get("scroll_y").?.integer > 0);
    }

    {
        const snap_p = try std.fmt.allocPrint(testing.allocator, "{{\"context_id\":\"{s}\"}}", .{h.ctx_id});
        defer testing.allocator.free(snap_p);
        var snap_r = try dispatchJson(&h.pool, h.ctx_id, .snapshot, snap_p);
        snap_r.deinit();

        var sp_r = try h.dispatchActionTail("\"action\":\"click\",\"target\":\"#spawn-late\",\"wait_ms\":0");
        sp_r.deinit();

        var fast_r = try h.dispatchActionTail("\"action\":\"click\",\"target\":\"loc=role:button[name=\\\"LateBtn\\\"]\",\"wait_ms\":0,\"auto_wait_ms\":0");
        defer fast_r.deinit();
        try testing.expect(!fast_r.value.object.get("ok").?.bool);
        try testing.expectString("transient", fast_r.value.object.get("error_kind").?.string);

        var wait_r = try h.dispatchActionTail("\"action\":\"click\",\"target\":\"loc=role:button[name=\\\"LateBtn\\\"]\",\"wait_ms\":0,\"auto_wait_ms\":1500");
        defer wait_r.deinit();
        try testing.expect(wait_r.value.object.get("ok").?.bool);
    }

    var eval_r = try h.evalStr("JSON.stringify({ev:window.__ev.join(','),ed:document.getElementById('editor').textContent,ti:document.getElementById('type-in').value,sel:document.getElementById('country').value,cb:document.getElementById('cb').checked})");
    defer eval_r.deinit();
    const state = try std.json.parseFromSlice(std.json.Value, testing.allocator, eval_r.value.object.get("value").?.string, .{});
    defer state.deinit();
    const obj = state.value.object;
    try testing.expectString("Final", obj.get("ed").?.string);
    try testing.expectString("hi A你", obj.get("ti").?.string);
    try testing.expectString("cn", obj.get("sel").?.string);
    try testing.expect(obj.get("cb").?.bool);

    const evs = obj.get("ev").?.string;
    for ([_][]const u8{
        "dbl:2",
        "ctx:2",
        "ed-in:Hello Rich",
        "kd:A,in:hi A,ku:A,kd:你,in:hi A你,ku:你",
        "sel:cn",
        "drag-down:1",
        "drag-move:1",
        "drag-up",
        "far:true",
        "late-clicked",
    }) |needle| {
        try testing.expect(std.mem.indexOf(u8, evs, needle) != null);
    }
    try testing.expect(std.mem.indexOf(u8, evs, "hid-none") == null and std.mem.indexOf(u8, evs, "hid-vis") == null);
}

const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const WorkerRuntime = context_pool.WorkerRuntime;
const parseParams = context_pool.parseParams;
const snapshot_mod = @import("snapshot.zig");
const snapshot_locator = @import("snapshot_locator.zig");
const sink_observer_mod = @import("sink_observer.zig");

const Node = @import("../browser/webapi/Node.zig");
const Element = @import("../browser/webapi/Element.zig");
const Label = @import("../browser/webapi/element/html/Label.zig");
const Selector = @import("../browser/webapi/selector/Selector.zig");
const SelectorPath = @import("../browser/SelectorPath.zig");

const Allocator = std.mem.Allocator;

pub const MAX_DOM_WALK_DEPTH: u32 = 128;
const MAX_IFRAME_DEPTH: u32 = 8;

// ── Method 9: Zenith.snapshot (M3 Cross-Iframe Compact Semantic Tree) ────────

pub const SnapshotParams = struct {
    context_id: []const u8 = "",
    interactive_only: bool = false,
    max_bytes: u32 = 65536,
    include_iframes: bool = true,
    scope: []const u8 = "",
    viewport_only: bool = false,
};

const ScopeTarget = struct {
    node: *Node,
    frame: *lp.Frame,
};

fn buildSnapshotResult(rt: *WorkerRuntime, arena: Allocator, params: SnapshotParams) !snapshot_mod.SnapshotResult {
    const main_frame = rt.activeFrame() orelse return error.FrameClosed;

    const scope_target = try resolveScopeTarget(rt, arena, main_frame, params.scope, params.include_iframes);

    rt.clearFrameMap();
    try rt.putFrameMapping("main", main_frame._frame_id);

    var next_iframe_seq: u32 = 1;
    const root_node = if (scope_target) |st| blk: {
        var scope_frame_id: []const u8 = "main";
        if (st.frame != main_frame) {
            scope_frame_id = try std.fmt.allocPrint(arena, "f{d}", .{next_iframe_seq});
            next_iframe_seq += 1;
            try rt.putFrameMapping(scope_frame_id, st.frame._frame_id);
        }
        break :blk try buildRawTree(arena, st.frame, scope_frame_id, st.node, rt, params.include_iframes, params.viewport_only, &next_iframe_seq);
    } else try buildRawTree(arena, main_frame, "main", null, rt, params.include_iframes, params.viewport_only, &next_iframe_seq);

    const title = (try main_frame.getTitle()) orelse "";

    return snapshot_mod.compactAndSerialize(rt.allocator, &root_node, .{
        .interactive_only = params.interactive_only,
        .include_iframes = params.include_iframes,
        .viewport_only = params.viewport_only,
        .max_bytes = params.max_bytes,
        .url = main_frame.url,
        .title = title,
        .generation = rt.snapshot_generation,
    });
}

pub fn captureSnapshotAndCache(rt: *WorkerRuntime, arena: Allocator, params: SnapshotParams) !*const snapshot_mod.SnapshotResult {
    const result = try buildSnapshotResult(rt, arena, params);
    rt.clearLastSnapshot();
    rt.last_snapshot = result;
    return &rt.last_snapshot.?;
}

pub const SnapshotDiffOutcome = struct {
    snapshot: *const snapshot_mod.SnapshotResult,
    diff: snapshot_mod.SnapshotDiff,

    pub fn deinit(self: *SnapshotDiffOutcome, allocator: Allocator) void {
        self.diff.deinit(allocator);
    }
};

pub fn captureSnapshotAndDiff(rt: *WorkerRuntime, arena: Allocator, params: SnapshotParams) !SnapshotDiffOutcome {
    var next_snap = try buildSnapshotResult(rt, arena, params);
    var next_moved = false;
    errdefer if (!next_moved) next_snap.deinit(rt.allocator);

    var diff: snapshot_mod.SnapshotDiff = if (rt.last_snapshot) |*prev|
        try next_snap.diffFrom(prev, rt.allocator)
    else
        .{
            .fallback_full = true,
            .content = try rt.allocator.dupe(u8, next_snap.content),
            .added = next_snap.diff_entries.len,
            .changed = 0,
            .removed = 0,
        };
    errdefer diff.deinit(rt.allocator);

    rt.clearLastSnapshot();
    rt.last_snapshot = next_snap;
    next_moved = true;
    return .{ .snapshot = &rt.last_snapshot.?, .diff = diff };
}

pub fn writeSnapshotDiffJson(
    snap: *const snapshot_mod.SnapshotResult,
    diff: *const snapshot_mod.SnapshotDiff,
    writer: *std.Io.Writer,
) !void {
    var jws: std.json.Stringify = .{ .writer = writer };
    try jws.beginObject();
    try jws.objectField("url");
    try snapshot_locator.writeSafeJsonString(&jws, snap.url);
    try jws.objectField("title");
    try snapshot_locator.writeSafeJsonString(&jws, snap.title);
    try jws.objectField("fallback_full");
    try jws.write(diff.fallback_full);
    try jws.objectField("content");
    try snapshot_locator.writeSafeJsonString(&jws, diff.content);
    try jws.objectField("added");
    try jws.write(diff.added);
    try jws.objectField("changed");
    try jws.write(diff.changed);
    try jws.objectField("removed");
    try jws.write(diff.removed);
    try jws.endObject();
}

pub fn handleSnapshot(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(SnapshotParams, arena, params_json);
    const snap = try captureSnapshotAndCache(rt, arena, params);
    return try snap.toJsonAlloc(rt.allocator);
}

pub fn handleSnapshotDiff(rt: *WorkerRuntime, arena: Allocator, params_json: []const u8) ![]u8 {
    const params = try parseParams(SnapshotParams, arena, params_json);
    var out = try captureSnapshotAndDiff(rt, arena, params);
    defer out.deinit(rt.allocator);
    var aw: std.Io.Writer.Allocating = .init(rt.allocator);
    errdefer aw.deinit();
    try writeSnapshotDiffJson(out.snapshot, &out.diff, &aw.writer);
    return try aw.toOwnedSlice();
}

fn resolveScopeTarget(
    rt: *WorkerRuntime,
    arena: Allocator,
    root_frame: *lp.Frame,
    raw_scope: []const u8,
    include_iframes: bool,
) !?ScopeTarget {
    const trimmed = std.mem.trim(u8, raw_scope, " \t\r\n");
    if (trimmed.len == 0) return null;

    const spec = snapshot_locator.parseTargetSpec(arena, trimmed) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidParams,
    };
    defer spec.deinit(arena);

    const unwrapped = spec.unwrapNth();
    if (unwrapped.index != null) return error.InvalidParams;

    switch (unwrapped.base) {
        .ref => |ref_id| {
            const snap = rt.last_snapshot orelse return error.InvalidParams;
            if (snap.generation != rt.snapshot_generation) return error.InvalidParams;
            const ref_entry = snap.findRefById(ref_id) orelse return error.InvalidParams;
            const target_frame = rt.findLiveFrameByIdStr(ref_entry.frame_id) orelse return error.InvalidParams;
            const entry = rt.node_registry.lookup_by_id.get(@intCast(ref_entry.backend_node_id)) orelse return error.InvalidParams;
            if (!entry.dom.isConnected()) return error.InvalidParams;
            return .{ .node = entry.dom, .frame = target_frame };
        },
        .loc_id => |id_val| {
            return queryScopeAcrossFrames(root_frame, .{ .id = id_val }, include_iframes, 0) orelse error.InvalidParams;
        },
        .loc_css, .raw_css => |css| {
            return queryScopeAcrossFrames(root_frame, .{ .css = css }, include_iframes, 0) orelse error.InvalidParams;
        },
        else => return error.InvalidParams,
    }
}

const ScopeQuery = union(enum) {
    id: []const u8,
    css: []const u8,
};

fn queryScopeAcrossFrames(frame: *lp.Frame, query: ScopeQuery, include_iframes: bool, iframe_depth: u32) ?ScopeTarget {
    if (queryScopeInTree(frame.window._document.asNode(), frame, query, 0)) |el| {
        return .{ .node = el.asNode(), .frame = frame };
    }
    if (include_iframes and iframe_depth < MAX_IFRAME_DEPTH) {
        for (frame.child_frames.items) |child| {
            if (queryScopeAcrossFrames(child, query, include_iframes, iframe_depth + 1)) |hit| return hit;
        }
    }
    return null;
}

fn queryScopeInTree(root: *Node, frame: *lp.Frame, query: ScopeQuery, depth: u32) ?*Element {
    if (depth > MAX_DOM_WALK_DEPTH) return null;
    const direct: ?*Element = switch (query) {
        .id => |id_val| lp.Frame.getElementByIdFromNode(root, id_val),
        .css => |css| Selector.querySelector(root, css, frame) catch null,
    };
    if (direct) |el| return el;
    return queryScopeShadowRoots(root, frame, query, depth);
}

fn queryScopeShadowRoots(parent: *Node, frame: *lp.Frame, query: ScopeQuery, depth: u32) ?*Element {
    if (depth > MAX_DOM_WALK_DEPTH) return null;
    var child_opt = parent.firstChild();
    while (child_opt) |child| : (child_opt = child.nextSibling()) {
        const el = child.is(Element) orelse continue;
        if (el.hostedShadowRoot(frame)) |shadow| {
            if (queryScopeInTree(shadow.asNode(), frame, query, depth + 1)) |hit| return hit;
        }
        if (queryScopeShadowRoots(child, frame, query, depth + 1)) |hit| return hit;
    }
    return null;
}

const ListenerTargetMap = std.AutoHashMapUnmanaged(usize, std.ArrayList([]const u8));

const WalkContext = struct {
    arena: Allocator,
    frame: *lp.Frame,
    frame_id: []const u8,
    rt: *WorkerRuntime,
    listener_targets: *const ListenerTargetMap,
    sp: *const SelectorPath,
    label_index: *Label.LabelByForIndex,
    include_iframes: bool,
    viewport_only: bool,
    next_iframe_seq: *u32,
};

fn buildRawTree(
    arena: Allocator,
    frame: *lp.Frame,
    frame_id: []const u8,
    scope_node: ?*Node,
    rt: *WorkerRuntime,
    include_iframes: bool,
    viewport_only: bool,
    next_iframe_seq: *u32,
) Allocator.Error!snapshot_mod.RawNode {
    const listener_targets = lp.interactive.buildListenerTargetMap(frame, arena) catch ListenerTargetMap.empty;
    const sp = SelectorPath.init(arena, frame);
    var label_index: Label.LabelByForIndex = .{};
    const title = (frame.getTitle() catch null) orelse "";

    var wctx: WalkContext = .{
        .arena = arena,
        .frame = frame,
        .frame_id = frame_id,
        .rt = rt,
        .listener_targets = &listener_targets,
        .sp = &sp,
        .label_index = &label_index,
        .include_iframes = include_iframes,
        .viewport_only = viewport_only,
        .next_iframe_seq = next_iframe_seq,
    };

    var children: []snapshot_mod.RawNode = &.{};
    if (scope_node) |sn| {
        if (sn.is(Element)) |el| {
            if (try walkElementToRawNode(&wctx, sn, el, false, 0, 0)) |raw_el| {
                const single = try arena.alloc(snapshot_mod.RawNode, 1);
                single[0] = raw_el;
                children = single;
            }
        } else {
            children = try walkChildrenToRawNodes(&wctx, sn, false, true, 0, 0, 0);
        }
    } else {
        children = try walkChildrenToRawNodes(&wctx, frame.window._document.asNode(), false, true, 0, 0, 0);
    }

    return .{
        .frame_id = frame_id,
        .backend_node_id = 0,
        .role = "root",
        .name = title,
        .children = children,
    };
}

fn walkChildrenToRawNodes(
    wctx: *WalkContext,
    parent: *Node,
    parent_hidden: bool,
    parent_in_viewport: bool,
    parent_backend_id: u64,
    depth: u32,
    iframe_depth: u32,
) Allocator.Error![]snapshot_mod.RawNode {
    if (depth > MAX_DOM_WALK_DEPTH) return &.{};

    var out: std.ArrayList(snapshot_mod.RawNode) = .empty;
    var child_opt = parent.firstChild();
    while (child_opt) |child| : (child_opt = child.nextSibling()) {
        if (child.is(Node.CData.Text)) |text_node| {
            const txt = text_node.asCData()._data.str();
            if (txt.len == 0) continue;
            try out.append(wctx.arena, .{
                .frame_id = wctx.frame_id,
                .backend_node_id = parent_backend_id,
                .role = "text",
                .name = txt,
                .hidden = parent_hidden,
                .in_viewport = parent_in_viewport,
            });
            continue;
        }

        const el = child.is(Element) orelse continue;
        if (try walkElementToRawNode(wctx, child, el, parent_hidden, depth, iframe_depth)) |raw_el| {
            try out.append(wctx.arena, raw_el);
        }
    }

    return out.items;
}

fn walkElementToRawNode(
    wctx: *WalkContext,
    child: *Node,
    el: *Element,
    parent_hidden: bool,
    depth: u32,
    iframe_depth: u32,
) Allocator.Error!?snapshot_mod.RawNode {
    switch (el.getTag()) {
        .script, .style, .link, .meta, .head, .noscript, .template => return null,
        else => {},
    }

    const arena = wctx.arena;
    const frame = wctx.frame;
    const frame_id = wctx.frame_id;
    const rt = wctx.rt;

    const tag = el.getTagNameLower();
    const is_hidden_attr = el.getAttributeSafe(comptime .wrap("hidden")) != null or
        std.ascii.eqlIgnoreCase(el.getAttributeSafe(comptime .wrap("aria-hidden")) orelse "", "true");
    const render_state = frame._style_manager.rendering(el);
    var is_hidden = parent_hidden or is_hidden_attr or render_state != .visible;

    var role: []const u8 = "container";
    if (el.getAttributeInterned("role")) |explicit_role| {
        if (explicit_role.len > 0) role = explicit_role;
    } else {
        role = inferRoleFromElement(el, &is_hidden);
    }

    const dom_id = el.getId() orelse "";
    const disabled = el.getAttributeSafe(comptime .wrap("disabled")) != null or
        std.ascii.eqlIgnoreCase(el.getAttributeSafe(.wrap("aria-disabled")) orelse "", "true");

    var is_interactive = snapshot_locator.isInteractiveRole(role);
    if (!is_interactive) {
        if (el.isEditable()) is_interactive = true;
        if (el.getAttributeSafe(comptime .wrap("tabindex"))) |ti| {
            const parsed_ti = std.fmt.parseInt(i32, std.mem.trim(u8, ti, " \t\r\n"), 10) catch -1;
            if (parsed_ti >= 0) is_interactive = true;
        }
        if (wctx.listener_targets.get(@intFromPtr(el.asEventTarget()))) |ltypes| {
            for (ltypes.items) |lt| {
                if (std.mem.eql(u8, lt, "click") or
                    std.mem.eql(u8, lt, "mousedown") or
                    std.mem.eql(u8, lt, "input") or
                    std.mem.eql(u8, lt, "change") or
                    std.mem.eql(u8, lt, "submit"))
                {
                    is_interactive = true;
                    break;
                }
            }
        }
    }
    if (is_hidden and el.getTag() == .input) {
        if (el.is(Element.Html.Input)) |inp| {
            if (inp._input_type == .hidden) is_interactive = false;
        }
    }

    const needs_registration = is_interactive or
        dom_id.len > 0 or
        el.getTag() == .iframe or
        (!is_hidden and (std.mem.eql(u8, role, "heading") or hasDirectNonBlankTextChild(child)));
    var backend_id: u64 = 0;
    if (needs_registration) {
        if (rt.node_registry.register(child) catch null) |reg| {
            backend_id = reg.id;
        }
    }

    const name_info = try extractElementNameAndLabel(
        arena,
        el,
        wctx.label_index,
        is_interactive or std.mem.eql(u8, role, "heading"),
    );

    const placeholder_str: []const u8 = if (el.getAttributeSafe(comptime .wrap("placeholder"))) |p|
        std.mem.trim(u8, p, " \t\r\n")
    else
        "";
    const autocomplete_str: []const u8 = if (el.getAttributeSafe(comptime .wrap("autocomplete"))) |ac|
        std.mem.trim(u8, ac, " \t\r\n")
    else
        "";

    var input_type_str: []const u8 = "";
    var value_str: []const u8 = "";
    var checked_state: ?snapshot_mod.CheckedState = null;
    if (el.is(Element.Html.Input)) |inp| {
        input_type_str = inp.getType();
        value_str = inp.getValue();
        if (inp._input_type == .checkbox or inp._input_type == .radio) {
            checked_state = if (inp.getChecked()) .checked else .unchecked;
        }
    } else if (el.is(Element.Html.TextArea)) |ta| {
        value_str = ta.getValue(arena) catch "";
    } else if (el.is(Element.Html.Select)) |sel| {
        value_str = sel.getValue(frame);
    }

    if (value_str.len > 0 and snapshot_mod.isSensitiveInput(input_type_str, autocomplete_str)) {
        value_str = "***";
    }

    var href_str: []const u8 = "";
    if (el.getTag() == .a or el.getTag() == .area) {
        if (el.getAttributeInterned("href")) |raw_href| {
            const trimmed = std.mem.trim(u8, raw_href, " \t\r\n");
            if (trimmed.len > 0) {
                href_str = lp.URL.resolve(arena, frame.base(), trimmed, .{ .encoding = frame.charset }) catch trimmed;
            }
        }
    }

    const expanded_state: ?bool = if (el.getAttributeSafe(.wrap("aria-expanded"))) |ae|
        if (std.ascii.eqlIgnoreCase(ae, "true"))
            true
        else if (std.ascii.eqlIgnoreCase(ae, "false"))
            false
        else
            null
    else
        null;

    const css_sel: []const u8 = if (is_interactive and dom_id.len == 0)
        (wctx.sp.build(el) catch null) orelse ""
    else
        "";

    const in_viewport: bool = if (!wctx.viewport_only or is_hidden)
        true
    else
        isElementInViewport(el, frame);

    var child_frame_id: []const u8 = "";
    var iframe_src: []const u8 = "";
    var node_children: []snapshot_mod.RawNode = &.{};

    if (el.is(Element.Html.IFrame)) |iframe| {
        role = "iframe";
        iframe_src = iframe.currentURL(frame) catch "";
        if (wctx.include_iframes and iframe_depth < MAX_IFRAME_DEPTH and (!wctx.viewport_only or in_viewport)) {
            if (iframe._window) |child_win| {
                if (child_win._frame.get()) |child_frame| {
                    const seq = wctx.next_iframe_seq.*;
                    wctx.next_iframe_seq.* += 1;
                    child_frame_id = try std.fmt.allocPrint(arena, "f{d}", .{seq});
                    try rt.putFrameMapping(child_frame_id, child_frame._frame_id);

                    const child_listener_targets = lp.interactive.buildListenerTargetMap(child_frame, arena) catch ListenerTargetMap.empty;
                    const child_sp = SelectorPath.init(arena, child_frame);
                    var child_labels: Label.LabelByForIndex = .{};
                    var child_wctx: WalkContext = .{
                        .arena = arena,
                        .frame = child_frame,
                        .frame_id = child_frame_id,
                        .rt = rt,
                        .listener_targets = &child_listener_targets,
                        .sp = &child_sp,
                        .label_index = &child_labels,
                        .include_iframes = wctx.include_iframes,
                        .viewport_only = wctx.viewport_only,
                        .next_iframe_seq = wctx.next_iframe_seq,
                    };
                    node_children = try walkChildrenToRawNodes(
                        &child_wctx,
                        child_frame.window._document.asNode(),
                        is_hidden,
                        true,
                        0,
                        0,
                        iframe_depth + 1,
                    );
                }
            }
        }
    } else {
        const skip_leaf_text_children = is_interactive and name_info.name.len > 0 and hasOnlyTextChildren(child);
        if (!skip_leaf_text_children) {
            var sub_list: std.ArrayList(snapshot_mod.RawNode) = .empty;
            if (el.hostedShadowRoot(frame)) |shadow| {
                const shadow_kids = try walkChildrenToRawNodes(
                    wctx,
                    shadow.asNode(),
                    is_hidden,
                    in_viewport,
                    backend_id,
                    depth + 1,
                    iframe_depth,
                );
                try sub_list.appendSlice(arena, shadow_kids);
            }
            const light_kids = try walkChildrenToRawNodes(
                wctx,
                child,
                is_hidden,
                in_viewport,
                backend_id,
                depth + 1,
                iframe_depth,
            );
            try sub_list.appendSlice(arena, light_kids);
            node_children = sub_list.items;
        }
    }

    return .{
        .frame_id = frame_id,
        .backend_node_id = backend_id,
        .role = role,
        .tag_name = tag,
        .name = name_info.name,
        .label = name_info.label,
        .placeholder = placeholder_str,
        .input_type = input_type_str,
        .autocomplete = autocomplete_str,
        .value = value_str,
        .href = href_str,
        .dom_id = dom_id,
        .css_selector = css_sel,
        .child_frame_id = child_frame_id,
        .iframe_src = iframe_src,
        .hidden = is_hidden,
        .in_viewport = in_viewport,
        .interactive = is_interactive,
        .disabled = disabled,
        .checked = checked_state,
        .expanded = expanded_state,
        .children = node_children,
    };
}

fn isElementInViewport(el: *Element, frame: *lp.Frame) bool {
    const vp = frame.page.getViewport();
    const vp_w: f64 = @floatFromInt(vp.width);
    const vp_h: f64 = @floatFromInt(vp.height);
    if (vp_w <= 0 or vp_h <= 0) return true;

    const rect = el.boundingClientRectValuesForVisible(frame);
    if (rect.width <= 0 and rect.height <= 0) {
        return rect.x >= 0 and rect.x < vp_w and rect.y >= 0 and rect.y < vp_h;
    }
    const right = rect.x + rect.width;
    const bottom = rect.y + rect.height;
    return right > 0 and rect.x < vp_w and bottom > 0 and rect.y < vp_h;
}

fn inferRoleFromElement(el: *Element, is_hidden: *bool) []const u8 {
    return switch (el.getTag()) {
        .a, .area => if (el.getAttributeInterned("href") != null) "link" else "container",
        .button, .summary => "button",
        .input => blk: {
            if (el.is(Element.Html.Input)) |inp| {
                break :blk switch (inp._input_type) {
                    .hidden => {
                        is_hidden.* = true;
                        break :blk "generic";
                    },
                    .checkbox => "checkbox",
                    .radio => "radio",
                    .submit, .button, .reset, .image => "button",
                    .search => "searchbox",
                    .range => "slider",
                    .number => "spinbutton",
                    else => "textbox",
                };
            }
            break :blk "textbox";
        },
        .textarea => "textbox",
        .select => "combobox",
        .option => "option",
        .iframe => "iframe",
        .img => "image",
        .svg => "svg_root",
        .canvas => "canvas",
        .h1, .h2, .h3, .h4, .h5, .h6 => "heading",
        .li => "listitem",
        .td, .th => "cell",
        .tr => "row",
        .table => "table",
        .ul, .ol => "list",
        .nav => "navigation",
        .main => "main",
        .form => "form",
        .dialog => "dialog",
        else => "container",
    };
}

fn hasOnlyTextChildren(node: *Node) bool {
    var c = node.firstChild();
    while (c) |child| : (c = child.nextSibling()) {
        if (child._type == .element) return false;
    }
    return true;
}

fn hasDirectNonBlankTextChild(node: *Node) bool {
    var c = node.firstChild();
    while (c) |child| : (c = child.nextSibling()) {
        if (child.is(Node.CData.Text)) |text_node| {
            if (!snapshot_locator.isBlankOrFormattingOnly(text_node.asCData()._data.str())) {
                return true;
            }
        }
    }
    return false;
}

fn isLabelableControl(el: *Element) bool {
    return switch (el.getTag()) {
        .input => if (el.is(Element.Html.Input)) |inp| inp._input_type != .hidden else true,
        .textarea, .select, .button, .meter, .progress, .output => true,
        else => false,
    };
}

const ElementNameInfo = struct {
    name: []const u8,
    label: []const u8,
};

fn extractElementNameAndLabel(
    arena: Allocator,
    el: *Element,
    label_index: *Label.LabelByForIndex,
    collect_text: bool,
) Allocator.Error!ElementNameInfo {
    if (el.getAttributeSafe(.wrap("aria-labelledby"))) |labelledby| {
        const resolved = try resolveAriaLabelledBy(arena, el.asNode(), labelledby);
        if (resolved.len > 0) return .{ .name = resolved, .label = resolved };
    }

    if (el.getAttributeSafe(comptime .wrap("aria-label"))) |lbl| {
        const t = std.mem.trim(u8, lbl, " \t\r\n");
        if (t.len > 0) return .{ .name = t, .label = t };
    }

    if (isLabelableControl(el)) {
        if (el.getId()) |id_val| {
            if (id_val.len > 0) {
                if (label_index.lookup(el.asNode(), id_val, arena) catch null) |label_el| {
                    const txt = try extractLabelText(arena, label_el.asNode(), el.asNode());
                    if (txt.len > 0) return .{ .name = txt, .label = txt };
                }
            }
        }
        if (Label.findWrappingLabel(el)) |wrap_label| {
            const txt = try extractLabelText(arena, wrap_label.asNode(), el.asNode());
            if (txt.len > 0) return .{ .name = txt, .label = txt };
        }
    }

    const fallback = try extractElementName(arena, el, collect_text);
    return .{ .name = fallback, .label = "" };
}

fn resolveAriaLabelledBy(arena: Allocator, origin: *Node, attr_val: []const u8) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var it = std.mem.tokenizeAny(u8, attr_val, " \t\r\n");
    var first = true;
    while (it.next()) |id_tok| {
        const ref_el = lp.Frame.getElementByIdFromNode(origin, id_tok) orelse continue;
        var part_aw: std.Io.Writer.Allocating = .init(arena);
        ref_el.asNode().getTextContent(&part_aw.writer) catch {};
        const norm = try snapshot_locator.normalizeNameAlloc(arena, part_aw.written());
        if (norm.len == 0) continue;
        if (!first) aw.writer.writeByte(' ') catch return error.OutOfMemory;
        aw.writer.writeAll(norm) catch return error.OutOfMemory;
        first = false;
    }
    const out = aw.written();
    if (out.len == 0) return "";
    return sink_observer_mod.truncateUtf8(out, 256);
}

fn extractLabelText(arena: Allocator, label_node: *Node, control_node: *Node) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try collectLabelTextExcluding(label_node, control_node, &aw.writer, 0);
    const norm = try snapshot_locator.normalizeNameAlloc(arena, aw.written());
    if (norm.len == 0) return "";
    return sink_observer_mod.truncateUtf8(norm, 256);
}

fn collectLabelTextExcluding(parent: *Node, exclude: *Node, writer: *std.Io.Writer, depth: u32) Allocator.Error!void {
    if (depth > MAX_DOM_WALK_DEPTH) return;
    var child_opt = parent.firstChild();
    while (child_opt) |child| : (child_opt = child.nextSibling()) {
        if (child == exclude) continue;
        if (child.is(Node.CData.Text)) |text_node| {
            const txt = text_node.asCData()._data.str();
            if (txt.len > 0) {
                writer.writeAll(txt) catch return error.OutOfMemory;
                writer.writeByte(' ') catch return error.OutOfMemory;
            }
            continue;
        }
        if (child.is(Element)) |el| {
            switch (el.getTag()) {
                .script, .style, .noscript, .template, .select, .textarea, .input => continue,
                else => {},
            }
            try collectLabelTextExcluding(child, exclude, writer, depth + 1);
        }
    }
}

fn extractElementName(arena: Allocator, el: *Element, collect_text: bool) Allocator.Error![]const u8 {
    switch (el.getTag()) {
        .input => {
            if (el.is(Element.Html.Input)) |inp| {
                if (inp._input_type == .submit or inp._input_type == .button or inp._input_type == .reset) {
                    const v = std.mem.trim(u8, inp.getValue(), " \t\r\n");
                    if (v.len > 0) return v;
                }
            }
            if (el.getAttributeSafe(comptime .wrap("placeholder"))) |p| {
                const t = std.mem.trim(u8, p, " \t\r\n");
                if (t.len > 0) return t;
            }
            if (el.getAttributeSafe(comptime .wrap("title"))) |p| {
                const t = std.mem.trim(u8, p, " \t\r\n");
                if (t.len > 0) return t;
            }
            if (el.getName()) |n| {
                const t = std.mem.trim(u8, n, " \t\r\n");
                if (t.len > 0) return t;
            }
            return "";
        },
        .textarea, .select => {
            if (el.getAttributeSafe(comptime .wrap("placeholder"))) |p| {
                const t = std.mem.trim(u8, p, " \t\r\n");
                if (t.len > 0) return t;
            }
            if (el.getAttributeSafe(comptime .wrap("title"))) |p| {
                const t = std.mem.trim(u8, p, " \t\r\n");
                if (t.len > 0) return t;
            }
            if (el.getName()) |n| {
                const t = std.mem.trim(u8, n, " \t\r\n");
                if (t.len > 0) return t;
            }
            return "";
        },
        .img => {
            if (el.getAttributeSafe(comptime .wrap("alt"))) |alt| return std.mem.trim(u8, alt, " \t\r\n");
            return "";
        },
        .iframe => {
            if (el.getAttributeSafe(comptime .wrap("title"))) |t| {
                const trimmed = std.mem.trim(u8, t, " \t\r\n");
                if (trimmed.len > 0) return trimmed;
            }
            if (el.getName()) |n| {
                const trimmed = std.mem.trim(u8, n, " \t\r\n");
                if (trimmed.len > 0) return trimmed;
            }
            return "";
        },
        else => {},
    }

    if (!collect_text) return "";

    var aw: std.Io.Writer.Allocating = .init(arena);
    el.asNode().getTextContent(&aw.writer) catch {};
    const collapsed = try snapshot_locator.normalizeNameAlloc(arena, aw.written());
    if (collapsed.len > 0) {
        return sink_observer_mod.truncateUtf8(collapsed, 256);
    }
    if (el.getAttributeSafe(comptime .wrap("title"))) |t| {
        return std.mem.trim(u8, t, " \t\r\n");
    }
    return "";
}

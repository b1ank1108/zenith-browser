const std = @import("std");
const Allocator = std.mem.Allocator;

const locator = @import("snapshot_locator.zig");

pub const CheckedState = enum {
    unchecked,
    checked,
    mixed,
};

/// Input node fed from Lightpanda's DOM/Frame walker (`rpc_snapshot.zig`) or tests.
/// All slices are borrowed during `compactAndSerialize`.
pub const RawNode = struct {
    /// Owning frame identifier (e.g. `"main"`, `"f1"`, `"f2"`).
    /// When empty on a descendant of an `iframe`, inherits the iframe's `child_frame_id`.
    frame_id: []const u8 = "",
    /// Renderer/frame-local backend node ID (may repeat across different frames).
    backend_node_id: u64 = 0,
    /// Semantic/AX role (e.g. `"root"`, `"container"`, `"text"`, `"iframe"`,
    /// `"button"`, `"link"`, `"textbox"`, `"combobox"`, `"checkbox"`, `"radio"`,
    /// `"heading"`, `"listitem"`, `"cell"`, `"image"`, `"svg_root"`, `"canvas"`).
    role: []const u8,
    /// Optional lowercase HTML tag name (e.g. `"button"`, `"input"`, `"a"`, `"div"`, `"iframe"`),
    /// used for element-type consistency validation on locators.
    tag_name: []const u8 = "",
    /// Accessible name for elements, or verbatim text payload for text nodes.
    name: []const u8 = "",
    /// Associated label text (from `aria-labelledby`, `aria-label`, `<label for>`, or wrapping `<label>`).
    label: []const u8 = "",
    placeholder: []const u8 = "",
    /// Optional HTML `<input type="...">` type string (e.g. `"password"`, `"email"`, `"date"`).
    input_type: []const u8 = "",
    /// Optional HTML `autocomplete` attribute (checked for sensitive autofill tokens).
    autocomplete: []const u8 = "",
    /// Optional current value (inputs/selects) or auxiliary metadata.
    value: []const u8 = "",
    /// Optional resolved or raw href (links).
    href: []const u8 = "",
    /// Optional HTML `id` attribute (candidate for `loc=id:<id>`).
    dom_id: []const u8 = "",
    /// Optional caller-provided CSS selector candidate (from `SelectorPath`).
    css_selector: []const u8 = "",
    /// For `iframe` nodes: identifier of the embedded child frame (e.g. `"f1"`).
    child_frame_id: []const u8 = "",
    /// For `iframe` nodes: current URL of the embedded frame.
    iframe_src: []const u8 = "",
    /// Hidden/non-rendered nodes are omitted from compacted output and refs,
    /// yet still indexed for stable-locator uniqueness validation.
    hidden: bool = false,
    /// True when the node's box intersects the active viewport (used when `SnapshotOptions.viewport_only` is true).
    in_viewport: bool = true,
    /// True if this node is directly actionable / ref-bearing.
    interactive: bool = false,
    disabled: bool = false,
    checked: ?CheckedState = null,
    expanded: ?bool = null,
    children: []const RawNode = &.{},
};

pub const VerificationVerdict = enum {
    unique_match,
    no_match,
    ambiguous,
    wrong_node,
};

/// Optional live-DOM verification callback (e.g. wired by `rpc_snapshot.zig` to
/// confirm a candidate locator resolves uniquely to the exact DOM node).
pub const ExternalVerifier = struct {
    ctx: *anyopaque,
    verifyFn: *const fn (
        ctx: *anyopaque,
        frame_id: []const u8,
        backend_node_id: u64,
        locator: []const u8,
    ) VerificationVerdict,

    pub fn verify(
        self: ExternalVerifier,
        frame_id: []const u8,
        backend_node_id: u64,
        candidate: []const u8,
    ) VerificationVerdict {
        return self.verifyFn(self.ctx, frame_id, backend_node_id, candidate);
    }
};

pub const SnapshotOptions = struct {
    interactive_only: bool = false,
    include_iframes: bool = true,
    viewport_only: bool = false,
    /// Maximum byte size of `content`. `0` disables truncation.
    max_bytes: usize = 65536,
    url: []const u8 = "",
    title: []const u8 = "",
    /// Snapshot generation counter (incremented per navigation/snapshot to detect stale refs).
    generation: u64 = 1,
    verifier: ?ExternalVerifier = null,
};

/// A globally unique ref entry aligned with `PROTOCOL.md` `Zenith.snapshot`.
pub const SnapshotRef = struct {
    /// Formatted ref handle, e.g. `"@1"`, `"@2"`.
    ref: []const u8,
    /// Numeric 1-based ref identifier matching `ref`.
    ref_id: u64,
    frame_id: []const u8,
    backend_node_id: u64,
    role: []const u8,
    name: []const u8,
    /// Empty string when no uniquely verified stable locator exists.
    /// Never contains `"loc=unstable"` or `"loc=ambiguous"`.
    stable_locator: []const u8,
    /// Auxiliary metadata for offline/in-memory target resolution and checks.
    dom_id: []const u8 = "",
    href: []const u8 = "",
    label: []const u8 = "",
    placeholder: []const u8 = "",
    input_type: []const u8 = "",
    value: []const u8 = "",
    disabled: bool = false,

    pub fn deinit(self: *const SnapshotRef, allocator: Allocator) void {
        allocator.free(self.ref);
        allocator.free(self.frame_id);
        allocator.free(self.role);
        allocator.free(self.name);
        allocator.free(self.stable_locator);
        allocator.free(self.dom_id);
        allocator.free(self.href);
        allocator.free(self.label);
        allocator.free(self.placeholder);
        allocator.free(self.input_type);
        allocator.free(self.value);
    }
};

pub const ResolveContext = struct {
    page_navigating: bool = false,
    frame_not_ready: bool = false,
    /// Current live page generation; if different from `SnapshotResult.generation`,
    /// any `@N` ref lookup fails permanently with `.stale_ref`.
    current_generation: ?u64 = null,
    allow_disabled: bool = false,
};

pub const ResolveOutcome = union(enum) {
    matched: SnapshotRef,
    /// Selector is syntactically valid (e.g. `loc=css:...`, `xpath=...`, raw CSS)
    /// and must be resolved against the live DOM by the caller.
    needs_dom_query: locator.TargetSpec,
    failed: locator.TargetFailure,

    pub fn deinit(self: *const ResolveOutcome, allocator: Allocator) void {
        switch (self.*) {
            .needs_dom_query => |spec| spec.deinit(allocator),
            else => {},
        }
    }
};

pub const DiffEntry = struct {
    frame_id: []const u8,
    backend_node_id: u64,
    role: []const u8,
    name: []const u8,
    stable_locator: []const u8,
    line: []const u8,
    semantic_line: []const u8,

    pub fn deinit(self: *const DiffEntry, allocator: Allocator) void {
        allocator.free(self.frame_id);
        allocator.free(self.role);
        allocator.free(self.name);
        allocator.free(self.stable_locator);
        allocator.free(self.line);
        allocator.free(self.semantic_line);
    }
};

pub const SnapshotDiff = struct {
    fallback_full: bool,
    content: []const u8,
    added: usize,
    changed: usize,
    removed: usize,

    pub fn hasChanges(self: *const SnapshotDiff) bool {
        return self.fallback_full or self.added > 0 or self.changed > 0 or self.removed > 0;
    }

    pub fn deinit(self: *SnapshotDiff, allocator: Allocator) void {
        allocator.free(self.content);
    }

    pub fn writeJson(self: *const SnapshotDiff, writer: *std.Io.Writer) !void {
        var jws: std.json.Stringify = .{ .writer = writer };
        try jws.beginObject();
        try jws.objectField("fallback_full");
        try jws.write(self.fallback_full);
        try jws.objectField("content");
        try locator.writeSafeJsonString(&jws, self.content);
        try jws.objectField("added");
        try jws.write(self.added);
        try jws.objectField("changed");
        try jws.write(self.changed);
        try jws.objectField("removed");
        try jws.write(self.removed);
        try jws.endObject();
    }

    pub fn toJsonAlloc(self: *const SnapshotDiff, allocator: Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        try self.writeJson(&aw.writer);
        return try aw.toOwnedSlice();
    }
};

pub const SnapshotResult = struct {
    url: []const u8,
    title: []const u8,
    content: []const u8,
    refs: []SnapshotRef,
    /// Non-interactive visible text/heading nodes kept for `loc=text:` fallback (not serialized to JSON).
    text_entries: []SnapshotRef = &.{},
    /// Semantic lines kept for `diffFrom` (not serialized to JSON).
    diff_entries: []DiffEntry = &.{},
    generation: u64,
    truncated: bool,
    omitted_lines: usize,

    pub fn deinit(self: *SnapshotResult, allocator: Allocator) void {
        allocator.free(self.url);
        allocator.free(self.title);
        allocator.free(self.content);
        for (self.refs) |*r| r.deinit(allocator);
        allocator.free(self.refs);
        for (self.text_entries) |*t| t.deinit(allocator);
        if (self.text_entries.len > 0) allocator.free(self.text_entries);
        for (self.diff_entries) |*d| d.deinit(allocator);
        if (self.diff_entries.len > 0) allocator.free(self.diff_entries);
    }

    /// Compute compact incremental diff (`+`/`~`/`-`) from `prev` to `self`.
    /// Falls back to full compact snapshot when URL changes or >50% nodes churn.
    pub fn diffFrom(
        self: *const SnapshotResult,
        prev: *const SnapshotResult,
        allocator: Allocator,
    ) Allocator.Error!SnapshotDiff {
        if (!std.mem.eql(u8, prev.url, self.url)) {
            return .{
                .fallback_full = true,
                .content = try allocator.dupe(u8, self.content),
                .added = self.diff_entries.len,
                .changed = 0,
                .removed = prev.diff_entries.len,
            };
        }

        const prev_items = prev.diff_entries;
        const curr_items = self.diff_entries;
        if (prev_items.len == 0 and curr_items.len == 0) {
            return .{
                .fallback_full = false,
                .content = try allocator.dupe(u8, ""),
                .added = 0,
                .changed = 0,
                .removed = 0,
            };
        }
        if (prev_items.len == 0) {
            return .{
                .fallback_full = true,
                .content = try allocator.dupe(u8, self.content),
                .added = curr_items.len,
                .changed = 0,
                .removed = 0,
            };
        }

        var arena_inst = std.heap.ArenaAllocator.init(allocator);
        defer arena_inst.deinit();
        const arena = arena_inst.allocator();

        const prev_matched = try arena.alloc(bool, prev_items.len);
        @memset(prev_matched, false);

        const CurrState = enum { added, unchanged, changed };
        const curr_state = try arena.alloc(CurrState, curr_items.len);
        @memset(curr_state, .added);

        var by_id: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        for (prev_items, 0..) |item, idx| {
            if (item.backend_node_id == 0) continue;
            const key = try std.fmt.allocPrint(arena, "{s}\x00{d}\x00{s}", .{ item.frame_id, item.backend_node_id, item.role });
            try appendIndexBucket(arena, &by_id, key, idx);
        }
        for (curr_items, 0..) |item, ci| {
            if (item.backend_node_id == 0) continue;
            const key = try std.fmt.allocPrint(arena, "{s}\x00{d}\x00{s}", .{ item.frame_id, item.backend_node_id, item.role });
            if (claimNextUnmatched(&by_id, key, prev_matched)) |pi| {
                curr_state[ci] = if (std.mem.eql(u8, prev_items[pi].semantic_line, item.semantic_line)) .unchanged else .changed;
            }
        }

        var by_loc: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        for (prev_items, 0..) |item, idx| {
            if (!prev_matched[idx] and item.stable_locator.len > 0) try appendIndexBucket(arena, &by_loc, item.stable_locator, idx);
        }
        for (curr_items, 0..) |item, ci| {
            if (curr_state[ci] != .added or item.stable_locator.len == 0) continue;
            if (claimNextUnmatched(&by_loc, item.stable_locator, prev_matched)) |pi| {
                curr_state[ci] = if (std.mem.eql(u8, prev_items[pi].semantic_line, item.semantic_line)) .unchanged else .changed;
            }
        }

        var by_sem: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        for (prev_items, 0..) |item, idx| {
            if (!prev_matched[idx]) try appendIndexBucket(arena, &by_sem, item.semantic_line, idx);
        }
        for (curr_items, 0..) |item, ci| {
            if (curr_state[ci] == .added and claimNextUnmatched(&by_sem, item.semantic_line, prev_matched) != null) {
                curr_state[ci] = .unchanged;
            }
        }

        var by_rn: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
        for (prev_items, 0..) |item, idx| {
            if (prev_matched[idx] or locator.isTextRole(item.role)) continue;
            if (!locator.isRootRole(item.role) and item.name.len == 0) continue;
            try appendIndexBucket(arena, &by_rn, try makeCompositeKey3(arena, item.frame_id, item.role, item.name), idx);
        }
        for (curr_items, 0..) |item, ci| {
            if (curr_state[ci] != .added or locator.isTextRole(item.role)) continue;
            if (!locator.isRootRole(item.role) and item.name.len == 0) continue;
            if (claimNextUnmatched(&by_rn, try makeCompositeKey3(arena, item.frame_id, item.role, item.name), prev_matched) != null) {
                curr_state[ci] = .changed;
            }
        }

        var unchanged: usize = 0;
        var changed: usize = 0;
        var added: usize = 0;
        for (curr_state) |st| switch (st) {
            .unchanged => unchanged += 1,
            .changed => changed += 1,
            .added => added += 1,
        };
        var removed: usize = 0;
        for (prev_matched) |matched| {
            if (!matched) removed += 1;
        }

        const denom = @max(prev_items.len, curr_items.len);
        const churn = denom -| unchanged;
        if (denom > 0 and churn * 2 > denom) {
            return .{
                .fallback_full = true,
                .content = try allocator.dupe(u8, self.content),
                .added = added,
                .changed = changed,
                .removed = removed,
            };
        }

        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();

        for (prev_items, 0..) |item, pi| {
            if (!prev_matched[pi]) try writeDiffLine(&aw.writer, "- ", item.line);
        }
        for (curr_items, 0..) |item, ci| {
            switch (curr_state[ci]) {
                .unchanged => {},
                .changed => try writeDiffLine(&aw.writer, "~ ", item.line),
                .added => try writeDiffLine(&aw.writer, "+ ", item.line),
            }
        }

        return .{
            .fallback_full = false,
            .content = try aw.toOwnedSlice(),
            .added = added,
            .changed = changed,
            .removed = removed,
        };
    }

    pub fn findRefById(self: *const SnapshotResult, ref_id: u64) ?SnapshotRef {
        for (self.refs) |r| {
            if (r.ref_id == ref_id) return r;
        }
        return null;
    }

    /// Resolve a target string (`@N`, `loc=...`, `xpath=...`, raw CSS, optional `>> nth=k`) against
    /// this snapshot's ref table with strict `transient`/`permanent` error layering.
    pub fn resolveTarget(
        self: *const SnapshotResult,
        allocator: Allocator,
        raw_target: []const u8,
        ctx: ResolveContext,
    ) Allocator.Error!ResolveOutcome {
        if (ctx.page_navigating) {
            return .{ .failed = .{
                .kind = .transient,
                .code = .page_navigating,
                .message = "page navigation in progress; wait and retry",
            } };
        }
        if (ctx.frame_not_ready) {
            return .{ .failed = .{
                .kind = .transient,
                .code = .frame_not_ready,
                .message = "target frame is not ready yet; wait and retry",
            } };
        }

        const parsed = locator.parseTargetSpec(allocator, raw_target) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .failed = .{
                .kind = .permanent,
                .code = .invalid_selector,
                .message = locator.targetParseErrorMessage(err),
            } },
        };

        const unwrapped = parsed.unwrapNth();
        switch (unwrapped.base) {
            .loc_css, .xpath, .raw_css => {
                return .{ .needs_dom_query = parsed };
            },
            else => {},
        }
        defer parsed.deinit(allocator);

        var scratch_inst = std.heap.ArenaAllocator.init(allocator);
        defer scratch_inst.deinit();
        const scratch = scratch_inst.allocator();

        switch (unwrapped.base) {
            .ref => |ref_id| {
                if (ctx.current_generation) |gen| {
                    if (gen != self.generation) {
                        return .{ .failed = .{
                            .kind = .permanent,
                            .code = .stale_ref,
                            .message = "snapshot ref expired after page navigation; capture a fresh snapshot",
                        } };
                    }
                }
                const found = self.findRefById(ref_id) orelse {
                    return .{ .failed = .{
                        .kind = .permanent,
                        .code = .ref_not_found,
                        .message = "snapshot ref does not exist in current snapshot; capture a fresh snapshot",
                    } };
                };
                if (found.disabled and !ctx.allow_disabled) {
                    return .{ .failed = .{
                        .kind = .permanent,
                        .code = .element_not_interactable,
                        .message = "target element is disabled and not interactable",
                    } };
                }
                return .{ .matched = found };
            },
            .loc_id => |id_val| {
                var matches: std.ArrayList(SnapshotRef) = .empty;
                for (self.refs) |r| {
                    if (r.dom_id.len > 0 and std.mem.eql(u8, r.dom_id, id_val)) {
                        try matches.append(scratch, r);
                    }
                }
                return selectMatch(matches.items, unwrapped.index, ctx.allow_disabled);
            },
            .loc_role => |role_loc| {
                var matches: std.ArrayList(SnapshotRef) = .empty;
                for (self.refs) |r| {
                    if (!std.ascii.eqlIgnoreCase(r.role, role_loc.role)) continue;
                    if (role_loc.name) |wanted_name| {
                        if (role_loc.substring) {
                            if (std.mem.find(u8, r.name, wanted_name) == null) continue;
                        } else {
                            if (!locator.normalizedNameEql(r.name, wanted_name)) continue;
                        }
                    }
                    try matches.append(scratch, r);
                }
                return selectMatch(matches.items, unwrapped.index, ctx.allow_disabled);
            },
            .loc_href => |href_val| {
                var matches: std.ArrayList(SnapshotRef) = .empty;
                for (self.refs) |r| {
                    if (r.href.len > 0 and std.mem.eql(u8, r.href, href_val)) {
                        try matches.append(scratch, r);
                    }
                }
                return selectMatch(matches.items, unwrapped.index, ctx.allow_disabled);
            },
            .loc_text => |wanted| {
                return resolveTextBestMatch(scratch, self.refs, self.text_entries, wanted, unwrapped.index, ctx.allow_disabled);
            },
            .loc_label => |wanted| {
                return resolveFieldBestMatch(scratch, self.refs, .label, wanted, unwrapped.index, ctx.allow_disabled);
            },
            .loc_placeholder => |wanted| {
                return resolveFieldBestMatch(scratch, self.refs, .placeholder, wanted, unwrapped.index, ctx.allow_disabled);
            },
            .loc_css, .xpath, .raw_css, .nth => unreachable,
        }
    }

    /// Serialize `SnapshotResult` into JSON matching `PROTOCOL.md` Section 9 (`Zenith.snapshot`).
    pub fn writeJson(self: *const SnapshotResult, writer: *std.Io.Writer) !void {
        var jws: std.json.Stringify = .{ .writer = writer };
        try jws.beginObject();
        try jws.objectField("url");
        try locator.writeSafeJsonString(&jws, self.url);
        try jws.objectField("title");
        try locator.writeSafeJsonString(&jws, self.title);
        try jws.objectField("content");
        try locator.writeSafeJsonString(&jws, self.content);
        try jws.objectField("refs");
        try jws.beginArray();
        for (self.refs) |*r| {
            try jws.beginObject();
            try jws.objectField("ref");
            try locator.writeSafeJsonString(&jws, r.ref);
            try jws.objectField("frame_id");
            try locator.writeSafeJsonString(&jws, r.frame_id);
            try jws.objectField("backend_node_id");
            try jws.write(r.backend_node_id);
            try jws.objectField("role");
            try locator.writeSafeJsonString(&jws, r.role);
            try jws.objectField("name");
            try locator.writeSafeJsonString(&jws, r.name);
            try jws.objectField("stable_locator");
            try locator.writeSafeJsonString(&jws, r.stable_locator);
            try jws.endObject();
        }
        try jws.endArray();
        try jws.endObject();
    }

    pub fn toJsonAlloc(self: *const SnapshotResult, allocator: Allocator) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        try self.writeJson(&aw.writer);
        return try aw.toOwnedSlice();
    }
};

fn selectMatch(matches: []const SnapshotRef, nth: ?usize, allow_disabled: bool) ResolveOutcome {
    if (matches.len == 0) {
        return .{ .failed = .{
            .kind = .transient,
            .code = .element_not_found_yet,
            .message = "locator did not match any visible element yet; wait and retry",
        } };
    }
    const chosen: SnapshotRef = if (nth) |idx| blk: {
        if (idx >= matches.len) {
            return .{ .failed = .{
                .kind = .transient,
                .code = .element_not_found_yet,
                .message = "nth index exceeds currently matched elements; wait and retry",
            } };
        }
        break :blk matches[idx];
    } else blk: {
        if (matches.len > 1) {
            return .{ .failed = .{
                .kind = .permanent,
                .code = .ambiguous_match,
                .message = "locator matched multiple elements; re-snapshot and use a @N ref, unique locator, or >> nth=k",
            } };
        }
        break :blk matches[0];
    };

    if (chosen.disabled and !allow_disabled) {
        return .{ .failed = .{
            .kind = .permanent,
            .code = .element_not_interactable,
            .message = "matched element is disabled and not interactable",
        } };
    }
    return .{ .matched = chosen };
}

const TextField = enum { name, label, placeholder };

const RankedMatch = struct {
    ref: SnapshotRef,
    norm_len: usize,
};

fn collectRankedMatches(
    arena: Allocator,
    pool: []const SnapshotRef,
    field: TextField,
    wanted_norm: []const u8,
) Allocator.Error!struct {
    exact_cs: []const SnapshotRef,
    exact_ci: []const SnapshotRef,
    sub_ci: []const RankedMatch,
} {
    var exact_cs: std.ArrayList(SnapshotRef) = .empty;
    var exact_ci: std.ArrayList(SnapshotRef) = .empty;
    var sub_ci: std.ArrayList(RankedMatch) = .empty;

    for (pool) |r| {
        const raw_val = switch (field) {
            .name => r.name,
            .label => r.label,
            .placeholder => r.placeholder,
        };
        if (locator.isBlankOrFormattingOnly(raw_val)) continue;
        const norm = try locator.normalizeNameAlloc(arena, raw_val);
        if (norm.len == 0) continue;

        if (std.mem.eql(u8, norm, wanted_norm)) {
            try exact_cs.append(arena, r);
            try exact_ci.append(arena, r);
            try sub_ci.append(arena, .{ .ref = r, .norm_len = norm.len });
        } else if (std.ascii.eqlIgnoreCase(norm, wanted_norm)) {
            try exact_ci.append(arena, r);
            try sub_ci.append(arena, .{ .ref = r, .norm_len = norm.len });
        } else if (std.ascii.findIgnoreCase(norm, wanted_norm) != null) {
            try sub_ci.append(arena, .{ .ref = r, .norm_len = norm.len });
        }
    }

    return .{
        .exact_cs = exact_cs.items,
        .exact_ci = exact_ci.items,
        .sub_ci = sub_ci.items,
    };
}

fn selectShortestOrNth(arena: Allocator, ranked: []const RankedMatch, nth: ?usize, allow_disabled: bool) Allocator.Error!ResolveOutcome {
    if (ranked.len == 0) return selectMatch(&.{}, nth, allow_disabled);

    if (nth != null) {
        var flat: std.ArrayList(SnapshotRef) = .empty;
        for (ranked) |item| try flat.append(arena, item.ref);
        return selectMatch(flat.items, nth, allow_disabled);
    }

    var min_len: usize = std.math.maxInt(usize);
    for (ranked) |item| {
        if (item.norm_len < min_len) min_len = item.norm_len;
    }
    var best: std.ArrayList(SnapshotRef) = .empty;
    for (ranked) |item| {
        if (item.norm_len == min_len) try best.append(arena, item.ref);
    }
    return selectMatch(best.items, null, allow_disabled);
}

fn resolveFieldBestMatch(
    arena: Allocator,
    pool: []const SnapshotRef,
    field: TextField,
    wanted: []const u8,
    nth: ?usize,
    allow_disabled: bool,
) Allocator.Error!ResolveOutcome {
    const wanted_norm = try locator.normalizeNameAlloc(arena, wanted);
    if (wanted_norm.len == 0) return selectMatch(&.{}, nth, allow_disabled);

    const m = try collectRankedMatches(arena, pool, field, wanted_norm);
    if (m.exact_cs.len > 0) return selectMatch(m.exact_cs, nth, allow_disabled);
    if (m.exact_ci.len > 0) return selectMatch(m.exact_ci, nth, allow_disabled);
    return selectShortestOrNth(arena, m.sub_ci, nth, allow_disabled);
}

fn resolveTextBestMatch(
    arena: Allocator,
    refs: []const SnapshotRef,
    text_entries: []const SnapshotRef,
    wanted: []const u8,
    nth: ?usize,
    allow_disabled: bool,
) Allocator.Error!ResolveOutcome {
    const wanted_norm = try locator.normalizeNameAlloc(arena, wanted);
    if (wanted_norm.len == 0) return selectMatch(&.{}, nth, allow_disabled);

    const ref_m = try collectRankedMatches(arena, refs, .name, wanted_norm);
    if (ref_m.exact_cs.len > 0) return selectMatch(ref_m.exact_cs, nth, allow_disabled);
    if (ref_m.exact_ci.len > 0) return selectMatch(ref_m.exact_ci, nth, allow_disabled);

    const txt_m = try collectRankedMatches(arena, text_entries, .name, wanted_norm);
    if (txt_m.exact_cs.len > 0) return selectMatch(txt_m.exact_cs, nth, allow_disabled);
    if (txt_m.exact_ci.len > 0) return selectMatch(txt_m.exact_ci, nth, allow_disabled);

    if (ref_m.sub_ci.len > 0) return selectShortestOrNth(arena, ref_m.sub_ci, nth, allow_disabled);
    return selectShortestOrNth(arena, txt_m.sub_ci, nth, allow_disabled);
}

pub const isSensitiveInput = locator.isSensitiveInput;

fn writeDiffLine(writer: *std.Io.Writer, prefix: []const u8, line: []const u8) Allocator.Error!void {
    writer.writeAll(prefix) catch return error.OutOfMemory;
    writer.writeAll(line) catch return error.OutOfMemory;
    writer.writeByte('\n') catch return error.OutOfMemory;
}

fn dupeNonEmpty(allocator: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (s.len == 0) return "";
    return try allocator.dupe(u8, s);
}

fn effectiveNodeName(node: *const RawNode) []const u8 {
    if (!locator.isBlankOrFormattingOnly(node.name)) return node.name;
    if (!locator.isBlankOrFormattingOnly(node.label)) return node.label;
    return node.name;
}

fn displayNodeValue(node: *const RawNode) []const u8 {
    if (node.value.len == 0) return "";
    if (isSensitiveInput(node.input_type, node.autocomplete)) return "***";
    return node.value;
}

// ── Uniqueness Index (Full-Tree Pre-Pass Including Hidden Nodes) ─────────────

const NodeIdentity = struct {
    frame_id: []const u8,
    backend_node_id: u64,
};

const Occurrence = struct {
    count: usize = 0,
    first: NodeIdentity = .{ .frame_id = "", .backend_node_id = 0 },

    fn record(self: *Occurrence, ident: NodeIdentity) void {
        if (self.count == 0) {
            self.first = ident;
        }
        self.count += 1;
    }

    fn isUniqueFor(self: Occurrence, ident: NodeIdentity) bool {
        return self.count == 1 and
            self.first.backend_node_id == ident.backend_node_id and
            std.mem.eql(u8, self.first.frame_id, ident.frame_id);
    }
};

const UniquenessIndex = struct {
    arena: Allocator,
    id_per_frame: std.StringHashMapUnmanaged(Occurrence) = .empty,
    id_global: std.StringHashMapUnmanaged(Occurrence) = .empty,
    role_name_per_frame: std.StringHashMapUnmanaged(Occurrence) = .empty,
    role_name_global: std.StringHashMapUnmanaged(Occurrence) = .empty,
    css_per_frame: std.StringHashMapUnmanaged(Occurrence) = .empty,
    css_global: std.StringHashMapUnmanaged(Occurrence) = .empty,

    fn init(arena: Allocator) UniquenessIndex {
        return .{ .arena = arena };
    }

    fn indexTree(self: *UniquenessIndex, node: *const RawNode, inherited_frame: []const u8, include_iframes: bool) Allocator.Error!void {
        const frame_id = effectiveFrameId(node, inherited_frame);
        const ident: NodeIdentity = .{
            .frame_id = frame_id,
            .backend_node_id = node.backend_node_id,
        };

        if (node.dom_id.len > 0) {
            try self.recordKey(&self.id_global, node.dom_id, ident);
            const fk = try makeCompositeKey2(self.arena, frame_id, node.dom_id);
            try self.recordKey(&self.id_per_frame, fk, ident);
        }

        const eff_name = effectiveNodeName(node);
        if (!locator.isNonLocatableRole(node.role) and !locator.isBlankOrFormattingOnly(eff_name)) {
            const role_lower = try std.ascii.allocLowerString(self.arena, node.role);
            const norm_name = try locator.normalizeNameAlloc(self.arena, eff_name);
            const gk = try makeCompositeKey2(self.arena, role_lower, norm_name);
            try self.recordKey(&self.role_name_global, gk, ident);
            const fk = try makeCompositeKey3(self.arena, frame_id, role_lower, norm_name);
            try self.recordKey(&self.role_name_per_frame, fk, ident);
        }

        if (node.css_selector.len > 0) {
            try self.recordKey(&self.css_global, node.css_selector, ident);
            const fk = try makeCompositeKey2(self.arena, frame_id, node.css_selector);
            try self.recordKey(&self.css_per_frame, fk, ident);
        }

        if (locator.isIframeRole(node.role) and !include_iframes) return;
        const child_frame = if (locator.isIframeRole(node.role) and node.child_frame_id.len > 0)
            node.child_frame_id
        else
            frame_id;

        for (node.children) |*child| {
            try self.indexTree(child, child_frame, include_iframes);
        }
    }

    fn recordKey(self: *UniquenessIndex, map: *std.StringHashMapUnmanaged(Occurrence), key: []const u8, ident: NodeIdentity) Allocator.Error!void {
        const gop = try map.getOrPut(self.arena, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        }
        gop.value_ptr.record(ident);
    }

    /// Generate a verified stable locator with priority:
    ///   1. `loc=id:<id>`
    ///   2. `loc=role:<role>[name="<escaped>"]`
    ///   3. `loc=css:<css_selector>` (when caller supplied one)
    /// Returns `""` whenever uniqueness or node-identity/type consistency cannot
    /// be proven. Never emits `loc=unstable` or `loc=ambiguous`.
    fn buildStableLocator(
        self: *const UniquenessIndex,
        allocator: Allocator,
        node: *const RawNode,
        frame_id: []const u8,
        verifier: ?ExternalVerifier,
    ) Allocator.Error![]u8 {
        const ident: NodeIdentity = .{
            .frame_id = frame_id,
            .backend_node_id = node.backend_node_id,
        };

        // Candidate 1: loc=id:<id>
        if (locator.isValidIdToken(node.dom_id)) {
            const fk = try makeCompositeKey2(self.arena, frame_id, node.dom_id);
            const frame_ok = if (self.id_per_frame.get(fk)) |occ| occ.isUniqueFor(ident) else false;
            const global_ok = if (self.id_global.get(node.dom_id)) |occ| occ.isUniqueFor(ident) else false;
            if (frame_ok and global_ok) {
                const candidate = try std.fmt.allocPrint(allocator, "loc=id:{s}", .{node.dom_id});
                if (verifyExternal(verifier, frame_id, node.backend_node_id, candidate)) {
                    return candidate;
                }
                allocator.free(candidate);
            }
        }

        // Candidate 2: loc=role:<role>[name="<escaped>"]
        const eff_name = effectiveNodeName(node);
        if (!locator.isNonLocatableRole(node.role) and
            locator.isValidRoleToken(node.role) and
            !locator.isBlankOrFormattingOnly(eff_name) and
            locator.isRoleTagCompatible(node.role, node.tag_name))
        {
            const role_lower = try std.ascii.allocLowerString(self.arena, node.role);
            const norm_name = try locator.normalizeNameAlloc(self.arena, eff_name);
            const gk = try makeCompositeKey2(self.arena, role_lower, norm_name);
            const fk = try makeCompositeKey3(self.arena, frame_id, role_lower, norm_name);
            const frame_ok = if (self.role_name_per_frame.get(fk)) |occ| occ.isUniqueFor(ident) else false;
            const global_ok = if (self.role_name_global.get(gk)) |occ| occ.isUniqueFor(ident) else false;
            if (frame_ok and global_ok) {
                var aw: std.Io.Writer.Allocating = .init(allocator);
                errdefer aw.deinit();
                aw.writer.writeAll("loc=role:") catch return error.OutOfMemory;
                aw.writer.writeAll(role_lower) catch return error.OutOfMemory;
                aw.writer.writeAll("[name=\"") catch return error.OutOfMemory;
                locator.writeEscapedQuoted(&aw.writer, norm_name) catch return error.OutOfMemory;
                aw.writer.writeAll("\"]") catch return error.OutOfMemory;
                const candidate = try aw.toOwnedSlice();
                if (verifyExternal(verifier, frame_id, node.backend_node_id, candidate)) {
                    return candidate;
                }
                allocator.free(candidate);
            }
        }

        // Candidate 3: loc=css:<css_selector> (only when caller provided a selector)
        if (node.css_selector.len > 0 and locator.isCssSelectorCompatibleWithTag(node.css_selector, node.tag_name)) {
            const fk = try makeCompositeKey2(self.arena, frame_id, node.css_selector);
            const frame_ok = if (self.css_per_frame.get(fk)) |occ| occ.isUniqueFor(ident) else false;
            const global_ok = if (self.css_global.get(node.css_selector)) |occ| occ.isUniqueFor(ident) else false;
            if (frame_ok and global_ok) {
                const candidate = try std.fmt.allocPrint(allocator, "loc=css:{s}", .{node.css_selector});
                if (verifyExternal(verifier, frame_id, node.backend_node_id, candidate)) {
                    return candidate;
                }
                allocator.free(candidate);
            }
        }

        return try allocator.dupe(u8, "");
    }
};

fn verifyExternal(verifier: ?ExternalVerifier, frame_id: []const u8, backend_node_id: u64, candidate: []const u8) bool {
    const v = verifier orelse return true;
    return v.verify(frame_id, backend_node_id, candidate) == .unique_match;
}

fn appendIndexBucket(
    arena: Allocator,
    map: *std.StringHashMapUnmanaged(std.ArrayList(usize)),
    key: []const u8,
    idx: usize,
) Allocator.Error!void {
    const gop = try map.getOrPut(arena, key);
    if (!gop.found_existing) {
        gop.value_ptr.* = .empty;
    }
    try gop.value_ptr.append(arena, idx);
}

fn claimNextUnmatched(
    map: *const std.StringHashMapUnmanaged(std.ArrayList(usize)),
    key: []const u8,
    prev_matched: []bool,
) ?usize {
    const list = map.get(key) orelse return null;
    for (list.items) |idx| {
        if (!prev_matched[idx]) {
            prev_matched[idx] = true;
            return idx;
        }
    }
    return null;
}

fn makeCompositeKey2(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error![]u8 {
    var out = try arena.alloc(u8, a.len + 1 + b.len);
    @memcpy(out[0..a.len], a);
    out[a.len] = 0;
    @memcpy(out[a.len + 1 ..], b);
    return out;
}

fn makeCompositeKey3(arena: Allocator, a: []const u8, b: []const u8, c: []const u8) Allocator.Error![]u8 {
    var out = try arena.alloc(u8, a.len + 1 + b.len + 1 + c.len);
    @memcpy(out[0..a.len], a);
    out[a.len] = 0;
    @memcpy(out[a.len + 1 .. a.len + 1 + b.len], b);
    out[a.len + 1 + b.len] = 0;
    @memcpy(out[a.len + 1 + b.len + 1 ..], c);
    return out;
}

fn effectiveFrameId(node: *const RawNode, inherited_frame: []const u8) []const u8 {
    if (node.frame_id.len > 0) return node.frame_id;
    if (inherited_frame.len > 0) return inherited_frame;
    return "main";
}

// ── Tree Compaction & Serialization ──────────────────────────────────────────

const CompactNode = struct {
    raw: *const RawNode,
    frame_id: []const u8,
    children: []*CompactNode,
};

fn isRefWorthy(node: *const RawNode) bool {
    return node.interactive or locator.isInteractiveRole(node.role);
}

fn isUnnamedCollapsibleContainer(node: *const RawNode) bool {
    if (!locator.isContainerRole(node.role)) return false;
    if (node.interactive) return false;
    if (!locator.isBlankOrFormattingOnly(node.name)) return false;
    if (node.value.len > 0) return false;
    if (node.checked != null or node.expanded != null) return false;
    return true;
}

const SYNTHETIC_GROUP_CONTAINER: RawNode = .{ .role = "container" };

/// Bottom-up compaction implementing the ego-lite compact snapshot rules:
/// 1. Omit hidden nodes and empty/whitespace/NBSP/zero-width-only text nodes.
/// 2. Omit unnamed containers with 0 remaining children.
/// 3. Replace unnamed containers with 1 remaining child by that child.
/// 4. Keep unnamed containers with >= 2 children (preserves sibling grouping),
///    and keep all named, ref-bearing, and semantic nodes (`image`, `svg_root`,
///    `canvas`, `iframe`, `root`, `listitem`, `cell`, `heading`, controls, ...).
/// 5. Never modify or discard non-empty text; preserve document order and
///    iframe boundaries.
fn compactNode(
    arena: Allocator,
    node: *const RawNode,
    inherited_frame: []const u8,
    opts: SnapshotOptions,
) Allocator.Error!?*CompactNode {
    if (node.hidden) return null;

    const frame_id = effectiveFrameId(node, inherited_frame);
    const is_text = locator.isTextRole(node.role);
    const is_iframe = locator.isIframeRole(node.role);
    const is_root = locator.isRootRole(node.role);
    const off_viewport = opts.viewport_only and !node.in_viewport and !is_root;

    // Rule 1: discard empty / whitespace / NBSP / zero-width-only text nodes.
    if (is_text) {
        if (off_viewport) return null;
        if (opts.interactive_only and !node.interactive) return null;
        if (locator.isBlankOrFormattingOnly(node.name)) return null;
        const cn = try arena.create(CompactNode);
        cn.* = .{ .raw = node, .frame_id = frame_id, .children = &.{} };
        return cn;
    }

    if (is_iframe and off_viewport) return null;

    const child_frame = if (is_iframe and node.child_frame_id.len > 0)
        node.child_frame_id
    else
        frame_id;

    var kept_children: std.ArrayList(*CompactNode) = .empty;
    if (!is_iframe or opts.include_iframes) {
        for (node.children) |*child| {
            if (try compactNode(arena, child, child_frame, opts)) |compacted_child| {
                try kept_children.append(arena, compacted_child);
            }
        }
    }

    if (off_viewport) {
        if (kept_children.items.len == 0) return null;
        if (kept_children.items.len == 1) return kept_children.items[0];
        const cn = try arena.create(CompactNode);
        cn.* = .{
            .raw = &SYNTHETIC_GROUP_CONTAINER,
            .frame_id = frame_id,
            .children = kept_children.items,
        };
        return cn;
    }

    if (opts.interactive_only) {
        if (is_root) {
            const cn = try arena.create(CompactNode);
            cn.* = .{ .raw = node, .frame_id = frame_id, .children = kept_children.items };
            return cn;
        }
        if (is_iframe) {
            if (!node.interactive and kept_children.items.len == 0) return null;
            const cn = try arena.create(CompactNode);
            cn.* = .{ .raw = node, .frame_id = frame_id, .children = kept_children.items };
            return cn;
        }
        if (!isRefWorthy(node)) {
            if (kept_children.items.len == 0) return null;
            if (kept_children.items.len == 1) return kept_children.items[0];
            // Keep container only when grouping >=2 interactive branches.
            const cn = try arena.create(CompactNode);
            cn.* = .{ .raw = node, .frame_id = frame_id, .children = kept_children.items };
            return cn;
        }
    } else if (isUnnamedCollapsibleContainer(node)) {
        // Rule 2 & Rule 3
        if (kept_children.items.len == 0) return null;
        if (kept_children.items.len == 1) return kept_children.items[0];
        // Rule 4: >= 2 children -> keep container to preserve grouping.
    }

    const cn = try arena.create(CompactNode);
    cn.* = .{
        .raw = node,
        .frame_id = frame_id,
        .children = kept_children.items,
    };
    return cn;
}

const SerializedLine = struct {
    text: []u8,
    ref_entry: ?SnapshotRef,
    text_entry: ?SnapshotRef = null,
    diff_entry: ?DiffEntry = null,
};

const Serializer = struct {
    allocator: Allocator,
    index: *const UniquenessIndex,
    opts: SnapshotOptions,
    next_ref_id: u64 = 1,
    lines: std.ArrayList(SerializedLine) = .empty,

    fn deinitLines(self: *Serializer) void {
        for (self.lines.items) |*l| {
            self.allocator.free(l.text);
            if (l.ref_entry) |*r| r.deinit(self.allocator);
            if (l.text_entry) |*t| t.deinit(self.allocator);
            if (l.diff_entry) |*d| d.deinit(self.allocator);
        }
        self.lines.deinit(self.allocator);
    }

    fn emitNode(self: *Serializer, cn: *const CompactNode, depth: usize) Allocator.Error!void {
        const raw = cn.raw;
        const ref_worthy = isRefWorthy(raw);
        const eff_name = effectiveNodeName(raw);
        const display_val = displayNodeValue(raw);

        var ref_entry: ?SnapshotRef = null;
        errdefer if (ref_entry) |*r| r.deinit(self.allocator);

        if (ref_worthy) {
            const ref_id = self.next_ref_id;
            self.next_ref_id += 1;
            const ref_str = try std.fmt.allocPrint(self.allocator, "@{d}", .{ref_id});
            errdefer self.allocator.free(ref_str);
            const stable_loc = try self.index.buildStableLocator(self.allocator, raw, cn.frame_id, self.opts.verifier);
            errdefer self.allocator.free(stable_loc);
            const frame_owned = try dupeNonEmpty(self.allocator, cn.frame_id);
            errdefer self.allocator.free(frame_owned);
            const role_owned = try dupeNonEmpty(self.allocator, raw.role);
            errdefer self.allocator.free(role_owned);
            const name_owned = try dupeNonEmpty(self.allocator, eff_name);
            errdefer self.allocator.free(name_owned);
            const dom_id_owned = try dupeNonEmpty(self.allocator, raw.dom_id);
            errdefer self.allocator.free(dom_id_owned);
            const href_owned = try dupeNonEmpty(self.allocator, raw.href);
            errdefer self.allocator.free(href_owned);
            const label_owned = try dupeNonEmpty(self.allocator, raw.label);
            errdefer self.allocator.free(label_owned);
            const placeholder_owned = try dupeNonEmpty(self.allocator, raw.placeholder);
            errdefer self.allocator.free(placeholder_owned);
            const input_type_owned = try dupeNonEmpty(self.allocator, raw.input_type);
            errdefer self.allocator.free(input_type_owned);
            const value_owned = try dupeNonEmpty(self.allocator, display_val);
            errdefer self.allocator.free(value_owned);

            ref_entry = .{
                .ref = ref_str,
                .ref_id = ref_id,
                .frame_id = frame_owned,
                .backend_node_id = raw.backend_node_id,
                .role = role_owned,
                .name = name_owned,
                .stable_locator = stable_loc,
                .dom_id = dom_id_owned,
                .href = href_owned,
                .label = label_owned,
                .placeholder = placeholder_owned,
                .input_type = input_type_owned,
                .value = value_owned,
                .disabled = raw.disabled,
            };
        }

        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();

        const indent_len = depth * 2;
        // 2-space indent per depth level
        aw.writer.splatByteAll(' ', indent_len) catch return error.OutOfMemory;

        if (locator.isTextRole(raw.role)) {
            aw.writer.writeAll("text \"") catch return error.OutOfMemory;
            locator.writeEscapedQuoted(&aw.writer, raw.name) catch return error.OutOfMemory;
            aw.writer.writeByte('"') catch return error.OutOfMemory;
        } else if (locator.isIframeRole(raw.role)) {
            aw.writer.writeAll("iframe") catch return error.OutOfMemory;
            if (!locator.isBlankOrFormattingOnly(eff_name)) {
                aw.writer.writeAll(" \"") catch return error.OutOfMemory;
                locator.writeEscapedQuoted(&aw.writer, eff_name) catch return error.OutOfMemory;
                aw.writer.writeByte('"') catch return error.OutOfMemory;
            }
            if (raw.child_frame_id.len > 0 or raw.iframe_src.len > 0) {
                aw.writer.writeAll(" [") catch return error.OutOfMemory;
                var first_meta = true;
                if (raw.child_frame_id.len > 0) {
                    aw.writer.writeAll("frame=") catch return error.OutOfMemory;
                    aw.writer.writeAll(raw.child_frame_id) catch return error.OutOfMemory;
                    first_meta = false;
                }
                if (raw.iframe_src.len > 0) {
                    if (!first_meta) aw.writer.writeByte(' ') catch return error.OutOfMemory;
                    aw.writer.writeAll("src=\"") catch return error.OutOfMemory;
                    locator.writeEscapedQuoted(&aw.writer, raw.iframe_src) catch return error.OutOfMemory;
                    aw.writer.writeByte('"') catch return error.OutOfMemory;
                }
                aw.writer.writeByte(']') catch return error.OutOfMemory;
            }
        } else if (locator.isContainerRole(raw.role)) {
            aw.writer.writeAll("container") catch return error.OutOfMemory;
            if (!locator.isBlankOrFormattingOnly(eff_name)) {
                aw.writer.writeAll(" \"") catch return error.OutOfMemory;
                locator.writeEscapedQuoted(&aw.writer, eff_name) catch return error.OutOfMemory;
                aw.writer.writeByte('"') catch return error.OutOfMemory;
            }
        } else {
            const label = if (locator.isRootRole(raw.role)) "root" else raw.role;
            aw.writer.writeAll(label) catch return error.OutOfMemory;
            if (!locator.isBlankOrFormattingOnly(eff_name)) {
                aw.writer.writeAll(" \"") catch return error.OutOfMemory;
                locator.writeEscapedQuoted(&aw.writer, eff_name) catch return error.OutOfMemory;
                aw.writer.writeByte('"') catch return error.OutOfMemory;
            }
        }

        var ref_span_start: usize = aw.written().len;
        var ref_span_end: usize = ref_span_start;
        if (ref_entry) |r| {
            ref_span_start = aw.written().len;
            aw.writer.writeAll(" [") catch return error.OutOfMemory;
            aw.writer.writeAll(r.ref) catch return error.OutOfMemory;
            aw.writer.writeByte(']') catch return error.OutOfMemory;
            ref_span_end = aw.written().len;
            if (r.stable_locator.len > 0) {
                aw.writer.writeAll(" [") catch return error.OutOfMemory;
                aw.writer.writeAll(r.stable_locator) catch return error.OutOfMemory;
                aw.writer.writeByte(']') catch return error.OutOfMemory;
            }
        }

        if (raw.input_type.len > 0) {
            aw.writer.writeAll(" [type=") catch return error.OutOfMemory;
            aw.writer.writeAll(raw.input_type) catch return error.OutOfMemory;
            aw.writer.writeByte(']') catch return error.OutOfMemory;
        }
        if (!locator.isBlankOrFormattingOnly(raw.placeholder) and !locator.normalizedNameEql(raw.placeholder, eff_name)) {
            aw.writer.writeAll(" placeholder=\"") catch return error.OutOfMemory;
            locator.writeEscapedQuoted(&aw.writer, raw.placeholder) catch return error.OutOfMemory;
            aw.writer.writeByte('"') catch return error.OutOfMemory;
        }
        if (display_val.len > 0) {
            aw.writer.writeAll(" value=\"") catch return error.OutOfMemory;
            locator.writeEscapedQuoted(&aw.writer, display_val) catch return error.OutOfMemory;
            aw.writer.writeByte('"') catch return error.OutOfMemory;
        }
        if (raw.href.len > 0) {
            aw.writer.writeAll(" href=\"") catch return error.OutOfMemory;
            locator.writeEscapedQuoted(&aw.writer, raw.href) catch return error.OutOfMemory;
            aw.writer.writeByte('"') catch return error.OutOfMemory;
        }
        if (raw.disabled) {
            aw.writer.writeAll(" [disabled]") catch return error.OutOfMemory;
        }
        if (raw.checked) |chk| {
            aw.writer.writeAll(switch (chk) {
                .checked => " [checked]",
                .unchecked => " [unchecked]",
                .mixed => " [mixed]",
            }) catch return error.OutOfMemory;
        }
        if (raw.expanded) |exp| {
            aw.writer.writeAll(if (exp) " [expanded]" else " [collapsed]") catch return error.OutOfMemory;
        }
        const line_content_end = aw.written().len;
        aw.writer.writeByte('\n') catch return error.OutOfMemory;

        const line_bytes = try aw.toOwnedSlice();
        errdefer self.allocator.free(line_bytes);

        var text_entry: ?SnapshotRef = null;
        errdefer if (text_entry) |*t| t.deinit(self.allocator);
        if (ref_entry == null and !locator.isRootRole(raw.role) and !locator.isBlankOrFormattingOnly(eff_name)) {
            const frame_owned = try dupeNonEmpty(self.allocator, cn.frame_id);
            errdefer self.allocator.free(frame_owned);
            const role_owned = try dupeNonEmpty(self.allocator, raw.role);
            errdefer self.allocator.free(role_owned);
            const name_owned = try dupeNonEmpty(self.allocator, eff_name);
            errdefer self.allocator.free(name_owned);

            text_entry = .{
                .ref = "",
                .ref_id = 0,
                .frame_id = frame_owned,
                .backend_node_id = raw.backend_node_id,
                .role = role_owned,
                .name = name_owned,
                .stable_locator = "",
                .disabled = raw.disabled,
            };
        }

        const is_bare_container = ref_entry == null and isUnnamedCollapsibleContainer(raw);
        var diff_entry: ?DiffEntry = null;
        errdefer if (diff_entry) |*d| d.deinit(self.allocator);
        if (!is_bare_container) {
            const d_frame = try dupeNonEmpty(self.allocator, cn.frame_id);
            errdefer self.allocator.free(d_frame);
            const d_role = try dupeNonEmpty(self.allocator, raw.role);
            errdefer self.allocator.free(d_role);
            const d_name = try dupeNonEmpty(self.allocator, eff_name);
            errdefer self.allocator.free(d_name);
            const d_loc = try dupeNonEmpty(self.allocator, if (ref_entry) |r| r.stable_locator else "");
            errdefer self.allocator.free(d_loc);
            const trimmed_line = line_bytes[indent_len..line_content_end];
            const d_line = try dupeNonEmpty(self.allocator, trimmed_line);
            errdefer self.allocator.free(d_line);
            const d_sem: []const u8 = if (ref_span_end > ref_span_start) blk: {
                const pre = line_bytes[indent_len..ref_span_start];
                const post = line_bytes[ref_span_end..line_content_end];
                var buf = try self.allocator.alloc(u8, pre.len + post.len);
                @memcpy(buf[0..pre.len], pre);
                @memcpy(buf[pre.len..], post);
                break :blk buf;
            } else try dupeNonEmpty(self.allocator, trimmed_line);

            diff_entry = .{
                .frame_id = d_frame,
                .backend_node_id = raw.backend_node_id,
                .role = d_role,
                .name = d_name,
                .stable_locator = d_loc,
                .line = d_line,
                .semantic_line = d_sem,
            };
        }

        try self.lines.append(self.allocator, .{
            .text = line_bytes,
            .ref_entry = ref_entry,
            .text_entry = text_entry,
            .diff_entry = diff_entry,
        });
        ref_entry = null;
        text_entry = null;
        diff_entry = null;

        for (cn.children) |child| {
            try self.emitNode(child, depth + 1);
        }
    }
};

/// Compact a cross-iframe semantic tree and serialize it to text + globally
/// unique `@N` refs with uniqueness-verified stable locators.
pub fn compactAndSerialize(
    allocator: Allocator,
    root: *const RawNode,
    opts: SnapshotOptions,
) Allocator.Error!SnapshotResult {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // Pass 1: index all nodes (including hidden nodes and iframes) for uniqueness validation.
    var index = UniquenessIndex.init(arena);
    try index.indexTree(root, "main", opts.include_iframes);

    // Pass 2: bottom-up compacting.
    const compacted = try compactNode(arena, root, "main", opts);

    // Pass 3: serialize lines & allocate global @N refs in document order.
    var serializer: Serializer = .{
        .allocator = allocator,
        .index = &index,
        .opts = opts,
    };
    defer serializer.deinitLines();

    if (compacted) |tree| {
        try serializer.emitNode(tree, 0);
    }

    // Pass 4: assemble final content respecting `max_bytes`, keeping only refs
    // whose lines are actually emitted so `content` and `refs` stay 100% in sync.
    var content_aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer content_aw.deinit();

    var kept_refs: std.ArrayList(SnapshotRef) = .empty;
    errdefer {
        for (kept_refs.items) |*r| r.deinit(allocator);
        kept_refs.deinit(allocator);
    }

    var kept_texts: std.ArrayList(SnapshotRef) = .empty;
    errdefer {
        for (kept_texts.items) |*t| t.deinit(allocator);
        kept_texts.deinit(allocator);
    }
    var kept_diffs: std.ArrayList(DiffEntry) = .empty;
    errdefer {
        for (kept_diffs.items) |*d| d.deinit(allocator);
        kept_diffs.deinit(allocator);
    }
    var seen_text_nodes: std.StringHashMapUnmanaged(void) = .empty;

    var truncated = false;
    var omitted_lines: usize = 0;

    if (opts.max_bytes == 0) {
        for (serializer.lines.items) |*line| {
            content_aw.writer.writeAll(line.text) catch return error.OutOfMemory;
            try collectLineEntries(allocator, arena, line, &kept_refs, &kept_texts, &kept_diffs, &seen_text_nodes);
        }
    } else {
        const total_lines = serializer.lines.items.len;
        var total_bytes: usize = 0;
        for (serializer.lines.items) |line| total_bytes += line.text.len;

        if (total_bytes <= opts.max_bytes) {
            for (serializer.lines.items) |*line| {
                content_aw.writer.writeAll(line.text) catch return error.OutOfMemory;
                try collectLineEntries(allocator, arena, line, &kept_refs, &kept_texts, &kept_diffs, &seen_text_nodes);
            }
        } else {
            truncated = true;
            var emitted_count: usize = 0;
            for (serializer.lines.items, 0..) |*line, idx| {
                const remaining_after = total_lines - (idx + 1);
                const reserve = if (remaining_after > 0) markerReserveBytes(remaining_after) else 0;
                if (content_aw.written().len + line.text.len + reserve > opts.max_bytes) {
                    omitted_lines = total_lines - emitted_count;
                    break;
                }
                content_aw.writer.writeAll(line.text) catch return error.OutOfMemory;
                emitted_count += 1;
                try collectLineEntries(allocator, arena, line, &kept_refs, &kept_texts, &kept_diffs, &seen_text_nodes);
            }
            if (omitted_lines > 0) {
                var marker_buf: [64]u8 = undefined;
                const marker = std.fmt.bufPrint(&marker_buf, "...[truncated; +{d} more lines]\n", .{omitted_lines}) catch "";
                if (content_aw.written().len + marker.len <= opts.max_bytes) {
                    content_aw.writer.writeAll(marker) catch return error.OutOfMemory;
                }
            }
        }
    }

    const url_owned = try allocator.dupe(u8, opts.url);
    errdefer allocator.free(url_owned);
    const title_owned = try allocator.dupe(u8, opts.title);
    errdefer allocator.free(title_owned);
    const content_owned = try content_aw.toOwnedSlice();
    errdefer allocator.free(content_owned);
    const refs_owned = try kept_refs.toOwnedSlice(allocator);
    errdefer {
        for (refs_owned) |*r| r.deinit(allocator);
        allocator.free(refs_owned);
    }
    const texts_owned = try kept_texts.toOwnedSlice(allocator);
    errdefer {
        for (texts_owned) |*t| t.deinit(allocator);
        allocator.free(texts_owned);
    }
    const diffs_owned = try kept_diffs.toOwnedSlice(allocator);

    return .{
        .url = url_owned,
        .title = title_owned,
        .content = content_owned,
        .refs = refs_owned,
        .text_entries = texts_owned,
        .diff_entries = diffs_owned,
        .generation = opts.generation,
        .truncated = truncated,
        .omitted_lines = omitted_lines,
    };
}

fn collectLineEntries(
    allocator: Allocator,
    arena: Allocator,
    line: *SerializedLine,
    kept_refs: *std.ArrayList(SnapshotRef),
    kept_texts: *std.ArrayList(SnapshotRef),
    kept_diffs: *std.ArrayList(DiffEntry),
    seen_text_nodes: *std.StringHashMapUnmanaged(void),
) Allocator.Error!void {
    if (line.ref_entry) |r| {
        try kept_refs.append(allocator, r);
        line.ref_entry = null;
    }
    if (line.diff_entry) |d| {
        try kept_diffs.append(allocator, d);
        line.diff_entry = null;
    }
    if (line.text_entry) |t| {
        if (t.backend_node_id != 0) {
            const norm = try locator.normalizeNameAlloc(arena, t.name);
            const dedup_key = try std.fmt.allocPrint(arena, "{s}\x00{d}\x00{s}", .{ t.frame_id, t.backend_node_id, norm });
            const gop = try seen_text_nodes.getOrPut(arena, dedup_key);
            if (gop.found_existing) return;
        }
        try kept_texts.append(allocator, t);
        line.text_entry = null;
    }
}

fn markerReserveBytes(omitted: usize) usize {
    return std.fmt.count("...[truncated; +{d} more lines]\n", .{omitted});
}

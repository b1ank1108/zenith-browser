const std = @import("std");
const testing = std.testing;
const lp = @import("lightpanda");
const lp_testing = @import("../testing.zig");
const TestHTTPServer = @import("../TestHTTPServer.zig");

const context_pool = @import("context_pool.zig");
const snapshot = @import("snapshot.zig");
const locator = @import("snapshot_locator.zig");

const RawNode = snapshot.RawNode;
const compactAndSerialize = snapshot.compactAndSerialize;
const VerificationVerdict = snapshot.VerificationVerdict;
const parseTargetSpec = locator.parseTargetSpec;
const ErrorKind = locator.ErrorKind;
const ErrorCode = locator.ErrorCode;

test "snapshot: collapses nested unnamed containers and prunes blank/NBSP/zero-width text" {
    const alloc = testing.allocator;

    const btn_submit = [_]RawNode{.{
        .frame_id = "main",
        .backend_node_id = 10,
        .role = "button",
        .tag_name = "button",
        .name = "Sign in",
        .dom_id = "login-btn",
        .interactive = true,
    }};
    const deep_wrapper_3 = [_]RawNode{.{
        .role = "container",
        .children = &btn_submit,
    }};
    const deep_wrapper_2 = [_]RawNode{
        .{ .role = "text", .name = "" },
        .{ .role = "text", .name = "   \t\r\n  " },
        .{ .role = "text", .name = "\u{00A0}\u{200B}\u{200C}\u{200D}\u{FEFF}" },
        .{ .role = "container", .children = &.{} },
        .{ .role = "container", .children = &deep_wrapper_3 },
    };
    const deep_wrapper_1 = [_]RawNode{.{
        .role = "div",
        .children = &deep_wrapper_2,
    }};

    const group_a_children = [_]RawNode{
        .{ .role = "text", .name = "Group A - item 1" },
        .{ .role = "text", .name = "Group A - item 2" },
    };
    const group_b_children = [_]RawNode{
        .{ .role = "text", .name = "Group B - item 1" },
        .{ .role = "text", .name = "Group B - item 2" },
    };

    const root_children = [_]RawNode{
        .{ .role = "container", .children = &deep_wrapper_1 },
        // Two sibling groups with >= 2 children must keep their container boundary!
        .{ .role = "container", .children = &group_a_children },
        .{ .role = "container", .children = &group_b_children },
        // Preserved semantic empty nodes
        .{ .role = "image", .name = "Logo" },
        .{ .role = "svg_root" },
        .{ .role = "canvas" },
        .{ .role = "cell" },
        // Named empty container must stay
        .{ .role = "container", .name = "Status Banner" },
        // Non-empty text with interior zero-width or surrounding spaces must NEVER be altered
        .{ .role = "text", .name = "  Keep Exact Body Text  " },
    };

    const root = RawNode{
        .frame_id = "main",
        .backend_node_id = 1,
        .role = "root",
        .name = "Login Portal",
        .children = &root_children,
    };

    var snap1 = try compactAndSerialize(alloc, &root, .{
        .url = "https://target.example/login",
        .title = "Login Portal",
    });
    defer snap1.deinit(alloc);

    // Idempotency: second pass yields byte-for-byte identical output & refs.
    var snap2 = try compactAndSerialize(alloc, &root, .{
        .url = "https://target.example/login",
        .title = "Login Portal",
    });
    defer snap2.deinit(alloc);
    try testing.expectEqualStrings(snap1.content, snap2.content);
    try testing.expectEqual(snap1.refs.len, snap2.refs.len);

    const expected =
        \\root "Login Portal"
        \\  button "Sign in" [@1] [loc=id:login-btn]
        \\  container
        \\    text "Group A - item 1"
        \\    text "Group A - item 2"
        \\  container
        \\    text "Group B - item 1"
        \\    text "Group B - item 2"
        \\  image "Logo"
        \\  svg_root
        \\  canvas
        \\  cell
        \\  container "Status Banner"
        \\  text "  Keep Exact Body Text  "
        \\
    ;
    try testing.expectEqualStrings(expected, snap1.content);
    try testing.expectEqual(@as(usize, 1), snap1.refs.len);
    try testing.expectEqualStrings("@1", snap1.refs[0].ref);
    try testing.expectEqualStrings("main", snap1.refs[0].frame_id);
    try testing.expectEqual(@as(u64, 10), snap1.refs[0].backend_node_id);
    try testing.expectEqualStrings("loc=id:login-btn", snap1.refs[0].stable_locator);
}

test "snapshot: cross-iframe repeated backend_node_id gets globally unique @N refs" {
    const alloc = testing.allocator;

    const same_origin_children = [_]RawNode{
        .{
            .frame_id = "f1",
            .backend_node_id = 21, // same backend_node_id as main & f2!
            .role = "button",
            .tag_name = "button",
            .name = "Run Same-Origin Action",
            .interactive = true,
        },
    };

    const cross_origin_children = [_]RawNode{
        .{
            .frame_id = "f2",
            .backend_node_id = 21, // repeated backend_node_id in OOPIF!
            .role = "textbox",
            .tag_name = "input",
            .name = "Card Number",
            .interactive = true,
        },
        .{
            .frame_id = "f2",
            .backend_node_id = 22,
            .role = "button",
            .tag_name = "button",
            .name = "Pay Now",
            .interactive = true,
        },
    };

    const root_children = [_]RawNode{
        .{
            .frame_id = "main",
            .backend_node_id = 21, // repeated backend_node_id in top-level!
            .role = "button",
            .tag_name = "button",
            .name = "Open Checkout",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 30,
            .role = "iframe",
            .tag_name = "iframe",
            .child_frame_id = "f1",
            .iframe_src = "https://app.example/widget",
            .children = &same_origin_children,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 31,
            .role = "iframe",
            .tag_name = "iframe",
            .child_frame_id = "f2",
            .iframe_src = "https://pay.partner.example/card",
            .children = &cross_origin_children,
        },
    };

    const root = RawNode{
        .frame_id = "main",
        .backend_node_id = 1,
        .role = "root",
        .children = &root_children,
    };

    var snap = try compactAndSerialize(alloc, &root, .{
        .url = "https://app.example/checkout",
        .title = "Checkout",
        .include_iframes = true,
    });
    defer snap.deinit(alloc);

    try testing.expect(std.mem.find(u8, snap.content, "iframe [frame=f1 src=\"https://app.example/widget\"]") != null);
    try testing.expect(std.mem.find(u8, snap.content, "iframe [frame=f2 src=\"https://pay.partner.example/card\"]") != null);

    try testing.expectEqual(@as(usize, 4), snap.refs.len);
    // Distinct global @N despite identical backend_node_id=21 across all 3 frames.
    try testing.expectEqualStrings("@1", snap.refs[0].ref);
    try testing.expectEqualStrings("main", snap.refs[0].frame_id);
    try testing.expectEqual(@as(u64, 21), snap.refs[0].backend_node_id);

    try testing.expectEqualStrings("@2", snap.refs[1].ref);
    try testing.expectEqualStrings("f1", snap.refs[1].frame_id);
    try testing.expectEqual(@as(u64, 21), snap.refs[1].backend_node_id);

    try testing.expectEqualStrings("@3", snap.refs[2].ref);
    try testing.expectEqualStrings("f2", snap.refs[2].frame_id);
    try testing.expectEqual(@as(u64, 21), snap.refs[2].backend_node_id);

    try testing.expectEqualStrings("@4", snap.refs[3].ref);
    try testing.expectEqualStrings("f2", snap.refs[3].frame_id);
    try testing.expectEqual(@as(u64, 22), snap.refs[3].backend_node_id);

    // JSON serialization aligns with PROTOCOL.md Zenith.snapshot
    const json_bytes = try snap.toJsonAlloc(alloc);
    defer alloc.free(json_bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try testing.expectEqualStrings("https://app.example/checkout", obj.get("url").?.string);
    try testing.expectEqual(@as(usize, 4), obj.get("refs").?.array.items.len);
    try testing.expectEqualStrings("f2", obj.get("refs").?.array.items[2].object.get("frame_id").?.string);
    try testing.expectEqual(@as(i64, 21), obj.get("refs").?.array.items[2].object.get("backend_node_id").?.integer);
}

test "snapshot: stable locator uniqueness self-check omits ambiguous/hidden/cross-frame/type-mismatched locators" {
    const alloc = testing.allocator;

    const iframe_children = [_]RawNode{
        // Same role+name as top-level "Shared Submit" -> must omit stable_locator in BOTH frames.
        .{
            .frame_id = "f1",
            .backend_node_id = 100,
            .role = "button",
            .tag_name = "button",
            .name = "Shared Submit",
            .interactive = true,
        },
        // Unique inside iframe and globally -> gets stable_locator.
        .{
            .frame_id = "f1",
            .backend_node_id = 101,
            .role = "button",
            .tag_name = "button",
            .name = "Iframe Only \"Confirm\"",
            .interactive = true,
        },
    };

    const root_children = [_]RawNode{
        // Case 1: two duplicate buttons in same frame -> both omit stable_locator.
        .{
            .frame_id = "main",
            .backend_node_id = 10,
            .role = "button",
            .tag_name = "button",
            .name = "Delete",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 11,
            .role = "button",
            .tag_name = "button",
            .name = "Delete",
            .interactive = true,
        },
        // Case 2: hidden copy + visible editor with same accessible name -> visible omits stable_locator.
        .{
            .frame_id = "main",
            .backend_node_id = 12,
            .role = "textbox",
            .tag_name = "input",
            .name = "Secret Bio",
            .hidden = true,
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 13,
            .role = "textbox",
            .tag_name = "textarea",
            .name = "Secret Bio",
            .hidden = false,
            .interactive = true,
        },
        // Case 3: same role+name in main and iframe f1 -> both omit stable_locator.
        .{
            .frame_id = "main",
            .backend_node_id = 14,
            .role = "button",
            .tag_name = "button",
            .name = "Shared Submit",
            .interactive = true,
        },
        // Case 4: element type mismatch (role=textbox on tag=img, css_selector=input.bad) -> omits stable_locator.
        .{
            .frame_id = "main",
            .backend_node_id = 15,
            .role = "textbox",
            .tag_name = "img",
            .name = "Mismatched Widget",
            .css_selector = "input.bad",
            .interactive = true,
        },
        // Case 5: duplicate name resolved by unique dom_id -> priority 1 loc=id:<id> succeeds.
        .{
            .frame_id = "main",
            .backend_node_id = 16,
            .role = "button",
            .tag_name = "button",
            .name = "Delete",
            .dom_id = "delete-primary",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 17,
            .role = "iframe",
            .tag_name = "iframe",
            .child_frame_id = "f1",
            .iframe_src = "https://app.example/inner",
            .children = &iframe_children,
        },
    };

    const root = RawNode{
        .frame_id = "main",
        .backend_node_id = 1,
        .role = "root",
        .children = &root_children,
    };

    var snap = try compactAndSerialize(alloc, &root, .{});
    defer snap.deinit(alloc);

    // Never emit loc=unstable or loc=ambiguous anywhere.
    try testing.expect(std.mem.find(u8, snap.content, "loc=unstable") == null);
    try testing.expect(std.mem.find(u8, snap.content, "loc=ambiguous") == null);

    // 8 visible interactive controls (hidden node #12 omitted from refs and output).
    try testing.expectEqual(@as(usize, 8), snap.refs.len);
    // @1, @2: duplicate Delete -> ""
    try testing.expectEqualStrings("", snap.refs[0].stable_locator);
    try testing.expectEqualStrings("", snap.refs[1].stable_locator);
    // @3: visible Secret Bio (collides with hidden #12) -> ""
    try testing.expectEqual(@as(u64, 13), snap.refs[2].backend_node_id);
    try testing.expectEqualStrings("", snap.refs[2].stable_locator);
    // @4: main Shared Submit (collides with f1 #100) -> ""
    try testing.expectEqualStrings("", snap.refs[3].stable_locator);
    // @5: mismatched element type -> ""
    try testing.expectEqualStrings("", snap.refs[4].stable_locator);
    // @6: unique dom_id wins over duplicate name -> loc=id:delete-primary
    try testing.expectEqualStrings("loc=id:delete-primary", snap.refs[5].stable_locator);
    // @7: f1 Shared Submit (collides with main #14) -> ""
    try testing.expectEqualStrings("", snap.refs[6].stable_locator);
    // @8: unique inside f1 and globally -> properly escaped role locator
    try testing.expectEqualStrings("loc=role:button[name=\"Iframe Only \\\"Confirm\\\"\"]", snap.refs[7].stable_locator);
}

test "snapshot: unique iframe button with quotes escapes role locator properly" {
    const alloc = testing.allocator;

    const iframe_children = [_]RawNode{
        .{
            .frame_id = "f1",
            .backend_node_id = 101,
            .role = "button",
            .tag_name = "button",
            .name = "Iframe Only \"Confirm\"",
            .interactive = true,
        },
    };
    const root_children = [_]RawNode{
        .{
            .frame_id = "main",
            .backend_node_id = 17,
            .role = "iframe",
            .tag_name = "iframe",
            .child_frame_id = "f1",
            .iframe_src = "https://app.example/inner",
            .children = &iframe_children,
        },
    };
    const root = RawNode{
        .frame_id = "main",
        .backend_node_id = 1,
        .role = "root",
        .children = &root_children,
    };

    var snap = try compactAndSerialize(alloc, &root, .{});
    defer snap.deinit(alloc);

    try testing.expectEqual(@as(usize, 1), snap.refs.len);
    try testing.expectEqualStrings("loc=role:button[name=\"Iframe Only \\\"Confirm\\\"\"]", snap.refs[0].stable_locator);

    // Round-trip resolve the escaped locator back to @1!
    const outcome = try snap.resolveTarget(alloc, snap.refs[0].stable_locator, .{});
    defer outcome.deinit(alloc);
    switch (outcome) {
        .matched => |m| {
            try testing.expectEqual(@as(u64, 1), m.ref_id);
            try testing.expectEqualStrings("f1", m.frame_id);
            try testing.expectEqual(@as(u64, 101), m.backend_node_id);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "snapshot: interactive_only and max_bytes truncation stay synchronized with refs" {
    const alloc = testing.allocator;

    const children = [_]RawNode{
        .{ .role = "heading", .name = "Dashboard Header" },
        .{ .role = "text", .name = "Long prose paragraph that should disappear in interactive_only mode." },
        .{ .frame_id = "main", .backend_node_id = 2, .role = "button", .tag_name = "button", .name = "First Action", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 3, .role = "button", .tag_name = "button", .name = "Second Action", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 4, .role = "button", .tag_name = "button", .name = "Third Action", .interactive = true },
    };
    const root = RawNode{ .role = "root", .children = &children };

    var interactive_snap = try compactAndSerialize(alloc, &root, .{ .interactive_only = true });
    defer interactive_snap.deinit(alloc);
    try testing.expect(std.mem.find(u8, interactive_snap.content, "Dashboard Header") == null);
    try testing.expect(std.mem.find(u8, interactive_snap.content, "Long prose") == null);
    try testing.expectEqual(@as(usize, 3), interactive_snap.refs.len);

    // Enforce tight max_bytes budget.
    var truncated_snap = try compactAndSerialize(alloc, &root, .{ .interactive_only = true, .max_bytes = 95 });
    defer truncated_snap.deinit(alloc);
    try testing.expect(truncated_snap.truncated);
    try testing.expect(truncated_snap.content.len <= 95);
    try testing.expect(truncated_snap.omitted_lines > 0);
    // Every kept ref must appear in content (no orphan refs).
    for (truncated_snap.refs) |r| {
        try testing.expect(std.mem.find(u8, truncated_snap.content, r.ref) != null);
    }
}

test "snapshot: TargetSpec parsing and transient vs permanent error classification" {
    const alloc = testing.allocator;

    // Valid target forms
    const t_ref = try parseTargetSpec(alloc, "  @42  ");
    defer t_ref.deinit(alloc);
    try testing.expectEqual(@as(u64, 42), t_ref.ref);

    const t_id = try parseTargetSpec(alloc, "loc=id:submit-btn");
    defer t_id.deinit(alloc);
    try testing.expectEqualStrings("submit-btn", t_id.loc_id);

    const t_role = try parseTargetSpec(alloc, "loc=role:button[name*=\"Save\"]");
    defer t_role.deinit(alloc);
    try testing.expectEqualStrings("button", t_role.loc_role.role);
    try testing.expectEqualStrings("Save", t_role.loc_role.name.?);
    try testing.expect(t_role.loc_role.substring);

    const t_css = try parseTargetSpec(alloc, "loc=css:form > button.primary");
    defer t_css.deinit(alloc);
    try testing.expectEqualStrings("form > button.primary", t_css.loc_css);

    const t_href = try parseTargetSpec(alloc, "loc=href:/admin/users");
    defer t_href.deinit(alloc);
    try testing.expectEqualStrings("/admin/users", t_href.loc_href);

    const t_xpath = try parseTargetSpec(alloc, "xpath=//button[@type='submit']");
    defer t_xpath.deinit(alloc);
    try testing.expectEqualStrings("//button[@type='submit']", t_xpath.xpath);

    const t_raw = try parseTargetSpec(alloc, "input[name=\"username\"]");
    defer t_raw.deinit(alloc);
    try testing.expectEqualStrings("input[name=\"username\"]", t_raw.raw_css);

    // Invalid targets
    try testing.expectError(error.EmptyTarget, parseTargetSpec(alloc, "   "));
    try testing.expectError(error.InvalidRef, parseTargetSpec(alloc, "@0"));
    try testing.expectError(error.InvalidRef, parseTargetSpec(alloc, "@abc"));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=unstable"));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=role:button[name=\"unclosed"));
    try testing.expectError(error.InvalidXPath, parseTargetSpec(alloc, "xpath="));
    try testing.expectError(error.InvalidCssSelector, parseTargetSpec(alloc, "div[data-x='unclosed"));

    // Error layering via SnapshotResult.resolveTarget
    const children = [_]RawNode{
        .{ .frame_id = "main", .backend_node_id = 5, .role = "button", .tag_name = "button", .name = "Go", .dom_id = "go-btn", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 6, .role = "button", .tag_name = "button", .name = "Locked", .interactive = true, .disabled = true },
    };
    const root = RawNode{ .role = "root", .children = &children };
    var snap = try compactAndSerialize(alloc, &root, .{ .generation = 3 });
    defer snap.deinit(alloc);

    // Navigating -> transient
    const r_nav = try snap.resolveTarget(alloc, "@1", .{ .page_navigating = true });
    defer r_nav.deinit(alloc);
    try testing.expectEqual(ErrorKind.transient, r_nav.failed.kind);
    try testing.expectEqual(ErrorCode.page_navigating, r_nav.failed.code);

    // Locator not yet present -> transient
    const r_missing = try snap.resolveTarget(alloc, "loc=id:async-banner", .{});
    defer r_missing.deinit(alloc);
    try testing.expectEqual(ErrorKind.transient, r_missing.failed.kind);
    try testing.expectEqual(ErrorCode.element_not_found_yet, r_missing.failed.code);

    // Stale ref (generation moved from 3 to 4) -> permanent
    const r_stale = try snap.resolveTarget(alloc, "@1", .{ .current_generation = 4 });
    defer r_stale.deinit(alloc);
    try testing.expectEqual(ErrorKind.permanent, r_stale.failed.kind);
    try testing.expectEqual(ErrorCode.stale_ref, r_stale.failed.code);

    // Unknown @99 -> permanent
    const r_unknown = try snap.resolveTarget(alloc, "@99", .{ .current_generation = 3 });
    defer r_unknown.deinit(alloc);
    try testing.expectEqual(ErrorKind.permanent, r_unknown.failed.kind);
    try testing.expectEqual(ErrorCode.ref_not_found, r_unknown.failed.code);

    // Disabled control -> permanent
    const r_disabled = try snap.resolveTarget(alloc, "@2", .{ .current_generation = 3 });
    defer r_disabled.deinit(alloc);
    try testing.expectEqual(ErrorKind.permanent, r_disabled.failed.kind);
    try testing.expectEqual(ErrorCode.element_not_interactable, r_disabled.failed.code);

    // Malformed selector -> permanent
    const r_bad = try snap.resolveTarget(alloc, "loc=unstable", .{});
    defer r_bad.deinit(alloc);
    try testing.expectEqual(ErrorKind.permanent, r_bad.failed.kind);
    try testing.expectEqual(ErrorCode.invalid_selector, r_bad.failed.code);

    // Ambiguous role locator -> permanent
    const dup_children = [_]RawNode{
        .{ .frame_id = "main", .backend_node_id = 1, .role = "button", .tag_name = "button", .name = "Open", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 2, .role = "button", .tag_name = "button", .name = "Open", .interactive = true },
    };
    const dup_root = RawNode{ .role = "root", .children = &dup_children };
    var dup_snap = try compactAndSerialize(alloc, &dup_root, .{});
    defer dup_snap.deinit(alloc);
    const r_ambig = try dup_snap.resolveTarget(alloc, "loc=role:button[name=\"Open\"]", .{});
    defer r_ambig.deinit(alloc);
    try testing.expectEqual(ErrorKind.permanent, r_ambig.failed.kind);
    try testing.expectEqual(ErrorCode.ambiguous_match, r_ambig.failed.code);
}

test "snapshot: nested iframes inherit frame_id, include_iframes=false stops descent, ExternalVerifier filters candidates" {
    const alloc = testing.allocator;

    const inner_btn = [_]RawNode{.{
        // Empty frame_id inherits child_frame_id "f1.1"
        .backend_node_id = 7,
        .role = "button",
        .tag_name = "button",
        .name = "Deep Confirm",
        .dom_id = "deep-id",
        .interactive = true,
    }};
    const nested_iframe = [_]RawNode{.{
        .backend_node_id = 6,
        .role = "iframe",
        .tag_name = "iframe",
        .child_frame_id = "f1.1",
        .iframe_src = "https://nested.example/deep",
        .children = &inner_btn,
    }};
    const outer_iframe = [_]RawNode{.{
        .frame_id = "main",
        .backend_node_id = 5,
        .role = "iframe",
        .tag_name = "iframe",
        .child_frame_id = "f1",
        .iframe_src = "https://app.example/mid",
        .children = &nested_iframe,
    }};
    const root = RawNode{
        .frame_id = "main",
        .backend_node_id = 1,
        .role = "root",
        .children = &outer_iframe,
    };

    // External verifier rejects loc=id:deep-id (simulating wrong_node in live DOM),
    // so buildStableLocator must fall through to candidate 2: loc=role:button[name="Deep Confirm"].
    const MockVerifier = struct {
        fn check(_: *anyopaque, _: []const u8, _: u64, candidate: []const u8) VerificationVerdict {
            if (std.mem.startsWith(u8, candidate, "loc=id:")) return .wrong_node;
            return .unique_match;
        }
    };
    var dummy: u8 = 0;

    var snap = try compactAndSerialize(alloc, &root, .{
        .include_iframes = true,
        .verifier = .{ .ctx = &dummy, .verifyFn = MockVerifier.check },
    });
    defer snap.deinit(alloc);

    try testing.expectEqual(@as(usize, 1), snap.refs.len);
    try testing.expectEqualStrings("f1.1", snap.refs[0].frame_id);
    try testing.expectEqualStrings("loc=role:button[name=\"Deep Confirm\"]", snap.refs[0].stable_locator);

    // include_iframes = false keeps the outer iframe boundary line without recursing inside.
    var no_iframe_snap = try compactAndSerialize(alloc, &root, .{ .include_iframes = false });
    defer no_iframe_snap.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), no_iframe_snap.refs.len);
    try testing.expect(std.mem.find(u8, no_iframe_snap.content, "iframe [frame=f1 src=\"https://app.example/mid\"]") != null);
    try testing.expect(std.mem.find(u8, no_iframe_snap.content, "Deep Confirm") == null);

    // Non-UTF-8 Latin-1 title serializes cleanly as valid UTF-8 JSON.
    var latin1_snap = try compactAndSerialize(alloc, &root, .{
        .title = "Caf\xE9",
        .include_iframes = false,
    });
    defer latin1_snap.deinit(alloc);
    const json_bytes = try latin1_snap.toJsonAlloc(alloc);
    defer alloc.free(json_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(json_bytes));
    try testing.expect(std.mem.find(u8, json_bytes, "\"Caf\xC3\xA9\"") != null);
}

test "snapshot: input_type annotations and sensitive value redaction" {
    const alloc = testing.allocator;

    const children = [_]RawNode{
        .{
            .frame_id = "main",
            .backend_node_id = 10,
            .role = "textbox",
            .tag_name = "input",
            .name = "Email",
            .label = "Email",
            .placeholder = "you@example.com",
            .input_type = "email",
            .autocomplete = "email",
            .value = "alice@example.com",
            .dom_id = "email-in",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 11,
            .role = "textbox",
            .tag_name = "input",
            .name = "Password",
            .label = "Password",
            .input_type = "password",
            .value = "MySup3rSecret!",
            .dom_id = "pwd-in",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 12,
            .role = "textbox",
            .tag_name = "input",
            .name = "Confirm Password",
            .label = "Confirm Password",
            .input_type = "password",
            .value = "",
            .dom_id = "pwd-empty",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 13,
            .role = "textbox",
            .tag_name = "input",
            .name = "OTP",
            .input_type = "text",
            .autocomplete = "ONE-TIME-CODE",
            .value = "987654",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 14,
            .role = "textbox",
            .tag_name = "input",
            .name = "Card Number",
            .input_type = "text",
            .autocomplete = "section-pay billing cc-number",
            .value = "4111222233334444",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 15,
            .role = "textbox",
            .tag_name = "input",
            .name = "CVV",
            .input_type = "text",
            .autocomplete = "cc-csc",
            .value = "888",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 16,
            .role = "textbox",
            .tag_name = "input",
            .name = "Expiry",
            .input_type = "text",
            .autocomplete = "cc-exp",
            .value = "12/29",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 17,
            .role = "textbox",
            .tag_name = "input",
            .name = "Current Pass",
            .input_type = "text",
            .autocomplete = "current-password",
            .value = "oldpass1",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 18,
            .role = "textbox",
            .tag_name = "input",
            .name = "New Pass",
            .input_type = "text",
            .autocomplete = "new-password",
            .value = "newpass2",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 19,
            .role = "textbox",
            .tag_name = "input",
            .name = "Search...",
            .placeholder = "Search...",
            .input_type = "search",
            .interactive = true,
        },
    };
    const root = RawNode{ .role = "root", .name = "Checkout", .children = &children };

    var snap = try compactAndSerialize(alloc, &root, .{ .url = "https://shop.test/pay", .title = "Checkout" });
    defer snap.deinit(alloc);

    try testing.expect(std.mem.find(u8, snap.content, "textbox \"Email\" [@1] [loc=id:email-in] [type=email] placeholder=\"you@example.com\" value=\"alice@example.com\"") != null);
    try testing.expect(std.mem.find(u8, snap.content, "textbox \"Password\" [@2] [loc=id:pwd-in] [type=password] value=\"***\"") != null);
    try testing.expect(std.mem.find(u8, snap.content, "MySup3rSecret!") == null);
    try testing.expect(std.mem.find(u8, snap.content, "textbox \"Confirm Password\" [@3] [loc=id:pwd-empty] [type=password]\n") != null);
    try testing.expect(std.mem.find(u8, snap.content, "987654") == null);
    try testing.expect(std.mem.find(u8, snap.content, "4111222233334444") == null);
    try testing.expect(std.mem.find(u8, snap.content, "888") == null);
    try testing.expect(std.mem.find(u8, snap.content, "12/29") == null);
    try testing.expect(std.mem.find(u8, snap.content, "oldpass1") == null);
    try testing.expect(std.mem.find(u8, snap.content, "newpass2") == null);
    try testing.expect(std.mem.find(u8, snap.content, "textbox \"Search...\" [@10] [loc=role:textbox[name=\"Search...\"]] [type=search]\n") != null);

    const json_bytes = try snap.toJsonAlloc(alloc);
    defer alloc.free(json_bytes);
    try testing.expect(std.mem.find(u8, json_bytes, "MySup3rSecret!") == null);
    try testing.expect(std.mem.find(u8, json_bytes, "4111222233334444") == null);
}

test "snapshot: loc=text:, loc=label:, loc=placeholder: and >> nth=k disambiguation" {
    const alloc = testing.allocator;

    const t_text = try parseTargetSpec(alloc, "loc=text:Sign in");
    defer t_text.deinit(alloc);
    try testing.expectEqualStrings("Sign in", t_text.loc_text);

    const t_quoted_arrow = try parseTargetSpec(alloc, "loc=text:\"Next >> nth=0\"");
    defer t_quoted_arrow.deinit(alloc);
    try testing.expectEqualStrings("Next >> nth=0", t_quoted_arrow.loc_text);

    const t_quoted_with_nth = try parseTargetSpec(alloc, "loc=text:\"Next >>\" >> nth=1");
    defer t_quoted_with_nth.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), t_quoted_with_nth.nth.index);
    try testing.expectEqualStrings("Next >>", t_quoted_with_nth.nth.target.loc_text);

    const t_apos_nth = try parseTargetSpec(alloc, "loc=text:It's ok >> nth=0");
    defer t_apos_nth.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), t_apos_nth.nth.index);
    try testing.expectEqualStrings("It's ok", t_apos_nth.nth.target.loc_text);

    const t_label = try parseTargetSpec(alloc, "loc=label:Email Address");
    defer t_label.deinit(alloc);
    try testing.expectEqualStrings("Email Address", t_label.loc_label);

    const t_ph = try parseTargetSpec(alloc, "loc=placeholder:Search items...");
    defer t_ph.deinit(alloc);
    try testing.expectEqualStrings("Search items...", t_ph.loc_placeholder);

    const t_role_nth = try parseTargetSpec(alloc, "loc=role:button[name=\"Copy\"] >> nth=1");
    defer t_role_nth.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), t_role_nth.nth.index);
    try testing.expectEqualStrings("button", t_role_nth.nth.target.loc_role.role);
    try testing.expectEqualStrings("Copy", t_role_nth.nth.target.loc_role.name.?);

    const t_css_nth = try parseTargetSpec(alloc, "button.del >> nth=2");
    defer t_css_nth.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), t_css_nth.nth.index);
    try testing.expectEqualStrings("button.del", t_css_nth.nth.target.raw_css);

    const t_xpath_nth = try parseTargetSpec(alloc, "xpath=//button >> nth=0");
    defer t_xpath_nth.deinit(alloc);
    try testing.expectEqual(@as(usize, 0), t_xpath_nth.nth.index);
    try testing.expectEqualStrings("//button", t_xpath_nth.nth.target.xpath);

    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=text:"));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=text:\"\""));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=label:   "));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=placeholder:"));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=text:Save >> nth=-1"));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=text:Save >> nth=abc"));
    try testing.expectError(error.InvalidLocator, parseTargetSpec(alloc, "loc=text:Save >> nth=0 >> nth=1"));
    try testing.expectError(error.InvalidRef, parseTargetSpec(alloc, "@1 >> nth=0"));

    const children = [_]RawNode{
        .{ .frame_id = "main", .backend_node_id = 10, .role = "button", .tag_name = "button", .name = "Delete", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 11, .role = "button", .tag_name = "button", .name = "Delete Account", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 12, .role = "button", .tag_name = "button", .name = "Click here to save your draft", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 13, .role = "button", .tag_name = "button", .name = "Save draft", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 14, .role = "button", .tag_name = "button", .name = "Item A", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 15, .role = "button", .tag_name = "button", .name = "Item B", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 16, .role = "button", .tag_name = "button", .name = "Copy", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 17, .role = "button", .tag_name = "button", .name = "Copy", .interactive = true },
        .{
            .frame_id = "main",
            .backend_node_id = 18,
            .role = "textbox",
            .tag_name = "input",
            .name = "Email Address",
            .label = "Email Address",
            .placeholder = "Enter email",
            .input_type = "email",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 19,
            .role = "textbox",
            .tag_name = "input",
            .name = "Quick search",
            .placeholder = "Quick search",
            .input_type = "search",
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 55,
            .role = "heading",
            .tag_name = "h2",
            .name = "Order Confirmed",
        },
    };
    const root = RawNode{ .role = "root", .children = &children };

    var snap = try compactAndSerialize(alloc, &root, .{});
    defer snap.deinit(alloc);

    const r_exact = try snap.resolveTarget(alloc, "loc=text:Delete", .{});
    defer r_exact.deinit(alloc);
    try testing.expectEqual(@as(u64, 10), r_exact.matched.backend_node_id);

    const r_short = try snap.resolveTarget(alloc, "loc=text:save", .{});
    defer r_short.deinit(alloc);
    try testing.expectEqual(@as(u64, 13), r_short.matched.backend_node_id);

    const r_tie = try snap.resolveTarget(alloc, "loc=text:Item", .{});
    defer r_tie.deinit(alloc);
    try testing.expectEqual(ErrorCode.ambiguous_match, r_tie.failed.code);

    const r_nth0 = try snap.resolveTarget(alloc, "loc=text:Item >> nth=0", .{});
    defer r_nth0.deinit(alloc);
    try testing.expectEqual(@as(u64, 14), r_nth0.matched.backend_node_id);

    const r_nth1 = try snap.resolveTarget(alloc, "loc=text:Item >> nth=1", .{});
    defer r_nth1.deinit(alloc);
    try testing.expectEqual(@as(u64, 15), r_nth1.matched.backend_node_id);

    const r_oob = try snap.resolveTarget(alloc, "loc=text:Item >> nth=2", .{});
    defer r_oob.deinit(alloc);
    try testing.expectEqual(ErrorKind.transient, r_oob.failed.kind);
    try testing.expectEqual(ErrorCode.element_not_found_yet, r_oob.failed.code);

    const r_heading = try snap.resolveTarget(alloc, "loc=text:Order Confirmed", .{});
    defer r_heading.deinit(alloc);
    try testing.expectEqual(@as(u64, 55), r_heading.matched.backend_node_id);

    const r_copy1 = try snap.resolveTarget(alloc, "loc=role:button[name=\"Copy\"] >> nth=1", .{});
    defer r_copy1.deinit(alloc);
    try testing.expectEqual(@as(u64, 17), r_copy1.matched.backend_node_id);

    const r_lbl = try snap.resolveTarget(alloc, "loc=label:Email Address", .{});
    defer r_lbl.deinit(alloc);
    try testing.expectEqual(@as(u64, 18), r_lbl.matched.backend_node_id);

    const r_lbl_miss = try snap.resolveTarget(alloc, "loc=label:Quick search", .{});
    defer r_lbl_miss.deinit(alloc);
    try testing.expectEqual(ErrorCode.element_not_found_yet, r_lbl_miss.failed.code);

    const r_ph1 = try snap.resolveTarget(alloc, "loc=placeholder:Enter email", .{});
    defer r_ph1.deinit(alloc);
    try testing.expectEqual(@as(u64, 18), r_ph1.matched.backend_node_id);

    const r_ph2 = try snap.resolveTarget(alloc, "loc=placeholder:Quick search", .{});
    defer r_ph2.deinit(alloc);
    try testing.expectEqual(@as(u64, 19), r_ph2.matched.backend_node_id);

    const r_dom = try snap.resolveTarget(alloc, "loc=css:button.row >> nth=1", .{});
    defer r_dom.deinit(alloc);
    try testing.expectEqual(@as(usize, 1), r_dom.needs_dom_query.nth.index);
    try testing.expectEqualStrings("button.row", r_dom.needs_dom_query.nth.target.loc_css);
}

test "snapshot: SnapshotResult.diffFrom produces compact +/~/- diff and falls back on URL change or >50% churn" {
    const alloc = testing.allocator;

    const prev_children = [_]RawNode{
        .{ .frame_id = "main", .backend_node_id = 2, .role = "heading", .tag_name = "h1", .name = "Checkout" },
        .{ .frame_id = "main", .backend_node_id = 3, .role = "textbox", .tag_name = "input", .name = "Email", .input_type = "email", .dom_id = "email", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 4, .role = "textbox", .tag_name = "input", .name = "Password", .input_type = "password", .dom_id = "pwd", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 5, .role = "button", .tag_name = "button", .name = "Apply", .dom_id = "apply", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 6, .role = "button", .tag_name = "button", .name = "Submit", .dom_id = "submit", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 7, .role = "text", .name = "Subtotal: $10" },
        .{ .frame_id = "main", .backend_node_id = 8, .role = "link", .tag_name = "a", .name = "Help", .href = "/help", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 9, .role = "link", .tag_name = "a", .name = "Terms", .href = "/terms", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 10, .role = "link", .tag_name = "a", .name = "Privacy", .href = "/privacy", .interactive = true },
    };
    const prev_root = RawNode{ .frame_id = "main", .backend_node_id = 1, .role = "root", .name = "Shop", .children = &prev_children };

    var prev = try compactAndSerialize(alloc, &prev_root, .{ .url = "https://shop.test/checkout", .title = "Shop" });
    defer prev.deinit(alloc);

    var same = try compactAndSerialize(alloc, &prev_root, .{ .url = "https://shop.test/checkout", .title = "Shop" });
    defer same.deinit(alloc);
    var d_same = try same.diffFrom(&prev, alloc);
    defer d_same.deinit(alloc);
    try testing.expect(!d_same.fallback_full);
    try testing.expect(!d_same.hasChanges());
    try testing.expectEqual(@as(usize, 0), d_same.added);
    try testing.expectEqual(@as(usize, 0), d_same.changed);
    try testing.expectEqual(@as(usize, 0), d_same.removed);
    try testing.expectEqualStrings("", d_same.content);

    const curr_children = [_]RawNode{
        .{ .frame_id = "main", .backend_node_id = 2, .role = "heading", .tag_name = "h1", .name = "Checkout" },
        .{ .frame_id = "main", .backend_node_id = 3, .role = "textbox", .tag_name = "input", .name = "Email", .input_type = "email", .value = "alice@example.com", .dom_id = "email", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 4, .role = "textbox", .tag_name = "input", .name = "Password", .input_type = "password", .value = "TopSecret99", .dom_id = "pwd", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 20, .role = "text", .name = "Coupon applied!" },
        .{ .frame_id = "main", .backend_node_id = 21, .role = "button", .tag_name = "button", .name = "Remove Coupon", .dom_id = "remove-coupon", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 22, .role = "button", .tag_name = "button", .name = "Add Gift", .dom_id = "add-gift", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 6, .role = "button", .tag_name = "button", .name = "Submit", .dom_id = "submit", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 7, .role = "text", .name = "Subtotal: $10" },
        .{ .frame_id = "main", .backend_node_id = 8, .role = "link", .tag_name = "a", .name = "Help", .href = "/help", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 9, .role = "link", .tag_name = "a", .name = "Terms", .href = "/terms", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 10, .role = "link", .tag_name = "a", .name = "Privacy", .href = "/privacy", .interactive = true },
    };
    const curr_root = RawNode{ .frame_id = "main", .backend_node_id = 1, .role = "root", .name = "Shop", .children = &curr_children };

    var curr = try compactAndSerialize(alloc, &curr_root, .{ .url = "https://shop.test/checkout", .title = "Shop" });
    defer curr.deinit(alloc);

    var d_inc = try curr.diffFrom(&prev, alloc);
    defer d_inc.deinit(alloc);
    try testing.expect(!d_inc.fallback_full);
    try testing.expect(d_inc.hasChanges());
    try testing.expectEqual(@as(usize, 1), d_inc.removed);
    try testing.expectEqual(@as(usize, 2), d_inc.changed);
    try testing.expectEqual(@as(usize, 3), d_inc.added);
    try testing.expect(std.mem.find(u8, d_inc.content, "- button \"Apply\" [@3] [loc=id:apply]\n") != null);
    try testing.expect(std.mem.find(u8, d_inc.content, "~ textbox \"Email\" [@1] [loc=id:email] [type=email] value=\"alice@example.com\"\n") != null);
    try testing.expect(std.mem.find(u8, d_inc.content, "~ textbox \"Password\" [@2] [loc=id:pwd] [type=password] value=\"***\"\n") != null);
    try testing.expect(std.mem.find(u8, d_inc.content, "+ text \"Coupon applied!\"\n") != null);
    try testing.expect(std.mem.find(u8, d_inc.content, "+ button \"Remove Coupon\" [@3] [loc=id:remove-coupon]\n") != null);
    try testing.expect(std.mem.find(u8, d_inc.content, "+ button \"Add Gift\" [@4] [loc=id:add-gift]\n") != null);
    try testing.expect(std.mem.find(u8, d_inc.content, "Submit") == null);
    try testing.expect(std.mem.find(u8, d_inc.content, "Checkout") == null);
    try testing.expect(std.mem.find(u8, d_inc.content, "TopSecret99") == null);
    try testing.expect(d_inc.content.len < curr.content.len);

    const diff_json = try d_inc.toJsonAlloc(alloc);
    defer alloc.free(diff_json);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, diff_json, .{});
    defer parsed.deinit();
    try testing.expectEqual(false, parsed.value.object.get("fallback_full").?.bool);
    try testing.expectEqual(@as(i64, 3), parsed.value.object.get("added").?.integer);
    try testing.expectEqual(@as(i64, 2), parsed.value.object.get("changed").?.integer);
    try testing.expectEqual(@as(i64, 1), parsed.value.object.get("removed").?.integer);

    var nav = try compactAndSerialize(alloc, &prev_root, .{ .url = "https://shop.test/done", .title = "Done" });
    defer nav.deinit(alloc);
    var d_url = try nav.diffFrom(&prev, alloc);
    defer d_url.deinit(alloc);
    try testing.expect(d_url.fallback_full);
    try testing.expectEqualStrings(nav.content, d_url.content);

    const churn_children = [_]RawNode{
        .{ .frame_id = "main", .backend_node_id = 2, .role = "heading", .tag_name = "h1", .name = "Checkout" },
        .{ .frame_id = "main", .backend_node_id = 100, .role = "button", .tag_name = "button", .name = "New 1", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 101, .role = "button", .tag_name = "button", .name = "New 2", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 102, .role = "button", .tag_name = "button", .name = "New 3", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 103, .role = "button", .tag_name = "button", .name = "New 4", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 104, .role = "button", .tag_name = "button", .name = "New 5", .interactive = true },
        .{ .frame_id = "main", .backend_node_id = 105, .role = "button", .tag_name = "button", .name = "New 6", .interactive = true },
    };
    const churn_root = RawNode{ .frame_id = "main", .backend_node_id = 1, .role = "root", .name = "Shop", .children = &churn_children };
    var churn = try compactAndSerialize(alloc, &churn_root, .{ .url = "https://shop.test/checkout", .title = "Shop" });
    defer churn.deinit(alloc);
    var d_churn = try churn.diffFrom(&prev, alloc);
    defer d_churn.deinit(alloc);
    try testing.expect(d_churn.fallback_full);
    try testing.expectEqualStrings(churn.content, d_churn.content);

    const cb_prev_children = [_]RawNode{
        .{ .role = "checkbox", .tag_name = "input", .name = "Remember", .checked = .unchecked, .interactive = true },
        .{ .role = "button", .tag_name = "button", .name = "Login", .interactive = true },
    };
    const cb_curr_children = [_]RawNode{
        .{ .role = "checkbox", .tag_name = "input", .name = "Remember", .checked = .checked, .interactive = true },
        .{ .role = "button", .tag_name = "button", .name = "Login", .interactive = true },
    };
    const cb_prev_root = RawNode{ .role = "root", .name = "Auth", .children = &cb_prev_children };
    const cb_curr_root = RawNode{ .role = "root", .name = "Auth", .children = &cb_curr_children };
    var s_cb1 = try compactAndSerialize(alloc, &cb_prev_root, .{ .url = "https://shop.test/auth" });
    defer s_cb1.deinit(alloc);
    var s_cb2 = try compactAndSerialize(alloc, &cb_curr_root, .{ .url = "https://shop.test/auth" });
    defer s_cb2.deinit(alloc);
    var d_cb = try s_cb2.diffFrom(&s_cb1, alloc);
    defer d_cb.deinit(alloc);
    try testing.expect(!d_cb.fallback_full);
    try testing.expectEqual(@as(usize, 1), d_cb.changed);
    try testing.expectEqual(@as(usize, 0), d_cb.added);
    try testing.expectEqual(@as(usize, 0), d_cb.removed);
    try testing.expect(std.mem.find(u8, d_cb.content, "~ checkbox \"Remember\" [@1]") != null);
    try testing.expect(std.mem.find(u8, d_cb.content, "[checked]") != null);
}

test "snapshot: viewport_only prunes off-viewport leaves while promoting fixed in-viewport descendants" {
    const alloc = testing.allocator;

    const fixed_child = [_]RawNode{.{
        .frame_id = "main",
        .backend_node_id = 30,
        .role = "button",
        .tag_name = "button",
        .name = "Floating Help",
        .in_viewport = true,
        .interactive = true,
    }};
    const offscreen_children = [_]RawNode{
        .{
            .frame_id = "main",
            .backend_node_id = 21,
            .role = "button",
            .tag_name = "button",
            .name = "Below Fold",
            .in_viewport = false,
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 22,
            .role = "text",
            .name = "Footer text",
            .in_viewport = false,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 23,
            .role = "container",
            .in_viewport = false,
            .children = &fixed_child,
        },
    };
    const root_children = [_]RawNode{
        .{
            .frame_id = "main",
            .backend_node_id = 10,
            .role = "button",
            .tag_name = "button",
            .name = "Top CTA",
            .in_viewport = true,
            .interactive = true,
        },
        .{
            .frame_id = "main",
            .backend_node_id = 20,
            .role = "container",
            .in_viewport = false,
            .children = &offscreen_children,
        },
    };
    const root = RawNode{ .role = "root", .name = "Landing", .children = &root_children };

    var full = try compactAndSerialize(alloc, &root, .{ .viewport_only = false });
    defer full.deinit(alloc);
    try testing.expectEqual(@as(usize, 3), full.refs.len);
    try testing.expect(std.mem.find(u8, full.content, "Below Fold") != null);

    var vp = try compactAndSerialize(alloc, &root, .{ .viewport_only = true });
    defer vp.deinit(alloc);
    try testing.expectEqual(@as(usize, 2), vp.refs.len);
    try testing.expect(std.mem.find(u8, vp.content, "Top CTA") != null);
    try testing.expect(std.mem.find(u8, vp.content, "Floating Help") != null);
    try testing.expect(std.mem.find(u8, vp.content, "Below Fold") == null);
    try testing.expect(std.mem.find(u8, vp.content, "Footer text") == null);
}

const SnapshotTestServer = struct {
    server: TestHTTPServer,
    thread: std.Thread,
    port: u16,

    fn handle(req: *std.http.Server.Request) !void {
        const target = req.head.target;
        if (std.mem.eql(u8, target, "/deep-form")) {
            var aw: std.Io.Writer.Allocating = .init(testing.allocator);
            defer aw.deinit();
            try aw.writer.writeAll(
                \\<!doctype html><html><head><title>Deep Form</title></head><body>
                \\<button id="header-btn" style="height:36px">Header Nav</button>
                \\<section id="modal-panel">
                \\  <label for="email-id">Work Email</label>
                \\  <input id="email-id" type="email" placeholder="name@corp.test" value="bob@corp.test">
                \\  <label>Account Password <input id="pwd-id" type="password" value="SecretPass!"></label>
                \\  <label>Country <select id="country"><option value="us">United States</option><option value="uk">United Kingdom</option></select></label>
                \\  <span id="otp-a">One-Time</span><span id="otp-b">Code</span>
                \\  <input id="otp-id" type="text" aria-labelledby="otp-a otp-b" autocomplete="one-time-code" value="654321">
                \\  <input id="cc-id" type="text" autocomplete="cc-number" value="4111-2222">
                \\  <h2 id="toast">Saved Successfully</h2>
                \\</section>
                \\<div id="card-panel" tabindex="0">
                \\  <button id="card-ok">Card OK</button>
                \\</div>
                \\<iframe src="/sub-card"></iframe>
                \\<div id="shadow-host"></div>
                \\<script>
                \\  const sr = document.getElementById('shadow-host').attachShadow({ mode: 'closed' });
                \\  sr.innerHTML = '<section id="shadow-panel"><label for="sh-in">Shadow Secret</label><input id="sh-in" type="password" value="HiddenShadowPwd"></section>';
                \\</script>
            );
            for (0..64) |_| try aw.writer.writeAll("<div>");
            try aw.writer.writeAll("<button id=\"deep-btn\">Deep Level 64</button>");
            for (0..64) |_| try aw.writer.writeAll("</div>");

            try aw.writer.writeAll(
                \\<div style="height:2000px"></div>
                \\<button id="far-btn" style="height:40px">Far Below Fold</button>
                \\<div style="position:fixed; top:10px; left:10px; height:30px">
                \\  <button id="fixed-btn" style="height:30px">Fixed Action</button>
                \\</div>
                \\</body></html>
            );
            return req.respond(aw.written(), .{
                .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }},
            });
        }
        if (std.mem.eql(u8, target, "/sub-card")) {
            return req.respond(
                "<!doctype html><html><body><div id=\"iframe-panel\" tabindex=\"0\"><button id=\"iframe-ok\">Iframe Card OK</button></div></body></html>",
                .{ .extra_headers = &.{.{ .name = "Content-Type", .value = "text/html; charset=utf-8" }} },
            );
        }
        return req.respond("not found", .{ .status = .not_found });
    }

    fn start(allocator: std.mem.Allocator) !*SnapshotTestServer {
        const self = try allocator.create(SnapshotTestServer);
        errdefer allocator.destroy(self);
        self.server = TestHTTPServer.init(handle, 0);
        var wg: lp.WaitGroup = .{};
        wg.start();
        self.thread = try std.Thread.spawn(.{}, TestHTTPServer.run, .{ &self.server, &wg });
        wg.wait();
        self.port = self.server.listener.?.socket.address.getPort();
        return self;
    }

    fn stopAndDestroy(self: *SnapshotTestServer, allocator: std.mem.Allocator) void {
        self.server.stop();
        self.thread.join();
        self.server.deinit();
        allocator.destroy(self);
    }
};

test "snapshot: live DOM depth 128, labels/aria-labelledby/redaction, scope (@N & CSS), and viewport_only" {
    const alloc = testing.allocator;

    const srv = try SnapshotTestServer.start(alloc);
    defer srv.stopAndDestroy(alloc);

    var pool = context_pool.ContextPool.init(lp_testing.test_app, 1);
    defer pool.deinit();

    const ctx_res = pool.createContext("{\"allow_private_ip\":true,\"viewport_width\":800,\"viewport_height\":600}");
    defer ctx_res.deinit(pool.allocator);
    const ctx_bytes = switch (ctx_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const ctx_parsed = try std.json.parseFromSlice(std.json.Value, alloc, ctx_bytes, .{});
    defer ctx_parsed.deinit();
    const ctx_id = ctx_parsed.value.object.get("context_id").?.string;
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const nav_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"url\":\"http://127.0.0.1:{d}/deep-form\",\"wait_mode\":\"balanced\"}}", .{ ctx_id, srv.port });
    defer alloc.free(nav_params);
    const nav_res = pool.dispatch(ctx_id, .navigate, nav_params);
    defer nav_res.deinit(pool.allocator);
    try testing.expect(nav_res == .ok);

    const full_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\"}}", .{ctx_id});
    defer alloc.free(full_params);
    const full_res = pool.dispatch(ctx_id, .snapshot, full_params);
    defer full_res.deinit(pool.allocator);
    const full_bytes = switch (full_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const full_json = try std.json.parseFromSlice(std.json.Value, alloc, full_bytes, .{});
    defer full_json.deinit();
    const full_content = full_json.value.object.get("content").?.string;

    try testing.expect(std.mem.find(u8, full_content, "button \"Deep Level 64\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "textbox \"Work Email\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "[type=email]") != null);
    try testing.expect(std.mem.find(u8, full_content, "placeholder=\"name@corp.test\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "value=\"bob@corp.test\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "textbox \"Account Password\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "[type=password] value=\"***\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "combobox \"Country\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "Country United States") == null);
    try testing.expect(std.mem.find(u8, full_content, "textbox \"One-Time Code\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "textbox \"Shadow Secret\"") != null);
    try testing.expect(std.mem.find(u8, full_content, "SecretPass!") == null);
    try testing.expect(std.mem.find(u8, full_content, "HiddenShadowPwd") == null);
    try testing.expect(std.mem.find(u8, full_content, "654321") == null);
    try testing.expect(std.mem.find(u8, full_content, "4111-2222") == null);

    const fill_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"action\":\"fill\",\"target\":\"loc=label:Work Email\",\"value\":\"updated@corp.test\",\"wait_ms\":0}}", .{ctx_id});
    defer alloc.free(fill_params);
    const fill_res = pool.dispatch(ctx_id, .dispatch_action, fill_params);
    defer fill_res.deinit(pool.allocator);
    try testing.expect(fill_res == .ok);
    try testing.expect(std.mem.find(u8, fill_res.ok, "\"ok\":true") != null);

    var card_ref: []const u8 = "";
    var iframe_panel_ref: []const u8 = "";
    for (full_json.value.object.get("refs").?.array.items) |r| {
        const sl = r.object.get("stable_locator").?.string;
        if (std.mem.eql(u8, sl, "loc=id:card-panel")) {
            card_ref = r.object.get("ref").?.string;
        } else if (std.mem.eql(u8, sl, "loc=id:iframe-panel")) {
            iframe_panel_ref = r.object.get("ref").?.string;
        }
    }
    try testing.expect(card_ref.len > 0);
    try testing.expect(iframe_panel_ref.len > 0);

    const iframe_scope_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"scope\":\"{s}\"}}", .{ ctx_id, iframe_panel_ref });
    defer alloc.free(iframe_scope_params);
    const iframe_scope_res = pool.dispatch(ctx_id, .snapshot, iframe_scope_params);
    defer iframe_scope_res.deinit(pool.allocator);
    const iframe_scope_bytes = switch (iframe_scope_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const iframe_scope_json = try std.json.parseFromSlice(std.json.Value, alloc, iframe_scope_bytes, .{});
    defer iframe_scope_json.deinit();
    const iframe_scope_content = iframe_scope_json.value.object.get("content").?.string;
    try testing.expect(std.mem.find(u8, iframe_scope_content, "Iframe Card OK") != null);
    try testing.expect(std.mem.find(u8, iframe_scope_content, "Header Nav") == null);

    const full_res2 = pool.dispatch(ctx_id, .snapshot, full_params);
    defer full_res2.deinit(pool.allocator);
    try testing.expect(full_res2 == .ok);
    const full_json2 = try std.json.parseFromSlice(std.json.Value, alloc, full_res2.ok, .{});
    defer full_json2.deinit();
    card_ref = "";
    for (full_json2.value.object.get("refs").?.array.items) |r| {
        if (std.mem.eql(u8, r.object.get("stable_locator").?.string, "loc=id:card-panel")) {
            card_ref = r.object.get("ref").?.string;
            break;
        }
    }
    try testing.expect(card_ref.len > 0);

    const ref_scope_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"scope\":\"{s}\"}}", .{ ctx_id, card_ref });
    defer alloc.free(ref_scope_params);
    const ref_scope_res = pool.dispatch(ctx_id, .snapshot, ref_scope_params);
    defer ref_scope_res.deinit(pool.allocator);
    const ref_scope_bytes = switch (ref_scope_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const ref_scope_json = try std.json.parseFromSlice(std.json.Value, alloc, ref_scope_bytes, .{});
    defer ref_scope_json.deinit();
    const ref_scope_content = ref_scope_json.value.object.get("content").?.string;
    try testing.expect(std.mem.find(u8, ref_scope_content, "Card OK") != null);
    try testing.expect(std.mem.find(u8, ref_scope_content, "Header Nav") == null);
    try testing.expect(std.mem.find(u8, ref_scope_content, "Work Email") == null);

    const css_scope_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"scope\":\"#modal-panel\"}}", .{ctx_id});
    defer alloc.free(css_scope_params);
    const css_scope_res = pool.dispatch(ctx_id, .snapshot, css_scope_params);
    defer css_scope_res.deinit(pool.allocator);
    const css_scope_bytes = switch (css_scope_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const css_scope_json = try std.json.parseFromSlice(std.json.Value, alloc, css_scope_bytes, .{});
    defer css_scope_json.deinit();
    const css_scope_content = css_scope_json.value.object.get("content").?.string;
    try testing.expect(std.mem.find(u8, css_scope_content, "Work Email") != null);
    try testing.expect(std.mem.find(u8, css_scope_content, "updated@corp.test") != null);
    try testing.expect(std.mem.find(u8, css_scope_content, "Header Nav") == null);
    try testing.expect(std.mem.find(u8, css_scope_content, "Card OK") == null);

    const sh_scope_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"scope\":\"#shadow-panel\"}}", .{ctx_id});
    defer alloc.free(sh_scope_params);
    const sh_scope_res = pool.dispatch(ctx_id, .snapshot, sh_scope_params);
    defer sh_scope_res.deinit(pool.allocator);
    const sh_scope_bytes = switch (sh_scope_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const sh_scope_json = try std.json.parseFromSlice(std.json.Value, alloc, sh_scope_bytes, .{});
    defer sh_scope_json.deinit();
    const sh_scope_content = sh_scope_json.value.object.get("content").?.string;
    try testing.expect(std.mem.find(u8, sh_scope_content, "Shadow Secret") != null);
    try testing.expect(std.mem.find(u8, sh_scope_content, "HiddenShadowPwd") == null);
    try testing.expect(std.mem.find(u8, sh_scope_content, "Header Nav") == null);

    const bad_scope_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"scope\":\"#nonexistent-panel\"}}", .{ctx_id});
    defer alloc.free(bad_scope_params);
    const bad_scope_res = pool.dispatch(ctx_id, .snapshot, bad_scope_params);
    defer bad_scope_res.deinit(pool.allocator);
    try testing.expect(bad_scope_res == .err);
    try testing.expectEqualStrings("invalid_params", bad_scope_res.err.kind);

    const vp_params = try std.fmt.allocPrint(alloc, "{{\"context_id\":\"{s}\",\"viewport_only\":true}}", .{ctx_id});
    defer alloc.free(vp_params);
    const vp_res = pool.dispatch(ctx_id, .snapshot, vp_params);
    defer vp_res.deinit(pool.allocator);
    const vp_bytes = switch (vp_res) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };
    const vp_json = try std.json.parseFromSlice(std.json.Value, alloc, vp_bytes, .{});
    defer vp_json.deinit();
    const vp_content = vp_json.value.object.get("content").?.string;
    try testing.expect(std.mem.find(u8, vp_content, "Header Nav") != null);
    try testing.expect(std.mem.find(u8, vp_content, "Fixed Action") != null);
    try testing.expect(std.mem.find(u8, vp_content, "Far Below Fold") == null);
}

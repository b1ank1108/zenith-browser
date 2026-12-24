const std = @import("std");

pub const LoadMode = enum {
    crawl,
    verify,
    full,

    pub fn parse(raw: []const u8) LoadMode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "verify")) return .verify;
        if (std.ascii.eqlIgnoreCase(trimmed, "full")) return .full;
        return .crawl;
    }

    pub fn parseStrict(raw: []const u8) ?LoadMode {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "crawl")) return .crawl;
        if (std.ascii.eqlIgnoreCase(trimmed, "verify")) return .verify;
        if (std.ascii.eqlIgnoreCase(trimmed, "full")) return .full;
        return null;
    }
};

pub const ImageAction = enum {
    skip,
    fetch,
    synthetic_error,
    synthetic_load,
};

pub const LifecycleEventKind = enum {
    load,
    @"error",
    toggle,
    pageshow,
    start,
};

/// Decide how an `<img>` element's `src` should be handled under the active
/// `LoadMode`:
/// - `crawl`: skip non-essential image fetches (`.skip`).
/// - `full`: perform normal network fetches for non-empty `src` (`.fetch`).
/// - `verify`: never issue network requests for images; synthesize `.synthetic_load`
///   for structurally valid inline `data:image/...` URIs and `.synthetic_error`
///   for all other non-empty `src` values so `frame.queueImageEvent(img, .@"error")`
///   can exercise event handlers asynchronously (subject to CSP `script-src-attr`).
pub fn decideImageAction(mode: LoadMode, src: []const u8) ImageAction {
    const trimmed = trimAsciiUrlWhitespace(src);
    if (trimmed.len == 0) return .skip;

    return switch (mode) {
        .crawl => .skip,
        .full => .fetch,
        .verify => if (isValidInlineDataImage(trimmed)) .synthetic_load else .synthetic_error,
    };
}

/// Determine whether a DOM element carrying a lifecycle attribute should receive
/// a synthetic lifecycle event in `verify` mode when layout/media loading is off.
/// Event handler compilation/execution still goes through CSP (`script-src-attr`).
pub fn shouldDispatchVerifyLifecycleEvent(
    mode: LoadMode,
    tag_lower: []const u8,
    attr_name_lower: []const u8,
) bool {
    return verifyLifecycleEventKind(mode, tag_lower, attr_name_lower) != null;
}

pub fn verifyLifecycleEventKind(
    mode: LoadMode,
    tag_raw: []const u8,
    attr_raw: []const u8,
) ?LifecycleEventKind {
    if (mode != .verify) return null;

    const tag = std.mem.trim(u8, tag_raw, " \t\r\n");
    const attr = std.mem.trim(u8, attr_raw, " \t\r\n");
    if (tag.len == 0 or attr.len == 0) return null;

    if (std.ascii.eqlIgnoreCase(tag, "svg")) {
        if (std.ascii.eqlIgnoreCase(attr, "onload")) return .load;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(tag, "details")) {
        if (std.ascii.eqlIgnoreCase(attr, "ontoggle")) return .toggle;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(tag, "iframe")) {
        if (std.ascii.eqlIgnoreCase(attr, "srcdoc") or std.ascii.eqlIgnoreCase(attr, "onload")) {
            return .load;
        }
        return null;
    }
    if (std.ascii.eqlIgnoreCase(tag, "body")) {
        if (std.ascii.eqlIgnoreCase(attr, "onload")) return .load;
        if (std.ascii.eqlIgnoreCase(attr, "onpageshow")) return .pageshow;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(tag, "img") or
        std.ascii.eqlIgnoreCase(tag, "audio") or
        std.ascii.eqlIgnoreCase(tag, "video") or
        std.ascii.eqlIgnoreCase(tag, "source") or
        std.ascii.eqlIgnoreCase(tag, "track") or
        std.ascii.eqlIgnoreCase(tag, "object") or
        std.ascii.eqlIgnoreCase(tag, "embed") or
        std.ascii.eqlIgnoreCase(tag, "link") or
        std.ascii.eqlIgnoreCase(tag, "style"))
    {
        if (std.ascii.eqlIgnoreCase(attr, "onerror")) return .@"error";
        if (std.ascii.eqlIgnoreCase(attr, "onload")) return .load;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(tag, "marquee")) {
        if (std.ascii.eqlIgnoreCase(attr, "onstart")) return .start;
        return null;
    }

    return null;
}

/// Validates that `raw` is a syntactically well-formed inline `data:image/<subtype>[,...]`
/// URI with a non-empty subtype and non-empty payload (and valid base64 charset if
/// `;base64` is declared). Strips ASCII tab/CR/LF inside the scheme/header per WHATWG URL rules.
pub fn isValidInlineDataImage(raw: []const u8) bool {
    const trimmed = trimAsciiUrlWhitespace(raw);
    const comma = std.mem.findScalar(u8, trimmed, ',') orelse return false;
    const meta = trimmed[0..comma];
    const payload = trimmed[comma + 1 ..];

    // Strip ASCII tab/CR/LF from the header prefix into a small stack buffer.
    var header_buf: [128]u8 = undefined;
    var header_len: usize = 0;
    for (meta) |ch| {
        if (ch == '\t' or ch == '\r' or ch == '\n') continue;
        if (header_len >= header_buf.len) return false;
        header_buf[header_len] = ch;
        header_len += 1;
    }
    const header = header_buf[0..header_len];

    const prefix = "data:image/";
    if (header.len <= prefix.len) return false;
    if (!std.ascii.startsWithIgnoreCase(header, prefix)) return false;

    const rest = header[prefix.len..];
    const semi = std.mem.findScalar(u8, rest, ';');
    const subtype = std.mem.trim(u8, if (semi) |i| rest[0..i] else rest, " ");
    if (subtype.len == 0) return false;
    for (subtype) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '-' or ch == '.' or ch == '_';
        if (!ok) return false;
    }

    var is_base64 = false;
    if (semi) |semi_idx| {
        var param_it = std.mem.splitScalar(u8, rest[semi_idx + 1 ..], ';');
        while (param_it.next()) |param| {
            const p = std.mem.trim(u8, param, " ");
            if (std.ascii.eqlIgnoreCase(p, "base64")) {
                is_base64 = true;
            }
        }
    }

    var non_ws_payload: usize = 0;
    for (payload) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') continue;
        if (is_base64) {
            const ok = std.ascii.isAlphanumeric(ch) or ch == '+' or ch == '/' or ch == '=' or ch == '%' or ch == '-' or ch == '_';
            if (!ok) return false;
        }
        non_ws_payload += 1;
    }
    return non_ws_payload > 0;
}

fn trimAsciiUrlWhitespace(raw: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = raw.len;
    while (start < end and raw[start] <= 0x20) : (start += 1) {}
    while (end > start and raw[end - 1] <= 0x20) : (end -= 1) {}
    return raw[start..end];
}

test "synthetic_events: LoadMode.parse and parseStrict" {
    try std.testing.expectEqual(LoadMode.crawl, LoadMode.parse("crawl"));
    try std.testing.expectEqual(LoadMode.verify, LoadMode.parse("VERIFY"));
    try std.testing.expectEqual(LoadMode.full, LoadMode.parse(" full "));
    try std.testing.expectEqual(LoadMode.crawl, LoadMode.parse(""));
    try std.testing.expectEqual(LoadMode.crawl, LoadMode.parse("unknown"));

    try std.testing.expectEqual(@as(?LoadMode, .verify), LoadMode.parseStrict("verify"));
    try std.testing.expectEqual(@as(?LoadMode, null), LoadMode.parseStrict("invalid"));
}

test "synthetic_events: decideImageAction across crawl, full, verify and edge-case src" {
    const valid_png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    const valid_svg = "data:image/svg+xml,<svg xmlns='http://www.w3.org/2000/svg'/>";
    const non_image_data = "data:text/html,<b>hi</b>";
    const broken_data_no_comma = "data:image/png;base64";
    const broken_data_empty_body = "data:image/png;base64,";
    const broken_data_bad_b64 = "data:image/png;base64,***not-b64***";

    // crawl mode always skips
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.crawl, ""));
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.crawl, "x"));
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.crawl, valid_png));
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.crawl, "//1.1.1.1/a.png"));

    // full mode fetches any non-empty src and skips empty/whitespace
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.full, ""));
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.full, "   \t\n "));
    try std.testing.expectEqual(ImageAction.fetch, decideImageAction(.full, "x"));
    try std.testing.expectEqual(ImageAction.fetch, decideImageAction(.full, valid_png));
    try std.testing.expectEqual(ImageAction.fetch, decideImageAction(.full, "//1.1.1.1/a.png"));
    try std.testing.expectEqual(ImageAction.fetch, decideImageAction(.full, "https://example.test/logo.png"));

    // verify mode: valid inline data:image/* -> synthetic_load; empty -> skip; all other non-empty -> synthetic_error
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.verify, ""));
    try std.testing.expectEqual(ImageAction.skip, decideImageAction(.verify, " \r\n "));
    try std.testing.expectEqual(ImageAction.synthetic_load, decideImageAction(.verify, valid_png));
    try std.testing.expectEqual(ImageAction.synthetic_load, decideImageAction(.verify, "  DATA:IMAGE/PNG;base64,AAAA "));
    try std.testing.expectEqual(ImageAction.synthetic_load, decideImageAction(.verify, valid_svg));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, non_image_data));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, broken_data_no_comma));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, broken_data_empty_body));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, broken_data_bad_b64));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, "x"));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, "//1.1.1.1/a.png"));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, "https://invalid.example/404.png"));
    try std.testing.expectEqual(ImageAction.synthetic_error, decideImageAction(.verify, "javascript:void(0)"));
}

test "synthetic_events: shouldDispatchVerifyLifecycleEvent" {
    // Active only in verify mode
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.crawl, "svg", "onload"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.full, "svg", "onload"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.crawl, "details", "ontoggle"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.full, "iframe", "srcdoc"));

    // Lifecycle carriers in verify mode
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "svg", "onload"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "SVG", "ONLOAD"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "details", "ontoggle"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "iframe", "srcdoc"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "iframe", "onload"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "body", "onload"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "body", "onpageshow"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "img", "onerror"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "video", "onerror"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "source", "onerror"));
    try std.testing.expect(shouldDispatchVerifyLifecycleEvent(.verify, "marquee", "onstart"));

    // Verify mapped event kinds
    try std.testing.expectEqual(@as(?LifecycleEventKind, .load), verifyLifecycleEventKind(.verify, "svg", "onload"));
    try std.testing.expectEqual(@as(?LifecycleEventKind, .toggle), verifyLifecycleEventKind(.verify, "details", "ontoggle"));
    try std.testing.expectEqual(@as(?LifecycleEventKind, .@"error"), verifyLifecycleEventKind(.verify, "img", "onerror"));
    try std.testing.expectEqual(@as(?LifecycleEventKind, .pageshow), verifyLifecycleEventKind(.verify, "body", "onpageshow"));

    // Non-lifecycle / interactive events are NOT auto-dispatched
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.verify, "div", "onclick"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.verify, "a", "onclick"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.verify, "svg", "onclick"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.verify, "details", "onclick"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.verify, "p", "onload"));
    try std.testing.expect(!shouldDispatchVerifyLifecycleEvent(.verify, "", "onload"));
}

const std = @import("std");
const Allocator = std.mem.Allocator;

/// High-level error classification for Agent retry decisions:
/// - `transient`: target has not appeared yet, page is still navigating, frame is
///   not ready, or an operation timed out -> Agent may wait and retry.
/// - `permanent`: ref is stale/non-existent, selector syntax is invalid, match is
///   ambiguous, or element is detached/non-interactable -> Agent must re-snapshot
///   or switch locator strategy.
pub const ErrorKind = enum {
    transient,
    permanent,

    pub fn asStr(self: ErrorKind) []const u8 {
        return @tagName(self);
    }
};

pub const ErrorCode = enum {
    // Transient errors (retryable after wait)
    element_not_found_yet,
    page_navigating,
    frame_not_ready,
    timeout,

    // Permanent errors (require re-snapshot or different locator/action)
    stale_ref,
    ref_not_found,
    invalid_selector,
    ambiguous_match,
    element_not_interactable,
    element_detached,
    unsupported_action,

    pub fn kind(self: ErrorCode) ErrorKind {
        return switch (self) {
            .element_not_found_yet,
            .page_navigating,
            .frame_not_ready,
            .timeout,
            => .transient,
            .stale_ref,
            .ref_not_found,
            .invalid_selector,
            .ambiguous_match,
            .element_not_interactable,
            .element_detached,
            .unsupported_action,
            => .permanent,
        };
    }

    pub fn asStr(self: ErrorCode) []const u8 {
        return @tagName(self);
    }
};

pub const TargetFailure = struct {
    kind: ErrorKind,
    code: ErrorCode,
    message: []const u8,
};

// ── TargetSpec Parsing ───────────────────────────────────────────────────────

pub const RoleLocator = struct {
    role: []const u8,
    name: ?[]const u8 = null,
    substring: bool = false,
};

pub const NthLocator = struct {
    target: *TargetSpec,
    index: usize,
};

pub const TargetSpec = union(enum) {
    ref: u64,
    loc_role: RoleLocator,
    loc_id: []const u8,
    loc_css: []const u8,
    loc_href: []const u8,
    loc_text: []const u8,
    loc_label: []const u8,
    loc_placeholder: []const u8,
    xpath: []const u8,
    raw_css: []const u8,
    nth: NthLocator,

    pub fn unwrapNth(self: TargetSpec) struct { base: TargetSpec, index: ?usize } {
        return switch (self) {
            .nth => |n| .{ .base = n.target.*, .index = n.index },
            else => .{ .base = self, .index = null },
        };
    }

    pub fn deinit(self: TargetSpec, allocator: Allocator) void {
        switch (self) {
            .ref => {},
            .loc_role => |rl| {
                allocator.free(rl.role);
                if (rl.name) |n| allocator.free(n);
            },
            .loc_id => |s| allocator.free(s),
            .loc_css => |s| allocator.free(s),
            .loc_href => |s| allocator.free(s),
            .loc_text => |s| allocator.free(s),
            .loc_label => |s| allocator.free(s),
            .loc_placeholder => |s| allocator.free(s),
            .xpath => |s| allocator.free(s),
            .raw_css => |s| allocator.free(s),
            .nth => |n| {
                n.target.deinit(allocator);
                allocator.destroy(n.target);
            },
        }
    }
};

pub const TargetParseError = error{
    OutOfMemory,
    EmptyTarget,
    InvalidRef,
    InvalidLocator,
    InvalidXPath,
    InvalidCssSelector,
};

pub fn targetParseErrorMessage(err: TargetParseError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.EmptyTarget => "target locator must not be empty",
        error.InvalidRef => "invalid snapshot ref format; expected @N (N >= 1)",
        error.InvalidLocator => "malformed loc= locator syntax",
        error.InvalidXPath => "xpath= expression must not be empty",
        error.InvalidCssSelector => "malformed CSS selector syntax",
    };
}

/// Parse `@N`, `ref=N`, `loc=role:...`, `loc=id:...`, `loc=css:...`,
/// `loc=href:...`, `loc=text:...`, `loc=label:...`, `loc=placeholder:...`,
/// `xpath=...`, or a raw CSS selector, with optional trailing `>> nth=k` (0-based).
pub fn parseTargetSpec(allocator: Allocator, raw: []const u8) TargetParseError!TargetSpec {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyTarget;
    if (std.mem.findScalar(u8, trimmed, 0) != null) return error.InvalidCssSelector;

    const split = try splitTrailingNth(trimmed);
    if (split.nth) |nth_idx| {
        const base_trimmed = std.mem.trim(u8, split.base, " \t\r\n");
        if (base_trimmed.len == 0) return error.InvalidLocator;
        if ((try splitTrailingNth(base_trimmed)).nth != null) return error.InvalidLocator;

        const base_spec = try parseBaseTargetSpec(allocator, base_trimmed);
        errdefer base_spec.deinit(allocator);
        if (base_spec == .ref) return error.InvalidRef;

        const boxed = try allocator.create(TargetSpec);
        boxed.* = base_spec;
        return .{ .nth = .{ .target = boxed, .index = nth_idx } };
    }

    return parseBaseTargetSpec(allocator, trimmed);
}

fn parseBaseTargetSpec(allocator: Allocator, trimmed: []const u8) TargetParseError!TargetSpec {
    // @N ref
    if (trimmed[0] == '@') {
        const num_str = trimmed[1..];
        const id = parsePositiveRefId(num_str) orelse return error.InvalidRef;
        return .{ .ref = id };
    }

    // ref=N alias
    if (std.mem.startsWith(u8, trimmed, "ref=")) {
        const id = parsePositiveRefId(trimmed[4..]) orelse return error.InvalidRef;
        return .{ .ref = id };
    }

    // loc=...
    if (std.mem.startsWith(u8, trimmed, "loc=")) {
        const body = trimmed[4..];
        if (std.mem.startsWith(u8, body, "id:")) {
            const id_val = body[3..];
            if (!isValidIdToken(id_val)) return error.InvalidLocator;
            return .{ .loc_id = try allocator.dupe(u8, id_val) };
        }
        if (std.mem.startsWith(u8, body, "role:")) {
            const rl = try parseRoleLocator(allocator, body[5..]);
            return .{ .loc_role = rl };
        }
        if (std.mem.startsWith(u8, body, "css:")) {
            const css_val = std.mem.trim(u8, body[4..], " \t\r\n");
            if (!isSyntacticallyValidCss(css_val)) return error.InvalidLocator;
            return .{ .loc_css = try allocator.dupe(u8, css_val) };
        }
        if (std.mem.startsWith(u8, body, "href:")) {
            const href_val = std.mem.trim(u8, body[5..], " \t\r\n");
            if (href_val.len == 0) return error.InvalidLocator;
            return .{ .loc_href = try allocator.dupe(u8, href_val) };
        }
        if (std.mem.startsWith(u8, body, "text:")) {
            return .{ .loc_text = try parseLocatorTextValue(allocator, body[5..]) };
        }
        if (std.mem.startsWith(u8, body, "label:")) {
            return .{ .loc_label = try parseLocatorTextValue(allocator, body[6..]) };
        }
        if (std.mem.startsWith(u8, body, "placeholder:")) {
            return .{ .loc_placeholder = try parseLocatorTextValue(allocator, body[12..]) };
        }
        // Explicitly reject unknown loc= forms including loc=unstable / loc=ambiguous.
        return error.InvalidLocator;
    }

    // xpath=...
    if (std.mem.startsWith(u8, trimmed, "xpath=")) {
        const expr = std.mem.trim(u8, trimmed[6..], " \t\r\n");
        if (expr.len == 0 or !hasBalancedDelimiters(expr)) return error.InvalidXPath;
        return .{ .xpath = try allocator.dupe(u8, expr) };
    }

    // Optional `css=` prefix
    if (std.mem.startsWith(u8, trimmed, "css=")) {
        const css_val = std.mem.trim(u8, trimmed[4..], " \t\r\n");
        if (!isSyntacticallyValidCss(css_val)) return error.InvalidCssSelector;
        return .{ .raw_css = try allocator.dupe(u8, css_val) };
    }

    // Raw CSS selector
    if (!isSyntacticallyValidCss(trimmed)) return error.InvalidCssSelector;
    return .{ .raw_css = try allocator.dupe(u8, trimmed) };
}

fn splitTrailingNth(trimmed: []const u8) TargetParseError!struct { base: []const u8, nth: ?usize } {
    const text_prefix_len: ?usize = if (std.mem.startsWith(u8, trimmed, "loc=text:"))
        9
    else if (std.mem.startsWith(u8, trimmed, "loc=label:"))
        10
    else if (std.mem.startsWith(u8, trimmed, "loc=placeholder:"))
        16
    else
        null;

    var scan_start: usize = 0;
    var unquoted_text = false;
    if (text_prefix_len) |plen| {
        const rest = trimmed[plen..];
        const ws_off = std.mem.findNone(u8, rest, " \t\r\n") orelse rest.len;
        const val_start = plen + ws_off;
        if (val_start < trimmed.len and (trimmed[val_start] == '"' or trimmed[val_start] == '\'')) {
            const close_pos = findClosingQuote(trimmed, val_start) orelse return .{ .base = trimmed, .nth = null };
            scan_start = close_pos + 1;
        } else {
            scan_start = val_start;
            unquoted_text = true;
        }
    }

    const arrow_pos: ?usize = if (unquoted_text)
        if (std.mem.findLast(u8, trimmed[scan_start..], ">>")) |rel| scan_start + rel else null
    else
        findLastTopLevelArrow(trimmed, scan_start);

    const pos = arrow_pos orelse return .{ .base = trimmed, .nth = null };
    const after = std.mem.trim(u8, trimmed[pos + 2 ..], " \t\r\n");
    if (!std.mem.startsWith(u8, after, "nth=")) {
        return .{ .base = trimmed, .nth = null };
    }
    const idx_str = after[4..];
    if (idx_str.len == 0) return error.InvalidLocator;
    for (idx_str) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidLocator;
    }
    const idx = std.fmt.parseInt(usize, idx_str, 10) catch return error.InvalidLocator;
    return .{ .base = trimmed[0..pos], .nth = idx };
}

fn findClosingQuote(s: []const u8, open_idx: usize) ?usize {
    const quote = s[open_idx];
    var i: usize = open_idx + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == quote) return i;
    }
    return null;
}

fn findLastTopLevelArrow(s: []const u8, start: usize) ?usize {
    var quote: u8 = 0;
    var escaped = false;
    var last_pos: ?usize = null;
    var i: usize = start;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == '>' and i + 1 < s.len and s[i + 1] == '>') {
            last_pos = i;
            i += 1;
        }
    }
    return last_pos;
}

fn parseLocatorTextValue(allocator: Allocator, raw: []const u8) TargetParseError![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidLocator;

    if (trimmed.len >= 2 and (trimmed[0] == '"' or trimmed[0] == '\'') and trimmed[trimmed.len - 1] == trimmed[0]) {
        if (findClosingQuote(trimmed, 0)) |close_pos| {
            if (close_pos == trimmed.len - 1) {
                const unescaped = try unescapeQuoted(allocator, trimmed[1 .. trimmed.len - 1], trimmed[0]);
                errdefer allocator.free(unescaped);
                if (isBlankOrFormattingOnly(unescaped)) return error.InvalidLocator;
                return unescaped;
            }
        }
    }

    if (isBlankOrFormattingOnly(trimmed)) return error.InvalidLocator;
    return try allocator.dupe(u8, trimmed);
}

fn parsePositiveRefId(digits: []const u8) ?u64 {
    if (digits.len == 0) return null;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    const id = std.fmt.parseInt(u64, digits, 10) catch return null;
    if (id == 0) return null;
    return id;
}

fn parseRoleLocator(allocator: Allocator, spec: []const u8) TargetParseError!RoleLocator {
    if (spec.len == 0) return error.InvalidLocator;
    const bracket_pos = std.mem.findScalar(u8, spec, '[');
    const role_part = if (bracket_pos) |idx| spec[0..idx] else spec;
    if (!isValidRoleToken(role_part)) return error.InvalidLocator;

    if (bracket_pos == null) {
        return .{
            .role = try allocator.dupe(u8, role_part),
            .name = null,
            .substring = false,
        };
    }

    const attr_part = spec[bracket_pos.?..];
    if (attr_part.len < 2 or attr_part[attr_part.len - 1] != ']') return error.InvalidLocator;
    const inner = attr_part[1 .. attr_part.len - 1];

    var substring = false;
    var rest: []const u8 = undefined;
    if (std.mem.startsWith(u8, inner, "name*=")) {
        substring = true;
        rest = inner[6..];
    } else if (std.mem.startsWith(u8, inner, "name=")) {
        substring = false;
        rest = inner[5..];
    } else {
        return error.InvalidLocator;
    }

    if (rest.len < 2) return error.InvalidLocator;
    const quote = rest[0];
    if (quote != '"' and quote != '\'') return error.InvalidLocator;
    if (rest[rest.len - 1] != quote) return error.InvalidLocator;

    const unescaped = try unescapeQuoted(allocator, rest[1 .. rest.len - 1], quote);
    errdefer allocator.free(unescaped);

    const role_owned = try allocator.dupe(u8, role_part);
    return .{
        .role = role_owned,
        .name = unescaped,
        .substring = substring,
    };
}

fn unescapeQuoted(allocator: Allocator, raw: []const u8, quote: u8) TargetParseError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const ch = raw[i];
        if (ch == '\\') {
            if (i + 1 >= raw.len) return error.InvalidLocator;
            i += 1;
            const next = raw[i];
            switch (next) {
                '\\' => try out.append(allocator, '\\'),
                '"' => try out.append(allocator, '"'),
                '\'' => try out.append(allocator, '\''),
                'n' => try out.append(allocator, '\n'),
                'r' => try out.append(allocator, '\r'),
                't' => try out.append(allocator, '\t'),
                else => try out.append(allocator, next),
            }
        } else if (ch == quote) {
            return error.InvalidLocator;
        } else {
            try out.append(allocator, ch);
        }
    }
    return try out.toOwnedSlice(allocator);
}

pub fn isValidRoleToken(role: []const u8) bool {
    if (role.len == 0) return false;
    for (role) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    }
    return true;
}

pub fn isValidIdToken(id: []const u8) bool {
    if (id.len == 0) return false;
    for (id) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
        if (c == '"' or c == '\'' or c == '\\' or c == '[' or c == ']' or c == ',') return false;
    }
    return true;
}

fn isSyntacticallyValidCss(sel: []const u8) bool {
    if (sel.len == 0) return false;
    if (std.mem.findScalar(u8, sel, 0) != null) return false;
    if (!hasBalancedDelimiters(sel)) return false;
    const last = sel[sel.len - 1];
    if (last == '>' or last == '+' or last == '~' or last == ',') return false;
    if (sel[0] == ',') return false;
    return true;
}

fn hasBalancedDelimiters(s: []const u8) bool {
    var quote: u8 = 0;
    var escaped = false;
    var bracket_depth: usize = 0;
    var paren_depth: usize = 0;

    for (s) |c| {
        if (quote != 0) {
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
            } else if (c == quote) {
                quote = 0;
            }
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '[' => bracket_depth += 1,
            ']' => {
                if (bracket_depth == 0) return false;
                bracket_depth -= 1;
            },
            '(' => paren_depth += 1,
            ')' => {
                if (paren_depth == 0) return false;
                paren_depth -= 1;
            },
            else => {},
        }
    }
    return quote == 0 and !escaped and bracket_depth == 0 and paren_depth == 0;
}

// ── Text & Role Classification Helpers ───────────────────────────────────────

/// Returns true iff `text` is empty or consists exclusively of ASCII whitespace,
/// Unicode NBSP (`U+00A0`), Unicode space separators, or zero-width formatting
/// characters (`U+200B`, `U+200C`, `U+200D`, `U+200E`, `U+200F`, `U+2060`,
/// `U+FEFF`, `U+00AD`).
/// Invalid UTF-8 bytes are treated as non-blank so raw content is never dropped.
pub fn isBlankOrFormattingOnly(text: []const u8) bool {
    if (text.len == 0) return true;
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch return false;
        if (i + seq_len > text.len) return false;
        const cp = std.unicode.utf8Decode(text[i .. i + seq_len]) catch return false;
        if (!isBlankOrZeroWidthCodepoint(cp)) return false;
        i += seq_len;
    }
    return true;
}

fn isBlankOrZeroWidthCodepoint(cp: u21) bool {
    return switch (cp) {
        // ASCII whitespace
        0x0009, 0x000A, 0x000B, 0x000C, 0x000D, 0x0020 => true,
        // NBSP & soft hyphen
        0x00A0, 0x00AD => true,
        // Unicode space separators
        0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        // Zero-width spaces / joiners / directional marks / BOM
        0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x2060, 0xFEFF => true,
        else => false,
    };
}

fn isZeroWidthCodepoint(cp: u21) bool {
    return switch (cp) {
        0x00AD, 0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x2060, 0xFEFF => true,
        else => false,
    };
}

pub fn isTextRole(role: []const u8) bool {
    return std.ascii.eqlIgnoreCase(role, "text") or
        std.ascii.eqlIgnoreCase(role, "StaticText") or
        std.ascii.eqlIgnoreCase(role, "#text");
}

pub fn isIframeRole(role: []const u8) bool {
    return std.ascii.eqlIgnoreCase(role, "iframe") or
        std.ascii.eqlIgnoreCase(role, "Iframe");
}

pub fn isRootRole(role: []const u8) bool {
    return std.ascii.eqlIgnoreCase(role, "root") or
        std.ascii.eqlIgnoreCase(role, "RootWebArea") or
        std.ascii.eqlIgnoreCase(role, "document");
}

pub fn isContainerRole(role: []const u8) bool {
    const containers = [_][]const u8{
        "container",
        "generic",
        "none",
        "presentation",
        "div",
        "span",
        "section",
        "group",
        "rowgroup",
        "InlineTextBox",
    };
    for (containers) |c| {
        if (std.ascii.eqlIgnoreCase(role, c)) return true;
    }
    return false;
}

pub fn isInteractiveRole(role: []const u8) bool {
    const interactive_roles = [_][]const u8{
        "button",
        "link",
        "textbox",
        "searchbox",
        "combobox",
        "checkbox",
        "radio",
        "switch",
        "tab",
        "menuitem",
        "menuitemcheckbox",
        "menuitemradio",
        "slider",
        "spinbutton",
        "listbox",
        "option",
        "treeitem",
    };
    for (interactive_roles) |r| {
        if (std.ascii.eqlIgnoreCase(role, r)) return true;
    }
    return false;
}

pub fn isNonLocatableRole(role: []const u8) bool {
    return isTextRole(role) or isRootRole(role) or isContainerRole(role);
}

/// Validates that a role locator does not contradict the source element's HTML tag.
/// Generic ARIA hosts (`div`, `span`, `li`, `section`, custom elements with `-`,
/// or empty `tag_name`) are permitted for any role.
pub fn isRoleTagCompatible(role: []const u8, tag_name: []const u8) bool {
    if (tag_name.len == 0) return true;
    if (std.mem.findScalar(u8, tag_name, '-') != null) return true;

    const generic_hosts = [_][]const u8{ "div", "span", "li", "p", "section", "article", "header", "footer", "aside", "main", "nav", "label", "td", "th", "tr", "ul", "ol" };
    for (generic_hosts) |g| {
        if (std.ascii.eqlIgnoreCase(tag_name, g)) return true;
    }

    if (std.ascii.eqlIgnoreCase(role, "button")) {
        return std.ascii.eqlIgnoreCase(tag_name, "button") or
            std.ascii.eqlIgnoreCase(tag_name, "input") or
            std.ascii.eqlIgnoreCase(tag_name, "a") or
            std.ascii.eqlIgnoreCase(tag_name, "summary");
    }
    if (std.ascii.eqlIgnoreCase(role, "link")) {
        return std.ascii.eqlIgnoreCase(tag_name, "a") or
            std.ascii.eqlIgnoreCase(tag_name, "area");
    }
    if (std.ascii.eqlIgnoreCase(role, "textbox") or std.ascii.eqlIgnoreCase(role, "searchbox")) {
        return std.ascii.eqlIgnoreCase(tag_name, "input") or
            std.ascii.eqlIgnoreCase(tag_name, "textarea");
    }
    if (std.ascii.eqlIgnoreCase(role, "combobox") or std.ascii.eqlIgnoreCase(role, "listbox")) {
        return std.ascii.eqlIgnoreCase(tag_name, "select") or
            std.ascii.eqlIgnoreCase(tag_name, "input");
    }
    if (std.ascii.eqlIgnoreCase(role, "checkbox") or std.ascii.eqlIgnoreCase(role, "radio") or
        std.ascii.eqlIgnoreCase(role, "slider") or std.ascii.eqlIgnoreCase(role, "spinbutton") or
        std.ascii.eqlIgnoreCase(role, "switch"))
    {
        return std.ascii.eqlIgnoreCase(tag_name, "input") or
            std.ascii.eqlIgnoreCase(tag_name, "button");
    }
    if (std.ascii.eqlIgnoreCase(role, "option")) {
        return std.ascii.eqlIgnoreCase(tag_name, "option");
    }
    if (std.ascii.eqlIgnoreCase(role, "image") or std.ascii.eqlIgnoreCase(role, "img")) {
        return std.ascii.eqlIgnoreCase(tag_name, "img") or
            std.ascii.eqlIgnoreCase(tag_name, "svg") or
            std.ascii.eqlIgnoreCase(tag_name, "picture");
    }
    if (std.ascii.eqlIgnoreCase(role, "iframe")) {
        return std.ascii.eqlIgnoreCase(tag_name, "iframe");
    }
    if (std.ascii.eqlIgnoreCase(role, "canvas")) {
        return std.ascii.eqlIgnoreCase(tag_name, "canvas");
    }
    if (std.ascii.eqlIgnoreCase(role, "svg_root") or std.ascii.eqlIgnoreCase(role, "svg")) {
        return std.ascii.eqlIgnoreCase(tag_name, "svg");
    }
    if (std.ascii.eqlIgnoreCase(role, "heading")) {
        return tag_name.len == 2 and (tag_name[0] == 'h' or tag_name[0] == 'H') and (tag_name[1] >= '1' and tag_name[1] <= '6');
    }
    return true;
}

/// Checks if a CSS selector's terminal compound selector specifies a tag name
/// that contradicts `tag_name` (e.g. `button.submit` for an `<a>` element).
pub fn isCssSelectorCompatibleWithTag(css: []const u8, tag_name: []const u8) bool {
    if (!isSyntacticallyValidCss(css)) return false;
    if (tag_name.len == 0) return true;

    // Extract the final simple-selector segment after the last combinator outside brackets/parens.
    var seg_start: usize = 0;
    var quote: u8 = 0;
    var bracket_depth: usize = 0;
    var paren_depth: usize = 0;
    for (css, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '"', '\'' => quote = c,
            '[' => bracket_depth += 1,
            ']' => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            '(' => paren_depth += 1,
            ')' => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            ' ', '\t', '>', '+', '~' => if (bracket_depth == 0 and paren_depth == 0) {
                seg_start = i + 1;
            },
            else => {},
        }
    }

    const seg = css[seg_start..];
    if (seg.len == 0) return false;
    if (!std.ascii.isAlphabetic(seg[0])) return true; // Starts with #, ., [, :, *

    var tag_end: usize = 0;
    while (tag_end < seg.len) : (tag_end += 1) {
        const ch = seg[tag_end];
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) break;
    }
    const sel_tag = seg[0..tag_end];
    return std.ascii.eqlIgnoreCase(sel_tag, tag_name);
}

pub fn normalizeNameAlloc(arena: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var in_ws = true;
    var i: usize = 0;
    while (i < raw.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            try buf.append(arena, raw[i]);
            in_ws = false;
            i += 1;
            continue;
        };
        if (i + seq_len > raw.len) {
            try buf.appendSlice(arena, raw[i..]);
            break;
        }
        const cp = std.unicode.utf8Decode(raw[i .. i + seq_len]) catch {
            try buf.append(arena, raw[i]);
            in_ws = false;
            i += 1;
            continue;
        };
        if (isZeroWidthCodepoint(cp)) {
            // Ignore zero-width formatting characters during uniqueness comparison.
            i += seq_len;
            continue;
        }
        if (isBlankOrZeroWidthCodepoint(cp)) {
            if (!in_ws) {
                try buf.append(arena, ' ');
                in_ws = true;
            }
        } else {
            try buf.appendSlice(arena, raw[i .. i + seq_len]);
            in_ws = false;
        }
        i += seq_len;
    }
    if (buf.items.len > 0 and buf.items[buf.items.len - 1] == ' ') {
        _ = buf.pop();
    }
    return buf.items;
}

pub fn normalizedNameEql(a: []const u8, b: []const u8) bool {
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < a.len and std.ascii.isWhitespace(a[ia])) ia += 1;
    while (ib < b.len and std.ascii.isWhitespace(b[ib])) ib += 1;

    while (ia < a.len and ib < b.len) {
        const ws_a = std.ascii.isWhitespace(a[ia]);
        const ws_b = std.ascii.isWhitespace(b[ib]);
        if (ws_a or ws_b) {
            if (ws_a != ws_b) return false;
            while (ia < a.len and std.ascii.isWhitespace(a[ia])) ia += 1;
            while (ib < b.len and std.ascii.isWhitespace(b[ib])) ib += 1;
            continue;
        }
        if (a[ia] != b[ib]) return false;
        ia += 1;
        ib += 1;
    }
    while (ia < a.len and std.ascii.isWhitespace(a[ia])) ia += 1;
    while (ib < b.len and std.ascii.isWhitespace(b[ib])) ib += 1;
    return ia == a.len and ib == b.len;
}

pub fn writeEscapedQuoted(writer: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '\\' => try writer.writeAll("\\\\"),
            '"' => try writer.writeAll("\\\""),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        }
    }
}

/// Self-contained UTF-8 safe JSON string writer (Latin-1 fallback for raw non-UTF-8 bytes).
pub fn writeSafeJsonString(jws: *std.json.Stringify, bytes: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return jws.write(bytes);
    }
    try jws.beginWriteRaw();
    try jws.writer.writeByte('"');
    var start: usize = 0;
    for (bytes, 0..) |b, i| {
        if (b < 0x80) continue;
        try std.json.Stringify.encodeJsonStringChars(bytes[start..i], jws.options, jws.writer);
        var buf: [2]u8 = undefined;
        const n = std.unicode.utf8Encode(b, &buf) catch unreachable;
        try jws.writer.writeAll(buf[0..n]);
        start = i + 1;
    }
    try std.json.Stringify.encodeJsonStringChars(bytes[start..], jws.options, jws.writer);
    try jws.writer.writeByte('"');
    jws.endWriteRaw();
}

/// Returns true when a form field's value must be redacted as `***`
/// (`type="password"` or sensitive `autocomplete` autofill tokens).
pub fn isSensitiveInput(input_type: []const u8, autocomplete: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, input_type, " \t\r\n"), "password")) {
        return true;
    }
    var it = std.mem.tokenizeAny(u8, autocomplete, " \t\r\n");
    while (it.next()) |tok| {
        if (std.ascii.eqlIgnoreCase(tok, "current-password") or
            std.ascii.eqlIgnoreCase(tok, "new-password") or
            std.ascii.eqlIgnoreCase(tok, "one-time-code") or
            std.ascii.eqlIgnoreCase(tok, "cc-number") or
            std.ascii.eqlIgnoreCase(tok, "cc-csc") or
            std.ascii.eqlIgnoreCase(tok, "cc-exp"))
        {
            return true;
        }
    }
    return false;
}

const std = @import("std");
const csp = @import("csp.zig");

const Allocator = std.mem.Allocator;
const Policy = csp.Policy;
const SourceList = csp.SourceList;
const HostSource = csp.HostSource;
const PortMatch = csp.PortMatch;

pub fn parsePolicy(allocator: Allocator, raw_policy: []const u8, from_meta: bool, report_only: bool) !Policy {
    var policy = Policy{
        .raw = try allocator.dupe(u8, raw_policy),
        .from_meta = from_meta,
        .report_only = report_only,
    };
    errdefer policy.deinit(allocator);

    var dir_it = std.mem.splitScalar(u8, raw_policy, ';');
    while (dir_it.next()) |raw_dir| {
        const trimmed = trimCspWhitespace(raw_dir);
        if (trimmed.len == 0) continue;

        const name_end = findCspWhitespace(trimmed) orelse trimmed.len;
        const dir_name = trimmed[0..name_end];
        const value_part = if (name_end < trimmed.len) trimCspWhitespace(trimmed[name_end + 1 ..]) else "";

        if (std.ascii.eqlIgnoreCase(dir_name, "sandbox")) {
            // Per W3C CSP Level 3 §3.3 / §4.2.1: sandbox is ignored in <meta> and Report-Only.
            if (from_meta or report_only) continue;
            // Per W3C CSP Level 3 §2.2.1: duplicate directives in the same policy are ignored.
            if (policy.sandbox_blocks_scripts != null) continue;
            policy.sandbox_blocks_scripts = !sandboxAllowsScripts(value_part);
            continue;
        }

        const slot: ?*?SourceList = blk: {
            if (std.ascii.eqlIgnoreCase(dir_name, "default-src")) break :blk &policy.default_src;
            if (std.ascii.eqlIgnoreCase(dir_name, "script-src")) break :blk &policy.script_src;
            if (std.ascii.eqlIgnoreCase(dir_name, "script-src-elem")) break :blk &policy.script_src_elem;
            if (std.ascii.eqlIgnoreCase(dir_name, "script-src-attr")) break :blk &policy.script_src_attr;
            if (std.ascii.eqlIgnoreCase(dir_name, "base-uri")) break :blk &policy.base_uri;
            if (std.ascii.eqlIgnoreCase(dir_name, "frame-ancestors")) {
                if (from_meta) break :blk null;
                break :blk &policy.frame_ancestors;
            }
            break :blk null;
        };

        const target_slot = slot orelse continue;
        // Per W3C CSP Level 3 §2.2.1: duplicate directives in the same policy are ignored.
        if (target_slot.* != null) continue;

        target_slot.* = try parseSourceList(allocator, value_part);
    }

    return policy;
}

fn sandboxAllowsScripts(raw_value: []const u8) bool {
    var pos: usize = 0;
    while (pos < raw_value.len) {
        while (pos < raw_value.len and isCspWhitespace(raw_value[pos])) : (pos += 1) {}
        if (pos >= raw_value.len) break;
        const start = pos;
        while (pos < raw_value.len and !isCspWhitespace(raw_value[pos])) : (pos += 1) {}
        if (std.ascii.eqlIgnoreCase(raw_value[start..pos], "allow-scripts")) return true;
    }
    return false;
}

fn parseSourceList(allocator: Allocator, raw_value: []const u8) !SourceList {
    var list: SourceList = .{};
    errdefer list.deinit(allocator);

    var pos: usize = 0;
    while (pos < raw_value.len) {
        while (pos < raw_value.len and isCspWhitespace(raw_value[pos])) : (pos += 1) {}
        if (pos >= raw_value.len) break;

        const start = pos;
        while (pos < raw_value.len and !isCspWhitespace(raw_value[pos])) : (pos += 1) {}
        const token = raw_value[start..pos];
        if (token.len == 0) continue;

        if (token.len >= 2 and token[0] == '\'' and token[token.len - 1] == '\'') {
            try parseQuotedSource(allocator, &list, token);
            continue;
        }

        if (std.mem.eql(u8, token, "*")) {
            list.allow_wildcard = true;
            continue;
        }

        if (isSchemeSource(token)) {
            const lower = try std.ascii.allocLowerString(allocator, token[0 .. token.len - 1]);
            errdefer allocator.free(lower);
            try list.schemes.append(allocator, lower);
            continue;
        }

        if (try parseHostSource(allocator, token)) |host_src| {
            var owned = host_src;
            errdefer owned.deinit(allocator);
            try list.hosts.append(allocator, owned);
        }
    }

    return list;
}

fn parseQuotedSource(allocator: Allocator, list: *SourceList, token: []const u8) !void {
    const inner = token[1 .. token.len - 1];
    if (std.ascii.eqlIgnoreCase(inner, "none")) {
        list.has_none = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(inner, "self")) {
        list.allow_self = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(inner, "unsafe-inline")) {
        list.allow_unsafe_inline = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(inner, "unsafe-eval")) {
        list.allow_unsafe_eval = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(inner, "unsafe-hashes")) {
        list.allow_unsafe_hashes = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(inner, "strict-dynamic")) {
        list.strict_dynamic = true;
        return;
    }

    if (inner.len > "nonce-".len and std.ascii.startsWithIgnoreCase(inner, "nonce-")) {
        const val = inner["nonce-".len..];
        if (val.len > 0) {
            try list.nonces.append(allocator, try allocator.dupe(u8, val));
        }
        return;
    }

    if (inner.len > "sha256-".len and std.ascii.startsWithIgnoreCase(inner, "sha256-")) {
        const val = inner["sha256-".len..];
        if (val.len > 0) {
            try list.hashes.append(allocator, .{
                .algo = .sha256,
                .digest_b64 = try allocator.dupe(u8, val),
            });
        }
        return;
    }
    if (inner.len > "sha384-".len and std.ascii.startsWithIgnoreCase(inner, "sha384-")) {
        const val = inner["sha384-".len..];
        if (val.len > 0) {
            try list.hashes.append(allocator, .{
                .algo = .sha384,
                .digest_b64 = try allocator.dupe(u8, val),
            });
        }
        return;
    }
    if (inner.len > "sha512-".len and std.ascii.startsWithIgnoreCase(inner, "sha512-")) {
        const val = inner["sha512-".len..];
        if (val.len > 0) {
            try list.hashes.append(allocator, .{
                .algo = .sha512,
                .digest_b64 = try allocator.dupe(u8, val),
            });
        }
        return;
    }
}

fn isValidSchemeName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return false;
    }
    return true;
}

fn isSchemeSource(token: []const u8) bool {
    if (token.len < 2 or token[token.len - 1] != ':') return false;
    return isValidSchemeName(token[0 .. token.len - 1]);
}

fn parseHostSource(allocator: Allocator, token: []const u8) !?HostSource {
    var rest = token;

    if (std.mem.findAny(u8, rest, "?#") != null) return null;

    var scheme_slice: ?[]const u8 = null;
    if (std.mem.find(u8, rest, "://")) |sep| {
        const cand = rest[0..sep];
        if (!isValidSchemeName(cand)) return null;
        scheme_slice = cand;
        rest = rest[sep + 3 ..];
    }

    if (rest.len == 0) return null;

    var path_slice: ?[]const u8 = null;
    var authority = rest;
    if (std.mem.findScalar(u8, rest, '/')) |slash| {
        authority = rest[0..slash];
        path_slice = rest[slash..];
    }
    if (authority.len == 0) return null;

    var host_slice: []const u8 = authority;
    var port_match: PortMatch = .implicit;

    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return null;
        host_slice = authority[1..close];
        if (host_slice.len == 0) return null;
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return null;
            port_match = parsePortMatch(after[1..]) orelse return null;
        }
    } else if (std.mem.findScalar(u8, authority, ':')) |colon| {
        host_slice = authority[0..colon];
        port_match = parsePortMatch(authority[colon + 1 ..]) orelse return null;
    }

    if (std.mem.eql(u8, host_slice, "*.")) return null;
    host_slice = std.mem.trimEnd(u8, host_slice, ".");
    if (!isValidHostPattern(host_slice)) return null;

    const owned_scheme: ?[]const u8 = if (scheme_slice) |s| try std.ascii.allocLowerString(allocator, s) else null;
    errdefer if (owned_scheme) |s| allocator.free(s);

    const owned_host = try std.ascii.allocLowerString(allocator, host_slice);
    errdefer allocator.free(owned_host);

    const owned_path: ?[]const u8 = if (path_slice) |p| try allocator.dupe(u8, p) else null;
    errdefer if (owned_path) |p| allocator.free(p);

    return HostSource{
        .scheme = owned_scheme,
        .host = owned_host,
        .port = port_match,
        .path = owned_path,
    };
}

fn parsePortMatch(port_str: []const u8) ?PortMatch {
    if (port_str.len == 0) return null;
    if (std.mem.eql(u8, port_str, "*")) return .any;
    const port_num = std.fmt.parseInt(u16, port_str, 10) catch return null;
    return .{ .exact = port_num };
}

fn isValidHostPattern(host: []const u8) bool {
    if (host.len == 0) return false;
    if (std.mem.eql(u8, host, "*")) return true;

    const body = if (std.mem.startsWith(u8, host, "*.")) host[2..] else host;
    if (body.len == 0) return false;

    for (body) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == ':';
        if (!ok) return false;
    }
    return true;
}

const ParsedUrl = struct {
    scheme: []const u8,
    host: []const u8,
    port: ?u16,
    path: []const u8,
};

pub fn matchesUrl(list: *const SourceList, doc_origin: []const u8, raw_url: []const u8) bool {
    if (list.has_none) return false;

    const doc = parseOriginOrUrl(doc_origin);
    const target = parseTargetUrl(raw_url, doc) orelse return false;

    if (list.allow_self) {
        if (doc) |origin| {
            if (matchesSelf(origin, target)) return true;
        }
    }

    if (list.allow_wildcard) {
        if (isNetworkScheme(target.scheme)) return true;
        if (doc) |origin| {
            if (origin.scheme.len > 0 and std.ascii.eqlIgnoreCase(target.scheme, origin.scheme)) {
                return true;
            }
        }
    }

    for (list.schemes.items) |scheme| {
        if (matchesScheme(scheme, target.scheme)) return true;
    }

    for (list.hosts.items) |*host_src| {
        if (matchesHostSource(host_src, doc, target)) return true;
    }

    return false;
}

fn defaultPortForScheme(scheme: []const u8) ?u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "http") or std.ascii.eqlIgnoreCase(scheme, "ws")) return 80;
    if (std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "wss")) return 443;
    if (std.ascii.eqlIgnoreCase(scheme, "ftp")) return 21;
    return null;
}

fn isNetworkScheme(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "http") or
        std.ascii.eqlIgnoreCase(scheme, "https") or
        std.ascii.eqlIgnoreCase(scheme, "ws") or
        std.ascii.eqlIgnoreCase(scheme, "wss") or
        std.ascii.eqlIgnoreCase(scheme, "ftp");
}

fn parseOriginOrUrl(raw: []const u8) ?ParsedUrl {
    const trimmed = trimCspWhitespace(raw);
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "null")) return null;
    return parseAbsoluteUrl(trimmed);
}

fn parseAbsoluteUrl(raw: []const u8) ?ParsedUrl {
    const colon = std.mem.findScalar(u8, raw, ':') orelse return null;
    const scheme = raw[0..colon];
    if (!isValidSchemeName(scheme)) return null;

    const after_colon = raw[colon + 1 ..];
    if (std.mem.startsWith(u8, after_colon, "//")) {
        return parseAuthorityAndPath(scheme, after_colon[2..]);
    }

    return .{
        .scheme = scheme,
        .host = "",
        .port = null,
        .path = "",
    };
}

fn parseAuthorityAndPath(scheme: []const u8, after_slashes: []const u8) ?ParsedUrl {
    const path_or_qf = std.mem.findAny(u8, after_slashes, "/?#") orelse after_slashes.len;
    var authority = after_slashes[0..path_or_qf];

    if (std.mem.findScalarLast(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }
    if (authority.len == 0) return null;

    var host: []const u8 = authority;
    var explicit_port: ?u16 = null;

    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return null;
        host = authority[1..close];
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return null;
            if (after.len > 1) {
                explicit_port = std.fmt.parseInt(u16, after[1..], 10) catch return null;
            }
        }
    } else if (std.mem.findScalarLast(u8, authority, ':')) |colon| {
        const port_part = authority[colon + 1 ..];
        host = authority[0..colon];
        if (port_part.len > 0) {
            explicit_port = std.fmt.parseInt(u16, port_part, 10) catch return null;
        }
    }

    host = std.mem.trimEnd(u8, host, ".");
    if (host.len == 0) return null;

    const rest = after_slashes[path_or_qf..];
    const path: []const u8 = if (rest.len > 0 and rest[0] == '/') blk: {
        const qf = std.mem.findAny(u8, rest, "?#") orelse rest.len;
        break :blk rest[0..qf];
    } else "/";

    return .{
        .scheme = scheme,
        .host = host,
        .port = explicit_port orelse defaultPortForScheme(scheme),
        .path = path,
    };
}

fn parseTargetUrl(raw_url: []const u8, doc_origin: ?ParsedUrl) ?ParsedUrl {
    const trimmed = trimCspWhitespace(raw_url);
    if (trimmed.len == 0) return null;

    if (std.mem.startsWith(u8, trimmed, "//")) {
        const doc = doc_origin orelse return null;
        return parseAuthorityAndPath(doc.scheme, trimmed[2..]);
    }

    if (parseAbsoluteUrl(trimmed)) |abs| {
        return abs;
    }

    const doc = doc_origin orelse return null;
    if (doc.host.len == 0) return null;

    const qf = std.mem.findAny(u8, trimmed, "?#") orelse trimmed.len;
    const rel_path = trimmed[0..qf];
    return .{
        .scheme = doc.scheme,
        .host = doc.host,
        .port = doc.port,
        .path = if (rel_path.len > 0) rel_path else "/",
    };
}

fn matchesScheme(policy_scheme: []const u8, target_scheme: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(policy_scheme, target_scheme)) return true;
    // Per W3C CSP Level 3 §6.6.2.6: http: matches https:, ws: matches wss:.
    if (std.ascii.eqlIgnoreCase(policy_scheme, "http") and std.ascii.eqlIgnoreCase(target_scheme, "https")) return true;
    if (std.ascii.eqlIgnoreCase(policy_scheme, "ws") and std.ascii.eqlIgnoreCase(target_scheme, "wss")) return true;
    return false;
}

fn matchesSelf(doc: ParsedUrl, target: ParsedUrl) bool {
    if (doc.host.len == 0 or target.host.len == 0) return false;
    if (!std.ascii.eqlIgnoreCase(doc.host, target.host)) return false;

    if (std.ascii.eqlIgnoreCase(doc.scheme, target.scheme)) {
        return doc.port == target.port;
    }

    // Per W3C CSP Level 3 §6.6.2.5: 'self' allows http -> https upgrade on default ports.
    if (std.ascii.eqlIgnoreCase(doc.scheme, "http") and
        std.ascii.eqlIgnoreCase(target.scheme, "https") and
        doc.port == 80 and target.port == 443)
    {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(doc.scheme, "ws") and
        std.ascii.eqlIgnoreCase(target.scheme, "wss") and
        doc.port == 80 and target.port == 443)
    {
        return true;
    }
    return false;
}

fn matchesHostPattern(pattern: []const u8, target_host: []const u8) bool {
    if (target_host.len == 0) return false;
    if (std.mem.eql(u8, pattern, "*")) return true;

    if (std.mem.startsWith(u8, pattern, "*.")) {
        const suffix = pattern[1..];
        if (target_host.len <= suffix.len) return false;
        return std.ascii.eqlIgnoreCase(target_host[target_host.len - suffix.len ..], suffix);
    }

    return std.ascii.eqlIgnoreCase(pattern, target_host);
}

fn matchesHostSource(expr: *const HostSource, doc_origin: ?ParsedUrl, target: ParsedUrl) bool {
    if (target.host.len == 0) return false;

    if (expr.scheme) |s| {
        if (!matchesScheme(s, target.scheme)) return false;
    } else {
        if (doc_origin) |doc| {
            if (!matchesScheme(doc.scheme, target.scheme)) return false;
        } else {
            if (!isNetworkScheme(target.scheme)) return false;
        }
    }

    if (!matchesHostPattern(expr.host, target.host)) return false;

    const target_default_port = defaultPortForScheme(target.scheme);
    switch (expr.port) {
        .any => {},
        .implicit => {
            const def_port = target_default_port orelse return false;
            if (target.port != def_port) return false;
        },
        .exact => |expected_port| {
            const upgraded_default = expected_port == 80 and
                std.ascii.eqlIgnoreCase(target.scheme, "https") and
                target.port == 443 and
                (expr.scheme == null or std.ascii.eqlIgnoreCase(expr.scheme.?, "http"));
            if (target.port != expected_port and !upgraded_default) return false;
        },
    }

    if (expr.path) |expected_path| {
        var norm_buf: [2048]u8 = undefined;
        const norm_target_path = normalizePath(target.path, &norm_buf);
        if (expected_path.len > 0 and expected_path[expected_path.len - 1] == '/') {
            if (!std.mem.startsWith(u8, norm_target_path, expected_path)) return false;
        } else {
            if (!std.mem.eql(u8, norm_target_path, expected_path)) return false;
        }
    }

    return true;
}

/// Normalizes dot segments (`/./`, `/../`) in a URL path into `buf` to prevent
/// traversal bypasses against CSP path-prefix directives.
fn normalizePath(raw_path: []const u8, buf: []u8) []const u8 {
    if (raw_path.len == 0) return "/";

    var segments: [128][]const u8 = undefined;
    var seg_count: usize = 0;

    const starts_with_slash = raw_path[0] == '/';
    const input = if (starts_with_slash) raw_path[1..] else raw_path;
    var trailing_slash = raw_path[raw_path.len - 1] == '/';

    var it = std.mem.splitScalar(u8, input, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) {
            if (std.mem.eql(u8, seg, ".")) trailing_slash = true;
            continue;
        }
        if (std.mem.eql(u8, seg, "..")) {
            if (seg_count > 0) seg_count -= 1;
            trailing_slash = true;
            continue;
        }
        trailing_slash = false;
        if (seg_count < segments.len) {
            segments[seg_count] = seg;
            seg_count += 1;
        } else {
            return raw_path;
        }
    }

    if (raw_path[raw_path.len - 1] == '/') trailing_slash = true;

    if (seg_count == 0) return "/";

    var out_len: usize = 0;
    for (segments[0..seg_count]) |seg| {
        if (out_len + 1 + seg.len >= buf.len) return raw_path;
        buf[out_len] = '/';
        out_len += 1;
        @memcpy(buf[out_len .. out_len + seg.len], seg);
        out_len += seg.len;
    }
    if (trailing_slash) {
        if (out_len + 1 >= buf.len) return raw_path;
        buf[out_len] = '/';
        out_len += 1;
    }
    return buf[0..out_len];
}

/// Returns the script body after `javascript:` if `raw_url` has a `javascript:` scheme
/// (handling leading C0/space controls and ASCII tab/CR/LF inside the scheme per WHATWG URL).
pub fn extractJavaScriptUrlBody(raw_url: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < raw_url.len and raw_url[i] <= 0x20) : (i += 1) {}

    const prefix = "javascript:";
    var matched: usize = 0;
    while (i < raw_url.len and matched < prefix.len) : (i += 1) {
        const c = raw_url[i];
        if (c == '\t' or c == '\n' or c == '\r') continue;
        if (std.ascii.toLower(c) != prefix[matched]) return null;
        matched += 1;
    }
    if (matched != prefix.len) return null;
    return raw_url[i..];
}

pub fn eqlBase64Digest(canonical_std: []const u8, candidate: []const u8) bool {
    if (canonical_std.len != candidate.len) return false;
    for (canonical_std, candidate) |a, b| {
        const norm_b: u8 = switch (b) {
            '-' => '+',
            '_' => '/',
            else => b,
        };
        if (a != norm_b) return false;
    }
    return true;
}

fn isCspWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\x0c' or c == '\r';
}

pub fn trimCspWhitespace(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\x0c\r");
}

fn findCspWhitespace(s: []const u8) ?usize {
    for (s, 0..) |c, idx| {
        if (isCspWhitespace(c)) return idx;
    }
    return null;
}

pub fn truncateUtf8(data: []const u8, max_bytes: usize) []const u8 {
    if (data.len <= max_bytes) return data;
    var end = max_bytes;
    var back: usize = 0;
    while (back < 3 and end > 0 and (data[end] & 0xC0) == 0x80) : (back += 1) {
        end -= 1;
    }
    if (end == 0) return data[0..max_bytes];
    return data[0..end];
}

const std = @import("std");
const builtin = @import("builtin");
const parser = @import("csp_parser.zig");

const Allocator = std.mem.Allocator;

pub const MAX_VIOLATIONS: usize = 64;
pub const MAX_POLICIES: usize = 64;
pub const MAX_SAMPLE_LEN: usize = 160;

pub const Violation = struct {
    directive: []const u8,
    blocked_uri: []const u8,
    sample: []const u8,
    policy: []const u8,
    report_only: bool = false,

    pub fn deinit(self: *const Violation, allocator: Allocator) void {
        allocator.free(self.directive);
        allocator.free(self.blocked_uri);
        allocator.free(self.sample);
        allocator.free(self.policy);
    }
};

pub const HashAlgo = enum {
    sha256,
    sha384,
    sha512,
};

pub const HashSource = struct {
    algo: HashAlgo,
    digest_b64: []const u8,

    fn deinit(self: *const HashSource, allocator: Allocator) void {
        allocator.free(self.digest_b64);
    }
};

pub const PortMatch = union(enum) {
    implicit,
    any,
    exact: u16,
};

pub const HostSource = struct {
    scheme: ?[]const u8 = null,
    host: []const u8,
    port: PortMatch = .implicit,
    path: ?[]const u8 = null,

    pub fn deinit(self: *const HostSource, allocator: Allocator) void {
        if (self.scheme) |s| allocator.free(s);
        allocator.free(self.host);
        if (self.path) |p| allocator.free(p);
    }
};

pub const SourceList = struct {
    has_none: bool = false,
    allow_self: bool = false,
    allow_wildcard: bool = false,
    allow_unsafe_inline: bool = false,
    allow_unsafe_eval: bool = false,
    allow_unsafe_hashes: bool = false,
    strict_dynamic: bool = false,
    nonces: std.ArrayList([]const u8) = .empty,
    hashes: std.ArrayList(HashSource) = .empty,
    schemes: std.ArrayList([]const u8) = .empty,
    hosts: std.ArrayList(HostSource) = .empty,

    pub fn deinit(self: *SourceList, allocator: Allocator) void {
        for (self.nonces.items) |n| allocator.free(n);
        self.nonces.deinit(allocator);
        for (self.hashes.items) |*h| h.deinit(allocator);
        self.hashes.deinit(allocator);
        for (self.schemes.items) |s| allocator.free(s);
        self.schemes.deinit(allocator);
        for (self.hosts.items) |*h| h.deinit(allocator);
        self.hosts.deinit(allocator);
    }

    pub fn matchesNonce(self: *const SourceList, nonce: []const u8) bool {
        if (nonce.len == 0) return false;
        for (self.nonces.items) |expected| {
            if (std.mem.eql(u8, expected, nonce)) return true;
        }
        return false;
    }

    pub fn matchesHash(self: *const SourceList, source: []const u8) bool {
        if (self.hashes.items.len == 0) return false;

        var computed_sha256 = false;
        var b64_sha256: [std.base64.standard.Encoder.calcSize(32)]u8 = undefined;

        var computed_sha384 = false;
        var b64_sha384: [std.base64.standard.Encoder.calcSize(48)]u8 = undefined;

        var computed_sha512 = false;
        var b64_sha512: [std.base64.standard.Encoder.calcSize(64)]u8 = undefined;

        for (self.hashes.items) |h| {
            const actual: []const u8 = switch (h.algo) {
                .sha256 => blk: {
                    if (!computed_sha256) {
                        var digest: [32]u8 = undefined;
                        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
                        _ = std.base64.standard.Encoder.encode(&b64_sha256, &digest);
                        computed_sha256 = true;
                    }
                    break :blk &b64_sha256;
                },
                .sha384 => blk: {
                    if (!computed_sha384) {
                        var digest: [48]u8 = undefined;
                        std.crypto.hash.sha2.Sha384.hash(source, &digest, .{});
                        _ = std.base64.standard.Encoder.encode(&b64_sha384, &digest);
                        computed_sha384 = true;
                    }
                    break :blk &b64_sha384;
                },
                .sha512 => blk: {
                    if (!computed_sha512) {
                        var digest: [64]u8 = undefined;
                        std.crypto.hash.sha2.Sha512.hash(source, &digest, .{});
                        _ = std.base64.standard.Encoder.encode(&b64_sha512, &digest);
                        computed_sha512 = true;
                    }
                    break :blk &b64_sha512;
                },
            };
            if (parser.eqlBase64Digest(actual, h.digest_b64)) return true;
        }
        return false;
    }

    pub fn allowsUnsafeInline(self: *const SourceList, is_script_attr_directive: bool) bool {
        if (!self.allow_unsafe_inline) return false;
        if (self.nonces.items.len > 0 or self.hashes.items.len > 0) return false;
        if (!is_script_attr_directive and self.strict_dynamic) return false;
        return true;
    }

    pub fn matchesUrl(self: *const SourceList, doc_origin: []const u8, raw_url: []const u8) bool {
        return parser.matchesUrl(self, doc_origin, raw_url);
    }
};

pub const Policy = struct {
    raw: []const u8,
    from_meta: bool,
    report_only: bool,
    default_src: ?SourceList = null,
    script_src: ?SourceList = null,
    script_src_elem: ?SourceList = null,
    script_src_attr: ?SourceList = null,
    base_uri: ?SourceList = null,
    frame_ancestors: ?SourceList = null,
    sandbox_blocks_scripts: ?bool = null,

    pub fn deinit(self: *Policy, allocator: Allocator) void {
        allocator.free(self.raw);
        if (self.default_src) |*d| d.deinit(allocator);
        if (self.script_src) |*d| d.deinit(allocator);
        if (self.script_src_elem) |*d| d.deinit(allocator);
        if (self.script_src_attr) |*d| d.deinit(allocator);
        if (self.base_uri) |*d| d.deinit(allocator);
        if (self.frame_ancestors) |*d| d.deinit(allocator);
    }

    const EffectiveDirective = struct {
        name: []const u8,
        list: *const SourceList,
        is_script_attr_directive: bool = false,
    };

    fn effectiveScriptElem(self: *const Policy) ?EffectiveDirective {
        if (self.script_src_elem) |*d| return .{ .name = "script-src-elem", .list = d };
        if (self.script_src) |*d| return .{ .name = "script-src", .list = d };
        if (self.default_src) |*d| return .{ .name = "default-src", .list = d };
        return null;
    }

    fn effectiveScriptAttr(self: *const Policy) ?EffectiveDirective {
        if (self.script_src_attr) |*d| return .{ .name = "script-src-attr", .list = d, .is_script_attr_directive = true };
        if (self.script_src) |*d| return .{ .name = "script-src", .list = d };
        if (self.default_src) |*d| return .{ .name = "default-src", .list = d };
        return null;
    }

    fn effectiveEval(self: *const Policy) ?EffectiveDirective {
        if (self.script_src) |*d| return .{ .name = "script-src", .list = d };
        if (self.default_src) |*d| return .{ .name = "default-src", .list = d };
        return null;
    }
};

pub const CspState = struct {
    allocator: Allocator,
    enabled: bool = true,
    inherited_sandbox_blocks_scripts: bool = false,
    policies: std.ArrayList(Policy) = .empty,
    raw_policies: std.ArrayList([]const u8) = .empty,
    violation_list: std.ArrayList(Violation) = .empty,

    pub fn init(allocator: Allocator) CspState {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CspState) void {
        self.reset();
        self.policies.deinit(self.allocator);
        self.raw_policies.deinit(self.allocator);
        self.violation_list.deinit(self.allocator);
    }

    pub fn reset(self: *CspState) void {
        self.inherited_sandbox_blocks_scripts = false;
        for (self.policies.items) |*p| p.deinit(self.allocator);
        self.policies.clearRetainingCapacity();

        for (self.raw_policies.items) |r| self.allocator.free(r);
        self.raw_policies.clearRetainingCapacity();

        self.clearViolations();
    }

    pub fn violations(self: *const CspState) []const Violation {
        return self.violation_list.items;
    }

    pub fn clearViolations(self: *CspState) void {
        for (self.violation_list.items) |*v| v.deinit(self.allocator);
        self.violation_list.clearRetainingCapacity();
    }

    pub fn rawPolicies(self: *const CspState) []const []const u8 {
        return self.raw_policies.items;
    }

    pub fn hasEnforcedPolicies(self: *const CspState) bool {
        for (self.policies.items) |p| {
            if (!p.report_only) return true;
        }
        return false;
    }

    pub fn inheritSandboxBlock(self: *CspState) void {
        self.inherited_sandbox_blocks_scripts = true;
    }

    pub fn sandboxBlocksScripts(self: *const CspState) bool {
        return self.sandboxBlockPolicyRaw() != null;
    }

    fn sandboxBlockPolicyRaw(self: *const CspState) ?[]const u8 {
        if (!self.enabled) return null;
        for (self.policies.items) |p| {
            if (!p.report_only and p.sandbox_blocks_scripts == true) return p.raw;
        }
        if (self.inherited_sandbox_blocks_scripts) return "sandbox";
        return null;
    }

    /// Inherits a creator browsing context's policy container (W3C CSP Level 3 §7.2)
    /// into an `about:blank`, `about:srcdoc`, `blob:`, or `javascript:` document.
    /// Existing violations on `self` remain independent from `parent`.
    pub fn inheritFrom(self: *CspState, parent: *const CspState) !void {
        self.reset();
        self.enabled = parent.enabled;
        if (!parent.enabled) return;
        self.inherited_sandbox_blocks_scripts = parent.sandboxBlocksScripts();

        for (parent.raw_policies.items) |raw| {
            if (self.raw_policies.items.len >= MAX_POLICIES) break;
            const duped = try self.allocator.dupe(u8, raw);
            errdefer self.allocator.free(duped);
            try self.raw_policies.append(self.allocator, duped);
        }

        for (parent.policies.items) |*p| {
            if (self.policies.items.len >= MAX_POLICIES) break;
            var cloned = try parser.parsePolicy(self.allocator, p.raw, p.from_meta, p.report_only);
            errdefer cloned.deinit(self.allocator);
            try self.policies.append(self.allocator, cloned);
        }
    }

    /// Parses a `Content-Security-Policy`, `Content-Security-Policy-Report-Only`,
    /// or `<meta http-equiv="Content-Security-Policy">` value into one or more
    /// independent `Policy` entries (split on `,` per W3C CSP Level 3).
    pub fn addHeader(self: *CspState, raw_header: []const u8, from_meta: bool, report_only: bool) !void {
        const trimmed_header = parser.trimCspWhitespace(raw_header);
        if (trimmed_header.len == 0) return;

        if (self.raw_policies.items.len < MAX_POLICIES) {
            var is_dup = false;
            for (self.raw_policies.items) |existing| {
                if (std.mem.eql(u8, existing, trimmed_header)) {
                    is_dup = true;
                    break;
                }
            }
            if (!is_dup) {
                try self.raw_policies.append(self.allocator, try self.allocator.dupe(u8, trimmed_header));
            }
        }

        var policy_it = std.mem.splitScalar(u8, trimmed_header, ',');
        while (policy_it.next()) |raw_policy_part| {
            if (self.policies.items.len >= MAX_POLICIES) break;
            const trimmed_policy = parser.trimCspWhitespace(raw_policy_part);
            if (trimmed_policy.len == 0) continue;

            var policy = try parser.parsePolicy(self.allocator, trimmed_policy, from_meta, report_only);
            errdefer policy.deinit(self.allocator);
            try self.policies.append(self.allocator, policy);
        }
    }

    /// Gate for `<script>` elements (both external and inline).
    /// Effective directive fallback chain: `script-src-elem` -> `script-src` -> `default-src`.
    pub fn checkScriptElem(
        self: *CspState,
        doc_origin: []const u8,
        script_url: ?[]const u8,
        nonce: ?[]const u8,
        inline_source: ?[]const u8,
        parser_inserted: bool,
        trust_propagated: bool,
    ) bool {
        if (!self.enabled) return true;

        const is_external = if (script_url) |u| u.len > 0 else false;
        if (self.sandboxBlockPolicyRaw()) |raw| {
            const blocked_uri = if (is_external) script_url.? else "inline";
            const sample = if (is_external) "" else (inline_source orelse "");
            self.recordViolation("sandbox", blocked_uri, sample, raw, false);
            return false;
        }
        var allowed = true;

        for (self.policies.items) |*policy| {
            const eff = policy.effectiveScriptElem() orelse continue;
            const dir = eff.list;

            const policy_allows = blk: {
                if (dir.has_none) break :blk false;

                if (is_external) {
                    const url = script_url.?;
                    if (nonce) |n| {
                        if (dir.matchesNonce(n)) break :blk true;
                    }
                    if (dir.strict_dynamic) {
                        break :blk !parser_inserted and trust_propagated;
                    }
                    break :blk dir.matchesUrl(doc_origin, url);
                } else {
                    if (nonce) |n| {
                        if (dir.matchesNonce(n)) break :blk true;
                    }
                    if (inline_source) |src| {
                        if (dir.matchesHash(src)) break :blk true;
                    }
                    break :blk dir.allowsUnsafeInline(false);
                }
            };

            if (!policy_allows) {
                const blocked_uri = if (is_external) script_url.? else "inline";
                const sample = if (is_external) "" else (inline_source orelse "");
                self.recordViolation(eff.name, blocked_uri, sample, policy.raw, policy.report_only);
                if (!policy.report_only) {
                    allowed = false;
                }
            }
        }

        return allowed;
    }

    /// Gate for inline event handler attributes (e.g. `onerror=...`, `onclick=...`).
    /// Effective directive fallback chain: `script-src-attr` -> `script-src` -> `default-src`.
    pub fn checkScriptAttr(
        self: *CspState,
        doc_origin: []const u8,
        attr_source: []const u8,
    ) bool {
        _ = doc_origin;
        if (!self.enabled) return true;

        if (self.sandboxBlockPolicyRaw()) |raw| {
            self.recordViolation("sandbox", "inline", attr_source, raw, false);
            return false;
        }

        var allowed = true;
        for (self.policies.items) |*policy| {
            const eff = policy.effectiveScriptAttr() orelse continue;
            const dir = eff.list;

            const policy_allows = blk: {
                if (dir.has_none) break :blk false;
                if (dir.allow_unsafe_hashes and dir.matchesHash(attr_source)) break :blk true;
                break :blk dir.allowsUnsafeInline(eff.is_script_attr_directive);
            };

            if (!policy_allows) {
                self.recordViolation(eff.name, "inline", attr_source, policy.raw, policy.report_only);
                if (!policy.report_only) {
                    allowed = false;
                }
            }
        }

        return allowed;
    }

    /// Gate for `javascript:` URL execution.
    /// Non-`javascript:` URLs are always allowed.
    /// Effective directive fallback chain: `script-src-attr` -> `script-src` -> `default-src`.
    pub fn checkJavaScriptURL(
        self: *CspState,
        doc_origin: []const u8,
        raw_url: []const u8,
    ) bool {
        _ = doc_origin;
        if (!self.enabled) return true;

        const js_body = parser.extractJavaScriptUrlBody(raw_url) orelse return true;
        if (self.sandboxBlockPolicyRaw()) |raw| {
            self.recordViolation("sandbox", "javascript:", js_body, raw, false);
            return false;
        }

        var allowed = true;
        for (self.policies.items) |*policy| {
            const eff = policy.effectiveScriptAttr() orelse continue;
            const dir = eff.list;

            const policy_allows = blk: {
                if (dir.has_none) break :blk false;
                if (dir.allow_unsafe_hashes and dir.matchesHash(js_body)) break :blk true;
                break :blk dir.allowsUnsafeInline(eff.is_script_attr_directive);
            };

            if (!policy_allows) {
                self.recordViolation(eff.name, "javascript:", js_body, policy.raw, policy.report_only);
                if (!policy.report_only) {
                    allowed = false;
                }
            }
        }

        return allowed;
    }

    /// Gate for `eval()`, `new Function()`, and string `setTimeout`/`setInterval`.
    /// Effective directive fallback chain: `script-src` -> `default-src`.
    pub fn allowEval(self: *CspState, record_violation: bool, sample: []const u8) bool {
        if (!self.enabled) return true;

        if (self.sandboxBlockPolicyRaw()) |raw| {
            if (record_violation) {
                self.recordViolation("sandbox", "eval", sample, raw, false);
            }
            return false;
        }

        var allowed = true;
        for (self.policies.items) |*policy| {
            const eff = policy.effectiveEval() orelse continue;
            const dir = eff.list;
            const policy_allows = !dir.has_none and dir.allow_unsafe_eval;

            if (!policy_allows) {
                if (record_violation) {
                    self.recordViolation(eff.name, "eval", sample, policy.raw, policy.report_only);
                }
                if (!policy.report_only) {
                    allowed = false;
                }
            }
        }

        return allowed;
    }

    /// Side-effect-free query used to synchronize V8's `Context::AllowCodeGenerationFromStrings`.
    pub fn shouldAllowV8CodeGen(self: *const CspState) bool {
        if (!self.enabled) return true;
        if (self.sandboxBlocksScripts()) return false;

        for (self.policies.items) |*policy| {
            if (policy.report_only) continue;
            const eff = policy.effectiveEval() orelse continue;
            const dir = eff.list;
            if (dir.has_none or !dir.allow_unsafe_eval) {
                return false;
            }
        }

        return true;
    }

    /// Gate for `<base href="...">` against `base-uri` (does not fall back to `default-src`).
    pub fn checkBaseUri(self: *CspState, doc_origin: []const u8, base_url: []const u8) bool {
        if (!self.enabled) return true;

        var allowed = true;
        for (self.policies.items) |*policy| {
            const dir = if (policy.base_uri) |*d| d else continue;
            const policy_allows = !dir.has_none and dir.matchesUrl(doc_origin, base_url);
            if (!policy_allows) {
                self.recordViolation("base-uri", base_url, "", policy.raw, policy.report_only);
                if (!policy.report_only) {
                    allowed = false;
                }
            }
        }

        return allowed;
    }

    /// Gate for embedding ancestors against `frame-ancestors` (ignored in `<meta>`,
    /// does not fall back to `default-src`).
    pub fn checkFrameAncestors(self: *CspState, doc_origin: []const u8, ancestor_origin: []const u8) bool {
        if (!self.enabled) return true;

        var allowed = true;
        for (self.policies.items) |*policy| {
            const dir = if (policy.frame_ancestors) |*d| d else continue;
            const policy_allows = !dir.has_none and dir.matchesUrl(doc_origin, ancestor_origin);
            if (!policy_allows) {
                self.recordViolation("frame-ancestors", ancestor_origin, "", policy.raw, policy.report_only);
                if (!policy.report_only) {
                    allowed = false;
                }
            }
        }

        return allowed;
    }

    fn recordViolation(
        self: *CspState,
        directive: []const u8,
        blocked_uri: []const u8,
        sample: []const u8,
        policy_raw: []const u8,
        report_only: bool,
    ) void {
        if (self.violation_list.items.len >= MAX_VIOLATIONS) return;
        self.recordViolationInner(directive, blocked_uri, sample, policy_raw, report_only) catch {};
    }

    fn recordViolationInner(
        self: *CspState,
        directive: []const u8,
        blocked_uri: []const u8,
        sample: []const u8,
        policy_raw: []const u8,
        report_only: bool,
    ) !void {
        const dir_copy = try self.allocator.dupe(u8, directive);
        errdefer self.allocator.free(dir_copy);

        const uri_copy = try self.allocator.dupe(u8, parser.truncateUtf8(blocked_uri, 512));
        errdefer self.allocator.free(uri_copy);

        const sample_copy = try self.allocator.dupe(u8, parser.truncateUtf8(sample, MAX_SAMPLE_LEN));
        errdefer self.allocator.free(sample_copy);

        const policy_copy = try self.allocator.dupe(u8, policy_raw);
        errdefer self.allocator.free(policy_copy);

        try self.violation_list.append(self.allocator, .{
            .directive = dir_copy,
            .blocked_uri = uri_copy,
            .sample = sample_copy,
            .policy = policy_copy,
            .report_only = report_only,
        });
    }
};

// ---------------------------------------------------------------------------
// V8 AllowCodeGenerationFromStrings cross-.a / .so compatibility wrapper
// ---------------------------------------------------------------------------

const V8AllowCodeGenFn = *const fn (*anyopaque, bool) callconv(.c) void;
const V8_ALLOW_CODE_GEN_SYMBOL: [*:0]const u8 = "_ZN2v87Context30AllowCodeGenerationFromStringsEb";

// Atomic cache for resolved symbol pointer: 0 = uninitialized, 1 = unavailable, else fn ptr.
var cached_v8_allow_code_gen: std.atomic.Value(usize) = .init(0);

fn resolveV8AllowCodeGenFn() ?V8AllowCodeGenFn {
    const cached = cached_v8_allow_code_gen.load(.acquire);
    if (cached == 1) return null;
    if (cached != 0) return @ptrFromInt(cached);

    var resolved: ?V8AllowCodeGenFn = null;

    // On LLVM Linux builds (static libc_v8.a release builds), weak extern
    // resolves directly to the `T` symbol in libc_v8.a without requiring -rdynamic,
    // and cleanly resolves to null when absent (e.g. shared libc_v8.so or unit tests).
    // Zig's self-hosted x86_64 backend does not yet support undefined weak externs,
    // so only emit it under the LLVM backend.
    if (comptime builtin.zig_backend == .stage2_llvm and builtin.os.tag == .linux) {
        if (@extern(?V8AllowCodeGenFn, .{
            .name = "_ZN2v87Context30AllowCodeGenerationFromStringsEb",
            .linkage = .weak,
        })) |func| {
            resolved = func;
        }
    }

    if (resolved == null and comptime builtin.link_libc) {
        const rtld_default: ?*anyopaque = switch (builtin.os.tag) {
            .macos, .ios, .tvos, .watchos, .visionos => @ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))),
            else => null,
        };
        if (std.c.dlsym(rtld_default, V8_ALLOW_CODE_GEN_SYMBOL)) |raw| {
            resolved = @ptrCast(@alignCast(raw));
        }
    }

    const store_val: usize = if (resolved) |f| @intFromPtr(f) else 1;
    cached_v8_allow_code_gen.store(store_val, .release);
    return resolved;
}

/// Invokes V8's native `v8::Context::AllowCodeGenerationFromStrings(bool)` on `v8_ctx_ptr`
/// when the symbol is linked/exported (static `libc_v8.a` or dynamic builds exposing it).
/// Returns `true` if the native V8 gate was applied, or `false` if the symbol is not
/// available (e.g. debug `libc_v8.so`), signaling the caller to apply JS-layer fallback.
pub fn applyV8CodeGenPolicy(v8_ctx_ptr: *anyopaque, allow: bool) bool {
    const func = resolveV8AllowCodeGenFn() orelse return false;
    func(v8_ctx_ptr, allow);
    return true;
}

pub fn hasNativeV8CodeGenGate() bool {
    return resolveV8AllowCodeGenFn() != null;
}

/// C++ ABI mirror of `v8::ModifyCodeGenerationFromStringsResult`:
/// `{ bool codegen_allowed; v8::MaybeLocal<v8::String> modified_source; }`.
pub const V8ModifyCodeGenResult = extern struct {
    codegen_allowed: bool,
    modified_source: ?*const anyopaque = null,
};

pub const V8ModifyCodeGenCallback = *const fn (
    v8_context: *const anyopaque,
    v8_source: *const anyopaque,
    is_code_like: bool,
) callconv(.c) V8ModifyCodeGenResult;

const V8SetModifyCodeGenFn = *const fn (*anyopaque, ?V8ModifyCodeGenCallback) callconv(.c) void;
const V8_SET_MODIFY_CODE_GEN_SYMBOL: [*:0]const u8 =
    "_ZN2v87Isolate42SetModifyCodeGenerationFromStringsCallbackEPFNS_37ModifyCodeGenerationFromStringsResultENS_5LocalINS_7ContextEEENS2_INS_5ValueEEEbE";

var cached_v8_set_modify_code_gen: std.atomic.Value(usize) = .init(0);

fn resolveV8SetModifyCodeGenFn() ?V8SetModifyCodeGenFn {
    const cached = cached_v8_set_modify_code_gen.load(.acquire);
    if (cached == 1) return null;
    if (cached != 0) return @ptrFromInt(cached);

    var resolved: ?V8SetModifyCodeGenFn = null;

    if (comptime builtin.zig_backend == .stage2_llvm and builtin.os.tag == .linux) {
        if (@extern(?V8SetModifyCodeGenFn, .{
            .name = "_ZN2v87Isolate42SetModifyCodeGenerationFromStringsCallbackEPFNS_37ModifyCodeGenerationFromStringsResultENS_5LocalINS_7ContextEEENS2_INS_5ValueEEEbE",
            .linkage = .weak,
        })) |func| {
            resolved = func;
        }
    }

    if (resolved == null and comptime builtin.link_libc) {
        const rtld_default: ?*anyopaque = switch (builtin.os.tag) {
            .macos, .ios, .tvos, .watchos, .visionos => @ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))),
            else => null,
        };
        if (std.c.dlsym(rtld_default, V8_SET_MODIFY_CODE_GEN_SYMBOL)) |raw| {
            resolved = @ptrCast(@alignCast(raw));
        }
    }

    const store_val: usize = if (resolved) |f| @intFromPtr(f) else 1;
    cached_v8_set_modify_code_gen.store(store_val, .release);
    return resolved;
}

pub fn hasNativeV8ModifyCodeGenCallback() bool {
    return resolveV8AllowCodeGenFn() != null and resolveV8SetModifyCodeGenFn() != null;
}

pub fn installV8ModifyCodeGenCallback(v8_isolate_ptr: *anyopaque, cb: ?V8ModifyCodeGenCallback) bool {
    const func = resolveV8SetModifyCodeGenFn() orelse return false;
    func(v8_isolate_ptr, cb);
    return true;
}

// ---------------------------------------------------------------------------
// Unit tests (17 tests, verified with std.testing.allocator for zero leaks)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "zenith.csp: 1. empty policy allows all script vectors and eval" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    const origin = "https://app.example.com";
    try testing.expect(csp.checkScriptElem(origin, "https://cdn.other.org/a.js", null, null, true, false));
    try testing.expect(csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(csp.checkScriptAttr(origin, "alert(1)"));
    try testing.expect(csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
    try testing.expect(csp.allowEval(true, "eval('1+1')"));
    try testing.expect(csp.shouldAllowV8CodeGen());
    try testing.expectEqual(@as(usize, 0), csp.violations().len);
}

test "zenith.csp: 2. default-src self + script-src self blocks inline/attr/eval/js-url/cross-origin and allows same-origin" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("default-src 'self'; script-src 'self'", false, false);
    const origin = "https://app.example.com";

    // Blocked vectors
    try testing.expect(!csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(!csp.checkScriptAttr(origin, "alert(1)"));
    try testing.expect(!csp.allowEval(true, "1+1"));
    try testing.expect(!csp.shouldAllowV8CodeGen());
    try testing.expect(!csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
    try testing.expect(!csp.checkJavaScriptURL(origin, "  \x01JaVa\tScRiPt:alert(1)"));
    try testing.expect(!csp.checkScriptElem(origin, "https://evil.example.org/xss.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "//evil.example.org/xss.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "http://app.example.com/downgrade.js", null, null, true, false));

    // Allowed same-origin vectors
    try testing.expect(csp.checkScriptElem(origin, "/app.js", null, null, true, false));
    try testing.expect(csp.checkScriptElem(origin, "https://app.example.com/static/main.js", null, null, true, false));
    try testing.expect(csp.checkScriptElem(origin, "https://app.example.com:443/main.js", null, null, true, false));
    // Non-javascript URL passes checkJavaScriptURL
    try testing.expect(csp.checkJavaScriptURL(origin, "https://app.example.com/page"));
    // http -> https upgrade for 'self'
    try testing.expect(csp.checkScriptElem("http://app.example.com", "https://app.example.com/main.js", null, null, true, false));

    try testing.expectEqual(@as(usize, 8), csp.violations().len);
}

test "zenith.csp: 3. unsafe-eval allows eval only, still blocks inline and attr" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src 'self' 'unsafe-eval'", false, false);
    const origin = "https://app.example.com";

    try testing.expect(csp.allowEval(true, "eval('ok')"));
    try testing.expect(csp.shouldAllowV8CodeGen());
    try testing.expect(!csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(!csp.checkScriptAttr(origin, "alert(1)"));
    try testing.expect(!csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
}

test "zenith.csp: 4. unsafe-inline allows inline and attr, still blocks eval" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src 'self' 'unsafe-inline'", false, false);
    const origin = "https://app.example.com";

    try testing.expect(csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(csp.checkScriptAttr(origin, "alert(1)"));
    try testing.expect(csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
    try testing.expect(!csp.allowEval(true, "eval('nope')"));
    try testing.expect(!csp.shouldAllowV8CodeGen());
}

test "zenith.csp: 5. nonce automatically invalidates unsafe-inline and matches case-sensitively" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src 'unsafe-inline' 'nonce-abc123'", false, false);
    const origin = "https://app.example.com";

    // Matching nonce allows both inline and external scripts
    try testing.expect(csp.checkScriptElem(origin, null, "abc123", "run()", true, false));
    try testing.expect(csp.checkScriptElem(origin, "https://cdn.example.net/a.js", "abc123", null, true, false));

    // Missing or wrong-case nonce is blocked because 'unsafe-inline' was neutralized
    try testing.expect(!csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(!csp.checkScriptElem(origin, null, "ABC123", "alert(1)", true, false));
    try testing.expect(!csp.checkScriptElem(origin, null, "abc124", "alert(1)", true, false));
    try testing.expect(!csp.checkScriptAttr(origin, "alert(1)"));
    try testing.expect(!csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
}

test "zenith.csp: 6. sha256/sha384/sha512 hash matching and unsafe-hashes for attributes" {
    const inline_code = "console.log('trusted');";
    var digest256: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(inline_code, &digest256, .{});
    var b64_256: [std.base64.standard.Encoder.calcSize(32)]u8 = undefined;
    const encoded256 = std.base64.standard.Encoder.encode(&b64_256, &digest256);

    const header = try std.fmt.allocPrint(testing.allocator, "script-src 'unsafe-inline' 'sha256-{s}'", .{encoded256});
    defer testing.allocator.free(header);

    var csp = CspState.init(testing.allocator);
    defer csp.deinit();
    try csp.addHeader(header, false, false);

    const origin = "https://app.example.com";
    // Exact inline source matches SHA-256 hash
    try testing.expect(csp.checkScriptElem(origin, null, null, inline_code, true, false));
    // 1-byte modification is blocked (and 'unsafe-inline' is disabled by the hash!)
    try testing.expect(!csp.checkScriptElem(origin, null, null, "console.log('trustee');", true, false));
    // Without 'unsafe-hashes', hash alone does NOT allow inline event handler attribute
    try testing.expect(!csp.checkScriptAttr(origin, inline_code));

    // With 'unsafe-hashes', matching handler attribute is allowed while non-matching is blocked
    const attr_header = try std.fmt.allocPrint(testing.allocator, "script-src-attr 'unsafe-hashes' 'sha256-{s}'", .{encoded256});
    defer testing.allocator.free(attr_header);
    var csp_attr = CspState.init(testing.allocator);
    defer csp_attr.deinit();
    try csp_attr.addHeader(attr_header, false, false);

    try testing.expect(csp_attr.checkScriptAttr(origin, inline_code));
    try testing.expect(!csp_attr.checkScriptAttr(origin, "alert(1)"));

    // Verify SHA-384 and SHA-512 as well
    var digest384: [48]u8 = undefined;
    std.crypto.hash.sha2.Sha384.hash("ok384()", &digest384, .{});
    var b64_384: [std.base64.standard.Encoder.calcSize(48)]u8 = undefined;
    const encoded384 = std.base64.standard.Encoder.encode(&b64_384, &digest384);

    var digest512: [64]u8 = undefined;
    std.crypto.hash.sha2.Sha512.hash("ok512()", &digest512, .{});
    var b64_512: [std.base64.standard.Encoder.calcSize(64)]u8 = undefined;
    const encoded512 = std.base64.standard.Encoder.encode(&b64_512, &digest512);

    const hdr_multi = try std.fmt.allocPrint(testing.allocator, "script-src 'sha384-{s}' 'sha512-{s}'", .{ encoded384, encoded512 });
    defer testing.allocator.free(hdr_multi);
    var csp_multi = CspState.init(testing.allocator);
    defer csp_multi.deinit();
    try csp_multi.addHeader(hdr_multi, false, false);

    try testing.expect(csp_multi.checkScriptElem(origin, null, null, "ok384()", true, false));
    try testing.expect(csp_multi.checkScriptElem(origin, null, null, "ok512()", true, false));
    try testing.expect(!csp_multi.checkScriptElem(origin, null, null, "bad()", true, false));
}

test "zenith.csp: 7. strict-dynamic ignores host allowlist and propagates trust to non-parser-inserted scripts" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src 'strict-dynamic' 'nonce-xyz' 'unsafe-inline' https://cdn.example.com 'self'", false, false);
    const origin = "https://app.example.com";

    // Host/self allowlists are ignored for parser-inserted scripts without nonce
    try testing.expect(!csp.checkScriptElem(origin, "https://cdn.example.com/lib.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "/local.js", null, null, true, false));
    // 'unsafe-inline' is also neutralized
    try testing.expect(!csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    // Nonce still allows parser-inserted script
    try testing.expect(csp.checkScriptElem(origin, "https://cdn.example.com/boot.js", "xyz", null, true, false));
    // Dynamically created non-parser-inserted script with propagated trust is allowed
    try testing.expect(csp.checkScriptElem(origin, "https://dynamic.thirdparty.io/chunk.js", null, null, false, true));
    // Non-parser-inserted without propagated trust is blocked
    try testing.expect(!csp.checkScriptElem(origin, "https://dynamic.thirdparty.io/chunk.js", null, null, false, false));
}

test "zenith.csp: 8. script-src-elem and script-src-attr independently override script-src" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src 'self'; script-src-elem 'unsafe-inline'; script-src-attr 'none'", false, false);
    const origin = "https://app.example.com";

    // script-src-elem overrides script-src for <script>
    try testing.expect(csp.checkScriptElem(origin, null, null, "inlineElemOk()", true, false));
    // script-src-elem does NOT include 'self', so external same-origin <script> is blocked
    try testing.expect(!csp.checkScriptElem(origin, "/app.js", null, null, true, false));
    // script-src-attr overrides script-src for inline handlers
    try testing.expect(!csp.checkScriptAttr(origin, "handler()"));
    // eval still falls back to script-src (which lacks 'unsafe-eval')
    try testing.expect(!csp.allowEval(true, "1+1"));

    // Reverse: script-src 'none' with script-src-attr 'unsafe-inline'
    var csp2 = CspState.init(testing.allocator);
    defer csp2.deinit();
    try csp2.addHeader("script-src 'none'; script-src-attr 'unsafe-inline'", false, false);
    try testing.expect(csp2.checkScriptAttr(origin, "handler()"));
    try testing.expect(!csp2.checkScriptElem(origin, null, null, "inlineBlocked()", true, false));
    try testing.expect(!csp2.allowEval(true, "1+1"));
}

test "zenith.csp: 9. multi-header and comma-separated policies enforce strict intersection" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src 'self' 'unsafe-eval' 'unsafe-inline'", false, false);
    try csp.addHeader("default-src 'self'", false, false);
    const origin = "https://app.example.com";

    // Policy 2 blocks eval and inline despite Policy 1 allowing them
    try testing.expect(!csp.allowEval(true, "eval('x')"));
    try testing.expect(!csp.shouldAllowV8CodeGen());
    try testing.expect(!csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    // Both policies allow same-origin external script
    try testing.expect(csp.checkScriptElem(origin, "/app.js", null, null, true, false));

    // Single header with comma-separated policies
    var csp_comma = CspState.init(testing.allocator);
    defer csp_comma.deinit();
    try csp_comma.addHeader("script-src 'self' 'unsafe-eval', default-src 'self'", false, false);
    try testing.expect(!csp_comma.allowEval(true, "eval('x')"));
    try testing.expect(!csp_comma.shouldAllowV8CodeGen());
    try testing.expect(csp_comma.checkScriptElem(origin, "/app.js", null, null, true, false));
}

test "zenith.csp: 10. meta CSP appends as intersection and ignores frame-ancestors" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src https://a.example.com https://b.example.com", false, false);
    try csp.addHeader("script-src https://a.example.com; frame-ancestors 'none'", true, false);
    const origin = "https://app.example.com";

    // Intersection narrows scripts to a.example.com only
    try testing.expect(csp.checkScriptElem(origin, "https://a.example.com/ok.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "https://b.example.com/no.js", null, null, true, false));

    // frame-ancestors from <meta> MUST be ignored
    try testing.expect(csp.checkFrameAncestors(origin, "https://parent.other.org"));

    // frame-ancestors from HTTP header IS enforced
    try csp.addHeader("frame-ancestors 'self'", false, false);
    try testing.expect(csp.checkFrameAncestors(origin, "https://app.example.com"));
    try testing.expect(!csp.checkFrameAncestors(origin, "https://parent.other.org"));
}

test "zenith.csp: 11. report-only records violations without blocking execution" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("default-src 'self'", false, true);
    const origin = "https://app.example.com";

    try testing.expect(!csp.hasEnforcedPolicies());
    try testing.expect(csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(csp.checkScriptAttr(origin, "onerror()"));
    try testing.expect(csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
    try testing.expect(csp.allowEval(true, "eval(1)"));
    try testing.expect(csp.shouldAllowV8CodeGen());

    try testing.expectEqual(@as(usize, 4), csp.violations().len);
    for (csp.violations()) |v| {
        try testing.expect(v.report_only);
        try testing.expectEqualStrings("default-src", v.directive);
        try testing.expectEqualStrings("default-src 'self'", v.policy);
    }
}

test "zenith.csp: 12. wildcard subdomains, schemes, ports, paths, and none semantics" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src *.example.com https://cdn.host.test:8443/js/ data:", false, false);
    const origin = "https://app.example.com";

    // Wildcard subdomain
    try testing.expect(csp.checkScriptElem(origin, "https://sub.example.com/a.js", null, null, true, false));
    try testing.expect(csp.checkScriptElem(origin, "https://a.b.example.com/a.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "https://example.com/a.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "https://evil-example.com/a.js", null, null, true, false));
    // Non-default port rejected for bare host source
    try testing.expect(!csp.checkScriptElem(origin, "https://sub.example.com:8443/a.js", null, null, true, false));

    // Explicit scheme + port + path prefix (including dot-segment traversal defense)
    try testing.expect(csp.checkScriptElem(origin, "https://cdn.host.test:8443/js/app.js", null, null, true, false));
    try testing.expect(csp.checkScriptElem(origin, "https://cdn.host.test:8443/js/sub/v2.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "https://cdn.host.test:443/js/app.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "https://cdn.host.test:8443/js2/app.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "https://cdn.host.test:8443/js/../secret.js", null, null, true, false));

    // Scheme source data: matches data:, rejects blob:
    try testing.expect(csp.checkScriptElem(origin, "data:text/javascript,alert(1)", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, "blob:https://app.example.com/1234", null, null, true, false));

    // Scheme source https: vs http: upgrade and wildcard *
    var csp_scheme = CspState.init(testing.allocator);
    defer csp_scheme.deinit();
    try csp_scheme.addHeader("script-src https:", false, false);
    try testing.expect(csp_scheme.checkScriptElem(origin, "https://anywhere.org/a.js", null, null, true, false));
    try testing.expect(!csp_scheme.checkScriptElem(origin, "http://anywhere.org/a.js", null, null, true, false));

    var csp_star = CspState.init(testing.allocator);
    defer csp_star.deinit();
    try csp_star.addHeader("script-src *", false, false);
    try testing.expect(csp_star.checkScriptElem(origin, "https://anywhere.org/a.js", null, null, true, false));
    try testing.expect(!csp_star.checkScriptElem(origin, "data:text/javascript,1", null, null, true, false));
    try testing.expect(!csp_star.checkScriptElem(origin, "blob:https://app.example.com/id", null, null, true, false));

    // 'none' rejects everything even if listed alongside other sources
    var csp_none = CspState.init(testing.allocator);
    defer csp_none.deinit();
    try csp_none.addHeader("script-src 'none' 'self' 'unsafe-inline'", false, false);
    try testing.expect(!csp_none.checkScriptElem(origin, "/app.js", null, null, true, false));
    try testing.expect(!csp_none.checkScriptElem(origin, null, null, "1", true, false));

    // Malformed "*." must NOT become wildcard "*", and exact file path rejects suffix tricks
    var csp_edge = CspState.init(testing.allocator);
    defer csp_edge.deinit();
    try csp_edge.addHeader("script-src *. https://cdn.host.test/exact.js", false, false);
    try testing.expect(!csp_edge.checkScriptElem(origin, "https://evil.org/x.js", null, null, true, false));
    try testing.expect(csp_edge.checkScriptElem(origin, "https://cdn.host.test/exact.js?v=1", null, null, true, false));
    try testing.expect(!csp_edge.checkScriptElem(origin, "https://cdn.host.test/exact.js.evil", null, null, true, false));
    try testing.expect(!csp_edge.checkScriptElem(origin, "https://cdn.host.test/exact.js/extra", null, null, true, false));
}

test "zenith.csp: 13. violation fields completeness, 64-entry cap, and clearViolations" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("script-src 'self'", false, false);
    const origin = "https://app.example.com";

    try testing.expect(!csp.checkScriptElem(origin, "https://evil.test/p.js", null, null, true, false));
    try testing.expect(!csp.checkScriptElem(origin, null, null, "alert('xss')", true, false));

    const vs = csp.violations();
    try testing.expectEqual(@as(usize, 2), vs.len);
    try testing.expectEqualStrings("script-src", vs[0].directive);
    try testing.expectEqualStrings("https://evil.test/p.js", vs[0].blocked_uri);
    try testing.expectEqualStrings("", vs[0].sample);
    try testing.expectEqualStrings("script-src 'self'", vs[0].policy);

    try testing.expectEqualStrings("script-src", vs[1].directive);
    try testing.expectEqualStrings("inline", vs[1].blocked_uri);
    try testing.expectEqualStrings("alert('xss')", vs[1].sample);
    try testing.expectEqualStrings("script-src 'self'", vs[1].policy);

    // Flood 80 violations -> capped strictly at MAX_VIOLATIONS (64)
    var i: usize = 0;
    while (i < 80) : (i += 1) {
        _ = csp.allowEval(true, "eval('flood')");
    }
    try testing.expectEqual(MAX_VIOLATIONS, csp.violations().len);

    csp.clearViolations();
    try testing.expectEqual(@as(usize, 0), csp.violations().len);
    _ = csp.allowEval(true, "eval('after-clear')");
    try testing.expectEqual(@as(usize, 1), csp.violations().len);
    try testing.expectEqualStrings("eval('after-clear')", csp.violations()[0].sample);
}

test "zenith.csp: 14. enabled=false bypasses all CSP checks without recording violations" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    try csp.addHeader("default-src 'none'; base-uri 'none'; frame-ancestors 'none'", false, false);
    csp.enabled = false;
    const origin = "https://app.example.com";

    try testing.expect(csp.checkScriptElem(origin, "https://evil.test/x.js", null, null, true, false));
    try testing.expect(csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(csp.checkScriptAttr(origin, "alert(1)"));
    try testing.expect(csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
    try testing.expect(csp.allowEval(true, "eval(1)"));
    try testing.expect(csp.shouldAllowV8CodeGen());
    try testing.expect(csp.checkBaseUri(origin, "https://evil.test/"));
    try testing.expect(csp.checkFrameAncestors(origin, "https://evil.test"));
    try testing.expectEqual(@as(usize, 0), csp.violations().len);
}

test "zenith.csp: 15. duplicate directive ignored per W3C, case-insensitivity, and reset memory cleanup" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    // First directive wins; second duplicate script-src in same policy must be ignored
    try csp.addHeader("SCRIPT-SRC 'NONE'; script-src 'unsafe-inline' 'unsafe-eval'", false, false);
    const origin = "https://app.example.com";

    try testing.expect(!csp.checkScriptElem(origin, null, null, "alert(1)", true, false));
    try testing.expect(!csp.allowEval(true, "1+1"));
    try testing.expectEqual(@as(usize, 1), csp.rawPolicies().len);

    // reset() clears policies, raw_policies, violations while keeping enabled flag
    csp.enabled = false;
    csp.reset();
    try testing.expect(!csp.enabled);
    try testing.expectEqual(@as(usize, 0), csp.rawPolicies().len);
    try testing.expectEqual(@as(usize, 0), csp.violations().len);
    try testing.expect(!csp.hasEnforcedPolicies());

    csp.enabled = true;
    try testing.expect(csp.allowEval(true, "ok"));
}

test "zenith.csp: 16. base-uri enforcement independent of default-src" {
    var csp = CspState.init(testing.allocator);
    defer csp.deinit();

    // default-src 'none' does NOT restrict base-uri per W3C CSP 3
    try csp.addHeader("default-src 'none'", false, false);
    const origin = "https://app.example.com";
    try testing.expect(csp.checkBaseUri(origin, "https://other.example.org/"));

    // Explicit base-uri 'self' restricts <base>
    try csp.addHeader("base-uri 'self'", false, false);
    try testing.expect(csp.checkBaseUri(origin, "https://app.example.com/sub/"));
    try testing.expect(!csp.checkBaseUri(origin, "https://evil.example.org/"));
    try testing.expectEqualStrings("base-uri", csp.violations()[0].directive);
}

test "zenith.csp: 17. applyV8CodeGenPolicy safely returns false when V8 symbol is absent" {
    var dummy: u8 = 0;
    try testing.expect(!applyV8CodeGenPolicy(@ptrCast(&dummy), false));
    try testing.expect(!applyV8CodeGenPolicy(@ptrCast(&dummy), true));
}

test "zenith.csp: 18. checkScriptAttr skips script-src-elem and falls back to default-src per W3C CSP3" {
    const origin = "https://app.example.com";

    // script-src-elem 'unsafe-inline' must NOT permit inline event handler attributes
    // when default-src 'none' is present and neither script-src-attr nor script-src is set.
    var csp_block = CspState.init(testing.allocator);
    defer csp_block.deinit();
    try csp_block.addHeader("default-src 'none'; script-src-elem 'unsafe-inline'", false, false);
    try testing.expect(csp_block.checkScriptElem(origin, null, null, "console.log(1)", true, false));
    try testing.expect(!csp_block.checkScriptAttr(origin, "alert(1)"));
    try testing.expectEqual(@as(usize, 1), csp_block.violations().len);
    try testing.expectEqualStrings("default-src", csp_block.violations()[0].directive);

    // Conversely, script-src-elem 'none' alone (without default-src / script-src / script-src-attr)
    // must NOT block inline event handler attributes.
    var csp_allow = CspState.init(testing.allocator);
    defer csp_allow.deinit();
    try csp_allow.addHeader("script-src-elem 'none'", false, false);
    try testing.expect(!csp_allow.checkScriptElem(origin, null, null, "console.log(1)", true, false));
    try testing.expect(csp_allow.checkScriptAttr(origin, "alert(1)"));
}

test "zenith.csp: 19. inheritFrom clones enforced and report-only policies with isolated violations" {
    const origin = "https://app.example.com";

    var parent = CspState.init(testing.allocator);
    defer parent.deinit();
    try parent.addHeader("default-src 'self'; script-src 'self'", false, false);
    try parent.addHeader("script-src 'none'", false, true);
    try testing.expect(!parent.checkJavaScriptURL(origin, "javascript:1"));
    try testing.expectEqual(@as(usize, 2), parent.violations().len);

    var child = CspState.init(testing.allocator);
    defer child.deinit();
    try child.inheritFrom(&parent);

    try testing.expectEqual(@as(usize, 0), child.violations().len);
    try testing.expect(child.hasEnforcedPolicies());
    try testing.expectEqual(@as(usize, 2), child.rawPolicies().len);
    try testing.expect(!child.checkJavaScriptURL(origin, "javascript:2"));
    try testing.expect(!child.checkScriptElem(origin, "data:text/javascript,1", null, null, false, false));
    try testing.expectEqual(@as(usize, 4), child.violations().len);
    try testing.expectEqual(@as(usize, 2), parent.violations().len);

    for (0..8) |fail_at| {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        var oom_child = CspState.init(failing.allocator());
        defer oom_child.deinit();
        oom_child.inheritFrom(&parent) catch {};
    }

    parent.enabled = false;
    try child.inheritFrom(&parent);
    try testing.expect(!child.enabled);
    try testing.expect(child.checkJavaScriptURL(origin, "javascript:3"));
}

test "zenith.csp: 20. HTTP sandbox blocks all script vectors regardless of script-src allowlists" {
    const origin = "https://app.example.com";
    const inline_code = "window.__ok = 1;";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(inline_code, &digest, .{});
    var b64: [std.base64.standard.Encoder.calcSize(32)]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&b64, &digest);

    const policy_hdr = try std.fmt.allocPrint(
        testing.allocator,
        "script-src * 'unsafe-inline' 'unsafe-eval' 'unsafe-hashes' 'strict-dynamic' 'nonce-abc' 'sha256-{s}'; script-src-elem * 'unsafe-inline'; script-src-attr 'unsafe-inline' 'unsafe-hashes'; sandbox",
        .{encoded},
    );
    defer testing.allocator.free(policy_hdr);

    var csp = CspState.init(testing.allocator);
    defer csp.deinit();
    try csp.addHeader(policy_hdr, false, false);

    try testing.expect(!csp.checkScriptElem(origin, "https://app.example.com/a.js", "abc", null, false, true));
    try testing.expect(!csp.checkScriptElem(origin, null, "abc", inline_code, true, false));
    try testing.expect(!csp.checkScriptAttr(origin, inline_code));
    try testing.expect(!csp.checkJavaScriptURL(origin, "javascript:alert(1)"));
    try testing.expect(csp.checkJavaScriptURL(origin, "https://app.example.com/page"));
    try testing.expect(!csp.allowEval(true, "1+1"));
    try testing.expect(!csp.allowEval(false, "silent"));
    try testing.expect(!csp.shouldAllowV8CodeGen());

    try testing.expect(csp.checkBaseUri(origin, "https://other.example.org/"));
    try testing.expect(csp.checkFrameAncestors(origin, "https://other.example.org"));

    const vs = csp.violations();
    try testing.expectEqual(@as(usize, 5), vs.len);
    for (vs) |v| {
        try testing.expectEqualStrings("sandbox", v.directive);
        try testing.expectEqualStrings(policy_hdr, v.policy);
        try testing.expect(!v.report_only);
    }
    try testing.expectEqualStrings("https://app.example.com/a.js", vs[0].blocked_uri);
    try testing.expectEqualStrings("inline", vs[1].blocked_uri);
    try testing.expectEqualStrings(inline_code, vs[1].sample);
    try testing.expectEqualStrings("inline", vs[2].blocked_uri);
    try testing.expectEqualStrings("javascript:", vs[3].blocked_uri);
    try testing.expectEqualStrings("eval", vs[4].blocked_uri);

    inline for (.{
        "SandBox allow-forms",
        "SANDBOX\tallow-same-origin\r\nallow-popups",
        "sandbox allow-scripts-extra",
        "sandbox 'allow-scripts'",
    }) |hdr| {
        var c = CspState.init(testing.allocator);
        defer c.deinit();
        try c.addHeader(hdr, false, false);
        try testing.expect(!c.checkScriptElem(origin, "/a.js", null, null, true, false));
        try testing.expect(!c.shouldAllowV8CodeGen());
        try testing.expectEqualStrings("sandbox", c.violations()[0].directive);
    }

    csp.enabled = false;
    try testing.expect(csp.checkScriptElem(origin, "/a.js", null, null, true, false));
    try testing.expect(csp.allowEval(true, "1+1"));
    try testing.expect(csp.shouldAllowV8CodeGen());
}

test "zenith.csp: 21. sandbox duplicate-directive precedence, multi-policy intersection, allow-scripts, meta, and report-only" {
    const origin = "https://app.example.com";

    // Duplicate sandbox in same policy: first wins per W3C CSP Level 3 §2.2.1.
    {
        var c_block = CspState.init(testing.allocator);
        defer c_block.deinit();
        try c_block.addHeader("sandbox; sandbox allow-scripts", false, false);
        try testing.expect(!c_block.checkScriptElem(origin, "/a.js", null, null, true, false));
        try testing.expect(!c_block.shouldAllowV8CodeGen());

        var c_allow = CspState.init(testing.allocator);
        defer c_allow.deinit();
        try c_allow.addHeader("sandbox allow-scripts; sandbox", false, false);
        try testing.expect(c_allow.checkScriptElem(origin, "/a.js", null, null, true, false));
        try testing.expect(c_allow.shouldAllowV8CodeGen());
    }

    const HeaderPair = struct { []const u8, ?[]const u8 };
    for ([_]HeaderPair{
        .{ "sandbox allow-scripts, sandbox", null },
        .{ "sandbox, sandbox allow-scripts", null },
        .{ "sandbox allow-scripts", "sandbox" },
        .{ "sandbox allow-forms", "sandbox allow-scripts" },
    }) |pair| {
        var c = CspState.init(testing.allocator);
        defer c.deinit();
        try c.addHeader(pair[0], false, false);
        if (pair[1]) |h2| try c.addHeader(h2, false, false);
        try testing.expect(!c.checkScriptElem(origin, "/a.js", null, null, true, false));
        try testing.expect(!c.shouldAllowV8CodeGen());
        try testing.expectEqualStrings("sandbox", c.violations()[0].directive);
    }

    {
        var c = CspState.init(testing.allocator);
        defer c.deinit();
        try c.addHeader("SANDBOX\tallow-forms\r\nALLOW-SCRIPTS; script-src 'self'", false, false);
        try testing.expect(c.checkScriptElem(origin, "/a.js", null, null, true, false));
        try testing.expect(!c.checkScriptElem(origin, null, null, "alert(1)", true, false));
        try testing.expect(!c.checkScriptAttr(origin, "alert(1)"));
        try testing.expect(!c.allowEval(true, "1+1"));
        try testing.expectEqual(@as(usize, 3), c.violations().len);
        for (c.violations()) |v| {
            try testing.expectEqualStrings("script-src", v.directive);
        }
    }

    // <meta> and Report-Only ignore sandbox per W3C CSP Level 3 §3.2 / §4.2.1.
    {
        var c_meta = CspState.init(testing.allocator);
        defer c_meta.deinit();
        try c_meta.addHeader("sandbox", true, false);
        try testing.expect(c_meta.checkScriptElem(origin, "/a.js", null, null, true, false));
        try testing.expect(c_meta.checkScriptAttr(origin, "alert(1)"));
        try testing.expect(c_meta.checkJavaScriptURL(origin, "javascript:1"));
        try testing.expect(c_meta.allowEval(true, "1+1"));
        try testing.expect(c_meta.shouldAllowV8CodeGen());
        try testing.expectEqual(@as(usize, 0), c_meta.violations().len);

        var c_ro = CspState.init(testing.allocator);
        defer c_ro.deinit();
        try c_ro.addHeader("sandbox; script-src 'none'", false, true);
        try testing.expect(c_ro.checkScriptElem(origin, "/a.js", null, null, true, false));
        try testing.expect(c_ro.shouldAllowV8CodeGen());
        try testing.expectEqual(@as(usize, 1), c_ro.violations().len);
        try testing.expectEqualStrings("script-src", c_ro.violations()[0].directive);
        try testing.expect(c_ro.violations()[0].report_only);
    }
}

test "zenith.csp: 22. sandbox propagates across inheritFrom and clears on reset" {
    const origin = "https://app.example.com";

    var parent = CspState.init(testing.allocator);
    defer parent.deinit();
    try parent.addHeader("sandbox", false, false);

    var child = CspState.init(testing.allocator);
    defer child.deinit();
    try child.inheritFrom(&parent);

    try testing.expect(!child.checkScriptElem(origin, "/a.js", null, null, true, false));
    try testing.expect(!child.checkScriptAttr(origin, "alert(1)"));
    try testing.expect(!child.checkJavaScriptURL(origin, "javascript:1"));
    try testing.expect(!child.allowEval(true, "1+1"));
    try testing.expect(!child.shouldAllowV8CodeGen());
    try testing.expectEqual(@as(usize, 4), child.violations().len);
    for (child.violations()) |v| {
        try testing.expectEqualStrings("sandbox", v.directive);
        try testing.expectEqualStrings("sandbox", v.policy);
    }

    child.reset();
    try testing.expect(child.checkScriptElem(origin, "/a.js", null, null, true, false));
    try testing.expect(child.shouldAllowV8CodeGen());

    parent.enabled = false;
    try child.inheritFrom(&parent);
    try testing.expect(!child.enabled);
    try testing.expect(child.checkScriptElem(origin, "/a.js", null, null, true, false));
}

test "zenith.csp: 23. inheritSandboxBlock enforces blocking without local policies, survives allow-scripts, propagates transitively, and clears on reset" {
    const origin = "https://app.example.com";

    var child = CspState.init(testing.allocator);
    defer child.deinit();
    try testing.expect(!child.sandboxBlocksScripts());

    child.inheritSandboxBlock();
    try testing.expect(child.sandboxBlocksScripts());
    try testing.expect(!child.shouldAllowV8CodeGen());
    try testing.expect(!child.checkScriptElem(origin, "/a.js", null, null, true, false));
    try testing.expect(!child.allowEval(true, "1+1"));
    try testing.expectEqual(@as(usize, 2), child.violations().len);
    try testing.expectEqualStrings("sandbox", child.violations()[0].directive);
    try testing.expectEqualStrings("sandbox", child.violations()[0].policy);

    try child.addHeader("sandbox allow-scripts", false, false);
    try testing.expect(child.sandboxBlocksScripts());
    try testing.expect(!child.checkScriptElem(origin, "/b.js", null, null, true, false));

    var grandchild = CspState.init(testing.allocator);
    defer grandchild.deinit();
    try grandchild.inheritFrom(&child);
    try testing.expect(grandchild.sandboxBlocksScripts());
    try testing.expect(!grandchild.checkScriptAttr(origin, "alert(1)"));
    try testing.expectEqualStrings("sandbox", grandchild.violations()[0].directive);
    try testing.expectEqualStrings("sandbox", grandchild.violations()[0].policy);

    child.enabled = false;
    try testing.expect(!child.sandboxBlocksScripts());
    child.enabled = true;
    child.reset();
    try testing.expect(!child.sandboxBlocksScripts());
    try testing.expect(child.shouldAllowV8CodeGen());
    try testing.expect(child.checkScriptElem(origin, "/c.js", null, null, true, false));
}

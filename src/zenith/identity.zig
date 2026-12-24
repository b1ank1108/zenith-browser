const std = @import("std");
const lp = @import("lightpanda");
const Mime = @import("../browser/Mime.zig");

/// Default modern desktop Chrome User-Agent (kept in sync by scripts/update-browser-ua.sh).
pub const default_desktop_ua = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36";

/// Default modern mobile Chrome Android User-Agent (kept in sync by scripts/update-browser-ua.sh).
pub const default_mobile_ua = "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Mobile Safari/537.36";

/// Default Accept-Language header matching Chrome en-US.
pub const default_accept_language = "en-US,en;q=0.9";

pub const chrome_navigation_accept: [:0]const u8 =
    "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7";

const default_chrome_major: u32 = 159;
const default_chrome_full = "159.0.0.0";
pub const default_chrome_version = default_chrome_full;
pub const max_brands: usize = 5;
pub const max_form_factors: usize = 4;

const desktop_form_factors = [_][]const u8{"Desktop"};
const mobile_form_factors = [_][]const u8{"Mobile"};
const tablet_form_factors = [_][]const u8{"Tablet"};

pub const PlatformFamily = enum {
    linux,
    macos,
    windows,
    android,
};

pub const BrandVersion = struct {
    brand: []const u8,
    version: []const u8,
};

pub const BrandBuf = struct {
    brand_buf: [48]u8 = @splat(0),
    brand_len: u8 = 0,
    ver_buf: [24]u8 = @splat(0),
    ver_len: u8 = 0,

    pub fn set(self: *BrandBuf, brand: []const u8, version: []const u8) void {
        self.brand_len = copyTrunc(&self.brand_buf, brand);
        self.ver_len = copyTrunc(&self.ver_buf, version);
    }

    pub fn toBrandVersion(self: *const BrandBuf) BrandVersion {
        return .{
            .brand = self.brand_buf[0..self.brand_len],
            .version = self.ver_buf[0..self.ver_len],
        };
    }
};

/// Self-contained identity profile derived solely from the Context's resolved
/// User-Agent string (single source of truth for HTTP Client Hints, Navigator,
/// NavigatorUAData, window.chrome, and desktop PDF plugins/mimeTypes).
pub const Profile = struct {
    platform_family: PlatformFamily,
    mobile: bool,
    wow64: bool,
    chrome_major: u32,
    product_brand: []const u8,

    major_buf: [12]u8 = @splat(0),
    major_len: u8 = 0,
    full_ver_buf: [32]u8 = @splat(0),
    full_ver_len: u8 = 0,
    grease_brand_buf: [11]u8 = undefined,
    grease_ver: []const u8,
    grease_full_ver: []const u8,
    sec_ch_ua_buf: [256]u8 = @splat(0),
    sec_ch_ua_len: u16 = 0,
    platform_ver_buf: [32]u8 = @splat(0),
    platform_ver_len: u8 = 0,
    model_buf: [64]u8 = @splat(0),
    model_len: u8 = 0,

    nav_platform_buf: [48]u8 = @splat(0),
    nav_platform_len: u8 = 0,
    ua_platform_buf: [32]u8 = @splat(0),
    ua_platform_len: u8 = 0,
    sec_ch_ua_platform_buf: [48]u8 = @splat(0),
    sec_ch_ua_platform_len: u8 = 0,
    arch_buf: [24]u8 = @splat(0),
    arch_len: u8 = 0,
    bit_buf: [12]u8 = @splat(0),
    bit_len: u8 = 0,

    custom_brands: [max_brands]BrandBuf = @splat(.{}),
    custom_brands_len: u8 = 0,
    custom_full_versions: [max_brands]BrandBuf = @splat(.{}),
    custom_full_versions_len: u8 = 0,
    custom_form_factors: [max_form_factors][24]u8 = @splat(@splat(0)),
    custom_form_factors_lens: [max_form_factors]u8 = @splat(0),
    custom_form_factors_count: u8 = 0,

    form_factors: []const []const u8,

    pub fn majorStr(self: *const Profile) []const u8 {
        return self.major_buf[0..self.major_len];
    }

    pub fn uaFullVersion(self: *const Profile) []const u8 {
        return self.full_ver_buf[0..self.full_ver_len];
    }

    pub fn greaseBrand(self: *const Profile) []const u8 {
        return &self.grease_brand_buf;
    }

    pub fn secChUa(self: *const Profile) []const u8 {
        return self.sec_ch_ua_buf[0..self.sec_ch_ua_len];
    }

    pub fn secChUaMobile(self: *const Profile) []const u8 {
        return if (self.mobile) "?1" else "?0";
    }

    pub fn secChUaPlatform(self: *const Profile) []const u8 {
        return self.sec_ch_ua_platform_buf[0..self.sec_ch_ua_platform_len];
    }

    pub fn uaPlatform(self: *const Profile) []const u8 {
        return self.ua_platform_buf[0..self.ua_platform_len];
    }

    pub fn navPlatform(self: *const Profile) []const u8 {
        return self.nav_platform_buf[0..self.nav_platform_len];
    }

    pub fn vendor(_: *const Profile) []const u8 {
        return "Google Inc.";
    }

    pub fn platformVersion(self: *const Profile) []const u8 {
        return self.platform_ver_buf[0..self.platform_ver_len];
    }

    pub fn architecture(self: *const Profile) []const u8 {
        return self.arch_buf[0..self.arch_len];
    }

    pub fn bitness(self: *const Profile) []const u8 {
        return self.bit_buf[0..self.bit_len];
    }

    pub fn model(self: *const Profile) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    pub fn fillFormFactors(self: *const Profile, out: *[max_form_factors][]const u8) []const []const u8 {
        if (self.custom_form_factors_count > 0) {
            for (0..self.custom_form_factors_count) |i| {
                out[i] = self.custom_form_factors[i][0..self.custom_form_factors_lens[i]];
            }
            return out[0..self.custom_form_factors_count];
        }
        return if (self.mobile) &mobile_form_factors else self.form_factors;
    }

    pub fn hasPdfPlugins(self: *const Profile) bool {
        return !self.mobile;
    }

    /// Fill `out` with custom or GREASE-ordered low-entropy brands (major versions).
    pub fn fillBrands(self: *const Profile, out: *[max_brands]BrandVersion) []const BrandVersion {
        if (self.custom_brands_len > 0) {
            for (0..self.custom_brands_len) |i| {
                out[i] = self.custom_brands[i].toBrandVersion();
            }
            return out[0..self.custom_brands_len];
        }
        const order = brandPermutation(self.chrome_major);
        out[order[0]] = .{ .brand = self.greaseBrand(), .version = self.grease_ver };
        out[order[1]] = .{ .brand = "Chromium", .version = self.majorStr() };
        out[order[2]] = .{ .brand = self.product_brand, .version = self.majorStr() };
        return out[0..3];
    }

    /// Fill `out` with custom or GREASE-ordered high-entropy fullVersionList entries.
    pub fn fillFullVersionList(self: *const Profile, out: *[max_brands]BrandVersion) []const BrandVersion {
        if (self.custom_full_versions_len > 0) {
            for (0..self.custom_full_versions_len) |i| {
                out[i] = self.custom_full_versions[i].toBrandVersion();
            }
            return out[0..self.custom_full_versions_len];
        }
        const order = brandPermutation(self.chrome_major);
        out[order[0]] = .{ .brand = self.greaseBrand(), .version = self.grease_full_ver };
        out[order[1]] = .{ .brand = "Chromium", .version = self.uaFullVersion() };
        out[order[2]] = .{ .brand = self.product_brand, .version = self.uaFullVersion() };
        return out[0..3];
    }

    pub fn setNavPlatform(self: *Profile, val: []const u8) void {
        self.nav_platform_len = copyTrunc(&self.nav_platform_buf, val);
    }

    pub fn setUaPlatform(self: *Profile, val: []const u8) void {
        self.ua_platform_len = copyTrunc(&self.ua_platform_buf, val);
        self.sec_ch_ua_platform_len = @intCast(formatQuotedSfString(&self.sec_ch_ua_platform_buf, val).len);
        if (std.ascii.findIgnoreCase(val, "android") != null) {
            self.platform_family = .android;
        } else if (std.ascii.findIgnoreCase(val, "win") != null) {
            self.platform_family = .windows;
        } else if (std.ascii.findIgnoreCase(val, "mac") != null or std.ascii.findIgnoreCase(val, "darwin") != null) {
            self.platform_family = .macos;
        } else if (std.ascii.findIgnoreCase(val, "linux") != null) {
            self.platform_family = .linux;
        }
    }

    pub fn setPlatformVersion(self: *Profile, val: []const u8) void {
        self.platform_ver_len = copyTrunc(&self.platform_ver_buf, val);
    }

    pub fn setArchitecture(self: *Profile, val: []const u8) void {
        self.arch_len = copyTrunc(&self.arch_buf, val);
    }

    pub fn setBitness(self: *Profile, val: []const u8) void {
        self.bit_len = copyTrunc(&self.bit_buf, val);
    }

    pub fn setModel(self: *Profile, val: []const u8) void {
        self.model_len = copyTrunc(&self.model_buf, val);
    }

    pub fn setFullVersion(self: *Profile, val: []const u8) void {
        if (val.len == 0) return;
        self.full_ver_len = copyTrunc(&self.full_ver_buf, val);
    }

    pub fn setCustomBrands(self: *Profile, brands: []const BrandVersion) void {
        const count = @min(brands.len, max_brands);
        for (0..count) |i| {
            self.custom_brands[i].set(brands[i].brand, brands[i].version);
        }
        self.custom_brands_len = @intCast(count);
        self.rebuildSecChUa();
    }

    pub fn setCustomFullVersions(self: *Profile, list: []const BrandVersion) void {
        const count = @min(list.len, max_brands);
        for (0..count) |i| {
            self.custom_full_versions[i].set(list[i].brand, list[i].version);
        }
        self.custom_full_versions_len = @intCast(count);
    }

    pub fn setCustomFormFactors(self: *Profile, factors: []const []const u8) void {
        const count = @min(factors.len, max_form_factors);
        for (0..count) |i| {
            self.custom_form_factors_lens[i] = copyTrunc(&self.custom_form_factors[i], factors[i]);
        }
        self.custom_form_factors_count = @intCast(count);
    }

    pub fn rebuildSecChUa(self: *Profile) void {
        var brands: [max_brands]BrandVersion = undefined;
        const ordered = self.fillBrands(&brands);
        var pos: usize = 0;
        for (ordered, 0..) |entry, i| {
            if (i > 0) {
                pos = appendSlice(&self.sec_ch_ua_buf, pos, ", ");
            }
            pos = appendQuotedSf(&self.sec_ch_ua_buf, pos, entry.brand);
            pos = appendSlice(&self.sec_ch_ua_buf, pos, ";v=");
            pos = appendQuotedSf(&self.sec_ch_ua_buf, pos, entry.version);
        }
        self.sec_ch_ua_len = @intCast(pos);
    }
};

pub const Resolved = struct {
    user_agent: []const u8,
    accept_language: []const u8,
    profile: Profile,
};

pub const Options = struct {
    user_agent: ?[]const u8 = null,
    accept_language: ?[]const u8 = null,
    mobile: bool = false,
};

pub const Error = error{
    NonPrintable,
    InvalidHeaderValue,
};

/// Return Chrome's `navigator.appVersion` string (the UA without leading `"Mozilla/"`).
pub fn appVersion(ua: []const u8) []const u8 {
    if (std.mem.startsWith(u8, ua, "Mozilla/")) {
        return ua["Mozilla/".len..];
    }
    return ua;
}

/// Validate a User-Agent string (printable ASCII only; Mozilla is permitted).
pub fn validateUserAgent(ua: []const u8) error{NonPrintable}!void {
    for (ua) |c| {
        if (!std.ascii.isPrint(c)) {
            return error.NonPrintable;
        }
    }
}

/// Resolve the Context's User-Agent and Accept-Language, validate them against
/// control/CRLF injection, and derive every browser identity field from the UA.
pub fn resolve(opts: Options) Error!Resolved {
    const default_ua = if (opts.mobile) default_mobile_ua else default_desktop_ua;
    const ua = nonEmpty(opts.user_agent) orelse default_ua;
    const accept_lang = nonEmpty(opts.accept_language) orelse default_accept_language;

    try validateUserAgent(ua);
    if (!Mime.isHttpHeaderValue(accept_lang)) return error.InvalidHeaderValue;

    return .{
        .user_agent = ua,
        .accept_language = accept_lang,
        .profile = deriveProfile(ua, opts.mobile),
    };
}

/// Derive a full Chrome-consistent identity profile from a resolved User-Agent string.
pub fn deriveProfile(ua: []const u8, mobile_hint: bool) Profile {
    const is_mobile = mobile_hint or (std.mem.find(u8, ua, "Mobile") != null);

    var major: u32 = default_chrome_major;
    var product_brand: []const u8 = "Google Chrome";
    var full_buf: [32]u8 = @splat(0);
    var full_len: u8 = copyTrunc(&full_buf, default_chrome_full);

    if (parseVersionToken(ua, "Chrome/", &full_buf)) |parsed| {
        major = parsed.major;
        full_len = parsed.full_len;
    }
    if (parseVersionToken(ua, "Edg/", &full_buf) orelse parseVersionToken(ua, "EdgA/", &full_buf)) |parsed| {
        product_brand = "Microsoft Edge";
        major = parsed.major;
        full_len = parsed.full_len;
    }

    var major_buf: [12]u8 = @splat(0);
    const major_slice = std.fmt.bufPrint(&major_buf, "{d}", .{major}) catch unreachable;

    // Chromium components/embedder_support/user_agent_utils.cc GenerateBrandVersionList
    const greasey_chars = " (:-./);=?_";
    const greased_versions = [_][]const u8{ "8", "99", "24" };
    const greased_full_versions = [_][]const u8{ "8.0.0.0", "99.0.0.0", "24.0.0.0" };
    const c1 = greasey_chars[major % greasey_chars.len];
    const c2 = greasey_chars[(major + 1) % greasey_chars.len];
    const grease_brand_buf = [11]u8{ 'N', 'o', 't', c1, 'A', c2, 'B', 'r', 'a', 'n', 'd' };
    const grease_ver = greased_versions[major % greased_versions.len];
    const grease_full_ver = greased_full_versions[major % greased_full_versions.len];

    var p = Profile{
        .platform_family = .linux,
        .mobile = is_mobile,
        .wow64 = false,
        .chrome_major = major,
        .product_brand = product_brand,
        .major_buf = major_buf,
        .major_len = @intCast(major_slice.len),
        .full_ver_buf = full_buf,
        .full_ver_len = full_len,
        .grease_brand_buf = grease_brand_buf,
        .grease_ver = grease_ver,
        .grease_full_ver = grease_full_ver,
        .form_factors = &desktop_form_factors,
    };
    p.setNavPlatform("Linux x86_64");
    p.setUaPlatform("Linux");
    p.setArchitecture("x86");
    p.setBitness("64");

    if (std.mem.find(u8, ua, "Android") != null) {
        p.platform_family = .android;
        p.setUaPlatform("Android");
        p.setNavPlatform("Linux armv8l");
        p.platform_ver_len = parseAndroidPlatformVersion(ua, &p.platform_ver_buf);
        p.setArchitecture("");
        p.setBitness("");
        p.model_len = parseAndroidModel(ua, &p.model_buf);
        p.form_factors = if (is_mobile) &mobile_form_factors else &tablet_form_factors;
    } else if (std.mem.find(u8, ua, "Windows") != null or
        std.mem.find(u8, ua, "Win64") != null or
        std.mem.find(u8, ua, "WOW64") != null or
        std.mem.find(u8, ua, "Win32") != null)
    {
        p.platform_family = .windows;
        p.setUaPlatform("Windows");
        p.setNavPlatform("Win32");
        p.setPlatformVersion("10.0.0");
        p.setArchitecture("x86");
        const is_64 = std.mem.find(u8, ua, "Win64") != null or
            std.mem.find(u8, ua, "x64") != null or
            std.mem.find(u8, ua, "WOW64") != null;
        p.setBitness(if (is_64) "64" else "32");
        p.wow64 = std.mem.find(u8, ua, "WOW64") != null;
        p.form_factors = &desktop_form_factors;
    } else if (std.mem.find(u8, ua, "Macintosh") != null or
        std.mem.find(u8, ua, "Mac OS X") != null)
    {
        p.platform_family = .macos;
        p.setUaPlatform("macOS");
        p.setNavPlatform("MacIntel");
        p.setPlatformVersion("15.0.0");
        p.setArchitecture("x86");
        p.setBitness("64");
        p.form_factors = &desktop_form_factors;
    } else {
        if (std.mem.find(u8, ua, "aarch64") != null or std.mem.find(u8, ua, "arm64") != null) {
            p.setNavPlatform("Linux aarch64");
            p.setArchitecture("arm");
        } else if (std.mem.find(u8, ua, "i686") != null or std.mem.find(u8, ua, "i386") != null) {
            p.setNavPlatform("Linux i686");
            p.setBitness("32");
        }
    }

    p.rebuildSecChUa();
    return p;
}

/// Apply a resolved identity profile to an isolated per-context HttpClient.
pub fn applyToClient(resolved: Resolved, client: *lp.HttpClient) !void {
    try client.setUserAgentOverride(resolved.user_agent);
    try client.setAcceptLanguageOverride(resolved.accept_language);
    client.zenith_identity = resolved.profile;
}

fn brandPermutation(seed: u32) [3]usize {
    const orders = [6][3]usize{
        .{ 0, 1, 2 },
        .{ 0, 2, 1 },
        .{ 1, 0, 2 },
        .{ 1, 2, 0 },
        .{ 2, 0, 1 },
        .{ 2, 1, 0 },
    };
    return orders[seed % orders.len];
}

const ParsedVersion = struct {
    major: u32,
    full_len: u8,
};

fn parseVersionToken(ua: []const u8, prefix: []const u8, out_full: *[32]u8) ?ParsedVersion {
    const pos = std.mem.find(u8, ua, prefix) orelse return null;
    const rest = ua[pos + prefix.len ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) : (end += 1) {}
    const token = std.mem.trim(u8, rest[0..end], ".");
    if (token.len == 0) return null;

    var parts: [4][]const u8 = .{ "0", "0", "0", "0" };
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, token, '.');
    while (it.next()) |seg| {
        if (seg.len == 0) return null;
        if (count < 4) {
            parts[count] = seg;
            count += 1;
        }
    }
    const major = std.fmt.parseInt(u32, parts[0], 10) catch return null;
    if (major == 0) return null;

    const full_slice = std.fmt.bufPrint(out_full, "{s}.{s}.{s}.{s}", .{ parts[0], parts[1], parts[2], parts[3] }) catch return null;
    return .{
        .major = major,
        .full_len = @intCast(full_slice.len),
    };
}

fn parseAndroidPlatformVersion(ua: []const u8, out: *[32]u8) u8 {
    const prefix = "Android ";
    const pos = std.mem.find(u8, ua, prefix) orelse return copyTrunc(out, "14.0.0");
    const rest = ua[pos + prefix.len ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) : (end += 1) {}
    const token = std.mem.trim(u8, rest[0..end], ".");
    if (token.len == 0) return copyTrunc(out, "14.0.0");

    var parts: [3][]const u8 = .{ "0", "0", "0" };
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, token, '.');
    while (it.next()) |seg| {
        if (seg.len == 0) break;
        if (count < 3) {
            parts[count] = seg;
            count += 1;
        }
    }
    const s = std.fmt.bufPrint(out, "{s}.{s}.{s}", .{ parts[0], parts[1], parts[2] }) catch return copyTrunc(out, "14.0.0");
    return @intCast(s.len);
}

fn parseAndroidModel(ua: []const u8, out: *[64]u8) u8 {
    const prefix = "Android ";
    const pos = std.mem.find(u8, ua, prefix) orelse return 0;
    const rest = ua[pos + prefix.len ..];
    const semi = std.mem.findScalar(u8, rest, ';') orelse return 0;
    var after = std.mem.trim(u8, rest[semi + 1 ..], " \t");
    var cut: usize = after.len;
    for (after, 0..) |c, i| {
        if (c == ')' or c == ';') {
            cut = i;
            break;
        }
    }
    after = std.mem.trim(u8, after[0..cut], " \t");
    if (after.len == 0 or std.mem.eql(u8, after, "K")) return 0;
    return copyTrunc(out, after);
}

fn copyTrunc(dst: []u8, src: []const u8) u8 {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn appendSlice(dst: []u8, pos: usize, src: []const u8) usize {
    if (pos >= dst.len) return dst.len;
    const n = @min(dst.len - pos, src.len);
    @memcpy(dst[pos .. pos + n], src[0..n]);
    return pos + n;
}

fn appendQuotedSf(dst: []u8, start: usize, src: []const u8) usize {
    var pos = appendSlice(dst, start, "\"");
    for (src) |c| {
        if (c == '"' or c == '\\') {
            if (pos + 2 > dst.len) break;
            dst[pos] = '\\';
            dst[pos + 1] = c;
            pos += 2;
        } else {
            if (pos + 1 > dst.len) break;
            dst[pos] = c;
            pos += 1;
        }
    }
    return appendSlice(dst, pos, "\"");
}

fn formatQuotedSfString(dst: []u8, src: []const u8) []const u8 {
    const n = appendQuotedSf(dst, 0, src);
    return dst[0..n];
}

fn nonEmpty(v: ?[]const u8) ?[]const u8 {
    const s = v orelse return null;
    if (s.len == 0) return null;
    return s;
}

const testing = @import("../testing.zig");

test "zenith.identity: desktop and mobile templates derive consistent Chrome 159 profiles" {
    const desktop = try resolve(.{});
    try testing.expectString(default_desktop_ua, desktop.user_agent);
    try testing.expectString("?0", desktop.profile.secChUaMobile());
    try testing.expectString("\"Linux\"", desktop.profile.secChUaPlatform());
    try testing.expectString("\"Google Chrome\";v=\"159\", \"Not/A)Brand\";v=\"8\", \"Chromium\";v=\"159\"", desktop.profile.secChUa());
    try testing.expectString("Linux x86_64", desktop.profile.navPlatform());
    try testing.expectString("Linux", desktop.profile.uaPlatform());
    try testing.expectString("", desktop.profile.platformVersion());
    try testing.expectString("x86", desktop.profile.architecture());
    try testing.expectString("64", desktop.profile.bitness());
    try testing.expectString("Google Inc.", desktop.profile.vendor());
    try testing.expectString("159.0.0.0", desktop.profile.uaFullVersion());
    try testing.expect(desktop.profile.hasPdfPlugins());
    try testing.expectString(
        "5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36",
        appVersion(desktop.user_agent),
    );

    const mobile = try resolve(.{ .mobile = true });
    try testing.expectString(default_mobile_ua, mobile.user_agent);
    try testing.expectString("?1", mobile.profile.secChUaMobile());
    try testing.expectString("\"Android\"", mobile.profile.secChUaPlatform());
    try testing.expectString("\"Google Chrome\";v=\"159\", \"Not/A)Brand\";v=\"8\", \"Chromium\";v=\"159\"", mobile.profile.secChUa());
    try testing.expectString("Linux armv8l", mobile.profile.navPlatform());
    try testing.expectString("Android", mobile.profile.uaPlatform());
    try testing.expectString("14.0.0", mobile.profile.platformVersion());
    try testing.expectString("Pixel 8", mobile.profile.model());
    try testing.expectString("159.0.0.0", mobile.profile.uaFullVersion());
    try testing.expectString("", mobile.profile.architecture());
    try testing.expectString("", mobile.profile.bitness());
    try testing.expect(!mobile.profile.hasPdfPlugins());
    var ff: [max_form_factors][]const u8 = undefined;
    try testing.expectString("Mobile", mobile.profile.fillFormFactors(&ff)[0]);
}

test "zenith.identity: macOS, Windows, GREASE brand ordering, and header injection rejection" {
    const mac = try resolve(.{
        .user_agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36",
    });
    try testing.expectEqual(PlatformFamily.macos, mac.profile.platform_family);
    try testing.expectString("\"macOS\"", mac.profile.secChUaPlatform());
    try testing.expectString("macOS", mac.profile.uaPlatform());
    try testing.expectString("MacIntel", mac.profile.navPlatform());
    try testing.expectString("15.0.0", mac.profile.platformVersion());
    try testing.expectString("?0", mac.profile.secChUaMobile());
    try testing.expect(mac.profile.hasPdfPlugins());

    const win = try resolve(.{
        .user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/135.0.7049.85 Safari/537.36",
        .accept_language = "zh-CN,zh;q=0.9,en;q=0.8",
    });
    try testing.expectEqual(PlatformFamily.windows, win.profile.platform_family);
    try testing.expectString("\"Windows\"", win.profile.secChUaPlatform());
    try testing.expectString("Win32", win.profile.navPlatform());
    try testing.expectString("10.0.0", win.profile.platformVersion());
    try testing.expectString("135.0.7049.85", win.profile.uaFullVersion());
    try testing.expectString("\"Google Chrome\";v=\"135\", \"Not-A.Brand\";v=\"8\", \"Chromium\";v=\"135\"", win.profile.secChUa());
    try testing.expectString("zh-CN,zh;q=0.9,en;q=0.8", win.accept_language);

    var brands: [max_brands]BrandVersion = undefined;
    const b = win.profile.fillBrands(&brands);
    try testing.expectString("Google Chrome", b[0].brand);
    try testing.expectString("135", b[0].version);
    try testing.expectString("Not-A.Brand", b[1].brand);
    try testing.expectString("8", b[1].version);
    try testing.expectString("Chromium", b[2].brand);
    try testing.expectString("135", b[2].version);

    var full: [max_brands]BrandVersion = undefined;
    const fl = win.profile.fillFullVersionList(&full);
    try testing.expectString("135.0.7049.85", fl[0].version);
    try testing.expectString("8.0.0.0", fl[1].version);
    try testing.expectString("135.0.7049.85", fl[2].version);

    try testing.expectError(error.NonPrintable, resolve(.{
        .user_agent = "Mozilla/5.0\r\nX-Injected: 1",
    }));
    try testing.expectError(error.InvalidHeaderValue, resolve(.{
        .accept_language = "en-US\r\nX-Injected: 1",
    }));
}

test "zenith.identity: applyToClient installs derived profile onto HttpClient without Lightpanda" {
    var client: lp.HttpClient = undefined;
    try client.init(testing.test_app);
    defer client.deinit();

    const resolved = try resolve(.{
        .user_agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36",
        .accept_language = "zh-CN,zh;q=0.9",
    });
    try applyToClient(resolved, &client);

    try testing.expectString(resolved.user_agent, client.getUserAgent());
    try testing.expectString("zh-CN,zh;q=0.9", client.getAcceptLanguage());
    try testing.expect(client.zenith_identity != null);
    try testing.expectString("\"macOS\"", client.zenith_identity.?.secChUaPlatform());

    const headers = client.baselineHeaders();
    try testing.expectString("User-Agent", headers[0].name);
    try testing.expectString(resolved.user_agent, headers[0].value);
    try testing.expectString("Sec-Ch-Ua", headers[1].name);
    try testing.expectString("\"Chromium\";v=\"136\", \"Google Chrome\";v=\"136\", \"Not.A/Brand\";v=\"99\"", headers[1].value);
    try testing.expectString("Sec-Ch-Ua-Mobile", headers[2].name);
    try testing.expectString("?0", headers[2].value);
    try testing.expectString("Accept-Language", headers[3].name);
    try testing.expectString("zh-CN,zh;q=0.9", headers[3].value);
}

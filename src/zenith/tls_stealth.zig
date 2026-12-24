const std = @import("std");
const lp = @import("lightpanda");
const crypto = @import("../sys/libcrypto.zig");

comptime {
    // Ensure libcurl's redirected nghttp2 C symbols are always emitted whenever
    // the TLS/HTTP transport is linked.
    _ = @import("h2_stealth.zig");
}

/// Chrome's exact TLS 1.2 cipher list (BoringSSL automatically prepends the 3
/// TLS 1.3 cipher suites: TLS_AES_128_GCM_SHA256, TLS_AES_256_GCM_SHA384,
/// TLS_CHACHA20_POLY1305_SHA256, plus a GREASE cipher suite).
pub const chrome_tls12_ciphers: [*:0]const u8 =
    "ECDHE-ECDSA-AES128-GCM-SHA256:" ++
    "ECDHE-RSA-AES128-GCM-SHA256:" ++
    "ECDHE-ECDSA-AES256-GCM-SHA384:" ++
    "ECDHE-RSA-AES256-GCM-SHA384:" ++
    "ECDHE-ECDSA-CHACHA20-POLY1305:" ++
    "ECDHE-RSA-CHACHA20-POLY1305:" ++
    "ECDHE-RSA-AES128-SHA:" ++
    "ECDHE-RSA-AES256-SHA:" ++
    "AES128-GCM-SHA256:" ++
    "AES256-GCM-SHA384:" ++
    "AES128-SHA:" ++
    "AES256-SHA";

pub const chrome_sigalgs: [*:0]const u8 =
    "ecdsa_secp256r1_sha256:" ++
    "rsa_pss_rsae_sha256:" ++
    "rsa_pkcs1_sha256:" ++
    "ecdsa_secp384r1_sha384:" ++
    "rsa_pss_rsae_sha384:" ++
    "rsa_pkcs1_sha384:" ++
    "rsa_pss_rsae_sha512:" ++
    "rsa_pkcs1_sha512";

const SSL_CB_HANDSHAKE_START: c_int = 0x10;

const SslInfoCallback = *const fn (ssl: *const crypto.SSL, where: c_int, ret: c_int) callconv(.c) void;

extern fn SSL_CTX_set_permute_extensions(ctx: *crypto.SSL_CTX, enabled: c_int) void;
extern fn SSL_CTX_set_cipher_list(ctx: *crypto.SSL_CTX, str: [*:0]const u8) c_int;
extern fn SSL_CTX_set1_sigalgs_list(ctx: *crypto.SSL_CTX, str: [*:0]const u8) c_int;
extern fn SSL_CTX_enable_ocsp_stapling(ctx: *crypto.SSL_CTX) void;
extern fn SSL_CTX_enable_signed_cert_timestamps(ctx: *crypto.SSL_CTX) void;
extern fn SSL_CTX_set_info_callback(ctx: *crypto.SSL_CTX, cb: ?SslInfoCallback) void;
extern fn SSL_set_alps_use_new_codepoint(ssl: *crypto.SSL, use_new: c_int) void;
extern fn SSL_add_application_settings(
    ssl: *crypto.SSL,
    proto: [*]const u8,
    proto_len: usize,
    settings: [*]const u8,
    settings_len: usize,
) c_int;
extern fn SSL_is_server(ssl: *const crypto.SSL) c_int;
extern fn SSL_get_ex_new_index(
    argl: c_long,
    argp: ?*anyopaque,
    unused: ?*anyopaque,
    dup_unused: ?*anyopaque,
    free_func: ?*anyopaque,
) c_int;
extern fn SSL_get_ex_data(ssl: *const crypto.SSL, idx: c_int) ?*anyopaque;
extern fn SSL_set_ex_data(ssl: *crypto.SSL, idx: c_int, data: ?*anyopaque) c_int;

var alps_ex_idx: c_int = -1;
var alps_ex_once = lp.once(initAlpsExIndex);
var alps_applied_marker: u8 = 1;

fn initAlpsExIndex() void {
    alps_ex_idx = SSL_get_ex_new_index(0, null, null, null, null);
}

fn infoCallback(ssl: *const crypto.SSL, where: c_int, _: c_int) callconv(.c) void {
    if ((where & SSL_CB_HANDSHAKE_START) == 0) return;
    if (SSL_is_server(ssl) != 0) return;

    alps_ex_once.call();
    const idx = alps_ex_idx;
    if (idx < 0) return;
    if (SSL_get_ex_data(ssl, idx) != null) return;

    const mut_ssl = @constCast(ssl);
    if (SSL_set_ex_data(mut_ssl, idx, &alps_applied_marker) != 1) return;
    SSL_set_alps_use_new_codepoint(mut_ssl, 1);
    _ = SSL_add_application_settings(mut_ssl, "h2", 2, "", 0);
}

pub fn configureSslCtx(ssl_ctx: *crypto.SSL_CTX) bool {
    SSL_CTX_set_permute_extensions(ssl_ctx, 1);
    if (SSL_CTX_set_cipher_list(ssl_ctx, chrome_tls12_ciphers) != 1) return false;
    if (SSL_CTX_set1_sigalgs_list(ssl_ctx, chrome_sigalgs) != 1) return false;
    SSL_CTX_enable_ocsp_stapling(ssl_ctx);
    SSL_CTX_enable_signed_cert_timestamps(ssl_ctx);
    alps_ex_once.call();
    SSL_CTX_set_info_callback(ssl_ctx, infoCallback);
    return true;
}

const testing = @import("../testing.zig");
const http = @import("../network/http.zig");
const libcurl = @import("../sys/libcurl.zig");
const sys_net = @import("../sys/net.zig");

const ParsedClientHello = struct {
    ciphers: [64]u16 = undefined,
    ciphers_len: usize = 0,
    has_grease_cipher: bool = false,

    ext_types: [32]u16 = undefined,
    ext_len: usize = 0,
    has_grease_ext: bool = false,

    groups: [16]u16 = undefined,
    groups_len: usize = 0,

    sigalgs: [32]u16 = undefined,
    sigalgs_len: usize = 0,

    versions: [8]u16 = undefined,
    versions_len: usize = 0,

    has_sni: bool = false,
    has_ocsp: bool = false,
    has_sct: bool = false,
    has_brotli_cert: bool = false,
    has_alpn_h2: bool = false,
    has_alpn_h1: bool = false,
    has_alps_new_h2: bool = false,
};

fn isGrease(v: u16) bool {
    return (v & 0x0f0f) == 0x0a0a and (v >> 8) == (v & 0xff);
}

fn readU16Be(buf: []const u8, pos: *usize) !u16 {
    if (pos.* + 2 > buf.len) return error.Truncated;
    const v = std.mem.readInt(u16, buf[pos.*..][0..2], .big);
    pos.* += 2;
    return v;
}

fn parseClientHello(raw: []const u8) !ParsedClientHello {
    if (raw.len < 5) return error.Truncated;
    if (raw[0] != 0x16) return error.NotHandshakeRecord;
    const rec_len = std.mem.readInt(u16, raw[3..5], .big);
    if (5 + rec_len > raw.len) return error.Truncated;

    const hs = raw[5 .. 5 + rec_len];
    if (hs.len < 4 or hs[0] != 0x01) return error.NotClientHello;
    const hs_len = (@as(usize, hs[1]) << 16) | (@as(usize, hs[2]) << 8) | hs[3];
    if (4 + hs_len > hs.len) return error.Truncated;

    const body = hs[4 .. 4 + hs_len];
    var pos: usize = 0;

    const client_version_len: usize = 2;
    const random_len: usize = 32;
    const fixed_header_len = client_version_len + random_len;
    if (pos + fixed_header_len > body.len) return error.Truncated;
    pos += fixed_header_len;

    if (pos + 1 > body.len) return error.Truncated;
    const sid_len = body[pos];
    pos += 1;
    if (pos + sid_len > body.len) return error.Truncated;
    pos += sid_len;

    var out: ParsedClientHello = .{};

    const cs_bytes = try readU16Be(body, &pos);
    if (pos + cs_bytes > body.len or cs_bytes % 2 != 0) return error.InvalidCiphers;
    const cs_end = pos + cs_bytes;
    while (pos < cs_end) {
        const cs = try readU16Be(body, &pos);
        if (isGrease(cs)) {
            out.has_grease_cipher = true;
        } else if (out.ciphers_len < out.ciphers.len) {
            out.ciphers[out.ciphers_len] = cs;
            out.ciphers_len += 1;
        }
    }

    if (pos + 1 > body.len) return error.Truncated;
    const comp_len = body[pos];
    pos += 1;
    if (pos + comp_len > body.len) return error.Truncated;
    pos += comp_len;

    const ext_total = try readU16Be(body, &pos);
    if (pos + ext_total > body.len) return error.Truncated;
    const ext_end = pos + ext_total;

    while (pos < ext_end) {
        const etype = try readU16Be(body, &pos);
        const elen = try readU16Be(body, &pos);
        if (pos + elen > ext_end) return error.Truncated;
        const edata = body[pos .. pos + elen];
        pos += elen;

        if (isGrease(etype)) {
            out.has_grease_ext = true;
        } else if (out.ext_len < out.ext_types.len) {
            out.ext_types[out.ext_len] = etype;
            out.ext_len += 1;
        }

        switch (etype) {
            0x0000 => out.has_sni = true,
            0x0005 => out.has_ocsp = true,
            0x0012 => out.has_sct = true,
            0x000a => {
                var p: usize = 0;
                const list_len = try readU16Be(edata, &p);
                const end = @min(edata.len, p + list_len);
                while (p + 2 <= end) {
                    const g = try readU16Be(edata, &p);
                    if (!isGrease(g) and out.groups_len < out.groups.len) {
                        out.groups[out.groups_len] = g;
                        out.groups_len += 1;
                    }
                }
            },
            0x000d => {
                var p: usize = 0;
                const list_len = try readU16Be(edata, &p);
                const end = @min(edata.len, p + list_len);
                while (p + 2 <= end) {
                    const s = try readU16Be(edata, &p);
                    if (!isGrease(s) and out.sigalgs_len < out.sigalgs.len) {
                        out.sigalgs[out.sigalgs_len] = s;
                        out.sigalgs_len += 1;
                    }
                }
            },
            0x0010 => {
                var p: usize = 0;
                const list_len = try readU16Be(edata, &p);
                const end = @min(edata.len, p + list_len);
                while (p < end) {
                    const plen = edata[p];
                    p += 1;
                    if (p + plen > end) break;
                    const proto = edata[p .. p + plen];
                    p += plen;
                    if (std.mem.eql(u8, proto, "h2")) out.has_alpn_h2 = true;
                    if (std.mem.eql(u8, proto, "http/1.1")) out.has_alpn_h1 = true;
                }
            },
            0x001b => {
                if (edata.len >= 3) {
                    const algs_len = edata[0];
                    var p: usize = 1;
                    const end = @min(edata.len, 1 + algs_len);
                    while (p + 2 <= end) {
                        const alg = try readU16Be(edata, &p);
                        if (alg == 0x0002) out.has_brotli_cert = true;
                    }
                }
            },
            0x002b => {
                if (edata.len >= 1) {
                    const vlen = edata[0];
                    var p: usize = 1;
                    const end = @min(edata.len, 1 + vlen);
                    while (p + 2 <= end) {
                        const v = try readU16Be(edata, &p);
                        if (!isGrease(v) and out.versions_len < out.versions.len) {
                            out.versions[out.versions_len] = v;
                            out.versions_len += 1;
                        }
                    }
                }
            },
            0x44cd => {
                var p: usize = 0;
                const list_len = try readU16Be(edata, &p);
                const end = @min(edata.len, p + list_len);
                while (p < end) {
                    const plen = edata[p];
                    p += 1;
                    if (p + plen > end) break;
                    const proto = edata[p .. p + plen];
                    p += plen;
                    if (std.mem.eql(u8, proto, "h2")) out.has_alps_new_h2 = true;
                }
            },
            else => {},
        }
    }

    return out;
}

fn captureClientHelloOnce(curves: ?[:0]const u8) !ParsedClientHello {
    const posix = std.posix;
    const listen_sock = try sys_net.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    defer sys_net.close(listen_sock);

    var addr: posix.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try sys_net.bind(listen_sock, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    try sys_net.listen(listen_sock, 4);

    const bound = try sys_net.boundAddress(listen_sock);
    const port = bound.ip4.port;

    const Capture = struct {
        buf: [4096]u8 = undefined,
        len: usize = 0,
    };
    var cap: Capture = .{};

    const thread = try std.Thread.spawn(.{}, struct {
        fn run(sock: sys_net.socket_t, c: *Capture) void {
            const client_sock = sys_net.accept(sock, null, null, 0) catch return;
            defer sys_net.close(client_sock);
            var total: usize = 0;
            while (total < c.buf.len) {
                const n = posix.read(client_sock, c.buf[total..]) catch break;
                if (n == 0) break;
                total += n;
                if (total >= 5) {
                    const rec_len = std.mem.readInt(u16, c.buf[3..5], .big);
                    if (total >= 5 + rec_len) break;
                }
            }
            c.len = total;
        }
    }.run, .{ listen_sock, &cap });

    const network = &testing.test_app.network;
    var conn = try http.Connection.init(network.certificates, network.config, null);
    defer conn.deinit();

    try conn.setTlsVerify(false, false);
    try conn.setTimeout(3000);
    if (curves) |curve_list| {
        try libcurl.curl_easy_setopt(conn._easy, .ssl_ec_curves, curve_list.ptr);
    }

    var resolve_buf: [64]u8 = undefined;
    const resolve_entry = try std.fmt.bufPrintSentinel(&resolve_buf, "stealth.test:{d}:127.0.0.1", .{port}, 0);
    const resolve_slist = libcurl.curl_slist_append(null, resolve_entry.ptr) orelse return error.OutOfMemory;
    defer libcurl.curl_slist_free_all(resolve_slist);
    try libcurl.curl_easy_setopt(conn._easy, .resolve, resolve_slist);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "https://stealth.test:{d}/", .{port}, 0);
    try conn.setURL(url);

    if (conn.perform()) |_| {
        return error.UnexpectedHandshakeSuccess;
    } else |_| {}
    thread.join();

    return parseClientHello(cap.buf[0..cap.len]);
}

test "zenith.tls_stealth: loopback ClientHello matches Chrome ciphers, sigalgs, curves, OCSP/SCT, ALPS h2, and extension permutation" {
    const expected_ciphers = [_]u16{
        0x1301, 0x1302, 0x1303,
        0xc02b, 0xc02f, 0xc02c,
        0xc030, 0xcca9, 0xcca8,
        0xc013, 0xc014, 0x009c,
        0x009d, 0x002f, 0x0035,
    };
    const expected_sigalgs = [_]u16{
        0x0403, 0x0804, 0x0401, 0x0503,
        0x0805, 0x0501, 0x0806, 0x0601,
    };
    const expected_groups = [_]u16{ 0x11ec, 0x001d, 0x0017, 0x0018 };
    const expected_versions = [_]u16{ 0x0304, 0x0303 };

    const first = try captureClientHelloOnce(null);
    try testing.expect(first.has_grease_cipher);
    try testing.expect(first.has_grease_ext);
    try testing.expect(first.has_sni);
    try testing.expect(first.has_ocsp);
    try testing.expect(first.has_sct);
    try testing.expect(first.has_brotli_cert);
    try testing.expect(first.has_alpn_h2);
    try testing.expect(first.has_alpn_h1);
    try testing.expect(first.has_alps_new_h2);

    try testing.expectEqualSlices(u16, &expected_ciphers, first.ciphers[0..first.ciphers_len]);
    try testing.expectEqualSlices(u16, &expected_sigalgs, first.sigalgs[0..first.sigalgs_len]);
    try testing.expectEqualSlices(u16, &expected_groups, first.groups[0..first.groups_len]);
    try testing.expectEqualSlices(u16, &expected_versions, first.versions[0..first.versions_len]);

    var saw_different_order = false;
    for (0..8) |_| {
        const next = try captureClientHelloOnce(null);
        if (!std.mem.eql(u16, first.ext_types[0..first.ext_len], next.ext_types[0..next.ext_len])) {
            saw_different_order = true;
            break;
        }
    }
    try testing.expect(saw_different_order);

    const custom = try captureClientHelloOnce("X25519:P-256");
    try testing.expectEqualSlices(u16, &[_]u16{ 0x001d, 0x0017 }, custom.groups[0..custom.groups_len]);
}

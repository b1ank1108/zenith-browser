const std = @import("std");

pub const Nghttp2Session = opaque {};
pub const Nghttp2DataProvider = opaque {};

pub const Nghttp2SettingsEntry = extern struct {
    settings_id: i32,
    value: u32,
};

pub const Nghttp2Nv = extern struct {
    name: ?[*]u8,
    value: ?[*]u8,
    namelen: usize,
    valuelen: usize,
    flags: u8,
};

pub const Nghttp2PrioritySpec = extern struct {
    stream_id: i32,
    weight: i32,
    exclusive: u8,
};

const SETTINGS_HEADER_TABLE_SIZE: i32 = 1;
const SETTINGS_ENABLE_PUSH: i32 = 2;
const SETTINGS_INITIAL_WINDOW_SIZE: i32 = 4;
const SETTINGS_MAX_HEADER_LIST_SIZE: i32 = 6;

pub const chrome_settings = [_]Nghttp2SettingsEntry{
    .{ .settings_id = SETTINGS_HEADER_TABLE_SIZE, .value = 65536 },
    .{ .settings_id = SETTINGS_ENABLE_PUSH, .value = 0 },
    .{ .settings_id = SETTINGS_INITIAL_WINDOW_SIZE, .value = 6291456 },
    .{ .settings_id = SETTINGS_MAX_HEADER_LIST_SIZE, .value = 262144 },
};

/// Curl's HTTP2_HUGE_WINDOW_SIZE (100 * 10 MiB) sent for stream 0 at session init.
pub const curl_initial_conn_window_size: i32 = 1048576000;

/// Chrome's target connection receive window (15 MiB), yielding WINDOW_UPDATE 15663105
/// above the RFC 9113 default 65535 initial connection window.
pub const chrome_conn_window_size: i32 = 15728640;

pub const chrome_priority_spec: Nghttp2PrioritySpec = .{
    .stream_id = 0,
    .weight = 256,
    .exclusive = 1,
};

extern fn nghttp2_submit_settings(
    session: *Nghttp2Session,
    flags: u8,
    iv: ?[*]const Nghttp2SettingsEntry,
    niv: usize,
) c_int;

extern fn nghttp2_session_set_local_window_size(
    session: *Nghttp2Session,
    flags: u8,
    stream_id: i32,
    window_size: i32,
) c_int;

extern fn nghttp2_submit_request(
    session: *Nghttp2Session,
    pri_spec: ?*const Nghttp2PrioritySpec,
    nva: ?[*]const Nghttp2Nv,
    nvlen: usize,
    data_prd: ?*const Nghttp2DataProvider,
    stream_user_data: ?*anyopaque,
) i32;

pub fn shouldRewriteInitialSettings(iv: ?[*]const Nghttp2SettingsEntry, niv: usize) bool {
    const entries = iv orelse return false;
    return niv == 3 and entries[0].settings_id == 3;
}

pub fn rewriteLocalWindowSize(stream_id: i32, window_size: i32) i32 {
    if (stream_id == 0 and window_size == curl_initial_conn_window_size) {
        return chrome_conn_window_size;
    }
    return window_size;
}

fn nvName(nv: Nghttp2Nv) []const u8 {
    const ptr = nv.name orelse return "";
    return ptr[0..nv.namelen];
}

fn pseudoHeaderRank(name: []const u8) u8 {
    if (std.mem.eql(u8, name, ":method")) return 0;
    if (std.mem.eql(u8, name, ":authority")) return 1;
    if (std.mem.eql(u8, name, ":scheme")) return 2;
    if (std.mem.eql(u8, name, ":path")) return 3;
    return 4;
}

/// Reorder leading HTTP/2 pseudo-headers from curl's m,s,a,p into Chrome's
/// m,a,s,p (:method, :authority, :scheme, :path) while preserving the order of
/// all regular headers verbatim.
pub fn reorderPseudoHeaders(src: []const Nghttp2Nv, dst: []Nghttp2Nv) void {
    std.debug.assert(src.len == dst.len);
    @memcpy(dst, src);

    var pseudo_count: usize = 0;
    while (pseudo_count < dst.len) : (pseudo_count += 1) {
        const name = nvName(dst[pseudo_count]);
        if (name.len == 0 or name[0] != ':') break;
    }
    if (pseudo_count <= 1) return;

    var i: usize = 1;
    while (i < pseudo_count) : (i += 1) {
        const key = dst[i];
        const key_rank = pseudoHeaderRank(nvName(key));
        var j: usize = i;
        while (j > 0 and pseudoHeaderRank(nvName(dst[j - 1])) > key_rank) : (j -= 1) {
            dst[j] = dst[j - 1];
        }
        dst[j] = key;
    }
}

pub export fn zenith_nghttp2_submit_settings(
    session: *Nghttp2Session,
    flags: u8,
    iv: ?[*]const Nghttp2SettingsEntry,
    niv: usize,
) callconv(.c) c_int {
    if (shouldRewriteInitialSettings(iv, niv)) {
        return nghttp2_submit_settings(session, flags, &chrome_settings, chrome_settings.len);
    }
    return nghttp2_submit_settings(session, flags, iv, niv);
}

pub export fn zenith_nghttp2_session_set_local_window_size(
    session: *Nghttp2Session,
    flags: u8,
    stream_id: i32,
    window_size: i32,
) callconv(.c) c_int {
    return nghttp2_session_set_local_window_size(
        session,
        flags,
        stream_id,
        rewriteLocalWindowSize(stream_id, window_size),
    );
}

pub export fn zenith_nghttp2_submit_request(
    session: *Nghttp2Session,
    pri_spec: ?*const Nghttp2PrioritySpec,
    nva: ?[*]const Nghttp2Nv,
    nvlen: usize,
    data_prd: ?*const Nghttp2DataProvider,
    stream_user_data: ?*anyopaque,
) callconv(.c) i32 {
    _ = pri_spec;
    const raw_nva = nva orelse return nghttp2_submit_request(session, &chrome_priority_spec, nva, nvlen, data_prd, stream_user_data);
    if (nvlen == 0) {
        return nghttp2_submit_request(session, &chrome_priority_spec, nva, nvlen, data_prd, stream_user_data);
    }

    const src = raw_nva[0..nvlen];
    var stack_buf: [96]Nghttp2Nv = undefined;
    if (nvlen <= stack_buf.len) {
        reorderPseudoHeaders(src, stack_buf[0..nvlen]);
        return nghttp2_submit_request(session, &chrome_priority_spec, &stack_buf, nvlen, data_prd, stream_user_data);
    }

    const heap_buf = std.heap.c_allocator.alloc(Nghttp2Nv, nvlen) catch {
        return nghttp2_submit_request(session, &chrome_priority_spec, nva, nvlen, data_prd, stream_user_data);
    };
    defer std.heap.c_allocator.free(heap_buf);
    reorderPseudoHeaders(src, heap_buf);
    return nghttp2_submit_request(session, &chrome_priority_spec, heap_buf.ptr, nvlen, data_prd, stream_user_data);
}

const testing = @import("../testing.zig");
const http = @import("../network/http.zig");
const sys_net = @import("../sys/net.zig");
const curl_c = @import("curl");

const Nghttp2HdInflater = opaque {};
extern fn nghttp2_hd_inflate_new(inflater_ptr: *?*Nghttp2HdInflater) c_int;
extern fn nghttp2_hd_inflate_del(inflater: *Nghttp2HdInflater) void;
extern fn nghttp2_hd_inflate_hd2(
    inflater: *Nghttp2HdInflater,
    nv_out: *Nghttp2Nv,
    inflate_flags: *c_int,
    in: [*]const u8,
    inlen: usize,
    in_final: c_int,
) isize;

const NGHTTP2_HD_INFLATE_FINAL: c_int = 0x01;
const NGHTTP2_HD_INFLATE_EMIT: c_int = 0x02;

const H2Capture = struct {
    preface_ok: bool = false,
    settings: [16]Nghttp2SettingsEntry = undefined,
    settings_len: usize = 0,
    conn_window_update: ?u32 = null,
    header_names_buf: [2048]u8 = undefined,
    header_names_used: usize = 0,
    header_name_spans: [64]struct { start: usize, len: usize } = undefined,
    header_count: usize = 0,

    fn headerName(self: *const H2Capture, i: usize) []const u8 {
        const s = self.header_name_spans[i];
        return self.header_names_buf[s.start .. s.start + s.len];
    }

    fn appendHeaderName(self: *H2Capture, name: []const u8) void {
        if (self.header_count >= self.header_name_spans.len) return;
        if (self.header_names_used + name.len > self.header_names_buf.len) return;
        @memcpy(self.header_names_buf[self.header_names_used .. self.header_names_used + name.len], name);
        self.header_name_spans[self.header_count] = .{ .start = self.header_names_used, .len = name.len };
        self.header_names_used += name.len;
        self.header_count += 1;
    }
};

fn readExact(sock: sys_net.socket_t, buf: []u8) bool {
    var off: usize = 0;
    while (off < buf.len) {
        const n = std.posix.read(sock, buf[off..]) catch return false;
        if (n == 0) return false;
        off += n;
    }
    return true;
}

fn writeAll(sock: sys_net.socket_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = sys_net.write(sock, data[off..]) catch return false;
        if (n == 0) return false;
        off += n;
    }
    return true;
}

const h2_frame_data: u8 = 0x00;
const h2_frame_headers: u8 = 0x01;
const h2_frame_settings: u8 = 0x04;
const h2_frame_goaway: u8 = 0x07;
const h2_frame_window_update: u8 = 0x08;
const h2_flag_ack_or_end_stream: u8 = 0x01;
const h2_flag_end_headers: u8 = 0x04;
const h2_flag_padded: u8 = 0x08;
const h2_flag_priority: u8 = 0x20;
const hpack_indexed_status_200: u8 = 0x88;

fn writeH2Frame(sock: sys_net.socket_t, ftype: u8, flags: u8, stream_id: u32, payload: []const u8) bool {
    var hdr: [9]u8 = .{
        @intCast((payload.len >> 16) & 0xff),
        @intCast((payload.len >> 8) & 0xff),
        @intCast(payload.len & 0xff),
        ftype,
        flags,
        0,
        0,
        0,
        0,
    };
    std.mem.writeInt(u32, hdr[5..9], stream_id, .big);
    if (!writeAll(sock, &hdr)) return false;
    return payload.len == 0 or writeAll(sock, payload);
}

fn h2CaptureServer(listen_sock: sys_net.socket_t, cap: *H2Capture) void {
    const sock = sys_net.accept(listen_sock, null, null, 0) catch return;
    defer sys_net.close(sock);

    const expected_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    var preface: [expected_preface.len]u8 = undefined;
    if (!readExact(sock, &preface)) return;
    cap.preface_ok = std.mem.eql(u8, &preface, expected_preface);

    _ = writeH2Frame(sock, h2_frame_settings, 0, 0, &.{});

    var inflater: ?*Nghttp2HdInflater = null;
    if (nghttp2_hd_inflate_new(&inflater) != 0) return;
    defer nghttp2_hd_inflate_del(inflater.?);

    var payload: [16384]u8 = undefined;
    var req_stream_id: u32 = 0;

    for (0..32) |_| {
        var hdr: [9]u8 = undefined;
        if (!readExact(sock, &hdr)) break;
        const flen = (@as(usize, hdr[0]) << 16) | (@as(usize, hdr[1]) << 8) | hdr[2];
        const ftype = hdr[3];
        const fflags = hdr[4];
        const stream_id = std.mem.readInt(u32, hdr[5..9], .big) & 0x7fffffff;
        if (flen > payload.len) break;
        if (flen > 0 and !readExact(sock, payload[0..flen])) break;
        const body = payload[0..flen];

        switch (ftype) {
            h2_frame_settings => {
                if ((fflags & h2_flag_ack_or_end_stream) == 0 and stream_id == 0 and cap.settings_len == 0) {
                    var i: usize = 0;
                    while (i + 6 <= body.len and cap.settings_len < cap.settings.len) : (i += 6) {
                        const id = std.mem.readInt(u16, body[i..][0..2], .big);
                        const val = std.mem.readInt(u32, body[i + 2 ..][0..4], .big);
                        cap.settings[cap.settings_len] = .{ .settings_id = id, .value = val };
                        cap.settings_len += 1;
                    }
                    _ = writeH2Frame(sock, h2_frame_settings, h2_flag_ack_or_end_stream, 0, &.{});
                }
            },
            h2_frame_window_update => {
                if (stream_id == 0 and body.len == 4 and cap.conn_window_update == null) {
                    cap.conn_window_update = std.mem.readInt(u32, body[0..4], .big) & 0x7fffffff;
                }
            },
            h2_frame_headers => {
                req_stream_id = stream_id;
                var start: usize = 0;
                var end: usize = body.len;
                if ((fflags & h2_flag_padded) != 0 and start < end) {
                    const pad_len = body[start];
                    start += 1;
                    if (pad_len <= end - start) end -= pad_len;
                }
                if ((fflags & h2_flag_priority) != 0 and start + 5 <= end) {
                    start += 5;
                }
                var hblock = body[start..end];
                const in_final: c_int = if ((fflags & h2_flag_end_headers) != 0) 1 else 0;
                while (hblock.len > 0) {
                    var nv: Nghttp2Nv = undefined;
                    var iflags: c_int = 0;
                    const rv = nghttp2_hd_inflate_hd2(inflater.?, &nv, &iflags, hblock.ptr, hblock.len, in_final);
                    if (rv < 0) break;
                    hblock = hblock[@intCast(rv)..];
                    if ((iflags & NGHTTP2_HD_INFLATE_EMIT) != 0) {
                        if (nv.name) |p| cap.appendHeaderName(p[0..nv.namelen]);
                    }
                    if ((iflags & NGHTTP2_HD_INFLATE_FINAL) != 0) break;
                }
                if (in_final == 1) {
                    _ = writeH2Frame(sock, h2_frame_headers, h2_flag_end_headers, req_stream_id, &.{hpack_indexed_status_200});
                    _ = writeH2Frame(sock, h2_frame_data, h2_flag_ack_or_end_stream, req_stream_id, "ok");

                    // Send GOAWAY (last_stream=req_stream_id, NO_ERROR), half-close,
                    // and drain client bytes so close() does not emit a TCP RST.
                    var goaway_payload = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
                    std.mem.writeInt(u32, goaway_payload[0..4], req_stream_id, .big);
                    _ = writeH2Frame(sock, h2_frame_goaway, 0, 0, &goaway_payload);
                    _ = std.c.shutdown(sock, std.c.SHUT.WR);
                    var drain: [256]u8 = undefined;
                    while (true) {
                        const n = std.posix.read(sock, &drain) catch break;
                        if (n == 0) break;
                    }
                    break;
                }
            },
            else => {},
        }
    }
}

test "zenith.h2_stealth: loopback HTTP/2 captures Chrome SETTINGS, WINDOW_UPDATE 15663105, and m,a,s,p pseudo-header order" {
    const posix = std.posix;
    const listen_sock = try sys_net.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    defer sys_net.close(listen_sock);

    var addr: posix.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try sys_net.bind(listen_sock, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
    try sys_net.listen(listen_sock, 4);

    const bound = try sys_net.boundAddress(listen_sock);
    const port = bound.ip4.port;

    var cap: H2Capture = .{};
    const thread = try std.Thread.spawn(.{}, h2CaptureServer, .{ listen_sock, &cap });

    const network = &testing.test_app.network;
    var conn = try http.Connection.init(network.certificates, network.config, null);
    defer conn.deinit();

    try conn.setTimeout(3000);
    if (curl_c.curl_easy_setopt(conn._easy, curl_c.CURLOPT_HTTP_VERSION, @as(c_long, curl_c.CURL_HTTP_VERSION_2_PRIOR_KNOWLEDGE)) != curl_c.CURLE_OK) {
        return error.CurlSetOptFailed;
    }

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&url_buf, "http://127.0.0.1:{d}/h2-test", .{port}, 0);
    try conn.setURL(url);

    const status = try conn.perform();
    thread.join();

    try testing.expectEqual(@as(u16, 200), status);
    try testing.expect(cap.preface_ok);

    try testing.expectEqual(@as(usize, 4), cap.settings_len);
    for (chrome_settings, 0..) |exp, i| {
        try testing.expectEqual(exp.settings_id, cap.settings[i].settings_id);
        try testing.expectEqual(exp.value, cap.settings[i].value);
    }

    try testing.expectEqual(@as(?u32, 15663105), cap.conn_window_update);

    try testing.expect(cap.header_count >= 4);
    try testing.expectString(":method", cap.headerName(0));
    try testing.expectString(":authority", cap.headerName(1));
    try testing.expectString(":scheme", cap.headerName(2));
    try testing.expectString(":path", cap.headerName(3));
}

test "zenith.h2_stealth: preserves dynamic 1-entry SETTINGS, per-stream WINDOW_UPDATE, and non-pseudo header order" {
    const init_entries = [_]Nghttp2SettingsEntry{
        .{ .settings_id = 3, .value = 100 },
        .{ .settings_id = 4, .value = 65536 },
        .{ .settings_id = 2, .value = 0 },
    };
    const dyn_entry = [_]Nghttp2SettingsEntry{
        .{ .settings_id = 4, .value = 16384 },
    };
    try testing.expect(shouldRewriteInitialSettings(&init_entries, 3));
    try testing.expect(!shouldRewriteInitialSettings(&dyn_entry, 1));
    try testing.expect(!shouldRewriteInitialSettings(null, 0));

    try testing.expectEqual(chrome_conn_window_size, rewriteLocalWindowSize(0, curl_initial_conn_window_size));
    try testing.expectEqual(@as(i32, 1048576000), rewriteLocalWindowSize(1, curl_initial_conn_window_size));
    try testing.expectEqual(@as(i32, 65536), rewriteLocalWindowSize(0, 65536));

    const makeNv = struct {
        fn it(k: []const u8, v: []const u8) Nghttp2Nv {
            return .{
                .name = @constCast(k.ptr),
                .value = @constCast(v.ptr),
                .namelen = k.len,
                .valuelen = v.len,
                .flags = 0,
            };
        }
    }.it;

    const src = [_]Nghttp2Nv{
        makeNv(":method", "GET"),
        makeNv(":scheme", "https"),
        makeNv(":authority", "example.com"),
        makeNv(":path", "/"),
        makeNv("user-agent", "ua"),
        makeNv("accept", "*/*"),
    };
    var dst: [src.len]Nghttp2Nv = undefined;
    reorderPseudoHeaders(&src, &dst);

    try testing.expectString(":method", nvName(dst[0]));
    try testing.expectString(":authority", nvName(dst[1]));
    try testing.expectString(":scheme", nvName(dst[2]));
    try testing.expectString(":path", nvName(dst[3]));
    try testing.expectString("user-agent", nvName(dst[4]));
    try testing.expectString("accept", nvName(dst[5]));
}

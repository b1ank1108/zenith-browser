const std = @import("std");
const lp = @import("lightpanda");

const session_store = @import("session_store.zig");
const Cookie = @import("../browser/webapi/storage/Cookie.zig");
const lp_testing = @import("../testing.zig");

const posix = std.posix;
const testing = std.testing;

const SessionMetadata = session_store.SessionMetadata;
const DEFAULT_SESSION_NAME = session_store.DEFAULT_SESSION_NAME;
const DEFAULT_IDLE_TIMEOUT_MS = session_store.DEFAULT_IDLE_TIMEOUT_MS;
const MAX_STATE_FILE_BYTES = session_store.MAX_STATE_FILE_BYTES;

test "zenith.session_store: validateSessionName accepts [A-Za-z0-9._-] 1..64 and rejects unsafe names" {
    try session_store.validateSessionName("a");
    try session_store.validateSessionName("admin-audit_1.prod");
    const max_len_name: [64]u8 = @splat('a');
    try session_store.validateSessionName(&max_len_name);

    const too_long: [65]u8 = @splat('a');
    for ([_][]const u8{ "", &too_long, ".", "..", "a..b", "../escape", "a/b", "bad\x00name", "has space", "bad:colon" }) |bad| {
        try testing.expectError(error.InvalidSessionName, session_store.validateSessionName(bad));
    }
}

test "zenith.session_store: resolveSessionDir follows env precedence and buildSocketPath stays < 100 bytes" {
    const d1 = try session_store.resolveSessionDirWithEnv(testing.allocator, .{ .session_dir = "/var/run/zb-sess", .browser_tmpdir = "/var/tmp/zb", .tmpdir = "/tmp/custom", .uid = 1000 });
    defer testing.allocator.free(d1);
    try testing.expectEqualStrings("/var/run/zb-sess", d1);
    const d2 = try session_store.resolveSessionDirWithEnv(testing.allocator, .{ .browser_tmpdir = "/var/tmp/zb/", .tmpdir = "/tmp/custom", .uid = 1000 });
    defer testing.allocator.free(d2);
    try testing.expectEqualStrings("/var/tmp/zb/sessions", d2);
    const d3 = try session_store.resolveSessionDirWithEnv(testing.allocator, .{ .tmpdir = "/tmp/custom/", .uid = 42 });
    defer testing.allocator.free(d3);
    try testing.expectEqualStrings("/tmp/custom/zenith-browser-sessions-42", d3);
    const d4 = try session_store.resolveSessionDirWithEnv(testing.allocator, .{ .uid = 7 });
    defer testing.allocator.free(d4);
    try testing.expectEqualStrings("/tmp/zenith-browser-sessions-7", d4);

    const short_sock = try session_store.buildSocketPath(testing.allocator, "/tmp/zb-s", "work");
    defer testing.allocator.free(short_sock);
    try testing.expectEqualStrings("/tmp/zb-s/work.sock", short_sock);
    try testing.expect(short_sock.len < 100);

    const x56: [56]u8 = @splat('x');
    const long_name = "session_" ++ x56;
    const med_dir = "/tmp/dirsegment/dirsegment/dirsegment/dirsegment/dirsegment/sessions";
    const hashed_sock = try session_store.buildSocketPath(testing.allocator, med_dir, long_name);
    defer testing.allocator.free(hashed_sock);
    try testing.expect(hashed_sock.len < 100);
    try testing.expect(std.mem.endsWith(u8, hashed_sock, ".sock"));

    const very_long_dir = "/tmp/verylongdirectoryname/verylongdirectoryname/verylongdirectoryname/verylongdirectoryname/verylongdirectoryname/sessions";
    const fallback_a = try session_store.buildSocketPath(testing.allocator, very_long_dir, "alpha");
    defer testing.allocator.free(fallback_a);
    const fallback_b = try session_store.buildSocketPath(testing.allocator, very_long_dir, "beta");
    defer testing.allocator.free(fallback_b);
    try testing.expect(fallback_a.len < 100);
    try testing.expect(fallback_b.len < 100);
    try testing.expect(!std.mem.eql(u8, fallback_a, fallback_b));
}

test "zenith.session_store: metadata atomic write/read/list mode 0600 and stale cleanup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(lp.io, ".", testing.allocator);
    defer testing.allocator.free(base);

    const raw_dir = try std.fmt.allocPrint(testing.allocator, "{s}/sessions", .{base});
    defer testing.allocator.free(raw_dir);
    const sdir = try session_store.ensureSessionDir(testing.allocator, raw_dir);
    defer testing.allocator.free(sdir);

    const dir_st = try std.Io.Dir.cwd().statFile(lp.io, sdir, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o700), dir_st.permissions.toMode() & 0o777);

    const sock = try session_store.buildSocketPath(testing.allocator, sdir, "audit-1");
    defer testing.allocator.free(sock);
    try session_store.writeFileAtomic0600(testing.allocator, sock, "");

    const meta = SessionMetadata{
        .name = "audit-1",
        .pid = 42424,
        .socket_path = sock,
        .context_id = "ctx-3",
        .created_at_ms = 1700000123456,
        .idle_timeout_ms = DEFAULT_IDLE_TIMEOUT_MS,
    };
    try session_store.writeSessionMetadata(testing.allocator, sdir, meta);

    const mpath = try session_store.metadataPath(testing.allocator, sdir, "audit-1");
    defer testing.allocator.free(mpath);
    const file_st = try std.Io.Dir.cwd().statFile(lp.io, mpath, .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o600), file_st.permissions.toMode() & 0o777);

    const loaded = (try session_store.readSessionMetadata(testing.allocator, sdir, "audit-1")).?;
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualStrings("audit-1", loaded.name);
    try testing.expectEqual(@as(i32, 42424), loaded.pid);
    try testing.expectEqualStrings(sock, loaded.socket_path);
    try testing.expectEqualStrings("ctx-3", loaded.context_id);
    try testing.expectEqual(@as(u64, 1700000123456), loaded.created_at_ms);
    try testing.expectEqual(DEFAULT_IDLE_TIMEOUT_MS, loaded.idle_timeout_ms);

    var updated = meta;
    updated.context_id = "ctx-9";
    try session_store.writeSessionMetadata(testing.allocator, sdir, updated);

    const list = try session_store.listSessionMetadata(testing.allocator, sdir);
    defer {
        for (list) |item| item.deinit(testing.allocator);
        testing.allocator.free(list);
    }
    try testing.expectEqual(@as(usize, 1), list.len);
    try testing.expectEqualStrings("ctx-9", list[0].context_id);

    session_store.cleanupStaleSession(testing.allocator, sdir, "audit-1", sock);
    try testing.expectEqual(@as(?SessionMetadata, null), try session_store.readSessionMetadata(testing.allocator, sdir, "audit-1"));
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(lp.io, sock, .{}));
}

test "zenith.session_store: parseReadyBannerPid and readLineFdWithTimeout read single line without hanging" {
    const pid = try session_store.parseReadyBannerPid("{\"ready\":true,\"socket\":\"/tmp/a.sock\",\"version\":\"1.0\",\"protocol_version\":1,\"pid\":9876}");
    try testing.expectEqual(@as(i32, 9876), pid);
    try testing.expectError(error.InvalidMetadata, session_store.parseReadyBannerPid("{\"ready\":false,\"pid\":9876}"));
    try testing.expectError(error.InvalidMetadata, session_store.parseReadyBannerPid("{\"ready\":true,\"pid\":0}"));

    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe2(&fds, .{ .CLOEXEC = true }));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const msg = "{\"ready\":true,\"pid\":4321}\nignored trailing bytes";
    _ = std.c.write(fds[1], msg.ptr, msg.len);
    const line = try session_store.readLineFdWithTimeout(testing.allocator, fds[0], 500, 4096);
    defer testing.allocator.free(line);
    try testing.expectEqualStrings("{\"ready\":true,\"pid\":4321}", line);
    try testing.expectEqual(@as(i32, 4321), try session_store.parseReadyBannerPid(line));
}

fn findCookieByName(jar: *const Cookie.Jar, name: []const u8) ?*const Cookie {
    var it = jar.iterator();
    while (it.next()) |c| {
        if (std.mem.eql(u8, c.name, name)) return c;
    }
    return null;
}

test "zenith.session_store: saveStateToFile and loadStateFromFile preserve Cookie same_site and expires" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(lp.io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const state_path = try std.fmt.allocPrint(testing.allocator, "{s}/state.json", .{base});
    defer testing.allocator.free(state_path);

    const session = lp_testing.test_session;
    session.cookie_jar.clearRetainingCapacity();
    defer session.cookie_jar.clearRetainingCapacity();

    const now = lp.datetime.timestamp(.real);
    const jar_alloc = session.cookie_jar.allocator;
    const target_url: [:0]const u8 = "https://auth.example.com/";

    try session.cookie_jar.add(
        try Cookie.parse(jar_alloc, target_url, "cross_site=tok1; Path=/; Domain=example.com; Secure; HttpOnly; SameSite=None; Max-Age=86400"),
        now,
        true,
    );
    try session.cookie_jar.add(
        try Cookie.parse(jar_alloc, target_url, "strict_auth=tok2; Path=/; Secure; SameSite=Strict; Max-Age=7200"),
        now,
        true,
    );
    try session.cookie_jar.add(
        try Cookie.fromFields(jar_alloc, target_url, .{
            .name = "lax_explicit",
            .value = "tok3",
            .path = "/",
            .expires = @as(f64, @floatFromInt(now + 3600)) + 0.5,
            .secure = true,
            .same_site = .lax,
        }),
        now,
        true,
    );
    try session.cookie_jar.add(
        try Cookie.parse(jar_alloc, target_url, "sess_default=tok4; Path=/; Secure"),
        now,
        true,
    );

    const saved = try session_store.saveStateToFile(session, testing.allocator, state_path);
    try testing.expectEqual(@as(usize, 4), saved.cookies);

    const raw_json = try std.Io.Dir.cwd().readFileAlloc(lp.io, state_path, testing.allocator, .limited(MAX_STATE_FILE_BYTES));
    defer testing.allocator.free(raw_json);
    try testing.expect(std.mem.indexOf(u8, raw_json, "\"same_site\":\"none\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw_json, "\"same_site\":\"strict\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw_json, "\"same_site\":\"lax\"") != null);
    try testing.expect(std.mem.indexOf(u8, raw_json, "\"expires\":") != null);

    session.cookie_jar.clearRetainingCapacity();
    const loaded = try session_store.loadStateFromFile(session, testing.allocator, state_path);
    try testing.expectEqual(@as(usize, 4), loaded.cookies);

    const c_none = findCookieByName(&session.cookie_jar, "cross_site").?;
    try testing.expectEqual(Cookie.SameSite.none, c_none.same_site);
    try testing.expect(!c_none.same_site_default);
    try testing.expect(c_none.expires != null);
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(now + 86400)), c_none.expires.?, 2.0);

    const c_strict = findCookieByName(&session.cookie_jar, "strict_auth").?;
    try testing.expectEqual(Cookie.SameSite.strict, c_strict.same_site);
    try testing.expect(!c_strict.same_site_default);
    try testing.expect(c_strict.expires != null);
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(now + 7200)), c_strict.expires.?, 2.0);

    const c_lax = findCookieByName(&session.cookie_jar, "lax_explicit").?;
    try testing.expectEqual(Cookie.SameSite.lax, c_lax.same_site);
    try testing.expect(!c_lax.same_site_default);
    try testing.expect(c_lax.expires != null);
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(now + 3600)) + 0.5, c_lax.expires.?, 0.01);

    const c_def = findCookieByName(&session.cookie_jar, "sess_default").?;
    try testing.expectEqual(Cookie.SameSite.lax, c_def.same_site);
    try testing.expect(c_def.same_site_default);
    try testing.expectEqual(@as(?f64, null), c_def.expires);

    var hdr: std.Io.Writer.Allocating = .init(testing.allocator);
    defer hdr.deinit();
    try session.cookie_jar.forRequest("https://api.example.com/", &hdr.writer, .{
        .origin_url = .{ .url = "https://other.test/" },
        .is_http = true,
        .kind = .subresource,
    });
    try testing.expectEqualStrings("cross_site=tok1", hdr.written());
}

test "zenith.session_store: loadStateFromFile skips expired cookies and rejects invalid same_site or expires" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(lp.io, ".", testing.allocator);
    defer testing.allocator.free(base);

    const session = lp_testing.test_session;
    session.cookie_jar.clearRetainingCapacity();
    defer session.cookie_jar.clearRetainingCapacity();

    const now = lp.datetime.timestamp(.real);
    const future_exp = now + 3600;
    const past_exp = now -| 60;

    const mixed_path = try std.fmt.allocPrint(testing.allocator, "{s}/mixed.json", .{base});
    defer testing.allocator.free(mixed_path);
    const mixed_json = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"version\":1,\"cookies\":[" ++
            "{{\"name\":\"alive\",\"value\":\"ok\",\"domain\":\"example.com\",\"path\":\"/\",\"secure\":true,\"http_only\":true,\"same_site\":\"Strict\",\"expires\":{d}}}," ++
            "{{\"name\":\"expired\",\"value\":\"old\",\"domain\":\"example.com\",\"path\":\"/\",\"secure\":false,\"http_only\":false,\"expires\":{d}}}," ++
            "{{\"name\":\"session_null\",\"value\":\"s\",\"domain\":\"example.com\",\"path\":\"/\",\"secure\":false,\"http_only\":false,\"same_site\":null,\"expires\":null}}" ++
            "],\"origins\":{{}}}}",
        .{ future_exp, past_exp },
    );
    defer testing.allocator.free(mixed_json);
    try session_store.writeFileAtomic0600(testing.allocator, mixed_path, mixed_json);

    const counts = try session_store.loadStateFromFile(session, testing.allocator, mixed_path);
    try testing.expectEqual(@as(usize, 2), counts.cookies);
    try testing.expectEqual(@as(usize, 2), session.cookie_jar.len);
    try testing.expect(findCookieByName(&session.cookie_jar, "expired") == null);

    const alive = findCookieByName(&session.cookie_jar, "alive").?;
    try testing.expectEqual(Cookie.SameSite.strict, alive.same_site);
    try testing.expect(!alive.same_site_default);
    try testing.expectEqual(@as(?f64, @floatFromInt(future_exp)), alive.expires);

    const sess_null = findCookieByName(&session.cookie_jar, "session_null").?;
    try testing.expect(sess_null.same_site_default);
    try testing.expectEqual(@as(?f64, null), sess_null.expires);

    const invalid_cases = [_][]const u8{
        "{\"version\":1,\"cookies\":[{\"name\":\"a\",\"value\":\"1\",\"domain\":\"example.com\",\"same_site\":\"bogus\"}]}",
        "{\"version\":1,\"cookies\":[{\"name\":\"a\",\"value\":\"1\",\"domain\":\"example.com\",\"same_site\":\"none\",\"secure\":false}]}",
        "{\"version\":1,\"cookies\":[{\"name\":\"a\",\"value\":\"1\",\"domain\":\"example.com\",\"expires\":\"soon\"}]}",
        "{\"version\":1,\"cookies\":[{\"name\":\"a\",\"value\":\"1\",\"domain\":\"example.com\",\"same_site\":123}]}",
    };
    for (invalid_cases, 0..) |payload, idx| {
        const bad_path = try std.fmt.allocPrint(testing.allocator, "{s}/bad-{d}.json", .{ base, idx });
        defer testing.allocator.free(bad_path);
        try session_store.writeFileAtomic0600(testing.allocator, bad_path, payload);
        try testing.expectError(error.InvalidStateJson, session_store.loadStateFromFile(session, testing.allocator, bad_path));
    }
    try testing.expectEqual(@as(usize, 2), session.cookie_jar.len);
}

test "zenith.session_store: DEFAULT_SESSION_NAME and extended SessionMetadata round-trip with legacy JSON tolerance" {
    try testing.expectEqualStrings("default", DEFAULT_SESSION_NAME);
    try session_store.validateSessionName(DEFAULT_SESSION_NAME);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(lp.io, ".", testing.allocator);
    defer testing.allocator.free(base);
    const sdir = try session_store.ensureSessionDir(testing.allocator, base);
    defer testing.allocator.free(sdir);

    const sock = try session_store.buildSocketPath(testing.allocator, sdir, DEFAULT_SESSION_NAME);
    defer testing.allocator.free(sock);

    const meta = SessionMetadata{
        .name = DEFAULT_SESSION_NAME,
        .pid = 51515,
        .socket_path = sock,
        .context_id = "ctx-7",
        .created_at_ms = 1700000999000,
        .idle_timeout_ms = DEFAULT_IDLE_TIMEOUT_MS,
        .load_mode = "full",
        .proxy = "http://127.0.0.1:8080",
        .mobile = true,
        .allow_private_ip = true,
        .read_only = true,
        .download_dir = "/tmp/dl-test",
        .init_scripts_count = 2,
        .has_response_rules = true,
        .viewport = "1280x720",
        .accept_language = "zh-CN,zh;q=0.9",
        .scope_hosts = "api.app.test,app.test",
        .ignore_cert_errors = false,
        .headers_count = 2,
        .timezone = "Europe/Vienna",
        .fingerprint_seed = 424242,
        .input_mode = "human",
    };
    try session_store.writeSessionMetadata(testing.allocator, sdir, meta);

    const loaded = (try session_store.readSessionMetadata(testing.allocator, sdir, DEFAULT_SESSION_NAME)).?;
    defer loaded.deinit(testing.allocator);
    try testing.expectEqualStrings("full", loaded.load_mode);
    try testing.expectEqualStrings("http://127.0.0.1:8080", loaded.proxy);
    try testing.expect(loaded.mobile and loaded.allow_private_ip and loaded.read_only and loaded.has_response_rules and !loaded.ignore_cert_errors);
    try testing.expectEqualStrings("/tmp/dl-test", loaded.download_dir);
    try testing.expectEqual(@as(usize, 2), loaded.init_scripts_count);
    try testing.expectEqualStrings("1280x720", loaded.viewport);
    try testing.expectEqualStrings("zh-CN,zh;q=0.9", loaded.accept_language);
    try testing.expectEqualStrings("api.app.test,app.test", loaded.scope_hosts);
    try testing.expectEqual(@as(usize, 2), loaded.headers_count);
    try testing.expectEqualStrings("Europe/Vienna", loaded.timezone);
    try testing.expectEqual(@as(u64, 424242), loaded.fingerprint_seed);
    try testing.expectEqualStrings("human", loaded.input_mode);

    const legacy_path = try session_store.metadataPath(testing.allocator, sdir, "legacy-1");
    defer testing.allocator.free(legacy_path);
    const legacy_json =
        \\{"name":"legacy-1","pid":12345,"socket_path":"/tmp/legacy-1.sock","context_id":"ctx-1","created_at_ms":1000,"idle_timeout_ms":900000}
    ;
    try session_store.writeFileAtomic0600(testing.allocator, legacy_path, legacy_json);

    const legacy = (try session_store.readSessionMetadata(testing.allocator, sdir, "legacy-1")).?;
    defer legacy.deinit(testing.allocator);
    try testing.expectEqualStrings("legacy-1", legacy.name);
    try testing.expectEqualStrings("", legacy.load_mode);
    try testing.expectEqualStrings("", legacy.proxy);
    try testing.expect(!legacy.mobile and !legacy.allow_private_ip and !legacy.read_only and !legacy.has_response_rules and legacy.ignore_cert_errors);
    try testing.expectEqualStrings("", legacy.download_dir);
    try testing.expectEqualStrings("", legacy.viewport);
    try testing.expectEqual(@as(usize, 0), legacy.init_scripts_count + legacy.headers_count);
    try testing.expectEqualStrings("", legacy.timezone);
    try testing.expectEqual(@as(u64, 0), legacy.fingerprint_seed);
    try testing.expectEqualStrings("", legacy.input_mode);
}

test "zenith.session_store: SessionMetadata.detectConflicts flags conflicting creation-time options on reattach" {
    const meta = SessionMetadata{
        .name = DEFAULT_SESSION_NAME,
        .pid = 4242,
        .socket_path = "/tmp/default.sock",
        .context_id = "ctx-1",
        .created_at_ms = 1000,
        .idle_timeout_ms = DEFAULT_IDLE_TIMEOUT_MS,
        .load_mode = "full",
        .proxy = "http://secretuser:secretpass@127.0.0.1:8080",
        .mobile = true,
        .allow_private_ip = true,
        .read_only = false,
        .download_dir = "/tmp/dl",
        .init_scripts_count = 1,
        .has_response_rules = true,
        .viewport = "1280x720",
        .accept_language = "en-US",
        .scope_hosts = "app.test",
        .ignore_cert_errors = true,
        .headers_count = 1,
        .timezone = "Europe/Vienna",
        .fingerprint_seed = 42,
        .input_mode = "human",
    };

    const none_omitted = try meta.detectConflicts(testing.allocator, .{});
    defer session_store.freeWarnings(testing.allocator, none_omitted);
    try testing.expectEqual(@as(usize, 0), none_omitted.len);

    const none_matching = try meta.detectConflicts(testing.allocator, .{
        .load_mode = "FULL",
        .proxy = "http://secretuser:secretpass@127.0.0.1:8080",
        .mobile = true,
        .allow_private_ip = true,
        .read_only = false,
        .download_dir = "/tmp/dl/",
        .viewport = "1280X720",
        .accept_language = "en-US",
        .scope_hosts = "APP.TEST",
        .ignore_cert_errors = true,
        .timezone = "Europe/Vienna",
        .fingerprint_seed = 42,
        .input_mode = "HUMAN",
    });
    defer session_store.freeWarnings(testing.allocator, none_matching);
    try testing.expectEqual(@as(usize, 0), none_matching.len);

    const all_conflicts = try meta.detectConflicts(testing.allocator, .{
        .load_mode = "crawl",
        .proxy = "http://127.0.0.1:9090",
        .mobile = false,
        .allow_private_ip = false,
        .read_only = true,
        .download_dir = "/tmp/other-dl",
        .init_scripts_count = 2,
        .has_response_rules = true,
        .viewport = "1440x900",
        .accept_language = "zh-CN",
        .scope_hosts = "other.test",
        .ignore_cert_errors = false,
        .headers_count = 2,
        .timezone = "Asia/Tokyo",
        .fingerprint_seed = 99,
        .input_mode = "fast",
    });
    defer session_store.freeWarnings(testing.allocator, all_conflicts);
    try testing.expectEqual(@as(usize, 16), all_conflicts.len);
    for (all_conflicts) |w| {
        try testing.expect(std.mem.indexOf(u8, w, "secretpass") == null);
        try testing.expect(std.mem.indexOf(u8, w, "secretuser") == null);
    }

    const legacy_meta = SessionMetadata{
        .name = "legacy",
        .pid = 4242,
        .socket_path = "/tmp/legacy.sock",
        .context_id = "ctx-1",
        .created_at_ms = 1000,
        .idle_timeout_ms = DEFAULT_IDLE_TIMEOUT_MS,
    };
    const legacy_ok = try legacy_meta.detectConflicts(testing.allocator, .{
        .load_mode = "full",
        .input_mode = "auto",
    });
    defer session_store.freeWarnings(testing.allocator, legacy_ok);
    try testing.expectEqual(@as(usize, 0), legacy_ok.len);

    const created_empty_conflicts = try legacy_meta.detectConflicts(testing.allocator, .{
        .proxy = "http://127.0.0.1:8080",
        .download_dir = "/tmp/dl",
        .mobile = true,
        .allow_private_ip = true,
        .timezone = "Asia/Tokyo",
        .fingerprint_seed = 7,
        .input_mode = "human",
    });
    defer session_store.freeWarnings(testing.allocator, created_empty_conflicts);
    try testing.expectEqual(@as(usize, 7), created_empty_conflicts.len);
}

test "zenith.session_store: buildDaemonArgv appends --timezone only when non-empty" {
    const argv_plain = session_store.buildDaemonArgv("/bin/zb", "/tmp/s.sock", "4", "900000", null);
    try testing.expectEqualStrings("/bin/zb", std.mem.span(argv_plain[0].?));
    try testing.expectEqualStrings("zenith-rpc", std.mem.span(argv_plain[1].?));
    try testing.expectEqual(@as(?[*:0]const u8, null), argv_plain[8]);

    const argv_empty = session_store.buildDaemonArgv("/bin/zb", "/tmp/s.sock", "4", "900000", "");
    try testing.expectEqual(@as(?[*:0]const u8, null), argv_empty[8]);

    const argv_tz = session_store.buildDaemonArgv("/bin/zb", "/tmp/s.sock", "4", "900000", "Europe/Vienna");
    try testing.expectEqualStrings("--timezone", std.mem.span(argv_tz[8].?));
    try testing.expectEqualStrings("Europe/Vienna", std.mem.span(argv_tz[9].?));
    try testing.expectEqual(@as(?[*:0]const u8, null), argv_tz[10]);
}

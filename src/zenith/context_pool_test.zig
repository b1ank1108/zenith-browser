const std = @import("std");
const lp = @import("lightpanda");

const context_pool = @import("context_pool.zig");
const ContextPool = context_pool.ContextPool;
const CreateContextParams = context_pool.CreateContextParams;
const PageConsoleState = context_pool.PageConsoleState;
const testing = @import("../testing.zig");

test "zenith.context_pool: readRssBytes reports non-zero Linux process RSS" {
    if (@import("builtin").os.tag == .linux) {
        try testing.expect(context_pool.readRssBytes() > 0);
    }
}

test "zenith.context_pool: createContext defaults allow_mutating=true and setReadOnly toggles live" {
    const defaults: CreateContextParams = .{};
    try testing.expect(defaults.allow_mutating);

    var pool = ContextPool.init(testing.test_app, 1);
    defer pool.deinit();

    const created = pool.createContext("{}");
    defer created.deinit(pool.allocator);
    const created_bytes = switch (created) {
        .ok => |b| b,
        .err => return error.TestUnexpectedResult,
    };

    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, created_bytes, .{});
    defer parsed.deinit();
    const ctx_id = parsed.value.object.get("context_id").?.string;

    const to_ro = pool.dispatch(ctx_id, .set_read_only, "{\"read_only\":true}");
    defer to_ro.deinit(pool.allocator);
    try testing.expectJson(.{ .ok = true, .allow_mutating = false }, to_ro.ok);

    const to_rw = pool.dispatch(ctx_id, .set_read_only, "{\"read_only\":false}");
    defer to_rw.deinit(pool.allocator);
    try testing.expectJson(.{ .ok = true, .allow_mutating = true }, to_rw.ok);

    const invalid = pool.dispatch(ctx_id, .set_read_only, "{}");
    defer invalid.deinit(pool.allocator);
    switch (invalid) {
        .err => |e| {
            try testing.expectEqual(@as(i32, -32602), e.code);
            try testing.expectString("invalid_params", e.kind);
        },
        .ok => return error.TestExpectedError,
    }

    const disposed = pool.disposeContext(ctx_id);
    defer disposed.deinit(pool.allocator);
    try testing.expect(disposed == .ok);
}

test "zenith.context_pool: PageConsoleState enforces 512 cap, UTF-8 truncation, level filtering, and 0 leaks" {
    var st = PageConsoleState.init(testing.allocator);
    defer st.deinit();

    var big: [context_pool.MAX_CONSOLE_TEXT_BYTES + 64]u8 = undefined;
    @memset(&big, 'a');
    try st.append("warning", "javascript", &big, "https://a.test/app.js", 12, 1000);
    try testing.expectEqual(context_pool.MAX_CONSOLE_TEXT_BYTES, st.entries.items[0].text.len);

    for (0..520) |i| {
        var msg_buf: [32]u8 = undefined;
        const msg = try std.fmt.bufPrint(&msg_buf, "entry-{d}", .{i});
        try st.append(if (i % 2 == 0) "log" else "error", "console_api", msg, "", 0, @intCast(i));
    }
    try testing.expectEqual(context_pool.MAX_CONSOLE_ENTRIES, st.entries.items.len);
    try testing.expectString("entry-8", st.entries.items[0].text);
    try testing.expectString("entry-519", st.entries.items[context_pool.MAX_CONSOLE_ENTRIES - 1].text);

    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try st.writeEntriesJson(&jws, "error");
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 256), parsed.value.array.items.len);

    st.clear();
    try testing.expectEqual(@as(usize, 0), st.entries.items.len);
}

test "zenith.context_pool: createContext cookies preserve same_site/expires, skip expired, and reject invalid same_site" {
    var pool = ContextPool.init(testing.test_app, 1);
    defer pool.deinit();

    const now = lp.datetime.timestamp(.real);
    const future = now + 7200;
    const past = now -| 60;

    const bad = pool.createContext("{\"cookies\":[{\"name\":\"x\",\"value\":\"1\",\"domain\":\"example.com\",\"secure\":false,\"same_site\":\"none\"}]}");
    defer bad.deinit(pool.allocator);
    switch (bad) {
        .err => |e| try testing.expectString("invalid_params", e.kind),
        .ok => return error.TestExpectedError,
    }

    const params = try std.fmt.allocPrint(
        testing.allocator,
        "{{\"cookies\":[" ++
            "{{\"name\":\"cs\",\"value\":\"v1\",\"domain\":\"example.com\",\"path\":\"/\",\"secure\":true,\"http_only\":true,\"same_site\":\"Strict\",\"expires\":{d}}}," ++
            "{{\"name\":\"cn\",\"value\":\"v2\",\"domain\":\"example.com\",\"path\":\"/\",\"secure\":true,\"same_site\":\"none\",\"expires\":{d}}}," ++
            "{{\"name\":\"old\",\"value\":\"v3\",\"domain\":\"example.com\",\"path\":\"/\",\"expires\":{d}}}" ++
            "]}}",
        .{ future, future, past },
    );
    defer testing.allocator.free(params);

    const created = pool.createContext(params);
    defer created.deinit(pool.allocator);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, created.ok, .{});
    defer parsed.deinit();
    const ctx_id = parsed.value.object.get("context_id").?.string;
    defer {
        const d = pool.disposeContext(ctx_id);
        d.deinit(pool.allocator);
    }

    const run_p = try std.fmt.allocPrint(testing.allocator, "{{\"context_id\":\"{s}\",\"script\":\"return await page.cookies();\",\"include_trace\":true}}", .{ctx_id});
    defer testing.allocator.free(run_p);
    const res = pool.dispatch(ctx_id, .run_script, run_p);
    defer res.deinit(pool.allocator);
    const rp = try std.json.parseFromSlice(std.json.Value, testing.allocator, res.ok, .{});
    defer rp.deinit();
    const arr = rp.value.object.get("result").?.array.items;
    try testing.expectEqual(@as(usize, 2), arr.len);
    var saw_strict = false;
    var saw_none = false;
    for (arr) |item| {
        const nm = item.object.get("name").?.string;
        if (std.mem.eql(u8, nm, "cs")) {
            try testing.expectString("strict", item.object.get("same_site").?.string);
            try testing.expectEqual(@as(i64, @intCast(future)), item.object.get("expires").?.integer);
            saw_strict = true;
        } else if (std.mem.eql(u8, nm, "cn")) {
            try testing.expectString("none", item.object.get("same_site").?.string);
            saw_none = true;
        }
    }
    try testing.expect(saw_strict and saw_none);
    try testing.expectEqual(@as(usize, 2), rp.value.object.get("cookies").?.array.items.len);
}

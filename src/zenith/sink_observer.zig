const std = @import("std");

const Allocator = std.mem.Allocator;

pub const MAX_SNIPPET_BYTES: usize = 512;
pub const MAX_STACK_BYTES: usize = 1024;
pub const MAX_FRAME_ID_BYTES: usize = 64;
pub const MAX_SINK_HITS: usize = 256;

pub const MAX_ROUTE_HISTORY: usize = 128;
pub const MAX_ROUTE_URL_BYTES: usize = 2048;

pub const MAX_PROBE_HITS: usize = 64;
pub const MAX_PROBE_TOKEN_BYTES: usize = 256;

pub const SinkKind = enum {
    innerHTML,
    outerHTML,
    insertAdjacentHTML,
    setHTMLUnsafe,
    @"document.write",
    @"document.writeln",
    document_parse_html_unsafe,
    createContextualFragment,
    @"DOMParser.parseFromString",
    @"script.src",
    @"script.text",
    dynamic_import,
    @"iframe.srcdoc",
    @"iframe.src",
    @"setAttribute.event",
    @"setAttribute.url",
    @"location.href",
    @"location.assign",
    @"location.replace",
    @"window.open",
    eval,
    Function,
    @"setTimeout.string",
    @"setInterval.string",

    pub fn name(self: SinkKind) []const u8 {
        return switch (self) {
            .document_parse_html_unsafe => "Document.parseHTMLUnsafe",
            else => @tagName(self),
        };
    }

    pub fn parse(raw: []const u8) ?SinkKind {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(trimmed, "Document.parseHTMLUnsafe")) {
            return .document_parse_html_unsafe;
        }
        const enum_info = @typeInfo(SinkKind).@"enum";
        inline for (enum_info.field_names, enum_info.field_values) |fname, fval| {
            if (std.ascii.eqlIgnoreCase(trimmed, fname)) {
                return @fromBackingInt(@intCast(fval));
            }
        }
        return null;
    }
};

pub const SinkHit = struct {
    sink: []const u8,
    snippet: []const u8,
    stack: []const u8,
    frame_id: []const u8,

    pub fn deinit(self: *const SinkHit, allocator: Allocator) void {
        allocator.free(self.sink);
        allocator.free(self.snippet);
        allocator.free(self.stack);
        allocator.free(self.frame_id);
    }

    pub fn writeJson(self: *const SinkHit, jws: *std.json.Stringify) !void {
        try jws.beginObject();
        try jws.objectField("sink");
        try writeSafeJsonString(jws, self.sink);
        try jws.objectField("snippet");
        try writeSafeJsonString(jws, self.snippet);
        try jws.objectField("stack");
        try writeSafeJsonString(jws, self.stack);
        try jws.objectField("frame_id");
        try writeSafeJsonString(jws, self.frame_id);
        try jws.endObject();
    }
};

pub const SinkObserver = struct {
    allocator: Allocator,
    enabled: bool = true,
    window_name_read: bool = false,

    sink_hits: std.ArrayList(SinkHit) = .empty,
    route_history: std.ArrayList([]const u8) = .empty,
    probe_hits: std.ArrayList([]const u8) = .empty,

    pub fn init(allocator: Allocator, enabled: bool) SinkObserver {
        return .{
            .allocator = allocator,
            .enabled = enabled,
        };
    }

    pub fn initHeap(allocator: Allocator, enabled: bool) !*SinkObserver {
        const self = try allocator.create(SinkObserver);
        self.* = init(allocator, enabled);
        return self;
    }

    pub fn destroy(self: *SinkObserver) void {
        const allocator = self.allocator;
        self.deinit();
        allocator.destroy(self);
    }

    pub fn deinit(self: *SinkObserver) void {
        self.resetForNavigation();
        self.sink_hits.deinit(self.allocator);
        self.route_history.deinit(self.allocator);
        self.probe_hits.deinit(self.allocator);
    }

    pub fn recordSink(
        self: *SinkObserver,
        kind: SinkKind,
        value: []const u8,
        stack: []const u8,
        frame_id: []const u8,
    ) void {
        if (!self.enabled) return;
        if (value.len == 0) return;
        if (self.sink_hits.items.len >= MAX_SINK_HITS) return;
        self.recordSinkInner(kind, value, stack, frame_id) catch {};
    }

    fn recordSinkInner(
        self: *SinkObserver,
        kind: SinkKind,
        value: []const u8,
        stack: []const u8,
        frame_id: []const u8,
    ) !void {
        const sink_name = kind.name();
        const clipped_snippet = truncateUtf8(value, MAX_SNIPPET_BYTES);
        const clipped_stack = truncateUtf8(stack, MAX_STACK_BYTES);
        const clipped_frame = truncateUtf8(frame_id, MAX_FRAME_ID_BYTES);

        for (self.sink_hits.items) |existing| {
            if (std.mem.eql(u8, existing.sink, sink_name) and
                std.mem.eql(u8, existing.snippet, clipped_snippet) and
                std.mem.eql(u8, existing.frame_id, clipped_frame))
            {
                return;
            }
        }

        const owned_sink = try self.allocator.dupe(u8, sink_name);
        errdefer self.allocator.free(owned_sink);

        const owned_snippet = try self.allocator.dupe(u8, clipped_snippet);
        errdefer self.allocator.free(owned_snippet);

        const owned_stack = try self.allocator.dupe(u8, clipped_stack);
        errdefer self.allocator.free(owned_stack);

        const owned_frame = try self.allocator.dupe(u8, clipped_frame);
        errdefer self.allocator.free(owned_frame);

        try self.sink_hits.append(self.allocator, .{
            .sink = owned_sink,
            .snippet = owned_snippet,
            .stack = owned_stack,
            .frame_id = owned_frame,
        });
    }

    pub fn sinkHits(self: *const SinkObserver) []const SinkHit {
        return self.sink_hits.items;
    }

    pub fn recordRoute(self: *SinkObserver, url: []const u8) void {
        const trimmed = std.mem.trim(u8, url, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "about:blank")) return;
        if (self.route_history.items.len >= MAX_ROUTE_HISTORY) return;

        const clipped = truncateUtf8(trimmed, MAX_ROUTE_URL_BYTES);
        for (self.route_history.items) |existing| {
            if (std.mem.eql(u8, existing, clipped)) return;
        }

        const owned = self.allocator.dupe(u8, clipped) catch return;
        self.route_history.append(self.allocator, owned) catch {
            self.allocator.free(owned);
        };
    }

    pub fn routeHistory(self: *const SinkObserver) []const []const u8 {
        return self.route_history.items;
    }

    pub fn recordProbeHit(self: *SinkObserver, token: []const u8) void {
        const trimmed = std.mem.trim(u8, token, " \t\r\n");
        if (trimmed.len == 0) return;

        const clipped = truncateUtf8(trimmed, MAX_PROBE_TOKEN_BYTES);
        for (self.probe_hits.items) |existing| {
            if (std.mem.eql(u8, existing, clipped)) return;
        }
        if (self.probe_hits.items.len >= MAX_PROBE_HITS) return;

        const owned = self.allocator.dupe(u8, clipped) catch return;
        self.probe_hits.append(self.allocator, owned) catch {
            self.allocator.free(owned);
        };
    }

    pub fn hasProbeHit(self: *const SinkObserver, token: []const u8) bool {
        const trimmed = std.mem.trim(u8, token, " \t\r\n");
        if (trimmed.len == 0) return false;
        for (self.probe_hits.items) |existing| {
            if (std.mem.eql(u8, existing, trimmed)) return true;
        }
        return false;
    }

    pub fn matchedProbeToken(self: *const SinkObserver) ?[]const u8 {
        if (self.probe_hits.items.len == 0) return null;
        return self.probe_hits.items[0];
    }

    pub fn probeHits(self: *const SinkObserver) []const []const u8 {
        return self.probe_hits.items;
    }

    pub fn markWindowNameRead(self: *SinkObserver) void {
        self.window_name_read = true;
    }

    pub fn didReadWindowName(self: *const SinkObserver) bool {
        return self.window_name_read;
    }

    pub fn resetForNavigation(self: *SinkObserver) void {
        self.clearSinkHits();
        self.clearProbeHits();
        self.clearRoutes();
        self.window_name_read = false;
    }

    pub fn resetProbeWindow(self: *SinkObserver) void {
        self.clearSinkHits();
        self.clearProbeHits();
    }

    pub fn writeSinkHitsJson(self: *const SinkObserver, jws: *std.json.Stringify) !void {
        try jws.beginArray();
        for (self.sink_hits.items) |*hit| {
            try hit.writeJson(jws);
        }
        try jws.endArray();
    }

    fn clearSinkHits(self: *SinkObserver) void {
        for (self.sink_hits.items) |*hit| {
            hit.deinit(self.allocator);
        }
        self.sink_hits.clearRetainingCapacity();
    }

    fn clearRoutes(self: *SinkObserver) void {
        for (self.route_history.items) |u| {
            self.allocator.free(u);
        }
        self.route_history.clearRetainingCapacity();
    }

    fn clearProbeHits(self: *SinkObserver) void {
        for (self.probe_hits.items) |tok| {
            self.allocator.free(tok);
        }
        self.probe_hits.clearRetainingCapacity();
    }
};

pub fn truncateUtf8(data: []const u8, max_bytes: usize) []const u8 {
    if (data.len <= max_bytes) return data;
    if (max_bytes == 0) return data[0..0];

    var end = max_bytes;
    var back: usize = 0;
    while (back < 3 and end > 0 and (data[end] & 0xC0) == 0x80) : (back += 1) {
        end -= 1;
    }
    if (back == 3 and (data[end] & 0xC0) == 0x80) {
        return data[0..max_bytes];
    }
    return data[0..end];
}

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

test "sink_observer: all 24 SinkKind variants round-trip name and parse" {
    const expected = [_]struct { kind: SinkKind, name: []const u8 }{
        .{ .kind = .innerHTML, .name = "innerHTML" },
        .{ .kind = .outerHTML, .name = "outerHTML" },
        .{ .kind = .insertAdjacentHTML, .name = "insertAdjacentHTML" },
        .{ .kind = .setHTMLUnsafe, .name = "setHTMLUnsafe" },
        .{ .kind = .@"document.write", .name = "document.write" },
        .{ .kind = .@"document.writeln", .name = "document.writeln" },
        .{ .kind = .document_parse_html_unsafe, .name = "Document.parseHTMLUnsafe" },
        .{ .kind = .createContextualFragment, .name = "createContextualFragment" },
        .{ .kind = .@"DOMParser.parseFromString", .name = "DOMParser.parseFromString" },
        .{ .kind = .@"script.src", .name = "script.src" },
        .{ .kind = .@"script.text", .name = "script.text" },
        .{ .kind = .dynamic_import, .name = "dynamic_import" },
        .{ .kind = .@"iframe.srcdoc", .name = "iframe.srcdoc" },
        .{ .kind = .@"iframe.src", .name = "iframe.src" },
        .{ .kind = .@"setAttribute.event", .name = "setAttribute.event" },
        .{ .kind = .@"setAttribute.url", .name = "setAttribute.url" },
        .{ .kind = .@"location.href", .name = "location.href" },
        .{ .kind = .@"location.assign", .name = "location.assign" },
        .{ .kind = .@"location.replace", .name = "location.replace" },
        .{ .kind = .@"window.open", .name = "window.open" },
        .{ .kind = .eval, .name = "eval" },
        .{ .kind = .Function, .name = "Function" },
        .{ .kind = .@"setTimeout.string", .name = "setTimeout.string" },
        .{ .kind = .@"setInterval.string", .name = "setInterval.string" },
    };
    try std.testing.expectEqual(@as(usize, 24), @typeInfo(SinkKind).@"enum".field_names.len);
    for (expected) |item| {
        try std.testing.expectEqualStrings(item.name, item.kind.name());
        try std.testing.expectEqual(item.kind, SinkKind.parse(item.name).?);
    }
    try std.testing.expectEqual(@as(?SinkKind, null), SinkKind.parse("unknown.sink"));
}

test "sink_observer: disabled mode performs O(1) zero-allocation no-op" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var obs = SinkObserver.init(failing.allocator(), false);
    defer obs.deinit();

    obs.recordSink(.innerHTML, "<div>canary123</div>", "at render (app.js:10:2)", "main");
    try std.testing.expectEqual(@as(usize, 0), obs.sinkHits().len);
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
}

test "sink_observer: truncation, UTF-8 boundary safety, deduplication, and 256 cap" {
    var obs = SinkObserver.init(std.testing.allocator, true);
    defer obs.deinit();

    const long_snippet: [700]u8 = @splat('a');
    const long_stack: [1500]u8 = @splat('s');
    obs.recordSink(.innerHTML, &long_snippet, &long_stack, "main");
    try std.testing.expectEqual(@as(usize, 1), obs.sinkHits().len);
    try std.testing.expectEqual(MAX_SNIPPET_BYTES, obs.sinkHits()[0].snippet.len);
    try std.testing.expectEqual(MAX_STACK_BYTES, obs.sinkHits()[0].stack.len);
    try std.testing.expectEqualStrings("innerHTML", obs.sinkHits()[0].sink);
    try std.testing.expectEqualStrings("main", obs.sinkHits()[0].frame_id);

    // Duplicate (same sink + snippet + frame_id) is ignored.
    obs.recordSink(.innerHTML, &long_snippet, "different stack", "main");
    try std.testing.expectEqual(@as(usize, 1), obs.sinkHits().len);

    // Different frame_id is kept.
    obs.recordSink(.innerHTML, &long_snippet, "frame stack", "iframe-1");
    try std.testing.expectEqual(@as(usize, 2), obs.sinkHits().len);

    // UTF-8 multi-byte boundary safety.
    const utf8_sample = "a中b";
    try std.testing.expectEqualStrings("a", truncateUtf8(utf8_sample, 2));
    try std.testing.expectEqualStrings("a", truncateUtf8(utf8_sample, 3));
    try std.testing.expectEqualStrings("a中", truncateUtf8(utf8_sample, 4));
    var utf8_long: [900]u8 = undefined;
    for (0..300) |i| {
        @memcpy(utf8_long[i * 3 .. i * 3 + 3], "中");
    }
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncateUtf8(&utf8_long, MAX_SNIPPET_BYTES)));

    // Cap at MAX_SINK_HITS (256).
    var buf: [32]u8 = undefined;
    for (0..300) |i| {
        const s = std.fmt.bufPrint(&buf, "val-{d}", .{i}) catch unreachable;
        obs.recordSink(.eval, s, "", "main");
    }
    try std.testing.expectEqual(MAX_SINK_HITS, obs.sinkHits().len);
}

test "sink_observer: route history deduplication and 128 cap" {
    var obs = SinkObserver.init(std.testing.allocator, true);
    defer obs.deinit();

    obs.recordRoute("");
    obs.recordRoute("about:blank");
    obs.recordRoute("https://example.test/#/home");
    obs.recordRoute("https://example.test/#/home");
    try std.testing.expectEqual(@as(usize, 1), obs.routeHistory().len);

    var buf: [64]u8 = undefined;
    for (0..150) |i| {
        const u = std.fmt.bufPrint(&buf, "https://example.test/page/{d}", .{i}) catch unreachable;
        obs.recordRoute(u);
    }
    try std.testing.expectEqual(MAX_ROUTE_HISTORY, obs.routeHistory().len);
}

test "sink_observer: probe hits deduplication, matching, and 64 cap" {
    var obs = SinkObserver.init(std.testing.allocator, true);
    defer obs.deinit();

    try std.testing.expectEqual(@as(?[]const u8, null), obs.matchedProbeToken());
    try std.testing.expect(!obs.hasProbeHit("tok_1"));

    obs.recordProbeHit("  tok_1  ");
    obs.recordProbeHit("tok_1");
    try std.testing.expect(obs.hasProbeHit("tok_1"));
    try std.testing.expectEqualStrings("tok_1", obs.matchedProbeToken().?);
    try std.testing.expectEqual(@as(usize, 1), obs.probeHits().len);

    var buf: [32]u8 = undefined;
    for (0..80) |i| {
        const tok = std.fmt.bufPrint(&buf, "tok_extra_{d}", .{i}) catch unreachable;
        obs.recordProbeHit(tok);
    }
    try std.testing.expectEqual(MAX_PROBE_HITS, obs.probeHits().len);
}

test "sink_observer: resetProbeWindow vs resetForNavigation" {
    var obs = SinkObserver.init(std.testing.allocator, true);
    defer obs.deinit();

    obs.recordSink(.@"location.href", "https://example.test/?q=1", "at go (app.js:2:1)", "main");
    obs.recordRoute("https://example.test/dashboard");
    obs.recordProbeHit("probe_a");
    obs.markWindowNameRead();

    obs.resetProbeWindow();
    try std.testing.expectEqual(@as(usize, 0), obs.sinkHits().len);
    try std.testing.expectEqual(@as(?[]const u8, null), obs.matchedProbeToken());
    try std.testing.expectEqual(@as(usize, 1), obs.routeHistory().len);
    try std.testing.expect(obs.didReadWindowName());

    obs.recordSink(.eval, "test_expr", "", "main");
    obs.recordProbeHit("probe_b");
    obs.resetForNavigation();
    try std.testing.expectEqual(@as(usize, 0), obs.sinkHits().len);
    try std.testing.expectEqual(@as(?[]const u8, null), obs.matchedProbeToken());
    try std.testing.expectEqual(@as(usize, 0), obs.routeHistory().len);
    try std.testing.expect(!obs.didReadWindowName());
}

test "sink_observer: OOM resilience leaks zero memory" {
    for (0..16) |fail_at| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        var obs = SinkObserver.init(failing.allocator(), true);
        defer obs.deinit();

        obs.recordSink(.@"document.write", "hello", "stack", "main");
        obs.recordRoute("https://example.test/a");
        obs.recordProbeHit("tok_oom");
    }
}

test "sink_observer: JSON serialization matches PROTOCOL.md fields and handles non-UTF8" {
    var obs = SinkObserver.init(std.testing.allocator, true);
    defer obs.deinit();

    obs.recordSink(.@"setAttribute.url", "raw\xE9val", "at fn (a.js:1:1)", "main");

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try obs.writeSinkHitsJson(&jws);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, aw.written(), .{});
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 1), parsed.value.array.items.len);
    const obj = parsed.value.array.items[0].object;
    try std.testing.expectEqualStrings("setAttribute.url", obj.get("sink").?.string);
    try std.testing.expectEqualStrings("rawéval", obj.get("snippet").?.string);
    try std.testing.expectEqualStrings("at fn (a.js:1:1)", obj.get("stack").?.string);
    try std.testing.expectEqualStrings("main", obj.get("frame_id").?.string);
}

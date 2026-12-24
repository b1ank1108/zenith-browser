const std = @import("std");
const lp = @import("lightpanda");

const Http = @import("../network/http.zig");
const Cache = @import("../network/cache/Cache.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const MemoryCache = struct {
    const Entry = struct {
        url: []u8,
        content_type: []u8,
        private: bool,
        status: u16,
        stored_at: u64,
        age_at_store: u64,
        max_age: u64,
        must_revalidate: bool,
        etag: ?[]u8,
        last_modified: ?[]u8,
        vary_digest: [Sha256.digest_length]u8,
        headers: []Http.Header,
        body: []u8,
        script_cache: ?[]u8 = null,
        script_cache_muted: bool = false,
        approx_bytes: usize,

        fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
            allocator.free(self.url);
            allocator.free(self.content_type);
            if (self.etag) |v| allocator.free(v);
            if (self.last_modified) |v| allocator.free(v);
            freeHeaders(allocator, self.headers);
            allocator.free(self.body);
            if (self.script_cache) |sc| allocator.free(sc);
        }
    };

    allocator: std.mem.Allocator,
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    entry_limit: u32,
    max_bytes: usize,
    total_bytes: usize = 0,
    private_cache: bool,

    pub fn init(allocator: std.mem.Allocator, entry_limit: u32, max_bytes: usize, private_cache: bool) MemoryCache {
        return .{
            .allocator = allocator,
            .entry_limit = entry_limit,
            .max_bytes = max_bytes,
            .private_cache = private_cache,
        };
    }

    pub fn initCache(allocator: std.mem.Allocator, entry_limit: u32, max_bytes: usize, private_cache: bool) Cache {
        return .{
            .kind = .{ .memory = init(allocator, entry_limit, max_bytes, private_cache) },
            .private_cache = private_cache,
        };
    }

    pub fn deinit(self: *MemoryCache) void {
        for (self.entries.values()) |*e| e.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.total_bytes = 0;
    }

    fn freeHeaders(allocator: std.mem.Allocator, headers: []Http.Header) void {
        for (headers) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(headers);
    }

    fn cloneHeaders(allocator: std.mem.Allocator, src: []const Http.Header) ![]Http.Header {
        const out = try allocator.alloc(Http.Header, src.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |h| {
                allocator.free(h.name);
                allocator.free(h.value);
            }
            allocator.free(out);
        }
        for (src, out) |h, *slot| {
            const name = try allocator.dupe(u8, h.name);
            errdefer allocator.free(name);
            const value = try allocator.dupe(u8, h.value);
            slot.* = .{ .name = name, .value = value };
            built += 1;
        }
        return out;
    }

    fn headersBytes(headers: []const Http.Header) usize {
        var n: usize = headers.len * @sizeOf(Http.Header);
        for (headers) |h| n += h.name.len + h.value.len;
        return n;
    }

    fn varyDigest(headers: []const Http.Header, request_headers: []const Http.Header) [Sha256.digest_length]u8 {
        var sha: Sha256 = .init(.{});
        for (headers) |h| {
            if (!std.mem.eql(u8, h.name, "vary")) continue;
            var it = std.mem.splitScalar(u8, h.value, ',');
            while (it.next()) |part| {
                const name = std.mem.trim(u8, part, &std.ascii.whitespace);
                for (request_headers) |rh| {
                    if (std.ascii.eqlIgnoreCase(rh.name, name)) {
                        sha.update(rh.value);
                        break;
                    }
                }
                sha.update("\n");
            }
        }
        return sha.finalResult();
    }

    fn evictIndex(self: *MemoryCache, idx: usize) void {
        var e = self.entries.values()[idx];
        self.total_bytes -|= e.approx_bytes;
        self.entries.orderedRemoveAt(idx);
        e.deinit(self.allocator);
    }

    pub fn get(
        self: *MemoryCache,
        arena: std.mem.Allocator,
        body_allocator: std.mem.Allocator,
        req: Cache.CacheGetRequest,
    ) !Cache.CacheGetResult {
        const entry = self.entries.getPtr(req.url) orelse return .miss;
        if (entry.private and !self.private_cache) return .miss;

        const expired = entry.must_revalidate or blk: {
            const age = (req.timestamp -| entry.stored_at) +| entry.age_at_store;
            break :blk age >= entry.max_age;
        };
        const has_validators = entry.etag != null or entry.last_modified != null;
        if (expired and !has_validators) return .stale;

        if (!std.mem.eql(u8, &entry.vary_digest, &varyDigest(entry.headers, req.request_headers))) {
            return .miss;
        }

        const headers = try arena.alloc(Http.Header, entry.headers.len);
        for (entry.headers, headers) |h, *slot| {
            slot.* = .{
                .name = try arena.dupe(u8, h.name),
                .value = try arena.dupe(u8, h.value),
            };
        }
        const resp: Cache.CachedResponse = .{
            .status = entry.status,
            .headers = headers,
            .content_type = try arena.dupe(u8, entry.content_type),
            .etag = if (entry.etag) |v| try arena.dupe(u8, v) else null,
            .last_modified = if (entry.last_modified) |v| try arena.dupe(u8, v) else null,
            .script_cache = if (entry.script_cache) |sc| try arena.dupe(u8, sc) else null,
            .script_cache_muted = entry.script_cache_muted,
            .data = .{ .buffer = try body_allocator.dupe(u8, entry.body) },
        };
        return if (expired) .{ .revalidate = resp } else .{ .hit = resp };
    }

    pub fn put(self: *MemoryCache, req: Cache.CachePutRequest, body: []const u8) !void {
        assertLowercaseNames(req.headers);

        const approx_bytes = req.url.len + req.content_type.len + body.len +
            (if (req.etag) |v| v.len else 0) +
            (if (req.last_modified) |v| v.len else 0) +
            headersBytes(req.headers);
        if (self.max_bytes > 0 and approx_bytes > self.max_bytes) return;

        self.evict(req.url);
        while (self.entries.count() > 0 and ((self.entry_limit > 0 and self.entries.count() >= self.entry_limit) or
            (self.max_bytes > 0 and self.total_bytes + approx_bytes > self.max_bytes)))
        {
            self.evictIndex(0);
        }

        const url_copy = try self.allocator.dupe(u8, req.url);
        errdefer self.allocator.free(url_copy);
        const ct_copy = try self.allocator.dupe(u8, req.content_type);
        errdefer self.allocator.free(ct_copy);
        const etag_copy = if (req.etag) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (etag_copy) |v| self.allocator.free(v);
        const lm_copy = if (req.last_modified) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (lm_copy) |v| self.allocator.free(v);
        const headers_copy = try cloneHeaders(self.allocator, req.headers);
        errdefer freeHeaders(self.allocator, headers_copy);
        const body_copy = try self.allocator.dupe(u8, body);
        errdefer self.allocator.free(body_copy);

        try self.entries.put(self.allocator, url_copy, .{
            .url = url_copy,
            .content_type = ct_copy,
            .private = req.private,
            .status = req.status,
            .stored_at = req.stored_at,
            .age_at_store = req.age_at_store,
            .max_age = req.cache_control.max_age,
            .must_revalidate = req.cache_control.must_revalidate,
            .etag = etag_copy,
            .last_modified = lm_copy,
            .vary_digest = varyDigest(headers_copy, req.request_headers),
            .headers = headers_copy,
            .body = body_copy,
            .approx_bytes = approx_bytes,
        });
        self.total_bytes += approx_bytes;
    }

    fn evictOthersToFit(self: *MemoryCache, keep_url: []const u8, extra_bytes: usize) void {
        if (self.max_bytes == 0) return;
        var idx: usize = 0;
        while (self.total_bytes +| extra_bytes > self.max_bytes and idx < self.entries.count()) {
            if (std.mem.eql(u8, self.entries.keys()[idx], keep_url)) {
                idx += 1;
                continue;
            }
            self.evictIndex(idx);
        }
    }

    pub fn putScriptCache(self: *MemoryCache, url: []const u8, body: []const u8, bytes: []const u8, muted: bool) !void {
        if (self.max_bytes > 0 and bytes.len > self.max_bytes / 2) return;
        {
            const entry = self.entries.getPtr(url) orelse return;
            if (!std.mem.eql(u8, entry.body, body)) return;
            if (entry.script_cache) |old| {
                self.allocator.free(old);
                entry.script_cache = null;
                entry.approx_bytes -|= old.len;
                self.total_bytes -|= old.len;
            }
        }
        self.evictOthersToFit(url, bytes.len);
        if (self.max_bytes > 0 and self.total_bytes +| bytes.len > self.max_bytes) return;
        const entry = self.entries.getPtr(url) orelse return;
        const sc_copy = try self.allocator.dupe(u8, bytes);
        entry.script_cache = sc_copy;
        entry.script_cache_muted = muted;
        entry.approx_bytes += sc_copy.len;
        self.total_bytes += sc_copy.len;
    }

    pub fn evict(self: *MemoryCache, url: []const u8) void {
        if (self.entries.getIndex(url)) |idx| {
            self.evictIndex(idx);
        }
    }

    fn isContentLength(name: []const u8) bool {
        return std.mem.eql(u8, name, "content-length");
    }

    fn assertLowercaseNames(headers: []const Http.Header) void {
        if (comptime lp.IS_DEBUG) {
            for (headers) |h| {
                for (h.name) |b| {
                    std.debug.assert(!std.ascii.isUpper(b));
                }
            }
        }
    }

    pub fn renew(self: *MemoryCache, arena: std.mem.Allocator, req: Cache.RenewResponse) !void {
        assertLowercaseNames(req.headers);

        const entry = self.entries.getPtr(req.url) orelse return error.CacheEntryNotFound;
        if (entry.private and !self.private_cache) return error.CacheEntryNotFound;

        // RFC 9111 §4.3.4: 304 headers replace stored ones with the same name,
        // except content-length, which describes the 304 itself.
        var merged: std.ArrayList(Http.Header) = .empty;
        defer merged.deinit(arena);
        for (entry.headers) |stored| {
            const replaced = for (req.headers) |h| {
                if (std.mem.eql(u8, h.name, stored.name) and !isContentLength(h.name)) {
                    break true;
                }
            } else false;
            if (!replaced) {
                try merged.append(arena, stored);
            }
        }
        for (req.headers) |h| {
            if (!isContentLength(h.name)) {
                try merged.append(arena, h);
            }
        }

        const d = req.directive();
        const new_approx_bytes = entry.url.len +
            (if (d.content_type) |v| v.len else entry.content_type.len) +
            entry.body.len +
            (if (d.etag) |v| v.len else if (entry.etag) |v| v.len else 0) +
            (if (d.last_modified) |v| v.len else if (entry.last_modified) |v| v.len else 0) +
            (if (entry.script_cache) |sc| sc.len else 0) +
            headersBytes(merged.items);

        if (self.max_bytes > 0 and new_approx_bytes > self.max_bytes) {
            self.evict(req.url);
            return;
        }

        const new_headers = try cloneHeaders(self.allocator, merged.items);
        errdefer freeHeaders(self.allocator, new_headers);
        const new_ct = if (d.content_type) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (new_ct) |v| self.allocator.free(v);
        const new_etag = if (d.etag) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (new_etag) |v| self.allocator.free(v);
        const new_lm = if (d.last_modified) |v| try self.allocator.dupe(u8, v) else null;
        errdefer if (new_lm) |v| self.allocator.free(v);

        self.total_bytes -|= entry.approx_bytes;
        freeHeaders(self.allocator, entry.headers);
        entry.headers = new_headers;
        if (new_ct) |v| {
            self.allocator.free(entry.content_type);
            entry.content_type = v;
        }
        if (new_etag) |v| {
            if (entry.etag) |old| self.allocator.free(old);
            entry.etag = v;
        }
        if (new_lm) |v| {
            if (entry.last_modified) |old| self.allocator.free(old);
            entry.last_modified = v;
        }
        entry.stored_at = d.timestamp;
        entry.age_at_store = d.age_at_store;
        if (d.max_age) |m| entry.max_age = m;
        if (d.must_revalidate) |mr| entry.must_revalidate = mr;
        entry.vary_digest = varyDigest(entry.headers, req.request_headers);
        entry.approx_bytes = new_approx_bytes;
        self.total_bytes += new_approx_bytes;

        self.evictOthersToFit(req.url, 0);
    }

    pub fn clear(self: *MemoryCache) !void {
        for (self.entries.values()) |*e| e.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.total_bytes = 0;
    }

    pub fn maintenance(self: *MemoryCache, now: u64) void {
        var idx = self.entries.count();
        while (idx > 0) {
            idx -= 1;
            const e = &self.entries.values()[idx];
            if (e.etag != null or e.last_modified != null) continue;
            const age = (now -| e.stored_at) +| e.age_at_store;
            if (age >= e.max_age) self.evictIndex(idx);
        }
    }
};

const testing = @import("../testing.zig");
const test_now: u64 = 1789974000;

test "Cache: MemoryCache enforces byte cap, Vary, and script_cache with zero leaks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var cache = MemoryCache.initCache(testing.allocator, 8, 512, true);
    defer cache.deinit();

    const stored = try cache.put(arena.allocator(), .{
        .timestamp = test_now,
        .url = "https://example.com/a.js",
        .status = 200,
        .content_type = "application/javascript",
        .headers = &.{
            .{ .name = "cache-control", .value = "private, max-age=300" },
            .{ .name = "vary", .value = "Accept-Encoding" },
            .{ .name = "set-cookie", .value = "sid=secret" },
        },
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    }, "console.log(1);");
    try testing.expectEqual(true, stored);

    // Vary mismatch returns miss.
    const miss = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/a.js",
        .timestamp = test_now + 5,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "br" }},
    });
    try testing.expect(miss == .miss);

    // Script cache attaches only on matching body and is returned on hit.
    try cache.putScriptCache("https://example.com/a.js", "wrong body", "bad", false);
    try cache.putScriptCache("https://example.com/a.js", "console.log(1);", "bytecode-v1", true);
    const hit = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/a.js",
        .timestamp = test_now + 5,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    });
    try testing.expectEqual("console.log(1);", hit.hit.data.buffer);
    try testing.expectEqual("bytecode-v1", hit.hit.script_cache.?);
    try testing.expectEqual(true, hit.hit.script_cache_muted);

    // Byte cap evicts oldest entry cleanly without exceeding max_bytes.
    const big: [360]u8 = @splat('x');
    _ = try cache.put(arena.allocator(), .{
        .timestamp = test_now + 10,
        .url = "https://example.com/b.js",
        .status = 200,
        .content_type = "application/javascript",
        .headers = &.{.{ .name = "cache-control", .value = "max-age=60" }},
        .request_headers = &.{},
    }, &big);
    try testing.expect(cache.kind.memory.total_bytes <= 512);
    const evicted = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/a.js",
        .timestamp = test_now + 10,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    });
    try testing.expect(evicted == .miss);

    // Maintenance purges expired validator-free entries.
    cache.maintenance(test_now + 100);
    try testing.expectEqual(@as(usize, 0), cache.kind.memory.entries.count());
    try testing.expectEqual(@as(usize, 0), cache.kind.memory.total_bytes);
}

test "Cache: MemoryCache renew merges 304 headers, ignores 304 content-length, and keeps Vary" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var cache = MemoryCache.initCache(testing.allocator, 8, 4096, true);
    defer cache.deinit();

    const body = "{\"hello\":\"ok\"}";
    const stored = try cache.put(arena.allocator(), .{
        .timestamp = test_now,
        .url = "https://example.com/api",
        .status = 200,
        .content_type = "application/json",
        .headers = &.{
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "content-length", .value = "14" },
            .{ .name = "x-custom", .value = "keep-me" },
            .{ .name = "vary", .value = "X-Role" },
            .{ .name = "etag", .value = "\"v1\"" },
            .{ .name = "link", .value = "</old>" },
        },
        .request_headers = &.{.{ .name = "X-Role", .value = "user" }},
    }, body);
    try testing.expectEqual(true, stored);

    const stale = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/api",
        .timestamp = test_now + 5,
        .request_headers = &.{.{ .name = "X-Role", .value = "user" }},
    });
    try testing.expect(stale == .revalidate);

    try cache.renew(arena.allocator(), .{
        .url = "https://example.com/api",
        .timestamp = test_now + 10,
        .headers = &.{
            .{ .name = "etag", .value = "\"v2\"" },
            .{ .name = "cache-control", .value = "max-age=3600" },
            .{ .name = "content-length", .value = "0" },
            .{ .name = "set-cookie", .value = "s=1" },
            .{ .name = "link", .value = "</a>" },
            .{ .name = "link", .value = "</b>" },
        },
        .request_headers = &.{.{ .name = "X-Role", .value = "user" }},
    });

    const hit = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/api",
        .timestamp = test_now + 20,
        .request_headers = &.{.{ .name = "X-Role", .value = "user" }},
    });
    try testing.expect(hit == .hit);
    try testing.expectEqual("application/json", hit.hit.content_type);
    try testing.expectEqual("\"v2\"", hit.hit.etag.?);
    try testing.expectEqual(body, hit.hit.data.buffer);

    const expected = [_]Http.Header{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "content-length", .value = "14" },
        .{ .name = "x-custom", .value = "keep-me" },
        .{ .name = "vary", .value = "X-Role" },
        .{ .name = "etag", .value = "\"v2\"" },
        .{ .name = "cache-control", .value = "max-age=3600" },
        .{ .name = "link", .value = "</a>" },
        .{ .name = "link", .value = "</b>" },
    };
    try testing.expectEqual(expected.len, hit.hit.headers.len);
    for (expected, hit.hit.headers) |e, h| {
        try testing.expectEqual(e.name, h.name);
        try testing.expectEqual(e.value, h.value);
    }

    const vary_miss = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/api",
        .timestamp = test_now + 20,
        .request_headers = &.{.{ .name = "X-Role", .value = "admin" }},
    });
    try testing.expect(vary_miss == .miss);

    // A 304 without stored content-length must not inject content-length: 0,
    // and a 304 replacing Vary recomputes the digest for the revalidating request.
    const stored_vary = try cache.put(arena.allocator(), .{
        .timestamp = test_now,
        .url = "https://example.com/vary",
        .status = 200,
        .content_type = "text/plain",
        .headers = &.{
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "etag", .value = "\"u1\"" },
            .{ .name = "vary", .value = "accept-encoding" },
            .{ .name = "vary", .value = "origin" },
        },
        .request_headers = &.{
            .{ .name = "Accept-Encoding", .value = "gzip" },
            .{ .name = "Origin", .value = "https://a.com" },
        },
    }, "ok");
    try testing.expectEqual(true, stored_vary);

    try cache.renew(arena.allocator(), .{
        .url = "https://example.com/vary",
        .timestamp = test_now + 10,
        .headers = &.{
            .{ .name = "cache-control", .value = "max-age=600" },
            .{ .name = "content-length", .value = "0" },
            .{ .name = "vary", .value = "accept-encoding" },
        },
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "br" }},
    });

    const vary_hit = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/vary",
        .timestamp = test_now + 20,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "br" }},
    });
    try testing.expect(vary_hit == .hit);
    const expected_vary = [_]Http.Header{
        .{ .name = "etag", .value = "\"u1\"" },
        .{ .name = "cache-control", .value = "max-age=600" },
        .{ .name = "vary", .value = "accept-encoding" },
    };
    try testing.expectEqual(expected_vary.len, vary_hit.hit.headers.len);
    for (expected_vary, vary_hit.hit.headers) |e, h| {
        try testing.expectEqual(e.name, h.name);
        try testing.expectEqual(e.value, h.value);
    }

    const old_vary_miss = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/vary",
        .timestamp = test_now + 20,
        .request_headers = &.{.{ .name = "Accept-Encoding", .value = "gzip" }},
    });
    try testing.expect(old_vary_miss == .miss);
}

test "Cache: MemoryCache renew enforces private-entry rule, byte cap, and zero leaks on OOM" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var cache = MemoryCache.initCache(testing.allocator, 8, 512, true);
    defer cache.deinit();

    try testing.expectError(error.CacheEntryNotFound, cache.renew(arena.allocator(), .{
        .url = "https://example.com/missing",
        .timestamp = test_now + 1,
        .headers = &.{},
        .request_headers = &.{},
    }));

    const stored_priv = try cache.put(arena.allocator(), .{
        .timestamp = test_now,
        .url = "https://example.com/priv",
        .status = 200,
        .content_type = "text/plain",
        .headers = &.{
            .{ .name = "cache-control", .value = "private, no-cache" },
            .{ .name = "etag", .value = "\"p1\"" },
        },
        .request_headers = &.{},
    }, "secret");
    try testing.expectEqual(true, stored_priv);

    cache.private_cache = false;
    cache.kind.memory.private_cache = false;
    try testing.expectError(error.CacheEntryNotFound, cache.renew(arena.allocator(), .{
        .url = "https://example.com/priv",
        .timestamp = test_now + 10,
        .headers = &.{
            .{ .name = "cache-control", .value = "max-age=600" },
            .{ .name = "etag", .value = "\"p2\"" },
        },
        .request_headers = &.{},
    }));

    cache.private_cache = true;
    cache.kind.memory.private_cache = true;
    const untouched = try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/priv",
        .timestamp = test_now + 10,
        .request_headers = &.{},
    });
    try testing.expect(untouched == .revalidate);
    try testing.expectEqual("\"p1\"", untouched.revalidate.etag.?);

    const pad: [120]u8 = @splat('a');
    _ = try cache.put(arena.allocator(), .{
        .timestamp = test_now,
        .url = "https://example.com/grow",
        .status = 200,
        .content_type = "text/plain",
        .headers = &.{
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "etag", .value = "\"g1\"" },
        },
        .request_headers = &.{},
    }, &pad);
    try testing.expectEqual(@as(usize, 2), cache.kind.memory.entries.count());

    const extra: [140]u8 = @splat('b');
    try cache.renew(arena.allocator(), .{
        .url = "https://example.com/grow",
        .timestamp = test_now + 10,
        .headers = &.{
            .{ .name = "cache-control", .value = "max-age=600" },
            .{ .name = "x-extra", .value = &extra },
        },
        .request_headers = &.{},
    });
    try testing.expect(cache.kind.memory.total_bytes <= 512);
    try testing.expectEqual(@as(usize, 1), cache.kind.memory.entries.count());
    try testing.expectEqual(cache.kind.memory.entries.values()[0].approx_bytes, cache.kind.memory.total_bytes);
    try testing.expect((try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/priv",
        .timestamp = test_now + 10,
        .request_headers = &.{},
    })) == .miss);
    try testing.expect((try cache.get(arena.allocator(), arena.allocator(), .{
        .url = "https://example.com/grow",
        .timestamp = test_now + 10,
        .request_headers = &.{},
    })) == .hit);

    const huge: [520]u8 = @splat('c');
    try cache.renew(arena.allocator(), .{
        .url = "https://example.com/grow",
        .timestamp = test_now + 20,
        .headers = &.{.{ .name = "x-huge", .value = &huge }},
        .request_headers = &.{},
    });
    try testing.expectEqual(@as(usize, 0), cache.kind.memory.entries.count());
    try testing.expectEqual(@as(usize, 0), cache.kind.memory.total_bytes);

    var succeeded = false;
    for (0..40) |fail_at| {
        var oom_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer oom_arena.deinit();
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        var oom_cache = MemoryCache.initCache(failing.allocator(), 8, 4096, true);
        defer oom_cache.deinit();

        const put_ok = oom_cache.put(oom_arena.allocator(), .{
            .timestamp = test_now,
            .url = "https://example.com/oom",
            .status = 200,
            .content_type = "application/json",
            .headers = &.{
                .{ .name = "cache-control", .value = "no-cache" },
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "etag", .value = "\"v1\"" },
                .{ .name = "last-modified", .value = "Mon, 21 Sep 2026 06:00:00 GMT" },
            },
            .request_headers = &.{},
        }, "body") catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        try testing.expectEqual(true, put_ok);

        oom_cache.renew(oom_arena.allocator(), .{
            .url = "https://example.com/oom",
            .timestamp = test_now + 10,
            .headers = &.{
                .{ .name = "cache-control", .value = "max-age=600" },
                .{ .name = "content-type", .value = "text/plain" },
                .{ .name = "etag", .value = "\"v2\"" },
                .{ .name = "last-modified", .value = "Mon, 21 Sep 2026 07:00:00 GMT" },
            },
            .request_headers = &.{},
        }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            const intact = try oom_cache.get(oom_arena.allocator(), oom_arena.allocator(), .{
                .url = "https://example.com/oom",
                .timestamp = test_now + 10,
                .request_headers = &.{},
            });
            try testing.expect(intact == .revalidate);
            try testing.expectEqual("\"v1\"", intact.revalidate.etag.?);
            continue;
        };
        succeeded = true;
        break;
    }
    try testing.expect(succeeded);
}

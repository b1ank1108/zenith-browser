const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Error = error{InvalidResponseRules};

pub const MAX_PATCH_BODY: usize = 2 * 1024 * 1024;

const default_resource_types = [_][]const u8{ "xhr", "fetch" };

pub const Stub = struct {
    status: u16,
    content_type: []const u8,
    body: []const u8,
};

pub const PatchJson = struct {
    status: ?u16,
    set_if_present: std.json.ObjectMap,
    merge: std.json.ObjectMap,

    /// Returns the re-serialized body, or null to pass the response through
    /// untouched when `body` exceeds `MAX_PATCH_BODY` or is not a JSON object.
    pub fn apply(self: *const PatchJson, allocator: Allocator, body: []const u8) !?[]u8 {
        if (body.len > MAX_PATCH_BODY) return null;
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = &parsed.value.object;

        var set_it = self.set_if_present.iterator();
        while (set_it.next()) |entry| {
            if (obj.getPtr(entry.key_ptr.*)) |slot| slot.* = entry.value_ptr.*;
        }
        var merge_it = self.merge.iterator();
        while (merge_it.next()) |entry| {
            try obj.put(parsed.arena.allocator(), entry.key_ptr.*, entry.value_ptr.*);
        }
        return try std.json.Stringify.valueAlloc(allocator, parsed.value, .{});
    }
};

pub const Action = union(enum) {
    stub: Stub,
    patch_json: PatchJson,
};

pub const PatternMatcher = union(enum) {
    any,
    patterns: []const []const u8,

    fn matches(self: PatternMatcher, text: []const u8, ignore_case: bool) bool {
        return switch (self) {
            .any => true,
            .patterns => |list| anyStarPatternMatch(list, text, ignore_case),
        };
    }
};

pub const Rule = struct {
    url_pattern: []const u8,
    methods: PatternMatcher,
    resource_types: PatternMatcher,
    action: Action,

    fn matches(self: *const Rule, url: []const u8, method_name: []const u8, resource_type_name: []const u8) bool {
        return matchFullStarPattern(self.url_pattern, url, false) and
            self.methods.matches(method_name, true) and
            self.resource_types.matches(resource_type_name, false);
    }
};

pub const ResponseRules = struct {
    arena: *std.heap.ArenaAllocator,
    rules: []const Rule,

    pub fn init(allocator: Allocator, rules_json: []const u8) !ResponseRules {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const root = std.json.parseFromSliceLeaky(std.json.Value, a, rules_json, .{
            .allocate = .alloc_always,
            .parse_numbers = false,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponseRules,
        };
        if (root != .array) return error.InvalidResponseRules;

        const rules = try a.alloc(Rule, root.array.items.len);
        for (root.array.items, rules) |item, *rule| {
            rule.* = try parseRule(a, item);
        }
        return .{ .arena = arena, .rules = rules };
    }

    pub fn deinit(self: *ResponseRules) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self.arena);
    }

    pub fn match(self: *const ResponseRules, url: []const u8, method_name: []const u8, resource_type_name: []const u8) ?*const Rule {
        for (self.rules) |*rule| {
            if (rule.matches(url, method_name, resource_type_name)) return rule;
        }
        return null;
    }
};

fn parseRule(a: Allocator, value: std.json.Value) !Rule {
    if (value != .object) return error.InvalidResponseRules;
    const obj = value.object;

    const url_pattern = try requiredString(obj.get("url_pattern"));
    const action_tag = std.meta.stringToEnum(std.meta.Tag(Action), try requiredString(obj.get("action"))) orelse
        return error.InvalidResponseRules;

    const methods_list = try optionalStringList(a, obj.get("methods"));
    const rtypes_list = try optionalStringList(a, obj.get("resource_types"));

    return .{
        .url_pattern = url_pattern,
        .methods = if (methods_list) |list|
            (if (list.len == 0) .any else .{ .patterns = list })
        else
            .any,
        .resource_types = if (rtypes_list) |list|
            (if (list.len == 0) .any else .{ .patterns = list })
        else
            .{ .patterns = &default_resource_types },
        .action = switch (action_tag) {
            .stub => .{ .stub = .{
                .status = (try optionalStatus(obj.get("status"))) orelse 200,
                .content_type = (try optionalString(obj.get("content_type"))) orelse "application/json",
                .body = try stubBody(a, obj.get("body")),
            } },
            .patch_json => .{ .patch_json = .{
                .status = try optionalStatus(obj.get("status")),
                .set_if_present = (try optionalObject(obj.get("set_if_present"))) orelse .empty,
                .merge = (try optionalObject(obj.get("merge"))) orelse .empty,
            } },
        },
    };
}

fn requiredString(value: ?std.json.Value) Error![]const u8 {
    return (try optionalString(value)) orelse error.InvalidResponseRules;
}

fn optionalString(value: ?std.json.Value) Error!?[]const u8 {
    const v = value orelse return null;
    return switch (v) {
        .string => |s| s,
        else => error.InvalidResponseRules,
    };
}

fn optionalStringList(a: Allocator, value: ?std.json.Value) !?[]const []const u8 {
    const v = value orelse return null;
    if (v != .array) return error.InvalidResponseRules;
    const out = try a.alloc([]const u8, v.array.items.len);
    for (v.array.items, out) |item, *slot| {
        slot.* = switch (item) {
            .string => |s| s,
            else => return error.InvalidResponseRules,
        };
    }
    return out;
}

fn optionalStatus(value: ?std.json.Value) Error!?u16 {
    const v = value orelse return null;
    if (v != .number_string) return error.InvalidResponseRules;
    const status = std.fmt.parseInt(u16, v.number_string, 10) catch return error.InvalidResponseRules;
    if (status < 100 or status > 599) return error.InvalidResponseRules;
    return status;
}

fn optionalObject(value: ?std.json.Value) Error!?std.json.ObjectMap {
    const v = value orelse return null;
    return switch (v) {
        .object => |o| o,
        else => error.InvalidResponseRules,
    };
}

fn stubBody(a: Allocator, value: ?std.json.Value) ![]const u8 {
    const v = value orelse return "";
    return switch (v) {
        .string => |s| s,
        else => try std.json.Stringify.valueAlloc(a, v, .{}),
    };
}

fn anyStarPatternMatch(patterns: []const []const u8, text: []const u8, ignore_case: bool) bool {
    for (patterns) |pattern| {
        if (matchFullStarPattern(pattern, text, ignore_case)) return true;
    }
    return false;
}

fn matchFullStarPattern(pattern: []const u8, text: []const u8, ignore_case: bool) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star: ?usize = null;
    var star_text: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_text = t;
            p += 1;
        } else if (p < pattern.len and bytesEqual(pattern[p], text[t], ignore_case)) {
            p += 1;
            t += 1;
        } else if (star) |s| {
            p = s + 1;
            star_text += 1;
            t = star_text;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn bytesEqual(a: u8, b: u8, ignore_case: bool) bool {
    return if (ignore_case) std.ascii.toLower(a) == std.ascii.toLower(b) else a == b;
}

test "response_rules: url_pattern '*' matches any run of chars and must cover the whole URL case-sensitively" {
    var rules = try ResponseRules.init(std.testing.allocator,
        \\[{"url_pattern":"https://app.test/api/*/list*","action":"stub"}]
    );
    defer rules.deinit();

    try std.testing.expect(rules.match("https://app.test/api/device/list", "GET", "xhr") != null);
    try std.testing.expect(rules.match("https://app.test/api/a/b/list?page=1", "GET", "xhr") != null);
    try std.testing.expect(rules.match("https://app.test/api//list", "GET", "xhr") != null);
    try std.testing.expect(rules.match("https://app.test/API/device/list", "GET", "xhr") == null);
    try std.testing.expect(rules.match("http://other.test/https://app.test/api/x/list", "GET", "xhr") == null);
    try std.testing.expect(rules.match("https://app.test/api/device/lis", "GET", "xhr") == null);
}

test "response_rules: methods match case-insensitively and absent methods match any" {
    var rules = try ResponseRules.init(std.testing.allocator,
        \\[{"url_pattern":"*/login","methods":["post"],"action":"stub"},
        \\ {"url_pattern":"*/any","action":"stub"}]
    );
    defer rules.deinit();

    try std.testing.expect(rules.match("https://app.test/login", "POST", "fetch") != null);
    try std.testing.expect(rules.match("https://app.test/login", "GET", "fetch") == null);
    try std.testing.expect(rules.match("https://app.test/any", "DELETE", "xhr") != null);
}

test "response_rules: resource_types default to xhr and fetch, explicit list overrides" {
    var rules = try ResponseRules.init(std.testing.allocator,
        \\[{"url_pattern":"*/default","action":"stub"},
        \\ {"url_pattern":"*/doc","resource_types":["document","script"],"action":"stub"}]
    );
    defer rules.deinit();

    try std.testing.expect(rules.match("https://app.test/default", "GET", "xhr") != null);
    try std.testing.expect(rules.match("https://app.test/default", "GET", "fetch") != null);
    try std.testing.expect(rules.match("https://app.test/default", "GET", "document") == null);
    try std.testing.expect(rules.match("https://app.test/doc", "GET", "document") != null);
    try std.testing.expect(rules.match("https://app.test/doc", "GET", "xhr") == null);
}

test "response_rules: first matching rule in order wins" {
    var rules = try ResponseRules.init(std.testing.allocator,
        \\[{"url_pattern":"*/api/user","action":"patch_json"},
        \\ {"url_pattern":"*/api/*","action":"stub"}]
    );
    defer rules.deinit();

    try std.testing.expect(rules.match("https://app.test/api/user", "GET", "xhr").?.action == .patch_json);
    try std.testing.expect(rules.match("https://app.test/api/menu", "GET", "xhr").?.action == .stub);
}

test "response_rules: stub defaults to 200 application/json and serializes non-string bodies" {
    var rules = try ResponseRules.init(std.testing.allocator,
        \\[{"url_pattern":"*/a","action":"stub","body":{"code":0,"data":[1,"x"]}},
        \\ {"url_pattern":"*/b","action":"stub","status":201,"content_type":"text/plain","body":"ok"},
        \\ {"url_pattern":"*/c","action":"stub"}]
    );
    defer rules.deinit();

    const a = rules.match("https://app.test/a", "GET", "xhr").?.action.stub;
    try std.testing.expectEqual(@as(u16, 200), a.status);
    try std.testing.expectEqualStrings("application/json", a.content_type);
    try std.testing.expectEqualStrings("{\"code\":0,\"data\":[1,\"x\"]}", a.body);

    const b = rules.match("https://app.test/b", "GET", "xhr").?.action.stub;
    try std.testing.expectEqual(@as(u16, 201), b.status);
    try std.testing.expectEqualStrings("text/plain", b.content_type);
    try std.testing.expectEqualStrings("ok", b.body);

    try std.testing.expectEqualStrings("", rules.match("https://app.test/c", "GET", "xhr").?.action.stub.body);
}

test "response_rules: rules outlive the caller's JSON buffer" {
    const json = try std.testing.allocator.dupe(u8,
        \\[{"url_pattern":"*/a","action":"stub","body":"fake"}]
    );
    var rules = try ResponseRules.init(std.testing.allocator, json);
    defer rules.deinit();
    @memset(json, 'x');
    std.testing.allocator.free(json);

    try std.testing.expectEqualStrings("fake", rules.match("https://app.test/a", "GET", "xhr").?.action.stub.body);
}

test "response_rules: malformed rules are rejected as InvalidResponseRules" {
    const cases = [_][]const u8{
        "not json",
        "{\"url_pattern\":\"*\",\"action\":\"stub\"}",
        "[{\"url_pattern\":\"*\",\"action\":\"redirect\"}]",
        "[{\"action\":\"stub\"}]",
        "[{\"url_pattern\":\"*\"}]",
        "[{\"url_pattern\":\"*\",\"action\":\"stub\",\"methods\":\"GET\"}]",
        "[{\"url_pattern\":\"*\",\"action\":\"stub\",\"status\":42}]",
        "[{\"url_pattern\":\"*\",\"action\":\"patch_json\",\"merge\":[1]}]",
    };
    for (cases) |json| {
        try std.testing.expectError(error.InvalidResponseRules, ResponseRules.init(std.testing.allocator, json));
    }
}

fn expectPatched(rules_json: []const u8, body: []const u8, expected: ?[]const u8) !void {
    var rules = try ResponseRules.init(std.testing.allocator, rules_json);
    defer rules.deinit();
    const patch = &rules.rules[0].action.patch_json;

    const out = try patch.apply(std.testing.allocator, body);
    defer if (out) |o| std.testing.allocator.free(o);
    if (expected) |e| {
        try std.testing.expectEqualStrings(e, out orelse return error.TestExpectedPatch);
    } else {
        try std.testing.expect(out == null);
    }
}

test "response_rules: patch_json set_if_present rewrites only existing top-level keys, merge always sets" {
    try expectPatched(
        \\[{"url_pattern":"*","action":"patch_json",
        \\  "set_if_present":{"code":0,"msg":"ok","absent":true},
        \\  "merge":{"data":{"menus":[]}}}]
    ,
        \\{"code":401,"msg":"未登录","inner":{"code":401}}
    ,
        \\{"code":0,"msg":"ok","inner":{"code":401},"data":{"menus":[]}}
    );
}

test "response_rules: patch_json keeps untouched numbers verbatim" {
    try expectPatched(
        \\[{"url_pattern":"*","action":"patch_json","merge":{"ok":true}}]
    ,
        \\{"id":12345678901234567890123,"ratio":0.10}
    ,
        \\{"id":12345678901234567890123,"ratio":0.10,"ok":true}
    );
}

test "response_rules: patch_json passes through non-object and invalid JSON bodies" {
    const rule =
        \\[{"url_pattern":"*","action":"patch_json","merge":{"code":0}}]
    ;
    try expectPatched(rule, "[{\"code\":401}]", null);
    try expectPatched(rule, "\"401\"", null);
    try expectPatched(rule, "<html>401</html>", null);
    try expectPatched(rule, "", null);
}

test "response_rules: patch_json passes through bodies over 2 MiB" {
    const filler_len = 2 * 1024 * 1024;
    const body = try std.testing.allocator.alloc(u8, filler_len + "{\"pad\":\"\"}".len);
    defer std.testing.allocator.free(body);
    @memcpy(body[0..8], "{\"pad\":\"");
    @memset(body[8 .. body.len - 2], 'a');
    @memcpy(body[body.len - 2 ..], "\"}");

    try expectPatched(
        \\[{"url_pattern":"*","action":"patch_json","merge":{"code":0}}]
    , body, null);
}

test "response_rules: OOM resilience leaks zero memory" {
    const json =
        \\[{"url_pattern":"*/p","methods":["GET"],"action":"patch_json","set_if_present":{"code":0},"merge":{"data":{"menus":[1,2]}}},
        \\ {"url_pattern":"*/s","resource_types":["*"],"action":"stub","body":{"code":0}}]
    ;
    for (0..64) |fail_at| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        const alloc = failing.allocator();

        var rules = ResponseRules.init(alloc, json) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer rules.deinit();

        const out = rules.rules[0].action.patch_json.apply(alloc, "{\"code\":401,\"msg\":\"x\"}") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        if (out) |o| alloc.free(o);
    }
}

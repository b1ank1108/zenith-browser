const std = @import("std");
const sink_observer = @import("sink_observer.zig");

const Allocator = std.mem.Allocator;

pub const SinkHit = sink_observer.SinkHit;
pub const SinkKind = sink_observer.SinkKind;

pub const ProbeVector = enum {
    query,
    raw_search,
    fragment,
    fragment_kv,
    postmessage,
    window_name,
    pathname,
    referer,

    pub fn parse(raw: []const u8) ?ProbeVector {
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        const enum_info = @typeInfo(ProbeVector).@"enum";
        inline for (enum_info.field_names, enum_info.field_values) |fname, fval| {
            if (std.ascii.eqlIgnoreCase(trimmed, fname)) {
                return @fromBackingInt(@intCast(fval));
            }
        }
        return null;
    }

    pub fn name(self: ProbeVector) []const u8 {
        return @tagName(self);
    }
};

pub const PayloadCase = struct {
    sink: []const u8 = "",
    payload: []const u8 = "",
    token: []const u8 = "",
};

pub const CspViolation = struct {
    directive: []const u8 = "",
    blocked_uri: []const u8 = "",
    sample: []const u8 = "",
    policy: []const u8 = "",

    pub fn writeJson(self: *const CspViolation, jws: *std.json.Stringify) !void {
        try jws.beginObject();
        try jws.objectField("directive");
        try sink_observer.writeSafeJsonString(jws, self.directive);
        try jws.objectField("blocked_uri");
        try sink_observer.writeSafeJsonString(jws, self.blocked_uri);
        try jws.objectField("sample");
        try sink_observer.writeSafeJsonString(jws, self.sample);
        try jws.objectField("policy");
        try sink_observer.writeSafeJsonString(jws, self.policy);
        try jws.endObject();
    }
};

pub const ProbeParams = struct {
    context_id: []const u8 = "",
    url: []const u8 = "",
    vector: []const u8 = "query",
    param: []const u8 = "",
    canary: []const u8 = "",
    payloads: []const PayloadCase = &.{},
    per_case_timeout_ms: u32 = 3500,
    postmessage_mode: bool = false,
    postmessage_templates: []const []const u8 = &.{},
};

pub const ProbeResult = struct {
    sink_hits: []const SinkHit = &.{},
    probe_confirmed: bool = false,
    matched_token: []const u8 = "",
    matched_payload: []const u8 = "",
    matched_sink: []const u8 = "",
    snippet: []const u8 = "",
    stack: []const u8 = "",
    csp_violations: []const CspViolation = &.{},
    csp_raw: []const u8 = "",

    pub fn writeJson(self: *const ProbeResult, jws: *std.json.Stringify) !void {
        try jws.beginObject();

        try jws.objectField("sink_hits");
        try jws.beginArray();
        for (self.sink_hits) |*hit| {
            try hit.writeJson(jws);
        }
        try jws.endArray();

        try jws.objectField("probe_confirmed");
        try jws.write(self.probe_confirmed);

        try jws.objectField("matched_token");
        try sink_observer.writeSafeJsonString(jws, self.matched_token);

        try jws.objectField("matched_payload");
        try sink_observer.writeSafeJsonString(jws, self.matched_payload);

        try jws.objectField("matched_sink");
        try sink_observer.writeSafeJsonString(jws, self.matched_sink);

        try jws.objectField("snippet");
        try sink_observer.writeSafeJsonString(jws, self.snippet);

        try jws.objectField("stack");
        try sink_observer.writeSafeJsonString(jws, self.stack);

        try jws.objectField("csp_violations");
        try jws.beginArray();
        for (self.csp_violations) |*v| {
            try v.writeJson(jws);
        }
        try jws.endArray();

        try jws.objectField("csp_raw");
        try sink_observer.writeSafeJsonString(jws, self.csp_raw);

        try jws.endObject();
    }
};

pub const SinkCategory = enum {
    html,
    url_nav,
    script_src,
    js_code,
    unknown,
};

/// Build a probe URL for the requested `ProbeVector`:
/// - `query`: replaces or appends `param=percentEncode(value)` in query string, preserving fragment.
/// - `raw_search`: replaces the query string with `?<whatwgQueryEncoded(value)>` (keyless search), preserving fragment.
/// - `fragment`: appends `#<value>` verbatim without percent-encoding (aligned with `domxss.go`).
/// - `fragment_kv`: replaces or appends `param=percentEncode(value)` inside `#...` (supports `#/route?k=v` and `#k=v`).
/// - `pathname`: strips query & fragment and appends `/<pathEncoded(value)>` onto the path.
/// - `postmessage` / `window_name` / `referer`: returns a copy of `base_url` unchanged.
pub fn buildInjectedURL(
    allocator: Allocator,
    base_url: []const u8,
    vector: ProbeVector,
    param: []const u8,
    value: []const u8,
) ![]u8 {
    const trimmed_base = std.mem.trim(u8, base_url, " \t\r\n");

    const hash_pos = std.mem.findScalar(u8, trimmed_base, '#');
    const before_hash = if (hash_pos) |idx| trimmed_base[0..idx] else trimmed_base;
    const orig_frag = if (hash_pos) |idx| trimmed_base[idx + 1 ..] else "";

    const query_pos = std.mem.findScalar(u8, before_hash, '?');
    const origin_path = if (query_pos) |idx| before_hash[0..idx] else before_hash;
    const orig_query = if (query_pos) |idx| before_hash[idx + 1 ..] else "";

    switch (vector) {
        .postmessage, .window_name, .referer => {
            return allocator.dupe(u8, trimmed_base);
        },
        .raw_search => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, origin_path);
            try out.append(allocator, '?');
            try appendRawQueryEncoded(allocator, &out, value);
            if (hash_pos != null) {
                try out.append(allocator, '#');
                try out.appendSlice(allocator, orig_frag);
            }
            return out.toOwnedSlice(allocator);
        },
        .fragment => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, before_hash);
            try out.append(allocator, '#');
            try out.appendSlice(allocator, value);
            return out.toOwnedSlice(allocator);
        },
        .query => {
            const clean_param = std.mem.trim(u8, param, " \t\r\n");
            if (clean_param.len == 0) return allocator.dupe(u8, trimmed_base);

            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, origin_path);
            try out.append(allocator, '?');
            try appendUpdatedQueryParams(allocator, &out, orig_query, clean_param, value);
            if (hash_pos != null) {
                try out.append(allocator, '#');
                try out.appendSlice(allocator, orig_frag);
            }
            return out.toOwnedSlice(allocator);
        },
        .fragment_kv => {
            var clean_param = std.mem.trim(u8, param, " \t\r\n");
            while (clean_param.len > 0 and clean_param[0] == '#') {
                clean_param = clean_param[1..];
            }
            if (clean_param.len == 0) return allocator.dupe(u8, trimmed_base);

            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, before_hash);
            try out.append(allocator, '#');

            if (std.mem.findScalar(u8, orig_frag, '?')) |fq_idx| {
                try out.appendSlice(allocator, orig_frag[0 .. fq_idx + 1]);
                try appendUpdatedQueryParams(allocator, &out, orig_frag[fq_idx + 1 ..], clean_param, value);
            } else if (std.mem.findScalar(u8, orig_frag, '=') != null) {
                try appendUpdatedQueryParams(allocator, &out, orig_frag, clean_param, value);
            } else if (orig_frag.len > 0) {
                try out.appendSlice(allocator, orig_frag);
                try out.append(allocator, '?');
                try appendUpdatedQueryParams(allocator, &out, "", clean_param, value);
            } else {
                try appendUpdatedQueryParams(allocator, &out, "", clean_param, value);
            }
            return out.toOwnedSlice(allocator);
        },
        .pathname => {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);

            const base_trimmed = std.mem.trimEnd(u8, origin_path, "/");
            const val_trimmed = std.mem.trimStart(u8, value, "/");
            try out.appendSlice(allocator, base_trimmed);
            try out.append(allocator, '/');
            try appendPathSegmentEncoded(allocator, &out, val_trimmed);
            return out.toOwnedSlice(allocator);
        },
    }
}

/// Returns true for genuine dangerous DOM/JS sinks and filters out benign noise
/// such as bare `message` receipt events or unknown sink labels.
pub fn isDangerousSink(sink: []const u8) bool {
    return classifySink(sink) != .unknown;
}

pub fn classifySink(sink: []const u8) SinkCategory {
    const s = std.mem.trim(u8, sink, " \t\r\n");
    if (s.len == 0) return .unknown;

    if (std.ascii.eqlIgnoreCase(s, "message")) return .unknown;

    if (std.ascii.eqlIgnoreCase(s, "innerHTML") or
        std.ascii.eqlIgnoreCase(s, "outerHTML") or
        std.ascii.eqlIgnoreCase(s, "insertAdjacentHTML") or
        std.ascii.eqlIgnoreCase(s, "setHTMLUnsafe") or
        std.ascii.eqlIgnoreCase(s, "document.write") or
        std.ascii.eqlIgnoreCase(s, "document.writeln") or
        std.ascii.eqlIgnoreCase(s, "createContextualFragment") or
        std.ascii.eqlIgnoreCase(s, "DOMParser.parseFromString") or
        std.ascii.eqlIgnoreCase(s, "Document.parseHTMLUnsafe") or
        std.ascii.eqlIgnoreCase(s, "iframe.srcdoc"))
    {
        return .html;
    }

    if (std.ascii.eqlIgnoreCase(s, "location") or
        std.ascii.eqlIgnoreCase(s, "location.href") or
        std.ascii.eqlIgnoreCase(s, "location.assign") or
        std.ascii.eqlIgnoreCase(s, "location.replace") or
        std.ascii.eqlIgnoreCase(s, "window.open") or
        std.ascii.eqlIgnoreCase(s, "iframe.src") or
        std.ascii.eqlIgnoreCase(s, "setAttribute.url") or
        std.ascii.eqlIgnoreCase(s, "url.attr"))
    {
        return .url_nav;
    }

    if (std.ascii.eqlIgnoreCase(s, "script.src") or
        std.ascii.eqlIgnoreCase(s, "dynamic_import"))
    {
        return .script_src;
    }

    if (std.ascii.eqlIgnoreCase(s, "eval") or
        std.ascii.eqlIgnoreCase(s, "Function") or
        std.ascii.eqlIgnoreCase(s, "setTimeout") or
        std.ascii.eqlIgnoreCase(s, "setTimeout.string") or
        std.ascii.eqlIgnoreCase(s, "setInterval") or
        std.ascii.eqlIgnoreCase(s, "setInterval.string") or
        std.ascii.eqlIgnoreCase(s, "script.text") or
        std.ascii.eqlIgnoreCase(s, "script.code") or
        std.ascii.eqlIgnoreCase(s, "setAttribute.event") or
        std.ascii.eqlIgnoreCase(s, "event.attr"))
    {
        return .js_code;
    }

    return .unknown;
}

/// Filter `hits` to only dangerous runtime sinks whose `snippet` matches `canary`
/// case-insensitively. Caller owns the returned slice (`allocator.free(res)`),
/// while strings inside each `SinkHit` borrow from `hits`.
pub fn filterCanarySinkHits(
    allocator: Allocator,
    hits: []const SinkHit,
    canary: []const u8,
) ![]SinkHit {
    const trimmed_canary = std.mem.trim(u8, canary, " \t\r\n");
    if (trimmed_canary.len == 0 or hits.len == 0) {
        return allocator.alloc(SinkHit, 0);
    }

    var matched: std.ArrayList(SinkHit) = .empty;
    errdefer matched.deinit(allocator);

    for (hits) |hit| {
        if (!isDangerousSink(hit.sink)) continue;
        if (!containsAsciiIgnoreCase(hit.snippet, trimmed_canary)) continue;
        try matched.append(allocator, hit);
    }

    return matched.toOwnedSlice(allocator);
}

/// Generate a compact, escape-safe JS snippet that dispatches cross-origin
/// `MessageEvent("message", { data, origin: "https://zenith-pm-probe.invalid", source: null })`
/// variants so legitimate SOP origin/source checks on the target page are respected
/// (avoiding same-origin false positives from `window.postMessage(p, "*")`).
/// Dispatches raw string, default structured object + JSON string, and for each
/// JSON template in `templates` recursively replaces `"__PM_VAL__"` inside string
/// leaves with `payload` and dispatches both object and `JSON.stringify` forms.
pub fn buildPostMessageDispatchJS(
    allocator: Allocator,
    payload: []const u8,
    templates: []const []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "(function(){var p=\"");
    try appendJsStringEscaped(allocator, &out, payload);
    try out.appendSlice(
        allocator,
        "\";var orig=\"https://zenith-pm-probe.invalid\";" ++
            "function emit(d){try{window.dispatchEvent(new MessageEvent(\"message\",{data:d,origin:orig,source:null}));}catch(_){}}" ++
            "var o={data:p,html:p,url:p,href:p,msg:p};" ++
            "emit(p);emit(o);try{emit(JSON.stringify(o));}catch(_){}",
    );

    var wrote_tpl = false;
    for (templates) |raw_tpl| {
        const trimmed = std.mem.trim(u8, raw_tpl, " \t\r\n");
        if (trimmed.len == 0) continue;
        if (!wrote_tpl) {
            try out.appendSlice(allocator, "var tpls=[");
            wrote_tpl = true;
        } else {
            try out.append(allocator, ',');
        }
        try out.append(allocator, '"');
        try appendJsStringEscaped(allocator, &out, trimmed);
        try out.append(allocator, '"');
    }
    if (wrote_tpl) {
        try out.appendSlice(
            allocator,
            "];function sub(v){if(typeof v===\"string\")return v.indexOf(\"__PM_VAL__\")!==-1?v.split(\"__PM_VAL__\").join(p):v;" ++
                "if(Array.isArray(v)){var a=new Array(v.length);for(var i=0;i<v.length;i++)a[i]=sub(v[i]);return a;}" ++
                "if(v&&typeof v===\"object\"){var r={};var ks=Object.keys(v);for(var k=0;k<ks.length;k++)r[ks[k]]=sub(v[ks[k]]);return r;}" ++
                "return v;}" ++
                "for(var ti=0;ti<tpls.length;ti++){try{var f=sub(JSON.parse(tpls[ti]));emit(f);try{emit(JSON.stringify(f));}catch(_){}}catch(_){emit(sub(tpls[ti]));}}",
        );
    }

    try out.appendSlice(allocator, "})();");
    return out.toOwnedSlice(allocator);
}

/// Build bounded JS that activates up to 6 elements carrying inline `on*`
/// event handler attributes or `javascript:` navigation URLs (`a`/`area` HTML
/// and SVG `href`/`xlink:href`, `form[action]`, `button`/`input[formaction]`)
/// containing `token`.
/// Execution still goes through Lightpanda's native CSP `script-src-attr`
/// and `javascript:` URL gates, ensuring zero false positives under strict CSP
/// and never triggering network form submissions.
pub fn buildTokenEventActivationJS(allocator: Allocator, token: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "(function(){var tok=\"");
    try appendJsStringEscaped(allocator, &out, token);
    try out.appendSlice(
        allocator,
        "\";if(!tok)return 0;" ++
            "function hasTok(s){if(!s)return false;if(s.indexOf(tok)!==-1)return true;" ++
            "try{return decodeURIComponent(s).indexOf(tok)!==-1;}catch(_){return false;}}" ++
            "function fireClick(el){if(typeof el.click===\"function\"){el.click();return;}" ++
            "if(typeof MouseEvent===\"function\"){el.dispatchEvent(new MouseEvent(\"click\",{bubbles:true,cancelable:true}));return;}" ++
            "el.dispatchEvent(new Event(\"click\",{bubbles:true,cancelable:true}));}" ++
            "var fired=0;var all=document.querySelectorAll(\"*\");" ++
            "for(var i=0;i<all.length&&fired<6;i++){var el=all[i];var hit=false;var attrs=el.attributes;" ++
            "if(attrs){for(var j=0;j<attrs.length;j++){var nm=attrs[j].name?attrs[j].name.toLowerCase():\"\";" ++
            "var val=attrs[j].value||\"\";" ++
            "if(nm.length>2&&nm.slice(0,2)===\"on\"&&hasTok(val)){hit=true;var ev=nm.slice(2);" ++
            "try{if(ev===\"click\"&&typeof el.click===\"function\"){el.click();}" ++
            "else{if(ev===\"focus\"&&typeof el.focus===\"function\"){try{el.focus();}catch(_){}}" ++
            "el.dispatchEvent(new Event(ev,{bubbles:true,cancelable:true}));}}catch(_){}}}}" ++
            "var tag=el.tagName?el.tagName.toLowerCase():\"\";" ++
            "if(!hit&&(tag===\"a\"||tag===\"area\")){" ++
            "var href=(el.getAttribute(\"href\")||el.getAttribute(\"xlink:href\")||(typeof el.getAttributeNS===\"function\"?el.getAttributeNS(\"http://www.w3.org/1999/xlink\",\"href\"):\"\")||\"\").trim();" ++
            "if(/^javascript:/i.test(href)&&hasTok(href)){hit=true;try{fireClick(el);}catch(_){}}}" ++
            "if(!hit&&tag===\"form\"){var act=(el.getAttribute(\"action\")||\"\").trim();" ++
            "if(/^javascript:/i.test(act)&&hasTok(act)){hit=true;" ++
            "try{if(typeof el.requestSubmit===\"function\")el.requestSubmit();else if(typeof el.submit===\"function\")el.submit();}catch(_){}}}" ++
            "if(!hit&&(tag===\"button\"||tag===\"input\")&&!el.disabled){var fa=(el.getAttribute(\"formaction\")||\"\").trim();" ++
            "if(/^javascript:/i.test(fa)&&hasTok(fa)){hit=true;try{fireClick(el);}catch(_){}}}" ++
            "if(hit)fired++;}return fired;})();",
    );
    return out.toOwnedSlice(allocator);
}

/// Bounded safe interaction probe script:
/// 1) clicks up to 3 benign interactive controls (`<button>`, `a[href]`,
///    `[role="button"]`, `input[type="button"]`), and
/// 2) dispatches standard `keydown`/`keyup` (`Enter`, `keyCode=13`) on up to 3
///    benign non-sensitive editable inputs (`<input>`, `<textarea>`),
/// while strictly skipping destructive / auth / payment / captcha / credential fields.
pub const SAFE_INTERACT_PROBE_JS: []const u8 =
    "(function(){var bad=/logout|signout|sign[\\s_-]*out|log[\\s_-]*out|delete|remove|destroy|deactivate|unsubscribe|pay|checkout|purchase|transfer|withdraw|refund|captcha|otp|sms|password|passwd|pin|cvv|card|退出|注销|登出|删除|清空|重置|支付|转账|解绑|销毁|验证码|密码/i;" ++
    "var acted=0;" ++
    "var btns=document.querySelectorAll('button,a[href],[role=\"button\"],input[type=\"button\"]');" ++
    "var clicked=0;for(var i=0;i<btns.length&&clicked<3;i++){var el=btns[i];" ++
    "try{if(el.disabled)continue;" ++
    "var href=(el.getAttribute&&el.getAttribute('href'))||'';" ++
    "if(/^(mailto:|tel:)/i.test(href.trim()))continue;" ++
    "var sig=((el.textContent||'')+' '+(el.id||'')+' '+((el.getAttribute&&el.getAttribute('name'))||'')+' '+((el.getAttribute&&el.getAttribute('aria-label'))||'')+' '+href);" ++
    "if(bad.test(sig))continue;" ++
    "if(typeof el.click==='function'){el.click();}" ++
    "else{el.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}));}" ++
    "clicked++;acted++;}catch(_){}}" ++
    "var inputs=document.querySelectorAll('input:not([type=\"hidden\"]):not([type=\"password\"]):not([type=\"submit\"]):not([type=\"button\"]):not([type=\"reset\"]):not([type=\"image\"]):not([type=\"checkbox\"]):not([type=\"radio\"]):not([type=\"file\"]),textarea');" ++
    "var keyed=0;for(var j=0;j<inputs.length&&keyed<3;j++){var inp=inputs[j];" ++
    "try{if(inp.disabled||inp.readOnly)continue;" ++
    "var f=inp.form;var fsig=f?(((f.getAttribute&&f.getAttribute('action'))||'')+' '+(f.id||'')+' '+((f.getAttribute&&f.getAttribute('name'))||'')):'';" ++
    "var isig=((inp.id||'')+' '+((inp.getAttribute&&inp.getAttribute('name'))||'')+' '+((inp.getAttribute&&inp.getAttribute('placeholder'))||'')+' '+((inp.getAttribute&&inp.getAttribute('aria-label'))||'')+' '+((inp.getAttribute&&inp.getAttribute('autocomplete'))||'')+' '+fsig);" ++
    "if(bad.test(isig)||/one-time-code|cc-|current-password|new-password/i.test(isig))continue;" ++
    "if(typeof inp.focus==='function'){try{inp.focus();}catch(_){}}" ++
    "var kd=new KeyboardEvent('keydown',{key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true,cancelable:true});" ++
    "var ku=new KeyboardEvent('keyup',{key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true,cancelable:true});" ++
    "inp.dispatchEvent(kd);inp.dispatchEvent(ku);" ++
    "keyed++;acted++;}catch(_){}}return acted;})();";

/// Match an expected probe token against recorded probe callback tokens.
/// When `expected_token` is non-empty, requires an exact match after trimming;
/// when empty, returns the first non-empty recorded token if present.
pub fn defaultProbeTokenMatch(
    recorded_tokens: []const []const u8,
    expected_token: []const u8,
) ?[]const u8 {
    const want = std.mem.trim(u8, expected_token, " \t\r\n");
    if (want.len == 0) {
        for (recorded_tokens) |tok| {
            const t = std.mem.trim(u8, tok, " \t\r\n");
            if (t.len > 0) return t;
        }
        return null;
    }

    for (recorded_tokens) |tok| {
        const t = std.mem.trim(u8, tok, " \t\r\n");
        if (std.mem.eql(u8, t, want)) return t;
    }
    return null;
}

/// Find the first `PayloadCase` whose `token` matches any recorded probe hit.
pub fn matchRecordedPayloadCase(
    recorded_tokens: []const []const u8,
    cases: []const PayloadCase,
) ?PayloadCase {
    for (cases) |c| {
        if (c.token.len == 0) continue;
        if (defaultProbeTokenMatch(recorded_tokens, c.token) != null) {
            return c;
        }
    }
    return null;
}

fn appendUpdatedQueryParams(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    orig_query: []const u8,
    param: []const u8,
    value: []const u8,
) !void {
    var wrote_any = false;
    var replaced = false;

    if (orig_query.len > 0) {
        var it = std.mem.splitScalar(u8, orig_query, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.findScalar(u8, pair, '=');
            const raw_key = if (eq) |i| pair[0..i] else pair;

            if (queryKeyEquals(raw_key, param)) {
                if (!replaced) {
                    if (wrote_any) try out.append(allocator, '&');
                    try appendPercentEncodedQuery(allocator, out, param);
                    try out.append(allocator, '=');
                    try appendPercentEncodedQuery(allocator, out, value);
                    wrote_any = true;
                    replaced = true;
                }
                continue;
            }

            if (wrote_any) try out.append(allocator, '&');
            try out.appendSlice(allocator, pair);
            wrote_any = true;
        }
    }

    if (!replaced) {
        if (wrote_any) try out.append(allocator, '&');
        try appendPercentEncodedQuery(allocator, out, param);
        try out.append(allocator, '=');
        try appendPercentEncodedQuery(allocator, out, value);
    }
}

fn queryKeyEquals(raw_key: []const u8, target: []const u8) bool {
    if (std.mem.eql(u8, raw_key, target)) return true;

    var i: usize = 0;
    var j: usize = 0;
    while (i < raw_key.len and j < target.len) : (j += 1) {
        var decoded: u8 = raw_key[i];
        if (decoded == '+') {
            decoded = ' ';
            i += 1;
        } else if (decoded == '%' and i + 2 < raw_key.len) {
            const hi = hexVal(raw_key[i + 1]) orelse return false;
            const lo = hexVal(raw_key[i + 2]) orelse return false;
            decoded = (hi << 4) | lo;
            i += 3;
        } else {
            i += 1;
        }
        if (decoded != target[j]) return false;
    }
    return i == raw_key.len and j == target.len;
}

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

/// Build a valid HTTP(S) `Referer` header URL derived from `base_url`'s origin
/// carrying `value` in its query component (`<origin>/?<value>`), stripping CR/LF/CTL
/// bytes and escaping `%` so both raw and `decodeURIComponent` `document.referrer`
/// consumers receive an intact HTTP-header-safe URL.
pub fn buildRefererURL(
    allocator: Allocator,
    base_url: []const u8,
    value: []const u8,
) ![]u8 {
    const trimmed_base = std.mem.trim(u8, base_url, " \t\r\n");
    const origin = extractHttpOrigin(trimmed_base) orelse "https://zenith-ref.invalid";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, origin);
    try out.appendSlice(allocator, "/?");
    const hex = "0123456789ABCDEF";
    for (value) |ch| {
        if (ch == '\r' or ch == '\n' or ch == 0) continue;
        if (ch == '%' or ch < 0x20 or ch >= 0x7F) {
            try out.appendSlice(allocator, &[_]u8{ '%', hex[ch >> 4], hex[ch & 0x0F] });
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn extractHttpOrigin(raw_url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.find(u8, raw_url, "://") orelse return null;
    const scheme = raw_url[0..scheme_end];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) {
        return null;
    }
    const after_scheme = raw_url[scheme_end + 3 ..];
    if (after_scheme.len == 0) return null;
    var host_end: usize = after_scheme.len;
    for (after_scheme, 0..) |ch, i| {
        if (ch == '/' or ch == '?' or ch == '#') {
            host_end = i;
            break;
        }
    }
    if (host_end == 0) return null;
    return raw_url[0 .. scheme_end + 3 + host_end];
}

fn appendRawQueryEncoded(allocator: Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (data) |ch| {
        // WHATWG URL Standard query percent-encode set plus '%' to prevent decodeURIComponent errors.
        const needs_escape = ch <= 0x20 or ch >= 0x7F or ch == '"' or ch == '#' or ch == '<' or ch == '>' or ch == '%';
        if (!needs_escape) {
            try out.append(allocator, ch);
        } else {
            try out.appendSlice(allocator, &[_]u8{ '%', hex[ch >> 4], hex[ch & 0x0F] });
        }
    }
}

fn appendPercentEncodedQuery(allocator: Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (data) |ch| {
        const unreserved = std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~';
        if (unreserved) {
            try out.append(allocator, ch);
        } else {
            try out.appendSlice(allocator, &[_]u8{ '%', hex[ch >> 4], hex[ch & 0x0F] });
        }
    }
}

fn appendPathSegmentEncoded(allocator: Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (data) |ch| {
        const needs_escape = ch <= 0x20 or ch >= 0x7F or ch == '?' or ch == '#' or ch == '%' or ch == '"' or ch == '<' or ch == '>' or ch == '\\';
        if (!needs_escape) {
            try out.append(allocator, ch);
        } else {
            try out.appendSlice(allocator, &[_]u8{ '%', hex[ch >> 4], hex[ch & 0x0F] });
        }
    }
}

fn appendJsStringEscaped(allocator: Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    const hex = "0123456789abcdef";
    var i: usize = 0;
    while (i < data.len) {
        // Escape JS line/paragraph separators U+2028 (E2 80 A8) and U+2029 (E2 80 A9).
        if (i + 2 < data.len and data[i] == 0xE2 and data[i + 1] == 0x80 and (data[i + 2] == 0xA8 or data[i + 2] == 0xA9)) {
            if (data[i + 2] == 0xA8) {
                try out.appendSlice(allocator, "\\u2028");
            } else {
                try out.appendSlice(allocator, "\\u2029");
            }
            i += 3;
            continue;
        }
        const ch = data[i];
        i += 1;
        switch (ch) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\'' => try out.appendSlice(allocator, "\\'"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x08 => try out.appendSlice(allocator, "\\b"),
            0x0C => try out.appendSlice(allocator, "\\f"),
            '<' => try out.appendSlice(allocator, "\\u003c"),
            '>' => try out.appendSlice(allocator, "\\u003e"),
            else => {
                if (ch < 0x20 or ch == 0x7F) {
                    try out.appendSlice(allocator, &[_]u8{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0x0F] });
                } else {
                    try out.append(allocator, ch);
                }
            },
        }
    }
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) {
            return true;
        }
    }
    return false;
}

test "domxss_runner: ProbeVector parse and round-trip" {
    try std.testing.expectEqual(ProbeVector.query, ProbeVector.parse("query").?);
    try std.testing.expectEqual(ProbeVector.raw_search, ProbeVector.parse("raw_search").?);
    try std.testing.expectEqual(ProbeVector.fragment, ProbeVector.parse("FRAGMENT").?);
    try std.testing.expectEqual(ProbeVector.fragment_kv, ProbeVector.parse("fragment_kv").?);
    try std.testing.expectEqual(ProbeVector.postmessage, ProbeVector.parse("postmessage").?);
    try std.testing.expectEqual(ProbeVector.window_name, ProbeVector.parse("window_name").?);
    try std.testing.expectEqual(ProbeVector.pathname, ProbeVector.parse("pathname").?);
    try std.testing.expectEqual(ProbeVector.referer, ProbeVector.parse("REFERER").?);
    try std.testing.expectEqual(@as(?ProbeVector, null), ProbeVector.parse("cookie"));
}

test "domxss_runner: buildInjectedURL handles query, fragment, fragment_kv, pathname, postmessage, window_name" {
    const alloc = std.testing.allocator;

    // query: replace existing param, encode special chars, preserve other params and fragment
    {
        const u = try buildInjectedURL(alloc, "https://example.test/search?a=1&q=old&b=2#sec", .query, "q", "canary 1&2=3");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/search?a=1&q=canary%201%262%3D3&b=2#sec", u);
    }

    // query: append when missing
    {
        const u = try buildInjectedURL(alloc, "https://example.test/page", .query, "next", "zdomc1234");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/page?next=zdomc1234", u);
    }

    // fragment: preserve raw syntax without percent-encoding, replace old hash
    {
        const u = try buildInjectedURL(alloc, "https://example.test/app?x=1#old", .fragment, "#hash", "tag=val&raw=<a>");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/app?x=1#tag=val&raw=<a>", u);
    }

    // fragment_kv: hash router style #/view?tab=1&msg=old (and leading # in param name)
    {
        const u = try buildInjectedURL(alloc, "https://example.test/app#/view?tab=1&msg=old", .fragment_kv, "#msg", "canary val");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/app#/view?tab=1&msg=canary%20val", u);
    }

    // fragment_kv: flat key=value hash
    {
        const u = try buildInjectedURL(alloc, "https://example.test/app#tab=1&msg=old", .fragment_kv, "msg", "tok99");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/app#tab=1&msg=tok99", u);
    }

    // fragment_kv: empty fragment
    {
        const u = try buildInjectedURL(alloc, "https://example.test/app", .fragment_kv, "msg", "tok99");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/app#msg=tok99", u);
    }

    // pathname: strips query and fragment, avoids double slash, escapes #/? inside segment
    {
        const u = try buildInjectedURL(alloc, "https://example.test/v1/items/?a=1#h", .pathname, "pathname", "zdomc77#x");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/v1/items/zdomc77%23x", u);
    }

    // postmessage, window_name, and referer leave URL untouched
    {
        const url_pm = try buildInjectedURL(alloc, "https://example.test/p?k=1#f", .postmessage, "postMessage", "canary");
        defer alloc.free(url_pm);
        try std.testing.expectEqualStrings("https://example.test/p?k=1#f", url_pm);

        const url_wn = try buildInjectedURL(alloc, "https://example.test/p?k=1#f", .window_name, "window.name", "canary");
        defer alloc.free(url_wn);
        try std.testing.expectEqualStrings("https://example.test/p?k=1#f", url_wn);

        const url_ref = try buildInjectedURL(alloc, "https://example.test/p?k=1#f", .referer, "document.referrer", "canary");
        defer alloc.free(url_ref);
        try std.testing.expectEqualStrings("https://example.test/p?k=1#f", url_ref);
    }

    // raw_search: replaces query with keyless WHATWG query-encoded value, preserves fragment
    {
        const u = try buildInjectedURL(alloc, "https://example.test/p?old=1#sec", .raw_search, "search", "javascript:fn('tok')#cut");
        defer alloc.free(u);
        try std.testing.expectEqualStrings("https://example.test/p?javascript:fn('tok')%23cut#sec", u);

        const u_html = try buildInjectedURL(alloc, "https://example.test/p", .raw_search, "search", "<tag a=\"1\">");
        defer alloc.free(u_html);
        try std.testing.expectEqualStrings("https://example.test/p?%3Ctag%20a=%221%22%3E", u_html);
    }

    // buildRefererURL derives same-origin HTTP(S) URL and strips CR/LF
    {
        const r = try buildRefererURL(alloc, "http://127.0.0.1:8080/dom/ref?x=1", "zref123\r\n<tag>");
        defer alloc.free(r);
        try std.testing.expectEqualStrings("http://127.0.0.1:8080/?zref123<tag>", r);

        const r_fb = try buildRefererURL(alloc, "about:blank", "val%1");
        defer alloc.free(r_fb);
        try std.testing.expectEqualStrings("https://zenith-ref.invalid/?val%251", r_fb);
    }
}

test "domxss_runner: isDangerousSink and filterCanarySinkHits case-insensitive filtering" {
    const alloc = std.testing.allocator;

    try std.testing.expect(isDangerousSink("innerHTML"));
    try std.testing.expect(isDangerousSink("document.write"));
    try std.testing.expect(isDangerousSink("setAttribute.event"));
    try std.testing.expect(isDangerousSink("setAttribute.url"));
    try std.testing.expect(isDangerousSink("location.href"));
    try std.testing.expect(isDangerousSink("setTimeout.string"));
    try std.testing.expect(isDangerousSink("DOMParser.parseFromString"));
    try std.testing.expect(isDangerousSink("dynamic_import"));
    try std.testing.expectEqual(SinkCategory.script_src, classifySink("dynamic_import"));
    try std.testing.expect(!isDangerousSink("message"));
    try std.testing.expect(!isDangerousSink("textContent"));
    try std.testing.expect(!isDangerousSink(""));

    const hits = [_]SinkHit{
        .{ .sink = "message", .snippet = "payload ZDOMC123", .stack = "", .frame_id = "main" },
        .{ .sink = "textContent", .snippet = "safe zdomc123", .stack = "", .frame_id = "main" },
        .{ .sink = "innerHTML", .snippet = "<div>no match</div>", .stack = "", .frame_id = "main" },
        .{ .sink = "innerHTML", .snippet = "<span>ZDOMC123</span>", .stack = "at render (app.js:4:1)", .frame_id = "main" },
        .{ .sink = "location.assign", .snippet = "https://example.test/go?q=zdomc123", .stack = "", .frame_id = "iframe-1" },
    };

    const matched = try filterCanarySinkHits(alloc, &hits, "zdomc123");
    defer alloc.free(matched);
    try std.testing.expectEqual(@as(usize, 2), matched.len);
    try std.testing.expectEqualStrings("innerHTML", matched[0].sink);
    try std.testing.expectEqualStrings("location.assign", matched[1].sink);

    const empty = try filterCanarySinkHits(alloc, &hits, "");
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "domxss_runner: buildPostMessageDispatchJS uses cross-origin MessageEvent, escapes payload, and expands templates" {
    const alloc = std.testing.allocator;
    const tricky = "a\"b'c\\d\ne\rf\tg</tag>\xE2\x80\xA8end";
    const tpls = [_][]const u8{
        "{\"action\":\"renderHtml\",\"html\":\"__PM_VAL__\",\"nested\":[\"__PM_VAL__\"]}",
        "   ",
    };
    const js = try buildPostMessageDispatchJS(alloc, tricky, &tpls);
    defer alloc.free(js);

    try std.testing.expect(std.mem.find(u8, js, "window.postMessage(") == null);
    try std.testing.expect(std.mem.find(u8, js, "new MessageEvent(\"message\",{data:d,origin:orig,source:null})") != null);
    try std.testing.expect(std.mem.find(u8, js, "https://zenith-pm-probe.invalid") != null);
    try std.testing.expect(std.mem.find(u8, js, "emit(p);emit(o);") != null);
    try std.testing.expect(std.mem.find(u8, js, "JSON.parse(tpls[ti])") != null);
    try std.testing.expect(std.mem.find(u8, js, "__PM_VAL__") != null);
    try std.testing.expect(std.mem.find(u8, js, "renderHtml") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\\"") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\'") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\\\") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\n") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\r") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\t") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\u003c/tag\\u003e") != null);
    try std.testing.expect(std.mem.find(u8, js, "\\u2028") != null);
    // Must contain no raw newlines and no unescaped payload tags.
    try std.testing.expect(std.mem.findScalar(u8, js, '\n') == null);
    try std.testing.expect(std.mem.findScalar(u8, js, '\r') == null);
    try std.testing.expect(std.mem.find(u8, js, "</tag>") == null);

    // Without templates, no template parser loop is emitted.
    const js_plain = try buildPostMessageDispatchJS(alloc, "hello", &.{});
    defer alloc.free(js_plain);
    try std.testing.expect(std.mem.find(u8, js_plain, "JSON.parse") == null);

    // Token event activation JS escapes token cleanly and caps at 6 elements.
    const act_js = try buildTokenEventActivationJS(alloc, "tok\"1'<b>");
    defer alloc.free(act_js);
    try std.testing.expect(std.mem.find(u8, act_js, "fired<6") != null);
    try std.testing.expect(std.mem.find(u8, act_js, "\\u003cb\\u003e") != null);
    try std.testing.expect(std.mem.findScalar(u8, act_js, '\n') == null);

    // Raw non-JSON postMessage templates fall back to raw string substitution emit(sub(tpls[ti])).
    const raw_tpls = [_][]const u8{"cmd:__PM_VAL__"};
    const js_raw = try buildPostMessageDispatchJS(alloc, "PAYLOAD", &raw_tpls);
    defer alloc.free(js_raw);
    try std.testing.expect(std.mem.find(u8, js_raw, "catch(_){emit(sub(tpls[ti]));}") != null);
    try std.testing.expect(std.mem.find(u8, js_raw, "cmd:__PM_VAL__") != null);

    // SAFE_INTERACT_PROBE_JS guards English and Chinese destructive/auth/payment/captcha controls
    // and supports bounded keyboard Enter probing on benign inputs.
    try std.testing.expect(std.mem.find(u8, SAFE_INTERACT_PROBE_JS, "signout") != null);
    try std.testing.expect(std.mem.find(u8, SAFE_INTERACT_PROBE_JS, "退出") != null);
    try std.testing.expect(std.mem.find(u8, SAFE_INTERACT_PROBE_JS, "验证码") != null);
    try std.testing.expect(std.mem.find(u8, SAFE_INTERACT_PROBE_JS, "KeyboardEvent") != null);
    try std.testing.expect(std.mem.find(u8, SAFE_INTERACT_PROBE_JS, "keyCode:13") != null);

    const act_nav_js = try buildTokenEventActivationJS(alloc, "tok_nav");
    defer alloc.free(act_nav_js);
    try std.testing.expect(std.mem.find(u8, act_nav_js, "xlink:href") != null);
    try std.testing.expect(std.mem.find(u8, act_nav_js, "MouseEvent") != null);
    try std.testing.expect(std.mem.find(u8, act_nav_js, "tag===\"form\"") != null);
    try std.testing.expect(std.mem.find(u8, act_nav_js, "requestSubmit") != null);
    try std.testing.expect(std.mem.find(u8, act_nav_js, "formaction") != null);
}

test "domxss_runner: defaultProbeTokenMatch and ProbeResult JSON alignment" {
    const recorded = [_][]const u8{ "tok_alpha", "tok_beta" };
    try std.testing.expectEqualStrings("tok_beta", defaultProbeTokenMatch(&recorded, " tok_beta ").?);
    try std.testing.expectEqualStrings("tok_alpha", defaultProbeTokenMatch(&recorded, "").?);
    try std.testing.expectEqual(@as(?[]const u8, null), defaultProbeTokenMatch(&recorded, "tok_missing"));

    const cases = [_]PayloadCase{
        .{ .sink = "innerHTML", .payload = "sample_a", .token = "tok_missing" },
        .{ .sink = "eval", .payload = "sample_b", .token = "tok_beta" },
    };
    const matched_case = matchRecordedPayloadCase(&recorded, &cases).?;
    try std.testing.expectEqualStrings("eval", matched_case.sink);
    try std.testing.expectEqualStrings("tok_beta", matched_case.token);

    const hits = [_]SinkHit{
        .{ .sink = "eval", .snippet = "sample_b", .stack = "at run (a.js:1:1)", .frame_id = "main" },
    };
    const violations = [_]CspViolation{
        .{ .directive = "script-src", .blocked_uri = "eval", .sample = "sample_b", .policy = "default-src 'self'" },
    };
    const res = ProbeResult{
        .sink_hits = &hits,
        .probe_confirmed = true,
        .matched_token = matched_case.token,
        .matched_payload = matched_case.payload,
        .matched_sink = matched_case.sink,
        .snippet = hits[0].snippet,
        .stack = hits[0].stack,
        .csp_violations = &violations,
        .csp_raw = "default-src 'self'",
    };

    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try res.writeJson(&jws);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, aw.written(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(true, obj.get("probe_confirmed").?.bool);
    try std.testing.expectEqualStrings("tok_beta", obj.get("matched_token").?.string);
    try std.testing.expectEqualStrings("sample_b", obj.get("matched_payload").?.string);
    try std.testing.expectEqualStrings("eval", obj.get("matched_sink").?.string);
    try std.testing.expectEqualStrings("sample_b", obj.get("snippet").?.string);
    try std.testing.expectEqualStrings("at run (a.js:1:1)", obj.get("stack").?.string);
    try std.testing.expectEqualStrings("default-src 'self'", obj.get("csp_raw").?.string);
    try std.testing.expectEqual(@as(usize, 1), obj.get("sink_hits").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), obj.get("csp_violations").?.array.items.len);
}

test "domxss_runner: OOM resilience leaks zero memory" {
    const hits = [_]SinkHit{
        .{ .sink = "innerHTML", .snippet = "hit canary123", .stack = "", .frame_id = "main" },
    };
    for (0..6) |fail_at| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        const a = failing.allocator();
        if (buildInjectedURL(a, "https://example.test/?a=1&q=old#h", .query, "q", "val 1")) |u| a.free(u) else |_| {}
        if (buildPostMessageDispatchJS(a, "a\"b\\c\nd", &.{"{\"k\":\"__PM_VAL__\"}"})) |s| a.free(s) else |_| {}
        if (buildTokenEventActivationJS(a, "tok_oom")) |s| a.free(s) else |_| {}
        if (filterCanarySinkHits(a, &hits, "canary123")) |m| a.free(m) else |_| {}
    }
}

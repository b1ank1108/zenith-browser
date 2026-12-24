const std = @import("std");
const lp = @import("lightpanda");

const agent_exec = @import("agent_exec.zig");
const agent_script = @import("agent_script.zig");
const zenith_cli = @import("cli.zig");
const session_store = @import("session_store.zig");
const SafeString = @import("../server/cdp/SafeString.zig");
const sys_net = @import("../sys/net.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

pub const Command = enum {
    open,
    goto,
    snap,
    diff,
    read,
    click,
    fill,
    type,
    press,
    hover,
    select,
    check,
    scroll,
    wait,
    tabs,
    @"new-tab",
    @"switch-tab",
    @"close-tab",
    shot,
    logs,
    eval,
    status,
    close,

    pub fn fromName(raw: []const u8) ?Command {
        return std.meta.stringToEnum(Command, raw);
    }

    pub fn name(self: Command) []const u8 {
        return @tagName(self);
    }

    pub fn isAction(self: Command) bool {
        return switch (self) {
            .click, .fill, .type, .press, .hover, .select, .check, .scroll => true,
            else => false,
        };
    }
};

pub const AtomicOptions = struct {
    command: Command,
    session: []const u8 = session_store.DEFAULT_SESSION_NAME,
    json: bool = false,
    all: bool = false,
    positionals: []const []const u8 = &.{},
    url: ?[]const u8 = null,
    allow_private_ip: bool = false,
    allow_mutating: bool = true,
    load_mode: ?[]const u8 = null,
    timezone: ?[:0]const u8 = null,
    fingerprint_seed: u64 = 0,
    input_mode: ?[]const u8 = null,
    proxy: ?[]const u8 = null,
    viewport: ?zenith_cli.Viewport = null,
    accept_language: ?[]const u8 = null,
    headers: []const zenith_cli.HeaderEntry = &.{},
    scope_hosts: []const []const u8 = &.{},
    mobile: bool = false,
    download_dir: ?[:0]const u8 = null,
    init_scripts: []const [:0]const u8 = &.{},
    response_rules: ?[:0]const u8 = null,
    ignore_cert_errors: ?bool = null,
    state_file: ?[:0]const u8 = null,
    idle_timeout_ms: u64 = session_store.DEFAULT_IDLE_TIMEOUT_MS,
    timeout_ms: ?u32 = null,
    wait_ms: u32 = 1500,
    wait_mode: []const u8 = "balanced",
    interactive_only: bool = false,
    no_iframes: bool = false,
    max_snapshot_bytes: usize = 65536,
    max_bytes_set: bool = false,
    scope: []const u8 = "",
    viewport_only: bool = false,
    read_mode: bool = false,
    no_snap: bool = false,
    no_diff: bool = false,
    uncheck: bool = false,
    x: ?i32 = null,
    y: ?i32 = null,
    delta_x: ?i32 = null,
    delta_y: ?i32 = null,
    wait_state: []const u8 = "visible",
    wait_url: ?[]const u8 = null,
    wait_text: ?[]const u8 = null,
    wait_fn: ?[]const u8 = null,
    network_idle: bool = false,
    idle_ms: u32 = 300,
    path: ?[]const u8 = null,
    full_page: bool = false,
    base64: bool = false,
    shot_mode: []const u8 = "layout",
    level: ?[]const u8 = null,
    clear: bool = false,
};

pub const ParseOutcome = union(enum) {
    opts: AtomicOptions,
    help: Command,
};

pub const CliOutput = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,

    pub fn deinit(self: CliOutput, allocator: Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

const common_footer =
    \\  --session <NAME>            Persistent session name (default: default).
    \\  --json                      Output single-line JSON.
;

const action_opts_help =
    \\  --timeout-ms <INT>          Auto-wait timeout in ms (default: 3000).
    \\  --wait-ms <INT>             Post-action settle wait in ms (default: 1500).
    \\  --no-diff, --no-snap        Skip trailing incremental snapshot diff.
    \\  -i, --interactive-only      Interactive nodes only in diff.
    \\  --no-iframes                Exclude child iframes in diff.
    \\  --max-bytes <INT>           Max byte budget for diff (default: 65536).
;

pub fn formatHelp(allocator: Allocator, exec_name: []const u8, cmd: Command) ![]u8 {
    const info: struct { args: []const u8, desc: []const u8, opts: []const u8 } = switch (cmd) {
        .open, .goto => .{
            .args = "<URL> [OPTIONS]",
            .desc = "Navigate to <URL> in a persistent session and print a compact snapshot.",
            .opts =
            \\  --url <URL>                 Target URL (alternative to positional <URL>).
            \\  --load-mode <MODE>          crawl, verify, or full (default: full).
            \\  --timezone <IANA> / --fingerprint-seed <UINT64> / --input-mode <auto|fast|human>
            \\  --allow-private-ip / --read-only / --mobile
            \\  --proxy <URL> / --viewport <WxH> / --accept-language <VAL>
            \\  --header <K:V> / --scope-host <HOST> (repeatable)
            \\  --download-dir <PATH> / --init-script <PATH> (repeatable) / --response-rules <PATH>
            \\  --ignore-cert-errors, --no-ignore-cert-errors (=true|false, default: true)
            \\  --state-file <PATH> / --idle-timeout-ms <INT> / --timeout-ms <INT>
            \\  --wait-mode <spa|balanced|fast> (default: balanced)
            \\  -i, --interactive-only / --no-iframes / --max-snapshot-bytes <INT>
            \\  --read (Markdown) / --no-snap (omit snapshot)
            ,
        },
        .snap, .diff => .{
            .args = "[OPTIONS]",
            .desc = "Capture a compact semantic snapshot (snap) or incremental diff (diff).",
            .opts =
            \\  -i, --interactive-only      Emit only interactive nodes.
            \\  --no-iframes                Exclude child iframes.
            \\  --max-bytes, --max-snapshot-bytes <INT> (default: 65536)
            \\  --scope <LOCATOR>           Restrict to subtree (@N, loc=id:, CSS).
            \\  --viewport-only             Include only nodes visible in the viewport.
            ,
        },
        .read => .{ .args = "[OPTIONS]", .desc = "Extract readable Markdown from the current page.", .opts = "  --max-bytes <INT> / --timeout-ms <INT>" },
        .click, .hover => .{ .args = "<TARGET> [OPTIONS]", .desc = "Run action on <TARGET> and print compact incremental diff.", .opts = action_opts_help },
        .fill, .select => .{ .args = "<TARGET> <VALUE> [OPTIONS]", .desc = "Run action on <TARGET> with <VALUE> and print incremental diff.", .opts = action_opts_help },
        .type => .{ .args = "[TARGET] <TEXT> [OPTIONS]", .desc = "Type <TEXT> into [TARGET] (or focused element) and print diff.", .opts = action_opts_help },
        .press => .{ .args = "[TARGET] <KEY> [OPTIONS]", .desc = "Press <KEY> on [TARGET] (or focused element) and print diff.", .opts = action_opts_help },
        .check => .{ .args = "<TARGET> [true|false] [OPTIONS]", .desc = "Check or uncheck <TARGET> and print incremental diff.", .opts = "  --uncheck, --off            Uncheck <TARGET>.\n" ++ action_opts_help },
        .scroll => .{ .args = "[down|up|left|right|top|bottom|<TARGET>] [OPTIONS]", .desc = "Scroll viewport/container or <TARGET> into view and print diff.", .opts = "  --dx/--delta-x, --dy/--delta-y, --x, --y <INT>\n" ++ action_opts_help },
        .wait => .{
            .args = "[<MS>|<TARGET>] [OPTIONS]",
            .desc = "Wait for ms, element state, URL pattern, text, JS expr, or network idle.",
            .opts =
            \\  --state <STATE>             visible, hidden, attached, detached (default: visible).
            \\  --url <PATTERN> / --text <TEXT> / --fn <EXPR> / --network-idle [--idle-ms <INT>]
            \\  --timeout-ms <INT>          Wait timeout in ms (default: 30000).
            ,
        },
        .tabs => .{ .args = "[OPTIONS]", .desc = "List open tabs and popups in the current session.", .opts = "" },
        .@"new-tab" => .{ .args = "[URL] [OPTIONS]", .desc = "Open a new tab (optionally navigating to URL) and switch to it.", .opts = "  --url <URL> / --wait-mode <MODE> / --timeout-ms <INT> / --no-snap" },
        .@"switch-tab" => .{ .args = "<PAGE-ID> [OPTIONS]", .desc = "Switch the active tab to <PAGE-ID> and print a compact snapshot.", .opts = "  --no-snap                   Skip snapshot output." },
        .@"close-tab" => .{ .args = "[PAGE-ID] [OPTIONS]", .desc = "Close [PAGE-ID] (or current active tab).", .opts = "" },
        .shot => .{ .args = "[PATH] [OPTIONS]", .desc = "Capture a PNG screenshot of the active page.", .opts = "  -o, --path <PATH> / --full-page / --base64 / --mode <layout|reader> / --timeout-ms <INT>" },
        .logs => .{ .args = "[OPTIONS]", .desc = "Read page console.* logs and uncaught exceptions.", .opts = "  --level <LEVEL> / --clear" },
        .eval => .{ .args = "<EXPR> [OPTIONS]", .desc = "Evaluate a JavaScript expression in the active page.", .opts = "  --timeout-ms <INT>          Evaluation timeout in ms (default: 5000)." },
        .status => .{ .args = "[OPTIONS]", .desc = "Show status (alive, pid, context_id, url, tabs) for current or --all sessions.", .opts = "  --all                       Show status for all known sessions." },
        .close => .{ .args = "[OPTIONS]", .desc = "Close current session (optionally saving --state-file) or --all sessions.", .opts = "  --state-file <PATH> / --all" },
    };
    const sep: []const u8 = if (info.opts.len > 0) "\n" else "";
    return std.fmt.allocPrint(allocator, "usage: {s} {s} {s}\n\n{s}\n\noptions:\n{s}{s}{s}\n", .{
        exec_name, cmd.name(), info.args, info.desc, info.opts, sep, common_footer,
    });
}

const Flag = enum {
    session,
    json,
    allow_private_ip,
    read_only,
    mobile,
    ignore_cert_errors,
    no_ignore_cert_errors,
    read_mode,
    load_mode,
    timezone,
    fingerprint_seed,
    input_mode,
    proxy,
    viewport,
    accept_language,
    header,
    scope_host,
    download_dir,
    init_script,
    response_rules,
    idle_timeout_ms,
    url,
    wait_mode,
    state_file,
    timeout_ms,
    interactive_only,
    no_iframes,
    max_bytes,
    scope,
    viewport_only,
    no_snap,
    no_diff,
    wait_ms,
    uncheck,
    delta_x,
    delta_y,
    x,
    y,
    wait_state,
    wait_text,
    wait_fn,
    network_idle,
    idle_ms,
    path,
    full_page,
    base64,
    shot_mode,
    level,
    clear,
    all,

    fn fromStr(s: []const u8) ?Flag {
        const Map = std.StaticStringMap(Flag).initComptime(.{
            .{ "--session", .session },                             .{ "--json", .json },
            .{ "--allow-private-ip", .allow_private_ip },           .{ "--read-only", .read_only },
            .{ "--mobile", .mobile },                               .{ "--ignore-cert-errors", .ignore_cert_errors },
            .{ "--no-ignore-cert-errors", .no_ignore_cert_errors }, .{ "--read", .read_mode },
            .{ "--load-mode", .load_mode },                         .{ "--proxy", .proxy },
            .{ "--timezone", .timezone },                           .{ "--fingerprint-seed", .fingerprint_seed },
            .{ "--input-mode", .input_mode },                       .{ "--viewport", .viewport },
            .{ "--accept-language", .accept_language },             .{ "--header", .header },
            .{ "--scope-host", .scope_host },                       .{ "--download-dir", .download_dir },
            .{ "--init-script", .init_script },                     .{ "--response-rules", .response_rules },
            .{ "--idle-timeout-ms", .idle_timeout_ms },             .{ "--url", .url },
            .{ "--wait-mode", .wait_mode },                         .{ "--state-file", .state_file },
            .{ "--timeout-ms", .timeout_ms },                       .{ "-i", .interactive_only },
            .{ "--interactive-only", .interactive_only },           .{ "--no-iframes", .no_iframes },
            .{ "--max-bytes", .max_bytes },                         .{ "--max-snapshot-bytes", .max_bytes },
            .{ "--scope", .scope },                                 .{ "--viewport-only", .viewport_only },
            .{ "--no-snap", .no_snap },                             .{ "--no-diff", .no_diff },
            .{ "--wait-ms", .wait_ms },                             .{ "--uncheck", .uncheck },
            .{ "--off", .uncheck },                                 .{ "--dx", .delta_x },
            .{ "--delta-x", .delta_x },                             .{ "--dy", .delta_y },
            .{ "--delta-y", .delta_y },                             .{ "--x", .x },
            .{ "--y", .y },                                         .{ "--state", .wait_state },
            .{ "--text", .wait_text },                              .{ "--fn", .wait_fn },
            .{ "--network-idle", .network_idle },                   .{ "--idle-ms", .idle_ms },
            .{ "-o", .path },                                       .{ "--path", .path },
            .{ "--full-page", .full_page },                         .{ "--base64", .base64 },
            .{ "--mode", .shot_mode },                              .{ "--level", .level },
            .{ "--clear", .clear },                                 .{ "--all", .all },
        });
        return Map.get(s);
    }
};

fn nextValue(raw_args: []const []const u8, idx: *usize, flag: []const u8) error{MissingArgument}![]const u8 {
    if (idx.* >= raw_args.len) {
        log.fatal(.app, "missing argument value", .{ .arg = flag });
        return error.MissingArgument;
    }
    const v = raw_args[idx.*];
    idx.* += 1;
    return v;
}

fn parseIntArg(comptime T: type, raw: []const u8, flag: []const u8) error{InvalidArgument}!T {
    return std.fmt.parseInt(T, raw, 10) catch {
        log.fatal(.app, "invalid integer argument", .{ .arg = flag, .value = raw });
        return error.InvalidArgument;
    };
}

fn validateChoice(raw: []const u8, flag: []const u8, choices: []const []const u8) error{InvalidArgument}!void {
    for (choices) |c| if (std.ascii.eqlIgnoreCase(raw, c)) return;
    log.fatal(.app, "invalid argument", .{ .arg = flag, .value = raw });
    return error.InvalidArgument;
}

fn allowsFlag(cmd: Command, flag: Flag) bool {
    const is_open = cmd == .open or cmd == .goto;
    const is_snap = is_open or cmd == .snap or cmd == .diff or cmd == .@"new-tab" or cmd == .@"switch-tab" or cmd.isAction();
    return switch (flag) {
        .session, .json => true,
        .allow_private_ip, .read_only, .mobile, .ignore_cert_errors, .no_ignore_cert_errors, .read_mode, .load_mode, .timezone, .fingerprint_seed, .input_mode, .proxy, .viewport, .accept_language, .header, .scope_host, .download_dir, .init_script, .response_rules, .idle_timeout_ms => is_open,
        .url => is_open or cmd == .@"new-tab" or cmd == .wait,
        .wait_mode => is_open or cmd == .@"new-tab",
        .state_file => is_open or cmd == .close,
        .timeout_ms => is_open or cmd == .read or cmd == .wait or cmd == .@"new-tab" or cmd == .shot or cmd == .eval or cmd.isAction(),
        .interactive_only, .no_iframes => is_snap,
        .max_bytes => is_snap or cmd == .read,
        .scope, .viewport_only => cmd == .snap or cmd == .diff,
        .no_snap => is_open or cmd == .@"new-tab" or cmd == .@"switch-tab" or cmd.isAction(),
        .no_diff, .wait_ms => cmd.isAction(),
        .uncheck => cmd == .check,
        .delta_x, .delta_y, .x, .y => cmd == .scroll,
        .wait_state, .wait_text, .wait_fn, .network_idle, .idle_ms => cmd == .wait,
        .path, .full_page, .base64, .shot_mode => cmd == .shot,
        .level, .clear => cmd == .logs,
        .all => cmd == .status or cmd == .close,
    };
}

pub fn parseArgs(allocator: Allocator, cmd: Command, raw_args: []const []const u8) !ParseOutcome {
    var opts: AtomicOptions = .{ .command = cmd };
    var pos: std.ArrayList([]const u8) = .empty;
    var hdrs: std.ArrayList(zenith_cli.HeaderEntry) = .empty;
    var scopes: std.ArrayList([]const u8) = .empty;
    var inits: std.ArrayList([:0]const u8) = .empty;

    var i: usize = 0;
    var end_of_opts = false;
    while (i < raw_args.len) {
        const arg = raw_args[i];
        i += 1;
        if (!end_of_opts and std.mem.eql(u8, arg, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h"))) return .{ .help = cmd };
        if (end_of_opts or !std.mem.startsWith(u8, arg, "-") or arg.len == 1 or (arg[0] == '-' and std.ascii.isDigit(arg[1]))) {
            try pos.append(allocator, try allocator.dupe(u8, arg));
            continue;
        }
        if ((cmd == .open or cmd == .goto) and
            (std.mem.startsWith(u8, arg, "--ignore-cert-errors=") or std.mem.startsWith(u8, arg, "--ignore_cert_errors=")))
        {
            const eq = std.mem.findScalar(u8, arg, '=').?;
            opts.ignore_cert_errors = zenith_cli.parseBoolLiteral(arg[eq + 1 ..]) catch return error.InvalidArgument;
            continue;
        }
        const flag = Flag.fromStr(arg) orelse {
            log.fatal(.app, "unknown argument", .{ .mode = cmd.name(), .arg = arg });
            return error.UnknownOption;
        };
        if (!allowsFlag(cmd, flag)) {
            log.fatal(.app, "unknown argument", .{ .mode = cmd.name(), .arg = arg });
            return error.UnknownOption;
        }
        switch (flag) {
            .session => opts.session = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .json => opts.json = true,
            .allow_private_ip => opts.allow_private_ip = true,
            .read_only => opts.allow_mutating = false,
            .mobile => opts.mobile = true,
            .ignore_cert_errors => opts.ignore_cert_errors = true,
            .no_ignore_cert_errors => opts.ignore_cert_errors = false,
            .read_mode => opts.read_mode = true,
            .load_mode => {
                const v = try nextValue(raw_args, &i, arg);
                try zenith_cli.validateLoadMode(v);
                opts.load_mode = try allocator.dupe(u8, v);
            },
            .timezone => {
                const v = try nextValue(raw_args, &i, arg);
                lp.Config.validateTimezone(v) catch {
                    log.fatal(.app, "invalid option value", .{ .arg = arg, .value = v, .hint = "must be an IANA time zone such as Europe/Vienna or UTC" });
                    return error.InvalidArgument;
                };
                opts.timezone = try allocator.dupeSentinel(u8, v, 0);
            },
            .fingerprint_seed => opts.fingerprint_seed = try parseIntArg(u64, try nextValue(raw_args, &i, arg), arg),
            .input_mode => {
                const v = try nextValue(raw_args, &i, arg);
                try zenith_cli.validateInputMode(v);
                opts.input_mode = try allocator.dupe(u8, v);
            },
            .proxy => opts.proxy = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .viewport => opts.viewport = zenith_cli.parseViewport(try nextValue(raw_args, &i, arg)) catch return error.InvalidArgument,
            .accept_language => {
                const v = try nextValue(raw_args, &i, arg);
                if (std.mem.findAny(u8, v, "\r\n\x00") != null) return error.InvalidArgument;
                opts.accept_language = try allocator.dupe(u8, v);
            },
            .header => {
                const h = zenith_cli.parseHeader(try nextValue(raw_args, &i, arg)) catch return error.InvalidArgument;
                try hdrs.append(allocator, .{ .name = try allocator.dupe(u8, h.name), .value = try allocator.dupe(u8, h.value) });
            },
            .scope_host => {
                const v = try nextValue(raw_args, &i, arg);
                if (std.mem.trim(u8, v, " \t").len == 0 or std.mem.findAny(u8, v, "\r\n\x00") != null) return error.InvalidArgument;
                try scopes.append(allocator, try allocator.dupe(u8, v));
            },
            .download_dir => opts.download_dir = try allocator.dupeSentinel(u8, try nextValue(raw_args, &i, arg), 0),
            .init_script => try inits.append(allocator, try allocator.dupeSentinel(u8, try nextValue(raw_args, &i, arg), 0)),
            .response_rules => opts.response_rules = try allocator.dupeSentinel(u8, try nextValue(raw_args, &i, arg), 0),
            .idle_timeout_ms => opts.idle_timeout_ms = try parseIntArg(u64, try nextValue(raw_args, &i, arg), arg),
            .url => {
                const v = try allocator.dupe(u8, try nextValue(raw_args, &i, arg));
                if (cmd == .wait) opts.wait_url = v else opts.url = v;
            },
            .wait_mode => {
                const v = try nextValue(raw_args, &i, arg);
                try validateChoice(v, arg, &.{ "spa", "balanced", "fast" });
                opts.wait_mode = try allocator.dupe(u8, v);
            },
            .state_file => opts.state_file = try allocator.dupeSentinel(u8, try nextValue(raw_args, &i, arg), 0),
            .timeout_ms => opts.timeout_ms = try parseIntArg(u32, try nextValue(raw_args, &i, arg), arg),
            .interactive_only => opts.interactive_only = true,
            .no_iframes => opts.no_iframes = true,
            .max_bytes => {
                opts.max_snapshot_bytes = try parseIntArg(usize, try nextValue(raw_args, &i, arg), arg);
                opts.max_bytes_set = true;
            },
            .scope => opts.scope = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .viewport_only => opts.viewport_only = true,
            .no_snap => opts.no_snap = true,
            .no_diff => opts.no_diff = true,
            .wait_ms => opts.wait_ms = try parseIntArg(u32, try nextValue(raw_args, &i, arg), arg),
            .uncheck => opts.uncheck = true,
            .delta_x => opts.delta_x = try parseIntArg(i32, try nextValue(raw_args, &i, arg), arg),
            .delta_y => opts.delta_y = try parseIntArg(i32, try nextValue(raw_args, &i, arg), arg),
            .x => opts.x = try parseIntArg(i32, try nextValue(raw_args, &i, arg), arg),
            .y => opts.y = try parseIntArg(i32, try nextValue(raw_args, &i, arg), arg),
            .wait_state => {
                const v = try nextValue(raw_args, &i, arg);
                try validateChoice(v, arg, &.{ "visible", "hidden", "attached", "detached" });
                opts.wait_state = try allocator.dupe(u8, v);
            },
            .wait_text => opts.wait_text = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .wait_fn => opts.wait_fn = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .network_idle => opts.network_idle = true,
            .idle_ms => opts.idle_ms = try parseIntArg(u32, try nextValue(raw_args, &i, arg), arg),
            .path => opts.path = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .full_page => opts.full_page = true,
            .base64 => opts.base64 = true,
            .shot_mode => opts.shot_mode = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .level => opts.level = try allocator.dupe(u8, try nextValue(raw_args, &i, arg)),
            .clear => opts.clear = true,
            .all => opts.all = true,
        }
    }

    session_store.validateSessionName(opts.session) catch return error.InvalidArgument;
    opts.positionals = pos.items;
    opts.headers = hdrs.items;
    opts.scope_hosts = scopes.items;
    opts.init_scripts = inits.items;
    try validateParsedOptions(&opts);
    return .{ .opts = opts };
}

fn validateParsedOptions(opts: *AtomicOptions) !void {
    const pos = opts.positionals;
    switch (opts.command) {
        .open, .goto => {
            if (opts.url == null and pos.len == 1) opts.url = pos[0] else if (opts.url != null and pos.len > 0) return error.InvalidArgument;
            if (opts.url == null or std.mem.trim(u8, opts.url.?, " \t\r\n").len == 0) return error.MissingArgument;
            if (pos.len > 1) return error.InvalidArgument;
        },
        .snap, .diff, .read, .tabs, .logs, .status => if (pos.len > 0) return error.InvalidArgument,
        .close => if (pos.len > 0 or (opts.all and opts.state_file != null)) return error.InvalidArgument,
        .click, .hover, .@"switch-tab", .eval => if (pos.len == 0) return error.MissingArgument else if (pos.len > 1) return error.InvalidArgument,
        .fill, .select => if (pos.len < 2) return error.MissingArgument else if (pos.len > 2) return error.InvalidArgument,
        .type, .press => if (pos.len == 0) return error.MissingArgument else if (pos.len > 2) return error.InvalidArgument,
        .check => {
            if (pos.len == 0) return error.MissingArgument;
            if (pos.len > 2) return error.InvalidArgument;
            if (pos.len == 2) {
                if (std.ascii.eqlIgnoreCase(pos[1], "false") or std.mem.eql(u8, pos[1], "0") or std.ascii.eqlIgnoreCase(pos[1], "off")) {
                    opts.uncheck = true;
                } else if (std.ascii.eqlIgnoreCase(pos[1], "true") or std.mem.eql(u8, pos[1], "1") or std.ascii.eqlIgnoreCase(pos[1], "on")) {
                    opts.uncheck = false;
                } else return error.InvalidArgument;
            }
        },
        .scroll => if (pos.len > 2) return error.InvalidArgument,
        .@"new-tab" => {
            if (opts.url == null and pos.len == 1) opts.url = pos[0] else if (opts.url != null and pos.len > 0) return error.InvalidArgument;
            if (pos.len > 1) return error.InvalidArgument;
        },
        .@"close-tab" => if (pos.len > 1) return error.InvalidArgument,
        .shot => {
            if (opts.path == null and pos.len == 1) opts.path = pos[0] else if (opts.path != null and pos.len > 0) return error.InvalidArgument;
            if (pos.len > 1) return error.InvalidArgument;
        },
        .wait => {
            const conds: usize = @as(usize, @intFromBool(pos.len > 0)) +
                @as(usize, @intFromBool(opts.wait_url != null)) +
                @as(usize, @intFromBool(opts.wait_text != null)) +
                @as(usize, @intFromBool(opts.wait_fn != null)) +
                @as(usize, @intFromBool(opts.network_idle));
            if (conds == 0) return error.MissingArgument;
            if (conds > 1 or pos.len > 1) return error.InvalidArgument;
        },
    }
}

pub fn run(allocator: Allocator, opts: AtomicOptions) u8 {
    const out = execute(allocator, opts, null);
    defer out.deinit(allocator);
    if (out.stderr.len > 0) {
        var stderr = std.Io.File.stderr().writerStreaming(lp.io, &.{});
        stderr.interface.writeAll(out.stderr) catch {};
        stderr.interface.flush() catch {};
    }
    if (out.stdout.len > 0) {
        var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
        stdout.interface.writeAll(out.stdout) catch {};
        stdout.interface.flush() catch {};
    }
    return out.exit_code;
}

const Ctx = struct {
    allocator: Allocator,
    arena: Allocator,
    opts: AtomicOptions,
    sdir_override: ?[]const u8,
    fail: ?CliOutput = null,

    fn failWith(self: *Ctx, kind: agent_script.ErrorKind, code: []const u8, msg: []const u8, warnings: []const []const u8) error{CliFail} {
        self.fail = makeFailure(self.allocator, self.opts.json, kind, code, msg, warnings);
        return error.CliFail;
    }

    fn ok(self: *Ctx, bytes: []const u8) !CliOutput {
        return .{ .stdout = try self.allocator.dupe(u8, bytes), .stderr = try self.allocator.dupe(u8, ""), .exit_code = 0 };
    }

    fn rpcObj(self: *Ctx, fd: std.posix.socket_t, id: u32, method: []const u8, params: []const u8, parse_numbers: bool, warnings: []const []const u8) !struct { obj: std.json.ObjectMap, raw: []const u8 } {
        const resp = try agent_exec.rpcCall(self.arena, fd, id, method, params);
        if (resp.err_msg) |msg| return self.failWith(agent_exec.rpcErrorKind(resp), "", msg, warnings);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.arena, resp.result_json, .{ .parse_numbers = parse_numbers });
        if (parsed != .object) return self.failWith(.permanent, "", "invalid RPC response", warnings);
        return .{ .obj = parsed.object, .raw = resp.result_json };
    }

    fn runScript(self: *Ctx, attached: agent_exec.AttachedSession, id: u32, script: []const u8, timeout_ms: u32, parse_numbers: bool, warnings: []const []const u8) !std.json.ObjectMap {
        const params = try stringifyAlloc(self.arena, .{
            .context_id = attached.context_id,
            .script = script,
            .timeout_ms = agent_script.resolveTimeoutMs(timeout_ms).value,
            .include_trace = false,
            .include_snapshot = false,
        });
        const obj = (try self.rpcObj(attached.fd, id, "Zenith.runScript", params, parse_numbers, warnings)).obj;
        if (!jsonBool(obj, "ok", false)) {
            const ek = agent_script.parseErrorKindStr(jsonStr(obj, "error_kind")) orelse .permanent;
            const em = jsonStr(obj, "error");
            return self.failWith(ek, "", if (em.len > 0) em else "script failed", warnings);
        }
        return obj;
    }

    fn fetchSnap(self: *Ctx, attached: agent_exec.AttachedSession, id: u32, warnings: []const []const u8) ![]const u8 {
        const obj = (try self.rpcObj(attached.fd, id, "Zenith.snapshot", try buildSnapshotParamsJson(self.arena, attached.context_id, self.opts), true, warnings)).obj;
        return jsonStr(obj, "content");
    }
};

pub fn execute(allocator: Allocator, opts: AtomicOptions, session_dir_override: ?[]const u8) CliOutput {
    var arena_inst = std.heap.ArenaAllocator.init(allocator);
    defer arena_inst.deinit();
    var ctx: Ctx = .{ .allocator = allocator, .arena = arena_inst.allocator(), .opts = opts, .sdir_override = session_dir_override };
    return executeInner(&ctx) catch |err| switch (err) {
        error.CliFail => ctx.fail.?,
        else => makeFailure(allocator, opts.json, .transient, "", @errorName(err), &.{}),
    };
}

fn executeInner(ctx: *Ctx) !CliOutput {
    switch (ctx.opts.command) {
        .status => return execStatus(ctx),
        .close => return execClose(ctx),
        .open, .goto => return execOpen(ctx),
        else => {},
    }
    const attached = switch (try agent_exec.ensureNamedSession(ctx.allocator, ctx.arena, ctx.sdir_override, ctx.opts.session, .{})) {
        .attached => |a| a,
        .rpc_error => |e| return ctx.failWith(e.kind, "", e.message, &.{}),
    };
    defer attached.close();
    return switch (ctx.opts.command) {
        .snap, .diff => execSnapOrDiff(ctx, attached),
        .read => execRead(ctx, attached),
        .click, .fill, .type, .press, .hover, .select, .check, .scroll => execAction(ctx, attached),
        .wait => execWait(ctx, attached),
        .tabs => execTabs(ctx, attached),
        .@"new-tab" => execNewTab(ctx, attached),
        .@"switch-tab" => execSwitchTab(ctx, attached),
        .@"close-tab" => execCloseTab(ctx, attached),
        .shot => execShot(ctx, attached),
        .logs => execLogs(ctx, attached),
        .eval => execEval(ctx, attached),
        else => unreachable,
    };
}

fn makeFailure(
    allocator: Allocator,
    json_mode: bool,
    kind: agent_script.ErrorKind,
    code: []const u8,
    message: []const u8,
    warnings: []const []const u8,
) CliOutput {
    if (json_mode) {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        if (writeFailureJson(&aw.writer, kind, code, message, warnings)) {
            if (aw.toOwnedSlice()) |slice| return .{ .stdout = slice, .stderr = allocator.dupe(u8, "") catch unreachable, .exit_code = 1 } else |_| {}
        } else |_| {}
        aw.deinit();
        return .{ .stdout = allocator.dupe(u8, "{\"ok\":false,\"error_kind\":\"permanent\",\"error\":\"internal error\"}\n") catch unreachable, .stderr = allocator.dupe(u8, "") catch unreachable, .exit_code = 1 };
    }
    var out_aw: std.Io.Writer.Allocating = .init(allocator);
    for (warnings) |w| out_aw.writer.print("warning: {s}\n", .{w}) catch {};
    return .{
        .stdout = out_aw.toOwnedSlice() catch (allocator.dupe(u8, "") catch unreachable),
        .stderr = std.fmt.allocPrint(allocator, "error: {s}\n", .{message}) catch (allocator.dupe(u8, "error: internal error\n") catch unreachable),
        .exit_code = 1,
    };
}

fn writeFailureJson(w: *std.Io.Writer, kind: agent_script.ErrorKind, code: []const u8, message: []const u8, warnings: []const []const u8) !void {
    var jws: std.json.Stringify = .{ .writer = w };
    try jws.beginObject();
    try writeJsonField(&jws, "ok", false);
    try writeJsonField(&jws, "error_kind", kind.asStr());
    if (code.len > 0) try writeJsonField(&jws, "error_code", SafeString.wrap(code));
    try writeJsonField(&jws, "error", SafeString.wrap(message));
    if (warnings.len > 0) {
        try jws.objectField("warnings");
        try writeWarningsArray(&jws, warnings);
    }
    try jws.endObject();
    try w.writeByte('\n');
}

fn writeWarningsArray(jws: *std.json.Stringify, warnings: []const []const u8) !void {
    try jws.beginArray();
    for (warnings) |w| try jws.write(SafeString.wrap(w));
    try jws.endArray();
}

fn writeJsonField(jws: *std.json.Stringify, key: []const u8, val: anytype) !void {
    try jws.objectField(key);
    try jws.write(val);
}

fn writeJsonArrayOrEmpty(jws: *std.json.Stringify, maybe_arr: ?std.json.Value) !void {
    if (maybe_arr) |val| {
        if (val == .array) {
            try jws.write(val);
            return;
        }
    }
    try jws.beginArray();
    try jws.endArray();
}

fn formatJsonObjWithOk(arena: Allocator, session: ?[]const u8, obj: std.json.ObjectMap, extra_key: ?[]const u8, extra_val: ?[]const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var jws: std.json.Stringify = .{ .writer = &aw.writer };
    try jws.beginObject();
    if (obj.get("ok") == null) try writeJsonField(&jws, "ok", true);
    if (session) |s| try writeJsonField(&jws, "session", SafeString.wrap(s));
    var it = obj.iterator();
    while (it.next()) |kv| try writeJsonField(&jws, kv.key_ptr.*, kv.value_ptr.*);
    if (extra_key) |k| if (extra_val) |v| try writeJsonField(&jws, k, SafeString.wrap(v));
    try jws.endObject();
    try aw.writer.writeByte('\n');
    return aw.written();
}

fn ensureNewline(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeAll(text);
    if (text.len == 0 or text[text.len - 1] != '\n') try w.writeByte('\n');
}

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    if (obj.get(key)) |v| if (v == .string) return v.string;
    return "";
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8, def: bool) bool {
    if (obj.get(key)) |v| if (v == .bool) return v.bool;
    return def;
}

fn jsonInt(obj: std.json.ObjectMap, key: []const u8, def: i64) i64 {
    if (obj.get(key)) |v| if (v == .integer) return v.integer;
    return def;
}

fn stringifyAlloc(arena: Allocator, value: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(value, .{}, &aw.writer);
    return aw.written();
}

fn buildSnapshotParamsJson(arena: Allocator, ctx_id: []const u8, opts: AtomicOptions) ![]u8 {
    return stringifyAlloc(arena, .{
        .context_id = ctx_id,
        .interactive_only = opts.interactive_only,
        .max_bytes = opts.max_snapshot_bytes,
        .include_iframes = !opts.no_iframes,
        .scope = opts.scope,
        .viewport_only = opts.viewport_only,
    });
}

fn execOpen(ctx: *Ctx) !CliOutput {
    const opts = ctx.opts;
    const arena = ctx.arena;
    const init_scripts = agent_exec.loadInitScripts(arena, opts.init_scripts) catch |err| return ctx.failWith(.permanent, "", @errorName(err), &.{});
    const rules_val = agent_exec.loadResponseRules(arena, opts.response_rules) catch |err| return ctx.failWith(.permanent, "", @errorName(err), &.{});
    const state_abs: ?[]const u8 = if (opts.state_file) |sf| (if (sf.len > 0) try agent_exec.resolvePathAgainstCwd(arena, sf) else null) else null;

    const attached = switch (try agent_exec.ensureNamedSession(ctx.allocator, arena, ctx.sdir_override, opts.session, .{
        .allow_private_ip = opts.allow_private_ip,
        .allow_mutating = opts.allow_mutating,
        .load_mode = opts.load_mode,
        .timezone = opts.timezone,
        .fingerprint_seed = opts.fingerprint_seed,
        .input_mode = opts.input_mode,
        .mobile = opts.mobile,
        .proxy = opts.proxy,
        .accept_language = opts.accept_language,
        .viewport = opts.viewport,
        .headers = opts.headers,
        .scope_hosts = opts.scope_hosts,
        .ignore_cert_errors = opts.ignore_cert_errors,
        .download_dir = opts.download_dir,
        .init_scripts = init_scripts,
        .response_rules = rules_val,
        .idle_timeout_ms = opts.idle_timeout_ms,
    })) {
        .attached => |a| a,
        .rpc_error => |e| return ctx.failWith(e.kind, "", e.message, &.{}),
    };
    defer attached.close();

    if (state_abs) |sf| if (agent_exec.fileExists(sf)) {
        _ = try ctx.rpcObj(attached.fd, 10, "Zenith.loadState", try agent_exec.buildStateFileParamsJson(arena, attached.context_id, sf), true, attached.warnings);
    };

    const timeout_ms = agent_script.resolveTimeoutMs(opts.timeout_ms orelse agent_script.DEFAULT_TIMEOUT_MS).value;
    const nav_params = try stringifyAlloc(arena, .{ .context_id = attached.context_id, .url = opts.url.?, .wait_mode = opts.wait_mode, .timeout_ms = timeout_ms, .max_html_bytes = @as(u32, 1) });
    const nav_obj = (try ctx.rpcObj(attached.fd, 11, "Zenith.navigate", nav_params, true, attached.warnings)).obj;
    if (!jsonBool(nav_obj, "ok", false)) return ctx.failWith(.transient, "navigate_failed", "navigation failed", attached.warnings);

    if (state_abs) |sf| _ = try ctx.rpcObj(attached.fd, 12, "Zenith.saveState", try agent_exec.buildStateFileParamsJson(arena, attached.context_id, sf), true, attached.warnings);

    var snap_text: ?[]const u8 = null;
    var md_text: ?[]const u8 = null;
    if (!opts.no_snap) {
        if (opts.read_mode) {
            md_text = jsonStr(try ctx.runScript(attached, 13, "return await page.markdown();", timeout_ms, true, attached.warnings), "result");
        } else snap_text = try ctx.fetchSnap(attached, 13, attached.warnings);
    }

    const final_url = jsonStr(nav_obj, "final_url");
    const status = jsonInt(nav_obj, "status", 0);
    var out: std.Io.Writer.Allocating = .init(arena);
    if (opts.json) {
        var jws: std.json.Stringify = .{ .writer = &out.writer };
        try jws.beginObject();
        try writeJsonField(&jws, "ok", true);
        try writeJsonField(&jws, "session", SafeString.wrap(opts.session));
        try writeJsonField(&jws, "url", SafeString.wrap(final_url));
        try writeJsonField(&jws, "title", SafeString.wrap(jsonStr(nav_obj, "title")));
        try writeJsonField(&jws, "status", status);
        if (snap_text) |st| try writeJsonField(&jws, "snapshot", SafeString.wrap(st));
        if (md_text) |mt| try writeJsonField(&jws, "markdown", SafeString.wrap(mt));
        try jws.objectField("warnings");
        try writeWarningsArray(&jws, attached.warnings);
        try jws.endObject();
        try out.writer.writeByte('\n');
    } else {
        for (attached.warnings) |w| try out.writer.print("warning: {s}\n", .{w});
        if (snap_text) |st| try ensureNewline(&out.writer, st) else if (md_text) |mt| try ensureNewline(&out.writer, mt) else try out.writer.print("{s} (status={d})\n", .{ final_url, status });
    }
    return ctx.ok(out.written());
}

fn execSnapOrDiff(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const method = if (ctx.opts.command == .snap) "Zenith.snapshot" else "Zenith.snapshotDiff";
    const obj = (try ctx.rpcObj(attached.fd, 10, method, try buildSnapshotParamsJson(ctx.arena, attached.context_id, ctx.opts), false, &.{})).obj;
    if (ctx.opts.json) return ctx.ok(try formatJsonObjWithOk(ctx.arena, ctx.opts.session, obj, null, null));
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const content = jsonStr(obj, "content");
    if (content.len == 0 and ctx.opts.command == .diff) try out.writer.writeAll("(no changes)\n") else try ensureNewline(&out.writer, content);
    return ctx.ok(out.written());
}

fn execRead(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const script = if (ctx.opts.max_bytes_set) try std.fmt.allocPrint(ctx.arena, "return await page.markdown({{ maxBytes: {d} }});", .{ctx.opts.max_snapshot_bytes}) else "return await page.markdown();";
    const md = jsonStr(try ctx.runScript(attached, 10, script, ctx.opts.timeout_ms orelse agent_script.DEFAULT_TIMEOUT_MS, true, &.{}), "result");
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    if (ctx.opts.json) {
        try out.writer.writeAll(try stringifyAlloc(ctx.arena, .{ .ok = true, .session = SafeString.wrap(ctx.opts.session), .markdown = SafeString.wrap(md) }));
        try out.writer.writeByte('\n');
    } else try ensureNewline(&out.writer, md);
    return ctx.ok(out.written());
}

fn isScrollKeyword(s: []const u8) bool {
    for ([_][]const u8{ "down", "up", "left", "right", "top", "bottom" }) |kw| if (std.ascii.eqlIgnoreCase(s, kw)) return true;
    return false;
}

fn execAction(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const opts = ctx.opts;
    const arena = ctx.arena;
    var action: []const u8 = opts.command.name();
    var target: []const u8 = "";
    var value: []const u8 = "";
    const dx = opts.delta_x;
    const dy = opts.delta_y;
    const sx = opts.x;
    const sy = opts.y;

    switch (opts.command) {
        .click, .hover => target = opts.positionals[0],
        .fill, .select => {
            target = opts.positionals[0];
            value = opts.positionals[1];
        },
        .type, .press => if (opts.positionals.len == 1) {
            value = opts.positionals[0];
        } else {
            target = opts.positionals[0];
            value = opts.positionals[1];
        },
        .check => {
            target = opts.positionals[0];
            action = if (opts.uncheck) "uncheck" else "check";
        },
        .scroll => {
            const has_coords = dx != null or dy != null or sx != null or sy != null;
            if (opts.positionals.len == 0) {
                if (!has_coords) value = "down";
            } else if (opts.positionals.len == 1) {
                const p0 = opts.positionals[0];
                if (isScrollKeyword(p0)) value = p0 else if (!has_coords) {
                    action = "scroll_into_view";
                    target = p0;
                } else target = p0;
            } else {
                target = opts.positionals[0];
                value = opts.positionals[1];
            }
        },
        else => unreachable,
    }

    var req_aw: std.Io.Writer.Allocating = .init(arena);
    var req_jws: std.json.Stringify = .{ .writer = &req_aw.writer };
    try req_jws.beginObject();
    try writeJsonField(&req_jws, "context_id", attached.context_id);
    try writeJsonField(&req_jws, "action", action);
    if (target.len > 0) try writeJsonField(&req_jws, "target", target);
    if (value.len > 0 or opts.command == .fill) try writeJsonField(&req_jws, "value", value);
    try writeJsonField(&req_jws, "wait_ms", opts.wait_ms);
    try writeJsonField(&req_jws, "auto_wait_ms", opts.timeout_ms orelse @as(u32, 3000));
    if (sx) |v| try writeJsonField(&req_jws, "x", v);
    if (sy) |v| try writeJsonField(&req_jws, "y", v);
    if (dx) |v| try writeJsonField(&req_jws, "delta_x", v);
    if (dy) |v| try writeJsonField(&req_jws, "delta_y", v);
    try req_jws.endObject();

    const act_obj = (try ctx.rpcObj(attached.fd, 10, "Zenith.dispatchAction", req_aw.written(), true, &.{})).obj;
    if (!jsonBool(act_obj, "ok", false)) {
        const ek = agent_script.parseErrorKindStr(jsonStr(act_obj, "error_kind")) orelse .permanent;
        const em = jsonStr(act_obj, "error");
        return ctx.failWith(ek, jsonStr(act_obj, "error_code"), if (em.len > 0) em else "action failed", &.{});
    }

    const diff_obj: ?std.json.ObjectMap = if (!opts.no_diff and !opts.no_snap)
        (try ctx.rpcObj(attached.fd, 11, "Zenith.snapshotDiff", try buildSnapshotParamsJson(arena, attached.context_id, opts), true, &.{})).obj
    else
        null;

    var out: std.Io.Writer.Allocating = .init(arena);
    if (opts.json) {
        var jws: std.json.Stringify = .{ .writer = &out.writer };
        try jws.beginObject();
        try writeJsonField(&jws, "ok", true);
        try writeJsonField(&jws, "action", action);
        try writeJsonField(&jws, "before_url", SafeString.wrap(jsonStr(act_obj, "before_url")));
        try writeJsonField(&jws, "after_url", SafeString.wrap(jsonStr(act_obj, "after_url")));
        if (act_obj.get("scroll_x")) |v| try writeJsonField(&jws, "scroll_x", v);
        if (act_obj.get("scroll_y")) |v| try writeJsonField(&jws, "scroll_y", v);
        if (diff_obj) |d| {
            try writeJsonField(&jws, "fallback_full", jsonBool(d, "fallback_full", false));
            try writeJsonField(&jws, "added", jsonInt(d, "added", 0));
            try writeJsonField(&jws, "changed", jsonInt(d, "changed", 0));
            try writeJsonField(&jws, "removed", jsonInt(d, "removed", 0));
            try writeJsonField(&jws, "content", SafeString.wrap(jsonStr(d, "content")));
        }
        try jws.endObject();
        try out.writer.writeByte('\n');
    } else if (diff_obj) |d| {
        const content = jsonStr(d, "content");
        if (content.len == 0) try out.writer.writeAll("(no changes)\n") else try ensureNewline(&out.writer, content);
    } else try out.writer.writeAll("ok\n");
    return ctx.ok(out.written());
}

fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn execWait(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const opts = ctx.opts;
    const arena = ctx.arena;
    const wait_timeout = agent_script.resolveTimeoutMs(opts.timeout_ms orelse agent_script.DEFAULT_TIMEOUT_MS).value;
    var script_timeout = @min(wait_timeout +| 2000, agent_script.MAX_TIMEOUT_MS);
    const script: []const u8 = if (opts.wait_url) |pat|
        try std.fmt.allocPrint(arena, "return await page.waitForURL({f}, {{ timeoutMs: {d} }});", .{ std.json.fmt(pat, .{}), wait_timeout })
    else if (opts.wait_text) |txt| blk: {
        const loc = try std.fmt.allocPrint(arena, "loc=text:{f} >> nth=0", .{std.json.fmt(txt, .{})});
        break :blk try std.fmt.allocPrint(arena, "return await page.waitFor({f}, {{ state: {f}, timeoutMs: {d} }});", .{ std.json.fmt(loc, .{}), std.json.fmt(opts.wait_state, .{}), wait_timeout });
    } else if (opts.wait_fn) |expr|
        try std.fmt.allocPrint(arena, "return await page.waitForFunction({f}, {{ timeoutMs: {d} }});", .{ std.json.fmt(expr, .{}), wait_timeout })
    else if (opts.network_idle)
        try std.fmt.allocPrint(arena, "return await page.waitForNetworkIdle({{ idleMs: {d}, timeoutMs: {d} }});", .{ opts.idle_ms, wait_timeout })
    else blk: {
        const arg = opts.positionals[0];
        if (isAllDigits(arg)) {
            const ms = std.fmt.parseInt(u32, arg, 10) catch return ctx.failWith(.permanent, "invalid_params", "invalid wait milliseconds", &.{});
            if (ms > agent_script.MAX_WAIT_FOR_MS) return ctx.failWith(.permanent, "invalid_params", "wait ms exceeds 120000ms limit", &.{});
            script_timeout = @min(@max(script_timeout, ms +| 5000), agent_script.MAX_TIMEOUT_MS);
            break :blk try std.fmt.allocPrint(arena, "return await page.waitFor({d});", .{ms});
        }
        break :blk try std.fmt.allocPrint(arena, "return await page.waitFor({f}, {{ state: {f}, timeoutMs: {d} }});", .{ std.json.fmt(arg, .{}), std.json.fmt(opts.wait_state, .{}), wait_timeout });
    };

    const obj = try ctx.runScript(attached, 10, script, script_timeout, false, &.{});
    var out: std.Io.Writer.Allocating = .init(arena);
    if (opts.json) {
        try out.writer.writeAll(try stringifyAlloc(arena, .{ .ok = true, .result = obj.get("result") orelse std.json.Value.null }));
        try out.writer.writeByte('\n');
    } else try out.writer.writeAll("ok\n");
    return ctx.ok(out.written());
}

fn execTabs(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const obj = (try ctx.rpcObj(attached.fd, 10, "Zenith.pages", try stringifyAlloc(ctx.arena, .{ .context_id = attached.context_id }), true, &.{})).obj;
    if (ctx.opts.json) return ctx.ok(try formatJsonObjWithOk(ctx.arena, ctx.opts.session, obj, null, null));
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    if (obj.get("pages")) |pv| if (pv == .array) for (pv.array.items) |item| {
        if (item != .object) continue;
        try out.writer.print("{s} {s}{s}  {s}  {s}\n", .{
            if (jsonBool(item.object, "is_active", false)) "*" else " ",
            jsonStr(item.object, "id"),
            if (jsonBool(item.object, "is_popup", false)) " [popup]" else "",
            jsonStr(item.object, "url"),
            jsonStr(item.object, "title"),
        });
    };
    return ctx.ok(out.written());
}

fn finishTabChange(ctx: *Ctx, attached: agent_exec.AttachedSession, obj: std.json.ObjectMap, want_snap: bool) !CliOutput {
    const snap_text: ?[]const u8 = if (want_snap) try ctx.fetchSnap(attached, 11, &.{}) else null;
    if (ctx.opts.json) return ctx.ok(try formatJsonObjWithOk(ctx.arena, null, obj, "snapshot", snap_text));
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    if (snap_text) |st| {
        try out.writer.print("tab: {s}\n", .{jsonStr(obj, "id")});
        try ensureNewline(&out.writer, st);
    } else try out.writer.print("tab: {s} {s}\n", .{ jsonStr(obj, "id"), jsonStr(obj, "url") });
    return ctx.ok(out.written());
}

fn execNewTab(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const params = try stringifyAlloc(ctx.arena, .{ .context_id = attached.context_id, .url = ctx.opts.url, .wait_mode = ctx.opts.wait_mode, .timeout_ms = agent_script.resolveTimeoutMs(ctx.opts.timeout_ms orelse agent_script.DEFAULT_TIMEOUT_MS).value });
    const obj = (try ctx.rpcObj(attached.fd, 10, "Zenith.newPage", params, true, &.{})).obj;
    if (!jsonBool(obj, "ok", false)) return ctx.failWith(.transient, jsonStr(obj, "error_code"), jsonStr(obj, "error"), &.{});
    return finishTabChange(ctx, attached, obj, ctx.opts.url != null and !ctx.opts.no_snap);
}

fn execSwitchTab(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const obj = (try ctx.rpcObj(attached.fd, 10, "Zenith.switchPage", try stringifyAlloc(ctx.arena, .{ .context_id = attached.context_id, .page_id = ctx.opts.positionals[0] }), true, &.{})).obj;
    if (!jsonBool(obj, "ok", false)) return ctx.failWith(.permanent, jsonStr(obj, "error_code"), jsonStr(obj, "error"), &.{});
    return finishTabChange(ctx, attached, obj, !ctx.opts.no_snap);
}

fn execCloseTab(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const params = if (ctx.opts.positionals.len == 1) try stringifyAlloc(ctx.arena, .{ .context_id = attached.context_id, .page_id = ctx.opts.positionals[0] }) else try stringifyAlloc(ctx.arena, .{ .context_id = attached.context_id });
    const res = try ctx.rpcObj(attached.fd, 10, "Zenith.closePage", params, true, &.{});
    if (!jsonBool(res.obj, "ok", false)) return ctx.failWith(.permanent, jsonStr(res.obj, "error_code"), jsonStr(res.obj, "error"), &.{});
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    if (ctx.opts.json) {
        try out.writer.writeAll(res.raw);
        try out.writer.writeByte('\n');
    } else try out.writer.print("closed {s} (active: {s})\n", .{ jsonStr(res.obj, "closed_id"), jsonStr(res.obj, "active_id") });
    return ctx.ok(out.written());
}

fn execShot(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const opts = ctx.opts;
    const abs_path: ?[]const u8 = if (opts.path) |p| (if (p.len > 0) try agent_exec.resolvePathAgainstCwd(ctx.arena, p) else null) else null;
    const shot_opts = try stringifyAlloc(ctx.arena, .{ .path = abs_path, .full_page = opts.full_page, .mode = opts.shot_mode, .base64 = opts.base64 or abs_path == null });
    const script = try std.fmt.allocPrint(ctx.arena, "return await page.screenshot({s});", .{shot_opts});
    const obj = try ctx.runScript(attached, 10, script, opts.timeout_ms orelse agent_script.DEFAULT_TIMEOUT_MS, true, &.{});
    const res = obj.get("result") orelse return ctx.failWith(.permanent, "", "missing screenshot result", &.{});
    if (res != .object) return ctx.failWith(.permanent, "", "invalid screenshot result", &.{});
    if (opts.json) return ctx.ok(try formatJsonObjWithOk(ctx.arena, null, res.object, null, null));
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const path_out = jsonStr(res.object, "path");
    if (opts.base64 or path_out.len == 0) try ensureNewline(&out.writer, jsonStr(res.object, "base64")) else try out.writer.print("{s} ({d} bytes)\n", .{ path_out, jsonInt(res.object, "byte_length", 0) });
    return ctx.ok(out.written());
}

fn execLogs(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const obj = (try ctx.rpcObj(attached.fd, 10, "Zenith.consoleLogs", try stringifyAlloc(ctx.arena, .{ .context_id = attached.context_id, .clear = ctx.opts.clear, .level = ctx.opts.level }), true, &.{})).obj;
    if (ctx.opts.json) return ctx.ok(try formatJsonObjWithOk(ctx.arena, ctx.opts.session, obj, null, null));
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    var count: usize = 0;
    if (obj.get("entries")) |ev| if (ev == .array) for (ev.array.items) |item| {
        if (item != .object) continue;
        count += 1;
        const url = jsonStr(item.object, "url");
        if (url.len > 0) try out.writer.print("[{s}] {s} ({s}:{d})\n", .{ jsonStr(item.object, "level"), jsonStr(item.object, "text"), url, jsonInt(item.object, "line", 0) }) else try out.writer.print("[{s}] {s}\n", .{ jsonStr(item.object, "level"), jsonStr(item.object, "text") });
    };
    if (count == 0) try out.writer.writeAll("(no console logs)\n");
    return ctx.ok(out.written());
}

fn execEval(ctx: *Ctx, attached: agent_exec.AttachedSession) !CliOutput {
    const params = try stringifyAlloc(ctx.arena, .{ .context_id = attached.context_id, .expression = ctx.opts.positionals[0], .timeout_ms = agent_script.resolveTimeoutMs(ctx.opts.timeout_ms orelse @as(u32, 5000)).value });
    const obj = (try ctx.rpcObj(attached.fd, 10, "Zenith.eval", params, false, &.{})).obj;
    if (!jsonBool(obj, "ok", false)) {
        const em = jsonStr(obj, "error");
        return ctx.failWith(.permanent, "", if (em.len > 0) em else "eval failed", &.{});
    }
    const val = obj.get("value") orelse std.json.Value.null;
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    if (ctx.opts.json) {
        try out.writer.writeAll(try stringifyAlloc(ctx.arena, .{ .ok = true, .value = val }));
        try out.writer.writeByte('\n');
    } else if (val == .string) try ensureNewline(&out.writer, val.string) else {
        try std.json.Stringify.value(val, .{}, &out.writer);
        try out.writer.writeByte('\n');
    }
    return ctx.ok(out.written());
}

const SessionProbe = struct {
    alive: bool = false,
    url: []const u8 = "",
    tabs: ?std.json.Value = null,
    tab_count: usize = 0,
};

fn probeSession(arena: Allocator, meta: session_store.SessionMetadata) SessionProbe {
    if (meta.socket_path.len == 0 or std.mem.findScalar(u8, meta.socket_path, 0) != null) return .{};
    const sock_z = arena.dupeSentinel(u8, meta.socket_path, 0) catch return .{};
    const fd = agent_exec.connectUnix(sock_z) catch return .{};
    defer sys_net.close(fd);
    session_store.setSocketTimeoutMs(fd, 2000);
    const hr = agent_exec.rpcCall(arena, fd, 1, "Zenith.health", "{}") catch return .{};
    if (hr.err_msg != null) return .{};
    var res: SessionProbe = .{ .alive = true };
    if (meta.context_id.len == 0) return res;
    const pr = agent_exec.rpcCall(arena, fd, 2, "Zenith.pages", stringifyAlloc(arena, .{ .context_id = meta.context_id }) catch return res) catch return res;
    if (pr.err_msg != null) return res;
    const pv = std.json.parseFromSliceLeaky(std.json.Value, arena, pr.result_json, .{}) catch return res;
    if (pv == .object) if (pv.object.get("pages")) |pages_val| if (pages_val == .array) {
        res.tabs = pages_val;
        res.tab_count = pages_val.array.items.len;
        for (pages_val.array.items) |item| if (item == .object and (res.url.len == 0 or jsonBool(item.object, "is_active", false))) {
            res.url = jsonStr(item.object, "url");
        };
    };
    return res;
}

fn writeSessionStatusFields(jws: *std.json.Stringify, meta: session_store.SessionMetadata, p: SessionProbe) !void {
    try writeJsonField(jws, "alive", p.alive);
    try writeJsonField(jws, "pid", meta.pid);
    try writeJsonField(jws, "socket", SafeString.wrap(meta.socket_path));
    try writeJsonField(jws, "context_id", SafeString.wrap(meta.context_id));
    try writeJsonField(jws, "url", SafeString.wrap(p.url));
    try jws.objectField("tabs");
    try writeJsonArrayOrEmpty(jws, p.tabs);
}

fn execStatus(ctx: *Ctx) !CliOutput {
    const opts = ctx.opts;
    const arena = ctx.arena;
    const sdir = try agent_exec.resolveEffectiveSessionDir(arena, ctx.sdir_override);
    var out: std.Io.Writer.Allocating = .init(arena);

    if (opts.all) {
        const items = try session_store.listSessionMetadata(ctx.allocator, sdir);
        defer {
            for (items) |item| item.deinit(ctx.allocator);
            ctx.allocator.free(items);
        }
        if (opts.json) {
            var jws: std.json.Stringify = .{ .writer = &out.writer };
            try jws.beginObject();
            try writeJsonField(&jws, "ok", true);
            try jws.objectField("sessions");
            try jws.beginArray();
            for (items) |meta| {
                try jws.beginObject();
                try writeJsonField(&jws, "name", SafeString.wrap(meta.name));
                try writeSessionStatusFields(&jws, meta, probeSession(arena, meta));
                try jws.endObject();
            }
            try jws.endArray();
            try jws.endObject();
            try out.writer.writeByte('\n');
        } else if (items.len == 0) {
            try out.writer.writeAll("no active sessions\n");
        } else for (items) |meta| {
            const p = probeSession(arena, meta);
            try out.writer.print("{s}  {s}  pid={d}  context_id={s}  tabs={d}  {s}\n", .{ meta.name, if (p.alive) "alive" else "not running", meta.pid, meta.context_id, p.tab_count, p.url });
        }
        return ctx.ok(out.written());
    }

    if (session_store.readSessionMetadata(arena, sdir, opts.session) catch null) |meta| {
        const p = probeSession(arena, meta);
        if (p.alive) {
            if (opts.json) {
                var jws: std.json.Stringify = .{ .writer = &out.writer };
                try jws.beginObject();
                try writeJsonField(&jws, "ok", true);
                try writeJsonField(&jws, "session", SafeString.wrap(meta.name));
                try writeSessionStatusFields(&jws, meta, p);
                try jws.endObject();
                try out.writer.writeByte('\n');
            } else try out.writer.print("session '{s}': alive (pid={d}, context_id={s}, tabs={d})\nurl: {s}\n", .{ meta.name, meta.pid, meta.context_id, p.tab_count, p.url });
            return ctx.ok(out.written());
        }
    }

    if (opts.json) {
        try out.writer.writeAll(try stringifyAlloc(arena, .{ .ok = true, .session = SafeString.wrap(opts.session), .alive = false, .status = "not running" }));
        try out.writer.writeByte('\n');
    } else try out.writer.print("session '{s}': not running\n", .{opts.session});
    return ctx.ok(out.written());
}

fn execClose(ctx: *Ctx) !CliOutput {
    const opts = ctx.opts;
    const arena = ctx.arena;
    const sdir = try agent_exec.resolveEffectiveSessionDir(arena, ctx.sdir_override);
    var out: std.Io.Writer.Allocating = .init(arena);

    if (opts.all) {
        const items = try session_store.listSessionMetadata(ctx.allocator, sdir);
        defer {
            for (items) |item| item.deinit(ctx.allocator);
            ctx.allocator.free(items);
        }
        const names = try arena.alloc(SafeString, items.len);
        for (items, 0..) |meta, idx| {
            ctx.allocator.free(try agent_exec.runCloseSession(ctx.allocator, arena, ctx.sdir_override, meta.name));
            names[idx] = SafeString.wrap(meta.name);
        }
        if (opts.json) {
            try out.writer.writeAll(try stringifyAlloc(arena, .{ .ok = true, .closed_sessions = names }));
            try out.writer.writeByte('\n');
        } else try out.writer.print("closed {d} session(s)\n", .{items.len});
        return ctx.ok(out.written());
    }

    if (opts.state_file) |sf| if (sf.len > 0) {
        const abs_sf = try agent_exec.resolvePathAgainstCwd(arena, sf);
        if (session_store.readSessionMetadata(arena, sdir, opts.session) catch null) |meta| {
            if (meta.context_id.len > 0 and meta.socket_path.len > 0 and std.mem.findScalar(u8, meta.socket_path, 0) == null) {
                const sock_z = try arena.dupeSentinel(u8, meta.socket_path, 0);
                if (agent_exec.connectUnix(sock_z)) |fd| {
                    defer sys_net.close(fd);
                    _ = try ctx.rpcObj(fd, 1, "Zenith.saveState", try agent_exec.buildStateFileParamsJson(arena, meta.context_id, abs_sf), true, &.{});
                } else |_| {}
            }
        }
    };

    const close_json = try agent_exec.runCloseSession(ctx.allocator, arena, ctx.sdir_override, opts.session);
    defer ctx.allocator.free(close_json);
    if (opts.json) {
        try out.writer.writeAll(close_json);
        try out.writer.writeByte('\n');
    } else {
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, close_json, .{});
        if (parsed == .object and jsonBool(parsed.object, "closed", false)) {
            try out.writer.print("closed session '{s}'\n", .{opts.session});
        } else try out.writer.print("session '{s}': not running\n", .{opts.session});
    }
    return ctx.ok(out.written());
}

const std = @import("std");
const lp = @import("lightpanda");

const upstream_cli = @import("../cli.zig");
const string = @import("../string.zig");
const UpstreamHelp = @import("../help.zon");
const agent_cli = @import("agent_cli.zig");
const agent_exec = @import("agent_exec.zig");
const agent_script = @import("agent_script.zig");
const human_input = @import("human_input.zig");
const rpc_server = @import("rpc_server.zig");
const session_store = @import("session_store.zig");
const timezone_mod = @import("timezone.zig");

const log = lp.log;
const Allocator = std.mem.Allocator;

fn zenithLogDefaults() void {
    log.opts.format = .logfmt;
}

pub const Viewport = struct {
    width: u32,
    height: u32,
};

pub const HeaderEntry = struct {
    name: []const u8,
    value: []const u8,
};

pub fn parseViewport(raw: []const u8) error{InvalidArgument}!Viewport {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const sep = std.mem.findAny(u8, trimmed, "xX") orelse return error.InvalidArgument;
    const w_str = trimmed[0..sep];
    const h_str = trimmed[sep + 1 ..];
    if (w_str.len == 0 or h_str.len == 0) return error.InvalidArgument;
    for (w_str) |c| if (!std.ascii.isDigit(c)) return error.InvalidArgument;
    for (h_str) |c| if (!std.ascii.isDigit(c)) return error.InvalidArgument;
    const w = std.fmt.parseInt(u32, w_str, 10) catch return error.InvalidArgument;
    const h = std.fmt.parseInt(u32, h_str, 10) catch return error.InvalidArgument;
    if (w == 0 or h == 0) return error.InvalidArgument;
    return .{ .width = w, .height = h };
}

pub fn parseHeader(raw: []const u8) error{InvalidArgument}!HeaderEntry {
    if (std.mem.findAny(u8, raw, "\r\n\x00") != null) return error.InvalidArgument;
    const colon = std.mem.findScalar(u8, raw, ':') orelse return error.InvalidArgument;
    const name = std.mem.trim(u8, raw[0..colon], " \t");
    const value = std.mem.trim(u8, raw[colon + 1 ..], " \t");
    if (name.len == 0) return error.InvalidArgument;
    return .{ .name = name, .value = value };
}

pub fn parseBoolLiteral(raw: []const u8) error{InvalidArgument}!bool {
    if (std.ascii.eqlIgnoreCase(raw, "true")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "false")) return false;
    return error.InvalidArgument;
}

fn parseViewportOption(_: Allocator, args: *std.process.Args.Iterator, target: *?Viewport) !void {
    const str = args.next() orelse return error.MissingArgument;
    target.* = parseViewport(str) catch {
        log.fatal(.app, "invalid argument", .{
            .arg = "--viewport",
            .value = str,
            .hint = "expected <WIDTH>x<HEIGHT> with positive integers",
        });
        return error.InvalidArgument;
    };
}

fn parseHeaderOption(allocator: Allocator, args: *std.process.Args.Iterator, target: *std.ArrayList(HeaderEntry)) !void {
    const str = args.next() orelse return error.MissingArgument;
    const parsed = parseHeader(str) catch {
        log.fatal(.app, "invalid argument", .{
            .arg = "--header",
            .value = str,
            .hint = "expected 'Name: Value' without CR/LF/NUL",
        });
        return error.InvalidArgument;
    };
    try target.append(allocator, .{
        .name = try allocator.dupe(u8, parsed.name),
        .value = try allocator.dupe(u8, parsed.value),
    });
}

pub const CertErrorsOpt = enum {
    unset,
    ignore,
    enforce,

    pub fn asOptionalBool(self: CertErrorsOpt) ?bool {
        return switch (self) {
            .unset => null,
            .ignore => true,
            .enforce => false,
        };
    }
};

fn setCertErrorsIgnore(_: Allocator, _: *std.process.Args.Iterator, target: *CertErrorsOpt) !void {
    target.* = .ignore;
}

fn setCertErrorsEnforce(_: Allocator, _: *std.process.Args.Iterator, target: *CertErrorsOpt) !void {
    target.* = .enforce;
}

const command_specs = .{
    .{
        .name = "zenith-rpc",
        .before_parse = zenithLogDefaults,
        .options = .{
            .{ .name = "unix_socket", .type = ?[:0]const u8, .path = true },
            .{ .name = "max_contexts", .type = u32, .default = 4 },
            .{ .name = "idle_timeout_ms", .type = u64, .default = 0 },
            .{ .name = "check", .type = bool },
        },
        .shared_options = lp.Config.CommonOptions,
    },
    .{
        .name = "agent-exec",
        .before_parse = zenithLogDefaults,
        .options = .{
            .{ .name = "url", .type = ?[]const u8 },
            .{ .name = "eval", .short = 'e', .type = ?[]const u8 },
            .{ .name = "file", .short = 'f', .type = ?[:0]const u8, .path = true },
            .{ .name = "timeout_ms", .type = u32, .default = agent_script.DEFAULT_TIMEOUT_MS },
            .{ .name = "allow_private_ip", .type = bool },
            .{ .name = "read_only", .field_name = "allow_mutating", .type = bool, .default = true },
            .{ .name = "load_mode", .type = ?[]const u8 },
            .{ .name = "fingerprint_seed", .type = u64, .default = 0 },
            .{ .name = "input_mode", .type = ?[]const u8 },
            .{ .name = "full_output", .type = bool },
            .{ .name = "no_snapshot", .type = bool },
            .{ .name = "viewport", .type = .{ .cli = ?[]const u8, .memory = ?Viewport }, .validator = parseViewportOption },
            .{ .name = "accept_language", .type = ?[]const u8 },
            .{ .name = "header", .type = .{ .cli = []const u8, .memory = HeaderEntry }, .multiple = true, .validator = parseHeaderOption },
            .{ .name = "scope_host", .type = []const u8, .multiple = true },
            .{
                .name = "ignore_cert_errors",
                .type = .{ .cli = bool, .memory = CertErrorsOpt },
                .default = CertErrorsOpt.unset,
                .validator = setCertErrorsIgnore,
                .variants = .{
                    .{ .name = "no_ignore_cert_errors", .validator = setCertErrorsEnforce },
                },
            },
            .{ .name = "proxy", .type = ?[]const u8 },
            .{ .name = "unix_socket", .type = ?[:0]const u8, .path = true },
            .{ .name = "context_id", .type = ?[]const u8 },
            .{ .name = "session", .type = ?[]const u8 },
            .{ .name = "list_sessions", .type = bool },
            .{ .name = "close_session", .type = ?[]const u8 },
            .{ .name = "idle_timeout_ms", .type = u64, .default = session_store.DEFAULT_IDLE_TIMEOUT_MS },
            .{ .name = "state_file", .type = ?[:0]const u8, .path = true },
            .{ .name = "interactive_only", .type = bool },
            .{ .name = "no_iframes", .type = bool },
            .{ .name = "max_snapshot_bytes", .type = usize, .default = 65536 },
            .{ .name = "mobile", .type = bool },
            .{ .name = "init_script", .type = [:0]const u8, .multiple = true, .path = true },
            .{ .name = "response_rules", .type = ?[:0]const u8, .path = true },
            .{ .name = "download_dir", .type = ?[:0]const u8, .path = true },
        },
        .shared_options = lp.Config.CommonOptions,
    },
};

const Commands = upstream_cli.Builder(command_specs);

pub const CommandTag = enum {
    @"zenith-rpc",
    @"agent-exec",
};

pub const ZenithRpc = @FieldType(Commands.Union, "zenith-rpc");
pub const AgentExec = @FieldType(Commands.Union, "agent-exec");

pub const ParsedCommand = union(enum) {
    @"zenith-rpc": ZenithRpc,
    @"agent-exec": AgentExec,
    atomic: agent_cli.AtomicOptions,
    help: CommandTag,
    atomic_help: agent_cli.Command,
};

pub const Parsed = struct {
    exec_name: []const u8,
    command: ParsedCommand,
};

const zenith_rpc_help =
    \\usage: {0s} zenith-rpc --unix-socket <PATH> [OPTIONS] [COMMON_OPTIONS]
    \\
    \\Starts the Zenith Unix domain socket NDJSON JSON-RPC 2.0 server.
    \\
    \\options:
    \\  --check
    \\          Verify runtime capabilities and print JSON version metadata, then exit.
    \\  --idle-timeout-ms <INT>
    \\          Auto-exit after this many milliseconds with no active RPC requests (0 disables).
    \\          Defaults to 0.
    \\  --max-contexts <INT>
    \\          Maximum number of concurrent isolated browser contexts.
    \\          Defaults to 4.
    \\  --unix-socket <PATH>
    \\          Listen on this absolute Unix-domain socket path (mode 0600).
;

const agent_exec_help =
    \\usage: {0s} agent-exec [OPTIONS] [COMMON_OPTIONS]
    \\
    \\Executes a Zenith batch JavaScript agent script (from -e, -f, or stdin)
    \\and outputs a compact single-line JSON ScriptExecOutcome to stdout.
    \\
    \\options:
    \\  --accept-language <VAL>
    \\          Override the Accept-Language header for this context.
    \\  --allow-private-ip
    \\          Allow connections to loopback and RFC1918 private IPs.
    \\  --close-session <NAME>
    \\          Close a named persistent session, dispose its context, and stop its daemon.
    \\  --context-id <ID>
    \\          Reuse an existing zenith-rpc context ID (requires --unix-socket).
    \\  --download-dir <PATH>
    \\          Directory where file downloads are saved (enables download capture).
    \\  -e, --eval <SCRIPT>
    \\          Inline JavaScript batch script to execute.
    \\  -f, --file <PATH>
    \\          Path to a JavaScript batch script file.
    \\  --fingerprint-seed <UINT64>
    \\          Deterministic fingerprint seed (0 uses default profile).
    \\  --full-output
    \\          Include full trace arrays (captured_requests, cookies, storage, sink_hits, csp, ws_frames).
    \\  --header <K:V>
    \\          Extra HTTP request header for this context (repeatable).
    \\  --idle-timeout-ms <INT>
    \\          Idle auto-exit timeout in milliseconds for --session daemons. Defaults to 900000 (15 min).
    \\  --ignore-cert-errors, --no-ignore-cert-errors
    \\          Ignore or enforce TLS certificate errors (also accepts --ignore-cert-errors=true|false). Defaults to true.
    \\  --init-script <PATH>
    \\          JavaScript file evaluated before page scripts in every frame (repeatable, <= 256 KiB total).
    \\  --input-mode <MODE>
    \\          Input pacing mode: auto, fast, or human. Defaults to auto.
    \\  --interactive-only
    \\          Emit only interactive nodes in default snapshots.
    \\  --list-sessions
    \\          List active named persistent sessions as JSON and exit.
    \\  --load-mode <MODE>
    \\          Resource loading mode: crawl, verify, or full. Defaults to full.
    \\  --max-snapshot-bytes <INT>
    \\          Maximum byte budget for compact semantic snapshots.
    \\  --mobile
    \\          Emulate a mobile Chrome device profile.
    \\  --no-iframes
    \\          Exclude child iframe subtrees from compact semantic snapshots.
    \\  --no-snapshot
    \\          Skip capturing the trailing snapshot in ScriptExecOutcome.
    \\  --proxy <URL>
    \\          Upstream HTTP/SOCKS proxy URL for this context.
    \\  --read-only
    \\          Block non-safe HTTP methods (POST/PUT/DELETE/PATCH/PROPFIND) and WebSocket.send() frames.
    \\  --response-rules <PATH>
    \\          Path to a JSON array file defining stub/patch_json response rules.
    \\  --scope-host <HOST>
    \\          Restrict outbound requests to matching host/subdomains (repeatable).
    \\  --session <NAME>
    \\          Attach to or spawn a named persistent background session.
    \\  --state-file <PATH>
    \\          Load cookies/storage JSON before running and atomically save after.
    \\  --timeout-ms <INT>
    \\          Script execution timeout in milliseconds (100-600000). Defaults to 30000.
    \\  --unix-socket <PATH>
    \\          Connect to an existing zenith-rpc Unix domain socket.
    \\  --url <URL>
    \\          Initial URL to navigate to before running the batch script.
    \\  --viewport <WxH>
    \\          Initial viewport dimensions in pixels (e.g. 1280x720).
;

/// Intercepts `zenith-rpc`, `agent-exec`, and `help <zenith-rpc|agent-exec>` before
/// upstream `Config.parseArgs`. Returns `false` when `proc_args` is for an upstream command.
pub fn run(
    allocator: Allocator,
    main_arena: Allocator,
    proc_args: std.process.Args,
    comptime SigHandler: type,
) !bool {
    const maybe_parsed = parseArgs(main_arena, proc_args) catch |err| switch (err) {
        error.UnknownOption,
        error.InvalidArgument,
        error.MissingArgument,
        => std.process.exit(1),
        else => return err,
    };
    const parsed = maybe_parsed orelse return false;

    switch (parsed.command) {
        .help => |tag| {
            const text = try formatHelp(main_arena, parsed.exec_name, tag);
            defer main_arena.free(text);
            var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
            stdout.interface.writeAll(text) catch {};
            stdout.interface.flush() catch {};
            return true;
        },
        .atomic_help => |cmd| {
            const text = try agent_cli.formatHelp(main_arena, parsed.exec_name, cmd);
            defer main_arena.free(text);
            var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
            stdout.interface.writeAll(text) catch {};
            stdout.interface.flush() catch {};
            return true;
        },
        .atomic => |opts| {
            const exit_code = agent_cli.run(allocator, opts);
            if (exit_code != 0) return error.AgentFailed;
            return true;
        },
        .@"zenith-rpc" => |opts| {
            if (opts.check) {
                var stdout = std.Io.File.stdout().writerStreaming(lp.io, &.{});
                try stdout.interface.print("{{\"ok\":true,\"version\":\"{s}\",\"protocol_version\":{d}}}\n", .{
                    lp.build_config.version,
                    rpc_server.PROTOCOL_VERSION,
                });
                try stdout.interface.flush();
                return true;
            }

            const socket_path = opts.unix_socket orelse return error.MissingArgument;

            const config = try buildRpcConfig(main_arena, parsed.exec_name, opts);
            defer config.deinit(main_arena);

            const sighandler = try main_arena.create(SigHandler);
            sighandler.* = .{ .arena = main_arena };
            try sighandler.install();

            const app = try lp.App.init(allocator, &config);
            defer app.deinit();

            if (opts.timezone) |tz| {
                timezone_mod.applyPlatformTimezone(tz) catch {
                    log.fatal(.app, "invalid option value", .{
                        .arg = "--timezone",
                        .value = tz,
                        .hint = "must be a known IANA time zone such as Europe/Vienna or UTC",
                    });
                    return error.AgentFailed;
                };
            }

            const server = rpc_server.RpcServer.init(app, socket_path, opts.max_contexts, opts.idle_timeout_ms) catch |err| {
                log.fatal(.app, "zenith-rpc init error", .{ .err = err, .socket = socket_path });
                return err;
            };
            defer server.deinit();

            try sighandler.on(rpc_server.RpcServer.stop, .{server});
            server.run();
            return true;
        },
        .@"agent-exec" => |opts| {
            const needs_in_process_app = !opts.list_sessions and
                opts.close_session == null and
                opts.session == null and
                opts.unix_socket == null;

            const exit_code = if (needs_in_process_app) blk: {
                const config = try buildAgentExecConfig(main_arena, parsed.exec_name, opts);
                defer config.deinit(main_arena);

                const sighandler = try main_arena.create(SigHandler);
                sighandler.* = .{ .arena = main_arena };
                try sighandler.install();

                const app = try lp.App.init(allocator, &config);
                defer app.deinit();

                break :blk agent_exec.run(allocator, app, opts);
            } else agent_exec.run(allocator, null, opts);

            if (exit_code != 0) return error.AgentFailed;
            return true;
        },
    }
}

pub fn formatHelp(allocator: Allocator, exec_name: []const u8, tag: CommandTag) ![]u8 {
    const info_or_warn = if (comptime lp.IS_DEBUG) "info" else "warn";
    const pretty_or_logfmt = if (comptime lp.IS_DEBUG) "pretty" else "logfmt";
    return switch (tag) {
        inline else => |t| allocator.print(comptime std.fmt.comptimePrint(
            \\{s}
            \\
            \\{s}
            \\
        , .{
            switch (t) {
                .@"zenith-rpc" => zenith_rpc_help,
                .@"agent-exec" => agent_exec_help,
            },
            UpstreamHelp.common_options,
        }), .{ exec_name, info_or_warn, pretty_or_logfmt }),
    };
}

pub fn parseArgs(allocator: Allocator, proc_args: std.process.Args) !?Parsed {
    var args = std.process.Args.Iterator.init(proc_args);
    defer args.deinit();

    const exec_name = std.fs.path.basename(args.next() orelse return null);
    const cmd_str = args.next() orelse return null;

    if (std.mem.eql(u8, cmd_str, "help")) {
        const target = args.next() orelse return null;
        if (std.mem.eql(u8, target, "zenith-rpc")) {
            return .{ .exec_name = exec_name, .command = .{ .help = .@"zenith-rpc" } };
        }
        if (std.mem.eql(u8, target, "agent-exec")) {
            return .{ .exec_name = exec_name, .command = .{ .help = .@"agent-exec" } };
        }
        if (agent_cli.Command.fromName(target)) |atomic_cmd| {
            return .{ .exec_name = exec_name, .command = .{ .atomic_help = atomic_cmd } };
        }
        return null;
    }

    if (std.mem.eql(u8, cmd_str, "zenith-rpc")) {
        const parsed = try parseCommand(allocator, 0, &args);
        switch (parsed) {
            .@"zenith-rpc" => |opts| {
                if (opts.log_level == null) {
                    log.opts.level = .warn;
                }
                if (!opts.check) {
                    const path = opts.unix_socket orelse {
                        log.fatal(.app, "missing argument", .{
                            .arg = "--unix-socket",
                            .hint = "usage: lightpanda zenith-rpc --unix-socket <abs_path>",
                        });
                        return error.MissingArgument;
                    };
                    try validateUnixSocketPath(path);
                }
            },
            else => {},
        }
        return .{ .exec_name = exec_name, .command = parsed };
    }

    if (std.mem.eql(u8, cmd_str, "agent-exec")) {
        var parsed = try parseCommand(allocator, 1, &args);
        switch (parsed) {
            .@"agent-exec" => |*opts| {
                if (opts.log_level == null) {
                    log.opts.level = .warn;
                }
                if (opts.unix_socket) |path| {
                    try validateUnixSocketPath(path);
                }
                if (opts.load_mode) |lm| {
                    try validateLoadMode(lm);
                }
                if (opts.input_mode) |im| {
                    try validateInputMode(im);
                }
                if (opts.accept_language) |al| {
                    if (std.mem.findAny(u8, al, "\r\n\x00") != null) {
                        log.fatal(.app, "invalid argument", .{ .arg = "--accept-language", .value = al, .hint = "must not contain CR/LF/NUL" });
                        return error.InvalidArgument;
                    }
                }
                for (opts.scope_host.items) |h| {
                    if (std.mem.trim(u8, h, " \t").len == 0 or std.mem.findAny(u8, h, "\r\n\x00") != null) {
                        log.fatal(.app, "invalid argument", .{ .arg = "--scope-host", .value = h, .hint = "must be a non-empty host" });
                        return error.InvalidArgument;
                    }
                }
                opts.timeout_ms = agent_script.resolveTimeoutMs(opts.timeout_ms).value;
            },
            else => {},
        }
        return .{ .exec_name = exec_name, .command = parsed };
    }

    if (agent_cli.Command.fromName(cmd_str)) |atomic_cmd| {
        zenithLogDefaults();
        log.opts.level = .warn;
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| try rest.append(allocator, arg);
        return switch (try agent_cli.parseArgs(allocator, atomic_cmd, rest.items)) {
            .help => |h| .{ .exec_name = exec_name, .command = .{ .atomic_help = h } },
            .opts => |o| .{ .exec_name = exec_name, .command = .{ .atomic = o } },
        };
    }

    return null;
}

pub fn buildRpcConfig(allocator: Allocator, exec_name: []const u8, opts: ZenithRpc) !lp.Config {
    const default_concurrent: u16 = @intCast(std.math.clamp(opts.max_contexts *| 16, 64, 256));
    return buildBaseConfig(allocator, exec_name, opts, default_concurrent);
}

pub fn buildAgentExecConfig(allocator: Allocator, exec_name: []const u8, opts: AgentExec) !lp.Config {
    return buildBaseConfig(allocator, exec_name, opts, null);
}

fn buildBaseConfig(
    allocator: Allocator,
    exec_name: []const u8,
    opts: anytype,
    default_http_max_concurrent: ?u16,
) !lp.Config {
    var fetch_opts: @FieldType(lp.Config.Mode, "fetch") = .{};
    inline for (lp.Config.CommonOptions) |opt| {
        const field_name = blk: {
            if (@hasField(@TypeOf(opt), "field_name")) break :blk opt.field_name;
            break :blk opt.name;
        };
        @field(fetch_opts, field_name) = @field(opts, field_name);
    }
    fetch_opts.watchdog_ms = opts.watchdog_ms orelse 25000;
    fetch_opts.v8_max_heap_mb = opts.v8_max_heap_mb orelse 256;
    if (opts.v8_gc_request_min_mb == null and opts.v8_gc_hint_floor_mb == null) {
        fetch_opts.v8_gc_request_min_mb = 1;
    }
    if (opts.http_max_concurrent == null) {
        if (default_http_max_concurrent) |n| {
            fetch_opts.http_max_concurrent = n;
        }
    }
    return lp.Config.init(allocator, exec_name, .{ .fetch = fetch_opts });
}

fn validateUnixSocketPath(path: [:0]const u8) !void {
    if (!std.fs.path.isAbsolute(path)) {
        log.fatal(.app, "invalid argument", .{
            .arg = "--unix-socket",
            .value = path,
            .hint = "must be an absolute path",
        });
        return error.InvalidArgument;
    }
    if (path.len >= @sizeOf(@FieldType(std.posix.sockaddr.un, "path"))) {
        log.fatal(.app, "invalid argument", .{
            .arg = "--unix-socket",
            .value = path,
            .hint = "path is too long",
        });
        return error.InvalidArgument;
    }
}

pub fn validateLoadMode(mode: []const u8) !void {
    if (std.mem.eql(u8, mode, "crawl") or
        std.mem.eql(u8, mode, "verify") or
        std.mem.eql(u8, mode, "full"))
    {
        return;
    }
    log.fatal(.app, "invalid argument", .{
        .arg = "--load-mode",
        .value = mode,
        .hint = "must be crawl, verify, or full",
    });
    return error.InvalidArgument;
}

pub fn validateInputMode(mode: []const u8) !void {
    if (human_input.Mode.parse(mode) != null) return;
    log.fatal(.app, "invalid argument", .{
        .arg = "--input-mode",
        .value = mode,
        .hint = "must be auto, fast, or human",
    });
    return error.InvalidArgument;
}

fn toKebabCase(comptime str: []const u8) [str.len]u8 {
    var output: [str.len]u8 = str[0..str.len].*;
    for (&output) |*c| {
        if (c.* == '_') c.* = '-';
    }
    return output;
}

fn logMissingValue(err: anyerror, arg: []const u8, comptime command_name: []const u8) void {
    if (err == error.MissingArgument) {
        log.fatal(.app, "missing argument value", .{
            .arg = arg,
            .hint = "see 'lightpanda help " ++ command_name ++ "'",
        });
    }
}

fn parseCommand(
    allocator: Allocator,
    comptime cmd_idx: usize,
    args: *std.process.Args.Iterator,
) !ParsedCommand {
    const command = command_specs[cmd_idx];
    const Command = @FieldType(Commands.Union, command.name);
    command.before_parse();

    var c: Command = .{};
    const options = command.options ++ command.shared_options;
    @setEvalBranchQuota(50_000);

    iter_args: while (args.next()) |option_name| {
        if (comptime @hasField(Command, "ignore_cert_errors")) {
            const eq_val: ?[]const u8 = if (std.mem.startsWith(u8, option_name, "--ignore-cert-errors="))
                option_name["--ignore-cert-errors=".len..]
            else if (std.mem.startsWith(u8, option_name, "--ignore_cert_errors="))
                option_name["--ignore_cert_errors=".len..]
            else
                null;
            if (eq_val) |raw_bool| {
                const v = parseBoolLiteral(raw_bool) catch {
                    log.fatal(.app, "invalid argument", .{
                        .arg = "--ignore-cert-errors",
                        .value = raw_bool,
                        .hint = "expected true or false",
                    });
                    return error.InvalidArgument;
                };
                c.ignore_cert_errors = if (v) .ignore else .enforce;
                continue :iter_args;
            }
        }

        inline for (options) |option| {
            const name = option.name;
            const field_name = blk: {
                if (@hasField(@TypeOf(option), "field_name")) break :blk option.field_name;
                break :blk option.name;
            };
            const matches_short = comptime @hasField(@TypeOf(option), "short");

            if (std.mem.eql(u8, option_name, "--" ++ name) or
                std.mem.eql(u8, option_name, "--" ++ comptime toKebabCase(name)) or
                (matches_short and std.mem.eql(u8, option_name, "-" ++ [_]u8{option.short})))
            {
                parseValue(allocator, args, &@field(c, field_name), option) catch |err| {
                    logMissingValue(err, option_name, command.name);
                    return err;
                };
                continue :iter_args;
            }

            if (comptime @hasField(@TypeOf(option), "variants")) {
                inline for (option.variants) |variant| {
                    if (std.mem.eql(u8, option_name, "--" ++ variant.name) or
                        std.mem.eql(u8, option_name, "--" ++ comptime toKebabCase(variant.name)))
                    {
                        @call(.auto, variant.validator, .{ allocator, args, &@field(c, field_name) }) catch |err| {
                            logMissingValue(err, option_name, command.name);
                            return err;
                        };
                        continue :iter_args;
                    }
                }
            }
        }

        if (std.mem.eql(u8, option_name, "help") or
            std.mem.eql(u8, option_name, "--help") or
            std.mem.eql(u8, option_name, "-h"))
        {
            return .{ .help = comptime std.meta.stringToEnum(CommandTag, command.name).? };
        }

        if (std.mem.startsWith(u8, option_name, "--")) {
            const names = comptime blk: {
                var out: []const []const u8 = &.{"--help"};
                for (Commands.completion_spec[cmd_idx].flags) |flag| {
                    out = out ++ &[_][]const u8{flag.name};
                }
                break :blk out;
            };
            const arg = log.red(option_name);
            if (string.closest(option_name, names)) |near| {
                log.fatal(.app, "unknown argument", .{
                    .mode = command.name,
                    .arg = arg,
                    .did_you_mean = log.green(near),
                });
            } else {
                log.fatal(.app, "unknown argument", .{ .mode = command.name, .arg = arg });
            }
            return error.UnknownOption;
        }

        log.fatal(.app, "unknown argument", .{ .mode = command.name, .arg = option_name });
        return error.UnknownOption;
    }

    return @unionInit(ParsedCommand, command.name, c);
}

fn parseValue(
    allocator: Allocator,
    args: *std.process.Args.Iterator,
    target: anytype,
    comptime option: anytype,
) !void {
    const kebab_cased = "--" ++ comptime toKebabCase(option.name);
    const OptionType = @TypeOf(option);
    const is_multiple = comptime (@hasField(OptionType, "multiple") and option.multiple);

    if (comptime @hasField(OptionType, "deprecated")) {
        log.warn(.app, "deprecated CLI parameter", .{ .name = option.name, .note = option.deprecated });
    }

    if (comptime @hasField(OptionType, "validator")) {
        return @call(.auto, option.validator, .{ allocator, args, target });
    }

    const T = blk: {
        if (@typeInfo(@TypeOf(option.type)) == .@"struct") break :blk option.type.cli;
        break :blk option.type;
    };
    const option_info = blk: {
        const info = @typeInfo(T);
        if (info == .optional) break :blk @typeInfo(info.optional.child);
        break :blk info;
    };

    return switch (option_info) {
        .int => |int| {
            const Int = @Int(int.signedness, int.bits);
            const str = args.next() orelse return error.MissingArgument;
            const v = std.fmt.parseInt(Int, str, 10) catch |err| {
                switch (err) {
                    error.Overflow => log.fatal(.app, "range overflow", .{ .arg = kebab_cased, .value = str }),
                    error.InvalidCharacter => log.fatal(.app, "invalid character", .{ .arg = kebab_cased, .value = str }),
                }
                return error.InvalidArgument;
            };
            if (comptime is_multiple) {
                try target.append(allocator, v);
            } else {
                target.* = v;
            }
        },
        .pointer => |pointer| {
            if (comptime pointer.child != u8 or pointer.size != .slice) {
                @compileError("Only []u8, []const u8, [:sentinel]u8 and [:sentinel]const u8 pointers are supported");
            }
            const str = args.next() orelse return error.MissingArgument;
            const v = if (comptime pointer.sentinel()) |sentinel|
                try allocator.dupeSentinel(u8, str, sentinel)
            else
                try allocator.dupe(u8, str);
            if (comptime is_multiple) {
                try target.append(allocator, v);
            } else {
                target.* = v;
            }
        },
        .@"struct" => |_struct| {
            if (comptime is_multiple) {
                @compileError("multiple option is not supported for structs");
            }
            if (comptime _struct.layout != .@"packed") {
                @compileError("only packed structs are allowed");
            }
            const str = args.next() orelse return error.MissingArgument;
            var it = std.mem.tokenizeScalar(u8, str, ',');
            outer: while (it.next()) |part| {
                const trimmed = std.mem.trim(u8, part, &std.ascii.whitespace);
                inline for (_struct.field_names, _struct.field_types) |field_name, field_type| {
                    lp.assert(field_type == bool, "all fields of packed struct must be boolean", .{
                        .option = option.name,
                        .field = field_name,
                    });
                    if (std.mem.eql(u8, trimmed, @as([]const u8, field_name))) {
                        @field(target, field_name) = true;
                        continue :outer;
                    }
                }
                log.fatal(.app, "invalid option choice", .{ .arg = kebab_cased, .value = trimmed });
                return error.InvalidArgument;
            }
        },
        .@"enum" => {
            const E = switch (@typeInfo(T)) {
                .optional => |optional| optional.child,
                inline else => T,
            };
            const str = args.next() orelse return error.MissingArgument;
            const v = std.meta.stringToEnum(E, str) orelse return upstream_cli.invalidChoice(
                kebab_cased,
                "",
                str,
                upstream_cli.tagNames(E),
            );
            if (comptime is_multiple) {
                try target.append(allocator, v);
            } else {
                target.* = v;
            }
        },
        .bool => {
            if (comptime is_multiple) {
                @compileError("multiple option is not supported for booleans");
            }
            const default = comptime if (@hasField(OptionType, "default")) option.default else false;
            target.* = !default;
        },
        else => @compileError("unsupported option type in zenith cli"),
    };
}

test "zenith.cli: parseArgs intercepts zenith-rpc and agent-exec and ignores upstream commands" {
    const saved_log_opts = log.opts;
    defer log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fetch_argv = [_][*:0]const u8{ "zenith-browser", "fetch", "https://example.com" };
    try std.testing.expectEqual(@as(?Parsed, null), try parseArgs(arena.allocator(), .{ .vector = &fetch_argv }));

    const serve_argv = [_][*:0]const u8{"zenith-browser"};
    try std.testing.expectEqual(@as(?Parsed, null), try parseArgs(arena.allocator(), .{ .vector = &serve_argv }));

    const help_fetch_argv = [_][*:0]const u8{ "zenith-browser", "help", "fetch" };
    try std.testing.expectEqual(@as(?Parsed, null), try parseArgs(arena.allocator(), .{ .vector = &help_fetch_argv }));

    const rpc_help_argv = [_][*:0]const u8{ "zenith-browser", "zenith-rpc", "--help" };
    const rpc_help = (try parseArgs(arena.allocator(), .{ .vector = &rpc_help_argv })).?;
    try std.testing.expectEqualStrings("zenith-browser", rpc_help.exec_name);
    try std.testing.expectEqual(CommandTag.@"zenith-rpc", rpc_help.command.help);

    const help_agent_argv = [_][*:0]const u8{ "zenith-browser", "help", "agent-exec" };
    const help_agent = (try parseArgs(arena.allocator(), .{ .vector = &help_agent_argv })).?;
    try std.testing.expectEqual(CommandTag.@"agent-exec", help_agent.command.help);
}

test "zenith.cli: zenith-rpc parses shared common options, validates unix-socket, and preserves config defaults" {
    const saved_log_opts = log.opts;
    defer log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    {
        const argv = [_][*:0]const u8{ "zenith-browser", "zenith-rpc", "--check" };
        const parsed = (try parseArgs(a, .{ .vector = &argv })).?;
        try std.testing.expect(parsed.command.@"zenith-rpc".check);
        try std.testing.expectEqual(@as(u32, 4), parsed.command.@"zenith-rpc".max_contexts);
        try std.testing.expectEqual(@as(u64, 0), parsed.command.@"zenith-rpc".idle_timeout_ms);
    }

    {
        const argv = [_][*:0]const u8{
            "zenith-browser",           "zenith-rpc",
            "--unix-socket",            "/tmp/zenith-test.sock",
            "--max-contexts",           "6",
            "--idle-timeout-ms",        "45000",
            "--http-proxy",             "http://127.0.0.1:8080",
            "--http-timeout",           "22000",
            "--http-connect-timeout",   "5000",
            "--block-private-networks", "--user-agent",
            "Mozilla/5.0 Chrome/145.0", "--log-level",
            "info",
        };
        const parsed = (try parseArgs(a, .{ .vector = &argv })).?;
        const opts = parsed.command.@"zenith-rpc";
        try std.testing.expectEqualStrings("/tmp/zenith-test.sock", opts.unix_socket.?);
        try std.testing.expectEqual(@as(u32, 6), opts.max_contexts);
        try std.testing.expectEqual(@as(u64, 45000), opts.idle_timeout_ms);

        const cfg = try buildRpcConfig(a, parsed.exec_name, opts);
        defer cfg.deinit(a);
        try std.testing.expectEqualStrings("http://127.0.0.1:8080", cfg.httpProxy().?);
        try std.testing.expectEqual(@as(u31, 22000), cfg.httpTimeout());
        try std.testing.expectEqual(@as(u31, 5000), cfg.httpConnectTimeout());
        try std.testing.expect(cfg.blockPrivateNetworks());
        try std.testing.expectEqualStrings("Mozilla/5.0 Chrome/145.0", cfg.userAgent().?);
        try std.testing.expectEqual(@as(?u32, 25000), cfg.watchdogMs());
        try std.testing.expectEqual(@as(?u32, 256), cfg.v8MaxHeapMb());
        try std.testing.expectEqual(@as(?u64, 1024 * 1024), cfg.v8GCRequestMin());
        try std.testing.expectEqual(@as(u16, 96), cfg.httpMaxConcurrent());
        try std.testing.expect(!cfg.loadResources().stylesheet);
    }

    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "zenith-browser", "zenith-rpc" };
        try std.testing.expectError(error.MissingArgument, parseArgs(a, .{ .vector = &argv }));
    }

    {
        log.expectLog(&.{.app});
        const argv = [_][*:0]const u8{ "zenith-browser", "zenith-rpc", "--unix-socket", "relative.sock" };
        try std.testing.expectError(error.InvalidArgument, parseArgs(a, .{ .vector = &argv }));
    }
}

test "zenith.cli: agent-exec parses short/long flags, common options, and config defaults" {
    const saved_log_opts = log.opts;
    defer log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const default_argv = [_][*:0]const u8{ "zenith-browser", "agent-exec", "-e", "return 1;" };
    const default_parsed = (try parseArgs(a, .{ .vector = &default_argv })).?;
    try std.testing.expect(default_parsed.command.@"agent-exec".allow_mutating);
    try std.testing.expectEqual(@as(u32, 30_000), default_parsed.command.@"agent-exec".timeout_ms);
    try std.testing.expectEqual(session_store.DEFAULT_IDLE_TIMEOUT_MS, default_parsed.command.@"agent-exec".idle_timeout_ms);
    try std.testing.expectEqual(@as(?[]const u8, null), default_parsed.command.@"agent-exec".session);
    try std.testing.expect(!default_parsed.command.@"agent-exec".list_sessions);
    try std.testing.expectEqual(@as(?[]const u8, null), default_parsed.command.@"agent-exec".close_session);
    try std.testing.expectEqual(@as(?[:0]const u8, null), default_parsed.command.@"agent-exec".state_file);

    const session_argv = [_][*:0]const u8{
        "zenith-browser",    "agent-exec",
        "--session",         "admin-audit",
        "--idle-timeout-ms", "120000",
        "--state-file",      "/tmp/auth-state.json",
        "-e",                "return 1;",
    };
    const session_parsed = (try parseArgs(a, .{ .vector = &session_argv })).?;
    try std.testing.expectEqualStrings("admin-audit", session_parsed.command.@"agent-exec".session.?);
    try std.testing.expectEqual(@as(u64, 120000), session_parsed.command.@"agent-exec".idle_timeout_ms);
    try std.testing.expectEqualStrings("/tmp/auth-state.json", session_parsed.command.@"agent-exec".state_file.?);

    const mgmt_argv = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--list-sessions", "--close-session", "old-sess" };
    const mgmt_parsed = (try parseArgs(a, .{ .vector = &mgmt_argv })).?;
    try std.testing.expect(mgmt_parsed.command.@"agent-exec".list_sessions);
    try std.testing.expectEqualStrings("old-sess", mgmt_parsed.command.@"agent-exec".close_session.?);

    const argv = [_][*:0]const u8{
        "zenith-browser",       "agent-exec",
        "-e",                   "return 1;",
        "--url",                "https://example.com",
        "--timeout-ms",         "20000",
        "--read-only",          "--allow-private-ip",
        "--download-dir",       "/tmp/zenith-dl",
        "--load-mode",          "full",
        "--interactive-only",   "--no-iframes",
        "--max-snapshot-bytes", "32768",
        "--mobile",             "--watchdog-ms",
        "0",                    "--v8-max-heap-mb",
        "512",
    };
    const parsed = (try parseArgs(a, .{ .vector = &argv })).?;
    const opts = parsed.command.@"agent-exec";
    try std.testing.expectEqualStrings("return 1;", opts.eval.?);
    try std.testing.expectEqualStrings("https://example.com", opts.url.?);
    try std.testing.expectEqual(@as(u32, 20000), opts.timeout_ms);
    try std.testing.expect(!opts.allow_mutating);
    try std.testing.expectEqualStrings("/tmp/zenith-dl", opts.download_dir.?);
    try std.testing.expectEqualStrings("full", opts.load_mode.?);
    try std.testing.expect(opts.interactive_only);
    try std.testing.expect(opts.no_iframes);
    try std.testing.expectEqual(@as(usize, 32768), opts.max_snapshot_bytes);
    try std.testing.expect(opts.allow_private_ip);
    try std.testing.expect(opts.mobile);

    {
        const high_timeout_argv = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--timeout-ms", "700000", "-e", "return 1;" };
        const high_parsed = (try parseArgs(a, .{ .vector = &high_timeout_argv })).?;
        try std.testing.expectEqual(agent_script.MAX_TIMEOUT_MS, high_parsed.command.@"agent-exec".timeout_ms);

        const low_timeout_argv = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--timeout-ms", "10", "-e", "return 1;" };
        const low_parsed = (try parseArgs(a, .{ .vector = &low_timeout_argv })).?;
        try std.testing.expectEqual(agent_script.MIN_TIMEOUT_MS, low_parsed.command.@"agent-exec".timeout_ms);
    }

    {
        log.expectLog(&.{.app});
        const bad_mode_argv = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--load-mode", "invalid", "-e", "return 1;" };
        try std.testing.expectError(error.InvalidArgument, parseArgs(a, .{ .vector = &bad_mode_argv }));
    }

    {
        log.expectLog(&.{.app});
        const removed_argv = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--allow-" ++ "mutating" };
        try std.testing.expectError(error.UnknownOption, parseArgs(a, .{ .vector = &removed_argv }));
    }

    const cfg = try buildAgentExecConfig(a, parsed.exec_name, opts);
    defer cfg.deinit(a);
    try std.testing.expectEqual(@as(?u32, null), cfg.watchdogMs());
    try std.testing.expectEqual(@as(?u32, 512), cfg.v8MaxHeapMb());
    try std.testing.expectEqual(@as(u16, 40), cfg.httpMaxConcurrent());
    try std.testing.expectEqual(@as(?u64, 1024 * 1024), cfg.v8GCRequestMin());
}

test "zenith.cli: formatHelp renders subcommand options and upstream common options" {
    const rpc_help = try formatHelp(std.testing.allocator, "zenith-browser", .@"zenith-rpc");
    defer std.testing.allocator.free(rpc_help);
    try std.testing.expect(std.mem.indexOf(u8, rpc_help, "usage: zenith-browser zenith-rpc --unix-socket <PATH>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rpc_help, "--idle-timeout-ms <INT>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rpc_help, "--max-contexts <INT>") != null);
    try std.testing.expect(std.mem.indexOf(u8, rpc_help, "common options:") != null);
    try std.testing.expect(std.mem.indexOf(u8, rpc_help, "--http-proxy <URL>") != null);

    const exec_help = try formatHelp(std.testing.allocator, "zenith-browser", .@"agent-exec");
    defer std.testing.allocator.free(exec_help);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "usage: zenith-browser agent-exec [OPTIONS] [COMMON_OPTIONS]") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--read-only") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--download-dir <PATH>") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--session <NAME>") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--list-sessions") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--close-session <NAME>") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--idle-timeout-ms <INT>") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--state-file <PATH>") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--allow-" ++ "mutating") == null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--response-rules <PATH>") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "common options:") != null);
    try std.testing.expect(std.mem.indexOf(u8, exec_help, "--block-private-networks") != null);
}

test "zenith.cli: agent-exec parses new UX flags and defaults load_mode to full" {
    const saved_log_opts = log.opts;
    defer log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const default_argv = [_][*:0]const u8{ "zenith-browser", "agent-exec", "-e", "return 1;" };
    const default_parsed = (try parseArgs(a, .{ .vector = &default_argv })).?;
    const def = default_parsed.command.@"agent-exec";
    try std.testing.expectEqual(@as(?[]const u8, null), def.load_mode);
    try std.testing.expect(!def.full_output);
    try std.testing.expect(!def.no_snapshot);
    try std.testing.expectEqual(CertErrorsOpt.unset, def.ignore_cert_errors);
    try std.testing.expectEqual(@as(?Viewport, null), def.viewport);

    const argv = [_][*:0]const u8{
        "zenith-browser",          "agent-exec",
        "--full-output",           "--no-snapshot",
        "--viewport",              "1280x720",
        "--accept-language",       "zh-CN,zh;q=0.9",
        "--header",                "X-Auth: bearer:abc",
        "--header",                "X-Trace: 1",
        "--scope-host",            "app.test",
        "--scope-host",            "api.app.test",
        "--no-ignore-cert-errors", "-e",
        "return 1;",
    };
    const parsed = (try parseArgs(a, .{ .vector = &argv })).?;
    const opts = parsed.command.@"agent-exec";
    try std.testing.expect(opts.full_output);
    try std.testing.expect(opts.no_snapshot);
    try std.testing.expectEqual(@as(u32, 1280), opts.viewport.?.width);
    try std.testing.expectEqual(@as(u32, 720), opts.viewport.?.height);
    try std.testing.expectEqualStrings("zh-CN,zh;q=0.9", opts.accept_language.?);
    try std.testing.expectEqual(@as(usize, 2), opts.header.items.len);
    try std.testing.expectEqualStrings("X-Auth", opts.header.items[0].name);
    try std.testing.expectEqualStrings("bearer:abc", opts.header.items[0].value);
    try std.testing.expectEqualStrings("X-Trace", opts.header.items[1].name);
    try std.testing.expectEqualStrings("1", opts.header.items[1].value);
    try std.testing.expectEqual(@as(usize, 2), opts.scope_host.items.len);
    try std.testing.expectEqualStrings("app.test", opts.scope_host.items[0]);
    try std.testing.expectEqualStrings("api.app.test", opts.scope_host.items[1]);
    try std.testing.expectEqual(CertErrorsOpt.enforce, opts.ignore_cert_errors);

    const eq_false = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--ignore-cert-errors=false", "-e", "return 1;" };
    try std.testing.expectEqual(CertErrorsOpt.enforce, (try parseArgs(a, .{ .vector = &eq_false })).?.command.@"agent-exec".ignore_cert_errors);

    const eq_true = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--no-ignore-cert-errors", "--ignore-cert-errors=true", "-e", "return 1;" };
    try std.testing.expectEqual(CertErrorsOpt.ignore, (try parseArgs(a, .{ .vector = &eq_true })).?.command.@"agent-exec".ignore_cert_errors);

    const bare_true = [_][*:0]const u8{ "zenith-browser", "agent-exec", "--no-ignore-cert-errors", "--ignore-cert-errors", "-e", "return 1;" };
    try std.testing.expectEqual(CertErrorsOpt.ignore, (try parseArgs(a, .{ .vector = &bare_true })).?.command.@"agent-exec".ignore_cert_errors);

    inline for (.{
        [_][*:0]const u8{ "zenith-browser", "agent-exec", "--viewport", "0x720", "-e", "return 1;" },
        [_][*:0]const u8{ "zenith-browser", "agent-exec", "--viewport", "1280", "-e", "return 1;" },
        [_][*:0]const u8{ "zenith-browser", "agent-exec", "--header", ":val", "-e", "return 1;" },
        [_][*:0]const u8{ "zenith-browser", "agent-exec", "--header", "NoColon", "-e", "return 1;" },
        [_][*:0]const u8{ "zenith-browser", "agent-exec", "--header", "X-Bad: a\r\nb", "-e", "return 1;" },
        [_][*:0]const u8{ "zenith-browser", "agent-exec", "--ignore-cert-errors=maybe", "-e", "return 1;" },
    }) |bad_argv| {
        log.expectLog(&.{.app});
        try std.testing.expectError(error.InvalidArgument, parseArgs(a, .{ .vector = &bad_argv }));
    }
}

test "zenith.cli: intercepts all 23 atomic subcommands and help without conflicting with upstream" {
    const saved_log_opts = log.opts;
    defer log.opts = saved_log_opts;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const atomic_names = [_][:0]const u8{
        "open",    "goto",       "snap",      "diff",  "read",
        "click",   "fill",       "type",      "press", "hover",
        "select",  "check",      "scroll",    "wait",  "tabs",
        "new-tab", "switch-tab", "close-tab", "shot",  "logs",
        "eval",    "status",     "close",
    };
    for (atomic_names) |cmd_name| {
        const help_argv = [_][*:0]const u8{ "zenith-browser", "help", cmd_name.ptr };
        const p1 = (try parseArgs(a, .{ .vector = &help_argv })).?;
        try std.testing.expectEqualStrings(cmd_name, p1.command.atomic_help.name());

        const flag_help_argv = [_][*:0]const u8{ "zenith-browser", cmd_name.ptr, "--help" };
        const p2 = (try parseArgs(a, .{ .vector = &flag_help_argv })).?;
        try std.testing.expectEqualStrings(cmd_name, p2.command.atomic_help.name());
    }

    inline for (.{ "serve", "fetch", "mcp", "agent", "run", "version", "completion" }) |up| {
        const up_argv = [_][*:0]const u8{ "zenith-browser", "help", up };
        try std.testing.expectEqual(@as(?Parsed, null), try parseArgs(a, .{ .vector = &up_argv }));
    }
}

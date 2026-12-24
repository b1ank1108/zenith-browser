const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../browser/js/js.zig");
const Page = @import("../browser/Page.zig");
const PageGroup = @import("../browser/PageGroup.zig");
const Frame = @import("../browser/Frame.zig");
const Session = @import("../browser/Session.zig");
const Event = @import("../browser/webapi/Event.zig");
const EventTarget = @import("../browser/webapi/EventTarget.zig");
const fingerprint = @import("fingerprint.zig");

const log = lp.log;
const String = lp.String;
const Allocator = std.mem.Allocator;

pub fn registerTypes() []const type {
    return &.{
        RTCPeerConnection,
        RTCDataChannel,
        RTCSessionDescription,
        RTCIceCandidate,
        RTCPeerConnectionIceEvent,
    };
}

const domain_seed: u64 = 0x77656272_74635f31;
const host_udp_priority: u32 = 2122260223;
const default_cert_lifetime_ms: f64 = 30.0 * 24.0 * 60.0 * 60.0 * 1000.0;
const ice_chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
var next_conn_id: std.atomic.Value(u64) = .init(1);

fn fieldGetter(comptime T: type, comptime field: []const u8) fn (*const T) @FieldType(T, field) {
    return struct {
        fn get(self: *const T) @FieldType(T, field) {
            return @field(self, field);
        }
    }.get;
}

fn tagNameGetter(comptime T: type, comptime field: []const u8) fn (*const T) []const u8 {
    return struct {
        fn get(self: *const T) []const u8 {
            return @tagName(@field(self, field));
        }
    }.get;
}

fn splitmix64(x: u64) u64 {
    var z = x +% 0x9e3779b9_7f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d_1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb_133111eb;
    return z ^ (z >> 31);
}

const SessionMaterial = struct {
    mdns_host: [42]u8 = undefined,
    foundation: [10]u8 = undefined,
    ufrag: [4]u8 = undefined,
    pwd: [24]u8 = undefined,
    fingerprint: [95]u8 = undefined,
    session_id: u64 = 0,
    port: u16 = 0,

    fn derive(seed: u64, conn_id: u64, generation: u32) SessionMaterial {
        var m: SessionMaterial = .{};
        const base = splitmix64(seed ^ domain_seed);
        const conn_mix = splitmix64(base ^ (conn_id *% 0xd6e8feb8_6659fd93));
        const gen_mix = splitmix64(conn_mix ^ (@as(u64, generation) *% 0x9e3779b9_7f4a7c15));
        var uuid: [16]u8 = undefined;
        std.mem.writeInt(u64, uuid[0..8], splitmix64(base ^ 0x1111_2222_3333_4444), .big);
        std.mem.writeInt(u64, uuid[8..16], splitmix64(base ^ 0x5555_6666_7777_8888), .big);
        uuid[6] = (uuid[6] & 0x0f) | 0x40;
        uuid[8] = (uuid[8] & 0x3f) | 0x80;
        _ = std.fmt.bufPrint(&m.mdns_host, "{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}.local", .{
            uuid[0], uuid[1], uuid[2],  uuid[3],  uuid[4],  uuid[5],  uuid[6],  uuid[7],
            uuid[8], uuid[9], uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15],
        }) catch unreachable;
        const fnd = 1_000_000_000 + (splitmix64(base ^ 0x243f_6a88_85a3_08d3) % 3_294_967_295);
        _ = std.fmt.bufPrint(&m.foundation, "{d:0>10}", .{fnd}) catch unreachable;
        var h_ufrag = splitmix64(gen_mix ^ 0x1319_8a2e_0370_7344);
        for (&m.ufrag) |*c| {
            c.* = ice_chars[h_ufrag & 0x3f];
            h_ufrag >>= 6;
        }
        var state = gen_mix ^ 0xa409_3822_299f_31d0;
        for (&m.pwd, 0..) |*c, idx| {
            if (idx % 10 == 0) state = splitmix64(state);
            c.* = ice_chars[state & 0x3f];
            state >>= 6;
        }
        var fp_bytes: [32]u8 = undefined;
        for (0..4) |chunk| {
            const w = splitmix64(conn_mix ^ (@as(u64, @intCast(chunk + 1)) *% 0x4528_21e6_38d0_1377));
            std.mem.writeInt(u64, fp_bytes[chunk * 8 ..][0..8], w, .big);
        }
        const hex = "0123456789ABCDEF";
        for (fp_bytes, 0..) |b, i| {
            const pos = i * 3;
            m.fingerprint[pos] = hex[b >> 4];
            m.fingerprint[pos + 1] = hex[b & 0x0f];
            if (i + 1 < fp_bytes.len) m.fingerprint[pos + 2] = ':';
        }
        const raw_sid = splitmix64(conn_mix ^ 0xbe54_66cf_34e9_0c6c) & 0x3fff_ffff_ffff_ffff;
        m.session_id = 1_000_000_000_000_000_000 + (raw_sid % 8_000_000_000_000_000_000);
        const port_off: u16 = @intCast(splitmix64(gen_mix ^ 0xc0ac_29b7_c97c_50dd) % (65535 - 49152 + 1));
        m.port = 49152 + port_off;
        return m;
    }

    fn forSession(session: *const Session, conn_id: u64, generation: u32) SessionMaterial {
        const seed: u64 = if (fingerprint.active(session)) |fp| fp.seed else 0;
        return derive(seed, conn_id, generation);
    }
};

pub const SdpType = enum { offer, pranswer, answer, rollback };

pub const RTCSessionDescription = struct {
    _rc: lp.RC = .{},
    _arena: *lp.Arena,
    _sdp_type: SdpType,
    _sdp: []const u8,

    const InitDict = struct {
        sdp: []const u8 = "",
        type: []const u8,
    };

    fn constructor(init_dict: InitDict, page: *Page) !*RTCSessionDescription {
        const sdp_type = std.meta.stringToEnum(SdpType, init_dict.type) orelse return error.TypeError;
        return create(page, sdp_type, init_dict.sdp);
    }

    pub fn create(page: *Page, sdp_type: SdpType, sdp: []const u8) !*RTCSessionDescription {
        const arena = try page.getArena(.small, "RTCSessionDescription");
        errdefer arena.release();
        const alloc = arena.allocator();
        const self = try alloc.create(RTCSessionDescription);
        self.* = .{
            ._arena = arena,
            ._sdp_type = sdp_type,
            ._sdp = try alloc.dupe(u8, sdp),
        };
        return self;
    }

    pub fn acquireRef(self: *RTCSessionDescription) void {
        self._rc.acquire();
    }
    pub fn releaseRef(self: *RTCSessionDescription, group: *PageGroup) void {
        self._rc.release(self, group);
    }
    pub fn deinit(self: *RTCSessionDescription, _: *PageGroup) void {
        self._arena.release();
    }

    fn appendCandidateLine(self: *RTCSessionDescription, candidate: []const u8) !void {
        var aw: std.Io.Writer.Allocating = .init(self._arena.allocator());
        errdefer aw.deinit();

        var inserted = false;
        var in_first_m = false;
        var it = std.mem.splitScalar(u8, self._sdp, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "m=")) {
                if (in_first_m and !inserted) {
                    try aw.writer.print("a={s}\r\n", .{candidate});
                    inserted = true;
                }
                in_first_m = !inserted;
            }
            try aw.writer.print("{s}\r\n", .{line});
        }
        if (in_first_m and !inserted) {
            try aw.writer.print("a={s}\r\n", .{candidate});
        }
        self._sdp = aw.written();
    }

    fn toJSON(self: *const RTCSessionDescription) struct { type: []const u8, sdp: []const u8 } {
        return .{ .type = @tagName(self._sdp_type), .sdp = self._sdp };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCSessionDescription);
        pub const Meta = struct {
            pub const name = "RTCSessionDescription";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(RTCSessionDescription.constructor, .{});
        pub const @"type" = bridge.accessor(tagNameGetter(RTCSessionDescription, "_sdp_type"), null, .{});
        pub const sdp = bridge.accessor(fieldGetter(RTCSessionDescription, "_sdp"), null, .{});
        pub const toJSON = bridge.function(RTCSessionDescription.toJSON, .{});
    };
};

const ParsedCandidate = struct {
    foundation: ?[]const u8 = null,
    component: ?[]const u8 = null,
    protocol: ?[]const u8 = null,
    priority: ?u32 = null,
    address: ?[]const u8 = null,
    port: ?u16 = null,
    cand_type: ?[]const u8 = null,
    tcp_type: ?[]const u8 = null,
    related_address: ?[]const u8 = null,
    related_port: ?u16 = null,
    ufrag: ?[]const u8 = null,
};

fn parseCandidateLine(alloc: Allocator, raw: []const u8) !ParsedCandidate {
    var result: ParsedCandidate = .{};
    var line = std.mem.trim(u8, raw, " \t\r\n");
    if (line.len == 0) return result;
    if (std.mem.startsWith(u8, line, "a=")) line = line[2..];
    if (std.mem.startsWith(u8, line, "candidate:")) line = line["candidate:".len..];

    var tokens = std.mem.tokenizeScalar(u8, line, ' ');
    const foundation = tokens.next() orelse return result;
    const comp_str = tokens.next() orelse return result;
    const proto_str = tokens.next() orelse return result;
    const prio_str = tokens.next() orelse return result;
    const addr_str = tokens.next() orelse return result;
    const port_str = tokens.next() orelse return result;

    result.foundation = try alloc.dupe(u8, foundation);
    if (std.mem.eql(u8, comp_str, "1")) {
        result.component = "rtp";
    } else if (std.mem.eql(u8, comp_str, "2")) {
        result.component = "rtcp";
    }

    const proto_buf = try alloc.dupe(u8, proto_str);
    for (proto_buf) |*ch| ch.* = std.ascii.toLower(ch.*);
    result.protocol = proto_buf;
    result.priority = std.fmt.parseInt(u32, prio_str, 10) catch null;
    result.address = try alloc.dupe(u8, addr_str);
    result.port = std.fmt.parseInt(u16, port_str, 10) catch null;

    while (tokens.next()) |key| {
        const val = tokens.next() orelse break;
        if (std.mem.eql(u8, key, "typ")) {
            result.cand_type = try alloc.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "raddr")) {
            result.related_address = try alloc.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "rport")) {
            result.related_port = std.fmt.parseInt(u16, val, 10) catch null;
        } else if (std.mem.eql(u8, key, "tcptype")) {
            result.tcp_type = try alloc.dupe(u8, val);
        } else if (std.mem.eql(u8, key, "ufrag")) {
            result.ufrag = try alloc.dupe(u8, val);
        }
    }
    return result;
}

pub const RTCIceCandidate = struct {
    _rc: lp.RC = .{},
    _arena: *lp.Arena,
    _candidate: []const u8,
    _sdp_mid: ?[]const u8 = null,
    _sdp_m_line_index: ?u16 = null,
    _username_fragment: ?[]const u8 = null,
    _parsed: ParsedCandidate = .{},

    const InitDict = struct {
        candidate: []const u8 = "",
        sdpMLineIndex: ?u16 = null,
        sdpMid: ?[]const u8 = null,
        usernameFragment: ?[]const u8 = null,
    };

    fn constructor(init_: ?InitDict, page: *Page) !*RTCIceCandidate {
        const dict = init_ orelse InitDict{};
        if (dict.candidate.len > 0 and dict.sdpMid == null and dict.sdpMLineIndex == null) {
            return error.TypeError;
        }
        return create(page, dict);
    }

    pub fn create(page: *Page, dict: InitDict) !*RTCIceCandidate {
        const arena = try page.getArena(.tiny, "RTCIceCandidate");
        errdefer arena.release();
        const alloc = arena.allocator();
        const parsed = try parseCandidateLine(alloc, dict.candidate);
        const ufrag = if (dict.usernameFragment) |u| try alloc.dupe(u8, u) else parsed.ufrag;

        const self = try alloc.create(RTCIceCandidate);
        self.* = .{
            ._arena = arena,
            ._candidate = try alloc.dupe(u8, dict.candidate),
            ._sdp_mid = if (dict.sdpMid) |m| try alloc.dupe(u8, m) else null,
            ._sdp_m_line_index = dict.sdpMLineIndex,
            ._username_fragment = ufrag,
            ._parsed = parsed,
        };
        return self;
    }

    pub fn acquireRef(self: *RTCIceCandidate) void {
        self._rc.acquire();
    }
    pub fn releaseRef(self: *RTCIceCandidate, group: *PageGroup) void {
        self._rc.release(self, group);
    }
    pub fn deinit(self: *RTCIceCandidate, _: *PageGroup) void {
        self._arena.release();
    }

    fn parsedGetter(comptime field: []const u8) fn (*const RTCIceCandidate) @FieldType(ParsedCandidate, field) {
        return struct {
            fn get(self: *const RTCIceCandidate) @FieldType(ParsedCandidate, field) {
                return @field(self._parsed, field);
            }
        }.get;
    }

    fn toJSON(self: *const RTCIceCandidate) struct {
        candidate: []const u8,
        sdpMid: ?[]const u8,
        sdpMLineIndex: ?u16,
        usernameFragment: ?[]const u8,
    } {
        return .{
            .candidate = self._candidate,
            .sdpMid = self._sdp_mid,
            .sdpMLineIndex = self._sdp_m_line_index,
            .usernameFragment = self._username_fragment,
        };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCIceCandidate);
        pub const Meta = struct {
            pub const name = "RTCIceCandidate";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(RTCIceCandidate.constructor, .{});
        pub const candidate = bridge.accessor(fieldGetter(RTCIceCandidate, "_candidate"), null, .{});
        pub const sdpMid = bridge.accessor(fieldGetter(RTCIceCandidate, "_sdp_mid"), null, .{});
        pub const sdpMLineIndex = bridge.accessor(fieldGetter(RTCIceCandidate, "_sdp_m_line_index"), null, .{});
        pub const foundation = bridge.accessor(parsedGetter("foundation"), null, .{});
        pub const component = bridge.accessor(parsedGetter("component"), null, .{});
        pub const priority = bridge.accessor(parsedGetter("priority"), null, .{});
        pub const address = bridge.accessor(parsedGetter("address"), null, .{});
        pub const protocol = bridge.accessor(parsedGetter("protocol"), null, .{});
        pub const port = bridge.accessor(parsedGetter("port"), null, .{});
        pub const @"type" = bridge.accessor(parsedGetter("cand_type"), null, .{});
        pub const tcpType = bridge.accessor(parsedGetter("tcp_type"), null, .{});
        pub const relatedAddress = bridge.accessor(parsedGetter("related_address"), null, .{});
        pub const relatedPort = bridge.accessor(parsedGetter("related_port"), null, .{});
        pub const usernameFragment = bridge.accessor(fieldGetter(RTCIceCandidate, "_username_fragment"), null, .{});
        pub const toJSON = bridge.function(RTCIceCandidate.toJSON, .{});
    };
};

pub const RTCPeerConnectionIceEvent = struct {
    pub const Proto = Event;

    _proto: *Event,
    _candidate: ?*RTCIceCandidate = null,
    _url: ?[]const u8 = null,

    const EventInit = Event.inheritOptions(RTCPeerConnectionIceEvent, struct {
        candidate: ?*RTCIceCandidate = null,
        url: ?[]const u8 = null,
    });

    fn constructor(typ: []const u8, opts_: ?EventInit, page: *Page) !*RTCPeerConnectionIceEvent {
        const arena = try page.getArena(.tiny, "RTCPeerConnectionIceEvent");
        errdefer arena.release();
        const type_str = try String.init(arena.allocator(), typ, .{});
        return initWithTrusted(arena, type_str, opts_ orelse .{}, false, page);
    }

    pub fn initTrusted(typ: String, candidate: ?*RTCIceCandidate, page: *Page) !*RTCPeerConnectionIceEvent {
        const arena = try page.getArena(.tiny, "RTCPeerConnectionIceEvent.trusted");
        errdefer arena.release();
        return initWithTrusted(arena, typ, .{ .candidate = candidate }, true, page);
    }

    fn initWithTrusted(arena: *lp.Arena, typ: String, opts: EventInit, trusted: bool, page: *Page) !*RTCPeerConnectionIceEvent {
        const url = if (opts.url) |u| try arena.dupe(u8, u) else null;
        const event = try page.factory.event(arena, typ, RTCPeerConnectionIceEvent{
            ._proto = undefined,
            ._candidate = opts.candidate,
            ._url = url,
        });
        if (opts.candidate) |c| c.acquireRef();
        Event.populatePrototypes(event, opts, trusted);
        return event;
    }

    pub fn deinit(self: *RTCPeerConnectionIceEvent, group: *PageGroup) void {
        if (self._candidate) |c| c.releaseRef(group);
    }

    pub fn asEvent(self: *RTCPeerConnectionIceEvent) *Event {
        return self._proto;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCPeerConnectionIceEvent);
        pub const Meta = struct {
            pub const name = "RTCPeerConnectionIceEvent";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(RTCPeerConnectionIceEvent.constructor, .{});
        pub const candidate = bridge.accessor(fieldGetter(RTCPeerConnectionIceEvent, "_candidate"), null, .{});
        pub const url = bridge.accessor(fieldGetter(RTCPeerConnectionIceEvent, "_url"), null, .{});
    };
};

pub const RTCDataChannel = struct {
    pub const Proto = EventTarget;

    _proto: *EventTarget,
    _pc: *RTCPeerConnection,
    _label: []const u8,
    _ordered: bool = true,
    _max_packet_life_time: ?u16 = null,
    _max_retransmits: ?u16 = null,
    _protocol: []const u8 = "",
    _negotiated: bool = false,
    _id: ?u16 = null,
    _ready_state: ReadyState = .connecting,
    _buffered_amount_low_threshold: u32 = 0,
    _binary_type: BinaryType = .arraybuffer,

    const ReadyState = enum { connecting, open, closing, closed };
    const BinaryType = enum { arraybuffer, blob };

    pub fn asEventTarget(self: *RTCDataChannel) *EventTarget {
        return self._proto;
    }
    pub fn acquireRef(self: *RTCDataChannel) void {
        self._pc.acquireRef();
    }
    pub fn releaseRef(self: *RTCDataChannel, group: *PageGroup) void {
        self._pc.releaseRef(group);
    }
    fn getBufferedAmount(_: *const RTCDataChannel) u32 {
        return 0;
    }
    fn setBufferedAmountLowThreshold(self: *RTCDataChannel, value: u32) void {
        self._buffered_amount_low_threshold = value;
    }
    fn setBinaryType(self: *RTCDataChannel, value: []const u8) !void {
        self._binary_type = std.meta.stringToEnum(BinaryType, value) orelse return error.SyntaxError;
    }
    fn send(self: *RTCDataChannel, _: js.Value) !void {
        if (self._ready_state != .open) return error.InvalidStateError;
    }
    fn close(self: *RTCDataChannel) void {
        self._ready_state = .closed;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCDataChannel);
        pub const Meta = struct {
            pub const name = "RTCDataChannel";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const label = bridge.accessor(fieldGetter(RTCDataChannel, "_label"), null, .{});
        pub const ordered = bridge.accessor(fieldGetter(RTCDataChannel, "_ordered"), null, .{});
        pub const maxPacketLifeTime = bridge.accessor(fieldGetter(RTCDataChannel, "_max_packet_life_time"), null, .{});
        pub const maxRetransmits = bridge.accessor(fieldGetter(RTCDataChannel, "_max_retransmits"), null, .{});
        pub const protocol = bridge.accessor(fieldGetter(RTCDataChannel, "_protocol"), null, .{});
        pub const negotiated = bridge.accessor(fieldGetter(RTCDataChannel, "_negotiated"), null, .{});
        pub const id = bridge.accessor(fieldGetter(RTCDataChannel, "_id"), null, .{});
        pub const readyState = bridge.accessor(tagNameGetter(RTCDataChannel, "_ready_state"), null, .{});
        pub const bufferedAmount = bridge.accessor(RTCDataChannel.getBufferedAmount, null, .{});
        pub const bufferedAmountLowThreshold = bridge.accessor(fieldGetter(RTCDataChannel, "_buffered_amount_low_threshold"), RTCDataChannel.setBufferedAmountLowThreshold, .{});
        pub const binaryType = bridge.accessor(tagNameGetter(RTCDataChannel, "_binary_type"), RTCDataChannel.setBinaryType, .{});
        pub const onopen = EventTarget.handlerAccessor(RTCDataChannel, "open");
        pub const onmessage = EventTarget.handlerAccessor(RTCDataChannel, "message");
        pub const onclose = EventTarget.handlerAccessor(RTCDataChannel, "close");
        pub const onclosing = EventTarget.handlerAccessor(RTCDataChannel, "closing");
        pub const onerror = EventTarget.handlerAccessor(RTCDataChannel, "error");
        pub const onbufferedamountlow = EventTarget.handlerAccessor(RTCDataChannel, "bufferedamountlow");
        pub const send = bridge.function(RTCDataChannel.send, .{});
        pub const close = bridge.function(RTCDataChannel.close, .{});
    };
};

pub const RTCPeerConnection = struct {
    pub const Proto = EventTarget;

    _proto: *EventTarget,
    _rc: lp.RC = .{},
    _arena: *lp.Arena,
    _frame: js.FrameHandle,
    _page_group: *PageGroup,
    _signaling_state: SignalingState = .stable,
    _ice_gathering_state: IceGatheringState = .new,
    _ice_connection_state: IceConnectionState = .new,
    _connection_state: ConnectionState = .new,
    _can_trickle_ice_candidates: ?bool = null,
    _bundle_policy: BundlePolicy = .balanced,
    _ice_transport_policy: IceTransportPolicy = .all,
    _rtcp_mux_policy: RtcpMuxPolicy = .require,
    _ice_candidate_pool_size: u8 = 0,
    _ice_servers: std.ArrayList(StoredIceServer) = .empty,
    _current_local_description: ?*RTCSessionDescription = null,
    _pending_local_description: ?*RTCSessionDescription = null,
    _current_remote_description: ?*RTCSessionDescription = null,
    _pending_remote_description: ?*RTCSessionDescription = null,
    _data_channels: std.ArrayList(*RTCDataChannel) = .empty,
    _transceivers: std.ArrayList(Transceiver) = .empty,
    _conn_id: u64,
    _ice_generation: u32 = 0,
    _sdp_version: u32 = 2,
    _gathering_token: u32 = 0,
    _negotiation_needed_queued: bool = false,

    const SignalingState = enum { stable, @"have-local-offer", @"have-remote-offer", @"have-local-pranswer", @"have-remote-pranswer", closed };
    const IceGatheringState = enum { new, gathering, complete };
    const IceConnectionState = enum { new, checking, connected, completed, failed, disconnected, closed };
    const ConnectionState = enum { new, connecting, connected, disconnected, failed, closed };
    const BundlePolicy = enum { balanced, @"max-compat", @"max-bundle" };
    const IceTransportPolicy = enum { all, relay };
    const RtcpMuxPolicy = enum { require, negotiate };
    const MediaKind = enum { audio, video };
    const Direction = enum { sendrecv, sendonly, recvonly, inactive, stopped };

    const StoredIceServer = struct {
        urls: []const []const u8,
        username: ?[]const u8 = null,
        credential: ?[]const u8 = null,
    };
    const Transceiver = struct {
        kind: MediaKind,
        direction: Direction = .sendrecv,
        current_direction: ?Direction = null,
        mid: ?[]const u8 = null,
        stopped: bool = false,
    };
    const Urls = union(enum) { list: []const []const u8, one: []const u8 };
    const IceServerInit = struct {
        credential: ?[]const u8 = null,
        url: ?[]const u8 = null,
        urls: ?Urls = null,
        username: ?[]const u8 = null,
    };
    const ConfigInit = struct {
        bundlePolicy: ?[]const u8 = null,
        iceCandidatePoolSize: u8 = 0,
        iceServers: ?[]const IceServerInit = null,
        iceTransportPolicy: ?[]const u8 = null,
        rtcpMuxPolicy: ?[]const u8 = null,
    };
    const DataChannelInit = struct {
        id: ?u16 = null,
        maxPacketLifeTime: ?u16 = null,
        maxRetransmits: ?u16 = null,
        negotiated: bool = false,
        ordered: bool = true,
        protocol: []const u8 = "",
    };
    const TransceiverInit = struct { direction: ?[]const u8 = null };
    const OfferOptions = struct {
        iceRestart: bool = false,
        offerToReceiveAudio: bool = false,
        offerToReceiveVideo: bool = false,
    };

    fn constructor(config_: ?ConfigInit, frame: *Frame) !*RTCPeerConnection {
        const cfg = config_ orelse ConfigInit{};
        const bundle_policy = if (cfg.bundlePolicy) |s| std.meta.stringToEnum(BundlePolicy, s) orelse return error.TypeError else BundlePolicy.balanced;
        const ice_transport_policy = if (cfg.iceTransportPolicy) |s| std.meta.stringToEnum(IceTransportPolicy, s) orelse return error.TypeError else IceTransportPolicy.all;
        const rtcp_mux_policy = if (cfg.rtcpMuxPolicy) |s| std.meta.stringToEnum(RtcpMuxPolicy, s) orelse return error.TypeError else RtcpMuxPolicy.require;

        const arena = try frame.getArena(.medium, "RTCPeerConnection");
        errdefer arena.release();
        const alloc = arena.allocator();

        const self = try frame._factory.eventTargetWithAllocator(alloc, RTCPeerConnection{
            ._proto = undefined,
            ._arena = arena,
            ._frame = frame.handle(),
            ._page_group = frame.page_group,
            ._bundle_policy = bundle_policy,
            ._ice_transport_policy = ice_transport_policy,
            ._rtcp_mux_policy = rtcp_mux_policy,
            ._ice_candidate_pool_size = cfg.iceCandidatePoolSize,
            ._conn_id = next_conn_id.fetchAdd(1, .monotonic),
        });

        if (cfg.iceServers) |servers| {
            for (servers) |srv| {
                const raw_urls: []const []const u8 = if (srv.urls) |u| switch (u) {
                    .list => |l| l,
                    .one => |o| &[_][]const u8{o},
                } else if (srv.url) |u| &[_][]const u8{u} else return error.TypeError;

                const urls = try alloc.alloc([]const u8, raw_urls.len);
                for (raw_urls, 0..) |u, i| urls[i] = try alloc.dupe(u8, u);
                try self._ice_servers.append(alloc, .{
                    .urls = urls,
                    .username = if (srv.username) |u| try alloc.dupe(u8, u) else null,
                    .credential = if (srv.credential) |c| try alloc.dupe(u8, c) else null,
                });
            }
        }
        return self;
    }

    pub fn asEventTarget(self: *RTCPeerConnection) *EventTarget {
        return self._proto;
    }
    pub fn acquireRef(self: *RTCPeerConnection) void {
        self._rc.acquire();
    }
    pub fn releaseRef(self: *RTCPeerConnection, group: *PageGroup) void {
        self._rc.release(self, group);
    }

    pub fn deinit(self: *RTCPeerConnection, group: *PageGroup) void {
        for (self._data_channels.items) |dc| group.removeTarget(dc.asEventTarget());
        setDescSlot(&self._current_local_description, null, group);
        setDescSlot(&self._pending_local_description, null, group);
        setDescSlot(&self._current_remote_description, null, group);
        setDescSlot(&self._pending_remote_description, null, group);
        group.removeTarget(self.asEventTarget());
        self._arena.release();
    }

    fn setDescSlot(slot: *?*RTCSessionDescription, next: ?*RTCSessionDescription, group: *PageGroup) void {
        if (next) |d| d.acquireRef();
        if (slot.*) |old| old.releaseRef(group);
        slot.* = next;
    }

    fn getLocalDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
        return self._pending_local_description orelse self._current_local_description;
    }
    fn getRemoteDescription(self: *const RTCPeerConnection) ?*RTCSessionDescription {
        return self._pending_remote_description orelse self._current_remote_description;
    }
    fn getSctp(_: *const RTCPeerConnection) ?*RTCDataChannel {
        return null;
    }

    fn getConfiguration(self: *const RTCPeerConnection, frame: *Frame) !js.Object {
        const local = frame.js.local.?;
        const obj = local.newObject();
        const servers = local.newArray(@intCast(self._ice_servers.items.len));
        for (self._ice_servers.items, 0..) |srv, i| {
            const s = local.newObject();
            _ = try s.set("urls", srv.urls, .{});
            if (srv.username) |u| _ = try s.set("username", u, .{});
            if (srv.credential) |c| _ = try s.set("credential", c, .{});
            _ = try servers.set(@intCast(i), s, .{});
        }
        _ = try obj.set("bundlePolicy", @tagName(self._bundle_policy), .{});
        _ = try obj.set("certificates", local.newArray(0), .{});
        _ = try obj.set("iceCandidatePoolSize", self._ice_candidate_pool_size, .{});
        _ = try obj.set("iceServers", servers, .{});
        _ = try obj.set("iceTransportPolicy", @tagName(self._ice_transport_policy), .{});
        _ = try obj.set("rtcpMuxPolicy", @tagName(self._rtcp_mux_policy), .{});
        return obj;
    }

    fn createDataChannel(self: *RTCPeerConnection, label: []const u8, opts_: ?DataChannelInit, frame: *Frame) !*RTCDataChannel {
        if (self._signaling_state == .closed) return error.InvalidStateError;
        const opts = opts_ orelse DataChannelInit{};
        if (label.len > 65535 or opts.protocol.len > 65535) return error.TypeError;
        if (opts.maxPacketLifeTime != null and opts.maxRetransmits != null) return error.TypeError;
        if (opts.id) |id_val| {
            if (id_val == 65535) return error.TypeError;
        }
        if (opts.negotiated and opts.id == null) return error.TypeError;

        const alloc = self._arena.allocator();
        const dc = try frame._factory.eventTargetWithAllocator(alloc, RTCDataChannel{
            ._proto = undefined,
            ._pc = self,
            ._label = try alloc.dupe(u8, label),
            ._ordered = opts.ordered,
            ._max_packet_life_time = opts.maxPacketLifeTime,
            ._max_retransmits = opts.maxRetransmits,
            ._protocol = try alloc.dupe(u8, opts.protocol),
            ._negotiated = opts.negotiated,
            ._id = opts.id,
        });
        try self._data_channels.append(alloc, dc);
        if (!opts.negotiated) self.queueNegotiationNeeded();
        return dc;
    }

    fn addTransceiver(self: *RTCPeerConnection, track_or_kind: js.Value, init_: ?TransceiverInit, frame: *Frame) !js.Object {
        if (self._signaling_state == .closed) return error.InvalidStateError;
        const kind: MediaKind = blk: {
            const raw: []const u8 = if (track_or_kind.isString()) |s|
                try s.toSlice()
            else if (track_or_kind.isObject()) kblk: {
                const kv = try track_or_kind.toObject().get("kind");
                break :kblk try (kv.isString() orelse return error.TypeError).toSlice();
            } else return error.TypeError;
            break :blk std.meta.stringToEnum(MediaKind, raw) orelse return error.TypeError;
        };

        const direction: Direction = if (init_) |i|
            if (i.direction) |d| std.meta.stringToEnum(Direction, d) orelse return error.TypeError else .sendrecv
        else
            .sendrecv;

        const alloc = self._arena.allocator();
        const idx = self._transceivers.items.len;
        try self._transceivers.append(alloc, .{ .kind = kind, .direction = direction, .stopped = direction == .stopped });
        self.queueNegotiationNeeded();
        return makeTransceiverJs(frame.js.local.?, &self._transceivers.items[idx]);
    }

    fn makeRtpEndpointJs(local: *const js.Local, include_dtmf: bool) !js.Object {
        const obj = local.newObject();
        _ = try obj.set("track", @as(?[]const u8, null), .{});
        _ = try obj.set("transport", @as(?[]const u8, null), .{});
        if (include_dtmf) _ = try obj.set("dtmf", @as(?[]const u8, null), .{});
        return obj;
    }

    fn makeTransceiverJs(local: *const js.Local, tr: *const Transceiver) !js.Object {
        const obj = local.newObject();
        _ = try obj.set("mid", tr.mid, .{});
        _ = try obj.set("direction", @tagName(tr.direction), .{});
        _ = try obj.set("currentDirection", if (tr.current_direction) |d| @tagName(d) else @as(?[]const u8, null), .{});
        _ = try obj.set("stopped", tr.stopped, .{});
        _ = try obj.set("sender", try makeRtpEndpointJs(local, true), .{});
        _ = try obj.set("receiver", try makeRtpEndpointJs(local, false), .{});
        return obj;
    }

    fn getTransceivers(self: *const RTCPeerConnection, frame: *Frame) !js.Array {
        const local = frame.js.local.?;
        const arr = local.newArray(@intCast(self._transceivers.items.len));
        for (self._transceivers.items, 0..) |*tr, i| _ = try arr.set(@intCast(i), try makeTransceiverJs(local, tr), .{});
        return arr;
    }

    fn getEndpoints(self: *const RTCPeerConnection, frame: *Frame, include_dtmf: bool) !js.Array {
        const local = frame.js.local.?;
        const arr = local.newArray(@intCast(self._transceivers.items.len));
        for (0..self._transceivers.items.len) |i| _ = try arr.set(@intCast(i), try makeRtpEndpointJs(local, include_dtmf), .{});
        return arr;
    }

    fn getSenders(self: *const RTCPeerConnection, frame: *Frame) !js.Array {
        return self.getEndpoints(frame, true);
    }

    fn getReceivers(self: *const RTCPeerConnection, frame: *Frame) !js.Array {
        return self.getEndpoints(frame, false);
    }

    fn getStats(_: *const RTCPeerConnection, frame: *Frame) !js.Promise {
        const local = frame.js.local.?;
        const map_ctor = (try frame.js.globalObject(local).getFunction("Map")) orelse return error.InvalidStateError;
        return local.resolvePromise(try map_ctor.newInstanceThrow());
    }

    fn close(self: *RTCPeerConnection) void {
        if (self._signaling_state == .closed) return;
        self._gathering_token +%= 1;
        self._signaling_state = .closed;
        self._ice_connection_state = .closed;
        self._connection_state = .closed;
        for (self._data_channels.items) |dc| dc._ready_state = .closed;
    }

    fn parseOfferOptions(val: ?js.Value) !OfferOptions {
        const v = val orelse return .{};
        if (v.isNullOrUndefined()) return .{};
        if (!v.isObject()) return error.TypeError;
        const obj = v.toObject();
        return .{
            .iceRestart = if (obj.has("iceRestart")) (try obj.get("iceRestart")).toBool() else false,
            .offerToReceiveAudio = if (obj.has("offerToReceiveAudio")) (try obj.get("offerToReceiveAudio")).toBool() else false,
            .offerToReceiveVideo = if (obj.has("offerToReceiveVideo")) (try obj.get("offerToReceiveVideo")).toBool() else false,
        };
    }

    fn finishMaybeLegacy(local: *const js.Local, promise: js.Promise, on_ok_val: ?js.Value, on_err_val: ?js.Value) !js.Promise {
        const ok_v = on_ok_val orelse return promise;
        if (!ok_v.isFunction()) return promise;
        const on_ok = js.Function{ .local = local, .handle = @ptrCast(ok_v.handle) };
        if (on_err_val) |err_v| {
            if (err_v.isFunction()) {
                return promise.thenAndCatch(on_ok, .{ .local = local, .handle = @ptrCast(err_v.handle) });
            }
        }
        const handle = js.v8.v8__Promise__Then(promise.handle, local.handle, on_ok.handle) orelse return error.PromiseChainFailed;
        return .{ .local = local, .handle = handle };
    }

    fn makeDescriptionInitJs(local: *const js.Local, sdp_type: SdpType, sdp: []const u8) !js.Object {
        const obj = local.newObject();
        _ = try obj.set("type", @tagName(sdp_type), .{});
        _ = try obj.set("sdp", sdp, .{});
        return obj;
    }

    fn createOffer(self: *RTCPeerConnection, arg0: ?js.Value, arg1: ?js.Value, arg2: ?js.Value, frame: *Frame) !js.Promise {
        const local = frame.js.local.?;
        const is_legacy = if (arg0) |v| v.isFunction() else false;
        const opts_val = if (is_legacy) arg2 else arg0;

        const promise: js.Promise = blk: {
            if (self._signaling_state == .closed) {
                break :blk local.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } });
            }
            const opts = parseOfferOptions(opts_val) catch {
                break :blk local.rejectPromise(.{ .type_error = "Invalid RTCOfferOptions" });
            };
            if (opts.iceRestart) {
                self._ice_generation +%= 1;
                self._sdp_version +%= 1;
            }
            const sdp = try self.buildOfferSdp(frame.call_arena, frame.page.session, opts);
            break :blk try local.resolvePromise(try makeDescriptionInitJs(local, .offer, sdp));
        };
        return finishMaybeLegacy(local, promise, if (is_legacy) arg0 else null, arg1);
    }

    fn createAnswer(self: *RTCPeerConnection, arg0: ?js.Value, arg1: ?js.Value, frame: *Frame) !js.Promise {
        const local = frame.js.local.?;
        const is_legacy = if (arg0) |v| v.isFunction() else false;

        const promise: js.Promise = blk: {
            if (self._signaling_state != .@"have-remote-offer" and self._signaling_state != .@"have-local-pranswer") {
                break :blk local.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } });
            }
            const remote = self.getRemoteDescription() orelse {
                break :blk local.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } });
            };
            const sdp = try self.buildAnswerSdp(frame.call_arena, frame.page.session, remote._sdp);
            break :blk try local.resolvePromise(try makeDescriptionInitJs(local, .answer, sdp));
        };
        return finishMaybeLegacy(local, promise, if (is_legacy) arg0 else null, arg1);
    }

    fn extractSessionDescription(val: js.Value) !struct { sdp_type: SdpType, sdp: []const u8 } {
        if (!val.isObject()) return error.TypeError;
        const obj = val.toObject();
        const type_val = try obj.get("type");
        const type_str = (type_val.isString() orelse return error.TypeError).toSlice() catch return error.TypeError;
        const sdp_type = std.meta.stringToEnum(SdpType, type_str) orelse return error.TypeError;
        const sdp: []const u8 = if (obj.has("sdp")) blk: {
            const sdp_val = try obj.get("sdp");
            break :blk if (sdp_val.isUndefined()) "" else try sdp_val.toStringSlice();
        } else "";
        return .{ .sdp_type = sdp_type, .sdp = sdp };
    }

    fn setLocalDescription(self: *RTCPeerConnection, arg0: ?js.Value, arg1: ?js.Value, arg2: ?js.Value, frame: *Frame) !js.Promise {
        return self.setDescription(true, arg0, arg1, arg2, frame);
    }

    fn setRemoteDescription(self: *RTCPeerConnection, desc_val: js.Value, arg1: ?js.Value, arg2: ?js.Value, frame: *Frame) !js.Promise {
        return self.setDescription(false, desc_val, arg1, arg2, frame);
    }

    fn setDescription(self: *RTCPeerConnection, comptime is_local: bool, desc_val: ?js.Value, arg1: ?js.Value, arg2: ?js.Value, frame: *Frame) !js.Promise {
        const local = frame.js.local.?;
        const promise = self.applyDescription(is_local, desc_val, frame) catch |err| switch (err) {
            error.TypeError => local.rejectPromise(.{ .type_error = "Invalid RTCSessionDescriptionInit" }),
            error.InvalidStateError => local.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } }),
            else => return err,
        };
        return finishMaybeLegacy(local, promise, arg1, arg2);
    }

    fn applyDescription(self: *RTCPeerConnection, comptime is_local: bool, desc_val: ?js.Value, frame: *Frame) !js.Promise {
        if (self._signaling_state == .closed) return error.InvalidStateError;
        var sdp_type: SdpType = undefined;
        var sdp: []const u8 = "";

        if (is_local and (desc_val == null or desc_val.?.isNullOrUndefined())) {
            switch (self._signaling_state) {
                .stable, .@"have-local-offer" => {
                    sdp_type = .offer;
                    sdp = try self.buildOfferSdp(frame.call_arena, frame.page.session, .{});
                },
                .@"have-remote-offer", .@"have-local-pranswer" => {
                    const remote = self.getRemoteDescription() orelse return error.InvalidStateError;
                    sdp_type = .answer;
                    sdp = try self.buildAnswerSdp(frame.call_arena, frame.page.session, remote._sdp);
                },
                else => return error.InvalidStateError,
            }
        } else {
            const parsed = try extractSessionDescription(desc_val orelse return error.TypeError);
            sdp_type = parsed.sdp_type;
            sdp = parsed.sdp;
            if (is_local and sdp.len == 0) {
                if (sdp_type == .offer) {
                    sdp = try self.buildOfferSdp(frame.call_arena, frame.page.session, .{});
                } else if (sdp_type == .answer) {
                    const remote = self.getRemoteDescription() orelse return error.InvalidStateError;
                    sdp = try self.buildAnswerSdp(frame.call_arena, frame.page.session, remote._sdp);
                }
            }
        }

        const prev_sig = self._signaling_state;
        const group = frame.page_group;
        const own_offer: SignalingState = if (is_local) .@"have-local-offer" else .@"have-remote-offer";
        const other_offer: SignalingState = if (is_local) .@"have-remote-offer" else .@"have-local-offer";
        const own_pranswer: SignalingState = if (is_local) .@"have-local-pranswer" else .@"have-remote-pranswer";
        const pending_own = if (is_local) &self._pending_local_description else &self._pending_remote_description;
        const current_own = if (is_local) &self._current_local_description else &self._current_remote_description;
        const pending_other = if (is_local) &self._pending_remote_description else &self._pending_local_description;
        const current_other = if (is_local) &self._current_remote_description else &self._current_local_description;

        switch (sdp_type) {
            .offer => {
                if (prev_sig != .stable and prev_sig != own_offer) return error.InvalidStateError;
                setDescSlot(pending_own, try RTCSessionDescription.create(frame.page, .offer, sdp), group);
                self._signaling_state = own_offer;
            },
            .pranswer => {
                if (prev_sig != other_offer and prev_sig != own_pranswer) return error.InvalidStateError;
                setDescSlot(pending_own, try RTCSessionDescription.create(frame.page, .pranswer, sdp), group);
                self._signaling_state = own_pranswer;
            },
            .answer => {
                if (prev_sig != other_offer and prev_sig != own_pranswer) return error.InvalidStateError;
                setDescSlot(current_own, try RTCSessionDescription.create(frame.page, .answer, sdp), group);
                setDescSlot(current_other, pending_other.*, group);
                setDescSlot(pending_own, null, group);
                setDescSlot(pending_other, null, group);
                self._signaling_state = .stable;
            },
            .rollback => {
                if (prev_sig != own_offer and prev_sig != own_pranswer) return error.InvalidStateError;
                setDescSlot(pending_own, null, group);
                self._signaling_state = .stable;
            },
        }

        if (!is_local and sdp_type != .rollback) {
            self._can_trickle_ice_candidates = std.mem.find(u8, sdp, "a=ice-options:trickle") != null;
        }
        if (self._signaling_state != prev_sig) self.dispatchSimpleEvent(frame, "signalingstatechange");
        if (self._signaling_state != .closed and is_local and sdp_type != .rollback and hasMediaSection(sdp)) try self.startIceGathering(frame, sdp);
        return frame.js.local.?.resolvePromise(js.Undefined{});
    }

    fn addIceCandidate(self: *RTCPeerConnection, arg0: ?js.Value, arg1: ?js.Value, arg2: ?js.Value, frame: *Frame) !js.Promise {
        const local = frame.js.local.?;
        const promise: js.Promise = blk: {
            if (self._signaling_state == .closed or self.getRemoteDescription() == null) {
                break :blk local.rejectPromise(.{ .dom_exception = .{ .err = error.InvalidStateError } });
            }
            if (arg0) |v| {
                if (!v.isNullOrUndefined()) {
                    if (!v.isObject()) break :blk local.rejectPromise(.{ .type_error = "Invalid RTCIceCandidateInit" });
                    const obj = v.toObject();
                    const cand_str: []const u8 = if (obj.has("candidate")) cblk: {
                        const cv = obj.get("candidate") catch break :cblk "";
                        break :cblk if (cv.isNullOrUndefined()) "" else cv.toStringSlice() catch "";
                    } else "";
                    const has_mid = obj.has("sdpMid") and if (obj.get("sdpMid")) |mv| !mv.isNullOrUndefined() else |_| false;
                    const has_idx = obj.has("sdpMLineIndex") and if (obj.get("sdpMLineIndex")) |iv| !iv.isNullOrUndefined() else |_| false;
                    if (cand_str.len > 0 and !has_mid and !has_idx) {
                        break :blk local.rejectPromise(.{ .type_error = "sdpMid and sdpMLineIndex are both null" });
                    }
                }
            }
            break :blk try local.resolvePromise(js.Undefined{});
        };
        return finishMaybeLegacy(local, promise, arg1, arg2);
    }

    fn generateCertificate(keygen_algorithm: js.Value, frame: *Frame) !js.Promise {
        const local = frame.js.local.?;
        if (keygen_algorithm.isNullOrUndefined() or (!keygen_algorithm.isObject() and keygen_algorithm.isString() == null)) {
            return local.rejectPromise(.{ .dom_exception = .{ .err = error.NotSupported } });
        }
        const perf = frame.window._performance;
        const now_ms = @as(f64, @floatFromInt(perf._time_origin_unix)) / 1000.0 + perf.now();

        const cert = local.newObject();
        _ = try cert.set("expires", @floor(now_ms + default_cert_lifetime_ms), .{});
        const fn_handle = js.v8.v8__Function__New__DEFAULT(local.handle, certGetFingerprints).?;
        js.v8.v8__Function__SetName(fn_handle, try local.isolate.initStringHandle("getFingerprints"));
        _ = try cert.set("getFingerprints", js.Function{ .local = local, .handle = fn_handle }, .{});
        return local.resolvePromise(cert);
    }

    fn certGetFingerprints(info: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
        const isolate = js.v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
        var caller: js.Caller = undefined;
        if (!caller.init(isolate)) return;
        defer caller.deinit();

        const local = &caller.local;
        const mat = SessionMaterial.forSession(caller.local.ctx.execution.session, 0, 0);
        const arr = local.newArray(1);
        const entry = local.newObject();
        _ = entry.set("algorithm", "sha-256", .{}) catch return;
        _ = entry.set("value", mat.fingerprint[0..], .{}) catch return;
        _ = arr.set(0, entry, .{}) catch return;

        var rv: js.v8.ReturnValue = undefined;
        js.v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
        js.v8.v8__ReturnValue__Set(rv, @ptrCast(arr.handle));
    }

    fn dispatchSimpleEvent(self: *RTCPeerConnection, frame: *Frame, typ: []const u8) void {
        const target = self.asEventTarget();
        if (!frame._event_manager.hasDirectListeners(target, typ)) return;
        const event = Event.initTrusted(String.wrap(typ), .{}, frame.page) catch |err| {
            log.debug(.js, "webrtc event init", .{ .err = err });
            return;
        };
        frame._event_manager.dispatchDirect(target, event, .{ .context = "webrtc" }) catch |err| {
            log.debug(.js, "webrtc event dispatch", .{ .err = err });
        };
    }

    fn dispatchIceEvent(self: *RTCPeerConnection, frame: *Frame, candidate: ?*RTCIceCandidate) void {
        const target = self.asEventTarget();
        if (!frame._event_manager.hasDirectListeners(target, "icecandidate")) return;
        const event = RTCPeerConnectionIceEvent.initTrusted(comptime .wrap("icecandidate"), candidate, frame.page) catch |err| {
            log.debug(.js, "webrtc icecandidate", .{ .err = err });
            return;
        };
        frame._event_manager.dispatchDirect(target, event.asEvent(), .{ .context = "webrtc icecandidate" }) catch |err| {
            log.debug(.js, "webrtc icecandidate", .{ .err = err });
        };
    }

    fn queueNegotiationNeeded(self: *RTCPeerConnection) void {
        if (self._negotiation_needed_queued or self._signaling_state == .closed) return;
        const frame = self._frame.get() orelse return;
        self.scheduleTask(frame, .negotiation_needed) catch return;
        self._negotiation_needed_queued = true;
    }

    fn startIceGathering(self: *RTCPeerConnection, frame: *Frame, sdp: []const u8) !void {
        self._gathering_token +%= 1;
        const token = self._gathering_token;
        const prev_state = self._ice_gathering_state;
        self._ice_gathering_state = .gathering;
        if (prev_state != .gathering) self.dispatchSimpleEvent(frame, "icegatheringstatechange");
        if (self._signaling_state == .closed or self._gathering_token != token) return;

        const alloc = self._arena.allocator();
        try self.scheduleTask(frame, .{ .ice_candidate = .{
            .token = token,
            .mid = try alloc.dupe(u8, extractFirstSdpAttr(sdp, "a=mid:") orelse "0"),
            .ufrag = if (extractFirstSdpAttr(sdp, "a=ice-ufrag:")) |u| try alloc.dupe(u8, u) else null,
        } });
    }

    fn scheduleTask(self: *RTCPeerConnection, frame: *Frame, kind: ScheduledTask.Kind) !void {
        const task = try frame._factory.create(ScheduledTask{ .pc = self, .kind = kind });
        errdefer frame._factory.destroy(task);
        self.acquireRef();
        errdefer self.releaseRef(frame.page_group);
        try frame.js.scheduler.add(task, ScheduledTask.run, 0, .{
            .name = "RTCPeerConnection.task",
            .finalizer = ScheduledTask.cancelled,
        });
    }

    fn emitHostCandidate(self: *RTCPeerConnection, frame: *Frame, group: *PageGroup, info: ScheduledTask.IceInfo) !void {
        const mat = SessionMaterial.forSession(frame.page.session, self._conn_id, self._ice_generation);
        const ufrag = info.ufrag orelse mat.ufrag[0..];
        const alloc = group.session.browser.app.allocator;
        const cand_line = try std.fmt.allocPrint(alloc, "candidate:{s} 1 udp {d} {s} {d} typ host generation 0 ufrag {s} network-cost 999", .{
            mat.foundation[0..], host_udp_priority, mat.mdns_host[0..], mat.port, ufrag,
        });
        defer alloc.free(cand_line);
        if (self.getLocalDescription()) |desc| {
            desc.appendCandidateLine(cand_line) catch |err| log.debug(.js, "webrtc append candidate", .{ .err = err });
        }
        if (frame._event_manager.hasDirectListeners(self.asEventTarget(), "icecandidate")) {
            const cand = try RTCIceCandidate.create(frame.page, .{
                .candidate = cand_line,
                .sdpMid = info.mid,
                .sdpMLineIndex = 0,
                .usernameFragment = ufrag,
            });
            cand.acquireRef();
            defer cand.releaseRef(group);
            self.dispatchIceEvent(frame, cand);
        }
    }

    const ScheduledTask = struct {
        pc: *RTCPeerConnection,
        kind: Kind,

        const IceInfo = struct { token: u32, mid: []const u8, ufrag: ?[]const u8 };
        const Kind = union(enum) { negotiation_needed, ice_candidate: IceInfo, ice_complete: u32 };

        fn run(ctx: *anyopaque) !?u32 {
            const task: *ScheduledTask = @ptrCast(@alignCast(ctx));
            const self = task.pc;
            const kind = task.kind;
            const group = self._page_group;
            group.factory.destroy(task);
            defer self.releaseRef(group);

            if (kind == .negotiation_needed) self._negotiation_needed_queued = false;
            if (self._signaling_state == .closed) return null;
            const frame = self._frame.get() orelse return null;

            switch (kind) {
                .negotiation_needed => if (self._signaling_state == .stable) self.dispatchSimpleEvent(frame, "negotiationneeded"),
                .ice_candidate => |info| {
                    if (self._gathering_token != info.token) return null;
                    if (self._ice_transport_policy == .all) {
                        self.emitHostCandidate(frame, group, info) catch |err| log.debug(.js, "webrtc host candidate", .{ .err = err });
                    }
                    if (self._signaling_state != .closed and self._gathering_token == info.token) {
                        self.scheduleTask(frame, .{ .ice_complete = info.token }) catch |err| log.debug(.js, "webrtc schedule ice", .{ .err = err });
                    }
                },
                .ice_complete => |token| {
                    if (self._gathering_token != token) return null;
                    self._ice_gathering_state = .complete;
                    self.dispatchSimpleEvent(frame, "icegatheringstatechange");
                    if (self._signaling_state == .closed or self._gathering_token != token) return null;
                    self.dispatchIceEvent(frame, null);
                },
            }
            return null;
        }

        fn cancelled(ctx: *anyopaque) void {
            const task: *ScheduledTask = @ptrCast(@alignCast(ctx));
            const self = task.pc;
            const group = self._page_group;
            if (task.kind == .negotiation_needed) self._negotiation_needed_queued = false;
            group.factory.destroy(task);
            self.releaseRef(group);
        }
    };

    const SdpSection = struct {
        kind: enum { audio, video, application },
        mid: []const u8,
        direction: Direction = .recvonly,
    };

    fn buildOfferSdp(self: *RTCPeerConnection, alloc: Allocator, session: *const Session, opts: OfferOptions) ![]const u8 {
        var sections: std.ArrayList(SdpSection) = .empty;
        var mid_num: usize = 0;
        var has_audio = false;
        var has_video = false;

        for (self._transceivers.items) |*tr| {
            if (tr.stopped) continue;
            if (tr.mid == null) tr.mid = try std.fmt.allocPrint(self._arena.allocator(), "{d}", .{mid_num});
            mid_num += 1;
            if (tr.kind == .audio) has_audio = true else has_video = true;
            try sections.append(alloc, .{
                .kind = if (tr.kind == .audio) .audio else .video,
                .mid = tr.mid.?,
                .direction = tr.direction,
            });
        }

        if (opts.offerToReceiveAudio and !has_audio) {
            try sections.append(alloc, .{ .kind = .audio, .mid = try std.fmt.allocPrint(alloc, "{d}", .{mid_num}), .direction = .recvonly });
            mid_num += 1;
        }
        if (opts.offerToReceiveVideo and !has_video) {
            try sections.append(alloc, .{ .kind = .video, .mid = try std.fmt.allocPrint(alloc, "{d}", .{mid_num}), .direction = .recvonly });
            mid_num += 1;
        }
        if (self._data_channels.items.len > 0) {
            try sections.append(alloc, .{ .kind = .application, .mid = try std.fmt.allocPrint(alloc, "{d}", .{mid_num}), .direction = .sendrecv });
        }

        return renderSdp(alloc, SessionMaterial.forSession(session, self._conn_id, self._ice_generation), self._sdp_version, "actpass", sections.items);
    }

    fn buildAnswerSdp(self: *RTCPeerConnection, alloc: Allocator, session: *const Session, remote_sdp: []const u8) ![]const u8 {
        var sections: std.ArrayList(SdpSection) = .empty;
        var cur_kind: ?@FieldType(SdpSection, "kind") = null;
        var cur_mid: ?[]const u8 = null;
        var cur_dir: Direction = .sendrecv;
        var idx: usize = 0;

        var it = std.mem.splitScalar(u8, remote_sdp, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (std.mem.startsWith(u8, line, "m=")) {
                if (cur_kind) |k| {
                    try sections.append(alloc, .{ .kind = k, .mid = cur_mid orelse try std.fmt.allocPrint(alloc, "{d}", .{idx}), .direction = answerDirection(cur_dir) });
                    idx += 1;
                }
                cur_mid = null;
                cur_dir = .sendrecv;
                cur_kind = if (std.mem.startsWith(u8, line, "m=audio "))
                    .audio
                else if (std.mem.startsWith(u8, line, "m=video "))
                    .video
                else if (std.mem.startsWith(u8, line, "m=application "))
                    .application
                else
                    null;
            } else if (std.mem.startsWith(u8, line, "a=mid:")) {
                cur_mid = line["a=mid:".len..];
            } else if (std.mem.startsWith(u8, line, "a=")) {
                if (std.meta.stringToEnum(Direction, line[2..])) |d| cur_dir = d;
            }
        }
        if (cur_kind) |k| {
            try sections.append(alloc, .{ .kind = k, .mid = cur_mid orelse try std.fmt.allocPrint(alloc, "{d}", .{idx}), .direction = answerDirection(cur_dir) });
        }

        return renderSdp(alloc, SessionMaterial.forSession(session, self._conn_id, self._ice_generation), self._sdp_version, "active", sections.items);
    }

    fn answerDirection(offer_dir: Direction) Direction {
        return switch (offer_dir) {
            .sendonly => .recvonly,
            .recvonly => .sendonly,
            .inactive, .stopped => .inactive,
            .sendrecv => .sendrecv,
        };
    }

    fn renderSdp(alloc: Allocator, mat: SessionMaterial, version: u32, setup_role: []const u8, sections: []const SdpSection) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        errdefer aw.deinit();
        const w = &aw.writer;

        // RFC 8829 §5.2.1 session header (dummy origin 127.0.0.1 per JSEP).
        try w.print("v=0\r\no=- {d} {d} IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n", .{ mat.session_id, version });
        if (sections.len > 0) {
            try w.writeAll("a=group:BUNDLE");
            for (sections) |sec| try w.print(" {s}", .{sec.mid});
            try w.writeAll("\r\n");
        }
        try w.writeAll("a=extmap-allow-mixed\r\na=msid-semantic: WMS\r\n");

        for (sections) |sec| {
            switch (sec.kind) {
                .audio => try writeAudioSection(w, mat, setup_role, sec.mid, @tagName(sec.direction)),
                .video => try writeVideoSection(w, mat, setup_role, sec.mid, @tagName(sec.direction)),
                .application => try writeApplicationSection(w, mat, setup_role, sec.mid),
            }
        }
        return aw.written();
    }

    fn writeIceDtlsHeader(w: *std.Io.Writer, mat: SessionMaterial, setup: []const u8, mid: []const u8) !void {
        try w.print(
            "a=ice-ufrag:{s}\r\na=ice-pwd:{s}\r\na=ice-options:trickle\r\na=fingerprint:sha-256 {s}\r\na=setup:{s}\r\na=mid:{s}\r\n",
            .{ mat.ufrag[0..], mat.pwd[0..], mat.fingerprint[0..], setup, mid },
        );
    }

    fn writeAudioSection(w: *std.Io.Writer, mat: SessionMaterial, setup: []const u8, mid: []const u8, dir: []const u8) !void {
        try w.writeAll("m=audio 9 UDP/TLS/RTP/SAVPF 111 63 9 0 8 13 110 126\r\nc=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n");
        try writeIceDtlsHeader(w, mat, setup, mid);
        try w.print(
            "a=extmap:1 urn:ietf:params:rtp-hdrext:ssrc-audio-level\r\n" ++
                "a=extmap:2 http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time\r\n" ++
                "a=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n" ++
                "a=extmap:4 urn:ietf:params:rtp-hdrext:sdes:mid\r\n" ++
                "a={s}\r\na=rtcp-mux\r\n" ++
                "a=rtpmap:111 opus/48000/2\r\na=rtcp-fb:111 transport-cc\r\na=fmtp:111 minptime=10;useinbandfec=1\r\n" ++
                "a=rtpmap:63 red/48000/2\r\na=fmtp:63 111/111\r\n" ++
                "a=rtpmap:9 G722/8000\r\na=rtpmap:0 PCMU/8000\r\na=rtpmap:8 PCMA/8000\r\na=rtpmap:13 CN/8000\r\n" ++
                "a=rtpmap:110 telephone-event/48000\r\na=rtpmap:126 telephone-event/8000\r\n",
            .{dir},
        );
    }

    const VideoCodec = struct { pt: u8, rtx: u8, name: []const u8, fmtp: ?[]const u8 = null };
    const video_codecs = [_]VideoCodec{
        .{ .pt = 96, .rtx = 97, .name = "VP8/90000" },
        .{ .pt = 98, .rtx = 99, .name = "VP9/90000", .fmtp = "profile-id=0" },
        .{ .pt = 100, .rtx = 101, .name = "VP9/90000", .fmtp = "profile-id=2" },
        .{ .pt = 102, .rtx = 103, .name = "H264/90000", .fmtp = "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42001f" },
        .{ .pt = 104, .rtx = 105, .name = "H264/90000", .fmtp = "level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=42e01f" },
        .{ .pt = 45, .rtx = 46, .name = "AV1/90000" },
    };

    fn writeVideoSection(w: *std.Io.Writer, mat: SessionMaterial, setup: []const u8, mid: []const u8, dir: []const u8) !void {
        try w.writeAll("m=video 9 UDP/TLS/RTP/SAVPF 96 97 98 99 100 101 102 103 104 105 45 46\r\nc=IN IP4 0.0.0.0\r\na=rtcp:9 IN IP4 0.0.0.0\r\n");
        try writeIceDtlsHeader(w, mat, setup, mid);
        try w.print(
            "a=extmap:14 urn:ietf:params:rtp-hdrext:toffset\r\n" ++
                "a=extmap:2 http://www.webrtc.org/experiments/rtp-hdrext/abs-send-time\r\n" ++
                "a=extmap:13 urn:3gpp:video-orientation\r\n" ++
                "a=extmap:3 http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01\r\n" ++
                "a=extmap:5 http://www.webrtc.org/experiments/rtp-hdrext/playout-delay\r\n" ++
                "a=extmap:6 http://www.webrtc.org/experiments/rtp-hdrext/video-content-type\r\n" ++
                "a=extmap:7 http://www.webrtc.org/experiments/rtp-hdrext/video-timing\r\n" ++
                "a=extmap:8 http://www.webrtc.org/experiments/rtp-hdrext/color-space\r\n" ++
                "a=extmap:4 urn:ietf:params:rtp-hdrext:sdes:mid\r\n" ++
                "a={s}\r\na=rtcp-mux\r\na=rtcp-rsize\r\n",
            .{dir},
        );
        for (video_codecs) |c| {
            try w.print(
                "a=rtpmap:{d} {s}\r\na=rtcp-fb:{d} goog-remb\r\na=rtcp-fb:{d} transport-cc\r\na=rtcp-fb:{d} ccm fir\r\na=rtcp-fb:{d} nack\r\na=rtcp-fb:{d} nack pli\r\n",
                .{ c.pt, c.name, c.pt, c.pt, c.pt, c.pt, c.pt },
            );
            if (c.fmtp) |f| try w.print("a=fmtp:{d} {s}\r\n", .{ c.pt, f });
            try w.print("a=rtpmap:{d} rtx/90000\r\na=fmtp:{d} apt={d}\r\n", .{ c.rtx, c.rtx, c.pt });
        }
    }

    fn writeApplicationSection(w: *std.Io.Writer, mat: SessionMaterial, setup: []const u8, mid: []const u8) !void {
        try w.writeAll("m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\nc=IN IP4 0.0.0.0\r\n");
        try writeIceDtlsHeader(w, mat, setup, mid);
        try w.writeAll("a=sctp-port:5000\r\na=max-message-size:262144\r\n");
    }

    fn hasMediaSection(sdp: []const u8) bool {
        var it = std.mem.splitScalar(u8, sdp, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "m=")) return true;
        }
        return false;
    }

    fn extractFirstSdpAttr(sdp: []const u8, prefix: []const u8) ?[]const u8 {
        var it = std.mem.splitScalar(u8, sdp, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.mem.startsWith(u8, line, prefix)) return line[prefix.len..];
        }
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(RTCPeerConnection);
        pub const Meta = struct {
            pub const name = "RTCPeerConnection";
            pub const window_alias = "webkitRTCPeerConnection";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const constructor = bridge.constructor(RTCPeerConnection.constructor, .{});
        pub const localDescription = bridge.accessor(RTCPeerConnection.getLocalDescription, null, .{});
        pub const currentLocalDescription = bridge.accessor(fieldGetter(RTCPeerConnection, "_current_local_description"), null, .{});
        pub const pendingLocalDescription = bridge.accessor(fieldGetter(RTCPeerConnection, "_pending_local_description"), null, .{});
        pub const remoteDescription = bridge.accessor(RTCPeerConnection.getRemoteDescription, null, .{});
        pub const currentRemoteDescription = bridge.accessor(fieldGetter(RTCPeerConnection, "_current_remote_description"), null, .{});
        pub const pendingRemoteDescription = bridge.accessor(fieldGetter(RTCPeerConnection, "_pending_remote_description"), null, .{});
        pub const signalingState = bridge.accessor(tagNameGetter(RTCPeerConnection, "_signaling_state"), null, .{});
        pub const iceGatheringState = bridge.accessor(tagNameGetter(RTCPeerConnection, "_ice_gathering_state"), null, .{});
        pub const iceConnectionState = bridge.accessor(tagNameGetter(RTCPeerConnection, "_ice_connection_state"), null, .{});
        pub const connectionState = bridge.accessor(tagNameGetter(RTCPeerConnection, "_connection_state"), null, .{});
        pub const canTrickleIceCandidates = bridge.accessor(fieldGetter(RTCPeerConnection, "_can_trickle_ice_candidates"), null, .{});
        pub const sctp = bridge.accessor(RTCPeerConnection.getSctp, null, .{});

        pub const onicecandidate = EventTarget.handlerAccessor(RTCPeerConnection, "icecandidate");
        pub const onicecandidateerror = EventTarget.handlerAccessor(RTCPeerConnection, "icecandidateerror");
        pub const onicegatheringstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "icegatheringstatechange");
        pub const oniceconnectionstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "iceconnectionstatechange");
        pub const onconnectionstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "connectionstatechange");
        pub const onsignalingstatechange = EventTarget.handlerAccessor(RTCPeerConnection, "signalingstatechange");
        pub const ondatachannel = EventTarget.handlerAccessor(RTCPeerConnection, "datachannel");
        pub const onnegotiationneeded = EventTarget.handlerAccessor(RTCPeerConnection, "negotiationneeded");
        pub const ontrack = EventTarget.handlerAccessor(RTCPeerConnection, "track");

        pub const createOffer = bridge.function(RTCPeerConnection.createOffer, .{});
        pub const createAnswer = bridge.function(RTCPeerConnection.createAnswer, .{});
        pub const setLocalDescription = bridge.function(RTCPeerConnection.setLocalDescription, .{});
        pub const setRemoteDescription = bridge.function(RTCPeerConnection.setRemoteDescription, .{});
        pub const addIceCandidate = bridge.function(RTCPeerConnection.addIceCandidate, .{});
        pub const createDataChannel = bridge.function(RTCPeerConnection.createDataChannel, .{});
        pub const addTransceiver = bridge.function(RTCPeerConnection.addTransceiver, .{});
        pub const getTransceivers = bridge.function(RTCPeerConnection.getTransceivers, .{});
        pub const getSenders = bridge.function(RTCPeerConnection.getSenders, .{});
        pub const getReceivers = bridge.function(RTCPeerConnection.getReceivers, .{});
        pub const getStats = bridge.function(RTCPeerConnection.getStats, .{});
        pub const getConfiguration = bridge.function(RTCPeerConnection.getConfiguration, .{});
        pub const close = bridge.function(RTCPeerConnection.close, .{});
        pub const generateCertificate = bridge.function(RTCPeerConnection.generateCertificate, .{ .static = true });
    };
};

const testing = @import("../testing.zig");

test "WebApi: webrtc" {
    try testing.htmlRunner("webrtc", .{});
}

test "zenith.webrtc: deterministic per-seed mDNS material and zero IP leak" {
    const m1a = SessionMaterial.derive(12345, 1, 0);
    const m1b = SessionMaterial.derive(12345, 1, 0);
    const m1_other = SessionMaterial.derive(12345, 2, 0);
    const m2 = SessionMaterial.derive(67890, 1, 0);
    const m1_restart = SessionMaterial.derive(12345, 1, 1);
    try testing.expectString(&m1a.mdns_host, &m1b.mdns_host);
    try testing.expectString(&m1a.ufrag, &m1b.ufrag);
    try testing.expectString(&m1a.pwd, &m1b.pwd);
    try testing.expectString(&m1a.fingerprint, &m1b.fingerprint);
    try testing.expectEqual(m1a.session_id, m1b.session_id);
    try testing.expectEqual(m1a.port, m1b.port);
    try testing.expectString(&m1a.mdns_host, &m1_other.mdns_host);
    try testing.expect(m1a.session_id != m1_other.session_id);
    try testing.expect(!std.mem.eql(u8, &m1a.fingerprint, &m1_other.fingerprint));
    try testing.expect(!std.mem.eql(u8, &m1a.ufrag, &m1_other.ufrag));
    try testing.expect(!std.mem.eql(u8, &m1a.pwd, &m1_other.pwd));
    try testing.expect(m1a.port != m1_other.port);
    try testing.expect(!std.mem.eql(u8, &m1a.mdns_host, &m2.mdns_host));
    try testing.expect(!std.mem.eql(u8, &m1a.foundation, &m2.foundation));
    try testing.expect(!std.mem.eql(u8, &m1a.fingerprint, &m2.fingerprint));
    try testing.expect(m1a.session_id != m2.session_id);
    try testing.expectString(&m1a.mdns_host, &m1_restart.mdns_host);
    try testing.expectEqual(m1a.session_id, m1_restart.session_id);
    try testing.expectString(&m1a.fingerprint, &m1_restart.fingerprint);
    try testing.expect(!std.mem.eql(u8, &m1a.ufrag, &m1_restart.ufrag));
    try testing.expect(!std.mem.eql(u8, &m1a.pwd, &m1_restart.pwd));
    try testing.expect(m1a.port != m1_restart.port);
    try testing.expect(std.mem.endsWith(u8, &m1a.mdns_host, ".local"));
    try testing.expectEqual(@as(u8, '4'), m1a.mdns_host[14]);
    try testing.expect(m1a.mdns_host[19] == '8' or m1a.mdns_host[19] == '9' or m1a.mdns_host[19] == 'a' or m1a.mdns_host[19] == 'b');
    try testing.expect(m1a.port >= 49152);
}

test "zenith.webrtc: session fingerprint seed drives mDNS candidate determinism" {
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer testing.test_session.zenith_fingerprint = prev_fp;

    const gather_script: [:0]const u8 =
        \\(() => {
        \\  window.__mdns = null;
        \\  const pc = new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] });
        \\  pc.createDataChannel('probe');
        \\  pc.onicecandidate = (e) => { if (e.candidate) window.__mdns = e.candidate.address; };
        \\  pc.createOffer().then(o => pc.setLocalDescription(o));
        \\  return true;
        \\})()
    ;

    const runOnce = struct {
        fn call(seed: u64) ![]u8 {
            fingerprint.setSeed(testing.test_session, seed);
            const frame = try testing.createFrame();
            defer testing.test_session.closeAllPages();
            {
                var ls: js.Local.Scope = undefined;
                frame.js.localScope(&ls);
                defer ls.deinit();
                _ = try ls.local.exec(gather_script, null);
                ls.local.runMicrotasks();
            }
            var runner = testing.test_session.runner(.{});
            try runner.waitForFrame(frame._frame_id, 2000, .{ .until = .done });
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            const val = try ls.local.exec("window.__mdns", null);
            return testing.allocator.dupe(u8, try val.toStringSlice());
        }
    }.call;

    const addr_a1 = try runOnce(1001);
    defer testing.allocator.free(addr_a1);
    const addr_a2 = try runOnce(1001);
    defer testing.allocator.free(addr_a2);
    const addr_b = try runOnce(2002);
    defer testing.allocator.free(addr_b);

    try testing.expect(std.mem.endsWith(u8, addr_a1, ".local"));
    try testing.expectString(addr_a1, addr_a2);
    try testing.expect(!std.mem.eql(u8, addr_a1, addr_b));
}

test "zenith.webrtc: zero network or socket imports" {
    const src = @embedFile("webrtc.zig");
    const forbidden = [_][]const u8{
        "std." ++ "posix",
        "std." ++ "net",
        "std.Io." ++ "net",
        "Http" ++ "Client",
        "@import(\"curl\")",
    };
    for (forbidden) |needle| {
        try testing.expect(std.mem.indexOf(u8, src, needle) == null);
    }
}

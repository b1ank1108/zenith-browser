const std = @import("std");
const lp = @import("lightpanda");

const Allocator = std.mem.Allocator;

pub const MAX_TIMEZONE_LEN: usize = 64;

pub const Lease = struct {
    holds_unbound: bool = false,
    needs_isolate_sync: bool = false,
};

pub const AcquireError = struct {
    message: []const u8,
    owned: bool,
};

pub const AcquireResult = union(enum) {
    ok: Lease,
    err: AcquireError,
};

pub fn applyPlatformTimezone(tz: []const u8) error{ InvalidTimezone, UnknownTimeZone }!void {
    lp.Config.validateTimezone(tz) catch return error.InvalidTimezone;
    var buf: [MAX_TIMEZONE_LEN + 1]u8 = undefined;
    @memcpy(buf[0..tz.len], tz);
    buf[tz.len] = 0;
    try lp.js.Platform.setDefaultTimeZone(buf[0..tz.len :0]);
}

/// Process-level native ICU timezone manager shared across all contexts in a
/// `ContextPool`. ICU's default timezone is process-global, so a process binds
/// to at most one IANA timezone and rejects conflicting or mid-flight mutations.
pub const ProcessTimezone = struct {
    mutex: std.Io.Mutex = .init,
    bound_buf: [MAX_TIMEZONE_LEN]u8 = undefined,
    bound_len: usize = 0,
    unbound_active: usize = 0,

    pub fn init(initial_tz: ?[]const u8) ProcessTimezone {
        var self: ProcessTimezone = .{};
        if (initial_tz) |tz| {
            if (tz.len > 0 and tz.len <= MAX_TIMEZONE_LEN) {
                @memcpy(self.bound_buf[0..tz.len], tz);
                self.bound_len = tz.len;
            }
        }
        return self;
    }

    pub fn boundTimezone(self: *ProcessTimezone, out_buf: *[MAX_TIMEZONE_LEN]u8) ?[]const u8 {
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        if (self.bound_len == 0) return null;
        @memcpy(out_buf[0..self.bound_len], self.bound_buf[0..self.bound_len]);
        return out_buf[0..self.bound_len];
    }

    pub fn acquire(self: *ProcessTimezone, allocator: Allocator, requested_tz: ?[]const u8) AcquireResult {
        const req = requested_tz orelse "";
        if (req.len == 0) {
            self.mutex.lockUncancelable(lp.io);
            defer self.mutex.unlock(lp.io);
            if (self.bound_len > 0) {
                return .{ .ok = .{ .holds_unbound = false, .needs_isolate_sync = true } };
            }
            self.unbound_active += 1;
            return .{ .ok = .{ .holds_unbound = true, .needs_isolate_sync = false } };
        }

        lp.Config.validateTimezone(req) catch {
            return .{ .err = .{ .message = "invalid timezone id", .owned = false } };
        };

        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);

        if (self.bound_len > 0) {
            const current = self.bound_buf[0..self.bound_len];
            if (std.mem.eql(u8, current, req)) {
                return .{ .ok = .{ .holds_unbound = false, .needs_isolate_sync = true } };
            }
            return .{ .err = formatOwnedErr(
                allocator,
                "timezone conflict: process is bound to '{s}', cannot use '{s}'",
                .{ current, req },
                "timezone conflict with bound process timezone",
            ) };
        }

        if (self.unbound_active > 0) {
            return .{ .err = formatOwnedErr(
                allocator,
                "timezone conflict: cannot bind process timezone to '{s}' while {d} host-default context(s) are active",
                .{ req, self.unbound_active },
                "timezone conflict with active host-default context",
            ) };
        }

        applyPlatformTimezone(req) catch |err| switch (err) {
            error.InvalidTimezone => return .{ .err = .{ .message = "invalid timezone id", .owned = false } },
            error.UnknownTimeZone => return .{ .err = formatOwnedErr(
                allocator,
                "unknown timezone id: '{s}'",
                .{req},
                "unknown timezone id",
            ) },
        };

        @memcpy(self.bound_buf[0..req.len], req);
        self.bound_len = req.len;
        return .{ .ok = .{ .holds_unbound = false, .needs_isolate_sync = true } };
    }

    pub fn release(self: *ProcessTimezone, lease: Lease) void {
        if (!lease.holds_unbound) return;
        self.mutex.lockUncancelable(lp.io);
        defer self.mutex.unlock(lp.io);
        if (self.unbound_active > 0) {
            self.unbound_active -= 1;
        }
    }
};

pub fn syncBrowser(browser: *lp.Browser, lease: Lease) void {
    if (lease.needs_isolate_sync) {
        browser.env.isolate.timeZoneChanged(.skip);
    }
}

pub fn restoreHostForTest(isolate: lp.js.Isolate) void {
    isolate.timeZoneChanged(.redetect);
}

fn formatOwnedErr(
    allocator: Allocator,
    comptime fmt: []const u8,
    args: anytype,
    oom_msg: []const u8,
) AcquireError {
    const owned = std.fmt.allocPrint(allocator, fmt, args) catch {
        return .{ .message = oom_msg, .owned = false };
    };
    return .{ .message = owned, .owned = true };
}

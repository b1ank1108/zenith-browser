const std = @import("std");
const lp = @import("lightpanda");

const js = @import("../browser/js/js.zig");
const Frame = @import("../browser/Frame.zig");
const Window = @import("../browser/webapi/Window.zig");
const EventTarget = @import("../browser/webapi/EventTarget.zig");
const identity = @import("identity.zig");

const Execution = js.Execution;

const pdf_plugin_names = [_][]const u8{
    "PDF Viewer",
    "Chrome PDF Viewer",
    "Chromium PDF Viewer",
    "Microsoft Edge PDF Viewer",
    "WebKit built-in PDF",
};
const pdf_plugin_filename = "internal-pdf-viewer";
const pdf_plugin_description = "Portable Document Format";

const PdfMimeSpec = struct {
    mime_type: []const u8,
    suffixes: []const u8,
    description: []const u8,
};

const pdf_mime_types = [_]PdfMimeSpec{
    .{ .mime_type = "application/pdf", .suffixes = "pdf", .description = "Portable Document Format" },
    .{ .mime_type = "text/pdf", .suffixes = "pdf", .description = "Portable Document Format" },
};

pub fn appVersion(exec: *const Execution) ?[]const u8 {
    if (exec.session.browser.http_client.zenith_identity == null) return null;
    return identity.appVersion(exec.session.browser.http_client.getUserAgent());
}

pub fn vendor(exec: *const Execution) ?[]const u8 {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return null);
    return id.vendor();
}

pub fn platform(exec: *const Execution) ?[]const u8 {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return null);
    return id.navPlatform();
}

pub fn uaDataBrands(exec: *const Execution) !?js.Value {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return null);
    var buf: [identity.max_brands]identity.BrandVersion = undefined;
    return try exec.js.local.?.zigValueToJs(id.fillBrands(&buf), .{});
}

pub fn uaDataMobile(exec: *const Execution) ?bool {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return null);
    return id.mobile;
}

pub fn uaDataPlatform(exec: *const Execution) ?[]const u8 {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return null);
    return id.uaPlatform();
}

pub fn uaDataToJson(exec: *const Execution) !?js.Value {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return null);
    var buf: [identity.max_brands]identity.BrandVersion = undefined;
    return try exec.js.local.?.zigValueToJs(.{
        .brands = id.fillBrands(&buf),
        .mobile = id.mobile,
        .platform = id.uaPlatform(),
    }, .{});
}

pub fn pdfViewerEnabled(exec: *const Execution) bool {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return false);
    return id.hasPdfPlugins();
}

pub fn uaDataHighEntropy(hints: []const []const u8, exec: *const Execution) !?js.Promise {
    const id = &(exec.session.browser.http_client.zenith_identity orelse return null);
    const local = exec.js.local orelse return null;
    const obj = local.newObject();
    var brands_buf: [identity.max_brands]identity.BrandVersion = undefined;
    _ = try obj.set("brands", id.fillBrands(&brands_buf), .{});
    _ = try obj.set("mobile", id.mobile, .{});
    _ = try obj.set("platform", id.uaPlatform(), .{});

    var full_buf: [identity.max_brands]identity.BrandVersion = undefined;
    var ff_buf: [identity.max_form_factors][]const u8 = undefined;
    for (hints) |hint| {
        if (std.mem.eql(u8, hint, "architecture")) {
            _ = try obj.set("architecture", id.architecture(), .{});
        } else if (std.mem.eql(u8, hint, "bitness")) {
            _ = try obj.set("bitness", id.bitness(), .{});
        } else if (std.mem.eql(u8, hint, "model")) {
            _ = try obj.set("model", id.model(), .{});
        } else if (std.mem.eql(u8, hint, "platformVersion")) {
            _ = try obj.set("platformVersion", id.platformVersion(), .{});
        } else if (std.mem.eql(u8, hint, "uaFullVersion")) {
            _ = try obj.set("uaFullVersion", id.uaFullVersion(), .{});
        } else if (std.mem.eql(u8, hint, "fullVersionList")) {
            _ = try obj.set("fullVersionList", id.fillFullVersionList(&full_buf), .{});
        } else if (std.mem.eql(u8, hint, "wow64")) {
            _ = try obj.set("wow64", id.wow64, .{});
        } else if (std.mem.eql(u8, hint, "formFactors")) {
            _ = try obj.set("formFactors", id.fillFormFactors(&ff_buf), .{});
        }
    }
    return try local.resolvePromise(obj);
}

pub fn windowGetChrome(self: *Window, exec: *const Execution) ?js.Object {
    if (exec.session.browser.http_client.zenith_identity == null) return null;
    const local = exec.js.local orelse return null;
    const obj = buildChromeObject(local) catch return null;
    replaceWindowChrome(self, obj.toValue());
    return obj;
}

fn newNamedNativeFn(
    local: *const js.Local,
    comptime name: []const u8,
    callback: *const fn (?*const js.v8.FunctionCallbackInfo) callconv(.c) void,
) !js.Function {
    const handle = js.v8.v8__Function__New__DEFAULT(local.handle, callback).?;
    const js_name = try local.isolate.initStringHandle(name);
    js.v8.v8__Function__SetName(handle, js_name);
    return .{ .local = local, .handle = handle };
}

fn buildChromeObject(local: *const js.Local) !js.Object {
    const chrome = local.newObject();

    const app = local.newObject();
    _ = try app.set("isInstalled", false, .{});
    _ = try app.set("InstallState", .{
        .DISABLED = "disabled",
        .INSTALLED = "installed",
        .NOT_INSTALLED = "not_installed",
    }, .{});
    _ = try app.set("RunningState", .{
        .CANNOT_RUN = "cannot_run",
        .READY_TO_RUN = "ready_to_run",
        .RUNNING = "running",
    }, .{});
    _ = try app.set("getDetails", try newNamedNativeFn(local, "getDetails", chromeAppGetDetails), .{});
    _ = try app.set("getIsInstalled", try newNamedNativeFn(local, "getIsInstalled", chromeAppGetIsInstalled), .{});
    _ = try app.set("runningState", try newNamedNativeFn(local, "runningState", chromeAppRunningState), .{});
    _ = try chrome.set("app", app, .{});

    _ = try chrome.set("csi", try newNamedNativeFn(local, "csi", chromeCsi), .{});
    _ = try chrome.set("loadTimes", try newNamedNativeFn(local, "loadTimes", chromeLoadTimes), .{});

    const runtime = local.newObject();
    _ = try runtime.set("id", js.Undefined{}, .{});
    _ = try runtime.set("OnInstalledReason", .{
        .CHROME_UPDATE = "chrome_update",
        .INSTALL = "install",
        .SHARED_MODULE_UPDATE = "shared_module_update",
        .UPDATE = "update",
    }, .{});
    _ = try runtime.set("OnRestartRequiredReason", .{
        .APP_UPDATE = "app_update",
        .OS_UPDATE = "os_update",
        .PERIODIC = "periodic",
    }, .{});
    _ = try runtime.set("PlatformArch", .{
        .ARM = "arm",
        .ARM64 = "arm64",
        .MIPS = "mips",
        .MIPS64 = "mips64",
        .X86_32 = "x86-32",
        .X86_64 = "x86-64",
    }, .{});
    _ = try runtime.set("PlatformNaclArch", .{
        .ARM = "arm",
        .MIPS = "mips",
        .MIPS64 = "mips64",
        .X86_32 = "x86-32",
        .X86_64 = "x86-64",
    }, .{});
    _ = try runtime.set("PlatformOs", .{
        .ANDROID = "android",
        .CROS = "cros",
        .FUCHSIA = "fuchsia",
        .LINUX = "linux",
        .MAC = "mac",
        .OPENBSD = "openbsd",
        .WIN = "win",
    }, .{});
    _ = try runtime.set("RequestUpdateCheckStatus", .{
        .NO_UPDATE = "no_update",
        .THROTTLED = "throttled",
        .UPDATE_AVAILABLE = "update_available",
    }, .{});
    _ = try chrome.set("runtime", runtime, .{});

    return chrome;
}

fn setReturnVal(info: ?*const js.v8.FunctionCallbackInfo, handle: *const js.v8.Value) void {
    var rv: js.v8.ReturnValue = undefined;
    js.v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
    js.v8.v8__ReturnValue__Set(rv, handle);
}

fn chromeAppGetDetails(info: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
    const isolate = js.v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
    setReturnVal(info, js.v8.v8__Null(isolate).?);
}

fn chromeAppGetIsInstalled(info: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
    const isolate = js.v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
    setReturnVal(info, js.v8.v8__False(isolate).?);
}

fn chromeAppRunningState(info: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
    const isolate = js.v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
    const s = "cannot_run";
    const val = js.v8.v8__String__NewFromUtf8(isolate, s.ptr, js.v8.kNormal, s.len).?;
    setReturnVal(info, @ptrCast(val));
}

fn chromeCsi(info: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
    const isolate = js.v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
    var caller: js.Caller = undefined;
    if (!caller.init(isolate)) return;
    defer caller.deinit();

    const local = &caller.local;
    const perf = caller.local.ctx.execution.performance();
    const origin_ms = @as(f64, @floatFromInt(perf._time_origin_unix)) / 1000.0;
    const now_ms = perf.now();
    const val = local.zigValueToJs(.{
        .startE = @floor(origin_ms),
        .onloadT = @floor(origin_ms + @max(now_ms, 12.0)),
        .pageT = now_ms,
        .tran = @as(u32, 15),
    }, .{}) catch return;
    setReturnVal(info, val.handle);
}

fn chromeLoadTimes(info: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
    const isolate = js.v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
    var caller: js.Caller = undefined;
    if (!caller.init(isolate)) return;
    defer caller.deinit();

    const local = &caller.local;
    const exec = &caller.local.ctx.execution;
    const perf = exec.performance();
    const origin_s = @as(f64, @floatFromInt(perf._time_origin_unix)) / 1_000_000.0;
    const is_https = std.mem.startsWith(u8, exec.url.*, "https://");
    const proto: []const u8 = if (is_https) "h2" else "http/1.1";

    const val = local.zigValueToJs(.{
        .commitLoadTime = origin_s + 0.012,
        .connectionInfo = proto,
        .finishDocumentLoadTime = origin_s + 0.045,
        .finishLoadTime = origin_s + 0.060,
        .firstPaintAfterLoadTime = @as(f64, 0.0),
        .firstPaintTime = origin_s + 0.052,
        .navigationType = "Other",
        .npnNegotiatedProtocol = proto,
        .requestTime = origin_s,
        .startLoadTime = origin_s,
        .wasAlternateProtocolAvailable = false,
        .wasFetchedViaSpdy = is_https,
        .wasNpnNegotiated = is_https,
    }, .{}) catch return;
    setReturnVal(info, val.handle);
}

pub fn windowSetChrome(self: *Window, value: js.Value) void {
    replaceWindowChrome(self, value);
}

fn replaceWindowChrome(self: *Window, value: js.Value) void {
    const frame = self._frame.get() orelse return;
    const global = frame.js.globalObject(value.local);
    _ = global.defineOwnProperty("chrome", value, 0);
}

fn hasPdfPlugins(frame: *const Frame) bool {
    const id = frame._session.browser.http_client.zenith_identity orelse return false;
    return id.hasPdfPlugins();
}

fn indexArray(frame: *Frame, len: u32) !js.Array {
    var arr = frame.js.local.?.newArray(len);
    for (0..len) |i| {
        _ = try arr.set(@intCast(i), i, .{});
    }
    return arr;
}

fn stringArray(frame: *Frame, items: []const []const u8) !js.Array {
    var arr = frame.js.local.?.newArray(@intCast(items.len));
    for (items, 0..) |s, i| {
        _ = try arr.set(@intCast(i), s, .{});
    }
    return arr;
}

pub const PluginArray = struct {
    const Storage = extern struct {
        pad: u32 = 0,
        entries: [pdf_plugin_names.len]Plugin = .{
            .{ ._index = 0 },
            .{ ._index = 1 },
            .{ ._index = 2 },
            .{ ._index = 3 },
            .{ ._index = 4 },
        },
    };

    _storage: Storage = .{},

    comptime {
        if (@offsetOf(PluginArray, "_storage") + @offsetOf(Storage, "entries") == 0) {
            @compileError("entries aliases PluginArray");
        }
    }

    pub fn registerTypes() []const type {
        return &.{ PluginArray, Plugin };
    }

    fn refresh(_: *const PluginArray) void {}

    fn getLength(_: *const PluginArray, frame: *const Frame) u32 {
        return if (hasPdfPlugins(frame)) pdf_plugin_names.len else 0;
    }

    fn getAtIndex(self: *PluginArray, index: usize, frame: *const Frame) ?*Plugin {
        if (!hasPdfPlugins(frame) or index >= self._storage.entries.len) return null;
        return &self._storage.entries[index];
    }

    fn getByName(self: *PluginArray, name: []const u8, frame: *const Frame) ?*Plugin {
        if (!hasPdfPlugins(frame)) return null;
        for (pdf_plugin_names, 0..) |plugin_name, i| {
            if (std.mem.eql(u8, plugin_name, name)) {
                return &self._storage.entries[i];
            }
        }
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(PluginArray);

        pub const Meta = struct {
            pub const name = "PluginArray";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const length = bridge.accessor(PluginArray.getLength, null, .{});
        pub const refresh = bridge.function(PluginArray.refresh, .{});
        pub const @"[int]" = bridge.indexed(PluginArray.getAtIndex, getIndexes, .{ .null_as_undefined = true });
        pub const @"[str]" = bridge.namedIndexed(PluginArray.getByName, null, null, getNamedKeys, queryNamed, .{ .null_as_undefined = true });

        pub const item = bridge.function(struct {
            fn wrap(self: *PluginArray, index: u32, frame: *const Frame) ?*Plugin {
                return self.getAtIndex(index, frame);
            }
        }.wrap, .{});

        pub const namedItem = bridge.function(PluginArray.getByName, .{});
        pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });

        fn getIndexes(self: *const PluginArray, frame: *Frame) !js.Array {
            return indexArray(frame, self.getLength(frame));
        }

        fn getNamedKeys(_: *const PluginArray, frame: *Frame) !js.Array {
            if (!hasPdfPlugins(frame)) return stringArray(frame, &.{});
            return stringArray(frame, &pdf_plugin_names);
        }

        fn queryNamed(_: *const PluginArray, name: []const u8, frame: *const Frame) !u32 {
            if (!hasPdfPlugins(frame)) return error.NotHandled;
            for (pdf_plugin_names) |plugin_name| {
                if (std.mem.eql(u8, plugin_name, name)) {
                    return js.v8.ReadOnly | js.v8.DontEnum;
                }
            }
            return error.NotHandled;
        }
    };
};

pub const Plugin = extern struct {
    _index: u32 = 0,

    fn getName(self: *const Plugin) []const u8 {
        return pdf_plugin_names[self._index];
    }

    fn getFilename(_: *const Plugin) []const u8 {
        return pdf_plugin_filename;
    }

    fn getDescription(_: *const Plugin) []const u8 {
        return pdf_plugin_description;
    }

    fn getLength(_: *const Plugin) u32 {
        return pdf_mime_types.len;
    }

    fn getAtIndex(_: *const Plugin, index: usize, frame: *Frame) ?*MimeType {
        return frame.window._navigator._mime_types.getAtIndex(index, frame);
    }

    fn getByName(_: *const Plugin, name: []const u8, frame: *Frame) ?*MimeType {
        return frame.window._navigator._mime_types.getByName(name, frame);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(Plugin);
        pub const Meta = struct {
            pub const name = "Plugin";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const name = bridge.accessor(Plugin.getName, null, .{});
        pub const filename = bridge.accessor(Plugin.getFilename, null, .{});
        pub const description = bridge.accessor(Plugin.getDescription, null, .{});
        pub const length = bridge.accessor(Plugin.getLength, null, .{});
        pub const @"[int]" = bridge.indexed(Plugin.getAtIndex, getIndexes, .{ .null_as_undefined = true });
        pub const @"[str]" = bridge.namedIndexed(Plugin.getByName, null, null, getNamedKeys, queryNamed, .{ .null_as_undefined = true });

        pub const item = bridge.function(struct {
            fn wrap(self: *const Plugin, index: u32, frame: *Frame) ?*MimeType {
                return self.getAtIndex(index, frame);
            }
        }.wrap, .{});

        pub const namedItem = bridge.function(Plugin.getByName, .{});
        pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });

        fn getIndexes(_: *const Plugin, frame: *Frame) !js.Array {
            return indexArray(frame, pdf_mime_types.len);
        }

        fn getNamedKeys(_: *const Plugin, frame: *Frame) !js.Array {
            var names: [pdf_mime_types.len][]const u8 = undefined;
            for (pdf_mime_types, 0..) |mt, i| names[i] = mt.mime_type;
            return stringArray(frame, &names);
        }

        fn queryNamed(_: *const Plugin, prop: []const u8) !u32 {
            for (pdf_mime_types) |mt| {
                if (std.mem.eql(u8, mt.mime_type, prop)) {
                    return js.v8.ReadOnly | js.v8.DontEnum;
                }
            }
            return error.NotHandled;
        }
    };
};

pub const MimeTypeArray = struct {
    const Storage = extern struct {
        pad: u32 = 0,
        entries: [pdf_mime_types.len]MimeType = .{
            .{ ._index = 0 },
            .{ ._index = 1 },
        },
    };

    _storage: Storage = .{},

    comptime {
        if (@offsetOf(MimeTypeArray, "_storage") + @offsetOf(Storage, "entries") == 0) {
            @compileError("entries aliases MimeTypeArray");
        }
    }

    pub fn registerTypes() []const type {
        return &.{ MimeTypeArray, MimeType };
    }

    fn getLength(_: *const MimeTypeArray, frame: *const Frame) u32 {
        return if (hasPdfPlugins(frame)) pdf_mime_types.len else 0;
    }

    fn getAtIndex(self: *MimeTypeArray, index: usize, frame: *const Frame) ?*MimeType {
        if (!hasPdfPlugins(frame) or index >= self._storage.entries.len) return null;
        return &self._storage.entries[index];
    }

    fn getByName(self: *MimeTypeArray, name: []const u8, frame: *const Frame) ?*MimeType {
        if (!hasPdfPlugins(frame)) return null;
        for (pdf_mime_types, 0..) |mt, i| {
            if (std.mem.eql(u8, mt.mime_type, name)) {
                return &self._storage.entries[i];
            }
        }
        return null;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MimeTypeArray);

        pub const Meta = struct {
            pub const name = "MimeTypeArray";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const length = bridge.accessor(MimeTypeArray.getLength, null, .{});
        pub const @"[int]" = bridge.indexed(MimeTypeArray.getAtIndex, getIndexes, .{ .null_as_undefined = true });
        pub const @"[str]" = bridge.namedIndexed(MimeTypeArray.getByName, null, null, getNamedKeys, queryNamed, .{ .null_as_undefined = true });

        pub const item = bridge.function(struct {
            fn wrap(self: *MimeTypeArray, index: u32, frame: *const Frame) ?*MimeType {
                return self.getAtIndex(index, frame);
            }
        }.wrap, .{});

        pub const namedItem = bridge.function(MimeTypeArray.getByName, .{});
        pub const array_iterator = bridge.arrayIterator(.{ .iterable = false });

        fn getIndexes(self: *const MimeTypeArray, frame: *Frame) !js.Array {
            return indexArray(frame, self.getLength(frame));
        }

        fn getNamedKeys(_: *const MimeTypeArray, frame: *Frame) !js.Array {
            if (!hasPdfPlugins(frame)) return stringArray(frame, &.{});
            var names: [pdf_mime_types.len][]const u8 = undefined;
            for (pdf_mime_types, 0..) |mt, i| names[i] = mt.mime_type;
            return stringArray(frame, &names);
        }

        fn queryNamed(_: *const MimeTypeArray, name: []const u8, frame: *const Frame) !u32 {
            if (!hasPdfPlugins(frame)) return error.NotHandled;
            for (pdf_mime_types) |mt| {
                if (std.mem.eql(u8, mt.mime_type, name)) {
                    return js.v8.ReadOnly | js.v8.DontEnum;
                }
            }
            return error.NotHandled;
        }
    };
};

pub const MimeType = extern struct {
    _index: u32 = 0,

    fn getType(self: *const MimeType) []const u8 {
        return pdf_mime_types[self._index].mime_type;
    }

    fn getSuffixes(self: *const MimeType) []const u8 {
        return pdf_mime_types[self._index].suffixes;
    }

    fn getDescription(self: *const MimeType) []const u8 {
        return pdf_mime_types[self._index].description;
    }

    fn getEnabledPlugin(_: *const MimeType, frame: *Frame) ?*Plugin {
        return frame.window._navigator._plugins.getAtIndex(0, frame);
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MimeType);
        pub const Meta = struct {
            pub const name = "MimeType";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const @"type" = bridge.accessor(MimeType.getType, null, .{});
        pub const suffixes = bridge.accessor(MimeType.getSuffixes, null, .{});
        pub const description = bridge.accessor(MimeType.getDescription, null, .{});
        pub const enabledPlugin = bridge.accessor(MimeType.getEnabledPlugin, null, .{});
    };
};

pub const NetworkInformation = struct {
    pub const Proto = EventTarget;

    _proto: *EventTarget,

    pub fn asEventTarget(self: *NetworkInformation) *EventTarget {
        return self._proto;
    }

    fn getEffectiveType(_: *const NetworkInformation) []const u8 {
        return "4g";
    }

    fn getRtt(_: *const NetworkInformation) u32 {
        return 50;
    }

    fn getDownlink(_: *const NetworkInformation) f64 {
        return 10.0;
    }

    fn getSaveData(_: *const NetworkInformation) bool {
        return false;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(NetworkInformation);
        pub const Meta = struct {
            pub const name = "NetworkInformation";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const effectiveType = bridge.accessor(NetworkInformation.getEffectiveType, null, .{});
        pub const rtt = bridge.accessor(NetworkInformation.getRtt, null, .{});
        pub const downlink = bridge.accessor(NetworkInformation.getDownlink, null, .{});
        pub const saveData = bridge.accessor(NetworkInformation.getSaveData, null, .{});
        pub const onchange = EventTarget.handlerAccessor(NetworkInformation, "change");
    };
};

pub const BatteryManager = struct {
    pub const Proto = EventTarget;

    _proto: *EventTarget,

    pub fn asEventTarget(self: *BatteryManager) *EventTarget {
        return self._proto;
    }

    fn getCharging(_: *const BatteryManager) bool {
        return true;
    }

    fn getChargingTime(_: *const BatteryManager) f64 {
        return 0.0;
    }

    fn getDischargingTime(_: *const BatteryManager) f64 {
        return std.math.inf(f64);
    }

    fn getLevel(_: *const BatteryManager) f64 {
        return 1.0;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(BatteryManager);
        pub const Meta = struct {
            pub const name = "BatteryManager";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const charging = bridge.accessor(BatteryManager.getCharging, null, .{});
        pub const chargingTime = bridge.accessor(BatteryManager.getChargingTime, null, .{});
        pub const dischargingTime = bridge.accessor(BatteryManager.getDischargingTime, null, .{});
        pub const level = bridge.accessor(BatteryManager.getLevel, null, .{});
        pub const onchargingchange = EventTarget.handlerAccessor(BatteryManager, "chargingchange");
        pub const onchargingtimechange = EventTarget.handlerAccessor(BatteryManager, "chargingtimechange");
        pub const ondischargingtimechange = EventTarget.handlerAccessor(BatteryManager, "dischargingtimechange");
        pub const onlevelchange = EventTarget.handlerAccessor(BatteryManager, "levelchange");
    };
};

const media_device_kinds = [_][]const u8{
    "audioinput",
    "videoinput",
    "audiooutput",
};

pub const MediaDeviceInfo = extern struct {
    _kind_index: u32 = 0,

    fn getDeviceId(_: *const MediaDeviceInfo) []const u8 {
        return "";
    }

    fn getKind(self: *const MediaDeviceInfo) []const u8 {
        return media_device_kinds[self._kind_index];
    }

    fn getLabel(_: *const MediaDeviceInfo) []const u8 {
        return "";
    }

    fn getGroupId(_: *const MediaDeviceInfo) []const u8 {
        return "";
    }

    fn toJSON(self: *const MediaDeviceInfo) struct {
        deviceId: []const u8,
        kind: []const u8,
        label: []const u8,
        groupId: []const u8,
    } {
        return .{
            .deviceId = "",
            .kind = self.getKind(),
            .label = "",
            .groupId = "",
        };
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MediaDeviceInfo);
        pub const Meta = struct {
            pub const name = "MediaDeviceInfo";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const deviceId = bridge.accessor(MediaDeviceInfo.getDeviceId, null, .{});
        pub const kind = bridge.accessor(MediaDeviceInfo.getKind, null, .{});
        pub const label = bridge.accessor(MediaDeviceInfo.getLabel, null, .{});
        pub const groupId = bridge.accessor(MediaDeviceInfo.getGroupId, null, .{});
        pub const toJSON = bridge.function(MediaDeviceInfo.toJSON, .{});
    };
};

pub const MediaDevices = struct {
    pub const Proto = EventTarget;

    _proto: *EventTarget,
    _devices: [media_device_kinds.len]MediaDeviceInfo = .{
        .{ ._kind_index = 0 },
        .{ ._kind_index = 1 },
        .{ ._kind_index = 2 },
    },

    comptime {
        if (@offsetOf(MediaDevices, "_devices") == 0) {
            @compileError("_devices aliases MediaDevices");
        }
    }

    pub fn asEventTarget(self: *MediaDevices) *EventTarget {
        return self._proto;
    }

    fn enumerateDevices(self: *MediaDevices, exec: *const Execution) !js.Promise {
        const list = [media_device_kinds.len]*MediaDeviceInfo{
            &self._devices[0],
            &self._devices[1],
            &self._devices[2],
        };
        return exec.js.local.?.resolvePromise(list);
    }

    const SupportedConstraints = struct {
        aspectRatio: bool = true,
        autoGainControl: bool = true,
        brightness: bool = true,
        channelCount: bool = true,
        colorTemperature: bool = true,
        contrast: bool = true,
        deviceId: bool = true,
        displaySurface: bool = true,
        echoCancellation: bool = true,
        exposureCompensation: bool = true,
        exposureMode: bool = true,
        exposureTime: bool = true,
        facingMode: bool = true,
        focusDistance: bool = true,
        focusMode: bool = true,
        frameRate: bool = true,
        groupId: bool = true,
        height: bool = true,
        iso: bool = true,
        latency: bool = true,
        noiseSuppression: bool = true,
        pan: bool = true,
        pointsOfInterest: bool = true,
        resizeMode: bool = true,
        sampleRate: bool = true,
        sampleSize: bool = true,
        saturation: bool = true,
        sharpness: bool = true,
        suppressLocalAudioPlayback: bool = true,
        tilt: bool = true,
        torch: bool = true,
        whiteBalanceMode: bool = true,
        width: bool = true,
        zoom: bool = true,
    };

    fn getSupportedConstraints(_: *const MediaDevices) SupportedConstraints {
        return .{};
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(MediaDevices);
        pub const Meta = struct {
            pub const name = "MediaDevices";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const enumerateDevices = bridge.function(MediaDevices.enumerateDevices, .{});
        pub const getSupportedConstraints = bridge.function(MediaDevices.getSupportedConstraints, .{});
        pub const ondevicechange = EventTarget.handlerAccessor(MediaDevices, "devicechange");
    };
};

const VoiceSpec = struct {
    platform: identity.PlatformFamily,
    name: []const u8,
    lang: []const u8,
    local_service: bool = true,
    is_default: bool = false,
};

const platform_voices = [_]VoiceSpec{
    .{ .platform = .windows, .name = "Microsoft David - English (United States)", .lang = "en-US", .is_default = true },
    .{ .platform = .windows, .name = "Microsoft Zira - English (United States)", .lang = "en-US" },
    .{ .platform = .macos, .name = "Samantha", .lang = "en-US", .is_default = true },
    .{ .platform = .macos, .name = "Alex", .lang = "en-US" },
    .{ .platform = .android, .name = "Google US English", .lang = "en-US", .is_default = true },
};

pub const SpeechSynthesisVoice = extern struct {
    _spec_index: u32 = 0,

    fn getDefault(self: *const SpeechSynthesisVoice) bool {
        return platform_voices[self._spec_index].is_default;
    }

    fn getLang(self: *const SpeechSynthesisVoice) []const u8 {
        return platform_voices[self._spec_index].lang;
    }

    fn getLocalService(self: *const SpeechSynthesisVoice) bool {
        return platform_voices[self._spec_index].local_service;
    }

    fn getName(self: *const SpeechSynthesisVoice) []const u8 {
        return platform_voices[self._spec_index].name;
    }

    fn getVoiceURI(self: *const SpeechSynthesisVoice) []const u8 {
        return platform_voices[self._spec_index].name;
    }

    pub const JsApi = struct {
        pub const bridge = js.Bridge(SpeechSynthesisVoice);
        pub const Meta = struct {
            pub const name = "SpeechSynthesisVoice";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const default = bridge.accessor(SpeechSynthesisVoice.getDefault, null, .{});
        pub const lang = bridge.accessor(SpeechSynthesisVoice.getLang, null, .{});
        pub const localService = bridge.accessor(SpeechSynthesisVoice.getLocalService, null, .{});
        pub const name = bridge.accessor(SpeechSynthesisVoice.getName, null, .{});
        pub const voiceURI = bridge.accessor(SpeechSynthesisVoice.getVoiceURI, null, .{});
    };
};

pub const SpeechSynthesis = struct {
    pub const Proto = EventTarget;

    _proto: *EventTarget,
    _voices: [platform_voices.len]SpeechSynthesisVoice = .{
        .{ ._spec_index = 0 },
        .{ ._spec_index = 1 },
        .{ ._spec_index = 2 },
        .{ ._spec_index = 3 },
        .{ ._spec_index = 4 },
    },

    comptime {
        if (@offsetOf(SpeechSynthesis, "_voices") == 0) {
            @compileError("_voices aliases SpeechSynthesis");
        }
    }

    pub fn asEventTarget(self: *SpeechSynthesis) *EventTarget {
        return self._proto;
    }

    fn getPending(_: *const SpeechSynthesis) bool {
        return false;
    }

    fn getSpeaking(_: *const SpeechSynthesis) bool {
        return false;
    }

    fn getPaused(_: *const SpeechSynthesis) bool {
        return false;
    }

    fn getVoices(self: *SpeechSynthesis, exec: *const Execution) ![]const *SpeechSynthesisVoice {
        const id = exec.session.browser.http_client.zenith_identity orelse return &.{};
        var matched: [platform_voices.len]*SpeechSynthesisVoice = undefined;
        var count: usize = 0;
        for (platform_voices, 0..) |spec, idx| {
            if (spec.platform == id.platform_family) {
                matched[count] = &self._voices[idx];
                count += 1;
            }
        }
        if (count == 0) return &.{};
        return try exec.local_arena.dupe(*SpeechSynthesisVoice, matched[0..count]);
    }

    fn noop(_: *const SpeechSynthesis) void {}

    pub const JsApi = struct {
        pub const bridge = js.Bridge(SpeechSynthesis);
        pub const Meta = struct {
            pub const name = "SpeechSynthesis";
            pub var class_id: bridge.ClassId = undefined;
        };

        pub const pending = bridge.accessor(SpeechSynthesis.getPending, null, .{});
        pub const speaking = bridge.accessor(SpeechSynthesis.getSpeaking, null, .{});
        pub const paused = bridge.accessor(SpeechSynthesis.getPaused, null, .{});
        pub const onvoiceschanged = EventTarget.handlerAccessor(SpeechSynthesis, "voiceschanged");
        pub const getVoices = bridge.function(SpeechSynthesis.getVoices, .{});
        pub const speak = bridge.function(SpeechSynthesis.noop, .{ .noop = true });
        pub const cancel = bridge.function(SpeechSynthesis.noop, .{ .noop = true });
        pub const pause = bridge.function(SpeechSynthesis.noop, .{ .noop = true });
        pub const @"resume" = bridge.function(SpeechSynthesis.noop, .{ .noop = true });
    };
};

const testing = @import("../testing.zig");

fn expectJs(frame: *Frame, expression: [:0]const u8) !void {
    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();
    const value = try ls.local.exec(expression, null);
    try testing.expect(value.toBool());
}

test "zenith.identity_hooks: desktop, mobile, and default JS surfaces match derived profile" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    defer {
        client.zenith_identity = prev_id;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();

        try expectJs(frame, "navigator.platform === 'Linux x86_64'");
        try expectJs(frame, "navigator.vendor === 'Google Inc.'");
        try expectJs(frame, "navigator.appVersion.startsWith('5.0 (X11; Linux x86_64)')");
        try expectJs(frame, "typeof window.chrome === 'object' && window.chrome === window.chrome");
        try expectJs(frame, "navigator.plugins instanceof PluginArray && navigator.plugins.length === 5");
        try expectJs(frame, "navigator.plugins[0] instanceof Plugin && navigator.plugins[0].name === 'PDF Viewer'");
        try expectJs(frame, "navigator.plugins.namedItem('Chrome PDF Viewer') === navigator.plugins[1]");
        try expectJs(frame, "'PDF Viewer' in navigator.plugins && [...navigator.plugins].length === 5");
        try expectJs(frame, "navigator.mimeTypes instanceof MimeTypeArray && navigator.mimeTypes.length === 2");
        try expectJs(frame, "navigator.mimeTypes[0] instanceof MimeType && navigator.mimeTypes[0].type === 'application/pdf'");
        try expectJs(frame, "navigator.mimeTypes[0].enabledPlugin === navigator.plugins[0]");
        try expectJs(frame, "navigator.plugins[0][0] === navigator.mimeTypes[0] && [...navigator.plugins[0]].length === 2");
        try expectJs(frame, "[...navigator.mimeTypes].length === 2 && 'application/pdf' in navigator.mimeTypes");
        try expectJs(frame,
            \\(() => {
            \\  const pNames = Object.getOwnPropertyNames(navigator.plugins).filter(n => isNaN(+n));
            \\  const mNames = new Set(Object.getOwnPropertyNames(navigator.mimeTypes).filter(n => isNaN(+n)));
            \\  return pNames.length === 5 && mNames.has('application/pdf') && mNames.has('text/pdf') &&
            \\    Object.values(navigator.plugins[0]).length === 2 &&
            \\    Object.values(navigator.plugins[0]).every(mt => mNames.has(mt.type));
            \\})()
        );
        try expectJs(frame, "navigator.userAgentData.mobile === false && navigator.userAgentData.platform === 'Linux'");
        try expectJs(frame, "navigator.userAgentData.brands.length === 3 && navigator.userAgentData.brands[0].brand === 'Google Chrome'");
        try expectJs(frame, "navigator.userAgentData.toJSON().brands[1].brand === 'Not/A)Brand'");

        try expectJs(frame, "(() => { window.__hev = null; navigator.userAgentData.getHighEntropyValues(['architecture','bitness','uaFullVersion','fullVersionList','formFactors']).then(v => { window.__hev = v; }); return true; })()");
        {
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            ls.local.runMicrotasks();
        }
        try expectJs(frame, "window.__hev !== null && window.__hev.architecture === 'x86' && window.__hev.bitness === '64'");
        try expectJs(frame, "window.__hev.uaFullVersion === '159.0.0.0' && window.__hev.formFactors[0] === 'Desktop'");
        try expectJs(frame, "window.__hev.fullVersionList.length === 3 && window.__hev.fullVersionList[0].version === '159.0.0.0'");
    }

    const mobile = try identity.resolve(.{ .mobile = true });
    try identity.applyToClient(mobile, client);
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();

        try expectJs(frame, "navigator.platform === 'Linux armv8l' && navigator.vendor === 'Google Inc.'");
        try expectJs(frame, "navigator.userAgentData.mobile === true && navigator.userAgentData.platform === 'Android'");
        try expectJs(frame, "navigator.plugins.length === 0 && navigator.mimeTypes.length === 0");
        try expectJs(frame, "[...navigator.plugins].length === 0 && [...navigator.mimeTypes].length === 0");
        try expectJs(frame, "!('application/pdf' in navigator.mimeTypes) && navigator.plugins.namedItem('PDF Viewer') === null");
    }

    client.zenith_identity = null;
    client.clearUserAgentOverride();
    client.clearAcceptLanguageOverride();
    {
        const frame = try testing.createFrame();
        defer testing.test_session.closeAllPages();

        try expectJs(frame, "typeof window.chrome === 'undefined'");
        try expectJs(frame, "navigator.vendor === ''");
        try expectJs(frame, "navigator.plugins.length === 0 && navigator.mimeTypes.length === 0");
    }
}

test "zenith.identity_hooks: validateUserAgent accepts Mozilla and rejects non-printable" {
    try identity.validateUserAgent("Lightpanda/1.0");
    try identity.validateUserAgent("mozilla/1.0");
    try identity.validateUserAgent("Mozilla/5.0 (X11; Linux x86_64)");
    try testing.expectError(error.NonPrintable, identity.validateUserAgent("bad\x01ua"));
    try lp.Config.validateUserAgent("Mozilla/5.0");
    try testing.expectError(error.NonPrintable, lp.Config.validateUserAgent("bad\x01ua"));
}

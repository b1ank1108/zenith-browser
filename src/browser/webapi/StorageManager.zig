// Copyright (C) 2023-2026 Lightpanda (Selecy SAS)
//
// Francis Bouvier <francis@lightpanda.io>
// Pierre Tachoire <pierre@lightpanda.io>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as
// published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

const lp = @import("lightpanda");
const js = @import("../js/js.zig");
const Execution = js.Execution;

pub fn registerTypes() []const type {
    return &.{StorageManager}; // zenith-hook: fingerprint
}

const StorageManager = @This();

_pad: bool = false,

const UsageDetails = struct {};

const StorageEstimateDict = struct {
    quota: u64,
    usage: u64,
    usageDetails: UsageDetails = .{},
};

fn estimate(_: *const StorageManager, exec: *const Execution) !js.Promise {
    return exec.js.local.?.resolvePromise(StorageEstimateDict{ // zenith-hook: fingerprint
        .quota = lp.zenith.fingerprint.storageQuota(exec.session),
        .usage = 0,
    });
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(StorageManager);
    pub const Meta = struct {
        pub const name = "StorageManager";
        pub var class_id: bridge.ClassId = undefined;
        pub const empty_with_no_proto = true;
    };
    pub const estimate = bridge.function(StorageManager.estimate, .{});
};

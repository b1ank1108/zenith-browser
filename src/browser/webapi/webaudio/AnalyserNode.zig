// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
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

// https://webaudio.github.io/web-audio-api/#AnalyserNode
// zenith-hook: fingerprint

const std = @import("std");

const js = @import("../../js/js.zig");
const Frame = @import("../../Frame.zig");
const Factory = @import("../../Factory.zig");

const EventTarget = @import("../EventTarget.zig");

const Bus = @import("dsp/Bus.zig");
const math = @import("dsp/math.zig");
const render = @import("render.zig");
const AudioNode = @import("AudioNode.zig");
const BaseAudioContext = @import("BaseAudioContext.zig");

const AnalyserNode = @This();

pub const Proto = AudioNode;

const min_fft_size: u32 = 32;
const max_fft_size: u32 = 32768;
const default_fft_size: u32 = 2048;

_proto: *AudioNode,
_fft_size: u32 = default_fft_size,
_min_decibels: f64 = -100.0,
_max_decibels: f64 = -30.0,
_smoothing_time_constant: f64 = 0.8,
_ring: []f32,
_write_index: usize = 0,
_smoothing_buf: []f64,
_last_analysis_render: u64 = 0,

const Options = struct {
    channelCount: ?u32 = null,
    channelCountMode: ?AudioNode.ChannelCountMode = null,
    channelInterpretation: ?AudioNode.ChannelInterpretation = null,
    fftSize: u32 = default_fft_size,
    maxDecibels: f64 = -30.0,
    minDecibels: f64 = -100.0,
    smoothingTimeConstant: f64 = 0.8,
};

fn constructor(context: *BaseAudioContext, options_: ?Options) !*AnalyserNode {
    return create(context, options_ orelse .{});
}

pub fn create(context: *BaseAudioContext, options: Options) !*AnalyserNode {
    if (!isValidFftSize(options.fftSize)) return error.IndexSizeError;
    if (std.math.isNan(options.minDecibels) or std.math.isNan(options.maxDecibels) or options.minDecibels >= options.maxDecibels) {
        return error.IndexSizeError;
    }
    if (std.math.isNan(options.smoothingTimeConstant) or options.smoothingTimeConstant < 0.0 or options.smoothingTimeConstant > 1.0) {
        return error.IndexSizeError;
    }

    const allocator = context._arena.allocator();
    const ring = try allocator.alloc(f32, max_fft_size);
    @memset(ring, 0);
    const smoothing_buf = try allocator.alloc(f64, max_fft_size / 2);
    @memset(smoothing_buf, 0);

    const self = try Factory.chainedWithAllocator(allocator, .{
        EventTarget{ ._type = .audio_node },
        AudioNode.init(context, .{ .type = .analyser, .inputs = 1, .outputs = 1 }),
        AnalyserNode{
            ._proto = undefined,
            ._fft_size = options.fftSize,
            ._min_decibels = options.minDecibels,
            ._max_decibels = options.maxDecibels,
            ._smoothing_time_constant = options.smoothingTimeConstant,
            ._ring = ring,
            ._smoothing_buf = smoothing_buf,
        },
    });
    try self._proto.setup(.{
        .channelCount = options.channelCount,
        .channelCountMode = options.channelCountMode,
        .channelInterpretation = options.channelInterpretation,
    });
    return self;
}

fn isValidFftSize(size: u32) bool {
    return size >= min_fft_size and size <= max_fft_size and std.math.isPowerOfTwo(size);
}

fn getFftSize(self: *const AnalyserNode) u32 {
    return self._fft_size;
}

fn setFftSize(self: *AnalyserNode, size: u32) !void {
    if (!isValidFftSize(size)) return error.IndexSizeError;
    if (self._fft_size != size) {
        self._fft_size = size;
        @memset(self._smoothing_buf, 0);
        self._last_analysis_render = 0;
    }
}

fn getFrequencyBinCount(self: *const AnalyserNode) u32 {
    return self._fft_size / 2;
}

fn getMinDecibels(self: *const AnalyserNode) f64 {
    return self._min_decibels;
}

fn setMinDecibels(self: *AnalyserNode, value: f64) !void {
    if (std.math.isNan(value) or value >= self._max_decibels) return error.IndexSizeError;
    self._min_decibels = value;
}

fn getMaxDecibels(self: *const AnalyserNode) f64 {
    return self._max_decibels;
}

fn setMaxDecibels(self: *AnalyserNode, value: f64) !void {
    if (std.math.isNan(value) or value <= self._min_decibels) return error.IndexSizeError;
    self._max_decibels = value;
}

fn getSmoothingTimeConstant(self: *const AnalyserNode) f64 {
    return self._smoothing_time_constant;
}

fn setSmoothingTimeConstant(self: *AnalyserNode, value: f64) !void {
    if (std.math.isNan(value) or value < 0.0 or value > 1.0) return error.IndexSizeError;
    self._smoothing_time_constant = value;
}

/// Pass input through unchanged to output while recording mono-downmixed samples
/// into the circular ring buffer for time- and frequency-domain reads.
pub fn process(self: *AnalyserNode, r: *render.Quantum, input: *const Bus, output: *Bus) !void {
    try output.setChannels(r.allocator, input.channels);
    for (0..input.channels) |c| {
        @memcpy(output.channel(c), input.constChannel(c));
    }

    const scale: f32 = if (input.channels > 0) 1.0 / @as(f32, @floatFromInt(input.channels)) else 0.0;
    for (0..Bus.quantum) |i| {
        var sum: f32 = 0;
        for (0..input.channels) |c| {
            sum += input.constChannel(c)[i];
        }
        self._ring[self._write_index] = sum * scale;
        self._write_index = (self._write_index + 1) & (max_fft_size - 1);
    }
}

fn getFloatTimeDomainData(self: *const AnalyserNode, array: js.Value, frame: *Frame) !void {
    if (!array.isFloat32Array()) return error.TypeError;
    const dst = (js.ArrayBufferRef(.float32){ .local = frame.js.local.?, .handle = array.handle }).slice();
    const n = @min(dst.len, @as(usize, self._fft_size));
    const start = (self._write_index + max_fft_size - self._fft_size) & (max_fft_size - 1);
    for (0..n) |i| {
        dst[i] = self._ring[(start + i) & (max_fft_size - 1)];
    }
}

fn getByteTimeDomainData(self: *const AnalyserNode, array: js.Value, frame: *Frame) !void {
    if (!array.isUint8Array()) return error.TypeError;
    const dst = (js.ArrayBufferRef(.uint8){ .local = frame.js.local.?, .handle = array.handle }).slice();
    const n = @min(dst.len, @as(usize, self._fft_size));
    const start = (self._write_index + max_fft_size - self._fft_size) & (max_fft_size - 1);
    for (0..n) |i| {
        const x: f64 = self._ring[(start + i) & (max_fft_size - 1)];
        const scaled = @floor(128.0 * (x + 1.0));
        dst[i] = @intFromFloat(std.math.clamp(scaled, 0.0, 255.0));
    }
}

fn getFloatFrequencyData(self: *AnalyserNode, array: js.Value, frame: *Frame) !void {
    if (!array.isFloat32Array()) return error.TypeError;
    const dst = (js.ArrayBufferRef(.float32){ .local = frame.js.local.?, .handle = array.handle }).slice();
    try self.updateFrequencyData(frame.local_arena);
    const bins = @min(dst.len, @as(usize, self._fft_size / 2));
    for (0..bins) |k| {
        const mag = self._smoothing_buf[k];
        dst[k] = if (mag <= 0.0) -std.math.inf(f32) else math.linearToDecibels(@floatCast(mag));
    }
}

fn getByteFrequencyData(self: *AnalyserNode, array: js.Value, frame: *Frame) !void {
    if (!array.isUint8Array()) return error.TypeError;
    const dst = (js.ArrayBufferRef(.uint8){ .local = frame.js.local.?, .handle = array.handle }).slice();
    try self.updateFrequencyData(frame.local_arena);
    const bins = @min(dst.len, @as(usize, self._fft_size / 2));
    const min_db = self._min_decibels;
    const range_scale = 1.0 / (self._max_decibels - min_db);
    for (0..bins) |k| {
        const mag = self._smoothing_buf[k];
        if (mag <= 0.0) {
            dst[k] = 0;
            continue;
        }
        const db: f64 = math.linearToDecibels(@floatCast(mag));
        const scaled = 255.0 * (db - min_db) * range_scale;
        dst[k] = @intFromFloat(std.math.clamp(scaled, 0.0, 255.0));
    }
}

const Complex = struct { re: f64, im: f64 };

fn updateFrequencyData(self: *AnalyserNode, scratch: std.mem.Allocator) !void {
    const render_count = self._proto._context._render_count;
    if (render_count != 0 and self._last_analysis_render == render_count) {
        return;
    }

    const n: usize = self._fft_size;
    const half = n / 2;
    const work = try scratch.alloc(Complex, n);
    const start = (self._write_index + max_fft_size - n) & (max_fft_size - 1);

    // Web Audio API §2.10.2 Blackman window (alpha = 0.16).
    const inv_n = 1.0 / @as(f64, @floatFromInt(n));
    const two_pi_over_n = 2.0 * std.math.pi * inv_n;
    const four_pi_over_n = 4.0 * std.math.pi * inv_n;
    for (0..n) |i| {
        const fi: f64 = @floatFromInt(i);
        const w = 0.42 - 0.5 * @cos(two_pi_over_n * fi) + 0.08 * @cos(four_pi_over_n * fi);
        const sample: f64 = self._ring[(start + i) & (max_fft_size - 1)];
        work[i] = .{ .re = sample * w, .im = 0.0 };
    }

    forwardFft(work);

    const k_smooth = self._smoothing_time_constant;
    const one_minus_k = 1.0 - k_smooth;
    for (0..half) |k| {
        var mag = @sqrt(work[k].re * work[k].re + work[k].im * work[k].im) * inv_n;
        if (!std.math.isFinite(mag)) mag = 0.0;
        const smoothed = k_smooth * self._smoothing_buf[k] + one_minus_k * mag;
        self._smoothing_buf[k] = if (std.math.isFinite(smoothed)) smoothed else 0.0;
    }

    self._last_analysis_render = render_count;
}

fn forwardFft(data: []Complex) void {
    const n = data.len;
    std.debug.assert(std.math.isPowerOfTwo(n));

    var j: usize = 0;
    for (1..n) |i| {
        var bit = n >> 1;
        while (j & bit != 0) : (bit >>= 1) {
            j ^= bit;
        }
        j |= bit;
        if (i < j) {
            std.mem.swap(Complex, &data[i], &data[j]);
        }
    }

    var len: usize = 2;
    while (len <= n) : (len <<= 1) {
        const half = len / 2;
        const angle = -2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        const w_step: Complex = .{ .re = @cos(angle), .im = @sin(angle) };
        var start: usize = 0;
        while (start < n) : (start += len) {
            var w: Complex = .{ .re = 1.0, .im = 0.0 };
            for (0..half) |k| {
                const a = data[start + k];
                const b = data[start + k + half];
                const t: Complex = .{
                    .re = b.re * w.re - b.im * w.im,
                    .im = b.re * w.im + b.im * w.re,
                };
                data[start + k] = .{ .re = a.re + t.re, .im = a.im + t.im };
                data[start + k + half] = .{ .re = a.re - t.re, .im = a.im - t.im };
                const next_re = w.re * w_step.re - w.im * w_step.im;
                const next_im = w.re * w_step.im + w.im * w_step.re;
                w = .{ .re = next_re, .im = next_im };
            }
        }
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(AnalyserNode);

    pub const Meta = struct {
        pub const name = "AnalyserNode";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(AnalyserNode.constructor, .{});
    pub const fftSize = bridge.accessor(AnalyserNode.getFftSize, AnalyserNode.setFftSize, .{});
    pub const frequencyBinCount = bridge.accessor(AnalyserNode.getFrequencyBinCount, null, .{});
    pub const minDecibels = bridge.accessor(AnalyserNode.getMinDecibels, AnalyserNode.setMinDecibels, .{});
    pub const maxDecibels = bridge.accessor(AnalyserNode.getMaxDecibels, AnalyserNode.setMaxDecibels, .{});
    pub const smoothingTimeConstant = bridge.accessor(AnalyserNode.getSmoothingTimeConstant, AnalyserNode.setSmoothingTimeConstant, .{});
    pub const getFloatFrequencyData = bridge.function(AnalyserNode.getFloatFrequencyData, .{});
    pub const getByteFrequencyData = bridge.function(AnalyserNode.getByteFrequencyData, .{});
    pub const getFloatTimeDomainData = bridge.function(AnalyserNode.getFloatTimeDomainData, .{});
    pub const getByteTimeDomainData = bridge.function(AnalyserNode.getByteTimeDomainData, .{});
};

const testing = std.testing;
test "webaudio.AnalyserNode: forward FFT detects pure sine bin" {
    var data: [64]Complex = undefined;
    for (&data, 0..) |*slot, n| {
        const theta = 2.0 * std.math.pi * 4.0 * @as(f64, @floatFromInt(n)) / 64.0;
        slot.* = .{ .re = @sin(theta), .im = 0.0 };
    }
    forwardFft(&data);
    const bin4 = @sqrt(data[4].re * data[4].re + data[4].im * data[4].im) / 64.0;
    const bin1 = @sqrt(data[1].re * data[1].re + data[1].im * data[1].im) / 64.0;
    try testing.expectApproxEqAbs(@as(f64, 0.5), bin4, 1e-6);
    try testing.expectApproxEqAbs(@as(f64, 0.0), bin1, 1e-6);
}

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

// https://webaudio.github.io/web-audio-api/#BiquadFilterNode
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
const AudioParam = @import("AudioParam.zig");
const BaseAudioContext = @import("BaseAudioContext.zig");

const BiquadFilterNode = @This();

pub const Proto = AudioNode;

// 1200 * log2(FLT_MAX) and 40 * log10(FLT_MAX) per W3C Web Audio spec.
const max_detune: f32 = 153600;
const max_gain: f32 = 1541.2736;

pub const BiquadFilterType = enum {
    lowpass,
    highpass,
    bandpass,
    lowshelf,
    highshelf,
    peaking,
    notch,
    allpass,

    pub const js_enum_from_string = true;
};

const ChannelState = struct {
    x1: f64 = 0,
    x2: f64 = 0,
    y1: f64 = 0,
    y2: f64 = 0,
};

const Coeffs = struct {
    b0: f64 = 1,
    b1: f64 = 0,
    b2: f64 = 0,
    a1: f64 = 0,
    a2: f64 = 0,

    const passthrough: Coeffs = .{ .b0 = 1, .b1 = 0, .b2 = 0, .a1 = 0, .a2 = 0 };
    const zero: Coeffs = .{ .b0 = 0, .b1 = 0, .b2 = 0, .a1 = 0, .a2 = 0 };

    fn normalized(b0: f64, b1: f64, b2: f64, a0: f64, a1: f64, a2: f64) Coeffs {
        if (a0 == 0.0 or !std.math.isFinite(a0)) return passthrough;
        const inv = 1.0 / a0;
        return .{
            .b0 = b0 * inv,
            .b1 = b1 * inv,
            .b2 = b2 * inv,
            .a1 = a1 * inv,
            .a2 = a2 * inv,
        };
    }
};

_proto: *AudioNode,
_type: BiquadFilterType = .lowpass,
_frequency: *AudioParam,
_detune: *AudioParam,
_q: *AudioParam,
_gain: *AudioParam,
_state: [Bus.max_channels]ChannelState = @splat(.{}),

const Options = struct {
    Q: f32 = 1,
    channelCount: ?u32 = null,
    channelCountMode: ?AudioNode.ChannelCountMode = null,
    channelInterpretation: ?AudioNode.ChannelInterpretation = null,
    detune: f32 = 0,
    frequency: f32 = 350,
    gain: f32 = 0,
    type: BiquadFilterType = .lowpass,
};

fn constructor(context: *BaseAudioContext, options_: ?Options) !*BiquadFilterNode {
    return create(context, options_ orelse .{});
}

pub fn create(context: *BaseAudioContext, options: Options) !*BiquadFilterNode {
    const nyquist = context._sample_rate / 2;
    const self = try Factory.chainedWithAllocator(context._arena.allocator(), .{
        EventTarget{ ._type = .audio_node },
        AudioNode.init(context, .{ .type = .biquad_filter, .inputs = 1, .outputs = 1 }),
        BiquadFilterNode{
            ._proto = undefined,
            ._type = options.type,
            ._frequency = try AudioParam.init(context, .{ .default = 350, .min = 0, .max = nyquist }),
            ._detune = try AudioParam.init(context, .{ .default = 0, .min = -max_detune, .max = max_detune }),
            ._q = try AudioParam.init(context, .{ .default = 1 }),
            ._gain = try AudioParam.init(context, .{ .default = 0, .min = -max_gain, .max = max_gain }),
        },
    });
    try self._frequency.setInitial(options.frequency);
    try self._detune.setInitial(options.detune);
    try self._q.setInitial(options.Q);
    try self._gain.setInitial(options.gain);
    try self._proto.setup(.{
        .channelCount = options.channelCount,
        .channelCountMode = options.channelCountMode,
        .channelInterpretation = options.channelInterpretation,
    });
    return self;
}

fn getType(self: *const BiquadFilterNode) []const u8 {
    return @tagName(self._type);
}

// An unknown enum value is ignored, as for any IDL enum attribute.
fn setType(self: *BiquadFilterNode, value: []const u8) void {
    const typ = std.meta.stringToEnum(BiquadFilterType, value) orelse return;
    self._type = typ;
}

fn getFrequency(self: *const BiquadFilterNode) *AudioParam {
    return self._frequency;
}

fn getDetune(self: *const BiquadFilterNode) *AudioParam {
    return self._detune;
}

fn getQ(self: *const BiquadFilterNode) *AudioParam {
    return self._q;
}

fn getGain(self: *const BiquadFilterNode) *AudioParam {
    return self._gain;
}

fn getFrequencyResponse(
    self: *const BiquadFilterNode,
    frequency_hz: js.Value,
    mag_response: js.Value,
    phase_response: js.Value,
    frame: *Frame,
) !void {
    if (!frequency_hz.isFloat32Array() or !mag_response.isFloat32Array() or !phase_response.isFloat32Array()) {
        return error.TypeError;
    }
    const local = frame.js.local.?;
    const freqs = (js.ArrayBufferRef(.float32){ .local = local, .handle = frequency_hz.handle }).slice();
    const mags = (js.ArrayBufferRef(.float32){ .local = local, .handle = mag_response.handle }).slice();
    const phases = (js.ArrayBufferRef(.float32){ .local = local, .handle = phase_response.handle }).slice();
    if (mags.len < freqs.len or phases.len < freqs.len) {
        return error.InvalidAccessError;
    }

    const context = self._proto._context;
    const sample_rate: f64 = context._sample_rate;
    const now = context.currentTime();
    const coeffs = computeCoeffs(
        self._type,
        sample_rate,
        paramValueAt(self._frequency, now),
        paramValueAt(self._detune, now),
        paramValueAt(self._q, now),
        paramValueAt(self._gain, now),
    );
    evaluateFrequencyResponse(coeffs, sample_rate, freqs, mags, phases);
}

fn paramValueAt(param: *const AudioParam, now: f64) f32 {
    if (param._timeline.isEmpty()) return param._intrinsic;
    return std.math.clamp(param._timeline.valueAt(now, param._intrinsic), param._min, param._max);
}

pub fn process(self: *BiquadFilterNode, r: *render.Quantum, input: *const Bus, output: *Bus) !void {
    try output.setChannels(r.allocator, input.channels);
    const sample_rate: f64 = r.sample_rate;

    const sample_accurate = (self._frequency.isAudioRate() and self._frequency.hasSampleAccurateValues(r)) or
        (self._detune.isAudioRate() and self._detune.hasSampleAccurateValues(r)) or
        (self._q.isAudioRate() and self._q.hasSampleAccurateValues(r)) or
        (self._gain.isAudioRate() and self._gain.hasSampleAccurateValues(r));

    if (!sample_accurate) {
        const freq = try self._frequency.finalValue(r);
        const detune = try self._detune.finalValue(r);
        const q = try self._q.finalValue(r);
        const gain = try self._gain.finalValue(r);
        const c = computeCoeffs(self._type, sample_rate, freq, detune, q, gain);

        for (0..input.channels) |ch| {
            const st = &self._state[ch];
            const src = input.constChannel(ch);
            const dst = output.channel(ch);
            for (0..Bus.quantum) |i| {
                dst[i] = stepBiquad(st, c, src[i]);
            }
        }
        return;
    }

    var freqs: [Bus.quantum]f32 = undefined;
    var detunes: [Bus.quantum]f32 = undefined;
    var qs: [Bus.quantum]f32 = undefined;
    var gains: [Bus.quantum]f32 = undefined;
    try self._frequency.sampleAccurateValues(r, &freqs);
    try self._detune.sampleAccurateValues(r, &detunes);
    try self._q.sampleAccurateValues(r, &qs);
    try self._gain.sampleAccurateValues(r, &gains);

    var coeffs_buf: [Bus.quantum]Coeffs = undefined;
    for (0..Bus.quantum) |i| {
        coeffs_buf[i] = computeCoeffs(self._type, sample_rate, freqs[i], detunes[i], qs[i], gains[i]);
    }
    for (0..input.channels) |ch| {
        const st = &self._state[ch];
        const src = input.constChannel(ch);
        const dst = output.channel(ch);
        for (0..Bus.quantum) |i| {
            dst[i] = stepBiquad(st, coeffs_buf[i], src[i]);
        }
    }
}

inline fn stepBiquad(st: *ChannelState, c: Coeffs, sample: f32) f32 {
    const x: f64 = if (std.math.isFinite(sample)) sample else 0.0;
    const y = c.b0 * x + c.b1 * st.x1 + c.b2 * st.x2 - c.a1 * st.y1 - c.a2 * st.y2;
    const clean_y = if (std.math.isFinite(y)) y else 0.0;
    st.x2 = st.x1;
    st.x1 = x;
    st.y2 = st.y1;
    st.y1 = clean_y;
    return @floatCast(clean_y);
}

// W3C Web Audio API §1.26 / RBJ Audio EQ Cookbook second-order IIR biquad coefficients.
fn computeCoeffs(
    filter_type: BiquadFilterType,
    sample_rate: f64,
    frequency: f32,
    detune: f32,
    q_raw: f32,
    gain_raw: f32,
) Coeffs {
    if (!std.math.isFinite(sample_rate) or sample_rate <= 0.0) return Coeffs.passthrough;
    const nyquist = sample_rate * 0.5;
    const freq_f64: f64 = if (std.math.isFinite(frequency)) frequency else 0.0;
    const detune_f64: f64 = if (std.math.isFinite(detune)) detune else 0.0;
    const computed_freq = freq_f64 * math.powd(2.0, detune_f64 / 1200.0);
    if (!std.math.isFinite(computed_freq)) return Coeffs.passthrough;

    const f0 = std.math.clamp(computed_freq / nyquist, 0.0, 1.0);
    const q: f64 = if (std.math.isFinite(q_raw)) q_raw else 1.0;
    const gain_db: f64 = if (std.math.isFinite(gain_raw)) std.math.clamp(gain_raw, -max_gain, max_gain) else 0.0;

    switch (filter_type) {
        .lowpass => {
            if (f0 >= 1.0) return Coeffs.passthrough;
            if (f0 <= 0.0) return Coeffs.zero;
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const sin_w0 = @sin(w0);
            const q_lin = math.powd(10.0, std.math.clamp(q, -1000.0, 1000.0) / 20.0);
            const alpha = sin_w0 / (2.0 * q_lin);
            const one_minus_cos = 1.0 - cos_w0;
            return Coeffs.normalized(
                one_minus_cos * 0.5,
                one_minus_cos,
                one_minus_cos * 0.5,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            );
        },
        .highpass => {
            if (f0 >= 1.0) return Coeffs.zero;
            if (f0 <= 0.0) return Coeffs.passthrough;
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const sin_w0 = @sin(w0);
            const q_lin = math.powd(10.0, std.math.clamp(q, -1000.0, 1000.0) / 20.0);
            const alpha = sin_w0 / (2.0 * q_lin);
            const one_plus_cos = 1.0 + cos_w0;
            return Coeffs.normalized(
                one_plus_cos * 0.5,
                -one_plus_cos,
                one_plus_cos * 0.5,
                1.0 + alpha,
                -2.0 * cos_w0,
                1.0 - alpha,
            );
        },
        .bandpass => {
            if (f0 <= 0.0 or f0 >= 1.0) return Coeffs.zero;
            if (q <= 0.0) return Coeffs.passthrough;
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const alpha = @sin(w0) / (2.0 * q);
            return Coeffs.normalized(alpha, 0.0, -alpha, 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha);
        },
        .lowshelf => {
            const a = math.powd(10.0, gain_db / 40.0);
            if (f0 >= 1.0) return .{ .b0 = a * a };
            if (f0 <= 0.0) return Coeffs.passthrough;
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const two_sqrt_a_alpha = @sqrt(2.0 * a) * @sin(w0);
            const a_plus = a + 1.0;
            const a_minus = a - 1.0;
            return Coeffs.normalized(
                a * (a_plus - a_minus * cos_w0 + two_sqrt_a_alpha),
                2.0 * a * (a_minus - a_plus * cos_w0),
                a * (a_plus - a_minus * cos_w0 - two_sqrt_a_alpha),
                a_plus + a_minus * cos_w0 + two_sqrt_a_alpha,
                -2.0 * (a_minus + a_plus * cos_w0),
                a_plus + a_minus * cos_w0 - two_sqrt_a_alpha,
            );
        },
        .highshelf => {
            const a = math.powd(10.0, gain_db / 40.0);
            if (f0 >= 1.0) return Coeffs.passthrough;
            if (f0 <= 0.0) return .{ .b0 = a * a };
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const two_sqrt_a_alpha = @sqrt(2.0 * a) * @sin(w0);
            const a_plus = a + 1.0;
            const a_minus = a - 1.0;
            return Coeffs.normalized(
                a * (a_plus + a_minus * cos_w0 + two_sqrt_a_alpha),
                -2.0 * a * (a_minus + a_plus * cos_w0),
                a * (a_plus + a_minus * cos_w0 - two_sqrt_a_alpha),
                a_plus - a_minus * cos_w0 + two_sqrt_a_alpha,
                2.0 * (a_minus - a_plus * cos_w0),
                a_plus - a_minus * cos_w0 - two_sqrt_a_alpha,
            );
        },
        .peaking => {
            const a = math.powd(10.0, gain_db / 40.0);
            if (f0 <= 0.0 or f0 >= 1.0) return Coeffs.passthrough;
            if (q <= 0.0) return .{ .b0 = a * a };
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const alpha = @sin(w0) / (2.0 * q);
            return Coeffs.normalized(
                1.0 + alpha * a,
                -2.0 * cos_w0,
                1.0 - alpha * a,
                1.0 + alpha / a,
                -2.0 * cos_w0,
                1.0 - alpha / a,
            );
        },
        .notch => {
            if (f0 <= 0.0 or f0 >= 1.0) return Coeffs.passthrough;
            if (q <= 0.0) return Coeffs.zero;
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const alpha = @sin(w0) / (2.0 * q);
            return Coeffs.normalized(1.0, -2.0 * cos_w0, 1.0, 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha);
        },
        .allpass => {
            if (f0 <= 0.0 or f0 >= 1.0) return Coeffs.passthrough;
            if (q <= 0.0) return .{ .b0 = -1.0 };
            const w0 = std.math.pi * f0;
            const cos_w0 = @cos(w0);
            const alpha = @sin(w0) / (2.0 * q);
            return Coeffs.normalized(1.0 - alpha, -2.0 * cos_w0, 1.0 + alpha, 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha);
        },
    }
}

fn evaluateFrequencyResponse(
    c: Coeffs,
    sample_rate: f64,
    freqs: []const f32,
    mags: []f32,
    phases: []f32,
) void {
    const nyquist = sample_rate * 0.5;
    for (freqs, 0..) |f_raw, i| {
        const f: f64 = f_raw;
        if (!std.math.isFinite(f) or f < 0.0 or f > nyquist) {
            mags[i] = std.math.nan(f32);
            phases[i] = std.math.nan(f32);
            continue;
        }
        const omega = std.math.pi * (f / nyquist);
        const cos_w = @cos(omega);
        const sin_w = @sin(omega);
        const cos_2w = @cos(2.0 * omega);
        const sin_2w = @sin(2.0 * omega);

        const num_re = c.b0 + c.b1 * cos_w + c.b2 * cos_2w;
        const num_im = -c.b1 * sin_w - c.b2 * sin_2w;
        const den_re = 1.0 + c.a1 * cos_w + c.a2 * cos_2w;
        const den_im = -c.a1 * sin_w - c.a2 * sin_2w;
        const den_mag2 = den_re * den_re + den_im * den_im;
        if (den_mag2 == 0.0 or !std.math.isFinite(den_mag2)) {
            mags[i] = 0.0;
            phases[i] = 0.0;
            continue;
        }
        const h_re = (num_re * den_re + num_im * den_im) / den_mag2;
        const h_im = (num_im * den_re - num_re * den_im) / den_mag2;
        mags[i] = @floatCast(@sqrt(h_re * h_re + h_im * h_im));
        phases[i] = @floatCast(std.math.atan2(h_im, h_re));
    }
}

pub const JsApi = struct {
    pub const bridge = js.Bridge(BiquadFilterNode);

    pub const Meta = struct {
        pub const name = "BiquadFilterNode";
        pub var class_id: bridge.ClassId = undefined;
    };

    pub const constructor = bridge.constructor(BiquadFilterNode.constructor, .{});
    pub const @"type" = bridge.accessor(BiquadFilterNode.getType, BiquadFilterNode.setType, .{});
    pub const frequency = bridge.accessor(BiquadFilterNode.getFrequency, null, .{});
    pub const detune = bridge.accessor(BiquadFilterNode.getDetune, null, .{});
    pub const Q = bridge.accessor(BiquadFilterNode.getQ, null, .{});
    pub const gain = bridge.accessor(BiquadFilterNode.getGain, null, .{});
    pub const getFrequencyResponse = bridge.function(BiquadFilterNode.getFrequencyResponse, .{});
};

const testing = std.testing;

test "webaudio.BiquadFilterNode: frequency response and RBJ biquad filtering" {
    const sr: f64 = 48000.0;
    const freqs = [_]f32{ 0.0, 1000.0, 24000.0 };
    var mags: [3]f32 = undefined;
    var phases: [3]f32 = undefined;

    const lp = computeCoeffs(.lowpass, sr, 1000.0, 0.0, 0.0, 0.0);
    evaluateFrequencyResponse(lp, sr, &freqs, &mags, &phases);
    try testing.expectApproxEqAbs(@as(f32, 1.0), mags[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), mags[1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mags[2], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, -@as(f32, @floatCast(std.math.pi / 2.0))), phases[1], 1e-3);

    const hp = computeCoeffs(.highpass, sr, 1000.0, 0.0, 0.0, 0.0);
    evaluateFrequencyResponse(hp, sr, &freqs, &mags, &phases);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mags[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), mags[2], 1e-5);

    const ap = computeCoeffs(.allpass, sr, 1000.0, 0.0, 1.0, 0.0);
    evaluateFrequencyResponse(ap, sr, &freqs, &mags, &phases);
    for (mags) |m| try testing.expectApproxEqAbs(@as(f32, 1.0), m, 1e-5);

    const notch = computeCoeffs(.notch, sr, 1000.0, 0.0, 4.0, 0.0);
    evaluateFrequencyResponse(notch, sr, &freqs, &mags, &phases);
    try testing.expectApproxEqAbs(@as(f32, 1.0), mags[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), mags[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), mags[2], 1e-5);

    const pk = computeCoeffs(.peaking, sr, 1000.0, 0.0, 2.0, 6.0);
    evaluateFrequencyResponse(pk, sr, &freqs, &mags, &phases);
    try testing.expectApproxEqAbs(@as(f32, 1.99526), mags[1], 1e-3);

    var st_low: ChannelState = .{};
    var st_hi: ChannelState = .{};
    var low_peak: f32 = 0;
    var hi_peak: f32 = 0;
    for (0..512) |n| {
        const t = @as(f64, @floatFromInt(n)) / sr;
        const y_low = stepBiquad(&st_low, lp, @floatCast(@sin(2.0 * std.math.pi * 100.0 * t)));
        const y_hi = stepBiquad(&st_hi, lp, @floatCast(@sin(2.0 * std.math.pi * 12000.0 * t)));
        if (n >= 256) {
            low_peak = @max(low_peak, @abs(y_low));
            hi_peak = @max(hi_peak, @abs(y_hi));
        }
    }
    try testing.expect(low_peak > 0.9);
    try testing.expect(hi_peak < 0.05);
}

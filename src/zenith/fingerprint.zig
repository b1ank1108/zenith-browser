const std = @import("std");
const builtin = @import("builtin");

const lp = @import("../lightpanda.zig");
const Session = @import("../browser/Session.zig");
const Viewport = @import("../browser/Viewport.zig");
const identity = @import("identity.zig");

const GiB: u64 = 1024 * 1024 * 1024;
const default_desktop_webgl_seed: u64 = 0x57eb6100_1a2b3c4d;
const default_mobile_webgl_seed: u64 = 0x57eb6100_5e6f7a8b;

pub const GpuProfile = struct {
    unmasked_vendor: []const u8,
    unmasked_renderer: []const u8,
    max_texture_size: i64 = 16384,
    max_renderbuffer_size: i64 = 16384,
    max_cube_map_texture_size: i64 = 16384,
    max_viewport_dim: i32 = 16384,
    max_anisotropy: f32 = 16.0,
    aliased_point_size_max: f32 = 1024.0,
    max_vertex_uniform_vectors: i64 = 4096,
    max_fragment_uniform_vectors: i64 = 1024,
    max_varying_vectors: i64 = 30,
    max_combined_texture_image_units: i64 = 32,
    max_samples: i64 = 4,
};

const linux_gpus = [_]GpuProfile{
    .{
        .unmasked_vendor = "Google Inc. (Intel)",
        .unmasked_renderer = "ANGLE (Intel, Mesa Intel(R) UHD Graphics 630 (CFL GT2), OpenGL 4.6)",
        .max_viewport_dim = 16384,
        .max_fragment_uniform_vectors = 4096,
        .max_varying_vectors = 31,
    },
    .{
        .unmasked_vendor = "Google Inc. (Intel)",
        .unmasked_renderer = "ANGLE (Intel, Mesa Intel(R) Iris(R) Xe Graphics (ADL GT2), OpenGL 4.6)",
        .max_viewport_dim = 16384,
        .max_fragment_uniform_vectors = 4096,
        .max_varying_vectors = 31,
    },
    .{
        .unmasked_vendor = "Google Inc. (NVIDIA)",
        .unmasked_renderer = "ANGLE (NVIDIA, NVIDIA GeForce RTX 3060/PCIe/SSE2, OpenGL 4.5.0)",
        .max_texture_size = 32768,
        .max_renderbuffer_size = 32768,
        .max_cube_map_texture_size = 32768,
        .max_viewport_dim = 32768,
        .aliased_point_size_max = 2047.0,
        .max_fragment_uniform_vectors = 4096,
        .max_varying_vectors = 31,
        .max_samples = 8,
    },
    .{
        .unmasked_vendor = "Google Inc. (AMD)",
        .unmasked_renderer = "ANGLE (AMD, AMD Radeon RX 6700 XT (radeonsi navi22 LLVM 18.1.3), OpenGL 4.6)",
        .max_viewport_dim = 16384,
        .max_fragment_uniform_vectors = 4096,
        .max_varying_vectors = 31,
        .max_samples = 8,
    },
};

const windows_gpus = [_]GpuProfile{
    .{
        .unmasked_vendor = "Google Inc. (NVIDIA)",
        .unmasked_renderer = "ANGLE (NVIDIA, NVIDIA GeForce RTX 3060 (0x00002504) Direct3D11 vs_5_0 ps_5_0, D3D11)",
        .max_viewport_dim = 32767,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 30,
        .max_samples = 8,
    },
    .{
        .unmasked_vendor = "Google Inc. (Intel)",
        .unmasked_renderer = "ANGLE (Intel, Intel(R) UHD Graphics 630 (0x00003E9B) Direct3D11 vs_5_0 ps_5_0, D3D11)",
        .max_viewport_dim = 32767,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 30,
    },
    .{
        .unmasked_vendor = "Google Inc. (AMD)",
        .unmasked_renderer = "ANGLE (AMD, AMD Radeon RX 6600 (0x000073FF) Direct3D11 vs_5_0 ps_5_0, D3D11)",
        .max_viewport_dim = 32767,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 30,
        .max_samples = 8,
    },
    .{
        .unmasked_vendor = "Google Inc. (NVIDIA)",
        .unmasked_renderer = "ANGLE (NVIDIA, NVIDIA GeForce GTX 1660 SUPER (0x000021C4) Direct3D11 vs_5_0 ps_5_0, D3D11)",
        .max_viewport_dim = 32767,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 30,
    },
};

const macos_gpus = [_]GpuProfile{
    .{
        .unmasked_vendor = "Google Inc. (Apple)",
        .unmasked_renderer = "ANGLE (Apple, ANGLE Metal Renderer: Apple M2, Unspecified Version)",
        .max_viewport_dim = 16384,
        .aliased_point_size_max = 511.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 31,
    },
    .{
        .unmasked_vendor = "Google Inc. (Apple)",
        .unmasked_renderer = "ANGLE (Apple, ANGLE Metal Renderer: Apple M1, Unspecified Version)",
        .max_viewport_dim = 16384,
        .aliased_point_size_max = 511.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 31,
    },
    .{
        .unmasked_vendor = "Google Inc. (Apple)",
        .unmasked_renderer = "ANGLE (Apple, ANGLE Metal Renderer: Apple M3, Unspecified Version)",
        .max_viewport_dim = 16384,
        .aliased_point_size_max = 511.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 31,
    },
    .{
        .unmasked_vendor = "Google Inc. (Apple)",
        .unmasked_renderer = "ANGLE (Apple, ANGLE Metal Renderer: Apple M1 Pro, Unspecified Version)",
        .max_viewport_dim = 16384,
        .aliased_point_size_max = 511.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 31,
    },
};

const android_gpus = [_]GpuProfile{
    .{
        .unmasked_vendor = "Google Inc. (Qualcomm)",
        .unmasked_renderer = "ANGLE (Qualcomm, Adreno (TM) 740, OpenGL ES 3.2)",
        .max_texture_size = 16384,
        .max_renderbuffer_size = 16384,
        .max_cube_map_texture_size = 16384,
        .max_viewport_dim = 16384,
        .aliased_point_size_max = 1023.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 31,
    },
    .{
        .unmasked_vendor = "Google Inc. (ARM)",
        .unmasked_renderer = "ANGLE (ARM, Mali-G715, OpenGL ES 3.2)",
        .max_texture_size = 8192,
        .max_renderbuffer_size = 8192,
        .max_cube_map_texture_size = 8192,
        .max_viewport_dim = 8192,
        .aliased_point_size_max = 1023.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 30,
    },
    .{
        .unmasked_vendor = "Google Inc. (Qualcomm)",
        .unmasked_renderer = "ANGLE (Qualcomm, Adreno (TM) 650, OpenGL ES 3.2)",
        .max_texture_size = 16384,
        .max_renderbuffer_size = 16384,
        .max_cube_map_texture_size = 16384,
        .max_viewport_dim = 16384,
        .aliased_point_size_max = 1023.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 31,
    },
    .{
        .unmasked_vendor = "Google Inc. (ARM)",
        .unmasked_renderer = "ANGLE (ARM, Mali-G78, OpenGL ES 3.2)",
        .max_texture_size = 8192,
        .max_renderbuffer_size = 8192,
        .max_cube_map_texture_size = 8192,
        .max_viewport_dim = 8192,
        .aliased_point_size_max = 1023.0,
        .max_fragment_uniform_vectors = 1024,
        .max_varying_vectors = 30,
    },
};

pub const webgl1_extensions = [_][]const u8{
    "ANGLE_instanced_arrays",
    "EXT_blend_minmax",
    "EXT_clip_control",
    "EXT_color_buffer_half_float",
    "EXT_depth_clamp",
    "EXT_disjoint_timer_query",
    "EXT_float_blend",
    "EXT_frag_depth",
    "EXT_polygon_offset_clamp",
    "EXT_shader_texture_lod",
    "EXT_sRGB",
    "EXT_texture_compression_bptc",
    "EXT_texture_compression_rgtc",
    "EXT_texture_filter_anisotropic",
    "EXT_texture_mirror_clamp_to_edge",
    "KHR_parallel_shader_compile",
    "OES_element_index_uint",
    "OES_fbo_render_mipmap",
    "OES_standard_derivatives",
    "OES_texture_float",
    "OES_texture_float_linear",
    "OES_texture_half_float",
    "OES_texture_half_float_linear",
    "OES_vertex_array_object",
    "WEBGL_color_buffer_float",
    "WEBGL_compressed_texture_s3tc",
    "WEBGL_compressed_texture_s3tc_srgb",
    "WEBGL_debug_renderer_info",
    "WEBGL_debug_shaders",
    "WEBGL_depth_texture",
    "WEBGL_draw_buffers",
    "WEBGL_lose_context",
    "WEBGL_multi_draw",
};

pub const webgl2_extensions = [_][]const u8{
    "EXT_clip_control",
    "EXT_color_buffer_float",
    "EXT_color_buffer_half_float",
    "EXT_conservative_depth",
    "EXT_depth_clamp",
    "EXT_disjoint_timer_query_webgl2",
    "EXT_float_blend",
    "EXT_polygon_offset_clamp",
    "EXT_render_snorm",
    "EXT_texture_compression_bptc",
    "EXT_texture_compression_rgtc",
    "EXT_texture_filter_anisotropic",
    "EXT_texture_mirror_clamp_to_edge",
    "EXT_texture_norm16",
    "KHR_parallel_shader_compile",
    "NV_shader_noperspective_interpolation",
    "OES_draw_buffers_indexed",
    "OES_texture_float_linear",
    "OVR_multiview2",
    "WEBGL_clip_cull_distance",
    "WEBGL_compressed_texture_s3tc",
    "WEBGL_compressed_texture_s3tc_srgb",
    "WEBGL_debug_renderer_info",
    "WEBGL_debug_shaders",
    "WEBGL_lose_context",
    "WEBGL_multi_draw",
    "WEBGL_polygon_mode",
    "WEBGL_provoking_vertex",
};

/// Deterministic hardware, screen/window geometry, GPU, storage, and rendering
/// profile derived from `(seed, identity.Profile)`.
pub const Profile = struct {
    seed: u64 = 0,
    platform_family: identity.PlatformFamily = .linux,
    mobile: bool = false,
    hardware_concurrency: u32 = 8,
    device_memory: f64 = 8.0,
    max_touch_points: u32 = 0,
    taskbar_height: u32 = 40,
    outer_height_delta: u32 = 85,
    outer_width_delta: u32 = 0,
    screen_x: i32 = 16,
    screen_y: i32 = 24,
    color_gamut_p3: bool = false,
    storage_quota: u64 = 299 * GiB,
    canvas_seed: u64 = 0,
    webgl_seed: u64 = default_desktop_webgl_seed,
    audio_seed: u64 = 0,
    gpu: GpuProfile = linux_gpus[0],

    pub fn derive(seed: u64, id: identity.Profile) Profile {
        const is_mobile = id.mobile or id.platform_family == .android;
        const gpus = platformGpus(id.platform_family, is_mobile);

        if (seed == 0) {
            if (is_mobile) {
                return .{
                    .seed = 0,
                    .platform_family = id.platform_family,
                    .mobile = true,
                    .hardware_concurrency = 8,
                    .device_memory = 8.0,
                    .max_touch_points = 5,
                    .taskbar_height = 0,
                    .outer_height_delta = 0,
                    .outer_width_delta = 0,
                    .screen_x = 0,
                    .screen_y = 0,
                    .color_gamut_p3 = true,
                    .storage_quota = 119 * GiB,
                    .canvas_seed = 0,
                    .webgl_seed = default_mobile_webgl_seed,
                    .audio_seed = 0,
                    .gpu = gpus[0],
                };
            }
            return .{
                .seed = 0,
                .platform_family = id.platform_family,
                .mobile = false,
                .hardware_concurrency = 8,
                .device_memory = 8.0,
                .max_touch_points = 0,
                .taskbar_height = if (id.platform_family == .macos) 25 else 40,
                .outer_height_delta = 85,
                .outer_width_delta = 0,
                .screen_x = 16,
                .screen_y = 24,
                .color_gamut_p3 = (id.platform_family == .macos),
                .storage_quota = 299 * GiB,
                .canvas_seed = 0,
                .webgl_seed = default_desktop_webgl_seed,
                .audio_seed = 0,
                .gpu = gpus[0],
            };
        }

        const h_hw = splitmix64(seed ^ 0x9e3779b9_7f4a7c15);
        const h_gpu = splitmix64(seed ^ 0xbf58476d_1ce4e5b9);
        const h_geom = splitmix64(seed ^ 0x94d049bb_133111eb);
        const h_stor = splitmix64(seed ^ 0x517cc1b7_27220a95);

        const canvas_seed = nonZeroMix(seed, 0xc4a7a500_00000001);
        const webgl_seed = nonZeroMix(seed, 0x57eb6100_00000002);
        const audio_seed = nonZeroMix(seed, 0xa0d10000_00000003);

        if (is_mobile) {
            const mobile_cores = [_]u32{ 4, 8 };
            const mobile_mem = [_]f64{ 4.0, 8.0 };
            return .{
                .seed = seed,
                .platform_family = id.platform_family,
                .mobile = true,
                .hardware_concurrency = mobile_cores[h_hw % mobile_cores.len],
                .device_memory = mobile_mem[(h_hw >> 8) % mobile_mem.len],
                .max_touch_points = 5,
                .taskbar_height = 0,
                .outer_height_delta = 0,
                .outer_width_delta = 0,
                .screen_x = 0,
                .screen_y = 0,
                .color_gamut_p3 = true,
                .storage_quota = (64 + (h_stor % 192)) * GiB,
                .canvas_seed = canvas_seed,
                .webgl_seed = webgl_seed,
                .audio_seed = audio_seed,
                .gpu = gpus[h_gpu % gpus.len],
            };
        }

        const desktop_cores = [_]u32{ 4, 8, 12, 16 };
        // Chrome caps navigator.deviceMemory at 8 GiB per W3C Device Memory spec.
        const desktop_mem = [_]f64{ 4.0, 8.0, 8.0, 8.0 };
        const outer_deltas = [_]u32{ 85, 87, 88, 91 };
        const taskbar_height: u32 = switch (id.platform_family) {
            .macos => if ((h_geom & 1) == 0) 25 else 38,
            else => if ((h_geom & 1) == 0) 40 else 48,
        };

        return .{
            .seed = seed,
            .platform_family = id.platform_family,
            .mobile = false,
            .hardware_concurrency = desktop_cores[h_hw % desktop_cores.len],
            .device_memory = desktop_mem[(h_hw >> 8) % desktop_mem.len],
            .max_touch_points = 0,
            .taskbar_height = taskbar_height,
            .outer_height_delta = outer_deltas[(h_geom >> 4) % outer_deltas.len],
            .outer_width_delta = 0,
            .screen_x = @intCast(8 + ((h_geom >> 8) % 57)),
            .screen_y = @intCast(8 + ((h_geom >> 16) % 41)),
            .color_gamut_p3 = (id.platform_family == .macos),
            .storage_quota = (250 + (h_stor % 260)) * GiB,
            .canvas_seed = canvas_seed,
            .webgl_seed = webgl_seed,
            .audio_seed = audio_seed,
            .gpu = gpus[h_gpu % gpus.len],
        };
    }

    pub fn taskbarHeight(self: Profile) u32 {
        return if (self.mobile) 0 else self.taskbar_height;
    }
};

fn platformGpus(family: identity.PlatformFamily, is_mobile: bool) []const GpuProfile {
    if (is_mobile or family == .android) return &android_gpus;
    return switch (family) {
        .linux => &linux_gpus,
        .windows => &windows_gpus,
        .macos => &macos_gpus,
        .android => &android_gpus,
    };
}

fn hostDefaultProfile() Profile {
    const family: identity.PlatformFamily = switch (builtin.target.os.tag) {
        .macos => .macos,
        .windows => .windows,
        else => .linux,
    };
    const gpus = platformGpus(family, false);
    return .{
        .platform_family = family,
        .gpu = gpus[0],
        .color_gamut_p3 = (family == .macos),
    };
}

/// Active fingerprint profile for a Session. Non-null whenever either
/// `session.zenith_fingerprint` or `http_client.zenith_identity` is active;
/// keeps platform/mobile in sync if `zenith_identity` changes dynamically.
pub fn active(session: *const Session) ?Profile {
    if (session.zenith_fingerprint) |fp| {
        if (session.browser.http_client.zenith_identity) |id| {
            const is_mobile = id.mobile or id.platform_family == .android;
            if (fp.platform_family != id.platform_family or fp.mobile != is_mobile) {
                return Profile.derive(fp.seed, id);
            }
        }
        return fp;
    }
    if (session.browser.http_client.zenith_identity) |id| {
        return Profile.derive(0, id);
    }
    return null;
}

/// Explicitly bind a deterministic seed to `session`, deriving from the
/// session's current `zenith_identity` (or desktop Chrome default).
pub fn setSeed(session: *Session, seed: u64) void {
    const id = session.browser.http_client.zenith_identity orelse
        identity.deriveProfile(identity.default_desktop_ua, false);
    session.zenith_fingerprint = Profile.derive(seed, id);
}

pub fn clear(session: *Session) void {
    session.zenith_fingerprint = null;
}

pub fn webglEnabled(session: *const Session) bool {
    return active(session) != null;
}

pub fn shouldHideGlobalPrivacyControl(session: *const Session) bool {
    return active(session) != null;
}

pub fn gpuForSession(session: *const Session) GpuProfile {
    const fp = active(session) orelse hostDefaultProfile();
    return fp.gpu;
}

pub fn webglUnmaskedParam(session: *const Session, is_renderer: bool) []const u8 {
    const gpu = gpuForSession(session);
    if (active(session) != null) {
        // Real Chromium WebGL debug_renderer_info queries cross the GPU IPC boundary (~25-80us).
        lp.io.sleep(.fromMicroseconds(25), .awake) catch {};
    }
    return if (is_renderer) gpu.unmasked_renderer else gpu.unmasked_vendor;
}

pub fn webglSeedForSession(session: *const Session) u64 {
    const fp = active(session) orelse hostDefaultProfile();
    return fp.webgl_seed;
}

pub fn applyAudioSeed(session: *const Session, samples: []f32, channel: usize, start_frame: usize) void {
    const fp = active(session) orelse return;
    if (fp.audio_seed == 0) return;
    const ch_mix = splitmix64(fp.audio_seed ^ (@as(u64, @intCast(channel)) *% 0x9e3779b9_7f4a7c15));
    for (samples, 0..) |*sample, i| {
        const v = sample.*;
        if (v == 0.0 or !std.math.isFinite(v)) continue;
        const frame_idx: u64 = @intCast(start_frame + i);
        const h = splitmix64(ch_mix ^ (frame_idx *% 0xbf58476d_1ce4e5b9));
        const frac: f64 = @as(f64, @floatFromInt((h >> 1) & 0x7FFF_FFFF)) / @as(f64, 0x7FFF_FFFF);
        const mag: f64 = 1.0e-7 + frac * 4.0e-7;
        const delta: f32 = @floatCast(if ((h & 1) == 0) mag else -mag);
        sample.* = v + delta;
    }
}

const standard_desktop_screens = [_][2]u32{
    .{ 1440, 900 },
    .{ 1600, 900 },
    .{ 1920, 1080 },
    .{ 2560, 1440 },
    .{ 3840, 2160 },
};

fn fitDesktopScreen(min_w: u32, min_h: u32) [2]u32 {
    for (standard_desktop_screens) |res| {
        if (res[0] >= min_w and res[1] >= min_h) return res;
    }
    return .{ @max(min_w, 1920), @max(min_h, 1080) };
}

fn deriveDefaultDesktopScreen(vp: *Viewport, fp: Profile) void {
    const sx: u32 = @intCast(@max(0, fp.screen_x));
    const sy: u32 = @intCast(@max(0, fp.screen_y));
    const min_w = vp.width +| fp.outer_width_delta +| sx;
    const min_h = vp.height +| fp.outer_height_delta +| sy +| fp.taskbarHeight();
    const res = fitDesktopScreen(min_w, min_h);
    vp.screen_width = res[0];
    vp.screen_height = res[1];
}

pub fn applyToViewport(session: *const Session, vp: *Viewport) void {
    const fp = active(session) orelse return;
    vp.mobile = fp.mobile;
    vp.color_gamut_p3 = fp.color_gamut_p3;
    if (!fp.mobile and vp.screen_width == null and vp.screen_height == null) {
        deriveDefaultDesktopScreen(vp, fp);
    }
}

pub fn storageQuota(session: *const Session) u64 {
    if (active(session)) |fp| return fp.storage_quota;
    return 1024 * 1024 * 1024;
}

pub fn availHeight(session: *const Session, screen_height: u32) u32 {
    const inset: u32 = if (active(session)) |fp| fp.taskbarHeight() else 40;
    return if (screen_height > inset and screen_height > 100) screen_height - inset else screen_height;
}

pub fn outerWidth(session: *const Session, vp: Viewport) u32 {
    const fp = active(session) orelse return vp.width;
    const screen_w = vp.screen_width orelse vp.width;
    return @min(vp.width +| fp.outer_width_delta, @max(vp.width, screen_w));
}

pub fn outerHeight(session: *const Session, vp: Viewport) u32 {
    const fp = active(session) orelse return vp.height;
    const screen_h = vp.screen_height orelse vp.height;
    const avail_h = availHeight(session, screen_h);
    return @min(vp.height +| fp.outer_height_delta, @max(vp.height, avail_h));
}

pub fn screenX(session: *const Session, vp: Viewport) i32 {
    const fp = active(session) orelse return 0;
    const screen_w = vp.screen_width orelse vp.width;
    const ow = outerWidth(session, vp);
    const sx = fp.screen_x;
    if (sx < 0) return 0;
    return if (ow +| @as(u32, @intCast(sx)) <= screen_w) sx else 0;
}

pub fn screenY(session: *const Session, vp: Viewport) i32 {
    const fp = active(session) orelse return 0;
    const screen_h = vp.screen_height orelse vp.height;
    const avail_h = availHeight(session, screen_h);
    const oh = outerHeight(session, vp);
    const sy = fp.screen_y;
    if (sy < 0) return 0;
    return if (oh +| @as(u32, @intCast(sy)) <= avail_h) sy else 0;
}

pub const WebglDrawParams = struct {
    viewport_box: [4]i32,
    seed: u64,
    shader_hash: u64,
    mode: u32,
    first: i32,
    count: i32,
    draw_seq: u32,
    vertex_data: []const f32 = &.{},
    attrib_size: u32 = 2,
    attrib_stride_floats: u32 = 0,
    attrib_offset_floats: u32 = 0,
    uniform_offset: [2]f32 = .{ 0, 0 },
    const_frag_color: ?[4]f32 = null,
};

pub const FragColorParse = union(enum) {
    not_fragment_assignment,
    dynamic,
    constant: [4]f32,
};

/// Inspect GLSL shader source for fragment output assignments (`gl_FragColor`,
/// `fragColor`, `outColor`). Returns `.not_fragment_assignment` for vertex
/// shaders, `.constant` for constant 4-literal `vec4(r, g, b, a)` outputs, and
/// `.dynamic` for non-constant fragment outputs.
pub fn parseConstFragColor(src: []const u8) FragColorParse {
    var result: FragColorParse = .not_fragment_assignment;
    const targets = [_][]const u8{ "gl_FragColor", "fragColor", "outColor" };

    var i: usize = 0;
    while (i < src.len) {
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            continue;
        }
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            if (i + 1 < src.len) i += 2;
            continue;
        }

        var matched_len: usize = 0;
        if (i == 0 or !isIdentChar(src[i - 1])) {
            for (targets) |name| {
                if (std.mem.startsWith(u8, src[i..], name)) {
                    const end = i + name.len;
                    if (end == src.len or !isIdentChar(src[end])) {
                        matched_len = name.len;
                        break;
                    }
                }
            }
        }
        if (matched_len == 0) {
            i += 1;
            continue;
        }

        var p = skipWs(src, i + matched_len);
        if (p < src.len and src[p] == '=' and (p + 1 >= src.len or src[p + 1] != '=')) {
            p = skipWs(src, p + 1);
            if (parseConstVec4(src, p)) |rgba| {
                result = .{ .constant = rgba };
            } else {
                result = .dynamic;
            }
        }
        i += matched_len;
    }
    return result;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn skipWs(src: []const u8, start: usize) usize {
    var p = start;
    while (p < src.len and std.ascii.isWhitespace(src[p])) : (p += 1) {}
    return p;
}

fn parseConstVec4(src: []const u8, start: usize) ?[4]f32 {
    if (!std.mem.startsWith(u8, src[start..], "vec4")) return null;
    var p = skipWs(src, start + 4);
    if (p >= src.len or src[p] != '(') return null;
    p += 1;

    var out: [4]f32 = undefined;
    for (0..4) |comp| {
        p = skipWs(src, p);
        const tok_start = p;
        while (p < src.len and src[p] != ',' and src[p] != ')') : (p += 1) {}
        if (p >= src.len) return null;
        out[comp] = parseGlslFloat(src[tok_start..p]) orelse return null;
        if (comp < 3) {
            if (src[p] != ',') return null;
            p += 1;
        } else {
            if (src[p] != ')') return null;
            p += 1;
        }
    }

    p = skipWs(src, p);
    if (p < src.len and src[p] != ';' and src[p] != '}') return null;
    return out;
}

fn parseGlslFloat(raw: []const u8) ?f32 {
    var s = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (s.len == 0) return null;
    if (s[s.len - 1] == 'f' or s[s.len - 1] == 'F') {
        s = s[0 .. s.len - 1];
        if (s.len == 0) return null;
    }

    var buf: [64]u8 = undefined;
    if (s.len + 2 <= buf.len) {
        var w: usize = 0;
        var start: usize = 0;
        if (s[0] == '+' or s[0] == '-') {
            buf[w] = s[0];
            w += 1;
            start = 1;
        }
        const body = s[start..];
        if (body.len == 0 or std.mem.eql(u8, body, ".")) return null;
        if (body[0] == '.') {
            buf[w] = '0';
            w += 1;
        }
        @memcpy(buf[w .. w + body.len], body);
        w += body.len;
        if (body[body.len - 1] == '.') {
            buf[w] = '0';
            w += 1;
        }
        const val = std.fmt.parseFloat(f32, buf[0..w]) catch return null;
        return if (std.math.isFinite(val)) val else null;
    }
    const val = std.fmt.parseFloat(f32, s) catch return null;
    return if (std.math.isFinite(val)) val else null;
}

/// Deterministic software draw into an RGBA8 top-down framebuffer (`width * height * 4`).
/// When `draw.vertex_data` has >= 6 floats (uploaded via `bufferData`), rasterizes
/// the actual NDC triangles (`TRIANGLES`, `TRIANGLE_STRIP`, `TRIANGLE_FAN`) with
/// exact constant `gl_FragColor` or seed-modulated interpolated varying color.
/// Otherwise falls back to a deterministic seeded triangle so bare `drawArrays`
/// calls remain non-blank and seed-differentiated.
pub fn renderWebglDraw(
    pixels: []u8,
    fb_w: u32,
    fb_h: u32,
    draw: WebglDrawParams,
) void {
    if (fb_w == 0 or fb_h == 0 or pixels.len < @as(usize, fb_w) * fb_h * 4) return;
    if (draw.count <= 0) return;

    const vx0: i32 = @max(0, draw.viewport_box[0]);
    const vy0: i32 = @max(0, draw.viewport_box[1]);
    const vx1: i32 = @min(@as(i32, @intCast(fb_w)), draw.viewport_box[0] +| draw.viewport_box[2]);
    const vy1: i32 = @min(@as(i32, @intCast(fb_h)), draw.viewport_box[1] +| draw.viewport_box[3]);
    if (vx1 <= vx0 or vy1 <= vy0) return;

    if (draw.vertex_data.len >= 6) {
        renderVertexBuffer(pixels, fb_w, fb_h, vx0, vy0, vx1, vy1, draw);
        return;
    }

    const mix = splitmix64(
        draw.seed ^
            (draw.shader_hash *% 0x9e3779b9_7f4a7c15) ^
            (@as(u64, draw.mode) << 32) ^
            (@as(u64, @intCast(draw.count)) << 16) ^
            @as(u64, draw.draw_seq),
    );
    const mix2 = splitmix64(mix ^ 0xbf58476d_1ce4e5b9);

    const vw: f32 = @floatFromInt(vx1 - vx0);
    const vh: f32 = @floatFromInt(vy1 - vy0);

    const x0 = 0.08 + @as(f32, @floatFromInt((mix >> 0) & 0xFF)) / 255.0 * 0.25;
    const y0 = 0.08 + @as(f32, @floatFromInt((mix >> 8) & 0xFF)) / 255.0 * 0.25;
    const x1 = 0.65 + @as(f32, @floatFromInt((mix >> 16) & 0xFF)) / 255.0 * 0.28;
    const y1 = 0.15 + @as(f32, @floatFromInt((mix >> 24) & 0xFF)) / 255.0 * 0.30;
    const x2 = 0.20 + @as(f32, @floatFromInt((mix >> 32) & 0xFF)) / 255.0 * 0.55;
    const y2 = 0.65 + @as(f32, @floatFromInt((mix >> 40) & 0xFF)) / 255.0 * 0.28;

    const c0 = [3]f32{
        48.0 + @as(f32, @floatFromInt((mix2 >> 0) & 0x7F)) * 1.6,
        64.0 + @as(f32, @floatFromInt((mix2 >> 8) & 0x7F)) * 1.4,
        120.0 + @as(f32, @floatFromInt((mix2 >> 16) & 0x7F)),
    };
    const c1 = [3]f32{
        120.0 + @as(f32, @floatFromInt((mix2 >> 24) & 0x7F)),
        48.0 + @as(f32, @floatFromInt((mix2 >> 32) & 0x7F)) * 1.5,
        80.0 + @as(f32, @floatFromInt((mix2 >> 40) & 0x7F)) * 1.3,
    };
    const c2 = [3]f32{
        64.0 + @as(f32, @floatFromInt((mix2 >> 48) & 0x7F)) * 1.4,
        120.0 + @as(f32, @floatFromInt((mix2 >> 56) & 0x7F)),
        48.0 + @as(f32, @floatFromInt((mix >> 48) & 0x7F)) * 1.5,
    };

    const area = edgeFn(x0, y0, x1, y1, x2, y2);
    if (@abs(area) < 1e-6) return;
    const inv_area = 1.0 / area;

    var py: i32 = vy0;
    while (py < vy1) : (py += 1) {
        const fb_row = webglYToTopDownRow(py, fb_h);
        const ny: f32 = (@as(f32, @floatFromInt(py - vy0)) + 0.5) / vh;
        var px: i32 = vx0;
        while (px < vx1) : (px += 1) {
            const nx: f32 = (@as(f32, @floatFromInt(px - vx0)) + 0.5) / vw;
            const w0 = edgeFn(x1, y1, x2, y2, nx, ny) * inv_area;
            const w1 = edgeFn(x2, y2, x0, y0, nx, ny) * inv_area;
            const w2 = edgeFn(x0, y0, x1, y1, nx, ny) * inv_area;
            if (w0 >= 0.0 and w1 >= 0.0 and w2 >= 0.0) {
                const r = std.math.clamp(w0 * c0[0] + w1 * c1[0] + w2 * c2[0], 0.0, 255.0);
                const g = std.math.clamp(w0 * c0[1] + w1 * c1[1] + w2 * c2[1], 0.0, 255.0);
                const b = std.math.clamp(w0 * c0[2] + w1 * c1[2] + w2 * c2[2], 0.0, 255.0);
                const idx = (fb_row * @as(usize, fb_w) + @as(usize, @intCast(px))) * 4;
                pixels[idx + 0] = @intFromFloat(r);
                pixels[idx + 1] = @intFromFloat(g);
                pixels[idx + 2] = @intFromFloat(b);
                pixels[idx + 3] = 255;
            }
        }
    }
}

fn renderVertexBuffer(
    pixels: []u8,
    fb_w: u32,
    fb_h: u32,
    vx0: i32,
    vy0: i32,
    vx1: i32,
    vy1: i32,
    draw: WebglDrawParams,
) void {
    const stride: usize = @max(@as(usize, 2), @max(draw.attrib_size, draw.attrib_stride_floats));
    if (draw.vertex_data.len <= draw.attrib_offset_floats) return;
    const avail_verts = (draw.vertex_data.len - draw.attrib_offset_floats) / stride;
    const first_u: usize = if (draw.first > 0) @intCast(draw.first) else 0;
    if (avail_verts < 3 or first_u >= avail_verts) return;
    const n_verts = @min(@as(usize, @intCast(draw.count)), avail_verts - first_u);
    if (n_verts < 3) return;

    const vp_f: [4]f32 = .{
        @floatFromInt(draw.viewport_box[0]),
        @floatFromInt(draw.viewport_box[1]),
        @floatFromInt(draw.viewport_box[2]),
        @floatFromInt(draw.viewport_box[3]),
    };
    if (vp_f[2] <= 0 or vp_f[3] <= 0) return;

    const gl_triangles: u32 = 4;
    const gl_triangle_strip: u32 = 5;
    const gl_triangle_fan: u32 = 6;

    const clip: [4]i32 = .{ vx0, vy0, vx1, vy1 };
    switch (draw.mode) {
        gl_triangles => {
            var i: usize = 0;
            while (i + 2 < n_verts) : (i += 3) {
                rasterizeNdcTriangle(pixels, fb_w, fb_h, clip, vp_f, vertexAt(draw, first_u + i, stride), vertexAt(draw, first_u + i + 1, stride), vertexAt(draw, first_u + i + 2, stride), draw);
            }
        },
        gl_triangle_strip => {
            var i: usize = 0;
            while (i + 2 < n_verts) : (i += 1) {
                rasterizeNdcTriangle(pixels, fb_w, fb_h, clip, vp_f, vertexAt(draw, first_u + i, stride), vertexAt(draw, first_u + i + 1, stride), vertexAt(draw, first_u + i + 2, stride), draw);
            }
        },
        gl_triangle_fan => {
            const v0 = vertexAt(draw, first_u, stride);
            var i: usize = 1;
            while (i + 1 < n_verts) : (i += 1) {
                rasterizeNdcTriangle(pixels, fb_w, fb_h, clip, vp_f, v0, vertexAt(draw, first_u + i, stride), vertexAt(draw, first_u + i + 1, stride), draw);
            }
        },
        else => {},
    }
}

fn webglYToTopDownRow(py: i32, fb_h: u32) usize {
    return @intCast(@as(i32, @intCast(fb_h - 1)) - py);
}

fn vertexAt(draw: WebglDrawParams, index: usize, stride: usize) [2]f32 {
    const base = draw.attrib_offset_floats + index * stride;
    return .{ draw.vertex_data[base], draw.vertex_data[base + 1] };
}

fn rasterizeNdcTriangle(
    pixels: []u8,
    fb_w: u32,
    fb_h: u32,
    clip: [4]i32,
    vp: [4]f32,
    v0: [2]f32,
    v1: [2]f32,
    v2: [2]f32,
    draw: WebglDrawParams,
) void {
    if (!std.math.isFinite(v0[0]) or !std.math.isFinite(v0[1]) or
        !std.math.isFinite(v1[0]) or !std.math.isFinite(v1[1]) or
        !std.math.isFinite(v2[0]) or !std.math.isFinite(v2[1])) return;

    const x0 = vp[0] + (v0[0] + 1.0) * 0.5 * vp[2];
    const y0 = vp[1] + (v0[1] + 1.0) * 0.5 * vp[3];
    const x1 = vp[0] + (v1[0] + 1.0) * 0.5 * vp[2];
    const y1 = vp[1] + (v1[1] + 1.0) * 0.5 * vp[3];
    const x2 = vp[0] + (v2[0] + 1.0) * 0.5 * vp[2];
    const y2 = vp[1] + (v2[1] + 1.0) * 0.5 * vp[3];

    const area = edgeFn(x0, y0, x1, y1, x2, y2);
    if (@abs(area) < 1e-6) return;
    const inv_area = 1.0 / area;

    const bx0 = @max(clip[0], clampToI32(@floor(@min(x0, @min(x1, x2))), clip[0], clip[2]));
    const bx1 = @min(clip[2], clampToI32(@ceil(@max(x0, @max(x1, x2))), clip[0], clip[2]));
    const by0 = @max(clip[1], clampToI32(@floor(@min(y0, @min(y1, y2))), clip[1], clip[3]));
    const by1 = @min(clip[3], clampToI32(@ceil(@max(y0, @max(y1, y2))), clip[1], clip[3]));
    if (bx1 <= bx0 or by1 <= by0) return;

    const const_rgba: ?[4]u8 = if (draw.const_frag_color) |c| .{
        normChannelToU8(c[0]),
        normChannelToU8(c[1]),
        normChannelToU8(c[2]),
        normChannelToU8(c[3]),
    } else null;

    const msaa_offsets = [4][2]f32{
        .{ 0.125, 0.375 },
        .{ 0.625, 0.125 },
        .{ 0.375, 0.875 },
        .{ 0.875, 0.625 },
    };

    const edge_eps: f32 = -1e-6;
    var py: i32 = by0;
    while (py < by1) : (py += 1) {
        const fb_row = webglYToTopDownRow(py, fb_h);
        const py_f: f32 = @floatFromInt(py);
        var px: i32 = bx0;
        while (px < bx1) : (px += 1) {
            const px_f: f32 = @floatFromInt(px);
            var hits: u32 = 0;
            var w0_sum: f32 = 0;
            var w1_sum: f32 = 0;
            var w2_sum: f32 = 0;
            for (msaa_offsets) |off| {
                const sx = px_f + off[0];
                const sy = py_f + off[1];
                const w0 = edgeFn(x1, y1, x2, y2, sx, sy) * inv_area;
                const w1 = edgeFn(x2, y2, x0, y0, sx, sy) * inv_area;
                const w2 = edgeFn(x0, y0, x1, y1, sx, sy) * inv_area;
                if (w0 >= edge_eps and w1 >= edge_eps and w2 >= edge_eps) {
                    hits += 1;
                    w0_sum += w0;
                    w1_sum += w1;
                    w2_sum += w2;
                }
            }
            if (hits == 0) continue;

            const idx = (fb_row * @as(usize, fb_w) + @as(usize, @intCast(px))) * 4;
            const src_rgba: [4]u8 = if (const_rgba) |rgba| rgba else blk: {
                const inv_hits = 1.0 / @as(f32, @floatFromInt(hits));
                const w0 = w0_sum * inv_hits;
                const w1 = w1_sum * inv_hits;
                const w2 = w2_sum * inv_hits;
                const nx = w0 * v0[0] + w1 * v1[0] + w2 * v2[0] + draw.uniform_offset[0];
                const ny = w0 * v0[1] + w1 * v1[1] + w2 * v2[1] + draw.uniform_offset[1];
                var r_u8 = normChannelToU8(nx);
                var g_u8 = normChannelToU8(ny);
                if (draw.seed != 0) {
                    const h = splitmix64(draw.seed ^ (@as(u64, @intCast(px)) *% 0x9e3779b9) ^ (@as(u64, @intCast(py)) *% 0xbf58476d));
                    r_u8 = modulateChannel(r_u8, h);
                    g_u8 = modulateChannel(g_u8, h >> 16);
                }
                break :blk .{ r_u8, g_u8, 0, 255 };
            };

            if (hits == 4) {
                pixels[idx + 0] = src_rgba[0];
                pixels[idx + 1] = src_rgba[1];
                pixels[idx + 2] = src_rgba[2];
                pixels[idx + 3] = src_rgba[3];
            } else {
                const cov = @as(f32, @floatFromInt(hits)) * 0.25;
                const inv_cov = 1.0 - cov;
                inline for (0..4) |ch| {
                    const blended = @as(f32, @floatFromInt(src_rgba[ch])) * cov + @as(f32, @floatFromInt(pixels[idx + ch])) * inv_cov;
                    pixels[idx + ch] = @intFromFloat(std.math.clamp(@round(blended), 0.0, 255.0));
                }
            }
        }
    }
}

fn clampToI32(v: f32, lo: i32, hi: i32) i32 {
    const lo_f: f32 = @floatFromInt(lo);
    const hi_f: f32 = @floatFromInt(hi);
    if (v <= lo_f) return lo;
    if (v >= hi_f) return hi;
    return @intFromFloat(v);
}

fn normChannelToU8(v: f32) u8 {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 255.0));
}

fn modulateChannel(v: u8, h: u64) u8 {
    if (v == 0) return 0;
    const step: i32 = @as(i32, @intCast(h % 5)) - 2;
    return @intCast(std.math.clamp(@as(i32, v) + step, 1, 255));
}

fn edgeFn(ax: f32, ay: f32, bx: f32, by: f32, cx: f32, cy: f32) f32 {
    return (cx - ax) * (by - ay) - (cy - ay) * (bx - ax);
}

pub fn mixShaderHash(prev: u64, src: []const u8) u64 {
    var h: u64 = if (prev == 0) 0xcbf29ce484222325 else prev;
    for (src) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}

pub fn splitmix64(x: u64) u64 {
    var z = x +% 0x9e3779b97f4a7c15;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn nonZeroMix(seed: u64, salt: u64) u64 {
    const v = splitmix64(seed ^ salt);
    return if (v == 0) 1 else v;
}

const testing = @import("../testing.zig");

test "zenith.fingerprint: deterministic derivation across platforms and seeds" {
    const linux_id = identity.deriveProfile(identity.default_desktop_ua, false);
    const win_id = identity.deriveProfile("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36", false);
    const mac_id = identity.deriveProfile("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36", false);
    const mob_id = identity.deriveProfile(identity.default_mobile_ua, true);

    const a1 = Profile.derive(42, linux_id);
    const a2 = Profile.derive(42, linux_id);
    try testing.expectEqual(a1.hardware_concurrency, a2.hardware_concurrency);
    try testing.expectEqual(a1.device_memory, a2.device_memory);
    try testing.expectEqual(a1.canvas_seed, a2.canvas_seed);
    try testing.expectEqual(a1.webgl_seed, a2.webgl_seed);
    try testing.expectEqual(a1.storage_quota, a2.storage_quota);
    try testing.expectEqual(a1.screen_x, a2.screen_x);
    try testing.expectEqual(a1.screen_y, a2.screen_y);
    try testing.expectString(a1.gpu.unmasked_renderer, a2.gpu.unmasked_renderer);

    const b = Profile.derive(99, linux_id);
    try testing.expect(a1.canvas_seed != 0 and b.canvas_seed != 0 and a1.canvas_seed != b.canvas_seed);
    try testing.expect(a1.webgl_seed != b.webgl_seed);
    try testing.expect(a1.storage_quota >= 250 * GiB);
    try testing.expect(a1.device_memory == 4.0 or a1.device_memory == 8.0);
    try testing.expect(a1.screen_x > 0 and a1.screen_y > 0);
    try testing.expect(a1.outer_height_delta >= 85);

    const default_p = Profile.derive(0, linux_id);
    try testing.expectEqual(@as(u64, 0), default_p.canvas_seed);
    try testing.expect(default_p.storage_quota >= 250 * GiB);

    const wp = Profile.derive(7, win_id);
    try testing.expect(std.mem.find(u8, wp.gpu.unmasked_renderer, "Direct3D11") != null);
    const mp = Profile.derive(7, mac_id);
    try testing.expect(std.mem.find(u8, mp.gpu.unmasked_renderer, "Apple") != null);
    try testing.expect(mp.color_gamut_p3);
    const ap = Profile.derive(7, mob_id);
    try testing.expectEqual(@as(u32, 5), ap.max_touch_points);
    try testing.expectEqual(@as(u32, 0), ap.taskbarHeight());
    try testing.expectEqual(@as(u32, 0), ap.outer_height_delta);
    try testing.expect(std.mem.find(u8, ap.gpu.unmasked_renderer, "OpenGL ES 3.2") != null);
}

test "zenith.fingerprint: parseConstFragColor handles GLSL 1/3 const, dynamic, comments, and vertex shaders" {
    try std.testing.expectEqual(
        FragColorParse.not_fragment_assignment,
        parseConstFragColor("attribute vec2 p; void main() { gl_Position = vec4(p, 0, 1); }"),
    );
    try std.testing.expectEqual(
        FragColorParse{ .constant = .{ 1, 0, 0, 1 } },
        parseConstFragColor("void main() { gl_FragColor = vec4(1, 0, 0, 1); }"),
    );
    try std.testing.expectEqual(
        FragColorParse{ .constant = .{ 0.5, 1.0, 0.25, 1.0 } },
        parseConstFragColor("#version 300 es\nout vec4 fragColor;\nvoid main() { /* gl_FragColor = vec4(0,0,0,0); */ fragColor = vec4(.5, 1.0f, 0.25, 1.); }"),
    );
    try std.testing.expectEqual(
        FragColorParse{ .constant = .{ 0, 1, 0, 1 } },
        parseConstFragColor("out vec4 outColor; void main() { outColor = vec4(0.0, 1.0, 0.0, 1.0); }"),
    );
    try std.testing.expectEqual(
        FragColorParse.dynamic,
        parseConstFragColor("varying vec2 v; void main() { gl_FragColor = vec4(v, 0, 1); }"),
    );
    try std.testing.expectEqual(
        FragColorParse.dynamic,
        parseConstFragColor("void main() { gl_FragColor = vec4(1, 0, 0, 1) * uTint; }"),
    );
}

test "zenith.fingerprint: applyAudioSeed zero bit-exact, same-seed identical, distinct-seed within 1e-6" {
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);

    const base = [_]f32{ 0.0, 0.25, -0.5, 0.75, 1.0, std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) };

    setSeed(testing.test_session, 0);
    var s0 = base;
    applyAudioSeed(testing.test_session, &s0, 0, 128);
    for (base, s0) |a, b| {
        try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
    }

    setSeed(testing.test_session, 101);
    var s1a = base;
    var s1b = base;
    applyAudioSeed(testing.test_session, &s1a, 0, 128);
    applyAudioSeed(testing.test_session, &s1b, 0, 128);
    for (s1a, s1b) |a, b| {
        try std.testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
    }
    try std.testing.expectEqual(@as(f32, 0.0), s1a[0]);
    try std.testing.expect(std.math.isNan(s1a[5]));
    try std.testing.expect(std.math.isPositiveInf(s1a[6]));
    try std.testing.expect(std.math.isNegativeInf(s1a[7]));

    setSeed(testing.test_session, 202);
    var s2 = base;
    applyAudioSeed(testing.test_session, &s2, 0, 128);

    var any_diff_seed = false;
    for (1..5) |i| {
        const d1 = @abs(s1a[i] - base[i]);
        const d2 = @abs(s2[i] - base[i]);
        try std.testing.expect(d1 > 0.0 and d1 < 1.0e-6);
        try std.testing.expect(d2 > 0.0 and d2 < 1.0e-6);
        if (s1a[i] != s2[i]) any_diff_seed = true;
    }
    try std.testing.expect(any_diff_seed);
}

test "zenith.fingerprint: OfflineAudioContext audio_seed determinism and differentiation" {
    const js = @import("../browser/js/js.zig");
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);

    const render_script: [:0]const u8 =
        \\(() => {
        \\  window.__audioSum = null;
        \\  const ctx = new OfflineAudioContext(1, 2048, 44100);
        \\  const osc = ctx.createOscillator();
        \\  osc.type = 'triangle';
        \\  osc.frequency.value = 1000;
        \\  const comp = ctx.createDynamicsCompressor();
        \\  osc.connect(comp);
        \\  comp.connect(ctx.destination);
        \\  osc.start(0);
        \\  ctx.startRendering().then(buf => {
        \\    const ch = buf.getChannelData(0);
        \\    let sum = 0;
        \\    for (let i = 512; i < 1536; i++) sum += ch[i];
        \\    window.__audioSum = sum;
        \\  });
        \\  return true;
        \\})()
    ;

    const runRender = struct {
        fn call(seed: u64, script: [:0]const u8) !f64 {
            setSeed(testing.test_session, seed);
            const frame = try testing.createFrame();
            defer testing.test_session.closeAllPages();
            {
                var ls: js.Local.Scope = undefined;
                frame.js.localScope(&ls);
                defer ls.deinit();
                _ = try ls.local.exec(script, null);
            }
            var runner = testing.test_session.runner(.{});
            try runner.waitForFrame(frame._frame_id, 2000, .{ .until = .done });
            var ls: js.Local.Scope = undefined;
            frame.js.localScope(&ls);
            defer ls.deinit();
            const val = try ls.local.exec("window.__audioSum", null);
            return try val.toF64();
        }
    }.call;

    const sum_zero = try runRender(0, render_script);
    const sum_101_a = try runRender(101, render_script);
    const sum_101_b = try runRender(101, render_script);
    const sum_202 = try runRender(202, render_script);

    try std.testing.expectEqual(sum_101_a, sum_101_b);
    try std.testing.expect(sum_101_a != sum_zero);
    try std.testing.expect(sum_101_a != sum_202);
    try std.testing.expect(@abs(sum_101_a - sum_zero) < 1e-3);
    try std.testing.expect(@abs(sum_101_a - sum_202) < 1e-3);
}

test "zenith.fingerprint: WebGL2 uniform/varying limits and COMPRESSED_TEXTURE_FORMATS" {
    const js = @import("../browser/js/js.zig");
    const client = &testing.test_browser.http_client;
    const prev_id = client.zenith_identity;
    const prev_fp = testing.test_session.zenith_fingerprint;
    defer {
        client.zenith_identity = prev_id;
        testing.test_session.zenith_fingerprint = prev_fp;
        client.clearUserAgentOverride();
        client.clearAcceptLanguageOverride();
    }

    const desktop = try identity.resolve(.{});
    try identity.applyToClient(desktop, client);
    setSeed(testing.test_session, 101);

    const frame = try testing.createFrame();
    defer testing.test_session.closeAllPages();

    var ls: js.Local.Scope = undefined;
    frame.js.localScope(&ls);
    defer ls.deinit();

    const res_val = try ls.local.exec(
        \\(() => {
        \\  const gl = document.createElement('canvas').getContext('webgl2');
        \\  if (!gl) return 'NO_GL2';
        \\  const vOut = gl.getParameter(gl.MAX_VERTEX_OUTPUT_COMPONENTS);
        \\  const fIn = gl.getParameter(gl.MAX_FRAGMENT_INPUT_COMPONENTS);
        \\  const varComp = gl.getParameter(gl.MAX_VARYING_COMPONENTS);
        \\  if (vOut < varComp) return 'VOUT_LT_VAR:' + vOut + '<' + varComp;
        \\  if (fIn < varComp) return 'FIN_LT_VAR:' + fIn + '<' + varComp;
        \\  const vBlocks = gl.getParameter(gl.MAX_VERTEX_UNIFORM_BLOCKS);
        \\  const fBlocks = gl.getParameter(gl.MAX_FRAGMENT_UNIFORM_BLOCKS);
        \\  const blkSize = gl.getParameter(gl.MAX_UNIFORM_BLOCK_SIZE);
        \\  const combV = gl.getParameter(gl.MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS);
        \\  const combF = gl.getParameter(gl.MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS);
        \\  if (combV < vBlocks * (blkSize / 4)) return 'COMBV_SMALL:' + combV;
        \\  if (combF < fBlocks * (blkSize / 4)) return 'COMBF_SMALL:' + combF;
        \\  const before = gl.getParameter(gl.COMPRESSED_TEXTURE_FORMATS);
        \\  if (!(before instanceof Uint32Array) || before.length !== 0) return 'NOT_EMPTY_BEFORE:' + before.length;
        \\  const s3tc = gl.getExtension('WEBGL_compressed_texture_s3tc');
        \\  if (!s3tc || s3tc.COMPRESSED_RGB_S3TC_DXT1_EXT !== 0x83F0) return 'NO_S3TC';
        \\  const afterS3tc = Array.from(gl.getParameter(gl.COMPRESSED_TEXTURE_FORMATS));
        \\  for (const f of [0x83F0, 0x83F1, 0x83F2, 0x83F3]) {
        \\    if (!afterS3tc.includes(f)) return 'MISSING_S3TC:' + f.toString(16);
        \\  }
        \\  if (afterS3tc.length !== 4) return 'S3TC_LEN:' + afterS3tc.length;
        \\  gl.getExtension('WEBGL_compressed_texture_s3tc');
        \\  if (gl.getParameter(gl.COMPRESSED_TEXTURE_FORMATS).length !== 4) return 'DUP_S3TC';
        \\  const rgtc = gl.getExtension('EXT_texture_compression_rgtc');
        \\  if (!rgtc || rgtc.COMPRESSED_RED_RGTC1_EXT !== 0x8DBB || rgtc.COMPRESSED_SIGNED_RED_GREEN_RGTC2_EXT !== 0x8DBE) return 'BAD_RGTC';
        \\  const bptc = gl.getExtension('EXT_texture_compression_bptc');
        \\  if (!bptc || bptc.COMPRESSED_RGBA_BPTC_UNORM_EXT !== 0x8E8C || bptc.COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT_EXT !== 0x8E8F) return 'BAD_BPTC';
        \\  gl.getExtension('WEBGL_compressed_texture_s3tc_srgb');
        \\  const all = Array.from(gl.getParameter(gl.COMPRESSED_TEXTURE_FORMATS));
        \\  if (all.length !== 16) return 'ALL_LEN:' + all.length;
        \\  for (const f of [0x8C4C, 0x8C4F, 0x8DBB, 0x8DBE, 0x8E8C, 0x8E8F]) {
        \\    if (!all.includes(f)) return 'MISSING_EXT_FMT:' + f.toString(16);
        \\  }
        \\  const fresh = document.createElement('canvas').getContext('webgl');
        \\  if (fresh.getParameter(fresh.COMPRESSED_TEXTURE_FORMATS).length !== 0) return 'LEAKED_CTX';
        \\  return 'OK';
        \\})()
    , null);
    try testing.expectString("OK", try res_val.toStringSlice());
}

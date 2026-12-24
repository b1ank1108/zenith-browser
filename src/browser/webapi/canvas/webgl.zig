// Copyright (C) 2023-2026  Lightpanda (Selecy SAS)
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

//! The no-op WebGL behind `--experimental-features webgl`. Every call
//! succeeds and draws nothing: shaders compile, programs link, framebuffers
//! are complete. Renderers that have no fallback for a null context (Skia,
//! for Compose for Web) then run, and their accessibility trees carry the
//! page's content. WebGLRenderingContext.zig and WebGL2RenderingContext.zig
//! list every IDL member, with the methods that return nothing as noops; the
//! ones that return a value are here.

const std = @import("std");
const lp = @import("lightpanda");

const Canvas = @import("../element/html/Canvas.zig");
const OffscreenCanvas = @import("OffscreenCanvas.zig");

const js = lp.js;

pub const WebGLBuffer = Object("WebGLBuffer");
pub const WebGLFramebuffer = Object("WebGLFramebuffer");
pub const WebGLProgram = Object("WebGLProgram");
pub const WebGLRenderbuffer = Object("WebGLRenderbuffer");
pub const WebGLShader = Object("WebGLShader");
pub const WebGLTexture = Object("WebGLTexture");
pub const WebGLUniformLocation = Object("WebGLUniformLocation");
pub const WebGLQuery = Object("WebGLQuery");
pub const WebGLSampler = Object("WebGLSampler");
pub const WebGLSync = Object("WebGLSync");
pub const WebGLTransformFeedback = Object("WebGLTransformFeedback");
pub const WebGLVertexArrayObject = Object("WebGLVertexArrayObject");

pub const object_types = [_]type{
    WebGLBuffer,  WebGLFramebuffer, WebGLProgram,           WebGLRenderbuffer,
    WebGLShader,  WebGLTexture,     WebGLUniformLocation,   WebGLQuery,
    WebGLSampler, WebGLSync,        WebGLTransformFeedback, WebGLVertexArrayObject,
};

fn Object(comptime class_name: [:0]const u8) type {
    return struct {
        const Self = @This();

        pub const JsApi = struct {
            pub const bridge = js.Bridge(Self);

            pub const Meta = struct {
                pub const name = class_name;
                pub const lazy = true;

                pub var class_id: bridge.ClassId = undefined;
                pub const optional_identity = true;
                pub const empty_with_no_proto = true;
            };
        };
    };
}

pub const Version = enum { webgl1, webgl2 };

/// The canvas a context draws to, the `canvas` attribute
pub const Owner = union(enum) {
    canvas: *Canvas,
    offscreen: *OffscreenCanvas,

    fn width(self: Owner) u32 {
        return switch (self) {
            inline else => |c| c.getWidth(),
        };
    }

    fn height(self: Owner) u32 {
        return switch (self) {
            inline else => |c| c.getHeight(),
        };
    }
};

pub const Value = union(enum) {
    null: ?bool,
    bool: bool,
    int: i64,
    float: f64, // zenith-hook: fingerprint
    string: []const u8,
    int32: js.TypedArray(i32),
    uint32: js.TypedArray(u32),
    float32: js.TypedArray(f32),
    bools: []const bool,
};

const ContextAttributes = struct {
    alpha: bool = true,
    depth: bool = true,
    stencil: bool = false,
    antialias: bool = true,
    premultipliedAlpha: bool = true,
    preserveDrawingBuffer: bool = false,
    powerPreference: []const u8 = "default",
    failIfMajorPerformanceCaveat: bool = false,
    desynchronized: bool = false,
};

const ShaderPrecisionFormat = struct {
    rangeMin: i32 = 127,
    rangeMax: i32 = 127,
    precision: i32 = 23,
};

// What a desktop GPU reports, so renderers size their atlases as usual
fn limit(pname: u32) ?i64 {
    return switch (pname) {
        0x0D33 => 16384, // MAX_TEXTURE_SIZE
        0x84E8 => 16384, // MAX_RENDERBUFFER_SIZE
        0x851C => 16384, // MAX_CUBE_MAP_TEXTURE_SIZE
        0x8073 => 2048, // MAX_3D_TEXTURE_SIZE
        0x88FF => 2048, // MAX_ARRAY_TEXTURE_LAYERS
        0x8869 => 16, // MAX_VERTEX_ATTRIBS
        0x8872 => 16, // MAX_TEXTURE_IMAGE_UNITS
        0x8B4C => 16, // MAX_VERTEX_TEXTURE_IMAGE_UNITS
        0x8B4D => 32, // MAX_COMBINED_TEXTURE_IMAGE_UNITS
        0x8DFB => 4096, // MAX_VERTEX_UNIFORM_VECTORS
        0x8DFD => 1024, // MAX_FRAGMENT_UNIFORM_VECTORS
        0x8DFC => 30, // MAX_VARYING_VECTORS
        0x8B4A => 16384, // MAX_VERTEX_UNIFORM_COMPONENTS
        0x8B49 => 4096, // MAX_FRAGMENT_UNIFORM_COMPONENTS
        0x8B4B => 120, // MAX_VARYING_COMPONENTS
        0x9122 => 64, // MAX_VERTEX_OUTPUT_COMPONENTS
        0x9125 => 128, // MAX_FRAGMENT_INPUT_COMPONENTS
        0x8D57 => 4, // MAX_SAMPLES
        0x8824 => 8, // MAX_DRAW_BUFFERS
        0x8CDF => 8, // MAX_COLOR_ATTACHMENTS
        0x8A2B => 16, // MAX_VERTEX_UNIFORM_BLOCKS
        0x8A2D => 16, // MAX_FRAGMENT_UNIFORM_BLOCKS
        0x8A2E => 32, // MAX_COMBINED_UNIFORM_BLOCKS
        0x8A2F => 32, // MAX_UNIFORM_BUFFER_BINDINGS
        0x8A30 => 65536, // MAX_UNIFORM_BLOCK_SIZE
        0x8A31 => 65536, // MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS
        0x8A33 => 65536, // MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS
        0x8A34 => 256, // UNIFORM_BUFFER_OFFSET_ALIGNMENT
        0x8C8A => 128, // MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS
        0x8C8B => 4, // MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS
        0x8C80 => 4, // MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS
        0x8D6B => 4294967295, // MAX_ELEMENT_INDEX
        0x80E8 => 2147483647, // MAX_ELEMENTS_INDICES
        0x80E9 => 2147483647, // MAX_ELEMENTS_VERTICES
        0x84FD => 16, // MAX_TEXTURE_LOD_BIAS
        0x8904 => -8, // MIN_PROGRAM_TEXEL_OFFSET
        0x8905 => 7, // MAX_PROGRAM_TEXEL_OFFSET
        else => null,
    };
}

// A fresh context's state, as Chrome reports it. The values a page can change
// aren't tracked, except the capabilities (see Cap): they read back as set.
fn initial(pname: u32) ?Value {
    return switch (pname) {
        0x0D52, 0x0D53, 0x0D54, 0x0D55 => .{ .int = 8 }, // RED_BITS, GREEN_BITS, BLUE_BITS, ALPHA_BITS
        0x0D56 => .{ .int = 24 }, // DEPTH_BITS
        0x0D57 => .{ .int = 0 }, // STENCIL_BITS: the stencil attribute is false
        0x0D50 => .{ .int = 4 }, // SUBPIXEL_BITS
        0x80A9 => .{ .int = 4 }, // SAMPLES
        0x80A8 => .{ .int = 1 }, // SAMPLE_BUFFERS
        0x0CF5, 0x0D05 => .{ .int = 4 }, // UNPACK_ALIGNMENT, PACK_ALIGNMENT
        0x8B9A => .{ .int = 0x1401 }, // IMPLEMENTATION_COLOR_READ_TYPE: UNSIGNED_BYTE
        0x8B9B => .{ .int = 0x1908 }, // IMPLEMENTATION_COLOR_READ_FORMAT: RGBA
        0x8A34 => .{ .int = 256 }, // UNIFORM_BUFFER_OFFSET_ALIGNMENT
        0x84E0 => .{ .int = 0x84C0 }, // ACTIVE_TEXTURE: TEXTURE0
        0x8009, 0x883D => .{ .int = 0x8006 }, // BLEND_EQUATION_RGB, BLEND_EQUATION_ALPHA: FUNC_ADD
        0x80C9, 0x80CB => .{ .int = 1 }, // BLEND_SRC_RGB, BLEND_SRC_ALPHA: ONE
        0x0B45 => .{ .int = 0x0405 }, // CULL_FACE_MODE: BACK
        0x0B46 => .{ .int = 0x0901 }, // FRONT_FACE: CCW
        0x0B74 => .{ .int = 0x0201 }, // DEPTH_FUNC: LESS
        0x0B73, 0x0B21, 0x80AA => .{ .int = 1 }, // DEPTH_CLEAR_VALUE, LINE_WIDTH, SAMPLE_COVERAGE_VALUE
        0x0B72 => .{ .bool = true }, // DEPTH_WRITEMASK
        0x80AB, 0x9240, 0x9241, 0x8E24, 0x8E23 => .{ .bool = false }, // SAMPLE_COVERAGE_INVERT, UNPACK_FLIP_Y_WEBGL, UNPACK_PREMULTIPLY_ALPHA_WEBGL, TRANSFORM_FEEDBACK_ACTIVE, TRANSFORM_FEEDBACK_PAUSED
        0x8192, 0x8B8B => .{ .int = 0x1100 }, // GENERATE_MIPMAP_HINT, FRAGMENT_SHADER_DERIVATIVE_HINT: DONT_CARE
        0x0B92, 0x8800 => .{ .int = 0x0207 }, // STENCIL_FUNC, STENCIL_BACK_FUNC: ALWAYS
        0x0B94, 0x0B95, 0x0B96, 0x8801, 0x8802, 0x8803 => .{ .int = 0x1E00 }, // STENCIL_[BACK_]FAIL, _PASS_DEPTH_FAIL, _PASS_DEPTH_PASS: KEEP
        0x0B93, 0x8CA4, 0x0B98, 0x8CA5 => .{ .int = 0xFFFFFFFF }, // STENCIL_[BACK_]VALUE_MASK, STENCIL_[BACK_]WRITEMASK
        0x9243 => .{ .int = 0x9244 }, // UNPACK_COLORSPACE_CONVERSION_WEBGL: BROWSER_DEFAULT_WEBGL
        0x0C02, 0x8825...0x882C => .{ .int = 0x0405 }, // READ_BUFFER, DRAW_BUFFER0-7: BACK
        // Bindings start out empty
        0x8894, 0x8895, 0x8CA6, 0x8CA7, 0x8069, 0x8514, 0x8B8D, 0x85B5, 0x8CAA, 0x8919, 0x88ED, 0x88EF, 0x8E25, 0x8F36, 0x8F37, 0x8C8F, 0x8A28, 0x806A, 0x8C1D => .{ .null = null },
        else => null,
    };
}

/// The capabilities enable and disable switch, which isEnabled and
/// getParameter read back
pub const Cap = enum(u32) {
    blend = 0x0BE2,
    cull_face = 0x0B44,
    depth_test = 0x0B71,
    dither = 0x0BD0,
    polygon_offset_fill = 0x8037,
    rasterizer_discard = 0x8C89,
    sample_alpha_to_coverage = 0x809E,
    sample_coverage = 0x80A0,
    scissor_test = 0x0C11,
    stencil_test = 0x0B90,
};

pub const Caps = std.EnumSet(Cap);

// Only dither starts on
pub const default_caps: Caps = .initOne(.dither);

// zenith-hook: fingerprint
const GL = struct {
    const VENDOR: u32 = 0x1F00;
    const RENDERER: u32 = 0x1F01;
    const VERSION: u32 = 0x1F02;
    const SHADING_LANGUAGE_VERSION: u32 = 0x8B8C;
    const UNMASKED_VENDOR_WEBGL: u32 = 0x9245;
    const UNMASKED_RENDERER_WEBGL: u32 = 0x9246;
    const MAX_TEXTURE_SIZE: u32 = 0x0D33;
    const MAX_RENDERBUFFER_SIZE: u32 = 0x84E8;
    const MAX_CUBE_MAP_TEXTURE_SIZE: u32 = 0x851C;
    const MAX_VERTEX_UNIFORM_VECTORS: u32 = 0x8DFB;
    const MAX_FRAGMENT_UNIFORM_VECTORS: u32 = 0x8DFD;
    const MAX_VARYING_VECTORS: u32 = 0x8DFC;
    const MAX_VERTEX_UNIFORM_COMPONENTS: u32 = 0x8B4A;
    const MAX_FRAGMENT_UNIFORM_COMPONENTS: u32 = 0x8B49;
    const MAX_VARYING_COMPONENTS: u32 = 0x8B4B;
    const MAX_VERTEX_OUTPUT_COMPONENTS: u32 = 0x9122;
    const MAX_FRAGMENT_INPUT_COMPONENTS: u32 = 0x9125;
    const MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS: u32 = 0x8A31;
    const MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS: u32 = 0x8A33;
    const MAX_COMBINED_TEXTURE_IMAGE_UNITS: u32 = 0x8B4D;
    const MAX_SAMPLES: u32 = 0x8D57;
    const MAX_TEXTURE_MAX_ANISOTROPY_EXT: u32 = 0x84FF;
    const MAX_VIEWPORT_DIMS: u32 = 0x0D3A;
    const VIEWPORT: u32 = 0x0BA2;
    const SCISSOR_BOX: u32 = 0x0C10;
    const ALIASED_POINT_SIZE_RANGE: u32 = 0x846D;
    const ALIASED_LINE_WIDTH_RANGE: u32 = 0x846E;
    const DEPTH_RANGE: u32 = 0x0B70;
    const COLOR_CLEAR_VALUE: u32 = 0x0C22;
    const BLEND_COLOR: u32 = 0x8005;
    const COLOR_WRITEMASK: u32 = 0x0C23;
    const COMPRESSED_TEXTURE_FORMATS: u32 = 0x86A3;
    const ARRAY_BUFFER: u32 = 0x8892;
    const COLOR_BUFFER_BIT: u32 = 0x00004000;
    const UNSIGNED_BYTE: u32 = 0x1401;
    const RGBA: u32 = 0x1908;
    const RGB: u32 = 0x1907;
    const ALPHA: u32 = 0x1906;
    const FRAGMENT_SHADER: u32 = 0x8B30;
    const VERTEX_SHADER: u32 = 0x8B31;
    const LOW_FLOAT: u32 = 0x8DF0;
    const MEDIUM_FLOAT: u32 = 0x8DF1;
    const HIGH_FLOAT: u32 = 0x8DF2;
    const LOW_INT: u32 = 0x8DF3;
    const MEDIUM_INT: u32 = 0x8DF4;
    const HIGH_INT: u32 = 0x8DF5;
};

pub const Framebuffer = struct {
    const max_pixels: usize = 2048 * 2048;
    const max_vertex_floats: usize = 512;

    const ext_s3tc: u8 = 1 << 0;
    const ext_s3tc_srgb: u8 = 1 << 1;
    const ext_rgtc: u8 = 1 << 2;
    const ext_bptc: u8 = 1 << 3;

    pixels: ?[]u8 = null,
    width: u32 = 0,
    height: u32 = 0,
    clear_color: [4]f32 = .{ 0, 0, 0, 0 },
    viewport_box: ?[4]i32 = null,
    shader_hash: u64 = 0,
    draw_seq: u32 = 0,
    has_content: bool = false,
    compressed_exts: u8 = 0,
    vertex_data: [max_vertex_floats]f32 = @splat(0),
    vertex_len: usize = 0,
    attrib_size: u32 = 2,
    attrib_stride_floats: u32 = 0,
    attrib_offset_floats: u32 = 0,
    uniform_offset: [2]f32 = .{ 0, 0 },
    has_uniform_offset: bool = false,
    const_frag_color: ?[4]f32 = null,

    pub fn resetForResize(self: *Framebuffer) void {
        self.pixels = null;
        self.width = 0;
        self.height = 0;
        self.viewport_box = null;
        self.draw_seq = 0;
        self.has_content = false;
    }

    pub fn rgbaSlice(self: *const Framebuffer, expected_w: u32, expected_h: u32) ?[]const u8 {
        if (!self.has_content or self.width != expected_w or self.height != expected_h) return null;
        const buf = self.pixels orelse return null;
        const needed = @as(usize, expected_w) * expected_h * 4;
        if (buf.len < needed) return null;
        return buf[0..needed];
    }

    fn ensureBuffer(self: *Framebuffer, arena: std.mem.Allocator, w: u32, h: u32) !?[]u8 {
        if (w == 0 or h == 0) return null;
        const px_count: usize = @as(usize, w) * @as(usize, h);
        if (px_count > max_pixels) return null;
        const byte_len = px_count * 4;
        if (self.pixels) |buf| {
            if (self.width == w and self.height == h and buf.len >= byte_len) {
                return buf[0..byte_len];
            }
        }
        const buf = try arena.alloc(u8, byte_len);
        @memset(buf, 0);
        self.pixels = buf;
        self.width = w;
        self.height = h;
        return buf;
    }

    fn effectiveViewport(self: *const Framebuffer, w: u32, h: u32) [4]i32 {
        return self.viewport_box orelse .{ 0, 0, @intCast(w), @intCast(h) };
    }
};

fn clampChannel(v: f32) f32 {
    if (std.math.isNan(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

fn channelToU8(v: f32) u8 {
    return @intFromFloat(@round(clampChannel(v) * 255.0));
}

pub fn Methods(comptime Self: type, comptime version: Version) type {
    return struct {
        // Chrome/ANGLE masked WebGL identity strings (zenith-hook: fingerprint).
        const vendor = "WebKit";
        const renderer = "WebKit WebGL";
        const gl_version = switch (version) {
            .webgl1 => "WebGL 1.0 (OpenGL ES 2.0 Chromium)",
            .webgl2 => "WebGL 2.0 (OpenGL ES 3.0 Chromium)",
        };
        const glsl_version = switch (version) {
            .webgl1 => "WebGL GLSL ES 1.0 (OpenGL ES GLSL ES 1.0 Chromium)",
            .webgl2 => "WebGL GLSL ES 3.00 (OpenGL ES GLSL ES 3.00 Chromium)",
        };

        pub fn noop(_: *const Self) void {}

        pub fn getCanvas(self: *const Self) Owner {
            return self._canvas;
        }

        pub fn getDrawingBufferWidth(self: *const Self) u32 {
            return self._canvas.width();
        }

        pub fn getDrawingBufferHeight(self: *const Self) u32 {
            return self._canvas.height();
        }

        pub fn getDrawingBufferFormat(_: *const Self) u32 {
            return 0x8058; // RGBA8
        }

        pub fn getColorSpace(_: *const Self) []const u8 {
            return "srgb";
        }

        pub fn setColorSpace(_: *Self, _: []const u8) void {}

        pub fn getContextAttributes(_: *const Self) ContextAttributes {
            return .{};
        }

        pub fn getParameter(self: *const Self, pname: u32, exec: *const js.Execution) !Value {
            const gpu = lp.zenith.fingerprint.gpuForSession(exec.session); // zenith-hook: fingerprint
            switch (pname) {
                GL.VENDOR => return .{ .string = vendor },
                GL.RENDERER => return .{ .string = renderer },
                GL.UNMASKED_VENDOR_WEBGL => return .{ .string = lp.zenith.fingerprint.webglUnmaskedParam(exec.session, false) }, // zenith-hook: fingerprint
                GL.UNMASKED_RENDERER_WEBGL => return .{ .string = lp.zenith.fingerprint.webglUnmaskedParam(exec.session, true) }, // zenith-hook: fingerprint
                GL.VERSION => return .{ .string = gl_version },
                GL.SHADING_LANGUAGE_VERSION => return .{ .string = glsl_version },
                GL.MAX_TEXTURE_SIZE => return .{ .int = gpu.max_texture_size },
                GL.MAX_RENDERBUFFER_SIZE => return .{ .int = gpu.max_renderbuffer_size },
                GL.MAX_CUBE_MAP_TEXTURE_SIZE => return .{ .int = gpu.max_cube_map_texture_size },
                GL.MAX_VERTEX_UNIFORM_VECTORS => return .{ .int = gpu.max_vertex_uniform_vectors },
                GL.MAX_FRAGMENT_UNIFORM_VECTORS => return .{ .int = gpu.max_fragment_uniform_vectors },
                GL.MAX_VARYING_VECTORS => return .{ .int = gpu.max_varying_vectors },
                GL.MAX_VERTEX_UNIFORM_COMPONENTS => return .{ .int = gpu.max_vertex_uniform_vectors * 4 },
                GL.MAX_FRAGMENT_UNIFORM_COMPONENTS => return .{ .int = gpu.max_fragment_uniform_vectors * 4 },
                GL.MAX_VARYING_COMPONENTS => return .{ .int = gpu.max_varying_vectors * 4 },
                GL.MAX_VERTEX_OUTPUT_COMPONENTS => return .{ .int = gpu.max_varying_vectors * 4 },
                GL.MAX_FRAGMENT_INPUT_COMPONENTS => return .{ .int = @max(gpu.max_varying_vectors * 4, 128) },
                GL.MAX_COMBINED_VERTEX_UNIFORM_COMPONENTS => return .{ .int = 16 * (65536 / 4) + gpu.max_vertex_uniform_vectors * 4 },
                GL.MAX_COMBINED_FRAGMENT_UNIFORM_COMPONENTS => return .{ .int = 16 * (65536 / 4) + gpu.max_fragment_uniform_vectors * 4 },
                GL.MAX_COMBINED_TEXTURE_IMAGE_UNITS => return .{ .int = gpu.max_combined_texture_image_units },
                GL.MAX_SAMPLES => return .{ .int = gpu.max_samples },
                GL.MAX_TEXTURE_MAX_ANISOTROPY_EXT => return .{ .float = gpu.max_anisotropy },
                GL.MAX_VIEWPORT_DIMS => {
                    const dims = try exec.local_arena.dupe(i32, &.{ gpu.max_viewport_dim, gpu.max_viewport_dim });
                    return .{ .int32 = .{ .values = dims } };
                },
                GL.VIEWPORT => {
                    const vb = self._fb.effectiveViewport(self._canvas.width(), self._canvas.height());
                    const box = try exec.local_arena.dupe(i32, &vb);
                    return .{ .int32 = .{ .values = box } };
                },
                GL.SCISSOR_BOX => {
                    const box = try exec.local_arena.dupe(i32, &.{ 0, 0, @intCast(self._canvas.width()), @intCast(self._canvas.height()) });
                    return .{ .int32 = .{ .values = box } };
                },
                GL.ALIASED_POINT_SIZE_RANGE => {
                    const r = try exec.local_arena.dupe(f32, &.{ 1, gpu.aliased_point_size_max });
                    return .{ .float32 = .{ .values = r } };
                },
                GL.ALIASED_LINE_WIDTH_RANGE => return .{ .float32 = .{ .values = &.{ 1, 1 } } },
                GL.DEPTH_RANGE => return .{ .float32 = .{ .values = &.{ 0, 1 } } },
                GL.COLOR_CLEAR_VALUE => {
                    const cc = try exec.local_arena.dupe(f32, &self._fb.clear_color);
                    return .{ .float32 = .{ .values = cc } };
                },
                GL.BLEND_COLOR => return .{ .float32 = .{ .values = &.{ 0, 0, 0, 0 } } },
                GL.COLOR_WRITEMASK => return .{ .bools = &.{ true, true, true, true } },
                GL.COMPRESSED_TEXTURE_FORMATS => {
                    const exts = self._fb.compressed_exts;
                    if (exts == 0) return .{ .uint32 = .{ .values = &.{} } };
                    var tmp: [16]u32 = undefined;
                    var len: usize = 0;
                    if ((exts & Framebuffer.ext_s3tc) != 0) {
                        tmp[len..][0..4].* = .{ 0x83F0, 0x83F1, 0x83F2, 0x83F3 };
                        len += 4;
                    }
                    if ((exts & Framebuffer.ext_s3tc_srgb) != 0) {
                        tmp[len..][0..4].* = .{ 0x8C4C, 0x8C4D, 0x8C4E, 0x8C4F };
                        len += 4;
                    }
                    if ((exts & Framebuffer.ext_rgtc) != 0) {
                        tmp[len..][0..4].* = .{ 0x8DBB, 0x8DBC, 0x8DBD, 0x8DBE };
                        len += 4;
                    }
                    if ((exts & Framebuffer.ext_bptc) != 0) {
                        tmp[len..][0..4].* = .{ 0x8E8C, 0x8E8D, 0x8E8E, 0x8E8F };
                        len += 4;
                    }
                    const out = try exec.local_arena.dupe(u32, tmp[0..len]);
                    return .{ .uint32 = .{ .values = out } };
                },
                else => {},
            }
            if (std.enums.fromInt(Cap, pname)) |cap| {
                return .{ .bool = self._enabled.contains(cap) };
            }
            if (limit(pname)) |value| {
                return .{ .int = value };
            }
            return initial(pname) orelse .{ .int = 0 };
        }

        pub fn clearColor(self: *Self, r: f32, g: f32, b: f32, a: f32) void {
            self._fb.clear_color = .{ clampChannel(r), clampChannel(g), clampChannel(b), clampChannel(a) };
        }

        pub fn viewport(self: *Self, x: i32, y: i32, width: i32, height: i32) void {
            if (width < 0 or height < 0) return;
            self._fb.viewport_box = .{ x, y, width, height };
        }

        pub fn shaderSource(self: *Self, _: ?js.Value, source: ?[]const u8) void {
            if (source) |src| {
                self._fb.shader_hash = lp.zenith.fingerprint.mixShaderHash(self._fb.shader_hash, src);
                switch (lp.zenith.fingerprint.parseConstFragColor(src)) {
                    .not_fragment_assignment => {},
                    .dynamic => self._fb.const_frag_color = null,
                    .constant => |c| self._fb.const_frag_color = c,
                }
            }
        }

        pub fn bufferData(self: *Self, target: u32, data_or_size: ?js.Value, _: ?u32, src_offset: ?u32, length_opt: ?u32) void {
            if (target != GL.ARRAY_BUFFER) return;
            const val = data_or_size orelse {
                self._fb.vertex_len = 0;
                return;
            };
            if (!val.isArrayBufferView() and !val.isArrayBuffer()) {
                self._fb.vertex_len = 0;
                return;
            }
            const raw = js.Local.bufferSourceBytes(val);
            const byte_offset: usize = if (val.isFloat32Array()) @as(usize, src_offset orelse 0) * 4 else (src_offset orelse 0);
            if (byte_offset >= raw.len) {
                self._fb.vertex_len = 0;
                return;
            }
            const sliced = raw[byte_offset..];
            const avail_floats = sliced.len / 4;
            const requested_floats = if (length_opt) |l| if (l > 0) @min(@as(usize, l), avail_floats) else avail_floats else avail_floats;
            const count = @min(requested_floats, Framebuffer.max_vertex_floats);
            for (0..count) |i| {
                const bytes = sliced[i * 4 ..][0..4];
                self._fb.vertex_data[i] = @bitCast(std.mem.readInt(u32, bytes, .little));
            }
            self._fb.vertex_len = count;
        }

        pub fn vertexAttribPointer(
            self: *Self,
            _: u32,
            size: i32,
            _: u32,
            _: bool,
            stride: i32,
            offset: i64,
        ) void {
            if (size >= 1 and size <= 4) {
                self._fb.attrib_size = @intCast(size);
            }
            self._fb.attrib_stride_floats = if (stride > 0) @intCast(@divTrunc(stride, 4)) else 0;
            self._fb.attrib_offset_floats = if (offset > 0) @intCast(@divTrunc(offset, 4)) else 0;
        }

        pub fn uniform2f(self: *Self, _: ?js.Value, v0: f32, v1: f32) void {
            if (std.math.isFinite(v0) and std.math.isFinite(v1)) {
                self._fb.uniform_offset = .{ v0, v1 };
                self._fb.has_uniform_offset = true;
            }
        }

        pub fn uniform2fv(self: *Self, _: ?js.Value, data: ?[]const f32, src_offset: ?u32, _: ?u32) void {
            const vals = data orelse return;
            const off: usize = src_offset orelse 0;
            if (off + 2 > vals.len) return;
            const v0 = vals[off];
            const v1 = vals[off + 1];
            if (std.math.isFinite(v0) and std.math.isFinite(v1)) {
                self._fb.uniform_offset = .{ v0, v1 };
                self._fb.has_uniform_offset = true;
            }
        }

        pub fn clear(self: *Self, mask: u32, exec: *const js.Execution) !void {
            if ((mask & GL.COLOR_BUFFER_BIT) == 0) return;
            const w = self._canvas.width();
            const h = self._canvas.height();
            const buf = (try self._fb.ensureBuffer(exec.page_arena, w, h)) orelse return;
            const r = channelToU8(self._fb.clear_color[0]);
            const g = channelToU8(self._fb.clear_color[1]);
            const b = channelToU8(self._fb.clear_color[2]);
            const a = channelToU8(self._fb.clear_color[3]);
            var i: usize = 0;
            while (i < buf.len) : (i += 4) {
                buf[i + 0] = r;
                buf[i + 1] = g;
                buf[i + 2] = b;
                buf[i + 3] = a;
            }
            self._fb.has_content = true;
        }

        fn drawGeometry(self: *Self, mode: u32, first: i32, count: i32, exec: *const js.Execution) !void {
            if (count <= 0) return;
            const w = self._canvas.width();
            const h = self._canvas.height();
            const buf = (try self._fb.ensureBuffer(exec.page_arena, w, h)) orelse return;
            const seed = lp.zenith.fingerprint.webglSeedForSession(exec.session);
            self._fb.draw_seq +%= 1;
            lp.zenith.fingerprint.renderWebglDraw(buf, w, h, .{
                .viewport_box = self._fb.effectiveViewport(w, h),
                .seed = seed,
                .shader_hash = self._fb.shader_hash,
                .mode = mode,
                .first = first,
                .count = count,
                .draw_seq = self._fb.draw_seq,
                .vertex_data = self._fb.vertex_data[0..self._fb.vertex_len],
                .attrib_size = self._fb.attrib_size,
                .attrib_stride_floats = self._fb.attrib_stride_floats,
                .attrib_offset_floats = self._fb.attrib_offset_floats,
                .uniform_offset = if (self._fb.has_uniform_offset) self._fb.uniform_offset else .{ 0, 0 },
                .const_frag_color = self._fb.const_frag_color,
            });
            self._fb.has_content = true;
        }

        pub fn drawArrays(self: *Self, mode: u32, first: i32, count: i32, exec: *const js.Execution) !void {
            try drawGeometry(self, mode, first, count, exec);
        }

        pub fn drawElements(self: *Self, mode: u32, count: i32, _: u32, _: i64, exec: *const js.Execution) !void {
            try drawGeometry(self, mode, 0, count, exec);
        }

        pub fn drawArraysInstanced(self: *Self, mode: u32, first: i32, count: i32, instance_count: i32, exec: *const js.Execution) !void {
            if (instance_count <= 0) return;
            try drawGeometry(self, mode, first, count, exec);
        }

        pub fn drawElementsInstanced(self: *Self, mode: u32, count: i32, _: u32, _: i64, instance_count: i32, exec: *const js.Execution) !void {
            if (instance_count <= 0) return;
            try drawGeometry(self, mode, 0, count, exec);
        }

        pub fn drawRangeElements(self: *Self, mode: u32, _: u32, _: u32, count: i32, _: u32, _: i64, exec: *const js.Execution) !void {
            try drawGeometry(self, mode, 0, count, exec);
        }

        pub fn readPixels(
            self: *const Self,
            x: i32,
            y: i32,
            width: i32,
            height: i32,
            format: u32,
            pixel_type: u32,
            pixels: ?js.Value,
            dst_offset: ?u32,
        ) void {
            const dst_val = pixels orelse return;
            if (!dst_val.isArrayBufferView() and !dst_val.isArrayBuffer()) return;
            if (width <= 0 or height <= 0) return;
            if (pixel_type != GL.UNSIGNED_BYTE) return;
            const channels: usize = switch (format) {
                GL.RGBA => 4,
                GL.RGB => 3,
                GL.ALPHA => 1,
                else => return,
            };
            const all_dst = js.Local.bufferSourceBytes(dst_val);
            const off: usize = dst_offset orelse 0;
            if (off >= all_dst.len) return;
            const dst = all_dst[off..];

            const w_u: usize = @intCast(width);
            const h_u: usize = @intCast(height);
            const fb_w = self._canvas.width();
            const fb_h = self._canvas.height();
            const src_opt = self._fb.rgbaSlice(fb_w, fb_h);

            var row: usize = 0;
            while (row < h_u) : (row += 1) {
                const gl_y = y +| @as(i32, @intCast(row));
                var col: usize = 0;
                while (col < w_u) : (col += 1) {
                    const dst_idx = (row * w_u + col) * channels;
                    if (dst_idx + channels > dst.len) return;
                    const gl_x = x +| @as(i32, @intCast(col));
                    if (src_opt) |src| {
                        if (gl_x >= 0 and gl_y >= 0 and gl_x < @as(i32, @intCast(fb_w)) and gl_y < @as(i32, @intCast(fb_h))) {
                            const fb_row: usize = @intCast(@as(i32, @intCast(fb_h - 1)) - gl_y);
                            const src_idx = (fb_row * @as(usize, fb_w) + @as(usize, @intCast(gl_x))) * 4;
                            switch (channels) {
                                4 => @memcpy(dst[dst_idx .. dst_idx + 4], src[src_idx .. src_idx + 4]),
                                3 => @memcpy(dst[dst_idx .. dst_idx + 3], src[src_idx .. src_idx + 3]),
                                1 => dst[dst_idx] = src[src_idx + 3],
                                else => unreachable,
                            }
                            continue;
                        }
                    }
                    @memset(dst[dst_idx .. dst_idx + channels], 0);
                }
            }
        }

        pub fn getSupportedExtensions(_: *const Self) []const []const u8 {
            return switch (version) {
                .webgl1 => &lp.zenith.fingerprint.webgl1_extensions,
                .webgl2 => &lp.zenith.fingerprint.webgl2_extensions,
            };
        }

        pub fn getExtension(self: *Self, name: []const u8, exec: *const js.Execution) !?js.Object {
            const supported = switch (version) {
                .webgl1 => &lp.zenith.fingerprint.webgl1_extensions,
                .webgl2 => &lp.zenith.fingerprint.webgl2_extensions,
            };
            var matched: ?[]const u8 = null;
            for (supported) |ext| {
                if (std.ascii.eqlIgnoreCase(ext, name)) {
                    matched = ext;
                    break;
                }
            }
            const canonical = matched orelse return null;
            const local = exec.js.local orelse return null;
            const obj = local.newObject();

            if (std.mem.eql(u8, canonical, "WEBGL_debug_renderer_info")) {
                _ = try obj.set("UNMASKED_VENDOR_WEBGL", @as(u32, 0x9245), .{});
                _ = try obj.set("UNMASKED_RENDERER_WEBGL", @as(u32, 0x9246), .{});
            } else if (std.mem.eql(u8, canonical, "EXT_texture_filter_anisotropic")) {
                _ = try obj.set("TEXTURE_MAX_ANISOTROPY_EXT", @as(u32, 0x84FE), .{});
                _ = try obj.set("MAX_TEXTURE_MAX_ANISOTROPY_EXT", @as(u32, 0x84FF), .{});
            } else if (std.mem.eql(u8, canonical, "WEBGL_lose_context")) {
                _ = try obj.set("loseContext", extFn(local, "loseContext", extNoopCb), .{});
                _ = try obj.set("restoreContext", extFn(local, "restoreContext", extNoopCb), .{});
            } else if (std.mem.eql(u8, canonical, "WEBGL_debug_shaders")) {
                _ = try obj.set("getTranslatedShaderSource", extFn(local, "getTranslatedShaderSource", extEmptyStrCb), .{});
            } else if (std.mem.eql(u8, canonical, "ANGLE_instanced_arrays")) {
                _ = try obj.set("VERTEX_ATTRIB_ARRAY_DIVISOR_ANGLE", @as(u32, 0x88FE), .{});
                _ = try obj.set("drawArraysInstancedANGLE", extFn(local, "drawArraysInstancedANGLE", extNoopCb), .{});
                _ = try obj.set("drawElementsInstancedANGLE", extFn(local, "drawElementsInstancedANGLE", extNoopCb), .{});
                _ = try obj.set("vertexAttribDivisorANGLE", extFn(local, "vertexAttribDivisorANGLE", extNoopCb), .{});
            } else if (std.mem.eql(u8, canonical, "EXT_blend_minmax")) {
                _ = try obj.set("MIN_EXT", @as(u32, 0x8007), .{});
                _ = try obj.set("MAX_EXT", @as(u32, 0x8008), .{});
            } else if (std.mem.eql(u8, canonical, "OES_standard_derivatives")) {
                _ = try obj.set("FRAGMENT_SHADER_DERIVATIVE_HINT_OES", @as(u32, 0x8B8B), .{});
            } else if (std.mem.eql(u8, canonical, "OES_texture_half_float")) {
                _ = try obj.set("HALF_FLOAT_OES", @as(u32, 0x8D61), .{});
            } else if (std.mem.eql(u8, canonical, "OES_vertex_array_object")) {
                _ = try obj.set("VERTEX_ARRAY_BINDING_OES", @as(u32, 0x85B5), .{});
                _ = try obj.set("bindVertexArrayOES", extFn(local, "bindVertexArrayOES", extNoopCb), .{});
                _ = try obj.set("deleteVertexArrayOES", extFn(local, "deleteVertexArrayOES", extNoopCb), .{});
            } else if (std.mem.eql(u8, canonical, "WEBGL_draw_buffers")) {
                _ = try obj.set("COLOR_ATTACHMENT0_WEBGL", @as(u32, 0x8CE0), .{});
                _ = try obj.set("MAX_COLOR_ATTACHMENTS_WEBGL", @as(u32, 0x8CDF), .{});
                _ = try obj.set("MAX_DRAW_BUFFERS_WEBGL", @as(u32, 0x8824), .{});
                _ = try obj.set("drawBuffersWEBGL", extFn(local, "drawBuffersWEBGL", extNoopCb), .{});
            } else if (std.mem.eql(u8, canonical, "WEBGL_depth_texture")) {
                _ = try obj.set("UNSIGNED_INT_24_8_WEBGL", @as(u32, 0x84FA), .{});
            } else if (std.mem.eql(u8, canonical, "WEBGL_compressed_texture_s3tc")) {
                self._fb.compressed_exts |= Framebuffer.ext_s3tc;
                _ = try obj.set("COMPRESSED_RGB_S3TC_DXT1_EXT", @as(u32, 0x83F0), .{});
                _ = try obj.set("COMPRESSED_RGBA_S3TC_DXT1_EXT", @as(u32, 0x83F1), .{});
                _ = try obj.set("COMPRESSED_RGBA_S3TC_DXT3_EXT", @as(u32, 0x83F2), .{});
                _ = try obj.set("COMPRESSED_RGBA_S3TC_DXT5_EXT", @as(u32, 0x83F3), .{});
            } else if (std.mem.eql(u8, canonical, "WEBGL_compressed_texture_s3tc_srgb")) {
                self._fb.compressed_exts |= Framebuffer.ext_s3tc_srgb;
                _ = try obj.set("COMPRESSED_SRGB_S3TC_DXT1_EXT", @as(u32, 0x8C4C), .{});
                _ = try obj.set("COMPRESSED_SRGB_ALPHA_S3TC_DXT1_EXT", @as(u32, 0x8C4D), .{});
                _ = try obj.set("COMPRESSED_SRGB_ALPHA_S3TC_DXT3_EXT", @as(u32, 0x8C4E), .{});
                _ = try obj.set("COMPRESSED_SRGB_ALPHA_S3TC_DXT5_EXT", @as(u32, 0x8C4F), .{});
            } else if (std.mem.eql(u8, canonical, "EXT_texture_compression_rgtc")) {
                self._fb.compressed_exts |= Framebuffer.ext_rgtc;
                _ = try obj.set("COMPRESSED_RED_RGTC1_EXT", @as(u32, 0x8DBB), .{});
                _ = try obj.set("COMPRESSED_SIGNED_RED_RGTC1_EXT", @as(u32, 0x8DBC), .{});
                _ = try obj.set("COMPRESSED_RED_GREEN_RGTC2_EXT", @as(u32, 0x8DBD), .{});
                _ = try obj.set("COMPRESSED_SIGNED_RED_GREEN_RGTC2_EXT", @as(u32, 0x8DBE), .{});
            } else if (std.mem.eql(u8, canonical, "EXT_texture_compression_bptc")) {
                self._fb.compressed_exts |= Framebuffer.ext_bptc;
                _ = try obj.set("COMPRESSED_RGBA_BPTC_UNORM_EXT", @as(u32, 0x8E8C), .{});
                _ = try obj.set("COMPRESSED_SRGB_ALPHA_BPTC_UNORM_EXT", @as(u32, 0x8E8D), .{});
                _ = try obj.set("COMPRESSED_RGB_BPTC_SIGNED_FLOAT_EXT", @as(u32, 0x8E8E), .{});
                _ = try obj.set("COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT_EXT", @as(u32, 0x8E8F), .{});
            } else if (std.mem.eql(u8, canonical, "KHR_parallel_shader_compile")) {
                _ = try obj.set("COMPLETION_STATUS_KHR", @as(u32, 0x91B1), .{});
            }

            return obj;
        }

        fn extNoopCb(_: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {}

        fn extEmptyStrCb(info: ?*const js.v8.FunctionCallbackInfo) callconv(.c) void {
            const isolate = js.v8.v8__FunctionCallbackInfo__GetIsolate(info).?;
            const empty = js.v8.v8__String__NewFromUtf8(isolate, "".ptr, js.v8.kNormal, 0);
            var rv: js.v8.ReturnValue = undefined;
            js.v8.v8__FunctionCallbackInfo__GetReturnValue(info, &rv);
            js.v8.v8__ReturnValue__Set(rv, @ptrCast(empty));
        }

        fn extFn(
            local: *const js.Local,
            comptime fn_name: []const u8,
            comptime cb: *const fn (?*const js.v8.FunctionCallbackInfo) callconv(.c) void,
        ) js.Function {
            const handle = js.v8.v8__Function__New__DEFAULT(local.handle, cb).?;
            if (local.isolate.initStringHandle(fn_name)) |s| {
                js.v8.v8__Function__SetName(handle, s);
            } else |_| {}
            return .{ .local = local, .handle = handle };
        }

        pub fn enable(self: *Self, cap: u32) void {
            self._enabled.insert(std.enums.fromInt(Cap, cap) orelse return);
        }

        pub fn disable(self: *Self, cap: u32) void {
            self._enabled.remove(std.enums.fromInt(Cap, cap) orelse return);
        }

        pub fn isEnabled(self: *const Self, cap: u32) bool {
            return self._enabled.contains(std.enums.fromInt(Cap, cap) orelse return false);
        }

        pub fn checkFramebufferStatus(_: *const Self) u32 {
            return 0x8CD5; // FRAMEBUFFER_COMPLETE
        }

        /// isBuffer, isTexture, …: whether a `T` exists and isn't deleted. As
        /// in GL, most only exist once bound (see bind). Null is false; another
        /// type is a TypeError.
        pub fn isLive(comptime T: type) fn (*const Self, ?js.Value) anyerror!bool {
            return struct {
                fn isLive(_: *const Self, object: ?js.Value) !bool {
                    const value = try objectOf(T, object) orelse return false;
                    if (comptime existsOnceBound(T)) {
                        if (!value.hasPrivateFlag("webgl_bound")) {
                            return false;
                        }
                    }
                    return !value.hasPrivateFlag("webgl_deleted");
                }
            }.isLive;
        }

        /// bindBuffer, bindTexture, beginQuery, …: the `T` after `skip`
        /// leading arguments exists from now on. Null unbinds; another type
        /// is a TypeError.
        pub fn bind(comptime T: type, comptime skip: enum { none, one, two }) switch (skip) {
            .none => fn (*const Self, ?js.Value) anyerror!void,
            .one => fn (*const Self, u32, ?js.Value) anyerror!void,
            .two => fn (*const Self, u32, u32, ?js.Value) anyerror!void,
        } {
            const Bind = struct {
                fn mark(object: ?js.Value) !void {
                    const value = try objectOf(T, object) orelse return;
                    value.setPrivateFlag("webgl_bound");
                }
                fn none(_: *const Self, object: ?js.Value) !void {
                    return mark(object);
                }
                fn one(_: *const Self, _: u32, object: ?js.Value) !void {
                    return mark(object);
                }
                fn two(_: *const Self, _: u32, _: u32, object: ?js.Value) !void {
                    return mark(object);
                }
            };
            return @field(Bind, @tagName(skip));
        }

        fn existsOnceBound(comptime T: type) bool {
            return switch (T) {
                WebGLBuffer, WebGLFramebuffer, WebGLRenderbuffer, WebGLTexture, WebGLQuery, WebGLTransformFeedback, WebGLVertexArrayObject => true,
                else => false,
            };
        }

        /// deleteBuffer, deleteTexture, …: marks a `T` deleted. Null does
        /// nothing; another type is a TypeError.
        pub fn delete(comptime T: type) fn (*const Self, ?js.Value) anyerror!void {
            return struct {
                fn delete(_: *const Self, object: ?js.Value) !void {
                    const value = try objectOf(T, object) orelse return;
                    value.setPrivateFlag("webgl_deleted");
                }
            }.delete;
        }

        fn objectOf(comptime T: type, object: ?js.Value) !?js.Value {
            const value = object orelse return null;
            if (value.isNullOrUndefined()) {
                return null;
            }
            if (!value.instanceOf(T)) {
                return error.InvalidArgument;
            }
            return value;
        }

        pub fn zero(_: *const Self) i32 {
            return 0;
        }

        pub fn emptyString(_: *const Self) []const u8 {
            return "";
        }

        pub fn emptyList(_: *const Self) []const u32 {
            return &.{};
        }

        pub fn none(_: *const Self) ?bool {
            return null;
        }

        pub fn no(_: *const Self) bool {
            return false;
        }

        /// A deleted shader has no parameters: null
        pub fn getShaderParameter(_: *const Self, shader: js.Value, pname: u32) Value {
            if (shader.hasPrivateFlag("webgl_deleted")) {
                return .{ .null = null };
            }
            return switch (pname) {
                0x8B81 => .{ .bool = true }, // COMPILE_STATUS
                0x8B80 => .{ .bool = false }, // DELETE_STATUS
                else => .{ .int = 0 },
            };
        }

        /// A deleted program has no parameters: null
        pub fn getProgramParameter(_: *const Self, program: js.Value, pname: u32) Value {
            if (program.hasPrivateFlag("webgl_deleted")) {
                return .{ .null = null };
            }
            return switch (pname) {
                0x8B82, 0x8B83 => .{ .bool = true }, // LINK_STATUS, VALIDATE_STATUS
                0x8B80 => .{ .bool = false }, // DELETE_STATUS
                else => .{ .int = 0 },
            };
        }

        pub fn getShaderPrecisionFormat(_: *const Self, shader_type: u32, precision_type: u32) ?ShaderPrecisionFormat { // zenith-hook: fingerprint
            if (shader_type != GL.FRAGMENT_SHADER and shader_type != GL.VERTEX_SHADER) return null;
            return switch (precision_type) {
                GL.LOW_FLOAT, GL.MEDIUM_FLOAT, GL.HIGH_FLOAT => .{ .rangeMin = 127, .rangeMax = 127, .precision = 23 },
                GL.LOW_INT, GL.MEDIUM_INT, GL.HIGH_INT => .{ .rangeMin = 31, .rangeMax = 30, .precision = 0 },
                else => null,
            };
        }

        pub fn getVertexAttrib(_: *const Self, _: u32, pname: u32) Value {
            return switch (pname) {
                0x8626 => .{ .float32 = .{ .values = &.{ 0, 0, 0, 1 } } }, // CURRENT_VERTEX_ATTRIB
                else => .{ .int = 0 },
            };
        }

        pub fn getInternalformatParameter(_: *const Self, _: u32, _: u32, pname: u32) Value {
            return switch (pname) {
                0x80A9 => .{ .int32 = .{ .values = &.{4} } }, // SAMPLES
                else => .{ .null = null },
            };
        }

        pub fn getQueryParameter(_: *const Self, _: js.Value, pname: u32) Value {
            return switch (pname) {
                0x8867 => .{ .bool = true }, // QUERY_RESULT_AVAILABLE
                else => .{ .int = 0 },
            };
        }

        pub fn getSyncParameter(_: *const Self, _: js.Value, pname: u32) Value {
            return switch (pname) {
                0x9114 => .{ .int = 0x9119 }, // SYNC_STATUS: SIGNALED
                0x9112 => .{ .int = 0x9116 }, // OBJECT_TYPE: SYNC_FENCE
                0x9113 => .{ .int = 0x9117 }, // SYNC_CONDITION: SYNC_GPU_COMMANDS_COMPLETE
                else => .{ .int = 0 },
            };
        }

        pub fn clientWaitSync(_: *const Self) u32 {
            return 0x911A; // ALREADY_SIGNALED
        }

        pub fn create(comptime T: type) fn (*const Self) js.NoIdentity(T) {
            return struct {
                fn create(_: *const Self) js.NoIdentity(T) {
                    return .fresh;
                }
            }.create;
        }
    };
}

const testing = @import("../../../testing.zig");
test "WebApi: WebGL" {
    try testing.htmlRunner("canvas/webgl.html", .{ .experimental_features = .{ .webgl = true } });
}

test "WebApi: WebGL disabled" {
    try testing.htmlRunner("canvas/webgl_disabled.html", .{});
}

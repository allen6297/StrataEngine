//! The engine's own SDL_GPU pass: turns a `DrawList` into pixels.
//!
//! This is the second consumer of the draw list, and the reason the draw list
//! exists. The editor viewport submits the same list through dvui so it
//! composites with the UI; `strata_runtime` submits it here, with no dvui
//! anywhere in the binary.
//!
//! Shaders are committed as bytecode rather than compiled at build time.
//! SDL_GPU takes SPIR-V, MSL or DXIL depending on the backend, so a `.glsl` in
//! the repo is not enough, and a cross-compiler in the build would be a C
//! dependency paid by everyone on every clean build. `shaders/compile.sh`
//! regenerates them; see the note there.

const std = @import("std");
const Allocator = std.mem.Allocator;

const assets = @import("../assets.zig");
const math = @import("../math.zig");
const platform = @import("../platform.zig");
const render = @import("../render.zig");

const AssetId = assets.AssetId;

const c = platform.c;

const spv = struct {
    const vertex align(8) = @embedFile("shaders/compiled/quad.vert.spv").*;
    const fragment align(8) = @embedFile("shaders/compiled/quad.frag.spv").*;
};
const msl = struct {
    const vertex align(8) = @embedFile("shaders/compiled/quad.vert.msl").*;
    const fragment align(8) = @embedFile("shaders/compiled/quad.frag.msl").*;
};
const dxil = struct {
    const vertex align(8) = @embedFile("shaders/compiled/quad.vert.dxil").*;
    const fragment align(8) = @embedFile("shaders/compiled/quad.frag.dxil").*;
};

pub const Error = error{
    DeviceCreationFailed,
    /// The device reported a shader format none of the committed blobs cover.
    UnsupportedShaderFormat,
    ShaderCreationFailed,
    PipelineCreationFailed,
    BufferCreationFailed,
    SwapchainUnavailable,
};

/// Position is already in normalised device coordinates. The draw list is built
/// in screen space on the CPU, so converting here rather than in a shader keeps
/// the pass free of uniform buffers.
const Vertex = extern struct {
    x: f32,
    y: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
    u: f32,
    v: f32,
};

/// A run of vertices sharing one texture. Quads come out of the draw list in
/// pool order, so runs form naturally where consecutive quads agree; sorting
/// to minimise them is a later optimisation, not a correctness matter.
const Batch = struct {
    texture: AssetId,
    first: u32,
    count: u32,
};

const vertices_per_quad = 6;

pub const Renderer = struct {
    gpa: Allocator,
    device: *c.SDL_GPUDevice,
    window: *c.SDL_Window,
    pipeline: *c.SDL_GPUGraphicsPipeline,

    vertex_buffer: ?*c.SDL_GPUBuffer = null,
    transfer: ?*c.SDL_GPUTransferBuffer = null,
    /// Capacity in vertices, grown when a frame needs more.
    capacity: u32 = 0,

    staging: std.ArrayList(Vertex) = .empty,
    batches: std.ArrayList(Batch) = .empty,

    /// Uploaded textures, by asset id.
    textures: std.AutoHashMapUnmanaged(AssetId, *c.SDL_GPUTexture) = .empty,
    sizes: std.AutoHashMapUnmanaged(AssetId, math.Vec2) = .empty,
    /// Ids that failed to load. Remembered so a broken texture is reported
    /// once rather than retried every frame.
    failed: std.AutoHashMapUnmanaged(AssetId, void) = .empty,

    /// A single opaque white pixel, sampled by untextured quads so one
    /// pipeline can draw everything.
    white: *c.SDL_GPUTexture,
    sampler: *c.SDL_GPUSampler,

    pub fn init(gpa: Allocator, window: *platform.Window) Error!Renderer {
        const device = c.SDL_CreateGPUDevice(
            c.SDL_GPU_SHADERFORMAT_SPIRV | c.SDL_GPU_SHADERFORMAT_MSL | c.SDL_GPU_SHADERFORMAT_DXIL,
            @import("builtin").mode == .Debug,
            null,
        ) orelse return error.DeviceCreationFailed;
        errdefer c.SDL_DestroyGPUDevice(device);

        if (!c.SDL_ClaimWindowForGPUDevice(device, window.handle)) {
            return error.DeviceCreationFailed;
        }

        const formats = c.SDL_GetGPUShaderFormats(device);
        const vertex = try createShader(device, formats, .vertex);
        defer c.SDL_ReleaseGPUShader(device, vertex);
        const fragment = try createShader(device, formats, .fragment);
        defer c.SDL_ReleaseGPUShader(device, fragment);

        const pipeline = try createPipeline(device, window.handle, vertex, fragment);
        errdefer c.SDL_ReleaseGPUGraphicsPipeline(device, pipeline);

        var sampler_info = c.SDL_GPUSamplerCreateInfo{
            // Nearest by default: pixel art is the common case for a 2D engine,
            // and smoothing it is the wrong answer more often than not.
            .min_filter = c.SDL_GPU_FILTER_NEAREST,
            .mag_filter = c.SDL_GPU_FILTER_NEAREST,
            .address_mode_u = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            .address_mode_v = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
            .address_mode_w = c.SDL_GPU_SAMPLERADDRESSMODE_CLAMP_TO_EDGE,
        };
        const sampler = c.SDL_CreateGPUSampler(device, &sampler_info) orelse
            return error.PipelineCreationFailed;
        errdefer c.SDL_ReleaseGPUSampler(device, sampler);

        var self: Renderer = .{
            .gpa = gpa,
            .device = device,
            .window = window.handle,
            .pipeline = pipeline,
            .white = undefined,
            .sampler = sampler,
        };
        self.white = try self.uploadPixels(1, 1, &.{ 0xff, 0xff, 0xff, 0xff });
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        if (self.vertex_buffer) |b| c.SDL_ReleaseGPUBuffer(self.device, b);
        if (self.transfer) |t| c.SDL_ReleaseGPUTransferBuffer(self.device, t);

        var it = self.textures.valueIterator();
        while (it.next()) |texture| c.SDL_ReleaseGPUTexture(self.device, texture.*);
        self.textures.deinit(self.gpa);
        self.sizes.deinit(self.gpa);
        self.failed.deinit(self.gpa);
        self.batches.deinit(self.gpa);

        c.SDL_ReleaseGPUTexture(self.device, self.white);
        c.SDL_ReleaseGPUSampler(self.device, self.sampler);
        c.SDL_ReleaseGPUGraphicsPipeline(self.device, self.pipeline);
        c.SDL_ReleaseWindowFromGPUDevice(self.device, self.window);
        c.SDL_DestroyGPUDevice(self.device);
        self.staging.deinit(self.gpa);
        self.* = undefined;
    }

    /// Draws one frame. `viewport` is the size the draw list was built against,
    /// in the same units as its coordinates.
    ///
    /// Named `draw` rather than `render` so it does not shadow the `render`
    /// module this file imports.
    pub fn draw(
        self: *Renderer,
        list: *const render.DrawList,
        viewport: math.Vec2,
        clear: math.Color,
    ) !void {
        return self.drawCapturing(list, viewport, clear, null);
    }

    /// As `draw`, but when `capture_path` is set the frame is rendered into an
    /// offscreen target, blitted to the window, and written out as a BMP.
    ///
    /// Offscreen rather than reading the swapchain back: swapchain textures are
    /// not guaranteed to support being copied from. This is the runtime's
    /// equivalent of the editor's `--screenshot`, and the only way to check
    /// that a windowless test actually drew something.
    pub fn drawCapturing(
        self: *Renderer,
        list: *const render.DrawList,
        viewport: math.Vec2,
        clear: math.Color,
        capture_path: ?[*:0]const u8,
    ) !void {
        try self.buildVertices(list, viewport);

        const cmd = c.SDL_AcquireGPUCommandBuffer(self.device) orelse
            return error.SwapchainUnavailable;

        var swapchain: ?*c.SDL_GPUTexture = null;
        if (!c.SDL_WaitAndAcquireGPUSwapchainTexture(cmd, self.window, &swapchain, null, null)) {
            _ = c.SDL_SubmitGPUCommandBuffer(cmd);
            return error.SwapchainUnavailable;
        }
        // A minimised window yields no texture; that is normal, not a failure.
        const target = swapchain orelse {
            _ = c.SDL_SubmitGPUCommandBuffer(cmd);
            return;
        };

        if (self.staging.items.len > 0) try self.upload(cmd);

        const width: u32 = @intFromFloat(@max(viewport.x, 1));
        const height: u32 = @intFromFloat(@max(viewport.y, 1));
        const offscreen: ?*c.SDL_GPUTexture = if (capture_path != null)
            try self.createCaptureTexture(width, height)
        else
            null;
        defer if (offscreen) |tex| c.SDL_ReleaseGPUTexture(self.device, tex);

        var color_target = c.SDL_GPUColorTargetInfo{
            .texture = offscreen orelse target,
            .clear_color = .{ .r = clear.r, .g = clear.g, .b = clear.b, .a = clear.a },
            .load_op = c.SDL_GPU_LOADOP_CLEAR,
            .store_op = c.SDL_GPU_STOREOP_STORE,
        };

        const pass = c.SDL_BeginGPURenderPass(cmd, &color_target, 1, null) orelse {
            _ = c.SDL_SubmitGPUCommandBuffer(cmd);
            return error.SwapchainUnavailable;
        };

        if (self.staging.items.len > 0) {
            c.SDL_BindGPUGraphicsPipeline(pass, self.pipeline);
            var binding = c.SDL_GPUBufferBinding{ .buffer = self.vertex_buffer.?, .offset = 0 };
            c.SDL_BindGPUVertexBuffers(pass, 0, &binding, 1);

            for (self.batches.items) |batch| {
                // An untextured quad, or one whose texture failed to load,
                // samples the white pixel — so it draws as its tint rather
                // than vanishing.
                const texture = self.textures.get(batch.texture) orelse self.white;
                var sampler_binding = c.SDL_GPUTextureSamplerBinding{
                    .texture = texture,
                    .sampler = self.sampler,
                };
                c.SDL_BindGPUFragmentSamplers(pass, 0, &sampler_binding, 1);
                c.SDL_DrawGPUPrimitives(pass, batch.count, 1, batch.first, 0);
            }
        }

        c.SDL_EndGPURenderPass(pass);

        if (offscreen) |tex| {
            // The window still has to show the frame, so copy it across.
            var blit = c.SDL_GPUBlitInfo{
                .source = .{ .texture = tex, .w = width, .h = height },
                .destination = .{ .texture = target, .w = width, .h = height },
                .load_op = c.SDL_GPU_LOADOP_DONT_CARE,
                .filter = c.SDL_GPU_FILTER_NEAREST,
            };
            c.SDL_BlitGPUTexture(cmd, &blit);
            try self.capture(cmd, tex, width, height, capture_path.?);
            return;
        }

        _ = c.SDL_SubmitGPUCommandBuffer(cmd);
    }

    fn createCaptureTexture(self: *Renderer, width: u32, height: u32) !*c.SDL_GPUTexture {
        var info = c.SDL_GPUTextureCreateInfo{
            .type = c.SDL_GPU_TEXTURETYPE_2D,
            .format = c.SDL_GetGPUSwapchainTextureFormat(self.device, self.window),
            .usage = c.SDL_GPU_TEXTUREUSAGE_COLOR_TARGET | c.SDL_GPU_TEXTUREUSAGE_SAMPLER,
            .width = width,
            .height = height,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = c.SDL_GPU_SAMPLECOUNT_1,
        };
        return c.SDL_CreateGPUTexture(self.device, &info) orelse error.BufferCreationFailed;
    }

    /// Downloads the offscreen target and writes it as a BMP.
    ///
    /// The download has to complete before the pixels can be read, so this
    /// submits with a fence and waits — fine for a debug capture, not something
    /// to do on a normal frame.
    fn capture(
        self: *Renderer,
        cmd: *c.SDL_GPUCommandBuffer,
        texture: *c.SDL_GPUTexture,
        width: u32,
        height: u32,
        path: [*:0]const u8,
    ) !void {
        const bytes = width * height * 4;
        var transfer_info = c.SDL_GPUTransferBufferCreateInfo{
            .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_DOWNLOAD,
            .size = bytes,
        };
        const download = c.SDL_CreateGPUTransferBuffer(self.device, &transfer_info) orelse
            return error.BufferCreationFailed;
        defer c.SDL_ReleaseGPUTransferBuffer(self.device, download);

        const copy = c.SDL_BeginGPUCopyPass(cmd) orelse return error.BufferCreationFailed;
        var source = c.SDL_GPUTextureRegion{
            .texture = texture,
            .w = width,
            .h = height,
            .d = 1,
        };
        var destination = c.SDL_GPUTextureTransferInfo{
            .transfer_buffer = download,
            .offset = 0,
            .pixels_per_row = width,
            .rows_per_layer = height,
        };
        c.SDL_DownloadFromGPUTexture(copy, &source, &destination);
        c.SDL_EndGPUCopyPass(copy);

        const fence = c.SDL_SubmitGPUCommandBufferAndAcquireFence(cmd) orelse
            return error.SwapchainUnavailable;
        defer c.SDL_ReleaseGPUFence(self.device, fence);
        var fences = [_]?*c.SDL_GPUFence{fence};
        _ = c.SDL_WaitForGPUFences(self.device, true, &fences, 1);

        const mapped = c.SDL_MapGPUTransferBuffer(self.device, download, false) orelse
            return error.BufferCreationFailed;
        defer c.SDL_UnmapGPUTransferBuffer(self.device, download);

        // The byte order has to match the swapchain, not be assumed. Getting
        // this wrong swaps red and blue in the capture while the window itself
        // looks right, which is a confusing way to lose an hour.
        const pixel_format: u32 = switch (c.SDL_GetGPUSwapchainTextureFormat(self.device, self.window)) {
            c.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM,
            c.SDL_GPU_TEXTUREFORMAT_B8G8R8A8_UNORM_SRGB,
            => c.SDL_PIXELFORMAT_ARGB8888,
            else => c.SDL_PIXELFORMAT_ABGR8888,
        };

        const surface = c.SDL_CreateSurfaceFrom(
            @intCast(width),
            @intCast(height),
            pixel_format,
            mapped,
            @intCast(width * 4),
        ) orelse return error.BufferCreationFailed;
        defer c.SDL_DestroySurface(surface);

        if (!c.SDL_SaveBMP(surface, path)) return error.BufferCreationFailed;
    }

    /// Two triangles per quad. Screen space to NDC happens here: y flips,
    /// because screen y grows downward and NDC y grows up.
    fn buildVertices(self: *Renderer, list: *const render.DrawList, viewport: math.Vec2) !void {
        self.staging.clearRetainingCapacity();
        self.batches.clearRetainingCapacity();
        if (viewport.x <= 0 or viewport.y <= 0) return;

        try self.staging.ensureTotalCapacity(self.gpa, list.quads.items.len * vertices_per_quad);

        // Corners run around the rectangle, so UVs follow the same order.
        const corner_uvs = [4]math.Vec2{
            .{ .x = 0, .y = 0 },
            .{ .x = 1, .y = 0 },
            .{ .x = 1, .y = 1 },
            .{ .x = 0, .y = 1 },
        };

        for (list.quads.items) |quad| {
            var ndc: [4]Vertex = undefined;
            for (quad.corners, 0..) |corner, i| {
                ndc[i] = .{
                    .x = (corner.x / viewport.x) * 2 - 1,
                    .y = 1 - (corner.y / viewport.y) * 2,
                    .r = quad.color.r,
                    .g = quad.color.g,
                    .b = quad.color.b,
                    .a = quad.color.a,
                    .u = corner_uvs[i].x,
                    .v = corner_uvs[i].y,
                };
            }

            const first: u32 = @intCast(self.staging.items.len);
            // Two triangles: 0-1-2 and 0-2-3.
            for ([_]usize{ 0, 1, 2, 0, 2, 3 }) |i| {
                self.staging.appendAssumeCapacity(ndc[i]);
            }

            // Extend the open batch when the texture matches, rather than
            // emitting a draw call per quad.
            if (self.batches.items.len > 0) {
                const last = &self.batches.items[self.batches.items.len - 1];
                if (last.texture == quad.texture) {
                    last.count += vertices_per_quad;
                    continue;
                }
            }
            try self.batches.append(self.gpa, .{
                .texture = quad.texture,
                .first = first,
                .count = vertices_per_quad,
            });
        }
    }

    /// Uploads RGBA pixels as a texture.
    fn uploadPixels(self: *Renderer, width: u32, height: u32, pixels: []const u8) Error!*c.SDL_GPUTexture {
        var info = c.SDL_GPUTextureCreateInfo{
            .type = c.SDL_GPU_TEXTURETYPE_2D,
            .format = c.SDL_GPU_TEXTUREFORMAT_R8G8B8A8_UNORM,
            .usage = c.SDL_GPU_TEXTUREUSAGE_SAMPLER,
            .width = width,
            .height = height,
            .layer_count_or_depth = 1,
            .num_levels = 1,
            .sample_count = c.SDL_GPU_SAMPLECOUNT_1,
        };
        const texture = c.SDL_CreateGPUTexture(self.device, &info) orelse
            return error.BufferCreationFailed;
        errdefer c.SDL_ReleaseGPUTexture(self.device, texture);

        var transfer_info = c.SDL_GPUTransferBufferCreateInfo{
            .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD,
            .size = @intCast(pixels.len),
        };
        const staging = c.SDL_CreateGPUTransferBuffer(self.device, &transfer_info) orelse
            return error.BufferCreationFailed;
        defer c.SDL_ReleaseGPUTransferBuffer(self.device, staging);

        const mapped = c.SDL_MapGPUTransferBuffer(self.device, staging, false) orelse
            return error.BufferCreationFailed;
        @memcpy(@as([*]u8, @ptrCast(mapped))[0..pixels.len], pixels);
        c.SDL_UnmapGPUTransferBuffer(self.device, staging);

        const cmd = c.SDL_AcquireGPUCommandBuffer(self.device) orelse
            return error.BufferCreationFailed;
        const copy = c.SDL_BeginGPUCopyPass(cmd) orelse return error.BufferCreationFailed;
        var source = c.SDL_GPUTextureTransferInfo{
            .transfer_buffer = staging,
            .offset = 0,
            .pixels_per_row = width,
            .rows_per_layer = height,
        };
        var destination = c.SDL_GPUTextureRegion{
            .texture = texture,
            .w = width,
            .h = height,
            .d = 1,
        };
        c.SDL_UploadToGPUTexture(copy, &source, &destination, false);
        c.SDL_EndGPUCopyPass(copy);
        _ = c.SDL_SubmitGPUCommandBuffer(cmd);

        return texture;
    }

    /// Decodes and uploads an asset's image the first time it is drawn.
    ///
    /// Loading lazily rather than up front means a scene only pays for what it
    /// actually shows, and a texture that fails is remembered so the failure is
    /// reported once instead of every frame.
    pub fn loadTexture(self: *Renderer, id: AssetId, bytes: []const u8) !void {
        if (id == .none) return;
        if (self.textures.contains(id) or self.failed.contains(id)) return;

        var decoded = assets.image.decode(bytes) catch |err| {
            try self.failed.put(self.gpa, id, {});
            return err;
        };
        defer decoded.deinit();

        const texture = self.uploadPixels(decoded.width, decoded.height, decoded.pixels) catch |err| {
            try self.failed.put(self.gpa, id, {});
            return err;
        };
        try self.textures.put(self.gpa, id, texture);
        try self.sizes.put(self.gpa, id, .{
            .x = @floatFromInt(decoded.width),
            .y = @floatFromInt(decoded.height),
        });
    }

    /// A `TextureSizes` backed by what this renderer has loaded, so sprites
    /// with no explicit size draw at their natural dimensions.
    pub fn textureSizes(self: *Renderer) render.TextureSizes {
        return .{ .ctx = self, .lookup = lookupSize };
    }

    fn lookupSize(ctx: ?*anyopaque, id: AssetId) ?math.Vec2 {
        const self: *Renderer = @ptrCast(@alignCast(ctx.?));
        return self.sizes.get(id);
    }

    fn upload(self: *Renderer, cmd: *c.SDL_GPUCommandBuffer) !void {
        const needed: u32 = @intCast(self.staging.items.len);
        if (needed > self.capacity) try self.grow(needed);

        const bytes = needed * @sizeOf(Vertex);
        const mapped = c.SDL_MapGPUTransferBuffer(self.device, self.transfer.?, false) orelse
            return error.BufferCreationFailed;
        @memcpy(
            @as([*]u8, @ptrCast(mapped))[0..bytes],
            std.mem.sliceAsBytes(self.staging.items),
        );
        c.SDL_UnmapGPUTransferBuffer(self.device, self.transfer.?);

        const copy = c.SDL_BeginGPUCopyPass(cmd) orelse return error.BufferCreationFailed;
        var source = c.SDL_GPUTransferBufferLocation{ .transfer_buffer = self.transfer.?, .offset = 0 };
        var destination = c.SDL_GPUBufferRegion{
            .buffer = self.vertex_buffer.?,
            .offset = 0,
            .size = bytes,
        };
        c.SDL_UploadToGPUBuffer(copy, &source, &destination, false);
        c.SDL_EndGPUCopyPass(copy);
    }

    /// Grows geometrically, so a scene that gains quads steadily does not
    /// reallocate GPU buffers every frame.
    fn grow(self: *Renderer, needed: u32) !void {
        var capacity: u32 = @max(self.capacity, 1024);
        while (capacity < needed) capacity *= 2;

        if (self.vertex_buffer) |b| c.SDL_ReleaseGPUBuffer(self.device, b);
        if (self.transfer) |t| c.SDL_ReleaseGPUTransferBuffer(self.device, t);
        self.vertex_buffer = null;
        self.transfer = null;
        self.capacity = 0;

        const bytes = capacity * @sizeOf(Vertex);
        var buffer_info = c.SDL_GPUBufferCreateInfo{
            .usage = c.SDL_GPU_BUFFERUSAGE_VERTEX,
            .size = bytes,
        };
        self.vertex_buffer = c.SDL_CreateGPUBuffer(self.device, &buffer_info) orelse
            return error.BufferCreationFailed;

        var transfer_info = c.SDL_GPUTransferBufferCreateInfo{
            .usage = c.SDL_GPU_TRANSFERBUFFERUSAGE_UPLOAD,
            .size = bytes,
        };
        self.transfer = c.SDL_CreateGPUTransferBuffer(self.device, &transfer_info) orelse
            return error.BufferCreationFailed;

        self.capacity = capacity;
    }
};

const Stage = enum { vertex, fragment };

fn createShader(
    device: *c.SDL_GPUDevice,
    formats: c.SDL_GPUShaderFormat,
    stage: Stage,
) Error!*c.SDL_GPUShader {
    const picked: struct { format: c.SDL_GPUShaderFormat, code: []const u8, entry: [*:0]const u8 } =
        if (formats & c.SDL_GPU_SHADERFORMAT_SPIRV != 0)
            .{
                .format = c.SDL_GPU_SHADERFORMAT_SPIRV,
                .code = if (stage == .vertex) &spv.vertex else &spv.fragment,
                .entry = "main",
            }
        else if (formats & c.SDL_GPU_SHADERFORMAT_MSL != 0)
            .{
                .format = c.SDL_GPU_SHADERFORMAT_MSL,
                .code = if (stage == .vertex) &msl.vertex else &msl.fragment,
                // spirv-cross names the Metal entry point main0.
                .entry = "main0",
            }
        else if (formats & c.SDL_GPU_SHADERFORMAT_DXIL != 0)
            .{
                .format = c.SDL_GPU_SHADERFORMAT_DXIL,
                .code = if (stage == .vertex) &dxil.vertex else &dxil.fragment,
                .entry = "main",
            }
        else
            return error.UnsupportedShaderFormat;

    var info = c.SDL_GPUShaderCreateInfo{
        .code = picked.code.ptr,
        .code_size = picked.code.len,
        .entrypoint = picked.entry,
        .format = picked.format,
        .stage = if (stage == .vertex) c.SDL_GPU_SHADERSTAGE_VERTEX else c.SDL_GPU_SHADERSTAGE_FRAGMENT,
        // The fragment stage samples one texture; the vertex stage samples none.
        .num_samplers = if (stage == .fragment) 1 else 0,
        .num_storage_textures = 0,
        .num_storage_buffers = 0,
        .num_uniform_buffers = 0,
    };
    return c.SDL_CreateGPUShader(device, &info) orelse error.ShaderCreationFailed;
}

fn createPipeline(
    device: *c.SDL_GPUDevice,
    window: *c.SDL_Window,
    vertex: *c.SDL_GPUShader,
    fragment: *c.SDL_GPUShader,
) Error!*c.SDL_GPUGraphicsPipeline {
    var vertex_buffers = [_]c.SDL_GPUVertexBufferDescription{.{
        .slot = 0,
        .pitch = @sizeOf(Vertex),
        .input_rate = c.SDL_GPU_VERTEXINPUTRATE_VERTEX,
        .instance_step_rate = 0,
    }};
    var attributes = [_]c.SDL_GPUVertexAttribute{
        .{
            .location = 0,
            .buffer_slot = 0,
            .format = c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2,
            .offset = 0,
        },
        .{
            .location = 1,
            .buffer_slot = 0,
            .format = c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT4,
            .offset = @offsetOf(Vertex, "r"),
        },
        .{
            .location = 2,
            .buffer_slot = 0,
            .format = c.SDL_GPU_VERTEXELEMENTFORMAT_FLOAT2,
            .offset = @offsetOf(Vertex, "u"),
        },
    };

    // Straight alpha, so a translucent ColorRect composites the way the
    // inspector's alpha slider implies.
    var color_target = [_]c.SDL_GPUColorTargetDescription{.{
        .format = c.SDL_GetGPUSwapchainTextureFormat(device, window),
        .blend_state = .{
            .enable_blend = true,
            .src_color_blendfactor = c.SDL_GPU_BLENDFACTOR_SRC_ALPHA,
            .dst_color_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .color_blend_op = c.SDL_GPU_BLENDOP_ADD,
            .src_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE,
            .dst_alpha_blendfactor = c.SDL_GPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            .alpha_blend_op = c.SDL_GPU_BLENDOP_ADD,
        },
    }};

    var info = c.SDL_GPUGraphicsPipelineCreateInfo{
        .vertex_shader = vertex,
        .fragment_shader = fragment,
        .vertex_input_state = .{
            .vertex_buffer_descriptions = &vertex_buffers,
            .num_vertex_buffers = vertex_buffers.len,
            .vertex_attributes = &attributes,
            .num_vertex_attributes = attributes.len,
        },
        .primitive_type = c.SDL_GPU_PRIMITIVETYPE_TRIANGLELIST,
        .target_info = .{
            .color_target_descriptions = &color_target,
            .num_color_targets = 1,
        },
    };

    return c.SDL_CreateGPUGraphicsPipeline(device, &info) orelse error.PipelineCreationFailed;
}

test "the committed shader blobs are present and non-empty" {
    // Cheap, and it catches a regeneration that silently produced nothing.
    try std.testing.expect(spv.vertex.len > 0 and spv.fragment.len > 0);
    try std.testing.expect(msl.vertex.len > 0 and msl.fragment.len > 0);
    try std.testing.expect(dxil.vertex.len > 0 and dxil.fragment.len > 0);

    // SPIR-V magic, little endian.
    try std.testing.expectEqualSlices(u8, &.{ 0x03, 0x02, 0x23, 0x07 }, spv.vertex[0..4]);
    // DXIL containers start with DXBC, and an all-zero hash means unsigned,
    // which D3D12 refuses to load.
    try std.testing.expectEqualSlices(u8, "DXBC", dxil.vertex[0..4]);
    var signed = false;
    for (dxil.vertex[4..20]) |byte| {
        if (byte != 0) signed = true;
    }
    try std.testing.expect(signed);
}

test "a quad becomes two triangles in NDC" {
    const gpa = std.testing.allocator;

    var list: render.DrawList = .empty;
    defer list.deinit(gpa);

    // A quad covering the top-left quarter of a 100x100 viewport.
    try list.quads.append(gpa, .{
        .corners = .{
            .{ .x = 0, .y = 0 },
            .{ .x = 50, .y = 0 },
            .{ .x = 50, .y = 50 },
            .{ .x = 0, .y = 50 },
        },
        .color = .{ .r = 1, .g = 0, .b = 0, .a = 1 },
    });

    var renderer: Renderer = .{
        .gpa = gpa,
        .device = undefined,
        .window = undefined,
        .pipeline = undefined,
        .white = undefined,
        .sampler = undefined,
    };
    defer renderer.staging.deinit(gpa);
    defer renderer.batches.deinit(gpa);

    try renderer.buildVertices(&list, .{ .x = 100, .y = 100 });
    try std.testing.expectEqual(@as(usize, 6), renderer.staging.items.len);

    // Screen (0,0) is NDC (-1, 1): y flips.
    const first = renderer.staging.items[0];
    try std.testing.expectApproxEqAbs(@as(f32, -1), first.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), first.y, 1e-6);

    // Screen (50,50) is the middle of the viewport, so NDC (0, 0).
    const third = renderer.staging.items[2];
    try std.testing.expectApproxEqAbs(@as(f32, 0), third.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), third.y, 1e-6);

    // Colour rides along on every vertex.
    for (renderer.staging.items) |v| {
        try std.testing.expectEqual(@as(f32, 1), v.r);
        try std.testing.expectEqual(@as(f32, 0), v.g);
    }
}

test "an empty draw list produces no vertices" {
    const gpa = std.testing.allocator;
    var list: render.DrawList = .empty;
    defer list.deinit(gpa);

    var renderer: Renderer = .{
        .gpa = gpa,
        .device = undefined,
        .window = undefined,
        .pipeline = undefined,
        .white = undefined,
        .sampler = undefined,
    };
    defer renderer.staging.deinit(gpa);
    defer renderer.batches.deinit(gpa);

    try renderer.buildVertices(&list, .{ .x = 800, .y = 600 });
    try std.testing.expectEqual(@as(usize, 0), renderer.staging.items.len);

    // A zero-sized viewport would divide by zero rather than draw nothing.
    try list.quads.append(gpa, .{ .corners = @splat(.{}), .color = .{} });
    try renderer.buildVertices(&list, .{ .x = 0, .y = 0 });
    try std.testing.expectEqual(@as(usize, 0), renderer.staging.items.len);
}

//! Draws ground fog, by `shaders/ground_fog_draw.slang`, over the solid
//! things and sky of a scene, whose drawing it pauses to read their depth:
//! at each pixel, or at half the pixels each way and then spread over them,
//! worked out anew where surfaces meet.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const GroundFog = @import("../GroundFog.zig");
const Haze = @import("../Haze.zig");
const GroundFogQuality = @import("../GroundFogQuality.zig");
const DynamicLights = @import("../DynamicLights.zig");
const depth = @import("depth.zig");
const FrameArena = @import("FrameArena.zig");
const GroundFogSim = @import("GroundFogSim.zig");
const GroundFogTargets = @import("GroundFogTargets.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Context = @import("Context.zig");
const PassImage = @import("PassImage.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PixelRect = @import("PixelRect.zig");
const scene_constants = @import("scene_constants.zig");
const SceneRendering = @import("SceneRendering.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;
const State = Targets.State;

/// Owns its pipelines; free with `deinit` once the GPU is done with them. Main thread only.
pub const GroundFogPass = @This();

pub const Error = GroundFogTargets.Error || std.mem.Allocator.Error;

/// Must match `DrawnGroundFog` in `shaders/ground_fogs.slang`.
const GpuFog = extern struct {
    low: [3]f32,
    density: f32,
    high: [3]f32,
    padding0: f32 = 0,
    color: [3]f32,
    padding1: f32 = 0,
    corner: [2]f32,
    per_metre: [2]f32,
    cell_size: f32,
    drawn: u32,
    light: u32,
    padding2: u32 = 0,
};

/// The fogs as any shader reads them; plain data. Must match `GroundFogs` in
/// `shaders/ground_fogs.slang`.
pub const GpuFogs = extern struct {
    count: u32,
    steps: u32,
    share: f32,
    brightness: f32,
    fogs: [GroundFog.fogs_max]GpuFog,
    haze: GpuHaze = .{},
};

/// Must match `DrawnHaze` in `shaders/ground_fogs.slang`.
const GpuHaze = extern struct {
    light: [3]f32 = @splat(0),
    /// 0 without haze.
    density: f32 = 0,
    top: f32 = 0,
    bottom: f32 = 0,
    slice_height: f32 = 1,
    cell_size: f32 = 1,
    corner: [2]f32 = @splat(0),
    per_metre: [2]f32 = @splat(0),
    lower: u32 = 0,
    upper: u32 = 0,
    has_cover: u32 = 0,
    has_light: u32 = 0,
    /// 0 without.
    sky: vk.DeviceAddress = 0,
    has_sky: u32 = 0,
    padding: u32 = 0,

    fn of(haze: Haze, textures: *const Textures, sky: vk.DeviceAddress) GpuHaze {
        var gpu: GpuHaze = .{
            .light = haze.baked_light orelse @splat(0),
            .density = haze.density,
            .top = haze.top,
            .has_light = @intFromBool(haze.baked_light != null),
            .sky = sky,
            .has_sky = @intFromBool(sky != 0),
        };
        const cover = haze.cover orelse return gpu;
        gpu.lower = textures.descriptorIndex(cover.textures[0]) orelse return gpu;
        gpu.upper = textures.descriptorIndex(cover.textures[1]) orelse return gpu;
        gpu.has_cover = 1;
        gpu.bottom = cover.bottom;
        gpu.slice_height = cover.slice_height;
        gpu.cell_size = cover.cell_size;
        gpu.corner = cover.corner;
        gpu.per_metre = .{ 1 / cover.size[0], 1 / cover.size[1] };
        return gpu;
    }
};

/// Must match `GroundFogDrawConstants` in `shaders/ground_fog_draw.slang`.
const Constants = extern struct {
    corner: [3]f32,
    padding0: f32 = 0,
    right: [3]f32,
    padding1: f32 = 0,
    down: [3]f32,
    padding2: f32 = 0,
    camera: [3]f32,
    depth_scale: f32,
    fogs: vk.DeviceAddress,
    depth: u32,
    half_fog: u32 = 0,
    half_depth: u32 = 0,
    padding3: u32 = 0,
    last: [2]i32,
    half_first: [2]i32 = .{ 0, 0 },
    half_last: [2]i32 = .{ 0, 0 },
};

/// The fogs one camera sees, written for the frame.
pub const Prepared = struct {
    constants: GpuFogs,
    /// Of `constants`, on the GPU.
    fogs: vk.DeviceAddress,
    boxes: [GroundFog.fogs_max]Aabb,
    count: usize,
};

/// What the fog is drawn with and into.
pub const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    context: *const Context,
    allocator: *GpuAllocator,
    textures: *const Textures,
    /// Frames submitted.
    submitted: u64,
    /// Being drawn into; its depth must have a descriptor.
    rendering: SceneRendering,
    /// Of the scene's layer.
    viewport: vk.Viewport,
    /// Where the scene is drawn.
    scissor: vk.Rect2D,
    camera: DrawList.Camera,
    view_projection: Mat4,
    projection: DynamicLights.Projection,
};

quality: GroundFogQuality = .{},
targets: GroundFogTargets = .{},
/// Works the fog out at each pixel.
whole: PipelineVariants = .{},
/// Works it out at half the pixels, into `GroundFogTargets`.
half: PipelineVariants = .{},
/// Spreads that over all pixels.
halved: PipelineVariants = .{},
/// Whether the last scene drawn has its fog, so that what blends is not
/// alone in it while the pipelines are compiled.
draws: bool = false,

/// Frees the images and pipelines. The GPU must be done with them.
pub fn deinit(pass: *GroundFogPass, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder) void {
    pass.targets.deinit(context, allocator);
    pass.whole.free(builder);
    pass.half.free(builder);
    pass.halved.free(builder);
}

/// Writes what of the fogs of `shown`, readied for the frame, `frustum` can
/// see, and the `haze`; null when that is none. `brightness` scales their light, and `sky` is
/// a `SkyLight`, or 0.
pub fn prepare(pass: *const GroundFogPass, arena: *FrameArena, shown: ?*const GroundFogSim, haze: ?Haze, textures: *const Textures, sky: vk.DeviceAddress, frustum: Frustum, brightness: f32) FrameArena.Error!?Prepared {
    const ready = if (shown) |sim| (if (sim.prepared != null) sim else null) else null;
    var prepared: Prepared = .{
        .constants = .{ .count = 0, .steps = pass.quality.steps, .share = if (ready) |sim| sim.steps.share() else 0, .brightness = brightness, .fogs = undefined, .haze = if (haze) |air| .of(air, textures, sky) else .{} },
        .fogs = 0,
        .boxes = undefined,
        .count = 0,
    };
    if (ready) |sim| for (sim.fogs.items) |*fog| {
        const box = fog.fog.bounds();
        if (!frustum.intersects(box)) continue;
        const cells = fog.grid;
        const images = &fog.images.?;
        prepared.boxes[prepared.count] = box;
        prepared.constants.fogs[prepared.count] = .{
            .low = .{ box.min.x, box.min.y, box.min.z },
            .density = fog.fog.density,
            .high = .{ box.max.x, box.max.y, box.max.z },
            .color = fog.fog.color,
            .corner = cells.corner,
            .per_metre = .{ 1 / (cells.cell_size * @as(f32, @floatFromInt(cells.width))), 1 / (cells.cell_size * @as(f32, @floatFromInt(cells.depth))) },
            .cell_size = cells.cell_size,
            .drawn = images.descriptor(.drawn),
            .light = images.descriptor(.light),
        };
        prepared.count += 1;
    };
    if (prepared.count == 0 and prepared.constants.haze.density == 0) return null;
    prepared.constants.count = @intCast(prepared.count);
    prepared.fogs = (try arena.write(std.mem.asBytes(&prepared.constants))).address;
    return prepared;
}

/// Draws `prepared` over the scene, pausing its drawing; the pixels it may
/// have changed. None until its pipelines are compiled in the background,
/// which the first call starts.
pub fn record(pass: *GroundFogPass, builder: PipelineVariants.Builder, prepared: *const Prepared, r: Recording) Error!PixelRect {
    const area = areaOf(prepared, r);
    if (area.isEmpty()) return .empty;
    pass.draws = false;
    const pipelines = try pass.pipelinesFor(builder, r.rendering.color.format) orelse return .empty;
    const set = if (pipelines.half != null) try pass.targets.get(r.context, r.allocator, r.textures, r.rendering.extent, r.submitted) else null;
    const pipeline = if (pipelines.half != null and set == null) pass.whole.find(wholeKey(r.rendering.color.format)) orelse return .empty else pipelines.last;
    var constants = constantsFor(prepared, r);
    pass.draws = true;

    const scene = r.rendering;
    scene.pause(r.vkd, r.command_buffer);
    SceneRendering.use(r.vkd, r.command_buffer, scene.depth.image, scene.depth.state, .{ .depth = true }, State.sampled, 1);
    if (set) |images| recordHalf(pipelines.half.?, images, r, &constants, area);
    SceneRendering.use(r.vkd, r.command_buffer, scene.color.image, scene.color.state, .{ .color = true }, State.color, 1);
    SceneRendering.begin(r.vkd, r.command_buffer, area.area(), &.{SceneRendering.attachment(scene.color.view, .color_attachment_optimal)}, null);
    draw(pipeline, r, &constants, area);
    r.vkd.cmdEndRendering(r.command_buffer);
    scene.proceed(r.vkd, r.command_buffer);
    return area;
}

/// Works the fog out at half resolution into `images`, for `area` of the
/// scene, and has `constants` name them.
fn recordHalf(pipeline: Pipeline, images: *GroundFogTargets.Set, r: Recording, constants: *Constants, area: PixelRect) void {
    const half = halfArea(area, images.extent);
    constants.half_fog = Textures.groundFogHalfDescriptor(images.fog.slot);
    constants.half_depth = Textures.groundFogHalfDescriptor(images.depth.slot);
    constants.half_first = .{ half.x0, half.y0 };
    constants.half_last = .{ half.x1 - 1, half.y1 - 1 };
    const drawn = [_]*PassImage{ &images.fog, &images.depth };
    var colors: [drawn.len]vk.RenderingAttachmentInfo = undefined;
    for (drawn, &colors) |image, *color| {
        SceneRendering.use(r.vkd, r.command_buffer, image.handle, &image.state, .{ .color = true }, State.color, 1);
        color.* = SceneRendering.attachment(image.view, .color_attachment_optimal);
        color.load_op = .dont_care;
    }
    SceneRendering.begin(r.vkd, r.command_buffer, half.area(), &colors, null);
    draw(pipeline, r, constants, half);
    r.vkd.cmdEndRendering(r.command_buffer);
    for (drawn) |image| SceneRendering.use(r.vkd, r.command_buffer, image.handle, &image.state, .{ .color = true }, State.sampled, 1);
}

/// The half-size pixels that those of `area` are blended from, one more on every side.
fn halfArea(area: PixelRect, extent: vk.Extent2D) PixelRect {
    const grown: PixelRect = .{
        .x0 = @divFloor(area.x0, 2) - 1,
        .y0 = @divFloor(area.y0, 2) - 1,
        .x1 = @divFloor(area.x1 + 1, 2) + 1,
        .y1 = @divFloor(area.y1 + 1, 2) + 1,
    };
    return grown.clamped(extent);
}

/// What the fog is drawn with: `half` first, if at half resolution, then `last` over the scene.
const Pipelines = struct { half: ?Pipeline, last: Pipeline };

/// Those `quality` wants, or while they are being compiled those of the other
/// way if it was drawn before, so that a change of settings leaves no frame without fog.
fn pipelinesFor(pass: *GroundFogPass, builder: PipelineVariants.Builder, color_format: vk.Format) std.mem.Allocator.Error!?Pipelines {
    const scene_key = wholeKey(color_format);
    const half_key: PipelineVariants.Key = .{ .color_format = GroundFogTargets.fog_format };
    if (pass.quality.half_resolution) {
        const half = try pass.half.getCompiled(builder, half_key, halfDesc());
        const halved = try pass.halved.getCompiled(builder, scene_key, pipelineDesc("fragmentHalved"));
        if (half != null and halved != null) return .{ .half = half, .last = halved.? };
        return .{ .half = null, .last = pass.whole.find(scene_key) orelse return null };
    }
    if (try pass.whole.getCompiled(builder, scene_key, pipelineDesc("fragmentWhole"))) |whole| return .{ .half = null, .last = whole };
    return .{ .half = pass.half.find(half_key) orelse return null, .last = pass.halved.find(scene_key) orelse return null };
}

fn wholeKey(color_format: vk.Format) PipelineVariants.Key {
    return .{ .color_format = color_format, .blend = .premultiplied };
}

fn halfDesc() Pipeline.Desc {
    var desc = pipelineDesc("fragmentHalf");
    desc.extra_color_formats = &.{GroundFogTargets.depth_format};
    return desc;
}

/// Draws one triangle over `area` with `pipeline`.
fn draw(pipeline: Pipeline, r: Recording, constants: *const Constants, area: PixelRect) void {
    r.vkd.cmdBindPipeline(r.command_buffer, .graphics, pipeline.handle);
    r.vkd.cmdBindDescriptorSets(r.command_buffer, .graphics, pipeline.layout, 0, &.{r.textures.set}, null);
    r.vkd.cmdSetViewport(r.command_buffer, 0, &.{Pipeline.flippedViewport(area.area())});
    r.vkd.cmdSetScissor(r.command_buffer, 0, &.{area.area()});
    r.vkd.cmdPushConstants(r.command_buffer, pipeline.layout, push_constant_stages, 0, @sizeOf(Constants), constants);
    r.vkd.cmdDraw(r.command_buffer, 3, 1, 0, 0);
}

fn pipelineDesc(entry: [:0]const u8) Pipeline.Desc {
    return .{
        .spirv = &shaders.fullscreen,
        .fragment_spirv = &shaders.ground_fog_draw,
        .vertex_entry = "vertexMain",
        .fragment_entry = entry,
        .cull_mode = .{},
        .push_constant_size = @sizeOf(Constants),
        .push_constant_stages = push_constant_stages,
        .name = "ground fog",
    };
}

const push_constant_stages: vk.ShaderStageFlags = .{ .fragment = true };

/// The pixels the fogs' boxes may cover, where the scene is drawn.
fn areaOf(prepared: *const Prepared, r: Recording) PixelRect {
    const extent = r.rendering.extent;
    var area: PixelRect = if (prepared.constants.haze.density > 0) .{ .x0 = 0, .y0 = 0, .x1 = @intCast(extent.width), .y1 = @intCast(extent.height) } else .empty;
    for (prepared.boxes[0..prepared.count]) |box| area = area.merged(.of(box, .identity, r.view_projection, r.viewport, r.rendering.extent));
    const x0 = r.scissor.offset.x;
    const y0 = r.scissor.offset.y;
    return .{
        .x0 = @max(area.x0, x0),
        .y0 = @max(area.y0, y0),
        .x1 = @min(area.x1, x0 + @as(i32, @intCast(r.scissor.extent.width))),
        .y1 = @min(area.y1, y0 + @as(i32, @intCast(r.scissor.extent.height))),
    };
}

fn constantsFor(prepared: *const Prepared, r: Recording) Constants {
    const rays: Rays = .of(r.camera.view, r.projection, r.viewport);
    const camera = scene_constants.cameraPosition(r.camera.view);
    return .{
        .corner = rays.corner,
        .right = rays.right,
        .down = rays.down,
        .camera = camera[0..3].*,
        // Reverse depth: the near plane is stored as the layer's farthest end.
        .depth_scale = r.camera.near * depth.layerRange(.scene).max,
        .fogs = prepared.fogs,
        .depth = r.rendering.depth.descriptor.?,
        .last = .{ @intCast(r.rendering.extent.width - 1), @intCast(r.rendering.extent.height - 1) },
    };
}

/// World-space rays to a target's pixels, each one metre deep.
const Rays = struct {
    corner: [3]f32,
    right: [3]f32,
    down: [3]f32,

    fn of(view: Mat4, projection: DynamicLights.Projection, viewport: vk.Viewport) Rays {
        const m = view.m;
        // How far a pixel moves in view space, one metre deep.
        const across = 2 / (viewport.width * projection.scale_x);
        const along = 2 / (viewport.height * projection.scale_y);
        const left = -viewport.x * across - 1 / projection.scale_x;
        const top = -viewport.y * along - 1 / projection.scale_y;
        var rays: Rays = undefined;
        for (0..3) |axis| {
            const x = m[4 * axis];
            const y = m[4 * axis + 1];
            const z = m[4 * axis + 2];
            rays.corner[axis] = z + left * x + top * y;
            rays.right[axis] = across * x;
            rays.down[axis] = along * y;
        }
        return rays;
    }
};

comptime {
    std.debug.assert(@sizeOf(GpuFog) == 80 and @offsetOf(GpuFog, "corner") == 48 and @offsetOf(GpuFogs, "haze") == 16 + 80 * GroundFog.fogs_max);
    std.debug.assert(@sizeOf(GpuHaze) == 80 and @offsetOf(GpuHaze, "corner") == 32 and @offsetOf(GpuHaze, "sky") == 64);
    std.debug.assert(@offsetOf(Constants, "fogs") == 64 and @offsetOf(Constants, "last") == 88 and @sizeOf(Constants) == 112);
}

test "every pixel's neighbours at half resolution are drawn" {
    const area: PixelRect = .{ .x0 = 3, .y0 = 0, .x1 = 11, .y1 = 5 };
    const half = halfArea(area, .{ .width = 6, .height = 100 });
    for ([_]i32{ area.x0, area.x1 - 1 }) |x| {
        const first = @divFloor(x - 1, 2);
        try std.testing.expect(first >= half.x0 and @min(first + 1, 5) < half.x1);
    }
    // Inside the image.
    try std.testing.expectEqual(PixelRect{ .x0 = 0, .y0 = 0, .x1 = 6, .y1 = 4 }, half);
}

test "a pixel's ray leads to the points drawn there" {
    const view: Mat4 = .lookTo(.{ .x = 3, .y = 1.6, .z = -2 }, Vec3.normalized(.{ .x = 0.4, .y = -0.3, .z = 0.8 }), .{ .x = 0, .y = 1, .z = 0 });
    const projection: Mat4 = .perspective(1.2, 16.0 / 9.0, 0.1);
    // Flipped, and not the whole target.
    const viewport: vk.Viewport = .{ .x = 20, .y = 910, .width = 1600, .height = -900, .min_depth = 0, .max_depth = 0.5 };
    const rays: Rays = .of(view, .fromPerspective(projection), viewport);
    const camera = scene_constants.cameraPosition(view);
    const point: Vec3 = .{ .x = 4.5, .y = 0.7, .z = 1.5 };
    const clip = view.mul(projection).transformPoint4(point);
    const pixel = [2]f32{
        viewport.x + (clip[0] / clip[3] + 1) / 2 * viewport.width,
        viewport.y + (clip[1] / clip[3] + 1) / 2 * viewport.height,
    };
    // The depth in metres is the clip space's w.
    for ([3]f32{ point.x, point.y, point.z }, 0..) |expected, axis| {
        const ray = rays.corner[axis] + pixel[0] * rays.right[axis] + pixel[1] * rays.down[axis];
        try std.testing.expectApproxEqAbs(expected, camera[axis] + ray * clip[3], 1e-3);
    }
}

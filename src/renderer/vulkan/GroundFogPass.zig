//! Draws ground fog, by `shaders/ground_fog_draw.slang`, over the solid
//! things and sky of a scene, whose drawing it pauses to read their depth.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const GroundFog = @import("../GroundFog.zig");
const GroundFogQuality = @import("../GroundFogQuality.zig");
const DynamicLights = @import("../DynamicLights.zig");
const depth = @import("depth.zig");
const FrameArena = @import("FrameArena.zig");
const GroundFogSim = @import("GroundFogSim.zig");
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

/// Must match `GroundFogs` in `shaders/ground_fogs.slang`.
const GpuFogs = extern struct {
    count: u32,
    steps: u32,
    share: f32,
    brightness: f32,
    fogs: [GroundFog.fogs_max]GpuFog,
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
    padding3: u32 = 0,
};

/// The fogs one camera sees, written for the frame.
pub const Prepared = struct {
    /// A `GpuFogs`.
    fogs: vk.DeviceAddress,
    boxes: [GroundFog.fogs_max]Aabb,
    count: usize,
};

/// What the fog is drawn with and into.
pub const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,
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
whole: PipelineVariants = .{},

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *GroundFogPass, builder: PipelineVariants.Builder) void {
    pass.whole.free(builder);
}

/// Writes what of the fogs of `sim`, readied for the frame, `frustum` can
/// see; null when that is none. `brightness` scales their light.
pub fn prepare(pass: *const GroundFogPass, arena: *FrameArena, sim: *const GroundFogSim, frustum: Frustum, brightness: f32) FrameArena.Error!?Prepared {
    if (sim.prepared == null) return null;
    var prepared: Prepared = .{ .fogs = 0, .boxes = undefined, .count = 0 };
    var written: GpuFogs = .{ .count = 0, .steps = pass.quality.steps, .share = sim.steps.share(), .brightness = brightness, .fogs = undefined };
    for (sim.fogs.items) |*fog| {
        const box = fog.fog.bounds();
        if (!frustum.intersects(box)) continue;
        const cells = fog.grid;
        const images = &fog.images.?;
        prepared.boxes[prepared.count] = box;
        written.fogs[prepared.count] = .{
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
    }
    if (prepared.count == 0) return null;
    written.count = @intCast(prepared.count);
    prepared.fogs = (try arena.write(std.mem.asBytes(&written))).address;
    return prepared;
}

/// Draws `prepared` over the scene, pausing its drawing; the pixels it may
/// have changed. None until its pipelines are compiled in the background,
/// which the first call starts.
pub fn record(pass: *GroundFogPass, builder: PipelineVariants.Builder, prepared: *const Prepared, r: Recording) std.mem.Allocator.Error!PixelRect {
    const area = areaOf(prepared, r);
    if (area.isEmpty()) return .empty;
    const key: PipelineVariants.Key = .{ .color_format = r.rendering.color.format, .blend = .premultiplied };
    const pipeline = try pass.whole.getCompiled(builder, key, pipelineDesc("fragmentWhole")) orelse return .empty;
    const constants = constantsFor(prepared, r);

    const scene = r.rendering;
    scene.pause(r.vkd, r.command_buffer);
    SceneRendering.use(r.vkd, r.command_buffer, scene.depth.image, scene.depth.state, .{ .depth = true }, State.sampled, 1);
    SceneRendering.use(r.vkd, r.command_buffer, scene.color.image, scene.color.state, .{ .color = true }, State.color, 1);
    SceneRendering.begin(r.vkd, r.command_buffer, area.area(), &.{SceneRendering.attachment(scene.color.view, .color_attachment_optimal)}, null);
    draw(pipeline, r, &constants, area);
    r.vkd.cmdEndRendering(r.command_buffer);
    scene.proceed(r.vkd, r.command_buffer);
    return area;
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
    var area: PixelRect = .empty;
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
    std.debug.assert(@sizeOf(GpuFog) == 80 and @offsetOf(GpuFog, "corner") == 48 and @sizeOf(GpuFogs) == 16 + 80 * GroundFog.fogs_max);
    std.debug.assert(@offsetOf(Constants, "fogs") == 64 and @sizeOf(Constants) == 80);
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

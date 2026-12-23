//! Draws surfaces scattering light inside apart from a scene's other solids:
//! they are left out as these are recorded and drawn right after them, the
//! scene's drawing paused. Their back faces come first, so light from behind
//! gets through where they are thin. Then the light that entered them is
//! split off into `SubsurfaceTargets` and spread over the screen
//! (`SubsurfaceBlur`), so shadows on them soften while what they reflect
//! stays sharp, and what leaves them is added to the scene. A scene without
//! any does none of this.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const depth = @import("depth.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const MaterialSections = @import("MaterialSections.zig");
const MeshParts = @import("MeshParts.zig");
const PassImage = @import("PassImage.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PixelRect = @import("PixelRect.zig");
const SceneRendering = @import("SceneRendering.zig");
const Shaders = @import("Shaders.zig");
const SubsurfaceBlur = @import("SubsurfaceBlur.zig");
const SubsurfaceTargets = @import("SubsurfaceTargets.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const DynamicLights = @import("../DynamicLights.zig");
const Frustum = @import("../Frustum.zig");
const Material = @import("../Material.zig");
const SubsurfaceScattering = @import("../SubsurfaceScattering.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const State = Targets.State;
const use = SceneRendering.use;

/// Owns the images and pipelines; free with `deinit` once the GPU is done with them. Main thread only.
pub const SubsurfacePass = @This();

pub const Error = SubsurfaceTargets.Error || PipelineVariants.Error;

/// What a scene pass draws in one go.
pub const Piece = struct {
    pass: Shaders.ScenePass,
    /// Of the world's surfaces, or the list's mesh or skinned draws.
    index: u32,
    /// Of the draw's parts; none of a world surface.
    part: u32 = 0,
};

/// What drawing them works with, in one scene.
pub const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    context: *const Context,
    allocator: *GpuAllocator,
    textures: *const Textures,
    /// Frames submitted, for freeing images long unused.
    submitted: u64,
    rendering: SceneRendering,
    /// What spreads their light; null leaves it where it enters.
    blur: ?SubsurfaceBlur.Pipelines,
};

/// How a scene is seen.
pub const View = struct {
    projection: DynamicLights.Projection,
    viewport: vk.Viewport,
};

targets: SubsurfaceTargets,
blur: SubsurfaceBlur = .{},
/// See `Renderer.setSubsurfaceScattering`.
settings: SubsurfaceScattering = .{},
/// Left out of the solids being recorded.
pieces: std.ArrayList(Piece) = .empty,
/// How `pieces` are drawn: `.front_split` for their light to be spread, else `.front`.
side: MeshParts.Side = .front,

pub fn init(gpa: std.mem.Allocator) SubsurfacePass {
    return .{ .targets = .init(gpa) };
}

/// Frees everything. The GPU must be done with it.
pub fn deinit(pass: *SubsurfacePass, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder) void {
    pass.pieces.deinit(pass.targets.gpa);
    pass.blur.deinit(builder);
    pass.targets.deinit(context, allocator);
}

/// Whether what is made of `material` is drawn here: not what is
/// transparent, which leaves no depth to find one surface by, nor a thin
/// wall, whose light leaves where it enters and which has no inside.
pub fn takes(material: *const Material) bool {
    return material.scattersInside() and !material.isTransparent() and !material.thin_walled;
}

/// Leaves `piece` to be drawn here.
pub fn add(pass: *SubsurfacePass, piece: Piece) std.mem.Allocator.Error!void {
    try pass.pieces.append(pass.targets.gpa, piece);
}

/// The pixels a piece inside `box` may cover, none when `frustum` cannot see it.
pub fn areaOf(box: Aabb, frustum: Frustum, view_projection: Mat4, viewport: vk.Viewport, extent: vk.Extent2D) PixelRect {
    if (!frustum.intersects(box)) return .empty;
    return .of(box, .identity, view_projection, viewport, extent);
}

/// Pauses the scene's drawing. Then draw the pieces' back faces between
/// `beginBack` and `endBack` if light is to come through them, go on with
/// `beginFront`, draw their fronts, and `finish` if their light is spread.
pub fn pause(pass: *SubsurfacePass, r: Recording) Error!*SubsurfaceTargets.Set {
    const set = try pass.targets.get(r.context, r.allocator, r.textures, r.rendering.extent, .{ .spread = r.blur != null, .back = pass.settings.transmission }, r.submitted);
    r.rendering.pause(r.vkd, r.command_buffer);
    return set;
}

/// Begins drawing back faces, none outside `area`, the nearest kept.
pub fn beginBack(r: Recording, set: *SubsurfaceTargets.Set, area: PixelRect) void {
    const back = &set.back.?;
    use(r.vkd, r.command_buffer, back.faces.handle, &back.faces.state, .{ .color = true }, State.color, 1);
    use(r.vkd, r.command_buffer, back.depth.handle, &back.depth.state, .{ .depth = true }, State.depth, 1);
    var faces = SceneRendering.attachment(back.faces.view, .color_attachment_optimal);
    faces.load_op = .clear;
    var nearest = SceneRendering.attachment(back.depth.view, .depth_attachment_optimal);
    nearest.load_op = .clear;
    nearest.store_op = .dont_care;
    nearest.clear_value = .{ .depth_stencil = .{ .depth = depth.clear_depth, .stencil = 0 } };
    SceneRendering.begin(r.vkd, r.command_buffer, area.area(), &.{faces}, &nearest);
}

/// Ends drawing back faces. What the fronts, of things in `layer`, read of them is returned.
pub fn endBack(r: Recording, set: *SubsurfaceTargets.Set, area: PixelRect, layer: DrawList.Layer) MaterialSections.Glass {
    const faces = &set.back.?.faces;
    r.vkd.cmdEndRendering(r.command_buffer);
    use(r.vkd, r.command_buffer, faces.handle, &faces.state, .{ .color = true }, State.sampled, 1);
    const range = depth.layerRange(layer);
    return .{
        .depth_min = range.min,
        .depth_scale = range.max - range.min,
        .back = Textures.subsurfaceDescriptor(faces.slot),
        .rect = .{ @floatFromInt(area.x0), @floatFromInt(area.y0), @floatFromInt(area.x1), @floatFromInt(area.y1) },
    };
}

/// Goes on with the scene's drawing for the pieces' fronts. If their light
/// is to be spread it is split off (`PipelineVariants.Key.split`), and none
/// may be outside `area`.
pub fn beginFront(r: Recording, set: *SubsurfaceTargets.Set, area: PixelRect) void {
    if (r.blur == null) return r.rendering.proceed(r.vkd, r.command_buffer);
    const spread = &set.spread.?;
    var drawn: [SubsurfaceTargets.drawn_formats.len]vk.RenderingAttachmentInfo = undefined;
    for (&drawn, [_]*PassImage{ &spread.light, &spread.tint, &spread.shape }) |*attachment, image| {
        use(r.vkd, r.command_buffer, image.handle, &image.state, .{ .color = true }, State.color, 1);
        attachment.* = SceneRendering.attachment(image.view, .color_attachment_optimal);
        // The others are only read where the light says that something was drawn.
        attachment.load_op = if (image == &spread.light) .clear else .dont_care;
    }
    r.rendering.proceedWith(r.vkd, r.command_buffer, &drawn, area.area());
}

/// Spreads the light split off since `beginFront`, adds it to the scene, and
/// goes on with the scene's drawing.
pub fn finish(pass: *const SubsurfacePass, r: Recording, pipelines: SubsurfaceBlur.Pipelines, set: *SubsurfaceTargets.Set, area: PixelRect, view: View) void {
    const spread = &set.spread.?;
    const vkd = r.vkd;
    const command_buffer = r.command_buffer;
    const extent = r.rendering.extent;
    var constants: SubsurfaceBlur.Constants = .{
        .light = Textures.subsurfaceDescriptor(spread.light.slot),
        .shape = Textures.subsurfaceDescriptor(spread.shape.slot),
        .tint = Textures.subsurfaceDescriptor(spread.tint.slot),
        .bins = (pass.settings.blur_samples + 1) / 2,
        .area = .{ area.x0, area.y0, area.x1, area.y1 },
        .pixels_per_metre = view.projection.scale_x * @abs(view.viewport.width) / 2,
        .reach_max = @as(f32, @floatFromInt(extent.height)) * reach_max,
    };

    vkd.cmdEndRendering(command_buffer);
    for ([_]*PassImage{ &spread.light, &spread.tint, &spread.shape }) |image| {
        use(vkd, command_buffer, image.handle, &image.state, .{ .color = true }, State.sampled, 1);
    }
    use(vkd, command_buffer, spread.across.handle, &spread.across.state, .{ .color = true }, State.color, 1);
    var across = SceneRendering.attachment(spread.across.view, .color_attachment_optimal);
    across.load_op = .dont_care;
    SceneRendering.begin(vkd, command_buffer, area.area(), &.{across}, null);
    SubsurfaceBlur.record(pipelines.across, vkd, command_buffer, r.textures.set, constants, area.area());
    vkd.cmdEndRendering(command_buffer);
    use(vkd, command_buffer, spread.across.handle, &spread.across.state, .{ .color = true }, State.sampled, 1);

    r.rendering.proceed(vkd, command_buffer);
    constants.light = Textures.subsurfaceDescriptor(spread.across.slot);
    constants.pixels_per_metre = view.projection.scale_y * @abs(view.viewport.height) / 2;
    SubsurfaceBlur.record(pipelines.down, vkd, command_buffer, r.textures.set, constants, area.area());
}

/// The farthest light spreads on screen, of the target's height: past it the samples are too far apart.
const reach_max = 1.0 / 3.0;

const testing = std.testing;

test "only opaque and masked materials that are not thin walls are drawn apart" {
    try testing.expect(takes(&.{ .subsurface = .{} }));
    try testing.expect(takes(&.{ .subsurface = .{}, .alpha_cutoff = 0.5 }));
    try testing.expect(!takes(&.{}));
    try testing.expect(!takes(&.{ .subsurface = .{ .weight = .of(0) } }));
    try testing.expect(!takes(&.{ .subsurface = .{}, .thin_walled = true }));
    try testing.expect(!takes(&.{ .subsurface = .{}, .blend = true }));
    try testing.expect(!takes(&.{ .subsurface = .{}, .transmission = .{} }));
}

test "pieces the camera cannot see cover nothing, and one around it covers everything" {
    const view: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
    const view_projection = view.mul(.perspective(std.math.pi / 2.0, 1, 0.1));
    const viewport: vk.Viewport = .{ .x = 0, .y = 100, .width = 100, .height = -100, .min_depth = 0, .max_depth = 1 };
    const extent: vk.Extent2D = .{ .width = 100, .height = 100 };
    const frustum: Frustum = .fromViewProjection(view_projection);
    const Case = struct { z: f32, area: PixelRect };
    for ([_]Case{
        .{ .z = 5, .area = .{ .x0 = 36, .y0 = 36, .x1 = 64, .y1 = 64 } },
        .{ .z = 0, .area = .whole(extent) },
        .{ .z = -5, .area = .empty },
    }) |case| {
        const box: Aabb = .fromCenterHalf(.{ .x = 0, .y = 0, .z = case.z }, .{ .x = 1, .y = 1, .z = 1 });
        try testing.expectEqual(case.area, areaOf(box, frustum, view_projection, viewport, extent));
    }
}

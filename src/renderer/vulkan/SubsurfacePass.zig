//! Spreads the light that entered surfaces scattering it inside over the
//! screen (`SubsurfaceBlur`), so shadows on them soften while what they
//! reflect stays sharp. Such surfaces are left out of a scene's solids as
//! these are recorded and drawn right after them, the scene's drawing
//! paused, with that light split off into `SubsurfaceTargets`; what leaves
//! them once it is spread is added to the scene. A scene without any does
//! none of this.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const PassImage = @import("PassImage.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PixelRect = @import("PixelRect.zig");
const SceneRendering = @import("SceneRendering.zig");
const Shaders = @import("Shaders.zig");
const SubsurfaceBlur = @import("SubsurfaceBlur.zig");
const SubsurfaceTargets = @import("SubsurfaceTargets.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");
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

/// What spreading works with, in one scene.
pub const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    context: *const Context,
    allocator: *GpuAllocator,
    textures: *const Textures,
    /// Frames submitted, for freeing images long unused.
    submitted: u64,
    rendering: SceneRendering,
    pipelines: SubsurfaceBlur.Pipelines,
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
/// Left out of the solids being recorded, for `begin`.
pieces: std.ArrayList(Piece) = .empty,

pub fn init(gpa: std.mem.Allocator) SubsurfacePass {
    return .{ .targets = .init(gpa) };
}

/// Frees everything. The GPU must be done with it.
pub fn deinit(pass: *SubsurfacePass, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder) void {
    pass.pieces.deinit(pass.targets.gpa);
    pass.blur.deinit(builder);
    pass.targets.deinit(context, allocator);
}

/// Whether light in `material` is to be spread over the screen: not what is
/// transparent, which leaves no depth to find one surface by, nor a thin
/// wall, whose light leaves where it enters.
pub fn spreads(material: *const Material) bool {
    return material.scattersInside() and !material.isTransparent() and !material.thin_walled;
}

/// Leaves `piece` for `begin`.
pub fn add(pass: *SubsurfacePass, piece: Piece) std.mem.Allocator.Error!void {
    try pass.pieces.append(pass.targets.gpa, piece);
}

/// The pixels a piece inside `box` may cover, none when `frustum` cannot see it.
pub fn areaOf(box: Aabb, frustum: Frustum, view_projection: Mat4, viewport: vk.Viewport, extent: vk.Extent2D) PixelRect {
    if (!frustum.intersects(box)) return .empty;
    return .of(box, .identity, view_projection, viewport, extent);
}

/// Pauses the scene's drawing and begins drawing pieces, none outside
/// `area`, with `PipelineVariants.Key.split`; `finish` spreads their light.
pub fn begin(pass: *SubsurfacePass, r: Recording, area: PixelRect) Error!*SubsurfaceTargets.Set {
    const set = try pass.targets.get(r.context, r.allocator, r.textures, r.rendering.extent, r.submitted);
    r.rendering.pause(r.vkd, r.command_buffer);
    var drawn: [SubsurfaceTargets.drawn_formats.len]vk.RenderingAttachmentInfo = undefined;
    for (&drawn, [_]*PassImage{ &set.light, &set.tint, &set.shape }) |*attachment, image| {
        use(r.vkd, r.command_buffer, image.handle, &image.state, .{ .color = true }, State.color, 1);
        attachment.* = SceneRendering.attachment(image.view, .color_attachment_optimal);
        // The others are only read where the light says that something was drawn.
        attachment.load_op = if (image == &set.light) .clear else .dont_care;
    }
    r.rendering.proceedWith(r.vkd, r.command_buffer, &drawn, area.area());
    return set;
}

/// Spreads the light of what was drawn into `set` since `begin`, adds it to
/// the scene, and goes on with the scene's drawing.
pub fn finish(pass: *const SubsurfacePass, r: Recording, set: *SubsurfaceTargets.Set, area: PixelRect, view: View) void {
    const vkd = r.vkd;
    const command_buffer = r.command_buffer;
    const extent = r.rendering.extent;
    var constants: SubsurfaceBlur.Constants = .{
        .light = Textures.subsurfaceDescriptor(set.light.slot),
        .shape = Textures.subsurfaceDescriptor(set.shape.slot),
        .tint = Textures.subsurfaceDescriptor(set.tint.slot),
        .bins = (pass.settings.blur_samples + 1) / 2,
        .area = .{ area.x0, area.y0, area.x1, area.y1 },
        .pixels_per_metre = view.projection.scale_x * @abs(view.viewport.width) / 2,
        .reach_max = @as(f32, @floatFromInt(extent.height)) * reach_max,
    };

    vkd.cmdEndRendering(command_buffer);
    for ([_]*PassImage{ &set.light, &set.tint, &set.shape }) |image| {
        use(vkd, command_buffer, image.handle, &image.state, .{ .color = true }, State.sampled, 1);
    }
    use(vkd, command_buffer, set.across.handle, &set.across.state, .{ .color = true }, State.color, 1);
    var across = SceneRendering.attachment(set.across.view, .color_attachment_optimal);
    across.load_op = .dont_care;
    SceneRendering.begin(vkd, command_buffer, area.area(), &.{across}, null);
    SubsurfaceBlur.record(r.pipelines.across, vkd, command_buffer, r.textures.set, constants, area.area());
    vkd.cmdEndRendering(command_buffer);
    use(vkd, command_buffer, set.across.handle, &set.across.state, .{ .color = true }, State.sampled, 1);

    r.rendering.proceed(vkd, command_buffer);
    constants.light = Textures.subsurfaceDescriptor(set.across.slot);
    constants.pixels_per_metre = view.projection.scale_y * @abs(view.viewport.height) / 2;
    SubsurfaceBlur.record(r.pipelines.down, vkd, command_buffer, r.textures.set, constants, area.area());
}

/// The farthest light spreads on screen, of the target's height: past it the samples are too far apart.
const reach_max = 1.0 / 3.0;

const testing = std.testing;

test "light spreads over the screen only in opaque and masked materials that are not thin" {
    try testing.expect(spreads(&.{ .subsurface = .{} }));
    try testing.expect(spreads(&.{ .subsurface = .{}, .alpha_cutoff = 0.5 }));
    try testing.expect(!spreads(&.{}));
    try testing.expect(!spreads(&.{ .subsurface = .{ .weight = .of(0) } }));
    try testing.expect(!spreads(&.{ .subsurface = .{}, .thin_walled = true }));
    try testing.expect(!spreads(&.{ .subsurface = .{}, .blend = true }));
    try testing.expect(!spreads(&.{ .subsurface = .{}, .transmission = .{} }));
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

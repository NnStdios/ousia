//! Draws the particles `ParticleView` ordered, one indirect draw for each
//! gap between transparent surfaces, or one for each layer of those they
//! cross: depth-tested but not written, like sprites, whatever their blend
//! and texture.

const std = @import("std");
const vk = @import("vulkan");
const shaders = @import("shaders");
const ParticleView = @import("ParticleView.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const SpritePass = @import("SpritePass.zig");
const Targets = @import("Targets.zig");
const Textures = @import("Textures.zig");

/// Owns its pipelines; free with `deinit` once the GPU is done with them. Main thread only.
pub const ParticlePass = @This();

/// Must match `ParticleDrawConstants` in `shaders/particle_sprite.slang`.
const Constants = extern struct {
    particles: vk.DeviceAddress,
    visible: vk.DeviceAddress,
    kinds: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    peel_farther: u32,
    peel_nearer: u32,
    saturates: u32,
    solid_depth: u32,
    solid_scale: f32,
    has_world: u32,
    world: vk.DeviceAddress,
};

/// The fragment stage reads what follows the addresses.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

pipelines: PipelineVariants = .{},

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *ParticlePass, builder: PipelineVariants.Builder) void {
    pass.pipelines.free(builder);
}

/// Adds the pipeline for targets like `key` to `warm_up`.
pub fn warmUp(pass: *const ParticlePass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try pass.pipelines.warmUp(builder, key.blended(), pipelineDesc(key), warm_up);
}

fn pipelineDesc(key: PipelineVariants.Key) Pipeline.Desc {
    return .{
        .spirv = &shaders.particle_sprite,
        .vertex_entry = "vertexMain",
        .fragment_entry = key.sceneEntry("fragmentMain"),
        .depth_test = true,
        .depth_write = false,
        .push_constant_size = @sizeOf(Constants),
        .push_constant_stages = push_constant_stages,
        .name = "particle",
    };
}

/// One scene's particles, ready to be drawn into one kind of target.
pub const Drawing = struct {
    pipeline: Pipeline,
    ordered: ParticleView.Ordered,
    saturates: bool,
    /// Null for none of them to fade before solids.
    solids: ?Solids = null,

    /// The depth of what is solid, among the bindless textures, and what divided by it is m.
    pub const Solids = struct { depth: u32, scale: f32 };

    /// Records those in gap `gap` (before boundary `gap` of
    /// `ordered.boundaries`, or from `ordered.gapIn`), with the scene at
    /// `scene`, only their fragments `between`. The viewport and scissor
    /// must be set.
    pub fn record(drawing: Drawing, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, scene: vk.DeviceAddress, gap: u32, between: SpritePass.Between) void {
        const layout = drawing.pipeline.layout;
        const constants: Constants = .{
            .particles = drawing.ordered.living.particles,
            .visible = drawing.ordered.visible,
            .kinds = drawing.ordered.living.kinds,
            .scene = scene,
            .peel_farther = between.farther,
            .peel_nearer = between.nearer,
            .saturates = @intFromBool(drawing.saturates),
            .solid_depth = if (drawing.solids) |solids| solids.depth else 0,
            .solid_scale = if (drawing.solids) |solids| solids.scale else 0,
            .has_world = @intFromBool(drawing.ordered.living.world != null),
            .world = drawing.ordered.living.world orelse 0,
        };
        vkd.cmdBindPipeline(command_buffer, .graphics, drawing.pipeline.handle);
        vkd.cmdBindDescriptorSets(command_buffer, .graphics, layout, 0, &.{textures.set}, null);
        vkd.cmdPushConstants(command_buffer, layout, push_constant_stages, 0, @sizeOf(Constants), &constants);
        const stride = @sizeOf(vk.DrawIndirectCommand);
        vkd.cmdDrawIndirect(command_buffer, drawing.ordered.draws, @as(u64, gap) * stride, 1, stride);
    }
};

/// What draws `ordered` into targets like `key`, building its pipeline if it is the first.
pub fn drawingOf(pass: *ParticlePass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, ordered: ParticleView.Ordered) PipelineVariants.Error!Drawing {
    return .{
        .pipeline = try pass.pipelines.get(builder, key.blended(), pipelineDesc(key)),
        .ordered = ordered,
        .saturates = key.color_format != Targets.vulkanFormat(.hdr, .undefined),
    };
}

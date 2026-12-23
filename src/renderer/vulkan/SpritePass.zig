//! Draws a draw list's sprites over the solid scene: depth-tested but not
//! written, so they hide behind geometry and not behind each other. They
//! go into the frame's memory in `transparent_order`'s order, and the vertex
//! shader pulls each by instance index.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const FrameArena = @import("FrameArena.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const Textures = @import("Textures.zig");
const transparent_order = @import("transparent_order.zig");
const DrawList = @import("../DrawList.zig");
const Texture = @import("../Texture.zig");

const log = core.log;
const Sprite = DrawList.Sprite;

/// Owns its pipelines and sort storage; free with `deinit` once the GPU is
/// done with them. Main thread only.
pub const SpritePass = @This();

/// Must match `Sprite` in `shaders/sprite.slang`.
const GpuSprite = extern struct {
    position: [3]f32,
    rotation: f32,
    size: [2]f32,
    texture: u32,
    padding: u32 = 0,
    color: DrawList.Color,
    uv: [4]f32,
};

/// Must match `DrawConstants` in `shaders/sprite.slang`.
const DrawConstants = extern struct {
    sprites: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    peel_farther: u32,
    peel_nearer: u32,
    additive: u32,
    padding: u32 = 0,
};

/// The fragment stage reads which fragments are drawn.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

/// Where `prepare` put one view's sprites, in draw order.
pub const Prepared = struct {
    sprites: vk.DeviceAddress,
};

pipelines: PipelineVariants = .{},
/// Set once a sprite used a destroyed texture, so the warning is logged once.
warned_stale_texture: bool = false,

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *SpritePass, builder: PipelineVariants.Builder) void {
    pass.pipelines.free(builder);
}

/// The pipelines for both blends into targets like `key`, built if they are the first.
pub fn pipelinePair(pass: *SpritePass, builder: PipelineVariants.Builder, key: PipelineVariants.Key) PipelineVariants.Error!Pair {
    return .{
        .alpha = try pass.pipeline(builder, key, .alpha),
        .additive = try pass.pipeline(builder, key, .additive),
    };
}

/// A pipeline for each `Sprite.Blend`.
pub const Pair = struct {
    alpha: Pipeline,
    additive: Pipeline,
};

fn pipeline(pass: *SpritePass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, blend: Pipeline.Blend) PipelineVariants.Error!Pipeline {
    return pass.pipelines.get(builder, blended(key, blend), pipelineDesc(key));
}

/// Adds the pipelines for targets like `key` to `warm_up`.
pub fn warmUp(pass: *const SpritePass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    for ([_]Pipeline.Blend{ .alpha, .additive }) |blend| {
        try pass.pipelines.warmUp(builder, blended(key, blend), pipelineDesc(key), warm_up);
    }
}

fn blended(key: PipelineVariants.Key, blend: Pipeline.Blend) PipelineVariants.Key {
    var result = key;
    result.blend = blend;
    return result;
}

fn pipelineDesc(key: PipelineVariants.Key) Pipeline.Desc {
    return .{
        .spirv = &shaders.sprite,
        .vertex_entry = "vertexMain",
        .fragment_entry = key.sceneEntry("fragmentMain"),
        .depth_test = true,
        .depth_write = false,
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .name = "sprite",
    };
}

/// Writes `sprites` for this frame in the order their items have in
/// `order`, the n-th sprite item becoming instance n. A destroyed texture
/// draws white (logged once).
pub fn prepare(pass: *SpritePass, arena: *FrameArena, textures: *const Textures, sprites: []const Sprite, order: []const transparent_order.Item) FrameArena.Error!Prepared {
    const piece = try arena.alloc(sprites.len * @sizeOf(GpuSprite));
    const written: []GpuSprite = @alignCast(std.mem.bytesAsSlice(GpuSprite, piece.bytes));
    var next: usize = 0;
    for (order) |item| {
        if (item.kind != .sprite) continue;
        const sprite = sprites[item.index];
        written[next] = .{
            .position = .{ sprite.position.x, sprite.position.y, sprite.position.z },
            .rotation = sprite.rotation,
            .size = sprite.size,
            .texture = pass.textureSlot(textures, sprite.texture),
            .color = sprite.color,
            .uv = .{ sprite.uv.x, sprite.uv.y, sprite.uv.width, sprite.uv.height },
        };
        next += 1;
    }
    return .{ .sprites = piece.address };
}

fn textureSlot(pass: *SpritePass, textures: *const Textures, texture: ?Texture) u32 {
    return textures.descriptorIndex(texture) orelse {
        if (!pass.warned_stale_texture) {
            log.warn(.render, "a sprite used a destroyed texture; drawing it white (logged once)", .{});
            pass.warned_stale_texture = true;
        }
        return textures.descriptorIndex(null).?;
    };
}

/// Which fragments of sprites are drawn: those between two layers peeled
/// from the transparent things they cross (see `GlassPass.beginPeel`), each
/// a descriptor slot, 0 for no bound.
pub const Between = struct {
    farther: u32 = 0,
    nearer: u32 = 0,
};

/// Records `count` sprites from instance `first` of `prepared` (from
/// `prepare`), all of `blend`, with the scene at `scene`, only their
/// fragments `between`. The viewport and scissor must be set.
pub fn recordRun(
    pipelines: Pair,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,
    prepared: Prepared,
    scene: vk.DeviceAddress,
    blend: Sprite.Blend,
    first: u32,
    count: u32,
    between: Between,
) void {
    const pipeline_ = switch (blend) {
        .alpha => pipelines.alpha,
        .additive => pipelines.additive,
    };
    const constants: DrawConstants = .{ .sprites = prepared.sprites, .scene = scene, .peel_farther = between.farther, .peel_nearer = between.nearer, .additive = @intFromBool(blend == .additive) };
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline_.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline_.layout, 0, &.{textures.set}, null);
    vkd.cmdPushConstants(command_buffer, pipeline_.layout, push_constant_stages, 0, @sizeOf(DrawConstants), &constants);
    vkd.cmdDraw(command_buffer, quad_vertices, count, 0, first);
}

/// Vertices of the two triangles in `shaders/sprite.slang`.
const quad_vertices = 6;

comptime {
    std.debug.assert(@offsetOf(GpuSprite, "color") == 32 and @offsetOf(GpuSprite, "uv") == 48 and @sizeOf(GpuSprite) == 64);
}

//! Draws a draw list's skinned meshes, lit and depth-tested like
//! `MeshPass`. Each draw's data and the list's joint matrices go into the
//! frame's memory, which the vertex shader reads through device addresses.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const depth = @import("depth.zig");
const FrameArena = @import("FrameArena.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Meshes = @import("Meshes.zig");
const MeshParts = @import("MeshParts.zig");
const MeshPass = @import("MeshPass.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Overlay = @import("../Overlay.zig");
const Frame = @import("../Frame.zig");

const log = core.log;
const Mat4 = core.math.Mat4;
const DrawData = MeshPass.DrawData;

/// Owns its pipelines; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const SkinnedPass = @This();

/// Must match `DrawConstants` in `shaders/skinned_pass.slang`.
const DrawConstants = extern struct {
    material: MaterialConstants,
    draw: vk.DeviceAddress,
    vertices: vk.DeviceAddress,
    skin: vk.DeviceAddress,
    joints: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    /// What a game's shader reads, filled in per part.
    shader_data: vk.DeviceAddress = 0,
    /// The material's `MaterialSections`, filled in per part.
    sections: vk.DeviceAddress = 0,
};

/// Where `prepare` put one list's data.
pub const Prepared = struct {
    draws: vk.DeviceAddress,
    joints: vk.DeviceAddress,

    /// Where the joint matrices of `skinned`, one of the list, are.
    pub fn jointsOf(prepared: Prepared, skinned: DrawList.SkinnedDraw) vk.DeviceAddress {
        return prepared.joints + @as(u64, skinned.first_joint) * @sizeOf(Mat4);
    }
};

pipelines: MeshParts.Variants = .{},
/// Set once a draw list used a destroyed or unskinned mesh, so the warning is logged once.
warned_bad_mesh: bool = false,
parts: MeshParts = .{},

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *SkinnedPass, builder: PipelineVariants.Builder) void {
    pass.pipelines.free(builder);
}

/// The pipelines for targets like `key`, built if they are the first; see `MeshParts.Variants.get`.
pub fn pipelinesFor(pass: *SkinnedPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, roughness_max: f32, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!MeshParts.Pipelines {
    return pass.pipelines.get(builder, key, pipelineDesc(), roughness_max, subsurface);
}

/// Adds the pipelines for targets like `key` to `warm_up`.
pub fn warmUp(pass: *const SkinnedPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try pass.pipelines.warmUp(builder, key, pipelineDesc(), warm_up);
}

/// Without its fragment entry.
pub fn pipelineDesc() Pipeline.Desc {
    return .{
        .spirv = &shaders.skinned,
        .traced_spirv = &shaders.skinned_traced,
        .vertex_entry = "vertexMain",
        .fragment_entry = undefined, // by `MeshParts.Variants` and `Shaders`
        .depth_test = true,
        // A face whose (b - a) x (c - a) points at the camera winds clockwise on screen.
        .front_face = .clockwise,
        .dynamic_cull_mode = true,
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .name = "skinned",
    };
}

/// Writes every skinned draw and joint matrix in `list` for this frame.
pub fn prepare(arena: *FrameArena, list: *const DrawList) FrameArena.Error!Prepared {
    const piece = try arena.alloc(list.skinned.items.len * @sizeOf(DrawData));
    const draws: []DrawData = @alignCast(std.mem.bytesAsSlice(DrawData, piece.bytes));
    for (draws, list.skinned.items) |*out, skinned| out.* = MeshPass.drawData(skinned.draw);
    const joints = try arena.write(std.mem.sliceAsBytes(list.joints.items));
    return .{ .draws = piece.address, .joints = joints.address };
}

/// Records every skinned mesh of `list` in the layers of `parts`, but their
/// transparent parts and those left for `SubsurfacePass` (see `recordPart`), with the data at `prepared` and the
/// scene at `scene`, drawn into `viewport`, each in its layer's share of
/// the depth range, and clipped to `scissor`.
/// Destroyed and unskinned meshes are skipped (logged once).
pub fn record(
    pass: *SkinnedPass,
    pipelines: MeshParts.Pipelines,
    surfaces: SurfaceDrawing,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    list: *const DrawList,
    parts: Frame.Parts,
    prepared: Prepared,
    scene: vk.DeviceAddress,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) SurfaceDrawing.Error!void {
    if (list.skinned.items.len == 0) return;
    pass.parts.begin(vkd, command_buffer, pipelines, textures);
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    var drawing = partsDrawing(vkd, command_buffer, pipelines, surfaces, textures, .empty);
    var layer: ?DrawList.Layer = null;
    for (list.skinned.items, 0..) |skinned, i| {
        if (!parts.hasLayer(skinned.draw.layer)) continue;
        const mesh = pass.drawable(meshes, skinned) orelse continue;
        if (layer != skinned.draw.layer) {
            layer = skinned.draw.layer;
            vkd.cmdSetViewport(command_buffer, 0, &.{depth.layerViewport(viewport, skinned.draw.layer)});
        }
        var constants = drawConstants(prepared, scene, mesh, skinned, i);
        vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        drawing.overlays = skinned.draw.overlays;
        try pass.parts.draw(drawing, mesh.index_count, i, skinned.draw.parts, &constants);
    }
}

/// Begins drawing parts one at a time with `recordPart`, after any other pass's drawing.
pub fn beginParts(pass: *SkinnedPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, pipelines: MeshParts.Pipelines, textures: *const Textures) void {
    pass.parts.begin(vkd, command_buffer, pipelines, textures);
}

/// Records `side` of part `part` of skinned draw `index` of `list`, as `record` does,
/// with the viewport and scissor already set for its layer.
pub fn recordPart(
    pass: *SkinnedPass,
    pipelines: MeshParts.Pipelines,
    surfaces: SurfaceDrawing,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    list: *const DrawList,
    prepared: Prepared,
    scene: vk.DeviceAddress,
    index: u32,
    part: u32,
    side: MeshParts.Side,
) SurfaceDrawing.Error!void {
    const skinned = list.skinned.items[index];
    const mesh = pass.drawable(meshes, skinned) orelse return;
    var constants = drawConstants(prepared, scene, mesh, skinned, index);
    vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
    try pass.parts.drawPart(partsDrawing(vkd, command_buffer, pipelines, surfaces, textures, skinned.draw.overlays), mesh.index_count, skinned.draw.parts.?[part], side, &constants);
}

fn drawConstants(prepared: Prepared, scene: vk.DeviceAddress, mesh: Meshes.Drawable, skinned: DrawList.SkinnedDraw, index: usize) DrawConstants {
    return .{
        .material = undefined,
        .draw = prepared.draws + index * @sizeOf(DrawData),
        .vertices = mesh.vertices,
        .skin = mesh.skin,
        .joints = prepared.jointsOf(skinned),
        .scene = scene,
    };
}

fn partsDrawing(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, pipelines: MeshParts.Pipelines, surfaces: SurfaceDrawing, textures: *const Textures, overlays: Overlay.Set) MeshParts.Drawing {
    return .{ .vkd = vkd, .command_buffer = command_buffer, .pipelines = pipelines, .surfaces = surfaces, .pass = .skinned, .stages = push_constant_stages, .textures = textures, .overlays = overlays };
}

fn drawable(pass: *SkinnedPass, meshes: *const Meshes, skinned: DrawList.SkinnedDraw) ?Meshes.Drawable {
    if (meshes.get(skinned.draw.mesh)) |mesh| {
        if (mesh.skin != 0) return mesh;
    }
    if (!pass.warned_bad_mesh) {
        log.warn(.render, "a draw list used destroyed or unskinned mesh {f}; skipping it (logged once)", .{skinned.draw.mesh.handle});
        pass.warned_bad_mesh = true;
    }
    return null;
}

/// The fragment stage reads the material, the draw's light, and the scene's dynamic lights.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

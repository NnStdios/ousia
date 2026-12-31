//! Draws a draw list's 3D scene: every mesh, lit and depth-tested with
//! reverse depth. Each draw's transform and light go into the frame's
//! memory, read like the scene constants (`scene_constants`) and each
//! mesh's vertices through device addresses, so a draw binds only its
//! index buffer and push constants.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const depth = @import("depth.zig");
const FrameArena = @import("FrameArena.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const MeshParts = @import("MeshParts.zig");
const Meshes = @import("Meshes.zig");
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

/// Owns its pipelines; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const MeshPass = @This();

/// Must match `DrawData` in `shaders/scene.slang`.
pub const DrawData = extern struct {
    model: Mat4,
    /// `DrawList.AmbientCube`, each face padded to four floats.
    ambient: [6][4]f32,
    /// `MeshDraw.sky`, each face's colour, padded to four floats, and its direction and share of lamps.
    sky_color: [6][4]f32,
    sky_direction: [6][4]f32,
    /// 0 lights the mesh with the open sky, or a fixed sun and sky, instead of `ambient`.
    has_ambient: u32,
    padding: [3]u32 = @splat(0),
    /// `MeshDraw.values`.
    values: [4]f32 = @splat(0),
};

/// Must match `DrawConstants` in `shaders/mesh_pass.slang`.
const DrawConstants = extern struct {
    material: MaterialConstants,
    draw: vk.DeviceAddress,
    vertices: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    /// What a game's shader reads, filled in per part.
    shader_data: vk.DeviceAddress = 0,
    /// The material's `MaterialSections`, filled in per part.
    sections: vk.DeviceAddress = 0,
};

pipelines: MeshParts.Variants = .{},
/// Set once a draw list used a destroyed mesh, so the warning is logged once.
warned_stale_mesh: bool = false,
parts: MeshParts = .{},

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *MeshPass, builder: PipelineVariants.Builder) void {
    pass.pipelines.free(builder);
}

/// The pipelines for targets like `key`, built if they are the first; see `MeshParts.Variants.get`.
pub fn pipelinesFor(pass: *MeshPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, roughness_max: f32, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!MeshParts.Pipelines {
    return pass.pipelines.get(builder, key, pipelineDesc(), roughness_max, subsurface);
}

/// Adds the pipelines for targets like `key` to `warm_up`.
pub fn warmUp(pass: *const MeshPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try pass.pipelines.warmUp(builder, key, pipelineDesc(), warm_up);
}

/// Without its fragment entry.
pub fn pipelineDesc() Pipeline.Desc {
    return .{
        .spirv = &shaders.mesh,
        .traced_spirv = &shaders.mesh_traced,
        .vertex_entry = "vertexMain",
        .fragment_entry = undefined, // by `MeshParts.Variants` and `Shaders`
        .depth_test = true,
        // A face whose (b - a) x (c - a) points at the camera winds clockwise on screen.
        .front_face = .clockwise,
        .dynamic_cull_mode = true,
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .name = "mesh",
    };
}

/// Writes the transform and light of every mesh in `list`, in order, for
/// this frame, and returns their device address for `record`.
pub fn prepare(arena: *FrameArena, list: *const DrawList) FrameArena.Error!vk.DeviceAddress {
    const piece = try arena.alloc(list.meshes.items.len * @sizeOf(DrawData));
    const draws: []DrawData = @alignCast(std.mem.bytesAsSlice(DrawData, piece.bytes));
    for (draws, list.meshes.items) |*out, draw| out.* = drawData(draw);
    return piece.address;
}

/// `draw`'s transform and light as the shaders read them.
pub fn drawData(draw: DrawList.MeshDraw) DrawData {
    var data: DrawData = .{ .model = draw.transform, .ambient = @splat(@splat(0)), .sky_color = undefined, .sky_direction = undefined, .has_ambient = 0, .values = draw.values };
    if (draw.ambient) |cube| {
        for (&data.ambient, cube) |*out, face| out.* = .{ face[0], face[1], face[2], 0 };
        data.has_ambient = 1;
    }
    for (&data.sky_color, &data.sky_direction, draw.sky) |*color, *direction, face| {
        color.* = .{ face.color[0], face.color[1], face.color[2], 0 };
        direction.* = .{ face.direction[0], face.direction[1], face.direction[2], face.lamps };
    }
    return data;
}

/// Records every mesh of `list` in the layers of `parts`, part by part but
/// the transparent ones and those left for `SubsurfacePass` (see `recordPart`), with its draw data at
/// `draws` (from `prepare`) and the scene at `scene` (from `scene_constants.write`),
/// drawn into `viewport`, each in its layer's share of the depth range,
/// and clipped to `scissor`. Destroyed meshes are skipped (logged once).
pub fn record(
    pass: *MeshPass,
    pipelines: MeshParts.Pipelines,
    surfaces: SurfaceDrawing,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    list: *const DrawList,
    parts: Frame.Parts,
    draws: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) SurfaceDrawing.Error!void {
    if (list.meshes.items.len == 0) return;
    pass.parts.begin(vkd, command_buffer, pipelines, textures);
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    var drawing = partsDrawing(vkd, command_buffer, pipelines, surfaces, textures, .empty);
    var layer: ?DrawList.Layer = null;
    for (list.meshes.items, 0..) |draw, i| {
        if (!parts.hasLayer(draw.layer)) continue;
        const mesh = pass.drawable(meshes, draw) orelse continue;
        if (layer != draw.layer) {
            layer = draw.layer;
            vkd.cmdSetViewport(command_buffer, 0, &.{depth.layerViewport(viewport, draw.layer)});
        }
        var constants: DrawConstants = .{ .material = undefined, .draw = draws + i * @sizeOf(DrawData), .vertices = mesh.vertices, .scene = scene };
        vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        drawing.overlays = draw.overlays;
        try pass.parts.draw(drawing, mesh.index_count, i, draw.parts, &constants);
    }
}

/// Begins drawing parts one at a time with `recordPart`, after any other pass's drawing.
pub fn beginParts(pass: *MeshPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, pipelines: MeshParts.Pipelines, textures: *const Textures) void {
    pass.parts.begin(vkd, command_buffer, pipelines, textures);
}

/// Records `side` of part `part` of mesh draw `index` of `list`, as `record` does,
/// with the viewport and scissor already set for its layer.
pub fn recordPart(
    pass: *MeshPass,
    pipelines: MeshParts.Pipelines,
    surfaces: SurfaceDrawing,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    list: *const DrawList,
    draws: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    index: u32,
    part: u32,
    side: MeshParts.Side,
) SurfaceDrawing.Error!void {
    const draw = list.meshes.items[index];
    const mesh = pass.drawable(meshes, draw) orelse return;
    var constants: DrawConstants = .{ .material = undefined, .draw = draws + index * @sizeOf(DrawData), .vertices = mesh.vertices, .scene = scene };
    vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
    try pass.parts.drawPart(partsDrawing(vkd, command_buffer, pipelines, surfaces, textures, draw.overlays), mesh.index_count, draw.parts.?[part], side, &constants);
}

fn partsDrawing(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, pipelines: MeshParts.Pipelines, surfaces: SurfaceDrawing, textures: *const Textures, overlays: Overlay.Set) MeshParts.Drawing {
    return .{ .vkd = vkd, .command_buffer = command_buffer, .pipelines = pipelines, .surfaces = surfaces, .pass = .mesh, .stages = push_constant_stages, .textures = textures, .overlays = overlays };
}

/// `draw`'s mesh, or null for a destroyed one (logged once).
fn drawable(pass: *MeshPass, meshes: *const Meshes, draw: DrawList.MeshDraw) ?Meshes.Drawable {
    return meshes.get(draw.mesh) orelse {
        if (!pass.warned_stale_mesh) {
            log.warn(.render, "a draw list used destroyed mesh {f}; skipping it (logged once)", .{draw.mesh.handle});
            pass.warned_stale_mesh = true;
        }
        return null;
    };
}

/// The fragment stage reads the material, the draw's light, and the scene's dynamic lights.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

comptime {
    std.debug.assert(@offsetOf(DrawConstants, "draw") == @sizeOf(MaterialConstants));
    std.debug.assert(@offsetOf(DrawData, "ambient") == 64 and @offsetOf(DrawData, "sky_color") == 160 and @offsetOf(DrawData, "has_ambient") == 352 and @offsetOf(DrawData, "values") == 368 and @sizeOf(DrawData) == 384);
}

//! Draws loose ground: patches of one small mesh (`LooseGroundPatches`), whose
//! corners `shaders/loose_ground_draw.slang` lifts, shaded by the game's
//! surface shader.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const BufferUploads = @import("BufferUploads.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const LooseGroundSim = @import("LooseGroundSim.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const WorldPass = @import("WorldPass.zig");
const Frustum = @import("../Frustum.zig");
const LooseGround = @import("../LooseGround.zig");
const patches_ = @import("../LooseGroundPatches.zig");

const Vec3 = core.math.Vec3;
const log = core.log;

/// Free with `deinit` once the GPU is done with it. Main thread only.
pub const LooseGroundPass = @This();

/// Those of a patch and of the strip hanging down round it.
const quads = patches_.quads + 2;
const index_count = quads * quads * 6;

/// The corners of a patch's triangles, made with the first ground.
indices: ?GpuBuffer = null,
patches: std.ArrayList(patches_.Patch) = .empty,
warned: bool = false,

/// What a scene draws of it.
pub const Prepared = struct {
    /// A `LooseGroundSim.GpuGround`.
    ground: vk.DeviceAddress,
    patch_count: u32,
};

pub fn deinit(pass: *LooseGroundPass, gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) void {
    if (pass.indices) |*indices| indices.deinit(context, allocator);
    pass.patches.deinit(gpa);
}

/// Makes what every ground is drawn with. Call before the first is shown.
pub fn ready(pass: *LooseGroundPass, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads) (GpuBuffer.Error || std.mem.Allocator.Error)!void {
    if (pass.indices != null) return;
    var buffer: GpuBuffer = try .initFor(context, allocator, index_count * @sizeOf(u16), .device_local, .{ .index_buffer = true }, "loose ground indices");
    errdefer buffer.deinit(context, allocator);
    const indices = patchIndices();
    try uploads.write(buffer.handle, 0, std.mem.sliceAsBytes(&indices));
    pass.indices = buffer;
}

fn patchIndices() [index_count]u16 {
    var indices: [index_count]u16 = undefined;
    const side = quads + 1;
    for (0..quads) |z| for (0..quads) |x| {
        const first: u16 = @intCast(z * side + x);
        const quad = [_]u16{ first, first + side, first + 1, first + 1, first + side, first + side + 1 };
        indices[(z * quads + x) * 6 ..][0..6].* = quad;
    };
    return indices;
}

/// What a scene seen from `eye` through `frustum` draws, written for this
/// frame; null for nothing.
pub fn prepare(pass: *LooseGroundPass, gpa: std.mem.Allocator, arena: *FrameArena, sim: *const LooseGroundSim, draw: *const LooseGround.Draw, frustum: Frustum, eye: Vec3) FrameArena.Error!?Prepared {
    var ground = sim.gpuGround() orelse return null;
    if (pass.indices == null) return null;
    pass.patches.clearRetainingCapacity();
    try patches_.select(gpa, &pass.patches, &sim.ground.?, ground.depth, &sim.made.?.coarse.tiles, frustum, eye);
    if (pass.patches.items.len == 0) return null;
    ground.lightmap_u = draw.lightmap_place[0] ++ .{0};
    ground.lightmap_v = draw.lightmap_place[1] ++ .{0};
    ground.patches = (try arena.write(std.mem.sliceAsBytes(pass.patches.items))).address;
    return .{ .ground = (try arena.write(std.mem.asBytes(&ground))).address, .patch_count = @intCast(pass.patches.items.len) };
}

/// Records it into the scene at `scene`, with the viewport and scissor
/// already set. Nothing until its shader is compiled.
pub fn record(pass: *LooseGroundPass, surfaces: SurfaceDrawing, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, prepared: Prepared, draw: *const LooseGround.Draw, shades: bool, scene: vk.DeviceAddress) SurfaceDrawing.Error!void {
    const pipeline = try surfaces.looseGroundPipeline(draw.material, shades) orelse {
        if (draw.material.shader == null and !pass.warned) {
            log.warn(.render, "loose ground's material has no shader; not drawing it (logged once)", .{});
            pass.warned = true;
        }
        return;
    };
    const lightmaps: WorldPass.LightmapSlots = .ofImages(draw.lightmap, draw.sky_lightmap, textures);
    var stale = lightmaps.stale;
    const constants: WorldPass.DrawConstants = .{
        .material = .init(draw.material, textures, &stale),
        .vertices = prepared.ground,
        .scene = scene,
        .shader_data = try surfaces.data(draw.material, &stale),
        .sections = try surfaces.sections(draw.material, &stale),
        .lightmap = lightmaps.lightmap,
        .sky_lightmaps = lightmaps.sky_lightmaps,
    };
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{textures.set}, null);
    vkd.cmdBindIndexBuffer(command_buffer, pass.indices.?.handle, 0, .uint16);
    vkd.cmdSetCullMode(command_buffer, .{ .back = true });
    vkd.cmdPushConstants(command_buffer, pipeline.layout, WorldPass.push_constant_stages, 0, @sizeOf(WorldPass.DrawConstants), &constants);
    vkd.cmdDrawIndexed(command_buffer, index_count, prepared.patch_count, 0, 0, 0);
}

test "a patch's triangles all face up, as the world's do" {
    const indices = patchIndices();
    const side = quads + 1;
    var i: usize = 0;
    while (i < indices.len) : (i += 3) {
        var corners: [3][2]i32 = undefined;
        for (&corners, indices[i..][0..3]) |*corner, index| corner.* = .{ index % side, index / side };
        const b = [2]i32{ corners[1][0] - corners[0][0], corners[1][1] - corners[0][1] };
        const c = [2]i32{ corners[2][0] - corners[0][0], corners[2][1] - corners[0][1] };
        // The y of (b - a) x (c - a).
        try std.testing.expect(b[1] * c[0] - b[0] * c[1] > 0);
    }
}

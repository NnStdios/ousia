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
const patches_ = @import("../LooseGroundPatches.zig").LooseGroundPatches;
const tunnels_ = @import("../LooseGroundTunnels.zig").LooseGroundTunnels;

const Vec3 = core.math.Vec3;
const log = core.log;

/// Free with `deinit` once the GPU is done with it. Main thread only.
pub const LooseGroundPass = @This();

/// For each step patches are drawn with, all the triangles of one, and of the strip hanging down round it.
const index_count = count: {
    var count: u32 = 0;
    for (0..patches_.step_count) |i| count += indexCount(i);
    break :count count;
};
/// The first corner of the sides it gets where it ends at ledges, which come after those of a patch, and how many
/// each square of a patch has: along the ledge, and down over it. Must match those in `shaders/loose_ground_draw.slang`.
const rim_first = (patches_.quads + 3) * (patches_.quads + 3);
const rim_along = 5;
const rim_down = 9;
const rim_corners = 2 * rim_along * rim_down;
const rim_index_count = 2 * (rim_along - 1) * (rim_down - 1) * 6;
/// Of a stretch of a tunnel's wall: its rings, the corners round each, and the first of them. Must match the same there.
const tunnel_rings = 28;
const tunnel_around = 14;
const tunnel_first = rim_first + rim_corners;
const tunnel_corners = (tunnel_rings - 1) * tunnel_around * 6;
/// The same of far ones, of which only these rings are drawn, with every second corner.
const far_rings = [_]usize{ 0, 11, 22, 25, 27 };
const tunnel_far_corners = (far_rings.len - 1) * tunnel_around / 2 * 6;
/// The first corner of a patch's underside, which has no strip round it. Must match the same there.
const under_first = tunnel_first + tunnel_rings * tunnel_around;
const under_index_count = count: {
    var count: u32 = 0;
    for (0..patches_.step_count) |i| count += underCount(i);
    break :count count;
};

fn underCount(step_index: usize) u32 {
    const across = @as(u32, patches_.quads) >> @intCast(step_index);
    return across * across * 6;
}

fn indexCount(step_index: usize) u32 {
    const across = (@as(u32, patches_.quads) >> @intCast(step_index)) + 2;
    return across * across * 6;
}

/// The corners of a patch's triangles, made with the first ground.
indices: ?GpuBuffer = null,
warned: bool = false,

/// What a scene draws of it.
pub const Prepared = struct {
    /// A `LooseGroundSim.GpuGround`.
    ground: vk.DeviceAddress,
    /// By step.
    patch_counts: [patches_.step_count]u32,
    /// The same of those seen from below, which come after them.
    under_counts: [patches_.step_count]u32,
    /// Of all of them.
    rim_count: u32,
    /// Of tunnels, those near and far.
    tunnel_counts: [2]u32,
};

pub fn deinit(pass: *LooseGroundPass, context: *const Context, allocator: *GpuAllocator) void {
    if (pass.indices) |*indices| indices.deinit(context, allocator);
}

/// Makes what every ground is drawn with. Call before the first is shown.
pub fn ready(pass: *LooseGroundPass, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads) (GpuBuffer.Error || std.mem.Allocator.Error)!void {
    if (pass.indices != null) return;
    var buffer: GpuBuffer = try .initFor(context, allocator, (index_count + rim_index_count + tunnel_corners + tunnel_far_corners + under_index_count) * @sizeOf(u16), .device_local, .{ .index_buffer = true }, "loose ground indices");
    errdefer buffer.deinit(context, allocator);
    const indices = patchIndices() ++ rimIndices() ++ tunnelIndices(tunnel_corners, &nearRings(), 1) ++ tunnelIndices(tunnel_far_corners, &far_rings, 2) ++ underIndices();
    try uploads.write(buffer.handle, 0, std.mem.sliceAsBytes(&indices));
    pass.indices = buffer;
}

/// Those of each step, one after the other.
fn patchIndices() [index_count]u16 {
    @setEvalBranchQuota(10000);
    const side = patches_.quads + 3;
    var indices: [index_count]u16 = undefined;
    var at: usize = 0;
    for (0..patches_.step_count) |i| {
        const across = (@as(usize, patches_.quads) >> @intCast(i)) + 2;
        for (0..across) |z| for (0..across) |x| {
            const low = [2]usize{ cornerAt(x, i, across), cornerAt(z, i, across) };
            const high = [2]usize{ cornerAt(x + 1, i, across), cornerAt(z + 1, i, across) };
            const quad = [_]usize{
                low[1] * side + low[0],  high[1] * side + low[0], low[1] * side + high[0],
                low[1] * side + high[0], high[1] * side + low[0], high[1] * side + high[0],
            };
            for (quad) |corner| {
                indices[at] = @intCast(corner);
                at += 1;
            }
        };
    }
    return indices;
}

/// Those of each step without its strip, facing down.
fn underIndices() [under_index_count]u16 {
    @setEvalBranchQuota(10000);
    const side = patches_.quads + 3;
    var indices: [under_index_count]u16 = undefined;
    var at: usize = 0;
    for (0..patches_.step_count) |i| {
        const step = @as(usize, 1) << @intCast(i);
        for (0..patches_.quads / step) |z| for (0..patches_.quads / step) |x| {
            const first = under_first + (z * step + 1) * side + x * step + 1;
            const quad = [_]usize{ first, first + step, first + step * side, first + step, first + step * side + step, first + step * side };
            for (quad) |corner| {
                indices[at] = @intCast(corner);
                at += 1;
            }
        };
    }
    return indices;
}

/// Of the strips of both triangles of a square, facing out.
fn rimIndices() [rim_index_count]u16 {
    @setEvalBranchQuota(10000);
    var indices: [rim_index_count]u16 = undefined;
    var at: usize = 0;
    for (0..2) |strip| for (0..rim_along - 1) |column| for (0..rim_down - 1) |row| {
        const upper = rim_first + (strip * rim_along + column) * rim_down + row;
        const beside = upper + rim_down;
        for ([_]usize{ upper, beside, upper + 1, upper + 1, beside, beside + 1 }) |corner| {
            indices[at] = @intCast(corner);
            at += 1;
        }
    };
    return indices;
}

fn nearRings() [tunnel_rings]usize {
    var rings: [tunnel_rings]usize = undefined;
    for (&rings, 0..) |*ring, i| ring.* = i;
    return rings;
}

/// Of a tunnel's wall with these `rings` and every `step`th corner round them. Its triangles face inward.
fn tunnelIndices(comptime count: usize, rings: []const usize, step: usize) [count]u16 {
    @setEvalBranchQuota(10000);
    var indices: [count]u16 = undefined;
    var at: usize = 0;
    for (rings[0 .. rings.len - 1], rings[1..]) |ring, after| for (0..tunnel_around / step) |i| {
        const own = tunnel_first + ring * tunnel_around;
        const other = tunnel_first + after * tunnel_around;
        const first = i * step;
        const next = (first + step) % tunnel_around;
        for ([_]usize{ own + first, own + next, other + first, other + first, own + next, other + next }) |corner| {
            indices[at] = @intCast(corner);
            at += 1;
        }
    };
    return indices;
}

/// The `i`th corner along a side, of those with one more hanging down at each end.
fn cornerAt(i: usize, step_index: usize, across: usize) usize {
    if (i == 0) return 0;
    if (i == across) return patches_.quads + 2;
    return ((i - 1) << @intCast(step_index)) + 1;
}

/// What a scene seen from `eye` through `frustum` draws, written for this
/// frame; null for nothing.
pub fn prepare(pass: *LooseGroundPass, arena: *FrameArena, sim: *LooseGroundSim, tunnels: []const LooseGround.Tunnel, frustum: Frustum, eye: Vec3) FrameArena.Error!?Prepared {
    var ground = sim.gpuGround() orelse return null;
    if (pass.indices == null) return null;
    const plan = &sim.plan.?;
    try plan.patches.select(&sim.ground.?, sim.state.depth, &plan.tiles, frustum, eye);
    var counts: [patches_.step_count]u32 = undefined;
    var total: usize = 0;
    for (&counts, &plan.patches.by_step) |*count, *list| {
        count.* = @intCast(list.items.len);
        total += list.items.len;
    }
    if (total == 0) return null;
    var under_counts: [patches_.step_count]u32 = undefined;
    for (&under_counts, &plan.patches.under) |*count, *list| {
        count.* = @intCast(list.items.len);
        total += list.items.len;
    }
    const piece = try arena.alloc(total * @sizeOf(patches_.Patch));
    ground.patches = piece.address;
    var at: usize = 0;
    for (plan.patches.by_step ++ plan.patches.under) |list| {
        const bytes = std.mem.sliceAsBytes(list.items);
        @memcpy(piece.bytes[at..][0..bytes.len], bytes);
        at += bytes.len;
    }
    var rim_count: usize = 0;
    for (&plan.patches.rims) |*list| rim_count += list.items.len;
    if (rim_count > 0) {
        const rims = try arena.alloc(rim_count * @sizeOf(patches_.Rim));
        ground.rims = rims.address;
        const all: []patches_.Rim = @alignCast(std.mem.bytesAsSlice(patches_.Rim, rims.bytes));
        var first_patch: u25 = 0;
        var next: usize = 0;
        for (&plan.patches.rims, counts) |*list, count| {
            for (list.items) |rim| {
                all[next] = .{ .x = rim.x, .z = rim.z, .by_other = rim.by_other, .patch = first_patch + rim.patch };
                next += 1;
            }
            first_patch += @intCast(count);
        }
    }
    if (plan.patches.slots.items.len > 0) {
        ground.slots = (try arena.write(std.mem.sliceAsBytes(plan.patches.slots.items))).address;
        ground.slots_by_sheet = (try arena.write(std.mem.sliceAsBytes(plan.patches.slots_by_sheet.items))).address;
        const by_tile = try arena.alloc(plan.tiles.tiles.len * @sizeOf(f32));
        plan.tiles.writeLaid(@alignCast(std.mem.bytesAsSlice(f32, by_tile.bytes)));
        ground.laid_by_tile = by_tile.address;
    }
    const cut = &plan.tunnels;
    try cut.update(&sim.ground.?, sim.state.depth, tunnels);
    const pieces = try arena.alloc(@max(cut.pieces.items.len, 1) * @sizeOf(tunnels_.Piece));
    const seen = cut.select(frustum, eye, @alignCast(std.mem.bytesAsSlice(tunnels_.Piece, pieces.bytes[0 .. cut.pieces.items.len * @sizeOf(tunnels_.Piece)])));
    if (cut.pieces.items.len > 0) {
        ground.tunnels = (try arena.write(std.mem.sliceAsBytes(cut.tunnels.items))).address;
        ground.tunnel_pieces = pieces.address;
        ground.tunnel_starts = (try arena.write(std.mem.asBytes(&cut.starts))).address;
        ground.tunnels_near = (try arena.write(std.mem.sliceAsBytes(cut.near.items))).address;
    }
    return .{ .ground = (try arena.write(std.mem.asBytes(&ground))).address, .patch_counts = counts, .under_counts = under_counts, .rim_count = @intCast(rim_count), .tunnel_counts = .{ seen.near, @intCast(seen.all.len - seen.near) } };
}

/// Has what draws `draw` compiled in the background, so that it is there once the ground is.
pub fn warmUp(surfaces: SurfaceDrawing, draw: *const LooseGround.Draw, shades: bool) SurfaceDrawing.Error!void {
    _ = try surfaces.looseGroundPipeline(draw.material, shades);
}

/// Records it into the scene at `scene`, with the viewport and scissor
/// already set. Nothing until its shader is compiled.
pub fn record(pass: *LooseGroundPass, surfaces: SurfaceDrawing, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, prepared: *const Prepared, draw: *const LooseGround.Draw, shades: bool, scene: vk.DeviceAddress) SurfaceDrawing.Error!void {
    const pipeline = try surfaces.looseGroundPipeline(draw.material, shades) orelse {
        if (draw.material.shader == null and !pass.warned) {
            log.warn(.render, "loose ground's material has no shader; not drawing it (logged once)", .{});
            pass.warned = true;
        }
        return;
    };
    var stale = false;
    const constants: WorldPass.DrawConstants = .{
        .material = .init(draw.material, textures, &stale),
        .vertices = prepared.ground,
        .scene = scene,
        .shader_data = try surfaces.data(draw.material, &stale),
        .sections = try surfaces.sections(draw.material, &stale),
        // The ground has its own.
        .lightmap = 0,
        .sky_lightmaps = 0,
    };
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{textures.set}, null);
    vkd.cmdBindIndexBuffer(command_buffer, pass.indices.?.handle, 0, .uint16);
    vkd.cmdSetCullMode(command_buffer, .{ .back = true });
    vkd.cmdPushConstants(command_buffer, pipeline.layout, WorldPass.push_constant_stages, 0, @sizeOf(WorldPass.DrawConstants), &constants);
    var first_index: u32 = 0;
    var first_patch: u32 = 0;
    for (prepared.patch_counts, 0..) |count, i| {
        if (count > 0) vkd.cmdDrawIndexed(command_buffer, indexCount(i), count, first_index, 0, first_patch);
        first_index += indexCount(i);
        first_patch += count;
    }
    var first_under: u32 = index_count + rim_index_count + tunnel_corners + tunnel_far_corners;
    for (prepared.under_counts, 0..) |count, i| {
        if (count > 0) vkd.cmdDrawIndexed(command_buffer, underCount(i), count, first_under, 0, first_patch);
        first_under += underCount(i);
        first_patch += count;
    }
    if (prepared.rim_count > 0) {
        // Their backs are seen through holes in them.
        vkd.cmdSetCullMode(command_buffer, .{});
        vkd.cmdDrawIndexed(command_buffer, rim_index_count, prepared.rim_count, index_count, 0, 0);
        vkd.cmdSetCullMode(command_buffer, .{ .back = true });
    }
    const near, const far = prepared.tunnel_counts;
    if (near > 0) vkd.cmdDrawIndexed(command_buffer, tunnel_corners, near, index_count + rim_index_count, 0, 0);
    if (far > 0) vkd.cmdDrawIndexed(command_buffer, tunnel_far_corners, far, index_count + rim_index_count + tunnel_corners, 0, near);
}

test "a patch's triangles all face up, as the world's do, and cover it once whichever its step" {
    const indices = patchIndices();
    const side = patches_.quads + 3;
    var at: usize = 0;
    for (0..patches_.step_count) |step| {
        var area: i32 = 0;
        for (0..indexCount(step) / 3) |_| {
            var corners: [3][2]i32 = undefined;
            for (&corners, indices[at..][0..3]) |*corner, index| corner.* = .{ index % side, index / side };
            at += 3;
            const b = [2]i32{ corners[1][0] - corners[0][0], corners[1][1] - corners[0][1] };
            const c = [2]i32{ corners[2][0] - corners[0][0], corners[2][1] - corners[0][1] };
            // The y of (b - a) x (c - a).
            const double = b[1] * c[0] - b[0] * c[1];
            try std.testing.expect(double > 0);
            area += double;
        }
        try std.testing.expectEqual(2 * (side - 1) * (side - 1), area);
    }
}

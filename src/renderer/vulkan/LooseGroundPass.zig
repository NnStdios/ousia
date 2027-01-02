//! Draws loose ground: the pieces of its closed mesh (`LooseGroundSkin`), whose corners
//! `shaders/loose_ground_draw.slang` puts where it lies, and the walls of tunnels through it, shaded by the game's surface shader.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const BufferUploads = @import("BufferUploads.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const HiddenPass = @import("HiddenPass.zig");
const LooseGroundSim = @import("LooseGroundSim.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Pipeline = @import("Pipeline.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const WorldPass = @import("WorldPass.zig");
const Frustum = @import("../Frustum.zig");
const LooseGround = @import("../LooseGround.zig");
const LooseGroundSkin = @import("../LooseGroundSkin.zig");
const LooseGroundPieces = @import("../LooseGroundPieces.zig");
const tunnels_ = @import("../LooseGroundTunnels.zig").LooseGroundTunnels;

const Vec3 = core.math.Vec3;
const log = core.log;

/// Free with `deinit` once the GPU is done with it. Main thread only.
pub const LooseGroundPass = @This();

/// Of a stretch of a tunnel's wall: its rings, and the corners round each. Must match the same in
/// `shaders/loose_ground_draw.slang`.
const tunnel_rings = 28;
const tunnel_around = 14;
const tunnel_corners = (tunnel_rings - 1) * tunnel_around * 6;
/// The same of far ones, of which only these rings are drawn, with every second corner.
const far_rings = [_]usize{ 0, 11, 22, 25, 27 };
const tunnel_far_corners = (far_rings.len - 1) * tunnel_around / 2 * 6;

/// The rows of corners round an edge of a `LooseGroundSkin`. Must match `skin_rows` in `shaders/loose_ground_draw.slang`.
const skin_rows = 16;
/// Which of them are drawn, by how coarse the rest is: they slide together as corners do. Must match `skinRowAt` there.
const skin_rows_drawn = [_][]const usize{ &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, &.{ 0, 2, 4, 6, 8, 10, 12, 14, 15 }, &.{ 0, 4, 8, 12, 14, 15 }, &.{ 0, 15 } };
/// Of those, the one for seams, which hang straight down.
const seam_rows = skin_rows_drawn.len - 1;
const skin_index_count = count: {
    var count = 0;
    for (0..skin_rows_drawn.len) |i| count += skinIndexCount(i);
    break :count count;
};

fn skinIndexCount(which: usize) u32 {
    return @intCast(LooseGroundSkin.run_quads * (skin_rows_drawn[which].len - 1) * 6);
}

/// Of `skin_rows_drawn`.
fn skinRowsAt(level: u3) usize {
    return @min(level -| 1, seam_rows - 1);
}

/// Where those of `skin_rows_drawn` start among the indices.
fn firstSkinIndex(which: usize) u32 {
    var first: u32 = tunnel_corners + tunnel_far_corners;
    for (0..which) |i| first += skinIndexCount(i);
    return first;
}

/// From these on they are numbers of the skin's own vertices, and of those rows. Must match the same there.
const skin_top_first = 1 << 24;
const skin_edge_first = 1 << 25;
/// Those that read what is pushed where triangles are divided into finer ones.
pub const finer_stages: vk.ShaderStageFlags = .{ .vertex = true, .tessellation_control = true, .tessellation_evaluation = true, .fragment = true };

/// Of tunnels and of the rows round edges, made with the first ground.
indices: ?GpuBuffer = null,
/// Reused for those of a scene.
draws: std.EnumArray(Part, std.ArrayList(HiddenPass.Draw)) = .initFill(.empty),
boxes: std.ArrayList(HiddenPass.Box) = .empty,
warned: bool = false,
/// Whether triangles can be divided into finer ones.
has_finer: bool = false,

/// What a scene draws of it.
pub const Prepared = struct {
    /// A `LooseGroundSim.GpuGround`.
    ground: vk.DeviceAddress,
    /// Of tunnels, those near and far.
    tunnel_counts: [2]u32,
    draws: std.EnumArray(Part, Range),
    /// What of them may be hidden.
    asked: HiddenPass.Asked,
    /// Where they are drawn from.
    place: HiddenPass.Place,

    fn drawPart(prepared: *const Prepared, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, part: Part) void {
        const range = prepared.draws.get(part);
        const stride = @sizeOf(HiddenPass.Draw);
        if (range.count > 0) vkd.cmdDrawIndexedIndirect(command_buffer, prepared.place.buffer, prepared.place.offset + @as(u64, range.first) * stride, range.count, stride);
    }
};

/// What of its pieces is drawn alike.
const Part = enum {
    /// What goes round their edges.
    edges,
    /// The same of those whose backs are seen, through holes in them.
    opened_edges,
    /// The tops from below.
    undersides,
    tops,
    /// Those with triangles divided into finer ones.
    finer_tops,
    /// What hides the cracks between one and those next to it.
    seams,

    fn has(part: Part, seen: LooseGroundPieces.Seen) bool {
        return switch (part) {
            .edges => !seen.is_opened,
            .opened_edges => seen.is_opened,
            .undersides => seen.is_over,
            .tops => !seen.is_finer,
            .finer_tops => seen.is_finer,
            .seams => true,
        };
    }

    /// Of `piece`, seen as `seen`.
    fn command(part: Part, piece: *const LooseGroundSkin.Piece, seen: LooseGroundPieces.Seen) vk.DrawIndexedIndirectCommand {
        const level = &piece.levels[seen.level];
        const pressed: u32 = if (seen.is_pressed) LooseGroundSkin.pressed_instance else 0;
        const rows = skinRowsAt(seen.level);
        return switch (part) {
            .edges, .opened_edges => .{ .index_count = skinIndexCount(rows), .instance_count = level.edgeCount(), .first_index = firstSkinIndex(rows), .vertex_offset = skin_edge_first, .first_instance = level.first_run + pressed },
            .seams => .{ .index_count = skinIndexCount(seam_rows), .instance_count = level.seam_count, .first_index = comptime firstSkinIndex(seam_rows), .vertex_offset = skin_edge_first, .first_instance = level.first_run + level.edgeCount() + pressed },
            // What its corners slide onto is counted from the first of the piece.
            .undersides, .tops, .finer_tops => .{
                .index_count = level.index_count,
                .instance_count = 1,
                .first_index = level.first_index,
                .vertex_offset = @intCast(skin_top_first + piece.first_vertex),
                .first_instance = piece.first_vertex + pressed + @as(u32, if (part == .undersides) LooseGroundSkin.under_instance else 0),
            },
        };
    }
};

/// Some of a scene's draws, one after another.
const Range = struct { first: u32, count: u32 };

/// `gpa` is that of `prepare`.
pub fn deinit(pass: *LooseGroundPass, gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) void {
    for (&pass.draws.values) |*draws| draws.deinit(gpa);
    pass.boxes.deinit(gpa);
    if (pass.indices) |*indices| indices.deinit(context, allocator);
}

/// Makes what every ground is drawn with. Call before the first is shown.
pub fn ready(pass: *LooseGroundPass, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads) (GpuBuffer.Error || std.mem.Allocator.Error)!void {
    if (pass.indices != null) return;
    pass.has_finer = context.device.tessellation;
    var buffer: GpuBuffer = try .initFor(context, allocator, (tunnel_corners + tunnel_far_corners + skin_index_count) * @sizeOf(u16), .device_local, .{ .index_buffer = true }, "loose ground indices");
    errdefer buffer.deinit(context, allocator);
    const indices = tunnelIndices(tunnel_corners, &nearRings(), 1) ++ tunnelIndices(tunnel_far_corners, &far_rings, 2) ++ skinIndices();
    try uploads.write(buffer.handle, 0, std.mem.sliceAsBytes(&indices));
    pass.indices = buffer;
}

/// Of the rows along one run of a skin's edge, facing out, for each of `skin_rows_drawn`.
fn skinIndices() [skin_index_count]u16 {
    @setEvalBranchQuota(10000);
    var indices: [skin_index_count]u16 = undefined;
    var at: usize = 0;
    for (skin_rows_drawn) |rows| for (0..LooseGroundSkin.run_quads) |column| for (rows[0 .. rows.len - 1], rows[1..]) |row, next| {
        const upper = column * skin_rows + row;
        const lower = column * skin_rows + next;
        for ([_]usize{ upper, lower, upper + skin_rows, lower, lower + skin_rows, upper + skin_rows }) |corner| {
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
        const own = ring * tunnel_around;
        const other = after * tunnel_around;
        const first = i * step;
        const next = (first + step) % tunnel_around;
        for ([_]usize{ own + first, own + next, other + first, other + first, own + next, other + next }) |corner| {
            indices[at] = @intCast(corner);
            at += 1;
        }
    };
    return indices;
}

/// What a scene seen from `eye` through `frustum` draws, written for this
/// frame; null for nothing.
pub fn prepare(pass: *LooseGroundPass, gpa: std.mem.Allocator, arena: *FrameArena, sim: *LooseGroundSim, tunnels: []const LooseGround.Tunnel, frustum: Frustum, eye: Vec3) (FrameArena.Error || std.mem.Allocator.Error)!?Prepared {
    var ground = sim.gpuGround() orelse return null;
    if (pass.indices == null) return null;
    const skin = if (sim.skin) |*skin| skin else return null;
    const plan = &sim.plan.?;
    const pieces = &plan.pieces;
    const cut = &plan.tunnels;
    try cut.update(&sim.ground.?, sim.state.depth, tunnels);
    try pieces.select(skin.pieces, skin.by_sheet, sim.ground.?.fine_parts, sim.state.depth, &plan.tiles, cut.is_opened.items, frustum, eye);
    if (pieces.seen.items.len == 0) return null;
    try pass.listDraws(gpa, skin.pieces, pieces.seen.items, sim.state.depth);
    const boxes = try arena.write(std.mem.sliceAsBytes(pass.boxes.items));
    var ranges: std.EnumArray(Part, Range) = undefined;
    var draw_count: u32 = 0;
    for (&ranges.values, &pass.draws.values) |*range, *own| {
        range.* = .{ .first = draw_count, .count = @intCast(own.items.len) };
        draw_count += range.count;
    }
    const draws = try arena.alloc(draw_count * @sizeOf(HiddenPass.Draw));
    for (&ranges.values, &pass.draws.values) |range, *own| {
        @memcpy(draws.bytes[range.first * @sizeOf(HiddenPass.Draw) ..][0 .. own.items.len * @sizeOf(HiddenPass.Draw)], std.mem.sliceAsBytes(own.items));
    }
    if (pieces.slots.items.len > 0) {
        ground.slots = (try arena.write(std.mem.sliceAsBytes(pieces.slots.items))).address;
        ground.slots_by_sheet = (try arena.write(std.mem.sliceAsBytes(pieces.slots_by_sheet.items))).address;
    }
    const stretches = try arena.alloc(@max(cut.pieces.items.len, 1) * @sizeOf(tunnels_.Piece));
    const seen = cut.select(frustum, eye, @alignCast(std.mem.bytesAsSlice(tunnels_.Piece, stretches.bytes[0 .. cut.pieces.items.len * @sizeOf(tunnels_.Piece)])));
    if (cut.pieces.items.len > 0) {
        ground.tunnels = (try arena.write(std.mem.sliceAsBytes(cut.tunnels.items))).address;
        ground.tunnel_pieces = stretches.address;
        ground.tunnel_starts = (try arena.write(std.mem.asBytes(&cut.starts))).address;
        ground.tunnels_near = (try arena.write(std.mem.sliceAsBytes(cut.near.items))).address;
    }
    return .{ .ground = (try arena.write(std.mem.asBytes(&ground))).address, .tunnel_counts = .{ seen.near, @intCast(seen.all.len - seen.near) }, .draws = ranges, .asked = .{ .boxes = boxes.address, .draws = draws.address, .draw_count = draw_count }, .place = .{ .buffer = draws.buffer, .offset = draws.offset } };
}

/// Fills `draws` and `boxes` with those of `seen`.
fn listDraws(pass: *LooseGroundPass, gpa: std.mem.Allocator, pieces: []const LooseGroundSkin.Piece, seen: []const LooseGroundPieces.Seen, depth: f32) std.mem.Allocator.Error!void {
    pass.boxes.clearRetainingCapacity();
    try pass.boxes.ensureTotalCapacity(gpa, seen.len);
    for (&pass.draws.values) |*draws| {
        draws.clearRetainingCapacity();
        try draws.ensureTotalCapacity(gpa, seen.len);
    }
    for (seen, 0..) |own, box| {
        const piece = &pieces[own.piece];
        pass.boxes.appendAssumeCapacity(.of(LooseGroundPieces.boxAt(piece, depth)));
        for (std.enums.values(Part)) |part| {
            if (!part.has(own)) continue;
            const command = part.command(piece, own);
            if (command.instance_count > 0) pass.draws.getPtr(part).appendAssumeCapacity(.{ .command = command, .box = @intCast(box) });
        }
    }
}

/// Has what draws `draw` compiled in the background, so that it is there once the ground is.
pub fn warmUp(pass: *const LooseGroundPass, surfaces: SurfaceDrawing, draw: *const LooseGround.Draw, shades: bool) SurfaceDrawing.Error!void {
    _ = try surfaces.looseGroundPipeline(draw.material, shades, .plain);
    if (pass.has_finer) _ = try surfaces.looseGroundPipeline(draw.material, shades, .finer);
}

/// Records it into the scene at `scene`, with the viewport and scissor
/// already set. Nothing until its shader is compiled.
pub fn record(pass: *LooseGroundPass, sim: *const LooseGroundSim, surfaces: SurfaceDrawing, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, prepared: *const Prepared, draw: *const LooseGround.Draw, shades: bool, scene: vk.DeviceAddress) SurfaceDrawing.Error!void {
    const pipeline = try surfaces.looseGroundPipeline(draw.material, shades, .plain) orelse {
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
    const skin = if (sim.skin) |*skin| skin else return;
    const plain: Binding = .{ .pipeline = pipeline, .stages = WorldPass.push_constant_stages, .textures = textures, .constants = &constants };
    plain.bind(vkd, command_buffer);
    vkd.cmdBindIndexBuffer(command_buffer, pass.indices.?.handle, 0, .uint16);
    vkd.cmdSetCullMode(command_buffer, .{ .back = true });
    const near, const far = prepared.tunnel_counts;
    if (near > 0) vkd.cmdDrawIndexed(command_buffer, tunnel_corners, near, 0, 0, 0);
    if (far > 0) vkd.cmdDrawIndexed(command_buffer, tunnel_far_corners, far, tunnel_corners, 0, near);
    prepared.drawPart(vkd, command_buffer, .edges);
    vkd.cmdSetCullMode(command_buffer, .{});
    prepared.drawPart(vkd, command_buffer, .opened_edges);
    vkd.cmdBindIndexBuffer(command_buffer, skin.indices.handle, 0, .uint16);
    vkd.cmdSetCullMode(command_buffer, .{ .front = true });
    prepared.drawPart(vkd, command_buffer, .undersides);
    vkd.cmdSetCullMode(command_buffer, .{ .back = true });
    prepared.drawPart(vkd, command_buffer, .tops);
    if (prepared.draws.get(.finer_tops).count > 0) {
        const finer = if (pass.has_finer) try surfaces.looseGroundPipeline(draw.material, shades, .finer) else null;
        if (finer) |finer_pipeline| {
            const binding: Binding = .{ .pipeline = finer_pipeline, .stages = finer_stages, .textures = textures, .constants = &constants };
            binding.bind(vkd, command_buffer);
        }
        prepared.drawPart(vkd, command_buffer, .finer_tops);
        if (finer != null) plain.bind(vkd, command_buffer);
    }
    // Last, as the tops hide nearly all of them: measured 9% faster than before those.
    vkd.cmdBindIndexBuffer(command_buffer, pass.indices.?.handle, 0, .uint16);
    prepared.drawPart(vkd, command_buffer, .seams);
}

/// One of the pipelines with all it reads.
const Binding = struct {
    pipeline: Pipeline,
    stages: vk.ShaderStageFlags,
    textures: *const Textures,
    constants: *const WorldPass.DrawConstants,

    fn bind(binding: *const Binding, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
        vkd.cmdBindPipeline(command_buffer, .graphics, binding.pipeline.handle);
        vkd.cmdBindDescriptorSets(command_buffer, .graphics, binding.pipeline.layout, 0, &.{binding.textures.set}, null);
        vkd.cmdPushConstants(command_buffer, binding.pipeline.layout, binding.stages, 0, @sizeOf(WorldPass.DrawConstants), binding.constants);
    }
};

//! Leaves out the draws that something solid hides: from a depth holding that alone, `shaders/hidden.slang` takes the
//! farthest of each tile of the screen, and keeps those draws without an instance whose boxes lie behind. As it is
//! the depth of the same frame, nothing shows up late.

const std = @import("std");
const vk = @import("vulkan");
const core = @import("core");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const ComputePipeline = @import("ComputePipeline.zig");
const ComputePrograms = @import("ComputePrograms.zig").ComputePrograms;
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const Retired = @import("Retired.zig").Retired;
const Textures = @import("Textures.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;

/// Owns what it makes; free with `deinit` once the GPU is done with it. Main thread only.
pub const HiddenPass = @This();

pub const Error = GpuBuffer.Error || FrameArena.Error || ComputePipeline.Error;

/// Pixels of the smallest tiles, each way. Must match `tile_size` in `shaders/hidden.slang`.
const tile_size = 8;
/// How often tiles are made, each time twice as large. Must match the same there.
const levels = 6;

/// A world-space box round all a draw may show.
pub const Box = extern struct {
    min: [3]f32,
    padding0: f32 = 0,
    max: [3]f32,
    padding1: f32 = 0,

    pub fn of(box: Aabb) Box {
        return .{ .min = .{ box.min.x, box.min.y, box.min.z }, .max = .{ box.max.x, box.max.y, box.max.z } };
    }
};

/// One of a `cmdDrawIndexedIndirect` with this as its stride.
pub const Draw = extern struct {
    command: vk.DrawIndexedIndirectCommand,
    /// Among the boxes.
    box: u32,
};

/// Draws that may be hidden, in the frame's memory.
pub const Asked = struct {
    /// Of `Box`.
    boxes: vk.DeviceAddress,
    /// Of `Draw`.
    draws: vk.DeviceAddress,
    draw_count: u32,
};

/// Where draws are drawn from.
pub const Place = struct {
    buffer: vk.Buffer,
    offset: u64,
};

/// The depth of what may hide them, which shaders can read.
pub const Hider = struct {
    /// Among the bindless textures.
    depth: u32,
    extent: vk.Extent2D,
    view_projection: Mat4,
    /// What the depth was drawn through.
    viewport: vk.Viewport,
};

/// Must match `HiddenView` in `shaders/hidden.slang`.
const View = extern struct {
    view_projection: Mat4,
    pixel_scale: [2]f32,
    pixel_offset: [2]f32,
    depth_scale: f32,
    width: u32,
    height: u32,
    padding: u32 = 0,
    boxes: vk.DeviceAddress,
    draws: vk.DeviceAddress,
    kept: vk.DeviceAddress,
    tiles: vk.DeviceAddress,
};

/// Must match `HiddenConstants` in `shaders/hidden.slang`.
const Constants = extern struct {
    view: vk.DeviceAddress,
    depth: u32,
    level: u32 = 0,
    draw_count: u32,
    padding: u32 = 0,
};

const Entry = enum { reduce, halve, @"test" };

/// How many tiles or draws one group of the shader takes, each way.
const tiles_per_group = 8;
const draws_per_group = 64;

gpa: std.mem.Allocator,
programs: ComputePrograms(Entry, Constants) = .{ .spirv = &shaders.hidden, .name = "hidden draws" },
/// The n-th is of the n-th `record` of a frame.
buffers: std.ArrayList(GpuBuffer) = .empty,
sizes: std.ArrayList(u64) = .empty,
used: usize = 0,
retired: Retired(GpuBuffer) = .{},

pub fn init(gpa: std.mem.Allocator) HiddenPass {
    return .{ .gpa = gpa };
}

pub fn deinit(pass: *HiddenPass, context: *const Context, allocator: *GpuAllocator) void {
    pass.programs.deinit(&context.device);
    for (pass.buffers.items) |*buffer| buffer.deinit(context, allocator);
    pass.buffers.deinit(pass.gpa);
    pass.sizes.deinit(pass.gpa);
    pass.retired.deinit(pass.gpa, context, allocator);
}

/// Begins a frame, `submitted` frames in, freeing what none in flight uses any more.
pub fn begin(pass: *HiddenPass, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    pass.used = 0;
    pass.retired.collect(context, allocator, submitted);
}

/// Whether `record` can be called, its shaders being compiled in the background by the first of these. `textures` must
/// stay where they are.
pub fn isReady(pass: *HiddenPass, builder: PipelineVariants.Builder, textures: *const Textures) ComputePipeline.Error!bool {
    pass.programs.set_layouts = (&textures.set_layout)[0..1];
    return pass.programs.readyLater(builder);
}

/// What `record` works with.
pub const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    context: *const Context,
    allocator: *GpuAllocator,
    arena: *FrameArena,
    textures: *const Textures,
    submitted: u64,
};

/// Finds which of `asked` lie behind `hider`, whose depth compute shaders must be ready to read, and where they are to be drawn from.
pub fn record(pass: *HiddenPass, r: Recording, hider: Hider, asked: Asked) Error!Place {
    const tile_bytes = tileCount(hider.extent, levels) * @sizeOf(f32);
    const kept_offset = std.mem.alignForward(u64, tile_bytes, 16);
    const buffer = try pass.bufferOf(r, kept_offset + @as(u64, asked.draw_count) * @sizeOf(Draw));
    const viewport = hider.viewport;
    const view: View = .{
        .view_projection = hider.view_projection,
        .pixel_scale = .{ viewport.width / 2, viewport.height / 2 },
        .pixel_offset = .{ viewport.x + viewport.width / 2, viewport.y + viewport.height / 2 },
        .depth_scale = viewport.max_depth,
        .width = hider.extent.width,
        .height = hider.extent.height,
        .boxes = asked.boxes,
        .draws = asked.draws,
        .kept = buffer.address + kept_offset,
        .tiles = buffer.address,
    };
    var constants: Constants = .{ .view = (try r.arena.write(std.mem.asBytes(&view))).address, .depth = hider.depth, .draw_count = asked.draw_count };
    // The last frame may still draw from it.
    barrier.memory(r.vkd, r.command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true, .draw_indirect = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true },
    });
    const sets = [_]vk.DescriptorSet{r.textures.set};
    for (0..levels) |level| {
        constants.level = @intCast(level);
        const tiles = tilesAt(hider.extent, @intCast(level));
        pass.programs.dispatchOver(r.vkd, r.command_buffer, if (level == 0) .reduce else .halve, &sets, &constants, .{ groups(tiles[0], tiles_per_group), groups(tiles[1], tiles_per_group) });
        barrier.betweenComputes(r.vkd, r.command_buffer);
    }
    pass.programs.dispatchOver(r.vkd, r.command_buffer, .@"test", &sets, &constants, .{ groups(asked.draw_count, draws_per_group), 1 });
    barrier.betweenComputes(r.vkd, r.command_buffer);
    return .{ .buffer = buffer.handle, .offset = kept_offset };
}

/// The next of this frame's buffers, holding at least `size` bytes.
fn bufferOf(pass: *HiddenPass, r: Recording, size: u64) Error!*const GpuBuffer {
    const index = pass.used;
    pass.used += 1;
    if (index == pass.buffers.items.len) {
        try pass.buffers.ensureUnusedCapacity(pass.gpa, 1);
        try pass.sizes.ensureUnusedCapacity(pass.gpa, 1);
        pass.buffers.appendAssumeCapacity(try .init(r.context, r.allocator, size, .device_local, "hidden draws"));
        pass.sizes.appendAssumeCapacity(size);
    } else if (pass.sizes.items[index] < size) {
        try pass.retired.reserve(pass.gpa, 1);
        const larger = @max(size, pass.sizes.items[index] * 2);
        const buffer: GpuBuffer = try .init(r.context, r.allocator, larger, .device_local, "hidden draws");
        pass.retired.add(pass.buffers.items[index], r.submitted);
        pass.buffers.items[index] = buffer;
        pass.sizes.items[index] = larger;
    }
    return &pass.buffers.items[index];
}

fn groups(count: u32, per_group: u32) u32 {
    return (count + per_group - 1) / per_group;
}

/// How many tiles of `level` an image takes, along x and y.
fn tilesAt(extent: vk.Extent2D, level: u5) [2]u32 {
    const size = @as(u32, tile_size) << level;
    return .{ groups(extent.width, size), groups(extent.height, size) };
}

/// How many its first `count` levels have.
fn tileCount(extent: vk.Extent2D, count: u5) u64 {
    var total: u64 = 0;
    for (0..count) |level| {
        const tiles = tilesAt(extent, @intCast(level));
        total += @as(u64, tiles[0]) * tiles[1];
    }
    return total;
}

comptime {
    std.debug.assert(@sizeOf(Box) == 32);
    std.debug.assert(@sizeOf(Draw) == 24 and @offsetOf(Draw, "box") == @sizeOf(vk.DrawIndexedIndirectCommand));
    std.debug.assert(@offsetOf(View, "pixel_scale") == 64 and @offsetOf(View, "boxes") == 96);
}

test "tiles cover an image whose size is none of theirs" {
    const extent: vk.Extent2D = .{ .width = 2560, .height = 1441 };
    try std.testing.expectEqual([2]u32{ 320, 181 }, tilesAt(extent, 0));
    try std.testing.expectEqual([2]u32{ 10, 6 }, tilesAt(extent, 5));
    try std.testing.expectEqual(320 * 181 + 160 * 91, tileCount(extent, 2));
}

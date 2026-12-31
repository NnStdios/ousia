//! Which particles each scene shows, in the order it draws them: each
//! frame, `shaders/particle_view.slang` picks those the camera sees and puts
//! each in its gap between the scene's transparent surfaces, or in that of
//! the group of them it crosses (`particle_order`), then `ParticleSort` sorts every gap far to near. A
//! scene no living burst can be seen in records nothing.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const ComputePrograms = @import("ComputePrograms.zig").ComputePrograms;
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const GpuTimers = @import("GpuTimers.zig");
const particle_order = @import("particle_order.zig");
const ParticlePool = @import("ParticlePool.zig");
const ParticleSort = @import("ParticleSort.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const RetiredBuffers = @import("Retired.zig").Retired(GpuBuffer);
const transparent_order = @import("transparent_order.zig");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const ParticleBursts = @import("../ParticleBursts.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;

/// Owns its buffers and pipelines; free with `deinit` once the GPU is done
/// with them. Main thread only.
pub const ParticleView = @This();

pub const Error = ParticleSort.Error || FrameArena.Error;

/// The most gaps: one before each boundary, one nearer than all, and one
/// in each group particles cross.
const gaps_max = particle_order.boundaries_max + 1 + particle_order.crossed_max;

/// Must match `Viewpoint` in `shaders/particle_view.slang`.
const Viewpoint = extern struct {
    planes: [5][4]f32,
    depth: [4]f32,
    clip_x: [4]f32,
    clip_y: [4]f32,
    clip_scale: [2]f32,
    boundary_count: u32,
    crossing_count: u32,
    boundaries: vk.DeviceAddress,
    crossings: vk.DeviceAddress,
};

/// Must match `ParticleCrossing` in `shaders/particle_model.slang`.
const Crossing = extern struct {
    low: [2]f32,
    high: [2]f32,
    near: f32,
    far: f32,
    padding: [2]u32 = @splat(0),

    /// Farther than anything is, for groups that may be anywhere: a
    /// shader need not know infinity.
    const everywhere = 1e30;

    fn of(reach: transparent_order.Reach) Crossing {
        var crossing: Crossing = .{ .low = undefined, .high = undefined, .near = @max(reach.near, -everywhere), .far = @min(reach.far, everywhere) };
        for (&crossing.low, reach.low) |*low, value| low.* = @max(value - transparent_order.Reach.margin, -everywhere);
        for (&crossing.high, reach.high) |*high, value| high.* = @min(value + transparent_order.Reach.margin, everywhere);
        return crossing;
    }
};

/// Must match `ViewConstants` in `shaders/particle_view.slang`.
const Constants = extern struct {
    particles: vk.DeviceAddress,
    alive: vk.DeviceAddress,
    kinds: vk.DeviceAddress,
    counters: vk.DeviceAddress,
    viewpoint: vk.DeviceAddress,
    keys: vk.DeviceAddress,
    values: vk.DeviceAddress,
    gap_counts: vk.DeviceAddress,
    sort: vk.DeviceAddress,
    draws: vk.DeviceAddress,
};

const Entry = enum { view, ranges };

/// What one scene of a frame draws: a `vk.DrawIndirectCommand` for each gap,
/// then the slots of the particles seen, gap after gap.
const Order = struct {
    buffer: GpuBuffer,
    /// The most particles it has room for.
    capacity: u32,

    const visible_offset = gaps_max * @sizeOf(vk.DrawIndirectCommand);
};

/// One scene showing particles.
pub const Prepared = struct {
    viewpoint: vk.DeviceAddress,
    /// Its run of `boundaries`.
    first_boundary: u32,
    boundary_count: u32,
    /// Its run of `crossed`.
    first_crossed: u32,
    crossed_count: u32,
    /// Its run of `clouds`: those it may see.
    first_cloud: u32,
    cloud_count: u32,

    fn gapCount(scene: Prepared) u32 {
        return scene.boundary_count + 1 + scene.crossed_count;
    }
};

gpa: std.mem.Allocator,
programs: ComputePrograms(Entry, Constants) = .{ .spirv = &shaders.particle_view, .name = "particle view" },
sort: ParticleSort = .{},
/// `gaps_max` counts, 0 between scenes; made with the first frame showing particles.
gap_counts: ?GpuBuffer = null,
/// Whether the counts must be made 0 before they are used.
needs_clear: bool = false,
/// The n-th is of the n-th scene in `scenes`.
orders: std.ArrayList(Order) = .empty,
retired: RetiredBuffers = .{},
/// This frame's particles; null when none are alive.
living: ?ParticlePool.Living = null,
/// Boxes holding this frame's particles.
all_clouds: [particle_order.clouds_max]Aabb = undefined,
all_cloud_count: usize = 0,
/// Whether the last of them holds weather, which nothing is peeled for: it
/// is all round, and that would be every glass.
has_weather: bool = false,
/// This frame's scenes showing particles.
scenes: std.ArrayList(Prepared) = .empty,
boundaries: std.ArrayList(particle_order.Boundary) = .empty,
/// Among a scene's groups, those particles cross.
crossed: std.ArrayList(u32) = .empty,
clouds: std.ArrayList(Aabb) = .empty,

pub fn init(gpa: std.mem.Allocator) ParticleView {
    return .{ .gpa = gpa };
}

pub fn deinit(view: *ParticleView, context: *const Context, allocator: *GpuAllocator) void {
    view.retired.deinit(view.gpa, context, allocator);
    for (view.orders.items) |*order| order.buffer.deinit(context, allocator);
    view.orders.deinit(view.gpa);
    if (view.gap_counts) |*buffer| buffer.deinit(context, allocator);
    view.sort.deinit(context, allocator);
    view.programs.deinit(&context.device);
    view.scenes.deinit(view.gpa);
    view.boundaries.deinit(view.gpa);
    view.crossed.deinit(view.gpa);
    view.clouds.deinit(view.gpa);
}

/// Adds the pipelines to `warm_up`.
pub fn warmUp(view: *const ParticleView, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try view.programs.warmUp(warm_up);
    try view.sort.warmUp(warm_up);
}

/// Forgets the last frame's scenes and takes this one's particles, `living`,
/// of `bursts`, building what `warmUp` has not.
pub fn begin(view: *ParticleView, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, living: ?ParticlePool.Living, bursts: *const ParticleBursts, submitted: u64) Error!void {
    view.scenes.clearRetainingCapacity();
    view.boundaries.clearRetainingCapacity();
    view.crossed.clearRetainingCapacity();
    view.clouds.clearRetainingCapacity();
    view.retired.collect(context, allocator, submitted);
    view.living = living;
    const particles = living orelse return;
    view.all_cloud_count = bursts.clouds(view.all_clouds[0 .. particle_order.clouds_max - 1]).len;
    view.has_weather = false;
    if (bursts.weatherCloud()) |cloud| {
        view.all_clouds[view.all_cloud_count] = cloud;
        view.all_cloud_count += 1;
        view.has_weather = true;
    }
    try view.programs.ready(builder);
    try view.retired.reserve(view.gpa, 1);
    if (try view.sort.ready(context, allocator, builder, particles.capacity, &view.retired, submitted)) view.needs_clear = true;
    if (view.gap_counts == null) {
        view.gap_counts = try .init(context, allocator, gaps_max * @sizeOf(u32), .device_local, "particle gap");
        view.needs_clear = true;
    }
}

/// Forgets the last frame's scenes, for a frame showing no particles: what
/// they point to on the GPU is soon written over.
pub fn skip(view: *ParticleView) void {
    view.scenes.clearRetainingCapacity();
    view.living = null;
}

/// Boxes holding this frame's particles but for weather, whose crossing
/// glass is to be peeled; none before `begin`.
pub fn cloudsNow(view: *const ParticleView) []const Aabb {
    if (view.living == null) return &.{};
    return view.all_clouds[0 .. view.all_cloud_count - @intFromBool(view.has_weather)];
}

/// The index in `scenes` of the particles of `list`, seen by `camera_view`
/// and `view_projection` among its transparent `items` and `groups`, which
/// were grouped with `cloudsNow`; null when it can see none. No `groups`
/// where they are not peeled: each particle then goes by its depth alone.
pub fn prepare(
    view: *ParticleView,
    context: *const Context,
    allocator: *GpuAllocator,
    arena: *FrameArena,
    list: *const DrawList,
    items: []const transparent_order.Item,
    groups: []const transparent_order.Group,
    camera_view: Mat4,
    view_projection: Mat4,
    frustum: Frustum,
    submitted: u64,
) Error!?u32 {
    const living = view.living orelse return null;
    const first_cloud = view.clouds.items.len;
    for (view.all_clouds[0..view.all_cloud_count]) |cloud| {
        if (frustum.intersects(cloud)) try view.clouds.append(view.gpa, cloud);
    }
    const clouds = view.clouds.items[first_cloud..];
    if (clouds.len == 0) return null;
    const first_boundary = view.boundaries.items.len;
    try particle_order.appendBoundaries(view.gpa, &view.boundaries, items, groups, clouds, list, camera_view, view_projection);
    const boundaries = view.boundaries.items[first_boundary..];
    const first_crossed = view.crossed.items.len;
    try particle_order.appendCrossed(view.gpa, &view.crossed, groups);
    const crossed = view.crossed.items[first_crossed..];
    try view.readyOrder(context, allocator, view.scenes.items.len, living.capacity, submitted);

    const depths = try arena.alloc(boundaries.len * @sizeOf(f32));
    for (@as([]f32, @alignCast(std.mem.bytesAsSlice(f32, depths.bytes))), boundaries) |*depth, boundary| depth.* = boundary.depth;
    const crossings = try arena.alloc(crossed.len * @sizeOf(Crossing));
    for (@as([]Crossing, @alignCast(std.mem.bytesAsSlice(Crossing, crossings.bytes))), crossed) |*crossing, id| crossing.* = .of(groups[id].reach);
    const m = camera_view.m;
    const clip = view_projection.m;
    var viewpoint: Viewpoint = .{
        .planes = undefined,
        .depth = .{ m[2], m[6], m[10], m[14] },
        .clip_x = .{ clip[0], clip[4], clip[8], clip[12] },
        .clip_y = .{ clip[1], clip[5], clip[9], clip[13] },
        .clip_scale = .{ rowLength(clip[0], clip[4], clip[8]), rowLength(clip[1], clip[5], clip[9]) },
        .boundary_count = @intCast(boundaries.len),
        .crossing_count = @intCast(crossed.len),
        .boundaries = depths.address,
        .crossings = crossings.address,
    };
    for (frustum.planes, &viewpoint.planes) |plane, *gpu| gpu.* = .{ plane.normal.x, plane.normal.y, plane.normal.z, plane.d };
    try view.scenes.append(view.gpa, .{
        .viewpoint = (try arena.write(std.mem.asBytes(&viewpoint))).address,
        .first_boundary = @intCast(first_boundary),
        .boundary_count = @intCast(boundaries.len),
        .first_crossed = @intCast(first_crossed),
        .crossed_count = @intCast(crossed.len),
        .first_cloud = @intCast(first_cloud),
        .cloud_count = @intCast(clouds.len),
    });
    return @intCast(view.scenes.items.len - 1);
}

fn rowLength(x: f32, y: f32, z: f32) f32 {
    return @sqrt(x * x + y * y + z * z);
}

/// Makes the buffer of the `index`-th scene, or a larger one, with room for `capacity` particles.
fn readyOrder(view: *ParticleView, context: *const Context, allocator: *GpuAllocator, index: usize, capacity: u32, submitted: u64) Error!void {
    if (index < view.orders.items.len and view.orders.items[index].capacity >= capacity) return;
    try view.retired.reserve(view.gpa, 1);
    try view.orders.ensureTotalCapacity(view.gpa, index + 1);
    const order: Order = .{
        .buffer = try .init(context, allocator, Order.visible_offset + @as(u64, capacity) * @sizeOf(u32), .device_local, "particle order"),
        .capacity = capacity,
    };
    if (index == view.orders.items.len) return view.orders.appendAssumeCapacity(order);
    view.retired.add(view.orders.items[index].buffer, submitted);
    view.orders.items[index] = order;
}

/// Records ordering every scene's particles, after `ParticlePool.record` and before any is drawn.
pub fn record(view: *ParticleView, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, timers: *GpuTimers) void {
    if (view.scenes.items.len == 0) return;
    const living = view.living.?;
    if (view.needs_clear) view.recordClear(vkd, command_buffer);
    for (view.scenes.items, view.orders.items[0..view.scenes.items.len]) |scene, order| {
        const visible = order.buffer.address + Order.visible_offset;
        const plan: ParticleSort.Plan = .of(living.count_max, scene.gapCount(), living.is_sorted);
        const input = view.sort.input(plan, visible);
        const constants: Constants = .{
            .particles = living.particles,
            .alive = living.alive,
            .kinds = living.kinds,
            .counters = living.counters,
            .viewpoint = scene.viewpoint,
            .keys = input.keys,
            .values = input.values,
            .gap_counts = view.gap_counts.?.address,
            .sort = input.counts,
            .draws = order.buffer.address,
        };
        view.programs.dispatchIndirect(vkd, command_buffer, .view, &constants, living.groups, living.groups_offset);
        barrier.betweenComputes(vkd, command_buffer);
        view.programs.dispatch(vkd, command_buffer, .ranges, &constants, 1);
        barrier.betweenComputes(vkd, command_buffer);
        view.sort.record(vkd, command_buffer, plan, visible, living.counters);
        barrier.betweenComputes(vkd, command_buffer);
    }
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .vertex_shader = true, .draw_indirect = true },
        .dst_access_mask = .{ .shader_storage_read = true, .indirect_command_read = true },
    });
    timers.mark(vkd, command_buffer, "particles", "order");
}

fn recordClear(view: *ParticleView, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    vkd.cmdFillBuffer(command_buffer, view.gap_counts.?.handle, 0, vk.WHOLE_SIZE, 0);
    view.sort.recordClear(vkd, command_buffer);
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true },
    });
    view.needs_clear = false;
}

/// What drawing one scene's particles needs.
pub const Ordered = struct {
    living: ParticlePool.Living,
    /// Of the particles seen, their slots, gap after gap.
    visible: vk.DeviceAddress,
    /// A `vk.DrawIndirectCommand` for each gap, from its start.
    draws: vk.Buffer,
    boundaries: []const particle_order.Boundary,
    /// Among the scene's groups, those particles cross, in the order of
    /// their gaps, which come after those of the boundaries.
    crossed: []const u32,
    /// Boxes holding all of them.
    clouds: []const Aabb,

    /// The gap of the particles crossing group `id`; null when none may.
    pub fn gapIn(ordered_: Ordered, id: u32) ?u32 {
        const at = std.mem.findScalar(u32, ordered_.crossed, id) orelse return null;
        return @intCast(ordered_.boundaries.len + 1 + at);
    }
};

/// Scene `index` of `scenes`, as `record` orders it; valid until the next frame.
pub fn ordered(view: *const ParticleView, index: u32) Ordered {
    const scene = view.scenes.items[index];
    const buffer = view.orders.items[index].buffer;
    return .{
        .living = view.living.?,
        .visible = buffer.address + Order.visible_offset,
        .draws = buffer.handle,
        .boundaries = view.boundaries.items[scene.first_boundary..][0..scene.boundary_count],
        .crossed = view.crossed.items[scene.first_crossed..][0..scene.crossed_count],
        .clouds = view.clouds.items[scene.first_cloud..][0..scene.cloud_count],
    };
}

comptime {
    std.debug.assert(@offsetOf(Viewpoint, "boundaries") == 144 and @sizeOf(Viewpoint) == 160);
    std.debug.assert(@sizeOf(Crossing) == 32);
    std.debug.assert(@sizeOf(vk.DrawIndirectCommand) == 16);
}

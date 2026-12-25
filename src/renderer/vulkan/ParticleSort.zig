//! Sorts keys, each with a value, on the GPU: few in one dispatch, many with
//! a radix sort (`shaders/particle_sort.slang`). How many there are is known
//! only to the GPU, but the CPU knows how many at most, and chooses by that.

const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const ComputePipeline = @import("ComputePipeline.zig");
const ComputePrograms = @import("ComputePrograms.zig").ComputePrograms;
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const RetiredBuffers = @import("Retired.zig").Retired(GpuBuffer);

/// Owns its buffer and pipelines; free with `deinit` once the GPU is done
/// with them. Main thread only.
pub const ParticleSort = @This();

pub const Error = ComputePipeline.Error || GpuBuffer.Error;

/// The most `small` sorts. Must match it in `shaders/particle_sort.slang`.
const small_max = 1024;
/// Must match `sort_block_keys`, `sort_digits`, `sort_sum_offsets`, and
/// `threads` there.
pub const block_keys = 512;
const digits = 32;
const sum_offsets = 2048;
const sum_groups_max = 128;
/// The most keys it can sort: one group adds up the sums of every other.
pub const keys_max = sum_groups_max * sum_offsets / digits * block_keys;
const digit_bits = std.math.log2_int(u32, digits);
/// Of a key's lowest bits, which are its depth. Must match
/// `depth_key_bits` in `shaders/particle_model.slang`.
const depth_bits = 20;
/// Whether the order is checked once sorted.
const is_checked = builtin.mode == .debug;

const Entry = if (is_checked)
    enum { count, sum, accumulate, scan, scatter, small, check }
else
    enum { count, sum, accumulate, scan, scatter, small };

/// Must match `SortCounts` in `shaders/particle_sort_counts.slang`.
const Counts = extern struct {
    appended: u32,
    count: u32,
    blocks: u32,
    sum_groups: u32,
    block_dispatch: vk.DispatchIndirectCommand,
    sum_dispatch: vk.DispatchIndirectCommand,
    check_dispatch: vk.DispatchIndirectCommand,
};

/// Must match `SortConstants` in `shaders/particle_sort.slang`.
const Constants = extern struct {
    keys_in: vk.DeviceAddress,
    keys_out: vk.DeviceAddress,
    values_in: vk.DeviceAddress,
    values_out: vk.DeviceAddress,
    offsets: vk.DeviceAddress,
    sums: vk.DeviceAddress,
    counts: vk.DeviceAddress,
    counters: vk.DeviceAddress,
    shift: u32,
    padding: u32 = 0,
};

/// Where each part of the buffer starts, for some capacity.
const Offsets = struct {
    keys: [2]u64,
    values: u64,
    offsets: u64,
    sums: u64,
    counts: u64,
    size: u64,

    fn of(capacity: u32) Offsets {
        const list = @as(u64, capacity) * @sizeOf(u32);
        const sums = 3 * list + list / block_keys * digits;
        const counts = sums + sum_groups_max * @sizeOf(u32);
        return .{ .keys = .{ 0, list }, .values = 2 * list, .offsets = 3 * list, .sums = sums, .counts = counts, .size = counts + @sizeOf(Counts) };
    }
};

/// How some keys are sorted.
pub const Plan = struct {
    /// Whether one dispatch sorts them all, in place of radix passes.
    is_small: bool = false,
    /// Radix passes; none if there is nothing to sort by.
    passes: u32 = 0,
    /// The lowest bit that is sorted by.
    first_bit: u32 = 0,

    /// For at most `count_max` keys with `gaps` different upper parts, whose
    /// lower parts, their depths, matter only if `by_depth`.
    pub fn of(count_max: u32, gaps: u32, by_depth: bool) Plan {
        const first_bit: u32 = if (by_depth) 0 else depth_bits;
        const bits = depth_bits - first_bit + std.math.log2_int_ceil(u32, gaps);
        if (count_max <= small_max) return .{ .is_small = bits > 0, .first_bit = first_bit };
        return .{ .passes = std.math.divCeil(u32, bits, digit_bits) catch unreachable, .first_bit = first_bit }; // not by zero
    }

    /// Which of two buffers pass `pass` reads, so that the last writes the first.
    fn source(plan: Plan, pass: u32) u1 {
        return @intCast((plan.passes - pass) % 2);
    }
};

programs: ComputePrograms(Entry, Constants) = .{ .spirv = &shaders.particle_sort, .name = "particle sort" },
buffer: ?GpuBuffer = null,
/// The most keys `buffer` has room for.
capacity: u32 = 0,

pub fn deinit(sort: *ParticleSort, context: *const Context, allocator: *GpuAllocator) void {
    if (sort.buffer) |*buffer| buffer.deinit(context, allocator);
    sort.programs.deinit(&context.device);
}

/// Adds the pipelines to `warm_up`.
pub fn warmUp(sort: *const ParticleSort, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    try sort.programs.warmUp(warm_up);
}

/// Readies the pipelines and room for `capacity` keys, a multiple of a
/// block's; `retired` needs room for a buffer. The counts must be made 0
/// (`recordClear`) when this returns true.
pub fn ready(sort: *ParticleSort, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, capacity: u32, retired: *RetiredBuffers, submitted: u64) Error!bool {
    std.debug.assert(capacity % block_keys == 0 and capacity <= keys_max);
    try sort.programs.ready(builder);
    if (sort.capacity >= capacity) return false;
    const buffer: GpuBuffer = try .init(context, allocator, Offsets.of(capacity).size, .device_local, "particle sort");
    if (sort.buffer) |old| retired.add(old, submitted);
    sort.buffer = buffer;
    sort.capacity = capacity;
    return true;
}

/// Records making the counts 0.
pub fn recordClear(sort: *const ParticleSort, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    vkd.cmdFillBuffer(command_buffer, sort.buffer.?.handle, Offsets.of(sort.capacity).counts, @sizeOf(Counts), 0);
}

/// Where what is to be sorted is written.
pub const Input = struct {
    keys: vk.DeviceAddress,
    values: vk.DeviceAddress,
    /// `SortCounts` in `shaders/particle_sort_counts.slang`.
    counts: vk.DeviceAddress,
};

/// Where to write what `record` sorts by `plan` into `sorted`.
pub fn input(sort: *const ParticleSort, plan: Plan, sorted: vk.DeviceAddress) Input {
    const offsets: Offsets = .of(sort.capacity);
    const address = sort.buffer.?.address;
    const source = plan.source(0);
    return .{
        .keys = address + offsets.keys[source],
        .values = if (source == 0) sorted else address + offsets.values,
        .counts = address + offsets.counts,
    };
}

/// Records sorting what was written to `input` by `plan`, its values ending
/// in `sorted`. Needs a barrier before it and after it. Debug builds count
/// those out of order in the `ParticlePool.Counters` at `counters`.
pub fn record(sort: *const ParticleSort, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, plan: Plan, sorted: vk.DeviceAddress, counters: vk.DeviceAddress) void {
    const buffer = sort.buffer.?;
    const offsets: Offsets = .of(sort.capacity);
    const keys = [2]vk.DeviceAddress{ buffer.address + offsets.keys[0], buffer.address + offsets.keys[1] };
    const values = [2]vk.DeviceAddress{ sorted, buffer.address + offsets.values };
    var constants: Constants = .{
        .keys_in = keys[0],
        .keys_out = keys[0],
        .values_in = values[0],
        .values_out = values[0],
        .offsets = buffer.address + offsets.offsets,
        .sums = buffer.address + offsets.sums,
        .counts = buffer.address + offsets.counts,
        .counters = counters,
        .shift = 0,
    };
    const block_dispatch = offsets.counts + @offsetOf(Counts, "block_dispatch");
    const sum_dispatch = offsets.counts + @offsetOf(Counts, "sum_dispatch");
    if (plan.is_small) sort.programs.dispatch(vkd, command_buffer, .small, &constants, 1);
    for (0..plan.passes) |i| {
        const pass: u32 = @intCast(i);
        const source = plan.source(pass);
        constants.keys_in = keys[source];
        constants.keys_out = keys[1 - source];
        constants.values_in = values[source];
        constants.values_out = values[1 - source];
        constants.shift = plan.first_bit + pass * digit_bits;
        if (pass > 0) barrier.betweenComputes(vkd, command_buffer);
        sort.programs.dispatchIndirect(vkd, command_buffer, .count, &constants, buffer.handle, block_dispatch);
        barrier.betweenComputes(vkd, command_buffer);
        sort.programs.dispatchIndirect(vkd, command_buffer, .sum, &constants, buffer.handle, sum_dispatch);
        barrier.betweenComputes(vkd, command_buffer);
        sort.programs.dispatch(vkd, command_buffer, .accumulate, &constants, 1);
        barrier.betweenComputes(vkd, command_buffer);
        sort.programs.dispatchIndirect(vkd, command_buffer, .scan, &constants, buffer.handle, sum_dispatch);
        barrier.betweenComputes(vkd, command_buffer);
        sort.programs.dispatchIndirect(vkd, command_buffer, .scatter, &constants, buffer.handle, block_dispatch);
    }
    if (is_checked) {
        barrier.betweenComputes(vkd, command_buffer);
        constants.keys_in = keys[0];
        constants.shift = plan.first_bit;
        sort.programs.dispatchIndirect(vkd, command_buffer, .check, &constants, buffer.handle, offsets.counts + @offsetOf(Counts, "check_dispatch"));
    }
}

test "without depths only the gaps are sorted by, and one gap not at all" {
    try std.testing.expectEqual(Plan{ .first_bit = depth_bits }, Plan.of(1024, 1, false));
    try std.testing.expectEqual(Plan{ .first_bit = depth_bits }, Plan.of(1025, 1, false));
    try std.testing.expectEqual(Plan{ .first_bit = depth_bits, .is_small = true }, Plan.of(1024, 2, false));
    try std.testing.expectEqual(Plan{ .first_bit = depth_bits, .passes = 1 }, Plan.of(1025, 32, false));
    try std.testing.expectEqual(Plan{ .first_bit = depth_bits, .passes = 2 }, Plan.of(1025, 33, false));
}

comptime {
    std.debug.assert(@sizeOf(Counts) == 52 and @offsetOf(Counts, "block_dispatch") == 16);
}

test "a sort takes a pass for every five bits, and ends where it is wanted" {
    try std.testing.expectEqual(Plan{ .is_small = true }, Plan.of(1024, 1024, true));
    try std.testing.expectEqual(4, Plan.of(1025, 1, true).passes);
    try std.testing.expectEqual(5, Plan.of(1025, 2, true).passes);
    try std.testing.expectEqual(5, Plan.of(1025, 32, true).passes);
    try std.testing.expectEqual(6, Plan.of(1025, 33, true).passes);
    for ([_]u32{ 4, 5, 6 }) |passes| {
        const plan: Plan = .{ .passes = passes };
        try std.testing.expectEqual(0, 1 - plan.source(passes - 1));
    }
}

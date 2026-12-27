//! GPU memory for buffers and images. The interface is `alloc` and `free`;
//! behind it, our own block sub-allocator: large `VkDeviceMemory` blocks
//! per memory type, carved up with a `RangeAllocator`, and dedicated
//! memory for requests too big to share a block. Keeping the interface this
//! small lets VMA or another allocator replace it later.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const GpuAddresses = @import("GpuAddresses.zig");
const RangeAllocator = @import("RangeAllocator.zig");

const log = core.log;

/// Owns every block; free with `deinit` once every allocation is freed and
/// the GPU is idle. Main thread only.
pub const GpuAllocator = @This();

/// Allocation failures; the reason is logged before returning.
pub const Error = error{GpuOutOfMemory} || std.mem.Allocator.Error;

/// What the memory is for.
pub const Usage = enum {
    /// GPU-only memory: textures, meshes, render targets.
    device_local,
    /// CPU-written, GPU-read memory, mapped for its whole life: staging and per-frame data.
    host_visible,
};

/// A range of GPU memory to bind a buffer or image to.
pub const Allocation = struct {
    memory: vk.DeviceMemory,
    offset: u64,
    size: u64,
    /// The CPU address of the range for `host_visible` memory, else null.
    mapped: ?[*]u8,
    /// The block it came from, or null for dedicated memory.
    block: ?u32,
};

/// Sized so a level's worth of textures and meshes fits in a handful of blocks.
const device_block_size: u64 = 64 * 1024 * 1024;
/// Smaller: mapped memory is slow to allocate (12 ms for 64 MiB on an RTX
/// 3060), and staging and per-frame data need little of it.
const host_block_size: u64 = 8 * 1024 * 1024;

const Block = struct {
    memory: vk.DeviceMemory,
    type_index: u32,
    mapped: ?[*]u8,
    ranges: RangeAllocator,
};

gpa: std.mem.Allocator,
context: *const Context,
memory_properties: vk.PhysicalDeviceMemoryProperties,
/// Buffers and images share blocks, so every allocation is aligned to this.
granularity: u64,
/// Blocks are kept once created; an index into this list stays valid.
blocks: std.ArrayList(Block) = .empty,
/// Where the buffers that shaders reach by address lie.
addresses: GpuAddresses = .{},

/// An allocator with no blocks yet. `context` must outlive it.
pub fn init(gpa: std.mem.Allocator, context: *const Context) GpuAllocator {
    const gpu = &context.gpu;
    return .{
        .gpa = gpa,
        .context = context,
        .memory_properties = context.instance.api().getPhysicalDeviceMemoryProperties(gpu.handle),
        .granularity = gpu.properties.limits.buffer_image_granularity,
    };
}

/// Frees every block. Logs a warning for each block still in use.
pub fn deinit(allocator: *GpuAllocator) void {
    const vkd = allocator.context.device.api();
    for (allocator.blocks.items, 0..) |*block, i| {
        if (!block.ranges.isEmpty()) log.warn(.render, "GPU memory block {d} still has allocations at shutdown", .{i});
        block.ranges.deinit();
        vkd.freeMemory(block.memory, null);
    }
    allocator.blocks.deinit(allocator.gpa);
    allocator.addresses.deinit(allocator.gpa);
}

/// Memory meeting `requirements` (from vkGet*MemoryRequirements) for `usage`.
/// Free it with `free` once the GPU is done with the resource bound to it.
pub fn alloc(allocator: *GpuAllocator, requirements: vk.MemoryRequirements, usage: Usage) Error!Allocation {
    const type_index = allocator.findMemoryType(requirements.memory_type_bits, usage) orelse {
        log.err(.render, "no GPU memory type is {t} for type bits 0x{x}", .{ usage, requirements.memory_type_bits });
        return error.GpuOutOfMemory;
    };
    // Bigger requests get their own memory instead of wasting most of a block.
    if (requirements.size > allocator.blockSize(type_index) / 2) return allocator.allocDedicated(requirements.size, type_index);

    const alignment = @max(requirements.alignment, allocator.granularity);
    for (allocator.blocks.items, 0..) |*block, i| {
        if (block.type_index != type_index) continue;
        const offset = try block.ranges.alloc(requirements.size, alignment) orelse continue;
        return blockAllocation(block, @intCast(i), offset, requirements.size);
    }
    const block = try allocator.addBlock(type_index);
    const offset = try block.ranges.alloc(requirements.size, alignment) orelse unreachable; // a fresh block fits any non-dedicated request
    return blockAllocation(block, @intCast(allocator.blocks.items.len - 1), offset, requirements.size);
}

/// Returns `allocation` to its block, or frees its dedicated memory.
pub fn free(allocator: *GpuAllocator, allocation: Allocation) void {
    const block_index = allocation.block orelse {
        allocator.context.device.api().freeMemory(allocation.memory, null);
        return;
    };
    const block = &allocator.blocks.items[block_index];
    block.ranges.free(allocation.offset, allocation.size) catch {
        // Only hit when the free list cannot grow; the range stays lost until shutdown.
        log.warn(.render, "out of memory returning {d} bytes of GPU memory; they leak until shutdown", .{allocation.size});
    };
}

fn blockAllocation(block: *const Block, index: u32, offset: u64, size: u64) Allocation {
    return .{
        .memory = block.memory,
        .offset = offset,
        .size = size,
        .mapped = if (block.mapped) |base| base + offset else null,
        .block = index,
    };
}

fn addBlock(allocator: *GpuAllocator, type_index: u32) Error!*Block {
    try allocator.blocks.ensureUnusedCapacity(allocator.gpa, 1);
    const size = allocator.blockSize(type_index);
    var ranges = try RangeAllocator.init(allocator.gpa, size);
    errdefer ranges.deinit();
    const memory = try allocator.allocMemory(size, type_index);
    allocator.blocks.appendAssumeCapacity(.{
        .memory = memory.handle,
        .type_index = type_index,
        .mapped = memory.mapped,
        .ranges = ranges,
    });
    log.debug(.render, "GPU memory block {d}: {d} MiB of type {d}", .{ allocator.blocks.items.len - 1, size >> 20, type_index });
    return &allocator.blocks.items[allocator.blocks.items.len - 1];
}

fn blockSize(allocator: *const GpuAllocator, type_index: u32) u64 {
    const host_visible = allocator.memory_properties.memory_types[type_index].property_flags.host_visible;
    return if (host_visible) host_block_size else device_block_size;
}

fn allocDedicated(allocator: *GpuAllocator, size: u64, type_index: u32) Error!Allocation {
    const memory = try allocator.allocMemory(size, type_index);
    return .{ .memory = memory.handle, .offset = 0, .size = size, .mapped = memory.mapped, .block = null };
}

const Memory = struct {
    handle: vk.DeviceMemory,
    mapped: ?[*]u8,
};

/// Allocates and, for host-visible types, maps `size` bytes.
fn allocMemory(allocator: *GpuAllocator, size: u64, type_index: u32) Error!Memory {
    const vkd = allocator.context.device.api();
    // Every buffer may be read through its device address, so all memory allows it.
    const flags: vk.MemoryAllocateFlagsInfo = .{ .flags = .{ .device_address = true }, .device_mask = 0 };
    const memory = vkd.allocateMemory(&.{ .p_next = &flags, .allocation_size = size, .memory_type_index = type_index }, null) catch |err| {
        log.err(.render, "vkAllocateMemory of {d} bytes failed: {t}", .{ size, err });
        return error.GpuOutOfMemory;
    };
    errdefer vkd.freeMemory(memory, null);
    if (!allocator.memory_properties.memory_types[type_index].property_flags.host_visible) {
        return .{ .handle = memory, .mapped = null };
    }
    const mapped = vkd.mapMemory(memory, 0, vk.WHOLE_SIZE, .{}) catch |err| {
        log.err(.render, "vkMapMemory failed: {t}", .{err});
        return error.GpuOutOfMemory;
    };
    return .{ .handle = memory, .mapped = @ptrCast(mapped) };
}

fn findMemoryType(allocator: *const GpuAllocator, type_bits: u32, usage: Usage) ?u32 {
    const properties = &allocator.memory_properties;
    const wanted: vk.MemoryPropertyFlags = switch (usage) {
        .device_local => .{ .device_local = true },
        .host_visible => .{ .host_visible = true, .host_coherent = true },
    };
    for (properties.memory_types[0..properties.memory_type_count], 0..) |memory_type, i| {
        const allowed = type_bits & (@as(u32, 1) << @intCast(i)) != 0;
        if (allowed and memory_type.property_flags.contains(wanted)) return @intCast(i);
    }
    return null;
}

//! Image layout transitions and memory barriers (synchronization2).

const vk = @import("vulkan");

/// The stage, access, and layout half of an image barrier.
pub const Transition = struct {
    src_stage_mask: vk.PipelineStageFlags2 = .{},
    src_access_mask: vk.AccessFlags2 = .{},
    dst_stage_mask: vk.PipelineStageFlags2 = .{},
    dst_access_mask: vk.AccessFlags2 = .{},
    old_layout: vk.ImageLayout,
    new_layout: vk.ImageLayout,
    /// Mip levels covered; the default is the single base level.
    base_level: u32 = 0,
    level_count: u32 = 1,
    /// Array layers (cube faces) covered; the default is the first.
    base_layer: u32 = 0,
    layer_count: u32 = 1,
    aspect: vk.ImageAspectFlags = .{ .color = true },
};

/// The image barrier `t` over its aspect of `handle`.
pub fn image(handle: vk.Image, t: Transition) vk.ImageMemoryBarrier2 {
    return .{
        .src_stage_mask = t.src_stage_mask,
        .src_access_mask = t.src_access_mask,
        .dst_stage_mask = t.dst_stage_mask,
        .dst_access_mask = t.dst_access_mask,
        .old_layout = t.old_layout,
        .new_layout = t.new_layout,
        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .image = handle,
        .subresource_range = .{
            .aspect_mask = t.aspect,
            .base_mip_level = t.base_level,
            .level_count = t.level_count,
            .base_array_layer = t.base_layer,
            .layer_count = t.layer_count,
        },
    };
}

/// Records one image barrier over `t.aspect` of `handle`.
pub fn transition(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, handle: vk.Image, t: Transition) void {
    const barriers = [_]vk.ImageMemoryBarrier2{image(handle, t)};
    vkd.cmdPipelineBarrier2(command_buffer, &.{
        .image_memory_barrier_count = barriers.len,
        .p_image_memory_barriers = &barriers,
    });
}

/// Records one global memory barrier: writes before it in `src_stage_mask`
/// become visible to `dst_access_mask` in `dst_stage_mask`.
pub fn memory(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, b: vk.MemoryBarrier2) void {
    const barriers = [_]vk.MemoryBarrier2{b};
    vkd.cmdPipelineBarrier2(command_buffer, &.{
        .memory_barrier_count = barriers.len,
        .p_memory_barriers = &barriers,
    });
}

/// Records the barrier between a compute pass and one after it, which may
/// read and write what the first wrote, or be dispatched by it.
pub fn betweenComputes(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true, .draw_indirect = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true, .indirect_command_read = true },
    });
}

//! What one level of a loose ground's cells is kept in: their heights in
//! buffers, and the images made of them, which `shaders/loose_ground_sim.slang`
//! writes through a descriptor set of their own. The images stay in the general layout.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const PassImage = @import("PassImage.zig");
const Textures = @import("Textures.zig");

const log = core.log;

/// Free with `deinit` once the GPU is done with them. Main thread only.
pub const LooseGroundImages = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = PassImage.Error || GpuBuffer.Error;

/// The images, each with a slot among `Textures.looseGroundDescriptor`s.
pub const Image = enum { drawn, even, odd };
const image_count = std.enums.values(Image).len;
pub const Slots = [image_count]u32;

/// Along each side of a block. Must match `group_cells` in `shaders/loose_ground_sim.slang`.
pub const block_cells = 8;

/// The set's bindings: the bed and `drawn`, then `even` and `odd`. Must match `shaders/loose_ground_sim.slang`.
const binding_images = 2;

/// Of the descriptor sets, shared by both levels.
pub fn createLayout(vkd: vk.DeviceProxy) Error!vk.DescriptorSetLayout {
    const bindings = [_]vk.DescriptorSetLayoutBinding{
        .{ .binding = 0, .descriptor_type = .storage_image, .descriptor_count = binding_images, .stage_flags = .{ .compute = true } },
        .{ .binding = 1, .descriptor_type = .storage_image, .descriptor_count = binding_images, .stage_flags = .{ .compute = true } },
    };
    return vkd.createDescriptorSetLayout(&.{ .binding_count = bindings.len, .p_bindings = &bindings }, null) catch |err| failed("creating a descriptor set layout", err);
}

images: [image_count]PassImage,
/// The heights, and those of the next step.
cells: GpuBuffer,
next_cells: GpuBuffer,
/// Per block of cells, whether anything but untouched ground is in it.
touched: GpuBuffer,
pool: vk.DescriptorPool,
set: vk.DescriptorSet,

/// `count` cells along x and z, and free `slots`. `bed` is `createBed`'s and outlives them.
pub fn init(context: *const Context, allocator: *GpuAllocator, textures: *const Textures, layout: vk.DescriptorSetLayout, count: [2]u32, bed: *const PassImage, slots: Slots) Error!LooseGroundImages {
    const vkd = context.device.api();
    var images: [image_count]PassImage = undefined;
    var made: usize = 0;
    errdefer for (images[0..made]) |*image| image.deinit(context, allocator);
    for (&images, std.enums.values(Image), slots) |*image, which, slot| {
        image.* = try create(context, allocator, count, if (which == .drawn) .r16g16b16a16_sfloat else .r8g8b8a8_unorm, slot);
        made += 1;
    }
    const size = @as(u64, count[0]) * count[1] * @sizeOf(u32);
    var cells: GpuBuffer = try .init(context, allocator, size, .device_local, "loose ground cells");
    errdefer cells.deinit(context, allocator);
    var next_cells: GpuBuffer = try .init(context, allocator, size, .device_local, "loose ground's next cells");
    errdefer next_cells.deinit(context, allocator);
    var touched: GpuBuffer = try .init(context, allocator, size / (block_cells * block_cells), .device_local, "loose ground's touched blocks");
    errdefer touched.deinit(context, allocator);
    const pool_sizes = [_]vk.DescriptorPoolSize{.{ .type = .storage_image, .descriptor_count = 2 * binding_images }};
    const pool = vkd.createDescriptorPool(&.{ .max_sets = 1, .pool_size_count = pool_sizes.len, .p_pool_sizes = &pool_sizes }, null) catch |err| return failed("creating a descriptor pool", err);
    errdefer vkd.destroyDescriptorPool(pool, null);
    var set: vk.DescriptorSet = .null;
    vkd.allocateDescriptorSets(&.{ .descriptor_pool = pool, .descriptor_set_count = 1, .p_set_layouts = &.{layout} }, (&set)[0..1]) catch |err| return failed("allocating a descriptor set", err);

    const result: LooseGroundImages = .{ .images = images, .cells = cells, .next_cells = next_cells, .touched = touched, .pool = pool, .set = set };
    result.writeSet(vkd, bed);
    for (&result.images) |*image| textures.writePassImage(vkd, Textures.looseGroundDescriptor(image.slot), image.view, .general);
    log.debug(.render, "loose ground cells {d}x{d}", .{ count[0], count[1] });
    return result;
}

pub fn deinit(all: *LooseGroundImages, context: *const Context, allocator: *GpuAllocator) void {
    context.device.api().destroyDescriptorPool(all.pool, null);
    all.cells.deinit(context, allocator);
    all.next_cells.deinit(context, allocator);
    all.touched.deinit(context, allocator);
    for (&all.images) |*image| image.deinit(context, allocator);
}

/// The image of how thick the ground lies in each place, `count` texels along x and z. The caller owns it.
pub fn createBed(context: *const Context, allocator: *GpuAllocator, textures: *const Textures, count: [2]u32, slot: u32) Error!PassImage {
    const bed = try create(context, allocator, count, .r16g16b16a16_sfloat, slot);
    textures.writePassImage(context.device.api(), Textures.looseGroundDescriptor(slot), bed.view, .general);
    return bed;
}

/// Where shaders find `which` among the bindless textures.
pub fn descriptor(all: *const LooseGroundImages, which: Image) u32 {
    return Textures.looseGroundDescriptor(all.images[@backingInt(which)].slot);
}

/// Puts an image never used before in the general layout for compute shaders.
pub fn readyLayout(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, image: *const PassImage) void {
    barrier.transition(vkd, command_buffer, image.handle, .{
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true },
        .old_layout = .undefined,
        .new_layout = .general,
    });
}

fn create(context: *const Context, allocator: *GpuAllocator, count: [2]u32, format: vk.Format, slot: u32) Error!PassImage {
    return .init(context, allocator, .{ .extent = .{ .width = count[0], .height = count[1] }, .format = format, .usage = .{ .storage = true, .sampled = true }, .slot = slot, .pass = "loose ground" });
}

fn writeSet(all: *const LooseGroundImages, vkd: vk.DeviceProxy, bed: *const PassImage) void {
    const views = [_]vk.ImageView{ bed.view, all.images[@backingInt(Image.drawn)].view, all.images[@backingInt(Image.even)].view, all.images[@backingInt(Image.odd)].view };
    var infos: [views.len]vk.DescriptorImageInfo = undefined;
    for (&infos, views) |*info, view| info.* = .{ .sampler = .null, .image_view = view, .image_layout = .general };
    vkd.updateDescriptorSets(&.{ write(all.set, 0, infos[0..binding_images]), write(all.set, 1, infos[binding_images..]) }, null);
}

fn write(set: vk.DescriptorSet, binding: u32, infos: []const vk.DescriptorImageInfo) vk.WriteDescriptorSet {
    return .{
        .dst_set = set,
        .dst_binding = binding,
        .dst_array_element = 0,
        .descriptor_count = @intCast(infos.len),
        .descriptor_type = .storage_image,
        .p_image_info = infos.ptr,
        .p_buffer_info = &.{},
        .p_texel_buffer_view = &.{},
    };
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "loose ground: {s} failed: {t}", .{ what, err });
    return error.TargetCreateFailed;
}

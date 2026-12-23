//! The images one ground fog is worked out in, a pixel per cell, which
//! `shaders/ground_fog_sim.slang` writes through a descriptor set of their
//! own. All stay in the general layout.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const PassImage = @import("PassImage.zig");
const Textures = @import("Textures.zig");
const GroundFog = @import("../GroundFog.zig");

const log = core.log;

/// Free with `deinit` once the GPU is done with them. Main thread only.
pub const GroundFogImages = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = PassImage.Error;

/// What shaders outside the simulation read, each with a slot among `Textures.groundFogDescriptor`s.
pub const Sampled = enum { flow, light, drawn };
pub const sampled_count = std.enums.values(Sampled).len;

/// Levels of the drawn density. Must match `drawn_levels` in `shaders/ground_fog_sim.slang`.
pub const drawn_levels = 5;
/// What the set's first binding holds. Must match `field_` in `shaders/ground_fog_sim.slang`.
const Field = enum(u32) { flow, carried, light, drawn };
const fields_count = @backingInt(Field.drawn) + drawn_levels;
/// What the set's second binding holds. Must match `scalar_` in `shaders/ground_fog_sim.slang`.
const Scalar = enum { pressure, pressure_next, divergence };
const scalars_count = std.enums.values(Scalar).len;

const field_format: vk.Format = .r16g16b16a16_sfloat;
const scalar_format: vk.Format = .r32_sfloat;

comptime {
    std.debug.assert(GroundFog.cells_multiple == 1 << (drawn_levels - 1));
}

/// Of the descriptor sets, shared by all fogs.
pub const Layout = struct {
    handle: vk.DescriptorSetLayout,

    pub fn init(vkd: vk.DeviceProxy) Error!Layout {
        const bindings = [_]vk.DescriptorSetLayoutBinding{
            .{ .binding = 0, .descriptor_type = .storage_image, .descriptor_count = fields_count, .stage_flags = .{ .compute = true } },
            .{ .binding = 1, .descriptor_type = .storage_image, .descriptor_count = scalars_count, .stage_flags = .{ .compute = true } },
        };
        const handle = vkd.createDescriptorSetLayout(&.{ .binding_count = bindings.len, .p_bindings = &bindings }, null) catch |err| return failed("creating a descriptor set layout", err);
        return .{ .handle = handle };
    }

    pub fn deinit(layout: Layout, vkd: vk.DeviceProxy) void {
        vkd.destroyDescriptorSetLayout(layout.handle, null);
    }
};

flow: PassImage,
carried: PassImage,
light: PassImage,
drawn: PassImage,
level_views: [drawn_levels]vk.ImageView,
scalars: [scalars_count]PassImage,
pool: vk.DescriptorPool,
set: vk.DescriptorSet,

/// `slots` are free ones, in the order of `Sampled`.
pub fn init(context: *const Context, allocator: *GpuAllocator, textures: *const Textures, layout: Layout, grid: GroundFog.Grid, slots: [sampled_count]u32) Error!GroundFogImages {
    const vkd = context.device.api();
    const cells: vk.Extent2D = .{ .width = grid.width, .height = grid.depth };
    const light_cells: vk.Extent2D = .{ .width = grid.width / GroundFog.light_cells, .height = grid.depth / GroundFog.light_cells };
    const read: vk.ImageUsageFlags = .{ .storage = true, .sampled = true };
    var flow = try create(context, allocator, cells, field_format, 1, read, slots[@backingInt(Sampled.flow)]);
    errdefer flow.deinit(context, allocator);
    var carried = try create(context, allocator, cells, field_format, 1, .{ .storage = true }, unread);
    errdefer carried.deinit(context, allocator);
    var light = try create(context, allocator, light_cells, field_format, 1, read, slots[@backingInt(Sampled.light)]);
    errdefer light.deinit(context, allocator);
    var drawn = try create(context, allocator, cells, field_format, drawn_levels, read, slots[@backingInt(Sampled.drawn)]);
    errdefer drawn.deinit(context, allocator);
    var level_views: [drawn_levels]vk.ImageView = @splat(.null);
    errdefer destroyViews(vkd, &level_views);
    for (&level_views, 0..) |*view, level| view.* = try levelView(vkd, drawn.handle, @intCast(level));
    var scalars: [scalars_count]PassImage = undefined;
    var made: usize = 0;
    errdefer for (scalars[0..made]) |*scalar| scalar.deinit(context, allocator);
    for (&scalars) |*scalar| {
        scalar.* = try create(context, allocator, cells, scalar_format, 1, .{ .storage = true }, unread);
        made += 1;
    }
    const pool_sizes = [_]vk.DescriptorPoolSize{.{ .type = .storage_image, .descriptor_count = fields_count + scalars_count }};
    const pool = vkd.createDescriptorPool(&.{ .max_sets = 1, .pool_size_count = pool_sizes.len, .p_pool_sizes = &pool_sizes }, null) catch |err| return failed("creating a descriptor pool", err);
    errdefer vkd.destroyDescriptorPool(pool, null);
    var set: vk.DescriptorSet = .null;
    vkd.allocateDescriptorSets(&.{ .descriptor_pool = pool, .descriptor_set_count = 1, .p_set_layouts = &.{layout.handle} }, (&set)[0..1]) catch |err| return failed("allocating a descriptor set", err);

    var images: GroundFogImages = .{ .flow = flow, .carried = carried, .light = light, .drawn = drawn, .level_views = level_views, .scalars = scalars, .pool = pool, .set = set };
    images.writeSet(vkd);
    for (std.enums.values(Sampled)) |sampled| textures.writePassImage(vkd, images.descriptor(sampled), images.sampledImage(sampled).view, .general);
    log.debug(.render, "ground fog images {d}x{d}", .{ cells.width, cells.height });
    return images;
}

pub fn deinit(images: *GroundFogImages, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    vkd.destroyDescriptorPool(images.pool, null);
    destroyViews(vkd, &images.level_views);
    for (images.all()) |image| image.deinit(context, allocator);
}

/// Its slot among the bindless textures, in the general layout.
pub fn descriptor(images: *const GroundFogImages, sampled: Sampled) u32 {
    return Textures.groundFogDescriptor(images.sampledImage(sampled).slot);
}

/// Puts every image, never used before, in the general layout for compute shaders.
pub fn readyLayouts(images: *GroundFogImages, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    for (images.all()) |image| barrier.transition(vkd, command_buffer, image.handle, .{
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true },
        .old_layout = .undefined,
        .new_layout = .general,
        .level_count = if (image == &images.drawn) drawn_levels else 1,
    });
}

/// Marks its slots in `used`.
pub fn markSlots(images: *const GroundFogImages, used: *std.StaticBitSet(Textures.ground_fog_images_max)) void {
    for (std.enums.values(Sampled)) |sampled| used.set(images.sampledImage(sampled).slot);
}

fn sampledImage(images: *const GroundFogImages, sampled: Sampled) *const PassImage {
    return switch (sampled) {
        .flow => &images.flow,
        .light => &images.light,
        .drawn => &images.drawn,
    };
}

fn all(images: *GroundFogImages) [4 + scalars_count]*PassImage {
    return .{ &images.flow, &images.carried, &images.light, &images.drawn, &images.scalars[0], &images.scalars[1], &images.scalars[2] };
}

fn writeSet(images: *const GroundFogImages, vkd: vk.DeviceProxy) void {
    var views: [fields_count + scalars_count]vk.ImageView = undefined;
    views[@backingInt(Field.flow)] = images.flow.view;
    views[@backingInt(Field.carried)] = images.carried.view;
    views[@backingInt(Field.light)] = images.light.view;
    @memcpy(views[@backingInt(Field.drawn)..][0..drawn_levels], &images.level_views);
    for (views[fields_count..], &images.scalars) |*view, scalar| view.* = scalar.view;
    var infos: [views.len]vk.DescriptorImageInfo = undefined;
    for (&infos, views) |*info, view| info.* = .{ .sampler = .null, .image_view = view, .image_layout = .general };
    vkd.updateDescriptorSets(&.{
        write(images.set, 0, infos[0..fields_count]),
        write(images.set, 1, infos[fields_count..]),
    }, null);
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

/// Of images only the simulation touches.
const unread = std.math.maxInt(u32);

fn create(context: *const Context, allocator: *GpuAllocator, extent: vk.Extent2D, format: vk.Format, levels: u32, usage: vk.ImageUsageFlags, slot: u32) Error!PassImage {
    return .init(context, allocator, .{ .extent = extent, .format = format, .levels = levels, .usage = usage, .slot = slot, .pass = "ground fog" });
}

fn levelView(vkd: vk.DeviceProxy, image: vk.Image, level: u32) Error!vk.ImageView {
    return vkd.createImageView(&.{
        .image = image,
        .view_type = .@"2d",
        .format = field_format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = .{ .color = true }, .base_mip_level = level, .level_count = 1, .base_array_layer = 0, .layer_count = 1 },
    }, null) catch |err| return failed("creating a level's view", err);
}

fn destroyViews(vkd: vk.DeviceProxy, views: []const vk.ImageView) void {
    for (views) |view| if (view != .null) vkd.destroyImageView(view, null);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "ground fog: {s} failed: {t}", .{ what, err });
    return error.TargetCreateFailed;
}

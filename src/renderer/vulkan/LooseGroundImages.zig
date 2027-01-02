//! What loose ground is kept in: images of its floors and their baked light,
//! a place in them for each sheet; and the heights of what was pressed into it
//! with the images made of them, a place for each tile. All written by
//! `shaders/loose_ground_sim.slang` through one descriptor set. The images stay
//! in the general layout.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const barrier = @import("barrier.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const PassImage = @import("PassImage.zig");
const Textures = @import("Textures.zig");
const LooseGround = @import("../LooseGround.zig");
const LooseGroundTiles = @import("../LooseGroundTiles.zig");

const log = core.log;

/// Free with `deinit` once the GPU is done with them. Main thread only.
pub const LooseGroundImages = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = PassImage.Error || GpuBuffer.Error;

/// The images, each at the set's binding of its number, in `shaders/loose_ground_sim.slang` too.
pub const Image = enum {
    /// Per sample: height, where it is cut off, and how far away and deep the next step down is.
    floors,
    /// Per sample, how much of the ground it gets.
    shares,
    /// Per sample, how far away and deep the next deep ledge is, and where it is cut off by its other line.
    cliffs,
    /// Per sample, the baked light there, as `WorldPass.LightmapSlots` has it.
    light,
    sky_color,
    sky_direction,
    /// Per cell: height over untouched, how packed, and the height's slopes.
    drawn,
    /// Per `shade_cells` cells along each side, the horizons, as `Relief` has them.
    even,
    odd,
    /// Per sample, as `light`, what of it is from lamps.
    lamps,

    fn format(image: Image) vk.Format {
        return switch (image) {
            .floors, .cliffs, .drawn => .r16g16b16a16_sfloat,
            .shares => .r16_sfloat,
            .light, .sky_color, .lamps => .b10g11r11_ufloat_pack32,
            .sky_direction, .even, .odd => .r8g8b8a8_unorm,
        };
    }

    /// How large it is, with so many rows of sheets and cells to a texel of shade.
    fn extent(image: Image, rows: u32, shade_cells: u32) vk.Extent2D {
        return switch (image) {
            .drawn => tilesExtent(slotSide(1)),
            .even, .odd => tilesExtent(slotSide(shade_cells)),
            else => .{ .width = sheets_per_row * LooseGround.sheet_side, .height = rows * LooseGround.sheet_side },
        };
    }

    fn tilesExtent(side: u32) vk.Extent2D {
        return .{ .width = slots_per_row * side, .height = slots_per_row * side };
    }
};
pub const image_count = std.enums.values(Image).len;

/// Along each side of a block. Must match `block_cells` in `shaders/loose_ground.slang`.
pub const block_cells = 8;
const blocks_per_tile = (LooseGroundTiles.tile_cells / block_cells) * (LooseGroundTiles.tile_cells / block_cells);
/// Texels of a tile's place round its own. Must match `slot_edge` in `shaders/loose_ground.slang`.
const slot_edge = 2;
/// How many places a row has. The first must match `sheets_per_row`, the second `slots_per_row` in `shaders/loose_ground.slang`.
const sheets_per_row = 128;
const slots_per_row = 64;

/// Of the descriptor sets.
pub fn createLayout(vkd: vk.DeviceProxy) Error!vk.DescriptorSetLayout {
    var bindings: [image_count]vk.DescriptorSetLayoutBinding = undefined;
    for (&bindings, 0..) |*binding, i| binding.* = .{ .binding = @intCast(i), .descriptor_type = .storage_image, .descriptor_count = 1, .stage_flags = .{ .compute = true } };
    return vkd.createDescriptorSetLayout(&.{ .binding_count = bindings.len, .p_bindings = &bindings }, null) catch |err| failed("creating a descriptor set layout", err);
}

images: std.EnumArray(Image, PassImage),
/// Of sheets.
rows: u32,
/// How many cells along each side have one texel of `Image.even` and `Image.odd`.
shade_cells: u32,
/// The heights of the tiles' cells, and those of the next step.
cells: GpuBuffer,
next_cells: GpuBuffer,
/// What the cells are drawn as, on their way to what they hold.
shown: GpuBuffer,
/// Per block of cells, whether anything but untouched ground is in it.
touched: GpuBuffer,
pool: vk.DescriptorPool,
set: vk.DescriptorSet,

/// With places for `sheet_count` sheets, and all tiles there can be, with a texel
/// of shade for `shade_cells` cells along each side, a power of 2. `slots` are free
/// ones among `Textures.looseGroundDescriptor`s.
pub fn init(context: *const Context, allocator: *GpuAllocator, textures: *const Textures, layout: vk.DescriptorSetLayout, sheet_count: usize, shade_cells: u32, slots: [image_count]u32) Error!LooseGroundImages {
    const vkd = context.device.api();
    var images: std.EnumArray(Image, PassImage) = undefined;
    var made: usize = 0;
    errdefer for (images.values[0..made]) |*image| image.deinit(context, allocator);
    const rows: u32 = @intCast(@max((sheet_count + sheets_per_row - 1) / sheets_per_row, 1));
    for (std.enums.values(Image), slots) |which, slot| {
        images.set(which, try .init(context, allocator, .{
            .extent = which.extent(rows, shade_cells),
            .format = which.format(),
            .usage = .{ .storage = true, .sampled = true },
            .slot = slot,
            .pass = "loose ground",
        }));
        made += 1;
    }
    const cell_count = LooseGroundTiles.slots_max * LooseGroundTiles.tile_cells * LooseGroundTiles.tile_cells;
    var cells: GpuBuffer = try .init(context, allocator, cell_count * @sizeOf(u32), .device_local, "loose ground cells");
    errdefer cells.deinit(context, allocator);
    var next_cells: GpuBuffer = try .init(context, allocator, cell_count * @sizeOf(u32), .device_local, "loose ground's next cells");
    errdefer next_cells.deinit(context, allocator);
    var shown: GpuBuffer = try .init(context, allocator, cell_count * @sizeOf(u32), .device_local, "loose ground's shown cells");
    errdefer shown.deinit(context, allocator);
    var touched: GpuBuffer = try .init(context, allocator, LooseGroundTiles.slots_max * blocks_per_tile * @sizeOf(u32), .device_local, "loose ground's touched blocks");
    errdefer touched.deinit(context, allocator);
    const pool_sizes = [_]vk.DescriptorPoolSize{.{ .type = .storage_image, .descriptor_count = image_count }};
    const pool = vkd.createDescriptorPool(&.{ .max_sets = 1, .pool_size_count = pool_sizes.len, .p_pool_sizes = &pool_sizes }, null) catch |err| return failed("creating a descriptor pool", err);
    errdefer vkd.destroyDescriptorPool(pool, null);
    var set: vk.DescriptorSet = .null;
    vkd.allocateDescriptorSets(&.{ .descriptor_pool = pool, .descriptor_set_count = 1, .p_set_layouts = &.{layout} }, (&set)[0..1]) catch |err| return failed("allocating a descriptor set", err);

    const result: LooseGroundImages = .{ .images = images, .rows = rows, .shade_cells = shade_cells, .cells = cells, .next_cells = next_cells, .shown = shown, .touched = touched, .pool = pool, .set = set };
    result.writeSet(vkd);
    for (&result.images.values) |*image| textures.writePassImage(vkd, Textures.looseGroundDescriptor(image.slot), image.view, .general);
    log.debug(.render, "loose ground of {d} sheets", .{sheet_count});
    return result;
}

pub fn deinit(all: *LooseGroundImages, context: *const Context, allocator: *GpuAllocator) void {
    context.device.api().destroyDescriptorPool(all.pool, null);
    all.cells.deinit(context, allocator);
    all.next_cells.deinit(context, allocator);
    all.shown.deinit(context, allocator);
    all.touched.deinit(context, allocator);
    for (&all.images.values) |*image| image.deinit(context, allocator);
}

/// How many texels along each side a tile's place has in an image with one for `cells` cells. Must match `slotSide` in
/// `shaders/loose_ground.slang`.
pub fn slotSide(cells: u32) u32 {
    return LooseGroundTiles.tile_cells / cells + 2 * slot_edge;
}

/// How many rows of sheets the images have.
pub fn sheetRows(all: *const LooseGroundImages) u32 {
    return all.rows;
}

/// Where shaders find `which` among the bindless textures.
pub fn descriptor(all: *const LooseGroundImages, which: Image) u32 {
    return Textures.looseGroundDescriptor(all.images.getPtrConst(which).slot);
}

/// Puts images never used before in the general layout for compute shaders.
pub fn readyLayouts(all: *const LooseGroundImages, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    for (&all.images.values) |*image| barrier.transition(vkd, command_buffer, image.handle, .{
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true },
        .old_layout = .undefined,
        .new_layout = .general,
    });
}

fn writeSet(all: *const LooseGroundImages, vkd: vk.DeviceProxy) void {
    var infos: [image_count]vk.DescriptorImageInfo = undefined;
    var writes: [image_count]vk.WriteDescriptorSet = undefined;
    for (&infos, &writes, &all.images.values, 0..) |*info, *write, *image, binding| {
        info.* = .{ .sampler = .null, .image_view = image.view, .image_layout = .general };
        write.* = .{
            .dst_set = all.set,
            .dst_binding = @intCast(binding),
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = .storage_image,
            .p_image_info = info[0..1],
            .p_buffer_info = &.{},
            .p_texel_buffer_view = &.{},
        };
    }
    vkd.updateDescriptorSets(&writes, null);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "loose ground: {s} failed: {t}", .{ what, err });
    return error.TargetCreateFailed;
}

comptime {
    std.debug.assert(slots_per_row * slots_per_row == LooseGroundTiles.slots_max);
}

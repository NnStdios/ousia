//! Every texture on the GPU, bindless: one descriptor set holds an array
//! of all of them, and a texture's handle index is its slot in that array,
//! so shaders pick a texture by index and nothing rebinds per texture.
//! Slot 0 is always a 1x1 white texture, which solid quads sample.
//! Cubemaps sit in an array of their own at the same slots, so a slot is
//! either a 2D texture or a cube, and shaders know which they want.
//! After the textures come the slots of frame targets (`Targets`).
//! Shadow maps (`ShadowImages`) have an array and a comparing sampler of their own.
//! Beside the array sit samplers: one clamping for 2D, one clamping that
//! magnifies to sharp squares, for pixel art, and one with anisotropic
//! filtering for each way materials wrap their images.
//! Uploads are recorded into the next frame (`record`), and a destroyed
//! texture is freed once no frame in flight can still sample it (`collect`),
//! so nothing here waits for the GPU.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const zpool = @import("zpool");
const slot_pool = @import("slot_pool.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const FrameSync = @import("FrameSync.zig");
const UploadQueue = @import("UploadQueue.zig");
const Frame = @import("../Frame.zig");
const Material = @import("../Material.zig");
const Sky = @import("../Sky.zig");
const Texture = @import("../Texture.zig");
const noise_image = @import("../noise_image.zig");

const log = core.log;

/// Owns every texture, the descriptor set, and the sampler; free with
/// `deinit` once the GPU is idle. Main thread only.
pub const Textures = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{ TextureCreateFailed, TooManyTextures } || UploadQueue.Error;

/// Update failures; the reason is logged before returning.
pub const UpdateError = error{InvalidTextureUpdate} || UploadQueue.Error;

/// What a slot holds.
const Slot = struct {
    image: vk.Image,
    view: vk.ImageView,
    allocation: GpuAllocator.Allocation,
    width: u32,
    height: u32,
    format: Texture.Format,
    level_count: u32,
    /// 6 for a cubemap, else 1.
    layer_count: u32 = 1,
    /// False for a cubemap no frame has written yet, which nothing may sample.
    written: bool = true,
    /// Frames submitted when it was destroyed; set while it waits to be freed.
    destroyed_at: ?u64 = null,
};

/// Handles from this pool are exactly `Texture.Handle`.
const Slots = zpool.Pool(Texture.index_bits, Texture.generation_bits, Texture, Slot);

/// How many frame targets can have a descriptor: several frames' worth, as a resize leaves old ones behind for a while.
pub const targets_max = 4 * Frame.targets_max;
/// Where shaders read `noise_image`, once `createNoise` was called; must match `noise_slot` in `shaders/scene.slang`.
const noise_descriptor = Texture.max_count + targets_max;
comptime {
    std.debug.assert(noise_descriptor == 4608);
}
/// How many images glass reads can have a descriptor; see `GlassTargets`.
pub const glass_images_max = 48;
/// Where glass images' descriptors start, after the noise.
const glass_descriptor_first = noise_descriptor + 1;
/// How many tables the sky has; see `SkyPass`.
pub const sky_tables = 3;
/// Where the sky's tables' descriptors start, after the glass images.
const sky_descriptor_first = glass_descriptor_first + glass_images_max;
/// How many images of surfaces scattering light inside can have a descriptor; see `SubsurfaceTargets`.
pub const subsurface_images_max = 24;
/// Where their descriptors start, after the sky's tables.
const subsurface_descriptor_first = sky_descriptor_first + sky_tables;
/// How many images of ground fog can have a descriptor: a few fogs' worth
/// more than are drawn, as new ones leave old ones behind for a while.
pub const ground_fog_images_max = 48;
/// Where their descriptors start, after the subsurface images.
const ground_fog_descriptor_first = subsurface_descriptor_first + subsurface_images_max;
/// How many images of fog worked out at half resolution can have a descriptor; see `GroundFogTargets`.
pub const ground_fog_half_images_max = 8;
/// Where their descriptors start, after the other images of ground fog.
const ground_fog_half_descriptor_first = ground_fog_descriptor_first + ground_fog_images_max;
/// How many images of loose ground can have a descriptor: a few grounds'
/// worth, as a new one leaves the old one behind for a while; see `LooseGroundImages`.
pub const loose_ground_images_max = 32;
/// Where their descriptors start, after the fog worked out at half resolution.
const loose_ground_descriptor_first = ground_fog_half_descriptor_first + ground_fog_half_images_max;
/// Textures, targets, the noise, glass images, the sky's tables, subsurface images, ground fog's, and loose ground's.
const descriptor_count = loose_ground_descriptor_first + loose_ground_images_max;

/// The texture-array binding in the set; must match `shaders/ousia_quad.slang`.
const textures_binding = 0;
/// The clamping sampler binding in the set; must match `shaders/ousia_quad.slang` and `shaders/world.slang`.
const sampler_binding = 1;
/// The material samplers' binding in the set; must match `shaders/scene.slang`.
const material_samplers_binding = 2;
/// The nearest sampler's binding in the set; must match `shaders/ousia_quad.slang`.
const nearest_sampler_binding = 3;
/// The cubemap-array binding in the set; must match `shaders/scene.slang` and `shaders/ousia_fullscreen.slang`.
const cubes_binding = 4;
/// The shadow-map-array binding in the set; must match `shaders/sun_shadows.slang`.
const shadow_maps_binding = 5;
/// The comparing sampler's binding in the set; must match `shaders/sun_shadows.slang`.
const shadow_sampler_binding = 6;
/// How many shadow maps can have a descriptor: the static and moving ones of
/// each sun and of all dynamic lights, several frames' worth, as a new size leaves old ones behind for a while.
pub const shadow_maps_max = 4 * 2 * (Sky.shadowed_suns_max + 1);
/// The most anisotropic filtering used; GPUs cap it at 16 anyway.
const anisotropy_max = 16;

/// How many ways materials wrap images.
pub const material_sampler_count: u32 = wrap_modes.len * wrap_modes.len;
/// In the order of `Material.Wrap`.
const wrap_modes = [_]vk.SamplerAddressMode{ .repeat, .clamp_to_edge, .mirrored_repeat };

slots: Slots,
uploads: UploadQueue,
/// Destroyed textures not freed yet, so `collect` skips its scan when none are.
dying_count: u32 = 0,
sampler: vk.Sampler,
/// In the order of `materialSampler`.
material_samplers: [material_sampler_count]vk.Sampler,
nearest_sampler: vk.Sampler,
/// Gives how much of the depths around a point are not nearer than it.
shadow_sampler: vk.Sampler,
set_layout: vk.DescriptorSetLayout,
descriptor_pool: vk.DescriptorPool,
/// Bound once per frame; every texture is in it.
set: vk.DescriptorSet,
white: Texture,
/// Null until `createNoise`.
noise: ?Texture = null,

/// Creates the descriptor set and the white texture. `context` must
/// outlive the store; `gpa` owns the slot storage.
pub fn init(gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) Error!Textures {
    const vkd = context.device.api();
    var slots = slot_pool.init(Slots, gpa) catch return failed("reserving texture slots", error.OutOfMemory);
    errdefer slots.deinit();
    var uploads: UploadQueue = .init(gpa);
    errdefer uploads.deinit(context, allocator);

    const sampler = try createSampler(vkd, .linear, .clamp_to_edge, .clamp_to_edge, 1);
    errdefer vkd.destroySampler(sampler, null);
    const anisotropy = @min(anisotropy_max, context.gpu.properties.limits.max_sampler_anisotropy);
    const material_samplers = try createMaterialSamplers(vkd, anisotropy);
    errdefer for (material_samplers) |material_sampler| vkd.destroySampler(material_sampler, null);
    const nearest_sampler = try createSampler(vkd, .nearest, .clamp_to_edge, .clamp_to_edge, 1);
    errdefer vkd.destroySampler(nearest_sampler, null);
    const shadow_sampler = try createShadowSampler(vkd);
    errdefer vkd.destroySampler(shadow_sampler, null);

    const set_layout = try createSetLayout(vkd, &sampler, &material_samplers, &nearest_sampler, &shadow_sampler);
    errdefer vkd.destroyDescriptorSetLayout(set_layout, null);
    const pool_sizes = [_]vk.DescriptorPoolSize{
        .{ .type = .sampled_image, .descriptor_count = descriptor_count + Texture.max_count + shadow_maps_max },
        .{ .type = .sampler, .descriptor_count = 3 + material_sampler_count },
    };
    const descriptor_pool = vkd.createDescriptorPool(&.{
        .flags = .{ .update_after_bind = true },
        .max_sets = 1,
        .pool_size_count = pool_sizes.len,
        .p_pool_sizes = &pool_sizes,
    }, null) catch |err| return failed("creating the texture descriptor pool", err);
    errdefer vkd.destroyDescriptorPool(descriptor_pool, null);
    var set: vk.DescriptorSet = undefined;
    vkd.allocateDescriptorSets(&.{
        .descriptor_pool = descriptor_pool,
        .descriptor_set_count = 1,
        .p_set_layouts = @ptrCast(&set_layout),
    }, @ptrCast(&set)) catch |err| return failed("allocating the texture descriptor set", err);

    var textures: Textures = .{
        .slots = slots,
        .uploads = uploads,
        .sampler = sampler,
        .material_samplers = material_samplers,
        .nearest_sampler = nearest_sampler,
        .shadow_sampler = shadow_sampler,
        .set_layout = set_layout,
        .descriptor_pool = descriptor_pool,
        .set = set,
        .white = undefined,
    };
    const white_pixel = [_]u8{ 255, 255, 255, 255 };
    textures.white = try textures.create(context, allocator, .{
        .width = 1,
        .height = 1,
        .format = .rgba8_unorm,
        .levels = &.{&white_pixel},
        .name = "white",
    });
    std.debug.assert(textures.white.handle.index() == 0);
    return textures;
}

/// Destroys every texture, dying ones included, then the descriptor set,
/// samplers, and upload queue. The GPU must be idle.
pub fn deinit(textures: *Textures, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    var live = textures.slots.liveHandles();
    while (live.next()) |handle| destroySlot(vkd, allocator, textures.slots.getColumnsAssumeLive(handle));
    textures.slots.deinit();
    vkd.destroyDescriptorPool(textures.descriptor_pool, null);
    vkd.destroyDescriptorSetLayout(textures.set_layout, null);
    vkd.destroySampler(textures.sampler, null);
    for (textures.material_samplers) |material_sampler| vkd.destroySampler(material_sampler, null);
    vkd.destroySampler(textures.nearest_sampler, null);
    vkd.destroySampler(textures.shadow_sampler, null);
    textures.uploads.deinit(context, allocator);
}

/// Creates a texture from `desc` and queues its pixels for the next frame,
/// which may already draw it. Safe while frames are in flight.
pub fn create(textures: *Textures, context: *const Context, allocator: *GpuAllocator, desc: Texture.Desc) Error!Texture {
    var levels_buf: [UploadQueue.max_levels]UploadQueue.Level = undefined;
    const levels = try checkLevels(desc, &levels_buf);
    const vkd = context.device.api();
    const format = vulkanFormat(desc.format);
    const image = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = format,
        .extent = .{ .width = desc.width, .height = desc.height, .depth = 1 },
        .mip_levels = @intCast(levels.len),
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .sampled = true, .transfer_dst = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating a texture image", err);
    errdefer vkd.destroyImage(image, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(image), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(image, allocation.memory, allocation.offset) catch |err| return failed("binding texture memory", err);

    const view = vkd.createImageView(&.{
        .image = image,
        .view_type = .@"2d",
        .format = format,
        .components = swizzle(desc.format),
        .subresource_range = .{
            .aspect_mask = .{ .color = true },
            .base_mip_level = 0,
            .level_count = @intCast(levels.len),
            .base_array_layer = 0,
            .layer_count = 1,
        },
    }, null) catch |err| return failed("creating a texture view", err);
    errdefer vkd.destroyImageView(view, null);

    try textures.uploads.fill(image, levels);
    errdefer textures.uploads.cancel(image);
    const handle = textures.slots.add(.{
        .image = image,
        .view = view,
        .allocation = allocation,
        .width = desc.width,
        .height = desc.height,
        .format = desc.format,
        .level_count = @intCast(levels.len),
    }) catch {
        log.err(.render, "cannot create texture {s}: all {d} texture slots are in use", .{ desc.name, Texture.max_count });
        return error.TooManyTextures;
    };
    textures.writeDescriptor(vkd, handle.index(), view);
    log.debug(.render, "texture {s}: {d}x{d}, {d} levels, slot {d}", .{ desc.name, desc.width, desc.height, levels.len, handle.index() });
    return .{ .handle = handle };
}

/// Creates an unwritten cubemap for frames to draw; see `Texture.CubeDesc`.
pub fn createCube(textures: *Textures, context: *const Context, allocator: *GpuAllocator, desc: Texture.CubeDesc) Error!Texture {
    if (desc.size == 0 or desc.level_count == 0 or desc.level_count > Texture.levelsOf(desc.size)) {
        log.err(.render, "cubemap {s}: invalid size {d} with {d} levels", .{ desc.name, desc.size, desc.level_count });
        return error.TextureCreateFailed;
    }
    const vkd = context.device.api();
    const format = vulkanFormat(.rgba16_float);
    const image = vkd.createImage(&.{
        .flags = .{ .cube_compatible = true },
        .image_type = .@"2d",
        .format = format,
        .extent = .{ .width = desc.size, .height = desc.size, .depth = 1 },
        .mip_levels = desc.level_count,
        .array_layers = 6,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .sampled = true, .transfer_dst = true, .transfer_src = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating a cubemap image", err);
    errdefer vkd.destroyImage(image, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(image), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(image, allocation.memory, allocation.offset) catch |err| return failed("binding cubemap memory", err);
    const view = vkd.createImageView(&.{
        .image = image,
        .view_type = .cube,
        .format = format,
        .components = swizzle(.rgba16_float),
        .subresource_range = .{
            .aspect_mask = .{ .color = true },
            .base_mip_level = 0,
            .level_count = desc.level_count,
            .base_array_layer = 0,
            .layer_count = 6,
        },
    }, null) catch |err| return failed("creating a cubemap view", err);
    errdefer vkd.destroyImageView(view, null);
    const handle = textures.slots.add(.{
        .image = image,
        .view = view,
        .allocation = allocation,
        .width = desc.size,
        .height = desc.size,
        .format = .rgba16_float,
        .level_count = desc.level_count,
        .layer_count = 6,
        .written = false,
    }) catch {
        log.err(.render, "cannot create cubemap {s}: all {d} texture slots are in use", .{ desc.name, Texture.max_count });
        return error.TooManyTextures;
    };
    textures.writeDescriptorAt(vkd, cubes_binding, handle.index(), view);
    log.debug(.render, "cubemap {s}: {d} px, {d} levels, slot {d}", .{ desc.name, desc.size, desc.level_count, handle.index() });
    return .{ .handle = handle };
}

/// How many mip levels live `texture` has, or null for a destroyed one.
pub fn levelCount(textures: *const Textures, texture: Texture) ?u32 {
    const slot = textures.liveSlot(texture) orelse return null;
    return slot.level_count;
}

/// What `Frame.keep` writes into: a live cubemap's image.
pub const CubeTarget = struct {
    image: vk.Image,
    size: u32,
    level_count: u32,
    /// Whether a frame wrote it before; set it once one has.
    written: *bool,
};

/// The image of `texture` if it is a live cubemap.
pub fn cubeTarget(textures: *Textures, texture: Texture) ?CubeTarget {
    const slot = textures.slots.getColumnsIfLive(texture.handle) orelse return null;
    if (slot.destroyed_at != null or slot.layer_count != 6) return null;
    return .{
        .image = slot.image,
        .size = slot.width,
        .level_count = slot.level_count,
        .written = textures.slots.getColumnPtrAssumeLive(texture.handle, .written),
    };
}

/// The cube-array slot to sample for `texture`, or null when it is not a
/// live cubemap a frame has written.
pub fn cubeIndex(textures: *const Textures, texture: Texture) ?u32 {
    const slot = textures.slots.getColumnsIfLive(texture.handle) orelse return null;
    if (slot.destroyed_at != null or slot.layer_count != 6 or !slot.written) return null;
    return texture.handle.index();
}

/// Creates the noise surface shaders read, unless it was before. `gpa` is
/// only used during the call.
pub fn createNoise(textures: *Textures, gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator) Error!void {
    if (textures.noise != null) return;
    const pixels = gpa.create([noise_image.byte_count]u8) catch return failed("making noise", error.OutOfMemory);
    defer gpa.destroy(pixels);
    noise_image.fill(pixels);
    const noise = try textures.create(context, allocator, .{
        .width = noise_image.size,
        .height = noise_image.size,
        .format = .rgba8_unorm,
        .levels = &.{pixels},
        .name = "noise",
    });
    textures.writeDescriptor(context.device.api(), noise_descriptor, textures.liveSlot(noise).?.view);
    textures.noise = noise;
}

/// Queues `pixels` (tightly packed rows of `region`, in `texture`'s format)
/// for the next frame, which draws the new contents. Updates of one texture
/// apply in call order.
pub fn update(textures: *Textures, texture: Texture, region: Texture.Region, pixels: []const u8) UpdateError!void {
    const slot = textures.liveSlot(texture) orelse {
        log.err(.render, "updating texture {f}, which was destroyed", .{texture.handle});
        return error.InvalidTextureUpdate;
    };
    try checkRegion(slot, region, pixels.len);
    try textures.uploads.update(slot.image, slot.level_count, .{
        .x = region.x,
        .y = region.y,
        .width = region.width,
        .height = region.height,
        .level = region.level,
    }, pixels);
}

/// Stops `texture` being drawn at once and frees it once frames submitted
/// so far (`submitted`) are done with it. A stale handle is logged and ignored.
pub fn destroy(textures: *Textures, texture: Texture, submitted: u64) void {
    if (texture.handle.id == textures.white.handle.id) {
        log.warn(.render, "the built-in white texture cannot be destroyed", .{});
        return;
    }
    const slot = textures.liveSlot(texture) orelse {
        log.warn(.render, "destroying texture {f}, which was already destroyed", .{texture.handle});
        return;
    };
    textures.uploads.cancel(slot.image);
    textures.slots.getColumnPtrAssumeLive(texture.handle, .destroyed_at).* = submitted;
    textures.dying_count += 1;
}

/// Frees destroyed textures no frame can still sample. Call after waiting
/// for the fence of the frame about to record, `submitted` frames in.
pub fn collect(textures: *Textures, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    if (textures.dying_count == 0) return;
    const vkd = context.device.api();
    var live = textures.slots.liveHandles();
    while (live.next()) |handle| {
        const slot = textures.slots.getColumnsAssumeLive(handle);
        const destroyed_at = slot.destroyed_at orelse continue;
        if (!FrameSync.isRetired(destroyed_at, submitted)) continue;
        destroySlot(vkd, allocator, slot);
        textures.slots.removeAssumeLive(handle);
        textures.dying_count -= 1;
    }
}

/// Records every queued upload into `command_buffer`, staged through frame
/// `frame_index`'s buffer; see `UploadQueue.record`.
pub fn record(textures: *Textures, context: *const Context, allocator: *GpuAllocator, command_buffer: vk.CommandBuffer, frame_index: usize) UploadQueue.Error!void {
    return textures.uploads.record(context, allocator, command_buffer, frame_index);
}

/// The descriptor-array slot to sample for `texture`: the white texture
/// for null, and null for a handle that is destroyed or a cubemap.
pub fn descriptorIndex(textures: *const Textures, texture: ?Texture) ?u32 {
    return slotIndex(&textures.slots, texture);
}

/// The index in the material samplers of the one wrapping by `wrap_u` and `wrap_v`.
pub fn materialSampler(wrap_u: Material.Wrap, wrap_v: Material.Wrap) u32 {
    const modes: u32 = wrap_modes.len;
    const u: u32 = @backingInt(wrap_u);
    const v: u32 = @backingInt(wrap_v);
    return v * modes + u;
}

/// The descriptor-array slot of target slot `slot`, under `targets_max`.
pub fn targetDescriptor(slot: u32) u32 {
    return Texture.max_count + slot;
}

/// Points target slot `slot` at `view`. No frame in flight may be using it.
pub fn writeTarget(textures: *const Textures, vkd: vk.DeviceProxy, slot: u32, view: vk.ImageView) void {
    textures.writeDescriptor(vkd, targetDescriptor(slot), view);
}

/// The descriptor-array slot of glass image slot `slot`, under `glass_images_max`.
pub fn glassDescriptor(slot: u32) u32 {
    return glass_descriptor_first + slot;
}

/// The descriptor-array slot of subsurface image slot `slot`, under `subsurface_images_max`.
pub fn subsurfaceDescriptor(slot: u32) u32 {
    return subsurface_descriptor_first + slot;
}

/// The descriptor-array slot of ground fog image slot `slot`, under `ground_fog_images_max`.
pub fn groundFogDescriptor(slot: u32) u32 {
    return ground_fog_descriptor_first + slot;
}

/// The descriptor-array slot of half resolution fog image slot `slot`, under `ground_fog_half_images_max`.
pub fn groundFogHalfDescriptor(slot: u32) u32 {
    return ground_fog_half_descriptor_first + slot;
}

/// The descriptor-array slot of loose ground image slot `slot`, under `loose_ground_images_max`.
pub fn looseGroundDescriptor(slot: u32) u32 {
    return loose_ground_descriptor_first + slot;
}

/// Points `descriptor`, from `glassDescriptor` or another pass's, at `view`,
/// sampled in `layout`. No frame in flight may be using it.
pub fn writePassImage(textures: *const Textures, vkd: vk.DeviceProxy, descriptor: u32, view: vk.ImageView, layout: vk.ImageLayout) void {
    textures.writeDescriptorIn(vkd, textures_binding, descriptor, view, layout);
}

/// The descriptor-array slot of sky table `table`, under `sky_tables`.
pub fn skyDescriptor(table: u32) u32 {
    return sky_descriptor_first + table;
}

/// Points sky table `table` at `view`, sampled in the general layout. No frame in flight may be using it.
pub fn writeSky(textures: *const Textures, vkd: vk.DeviceProxy, table: u32, view: vk.ImageView) void {
    textures.writeDescriptorIn(vkd, textures_binding, skyDescriptor(table), view, .general);
}

/// Points shadow map slot `slot`, under `shadow_maps_max`, at `view`, a 2D
/// array of depths. No frame in flight may be using it.
pub fn writeShadowMap(textures: *const Textures, vkd: vk.DeviceProxy, slot: u32, view: vk.ImageView) void {
    std.debug.assert(slot < shadow_maps_max);
    textures.writeDescriptorAt(vkd, shadow_maps_binding, slot, view);
}

fn liveSlot(textures: *const Textures, texture: Texture) ?Slot {
    const slot = textures.slots.getColumnsIfLive(texture.handle) orelse return null;
    return if (slot.destroyed_at == null) slot else null;
}

fn slotIndex(slots: *const Slots, texture: ?Texture) ?u32 {
    const handle = (texture orelse return 0).handle;
    const slot = slots.getColumnsIfLive(handle) orelse return null;
    if (slot.destroyed_at != null or slot.layer_count != 1) return null;
    return handle.index();
}

fn destroySlot(vkd: vk.DeviceProxy, allocator: *GpuAllocator, slot: Slot) void {
    vkd.destroyImageView(slot.view, null);
    vkd.destroyImage(slot.image, null);
    allocator.free(slot.allocation);
}

fn writeDescriptor(textures: *const Textures, vkd: vk.DeviceProxy, index: u32, view: vk.ImageView) void {
    textures.writeDescriptorAt(vkd, textures_binding, index, view);
}

fn writeDescriptorAt(textures: *const Textures, vkd: vk.DeviceProxy, binding: u32, index: u32, view: vk.ImageView) void {
    textures.writeDescriptorIn(vkd, binding, index, view, .shader_read_only_optimal);
}

fn writeDescriptorIn(textures: *const Textures, vkd: vk.DeviceProxy, binding: u32, index: u32, view: vk.ImageView, layout: vk.ImageLayout) void {
    const image_info = [_]vk.DescriptorImageInfo{.{
        .sampler = .null,
        .image_view = view,
        .image_layout = layout,
    }};
    vkd.updateDescriptorSets(&.{.{
        .dst_set = textures.set,
        .dst_binding = binding,
        .dst_array_element = index,
        .descriptor_count = image_info.len,
        .descriptor_type = .sampled_image,
        .p_image_info = &image_info,
        .p_buffer_info = &.{},
        .p_texel_buffer_view = &.{},
    }}, null);
}

/// A sampler that magnifies by `mag_filter`, trilinear below full size and
/// anisotropic when `anisotropy` is over 1.
fn createSampler(vkd: vk.DeviceProxy, mag_filter: vk.Filter, address_mode_u: vk.SamplerAddressMode, address_mode_v: vk.SamplerAddressMode, anisotropy: f32) Error!vk.Sampler {
    return vkd.createSampler(&.{
        .mag_filter = mag_filter,
        .min_filter = .linear,
        .mipmap_mode = .linear,
        .address_mode_u = address_mode_u,
        .address_mode_v = address_mode_v,
        .address_mode_w = .clamp_to_edge,
        .mip_lod_bias = 0,
        .anisotropy_enable = if (anisotropy > 1) .true else .false,
        .max_anisotropy = anisotropy,
        .compare_enable = .false,
        .compare_op = .always,
        .min_lod = 0,
        .max_lod = vk.LOD_CLAMP_NONE,
        .border_color = .float_transparent_black,
        .unnormalized_coordinates = .false,
    }, null) catch |err| return failed("creating a texture sampler", err);
}

/// Compares with reverse depth, where nearer is greater and cleared depth 0
/// hides nothing, blending the results of the four nearest pixels.
fn createShadowSampler(vkd: vk.DeviceProxy) Error!vk.Sampler {
    return vkd.createSampler(&.{
        .mag_filter = .linear,
        .min_filter = .linear,
        .mipmap_mode = .nearest,
        .address_mode_u = .clamp_to_edge,
        .address_mode_v = .clamp_to_edge,
        .address_mode_w = .clamp_to_edge,
        .mip_lod_bias = 0,
        .anisotropy_enable = .false,
        .max_anisotropy = 1,
        .compare_enable = .true,
        .compare_op = .greater_or_equal,
        .min_lod = 0,
        .max_lod = 0,
        .border_color = .float_transparent_black,
        .unnormalized_coordinates = .false,
    }, null) catch |err| return failed("creating the shadow sampler", err);
}

fn createMaterialSamplers(vkd: vk.DeviceProxy, anisotropy: f32) Error![material_sampler_count]vk.Sampler {
    var samplers: [material_sampler_count]vk.Sampler = undefined;
    var created: usize = 0;
    errdefer for (samplers[0..created]) |sampler| vkd.destroySampler(sampler, null);
    for (wrap_modes) |wrap_v| {
        for (wrap_modes) |wrap_u| {
            samplers[created] = try createSampler(vkd, .linear, wrap_u, wrap_v, anisotropy);
            created += 1;
        }
    }
    return samplers;
}

fn createSetLayout(vkd: vk.DeviceProxy, sampler: *const vk.Sampler, material_samplers: *const [material_sampler_count]vk.Sampler, nearest_sampler: *const vk.Sampler, shadow_sampler: *const vk.Sampler) Error!vk.DescriptorSetLayout {
    const bindings = [_]vk.DescriptorSetLayoutBinding{
        .{
            .binding = textures_binding,
            .descriptor_type = .sampled_image,
            .descriptor_count = descriptor_count,
            // Compute too, for `GlassChain` copying the scene and `SkyPass` reading its tables,
            // and tessellation for overlays that raise surfaces.
            .stage_flags = .{ .vertex = true, .tessellation_control = true, .tessellation_evaluation = true, .fragment = true, .compute = true },
        },
        .{
            .binding = sampler_binding,
            .descriptor_type = .sampler,
            .descriptor_count = 1,
            // Compute too, for `SkyPass` reading its tables.
            .stage_flags = .{ .vertex = true, .fragment = true, .compute = true },
            .p_immutable_samplers = @ptrCast(sampler),
        },
        .{
            .binding = material_samplers_binding,
            .descriptor_type = .sampler,
            .descriptor_count = material_sampler_count,
            // Compute too, for `SkyPass` measuring the light of sky images and its tables,
            // and tessellation for overlays that raise surfaces.
            .stage_flags = .{ .vertex = true, .tessellation_control = true, .tessellation_evaluation = true, .fragment = true, .compute = true },
            .p_immutable_samplers = material_samplers,
        },
        .{
            .binding = nearest_sampler_binding,
            .descriptor_type = .sampler,
            .descriptor_count = 1,
            .stage_flags = .{ .fragment = true },
            .p_immutable_samplers = @ptrCast(nearest_sampler),
        },
        .{
            .binding = cubes_binding,
            .descriptor_type = .sampled_image,
            .descriptor_count = Texture.max_count,
            .stage_flags = .{ .fragment = true },
        },
        .{
            .binding = shadow_maps_binding,
            .descriptor_type = .sampled_image,
            .descriptor_count = shadow_maps_max,
            // Compute too, for `GroundFogSim`, as the sampler below.
            .stage_flags = .{ .fragment = true, .compute = true },
        },
        .{
            .binding = shadow_sampler_binding,
            .descriptor_type = .sampler,
            .descriptor_count = 1,
            .stage_flags = .{ .fragment = true, .compute = true },
            .p_immutable_samplers = @ptrCast(shadow_sampler),
        },
    };
    // Slots are written while frames that sample other slots are in flight,
    // and slots never written are never sampled.
    const binding_flags = [_]vk.DescriptorBindingFlags{
        .{ .update_after_bind = true, .update_unused_while_pending = true, .partially_bound = true },
        .{},
        .{},
        .{},
        .{ .update_after_bind = true, .update_unused_while_pending = true, .partially_bound = true },
        .{ .update_after_bind = true, .update_unused_while_pending = true, .partially_bound = true },
        .{},
    };
    const flags_info: vk.DescriptorSetLayoutBindingFlagsCreateInfo = .{
        .binding_count = binding_flags.len,
        .p_binding_flags = &binding_flags,
    };
    return vkd.createDescriptorSetLayout(&.{
        .p_next = &flags_info,
        .flags = .{ .update_after_bind_pool = true },
        .binding_count = bindings.len,
        .p_bindings = &bindings,
    }, null) catch |err| return failed("creating the texture descriptor set layout", err);
}

/// Checks that `region` lies inside its level and `len` bytes fill it.
/// Block-compressed textures cannot be updated.
fn checkRegion(slot: Slot, region: Texture.Region, len: usize) UpdateError!void {
    if (slot.layer_count != 1) {
        log.err(.render, "texture update of a cubemap, which only frames write", .{});
        return error.InvalidTextureUpdate;
    }
    if (slot.format.blockDimension() != 1) {
        log.err(.render, "texture update of a block-compressed {t} texture", .{slot.format});
        return error.InvalidTextureUpdate;
    }
    const width = Texture.levelSize(slot.width, region.level);
    const height = Texture.levelSize(slot.height, region.level);
    const inside = region.level < slot.level_count and region.width > 0 and region.height > 0 and
        region.width <= width and region.x <= width - region.width and
        region.height <= height and region.y <= height - region.height;
    const expected = slot.format.byteLength(region.width, region.height);
    if (!inside or len != expected) {
        log.err(.render, "texture update {d}x{d} at ({d},{d}) level {d} with {d} bytes does not fit a {d}x{d} texture", .{
            region.width, region.height, region.x, region.y, region.level, len, slot.width, slot.height,
        });
        return error.InvalidTextureUpdate;
    }
}

/// Checks that `desc` describes a valid mip chain and returns its levels.
fn checkLevels(desc: Texture.Desc, buf: *[UploadQueue.max_levels]UploadQueue.Level) Error![]const UploadQueue.Level {
    if (desc.width == 0 or desc.height == 0 or desc.levels.len == 0 or desc.levels.len > buf.len) {
        log.err(.render, "texture {s}: invalid size {d}x{d} with {d} levels", .{ desc.name, desc.width, desc.height, desc.levels.len });
        return error.TextureCreateFailed;
    }
    for (desc.levels, buf[0..desc.levels.len], 0..) |pixels, *level, i| {
        const width = Texture.levelSize(desc.width, @intCast(i));
        const height = Texture.levelSize(desc.height, @intCast(i));
        const expected = desc.format.byteLength(width, height);
        if (pixels.len != expected) {
            log.err(.render, "texture {s}: level {d} has {d} bytes, expected {d} for {d}x{d}", .{ desc.name, i, pixels.len, expected, width, height });
            return error.TextureCreateFailed;
        }
        level.* = .{ .width = width, .height = height, .pixels = pixels };
    }
    return buf[0..desc.levels.len];
}

fn vulkanFormat(format: Texture.Format) vk.Format {
    return switch (format) {
        .rgba8_srgb => .r8g8b8a8_srgb,
        .rgba8_unorm => .r8g8b8a8_unorm,
        .r8_coverage => .r8_unorm,
        .bc7_srgb => .bc7_srgb_block,
        .bc7_unorm => .bc7_unorm_block,
        .bc6h_ufloat => .bc6h_ufloat_block,
        .rgba16_float => .r16g16b16a16_sfloat,
    };
}

fn swizzle(format: Texture.Format) vk.ComponentMapping {
    return switch (format) {
        .rgba8_srgb, .rgba8_unorm, .bc7_srgb, .bc7_unorm, .bc6h_ufloat, .rgba16_float => .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .r8_coverage => .{ .r = .one, .g = .one, .b = .one, .a = .r },
    };
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "{s} failed: {t}", .{ what, err });
    return error.TextureCreateFailed;
}

const testing = std.testing;

const test_slot: Slot = .{
    .image = .null,
    .view = .null,
    .allocation = .{ .memory = .null, .offset = 0, .size = 0, .mapped = null, .block = null },
    .width = 8,
    .height = 4,
    .format = .rgba8_unorm,
    .level_count = 2,
};

test "a texture handle is rejected after free and after its slot is reused" {
    var slots = try Slots.initCapacity(testing.allocator, 2);
    defer slots.deinit();
    const white = try slots.add(test_slot);
    const first: Texture = .{ .handle = try slots.add(test_slot) };
    try testing.expectEqual(@as(?u32, first.handle.index()), slotIndex(&slots, first));

    slots.removeAssumeLive(first.handle);
    try testing.expectEqual(@as(?u32, null), slotIndex(&slots, first));

    const second: Texture = .{ .handle = try slots.add(test_slot) };
    try testing.expectEqual(first.handle.index(), second.handle.index());
    try testing.expectEqual(@as(?u32, null), slotIndex(&slots, first));
    try testing.expectEqual(@as(?u32, second.handle.index()), slotIndex(&slots, second));
    try testing.expectEqual(@as(?u32, 0), slotIndex(&slots, null));
    try testing.expectEqual(@as(u32, 0), white.index());
}

test "checkLevels accepts a full mip chain and rejects wrong sizes" {
    var buf: [UploadQueue.max_levels]UploadQueue.Level = undefined;
    const base: [4 * 2 * 4]u8 = @splat(0);
    const half: [2 * 1 * 4]u8 = @splat(0);
    const last: [1 * 1 * 4]u8 = @splat(0);
    const desc: Texture.Desc = .{ .width = 4, .height = 2, .format = .rgba8_srgb, .levels = &.{ &base, &half, &last }, .name = "test" };
    const levels = try checkLevels(desc, &buf);
    try testing.expectEqual(@as(usize, 3), levels.len);
    try testing.expectEqual(@as(u32, 1), levels[2].width);

    var wrong = desc;
    wrong.levels = &.{ &base, &last };
    try testing.expectError(error.TextureCreateFailed, checkLevels(wrong, &buf));
    wrong.levels = &.{};
    try testing.expectError(error.TextureCreateFailed, checkLevels(wrong, &buf));
}

test "a destroyed texture is never drawn" {
    var slots = try Slots.initCapacity(testing.allocator, 2);
    defer slots.deinit();
    const texture: Texture = .{ .handle = try slots.add(test_slot) };
    slots.getColumnPtrAssumeLive(texture.handle, .destroyed_at).* = 3;
    try testing.expectEqual(@as(?u32, null), slotIndex(&slots, texture));
}

test "checkRegion accepts rects inside the level and rejects the rest" {
    const level0: Texture.Region = .{ .x = 6, .y = 2, .width = 2, .height = 2 };
    try checkRegion(test_slot, level0, 2 * 2 * 4);
    try checkRegion(test_slot, .{ .x = 0, .y = 0, .width = 4, .height = 2, .level = 1 }, 4 * 2 * 4);
    const bad = [_]Texture.Region{
        .{ .x = 7, .y = 2, .width = 2, .height = 2 },
        .{ .x = 0, .y = 3, .width = 1, .height = 2 },
        .{ .x = 0, .y = 0, .width = 0, .height = 1 },
        .{ .x = 0, .y = 0, .width = 5, .height = 1, .level = 1 },
        .{ .x = 0, .y = 0, .width = 1, .height = 1, .level = 2 },
        .{ .x = std.math.maxInt(u32), .y = 0, .width = 2, .height = 1 },
    };
    for (bad) |region| {
        try testing.expectError(error.InvalidTextureUpdate, checkRegion(test_slot, region, @as(usize, region.width) * region.height * 4));
    }
    try testing.expectError(error.InvalidTextureUpdate, checkRegion(test_slot, level0, 15));
}

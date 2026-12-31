//! The sky (`Sky`) on the GPU: the atmosphere's tables and the sky's light
//! (`Light`), remade by `shaders/sky.slang`'s compute entries at the start of
//! a frame only when the sky changed, and the sky drawn behind each scene.
//! Scene shaders read the light through `Scene.sky`.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const ComputePipeline = @import("ComputePipeline.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const Textures = @import("Textures.zig");
const Sky = @import("../Sky.zig");

const log = core.log;

/// Owns its images, buffer, and pipelines; free with `deinit` once the GPU
/// is done with them. Main thread only.
pub const SkyPass = @This();

pub const Error = error{SkyFailed} || ComputePipeline.Error || GpuAllocator.Error;

/// Must match `SkyLight` in `shaders/scene.slang`.
const Light = extern struct {
    ambient: [4]f32,
    directional: [3][4]f32,
    sun_count: u32,
    baked_through: f32,
    share: f32,
    padding: u32 = 0,
    suns: [Sky.layers_max]Sun,
    /// Written by the CPU, unlike the rest.
    flash: Flash,
};

/// The end of `SkyLight` in `shaders/scene.slang`.
const Flash = extern struct {
    /// w is how bright its bolt is.
    light: [4]f32,
    /// w is the seed.
    direction: [4]f32,

    fn of(flash: Sky.Flash) Flash {
        return .{
            .light = flash.light ++ [1]f32{flash.bolt},
            .direction = .{ flash.direction.x, flash.direction.y, flash.direction.z, @floatFromInt(flash.seed) },
        };
    }
};

/// Must match `SkySun` in `shaders/scene.slang`.
const Sun = extern struct {
    light: [4]f32,
    direction: [4]f32,
};

/// Must match `Atmosphere` in `shaders/sky.slang`.
const Atmosphere = extern struct {
    rayleigh_scattering: [3]f32,
    rayleigh_height: f32,
    ozone_absorption: [3]f32,
    ozone_height: f32,
    ground_albedo: [3]f32,
    ozone_thickness: f32,
    mie_scattering: f32,
    mie_absorption: f32,
    mie_height: f32,
    mie_anisotropy: f32,
    view_height: f32,
    bottom: f32,
    top: f32,
    transmittance: u32,
    multiple_scattering: u32,
    sky_view: u32,
    padding: [2]u32 = @splat(0),
};

/// Must match `SkyLayer` in `shaders/sky.slang`; fields not of its kind are 0.
const Layer = extern struct {
    kind: Kind = .none,
    image: u32 = 0,
    mipmaps: u32 = 0,
    opacity: f32 = 0,
    color: [3]f32 = @splat(0),
    sun_cos_radius: f32 = 0,
    direction: [3]f32 = @splat(0),
    use: Use = .unbaked_only,
    world_to_image: [3][4]f32 = @splat(@splat(0)),
    baked: u32 = 0,
    optical_depth: f32 = 0,
    height: f32 = 0,
    colored: f32 = 0,
    drift: [2]f32 = @splat(0),
    light_gain: f32 = 0,
    padding2: u32 = 0,

    /// Must match the `layer_` constants in `shaders/sky.slang`.
    const Kind = enum(u32) { none, atmosphere, image, sun, clouds };

    /// `Sky.Sun.use`: from `first_shadowed` on, the sun's shadow slot. Must
    /// match the `use_` constants in `shaders/sky.slang`.
    const Use = enum(u32) {
        unbaked_only,
        soft,
        first_shadowed,
        _,

        fn of(sky: *const Sky, index: usize) Use {
            if (sky.shadowSlot(index)) |slot| return @fromBackingInt(@backingInt(Use.first_shadowed) + slot);
            return if (sky.layers[index].sun.use == .soft) .soft else .unbaked_only;
        }
    };
};

/// Must match `SkyLayers` in `shaders/sky.slang`.
const Layers = extern struct {
    atmosphere: Atmosphere,
    has_atmosphere: u32,
    count: u32,
    is_baked: u32,
    padding: u32 = 0,
    layers: [Sky.layers_max]Layer,
};

/// Must match `SkyData` in `shaders/sky.slang`.
const Data = extern struct {
    light: Light,
    sky: Layers,
};

/// Must match `SkyConstants` in `shaders/sky.slang`.
const Constants = extern struct {
    sky: vk.DeviceAddress,
    scene: vk.DeviceAddress,
};

const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

/// The tables, in the order of `tables` in `shaders/sky.slang`.
const Table = enum(u32) { transmittance, multiple_scattering, sky_view };

/// Must match the sizes in `shaders/sky.slang`.
const table_size = std.EnumArray(Table, vk.Extent2D).init(.{
    .transmittance = .{ .width = 256, .height = 64 },
    .multiple_scattering = .{ .width = 32, .height = 32 },
    .sky_view = .{ .width = 384, .height = 108 },
});
const table_format: vk.Format = .r16g16b16a16_sfloat;
/// Threads of a table's compute group, each way.
const group_size = 8;

const Image = struct {
    handle: vk.Image,
    view: vk.ImageView,
    allocation: GpuAllocator.Allocation,
};

const Compute = enum { transmittance, multiple_scattering, sky_view, light };

images: std.EnumArray(Table, Image),
buffer: vk.Buffer,
buffer_allocation: GpuAllocator.Allocation,
address: vk.DeviceAddress,
set_layout: vk.DescriptorSetLayout,
pool: vk.DescriptorPool,
set: vk.DescriptorSet,
computes: std.EnumArray(Compute, ComputePipeline),
draw_pipelines: PipelineVariants = .{},
/// What `update` draws next, `Sky.drawable`; null draws no sky.
wanted: ?Sky = null,
/// What the tables and light hold now; null before the first update.
made: ?Sky = null,
/// Whether the images are in the general layout yet.
images_ready: bool = false,
/// Whether the atmosphere's height tables were made for `made`; a sky without an atmosphere makes none.
tables_made: bool = false,

/// Builds the images, buffer, and compute pipelines through `cache`;
/// `textures` gets the tables' descriptors. `gpa` is only used during the call.
pub fn init(gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, cache: vk.PipelineCache) Error!SkyPass {
    const vkd = context.device.api();
    var images: std.EnumArray(Table, Image) = undefined;
    var made_images: usize = 0;
    errdefer for (std.enums.values(Table)[0..made_images]) |table| destroyImage(context, allocator, images.get(table));
    for (std.enums.values(Table)) |table| {
        images.set(table, try createImage(context, allocator, table_size.get(table)));
        made_images += 1;
        textures.writeSky(vkd, @backingInt(table), images.get(table).view);
    }

    const buffer = vkd.createBuffer(&.{
        .size = @sizeOf(Data),
        .usage = .{ .storage_buffer = true, .transfer_dst = true, .shader_device_address = true },
        .sharing_mode = .exclusive,
    }, null) catch |err| return failed("creating its buffer", err);
    errdefer vkd.destroyBuffer(buffer, null);
    const buffer_allocation = try allocator.alloc(vkd.getBufferMemoryRequirements(buffer), .device_local);
    errdefer allocator.free(buffer_allocation);
    vkd.bindBufferMemory(buffer, buffer_allocation.memory, buffer_allocation.offset) catch |err| return failed("binding its buffer's memory", err);

    const bindings = [_]vk.DescriptorSetLayoutBinding{.{
        .binding = 0,
        .descriptor_type = .storage_image,
        .descriptor_count = Textures.sky_tables,
        .stage_flags = .{ .compute = true },
    }};
    const set_layout = vkd.createDescriptorSetLayout(&.{ .binding_count = bindings.len, .p_bindings = &bindings }, null) catch |err| return failed("creating its descriptor set layout", err);
    errdefer vkd.destroyDescriptorSetLayout(set_layout, null);
    const pool_sizes = [_]vk.DescriptorPoolSize{.{ .type = .storage_image, .descriptor_count = Textures.sky_tables }};
    const pool = vkd.createDescriptorPool(&.{ .max_sets = 1, .pool_size_count = pool_sizes.len, .p_pool_sizes = &pool_sizes }, null) catch |err| return failed("creating its descriptor pool", err);
    errdefer vkd.destroyDescriptorPool(pool, null);
    var set: vk.DescriptorSet = .null;
    vkd.allocateDescriptorSets(&.{ .descriptor_pool = pool, .descriptor_set_count = 1, .p_set_layouts = &.{set_layout} }, (&set)[0..1]) catch |err| return failed("allocating its descriptor set", err);
    var infos: [Textures.sky_tables]vk.DescriptorImageInfo = undefined;
    for (std.enums.values(Table), &infos) |table, *info| info.* = .{ .sampler = .null, .image_view = images.get(table).view, .image_layout = .general };
    vkd.updateDescriptorSets(&.{.{
        .dst_set = set,
        .dst_binding = 0,
        .dst_array_element = 0,
        .descriptor_count = infos.len,
        .descriptor_type = .storage_image,
        .p_image_info = &infos,
        .p_buffer_info = &.{},
        .p_texel_buffer_view = &.{},
    }}, null);

    var computes: std.EnumArray(Compute, ComputePipeline) = undefined;
    var made_computes: usize = 0;
    errdefer for (std.enums.values(Compute)[0..made_computes]) |compute| computes.getPtr(compute).deinit(&context.device);
    for (std.enums.values(Compute)) |compute| {
        computes.set(compute, try .init(gpa, &context.device, cache, .{
            .spirv = &shaders.sky,
            .entry = switch (compute) {
                .transmittance => "computeTransmittance",
                .multiple_scattering => "computeMultipleScattering",
                .sky_view => "computeSkyView",
                .light => "computeLight",
            },
            .push_constant_size = @sizeOf(Constants),
            .set_layouts = &.{ textures.set_layout, set_layout },
            .name = "sky",
        }));
        made_computes += 1;
    }
    return .{
        .images = images,
        .buffer = buffer,
        .buffer_allocation = buffer_allocation,
        .address = vkd.getBufferDeviceAddress(&.{ .buffer = buffer }),
        .set_layout = set_layout,
        .pool = pool,
        .set = set,
        .computes = computes,
    };
}

pub fn deinit(pass: *SkyPass, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder) void {
    const vkd = context.device.api();
    pass.draw_pipelines.free(builder);
    for (&pass.computes.values) |*compute| compute.deinit(&context.device);
    vkd.destroyDescriptorPool(pass.pool, null);
    vkd.destroyDescriptorSetLayout(pass.set_layout, null);
    vkd.destroyBuffer(pass.buffer, null);
    allocator.free(pass.buffer_allocation);
    for (pass.images.values) |image| destroyImage(context, allocator, image);
}

/// The sky's data for `Scene.sky`, or 0 when there is none to draw.
pub fn lightAddress(pass: *const SkyPass) vk.DeviceAddress {
    return if (pass.wanted != null) pass.address else 0;
}

/// Remakes what changed of the tables and light since the last update,
/// before anything else of the frame reads them. Records nothing when
/// nothing changed.
pub fn update(pass: *SkyPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures) void {
    const sky = pass.wanted orelse return;
    if (pass.made) |made| {
        if (std.meta.eql(made, sky)) return;
    }
    const only_drifts = if (pass.made) |made| made.onlyDrifts(sky) else false;
    const remake_tables = if (pass.made) |made| !pass.tables_made or sky.changesAtmosphere(made) else true;
    pass.made = sky;

    // Reads and writes of the last frames finish before anything is written again.
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .fragment_shader = true, .vertex_shader = true, .compute_shader = true, .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true, .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true, .all_transfer = true },
        .dst_access_mask = .{ .transfer_write = true, .shader_storage_write = true },
    });
    if (!pass.images_ready) pass.readyImages(vkd, command_buffer);
    const layers = layersOf(sky, textures);
    vkd.cmdUpdateBuffer(command_buffer, pass.buffer, @offsetOf(Data, "sky"), @sizeOf(Layers), &layers);
    vkd.cmdUpdateBuffer(command_buffer, pass.buffer, @offsetOf(Data, "light") + @offsetOf(Light, "flash"), @sizeOf(Flash), &Flash.of(sky.flash));
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .all_transfer = true },
        .src_access_mask = .{ .transfer_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true },
    });
    if (only_drifts) {
        barrier.memory(vkd, command_buffer, .{
            .src_stage_mask = .{ .all_transfer = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .vertex_shader = true, .fragment_shader = true, .compute_shader = true },
            .dst_access_mask = .{ .shader_storage_read = true },
        });
        return;
    }
    if (layers.has_atmosphere == 0) {
        pass.tables_made = false;
    } else {
        if (remake_tables) {
            pass.dispatch(vkd, command_buffer, textures, .transmittance, tableGroups(.transmittance));
            const texels = table_size.get(.multiple_scattering);
            pass.dispatch(vkd, command_buffer, textures, .multiple_scattering, .{ texels.width, texels.height });
            pass.tables_made = true;
        }
        pass.dispatch(vkd, command_buffer, textures, .sky_view, tableGroups(.sky_view));
    }
    pass.dispatch(vkd, command_buffer, textures, .light, .{ 1, 1 });
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .vertex_shader = true, .fragment_shader = true, .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_sampled_read = true },
    });
}

fn readyImages(pass: *SkyPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
    for (pass.images.values) |image| barrier.transition(vkd, command_buffer, image.handle, .{
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_write = true },
        .old_layout = .undefined,
        .new_layout = .general,
    });
    pass.images_ready = true;
}

/// Runs `compute` over `groups`, then lets the next dispatch read what it wrote.
fn dispatch(pass: *const SkyPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, compute: Compute, groups: [2]u32) void {
    const pipeline = pass.computes.get(compute);
    const constants: Constants = .{ .sky = pass.address, .scene = 0 };
    vkd.cmdBindPipeline(command_buffer, .compute, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .compute, pipeline.layout, 0, &.{ textures.set, pass.set }, null);
    vkd.cmdPushConstants(command_buffer, pipeline.layout, .{ .compute = true }, 0, @sizeOf(Constants), &constants);
    vkd.cmdDispatch(command_buffer, groups[0], groups[1], 1);
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_sampled_read = true },
    });
}

fn tableGroups(table: Table) [2]u32 {
    const size = table_size.get(table);
    return .{ std.math.divCeil(u32, size.width, group_size) catch unreachable, std.math.divCeil(u32, size.height, group_size) catch unreachable };
}

/// `sky` as the shaders read it; an image layer whose texture was
/// destroyed is left out (logged).
fn layersOf(sky: Sky, textures: *const Textures) Layers {
    var out: Layers = .{
        .atmosphere = atmosphereOf(sky.atmosphere() orelse .{}),
        .has_atmosphere = @intFromBool(sky.atmosphere() != null),
        .count = 0,
        .is_baked = @intFromBool(sky.is_baked),
        .layers = @splat(.{}),
    };
    var has_atmosphere = false;
    for (sky.active(), 0..) |layer, i| {
        const written: Layer = switch (layer) {
            .none => continue,
            .atmosphere => written: {
                // The shaders have one atmosphere's tables; a second would draw the first's.
                if (has_atmosphere) continue;
                has_atmosphere = true;
                break :written .{ .kind = .atmosphere };
            },
            .image => |image| .{
                .kind = .image,
                .image = textures.descriptorIndex(image.texture) orelse {
                    log.warn(.render, "a sky image was destroyed; leaving it out", .{});
                    continue;
                },
                .mipmaps = @intFromBool(image.mipmaps),
                .opacity = std.math.clamp(image.opacity, 0, 1),
                .color = image.tint,
                .world_to_image = worldToImage(image.rotation()),
            },
            .sun => |sun| .{
                .kind = .sun,
                .color = sun.illuminance,
                .sun_cos_radius = @cos(std.math.degreesToRadians(sun.angular_diameter_degrees) / 2),
                .direction = .{ sun.direction.x, sun.direction.y, sun.direction.z },
                .use = .of(&sky, i),
                .baked = @intFromBool(sun.baked),
            },
            .clouds => |clouds| .{
                .kind = .clouds,
                .opacity = std.math.clamp(clouds.cover, 0, 1),
                .optical_depth = @max(clouds.optical_depth, 0),
                .height = @max(clouds.height, 0.1),
                .colored = std.math.clamp(clouds.sun_color_share, 0, 1),
                .drift = clouds.drift,
                .light_gain = @max(clouds.light_gain, 0),
            },
        };
        out.layers[out.count] = written;
        out.count += 1;
    }
    return out;
}

/// The rows of the matrix turning a world direction into an image's: the
/// transpose of `rotation`, which turns the image into the world.
fn worldToImage(rotation: [3][3]f32) [3][4]f32 {
    var rows: [3][4]f32 = @splat(@splat(0));
    for (0..3) |row| {
        for (0..3) |column| rows[row][column] = rotation[column][row];
    }
    return rows;
}

fn atmosphereOf(a: Sky.Atmosphere) Atmosphere {
    return .{
        .rayleigh_scattering = a.rayleigh_scattering,
        .rayleigh_height = a.rayleigh_height,
        .ozone_absorption = a.ozone_absorption,
        .ozone_height = a.ozone_height,
        .ground_albedo = a.ground_albedo,
        .ozone_thickness = a.ozone_thickness,
        .mie_scattering = a.mie_scattering,
        .mie_absorption = a.mie_absorption,
        .mie_height = a.mie_height,
        .mie_anisotropy = a.mie_anisotropy,
        .view_height = a.view_height,
        .bottom = a.planet_radius,
        .top = a.planet_radius + a.atmosphere_height,
        .transmittance = Textures.skyDescriptor(@backingInt(Table.transmittance)),
        .multiple_scattering = Textures.skyDescriptor(@backingInt(Table.multiple_scattering)),
        .sky_view = Textures.skyDescriptor(@backingInt(Table.sky_view)),
    };
}

/// The pipeline drawing the sky into targets like `key`, built if it is the
/// first; null for masks, which have no sky.
pub fn drawPipeline(pass: *SkyPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key) PipelineVariants.Error!?Pipeline {
    if (key.isMask() or key.depth_format == .undefined) return null;
    return try pass.draw_pipelines.get(builder, key, pipelineDesc());
}

/// Adds the pipeline drawing into targets like `key` to `warm_up`.
pub fn warmUp(pass: *const SkyPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    if (key.isMask() or key.depth_format == .undefined) return;
    try pass.draw_pipelines.warmUp(builder, key, pipelineDesc(), warm_up);
}

fn pipelineDesc() Pipeline.Desc {
    return .{
        .spirv = &shaders.sky,
        .vertex_entry = "vertexMain",
        .fragment_entry = "fragmentMain",
        .depth_test = true,
        .depth_write = false,
        .cull_mode = .{},
        .push_constant_size = @sizeOf(Constants),
        .push_constant_stages = push_constant_stages,
        .name = "sky",
    };
}

/// Draws the sky where the scene at `scene` (from `scene_constants.write`)
/// left the farthest depth, with the viewport and scissor already set.
pub fn record(pass: *const SkyPass, pipeline: Pipeline, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, scene: vk.DeviceAddress) void {
    const constants: Constants = .{ .sky = pass.address, .scene = scene };
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{textures.set}, null);
    vkd.cmdPushConstants(command_buffer, pipeline.layout, push_constant_stages, 0, @sizeOf(Constants), &constants);
    vkd.cmdDraw(command_buffer, 3, 1, 0, 0);
}

fn createImage(context: *const Context, allocator: *GpuAllocator, extent: vk.Extent2D) Error!Image {
    const vkd = context.device.api();
    const handle = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = table_format,
        .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .sampled = true, .storage = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating a table", err);
    errdefer vkd.destroyImage(handle, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(handle), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(handle, allocation.memory, allocation.offset) catch |err| return failed("binding a table's memory", err);
    const view = vkd.createImageView(&.{
        .image = handle,
        .view_type = .@"2d",
        .format = table_format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = 0, .layer_count = 1 },
    }, null) catch |err| return failed("creating a table's view", err);
    return .{ .handle = handle, .view = view, .allocation = allocation };
}

fn destroyImage(context: *const Context, allocator: *GpuAllocator, image: Image) void {
    const vkd = context.device.api();
    vkd.destroyImageView(image.view, null);
    vkd.destroyImage(image.handle, null);
    allocator.free(image.allocation);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "sky: {s} failed: {t}", .{ what, err });
    return error.SkyFailed;
}

comptime {
    std.debug.assert(@sizeOf(Light) == 368 and @offsetOf(Light, "flash") == 336 and @sizeOf(Atmosphere) == 96 and @sizeOf(Layer) == 128 and @sizeOf(Layers) == 1136);
    std.debug.assert(std.enums.values(Table).len == Textures.sky_tables);
}

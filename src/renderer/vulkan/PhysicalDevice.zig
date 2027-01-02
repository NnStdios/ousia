//! GPU selection: the first discrete GPU (else integrated, else any) that
//! has Vulkan 1.3, dynamic rendering, synchronization2, bindless textures,
//! buffer device addresses, BC textures, anisotropic filtering, swapchains,
//! and queues for graphics and presenting. Ray tracing is used where it is
//! there, and never needed.

const std = @import("std");
const core = @import("core");
const platform = @import("platform");
const vk = @import("vulkan");
const Instance = @import("Instance.zig");
const VulkanHost = @import("../VulkanHost.zig");

const log = core.log;

/// The chosen GPU; plain data, owns nothing.
pub const PhysicalDevice = @This();

/// Selection failures; the reason is logged before returning.
pub const Error = error{ NoSuitableGpu, GpuQueryFailed } || std.mem.Allocator.Error;

/// Queue family indices; equal when one family does both.
pub const QueueFamilies = struct {
    graphics: u32,
    present: u32,
};

/// What selection needs to know about one GPU.
pub const Candidate = struct {
    kind: vk.PhysicalDeviceType,
    api_version: u32,
    dynamic_rendering: bool,
    synchronization2: bool,
    /// Every descriptor-indexing feature `bindless_features` lists.
    bindless: bool,
    buffer_device_address: bool,
    /// BC1-7 textures, which every desktop GPU has.
    texture_compression_bc: bool,
    /// Anisotropic texture filtering, which every desktop GPU has.
    sampler_anisotropy: bool,
    /// Blending by a second output of the fragment shader, which every desktop GPU has.
    dual_source_blend: bool,
    /// Cutting triangles off to the pixel, and storage images of the smaller float formats, which every desktop GPU has.
    clip_distance: bool,
    /// Whether it divides triangles into finer ones.
    tessellation: bool,
    storage_image_formats: bool,
    /// Of many draws at once, each with a first instance.
    indirect_draws: bool,
    swapchain: bool,
    /// See `PhysicalDevice.ray_queries`.
    ray_queries: bool,
    /// See `PhysicalDevice.checkpoints`.
    checkpoints: bool,
    /// See `PhysicalDevice.faults`.
    faults: bool,
    /// See `PhysicalDevice.shading_rate_tile`.
    shading_rate_tile: ?vk.Extent2D,
    families: []const Family,

    /// What one queue family can do.
    pub const Family = struct {
        graphics: bool,
        present: bool,
    };
};

/// Why a GPU cannot run the renderer.
pub const Rejection = enum {
    vulkan_too_old,
    no_dynamic_rendering,
    no_synchronization2,
    no_bindless,
    no_buffer_device_address,
    no_texture_compression_bc,
    no_sampler_anisotropy,
    no_dual_source_blend,
    no_clip_distance,
    no_storage_image_formats,
    no_indirect_draws,
    no_swapchain,
    no_graphics_queue,
    no_present_queue,

    /// A short reason for the log.
    pub fn describe(rejection: Rejection) []const u8 {
        return switch (rejection) {
            .vulkan_too_old => "older than Vulkan 1.3",
            .no_dynamic_rendering => "no dynamic rendering",
            .no_synchronization2 => "no synchronization2",
            .no_bindless => "no descriptor indexing for bindless textures",
            .no_buffer_device_address => "no buffer device addresses",
            .no_texture_compression_bc => "no BC texture compression",
            .no_sampler_anisotropy => "no anisotropic filtering",
            .no_dual_source_blend => "no dual-source blending",
            .no_clip_distance => "no clip distances",
            .no_storage_image_formats => "no storage images of extended formats",
            .no_indirect_draws => "no draws from the GPU's own memory",
            .no_swapchain => "no VK_KHR_swapchain",
            .no_graphics_queue => "no graphics queue",
            .no_present_queue => "no queue can present to the window",
        };
    }
};

/// The outcome of checking one `Candidate`.
pub const Verdict = union(enum) {
    usable: QueueFamilies,
    rejected: Rejection,
};

handle: vk.PhysicalDevice,
properties: vk.PhysicalDeviceProperties,
queues: QueueFamilies,
/// Whether shaders can trace rays (`ray_query_extensions` and their
/// features), which `Device` then enables; nothing may depend on it.
ray_queries: bool,

/// Whether the driver can say where the GPU hung; see `GpuCheckpoints`.
checkpoints: bool,
/// Whether it can say why; see `gpu_fault`.
faults: bool,
/// The pixels each texel of an image of shading rates covers; null when the
/// GPU takes none. See `ShadingRates`.
shading_rate_tile: ?vk.Extent2D,
/// Whether pipelines may have a `Pipeline.Desc.tessellation`.
tessellation: bool,

/// What tracing rays in any shader stage takes.
pub const ray_query_extensions = [_][*:0]const u8{
    vk.device_extensions.khr_acceleration_structure.name,
    vk.device_extensions.khr_ray_query.name,
    vk.device_extensions.khr_deferred_host_operations.name,
};

/// Picks the GPU to render with and logs why any others were skipped.
/// `gpa` is used only for temporary queries. With a `host` it can only be the one the host names.
pub fn select(gpa: std.mem.Allocator, instance: *const Instance, library: *const platform.VulkanLibrary, host: ?VulkanHost) Error!PhysicalDevice {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vki = instance.api();

    const all = vki.enumeratePhysicalDevicesAlloc(arena) catch |err| return queryFailed(err);
    const only: ?[1]vk.PhysicalDevice = if (host) |chooser| .{@ptrFromInt(chooser.chooseGpu(chooser.ctx, @intFromPtr(instance.handle)) orelse return error.NoSuitableGpu)} else null;
    const handles: []const vk.PhysicalDevice = if (only) |*one| one else all;
    if (handles.len == 0) {
        log.err(.render, "no Vulkan GPU found (is a Vulkan driver installed?)", .{});
        return error.NoSuitableGpu;
    }
    const candidates = try arena.alloc(Candidate, handles.len);
    const properties = try arena.alloc(vk.PhysicalDeviceProperties, handles.len);
    for (handles, candidates, properties) |handle, *candidate, *props| {
        props.* = vki.getPhysicalDeviceProperties(handle);
        candidate.* = try describe(arena, instance, library, handle, props.*);
        switch (evaluate(candidate.*)) {
            .usable => {},
            .rejected => |why| log.info(.render, "skipping GPU {s}: {s}", .{ Instance.cName(&props.device_name), why.describe() }),
        }
    }

    const index = best(candidates) orelse {
        log.err(.render, "no GPU supports Vulkan 1.3 with dynamic rendering and synchronization2 (update the GPU driver)", .{});
        return error.NoSuitableGpu;
    };
    return .{
        .handle = handles[index],
        .properties = properties[index],
        .queues = evaluate(candidates[index]).usable,
        .ray_queries = candidates[index].ray_queries,
        .checkpoints = candidates[index].checkpoints,
        .faults = candidates[index].faults,
        .shading_rate_tile = candidates[index].shading_rate_tile,
        .tessellation = candidates[index].tessellation,
    };
}

/// The GPU's name from the driver.
pub fn name(gpu: *const PhysicalDevice) []const u8 {
    return Instance.cName(&gpu.properties.device_name);
}

/// Checks one GPU against the renderer's requirements, preferring a
/// queue family that does both graphics and presenting.
pub fn evaluate(candidate: Candidate) Verdict {
    if (candidate.api_version < Instance.required_version.toU32()) return .{ .rejected = .vulkan_too_old };
    if (!candidate.dynamic_rendering) return .{ .rejected = .no_dynamic_rendering };
    if (!candidate.synchronization2) return .{ .rejected = .no_synchronization2 };
    if (!candidate.bindless) return .{ .rejected = .no_bindless };
    if (!candidate.buffer_device_address) return .{ .rejected = .no_buffer_device_address };
    if (!candidate.texture_compression_bc) return .{ .rejected = .no_texture_compression_bc };
    if (!candidate.sampler_anisotropy) return .{ .rejected = .no_sampler_anisotropy };
    if (!candidate.dual_source_blend) return .{ .rejected = .no_dual_source_blend };
    if (!candidate.clip_distance) return .{ .rejected = .no_clip_distance };
    if (!candidate.storage_image_formats) return .{ .rejected = .no_storage_image_formats };
    if (!candidate.indirect_draws) return .{ .rejected = .no_indirect_draws };
    if (!candidate.swapchain) return .{ .rejected = .no_swapchain };

    var graphics: ?u32 = null;
    var present: ?u32 = null;
    for (candidate.families, 0..) |family, i| {
        const index: u32 = @intCast(i);
        if (family.graphics and family.present) return .{ .usable = .{ .graphics = index, .present = index } };
        if (family.graphics and graphics == null) graphics = index;
        if (family.present and present == null) present = index;
    }
    return .{ .usable = .{
        .graphics = graphics orelse return .{ .rejected = .no_graphics_queue },
        .present = present orelse return .{ .rejected = .no_present_queue },
    } };
}

/// The index of the usable candidate with the best GPU kind, or null when
/// none is usable. Ties go to the earlier candidate (the driver's order).
pub fn best(candidates: []const Candidate) ?usize {
    var chosen: ?usize = null;
    for (candidates, 0..) |candidate, i| {
        if (evaluate(candidate) == .rejected) continue;
        if (chosen == null or kindRank(candidate.kind) > kindRank(candidates[chosen.?].kind)) chosen = i;
    }
    return chosen;
}

fn kindRank(kind: vk.PhysicalDeviceType) u8 {
    return switch (kind) {
        .discrete_gpu => 3,
        .integrated_gpu => 2,
        .virtual_gpu => 1,
        else => 0,
    };
}

fn describe(
    arena: std.mem.Allocator,
    instance: *const Instance,
    library: *const platform.VulkanLibrary,
    handle: vk.PhysicalDevice,
    properties: vk.PhysicalDeviceProperties,
) Error!Candidate {
    const vki = instance.api();
    const extensions = vki.enumerateDeviceExtensionPropertiesAlloc(handle, null, arena) catch |err| return queryFailed(err);
    const traces = hasExtensions(extensions, &ray_query_extensions);
    var acceleration_structure: vk.PhysicalDeviceAccelerationStructureFeaturesKHR = .{};
    var ray_query: vk.PhysicalDeviceRayQueryFeaturesKHR = .{ .p_next = &acceleration_structure };
    // Structs of extensions the GPU does not have may not be in the chain.
    var vulkan13: vk.PhysicalDeviceVulkan13Features = .{ .p_next = if (traces) &ray_query else null };
    var buffer_device_address: vk.PhysicalDeviceBufferDeviceAddressFeatures = .{ .p_next = &vulkan13 };
    var descriptor_indexing: vk.PhysicalDeviceDescriptorIndexingFeatures = .{ .p_next = &buffer_device_address };
    var features: vk.PhysicalDeviceFeatures2 = .{ .p_next = &descriptor_indexing, .features = .{} };
    // The 1.3 feature struct may only be queried from a 1.3 device.
    if (properties.api_version >= Instance.required_version.toU32()) {
        vki.getPhysicalDeviceFeatures2(handle, &features);
    }

    const queue_families = try vki.getPhysicalDeviceQueueFamilyPropertiesAlloc(handle, arena);
    const families = try arena.alloc(Candidate.Family, queue_families.len);
    for (queue_families, families, 0..) |properties_of_family, *family, i| family.* = .{
        .graphics = properties_of_family.queue_flags.graphics,
        .present = library.presentationSupport(@intFromPtr(instance.handle), @intFromPtr(handle), @intCast(i)),
    };

    return .{
        .kind = properties.device_type,
        .api_version = properties.api_version,
        .dynamic_rendering = vulkan13.dynamic_rendering == .true,
        .synchronization2 = vulkan13.synchronization_2 == .true,
        .bindless = hasBindless(descriptor_indexing) and features.features.shader_sampled_image_array_dynamic_indexing == .true,
        .buffer_device_address = buffer_device_address.buffer_device_address == .true,
        .texture_compression_bc = features.features.texture_compression_bc == .true,
        .sampler_anisotropy = features.features.sampler_anisotropy == .true,
        .dual_source_blend = features.features.dual_src_blend == .true,
        .clip_distance = features.features.shader_clip_distance == .true,
        .tessellation = features.features.tessellation_shader == .true,
        .storage_image_formats = features.features.shader_storage_image_extended_formats == .true,
        .indirect_draws = features.features.multi_draw_indirect == .true and features.features.draw_indirect_first_instance == .true,
        .swapchain = hasExtensions(extensions, &.{vk.device_extensions.khr_swapchain.name}),
        .ray_queries = traces and acceleration_structure.acceleration_structure == .true and ray_query.ray_query == .true,
        .checkpoints = hasExtensions(extensions, &.{vk.device_extensions.nv_device_diagnostic_checkpoints.name}),
        .faults = hasExtensions(extensions, &.{vk.device_extensions.ext_device_fault.name}),
        .shading_rate_tile = if (hasExtensions(extensions, &.{vk.device_extensions.khr_fragment_shading_rate.name})) findShadingRateTile(vki, handle) else null,
        .families = families,
    };
}

fn findShadingRateTile(vki: vk.InstanceProxy, handle: vk.PhysicalDevice) ?vk.Extent2D {
    var rates: vk.PhysicalDeviceFragmentShadingRateFeaturesKHR = .{};
    var features: vk.PhysicalDeviceFeatures2 = .{ .p_next = &rates, .features = .{} };
    vki.getPhysicalDeviceFeatures2(handle, &features);
    if (rates.pipeline_fragment_shading_rate != .true or rates.attachment_fragment_shading_rate != .true) return null;
    var limits: vk.PhysicalDeviceFragmentShadingRatePropertiesKHR = undefined;
    limits.s_type = .physical_device_fragment_shading_rate_properties_khr;
    limits.p_next = null;
    var properties: vk.PhysicalDeviceProperties2 = .{ .p_next = &limits, .properties = undefined };
    vki.getPhysicalDeviceProperties2(handle, &properties);
    const tile = limits.min_fragment_shading_rate_attachment_texel_size;
    return if (tile.width == 0 or tile.height == 0) null else tile;
}

/// Whether all of `names` are among `extensions`.
fn hasExtensions(extensions: []const vk.ExtensionProperties, names: []const [*:0]const u8) bool {
    for (names) |wanted| {
        for (extensions) |*extension| {
            if (std.mem.eql(u8, Instance.cName(&extension.extension_name), std.mem.span(wanted))) break;
        } else return false;
    }
    return true;
}

/// The descriptor-indexing features bindless textures use: one descriptor
/// array of every texture, written while frames are in flight, indexed per
/// draw or per vertex. `Device` enables exactly these. This struct rather
/// than `Vulkan12Features`, which may not share a chain with the 1.2
/// feature structs some implicit layers inject.
pub const bindless_features: vk.PhysicalDeviceDescriptorIndexingFeatures = .{
    .shader_sampled_image_array_non_uniform_indexing = .true,
    .descriptor_binding_sampled_image_update_after_bind = .true,
    .descriptor_binding_update_unused_while_pending = .true,
    .descriptor_binding_partially_bound = .true,
    .runtime_descriptor_array = .true,
};

fn hasBindless(supported: vk.PhysicalDeviceDescriptorIndexingFeatures) bool {
    return supported.shader_sampled_image_array_non_uniform_indexing == .true and
        supported.descriptor_binding_sampled_image_update_after_bind == .true and
        supported.descriptor_binding_update_unused_while_pending == .true and
        supported.descriptor_binding_partially_bound == .true and
        supported.runtime_descriptor_array == .true;
}

fn queryFailed(err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err(.render, "querying GPUs failed: {t}", .{err});
    return error.GpuQueryFailed;
}

fn testCandidate(kind: vk.PhysicalDeviceType, families: []const Candidate.Family) Candidate {
    return .{
        .kind = kind,
        .api_version = vk.API_VERSION_1_3.toU32(),
        .dynamic_rendering = true,
        .synchronization2 = true,
        .bindless = true,
        .buffer_device_address = true,
        .texture_compression_bc = true,
        .sampler_anisotropy = true,
        .dual_source_blend = true,
        .clip_distance = true,
        .storage_image_formats = true,
        .indirect_draws = true,
        .swapchain = true,
        .ray_queries = true,
        .checkpoints = true,
        .faults = true,
        .shading_rate_tile = null,
        .tessellation = true,
        .families = families,
    };
}

test "evaluate rejects missing requirements in order" {
    const both = [_]Candidate.Family{.{ .graphics = true, .present = true }};
    var candidate = testCandidate(.discrete_gpu, &both);
    candidate.api_version = vk.API_VERSION_1_2.toU32();
    candidate.swapchain = false;
    try std.testing.expectEqual(Verdict{ .rejected = .vulkan_too_old }, evaluate(candidate));
    candidate.api_version = vk.makeApiVersion(0, 1, 3, 250).toU32();
    try std.testing.expectEqual(Verdict{ .rejected = .no_swapchain }, evaluate(candidate));

    const graphics_only = [_]Candidate.Family{.{ .graphics = true, .present = false }};
    try std.testing.expectEqual(Verdict{ .rejected = .no_present_queue }, evaluate(testCandidate(.discrete_gpu, &graphics_only)));
    const present_only = [_]Candidate.Family{.{ .graphics = false, .present = true }};
    try std.testing.expectEqual(Verdict{ .rejected = .no_graphics_queue }, evaluate(testCandidate(.discrete_gpu, &present_only)));
}

test "evaluate prefers one family that does graphics and present" {
    const families = [_]Candidate.Family{
        .{ .graphics = true, .present = false },
        .{ .graphics = false, .present = true },
        .{ .graphics = true, .present = true },
    };
    try std.testing.expectEqual(Verdict{ .usable = .{ .graphics = 2, .present = 2 } }, evaluate(testCandidate(.discrete_gpu, &families)));
    try std.testing.expectEqual(Verdict{ .usable = .{ .graphics = 0, .present = 1 } }, evaluate(testCandidate(.discrete_gpu, families[0..2])));
}

test "best picks a usable discrete GPU over earlier integrated ones" {
    const ok = [_]Candidate.Family{.{ .graphics = true, .present = true }};
    var broken_discrete = testCandidate(.discrete_gpu, &ok);
    broken_discrete.dynamic_rendering = false;
    const candidates = [_]Candidate{
        testCandidate(.cpu, &ok),
        testCandidate(.integrated_gpu, &ok),
        broken_discrete,
        testCandidate(.discrete_gpu, &ok),
        testCandidate(.discrete_gpu, &ok),
    };
    try std.testing.expectEqual(@as(?usize, 3), best(&candidates));
    try std.testing.expectEqual(@as(?usize, 1), best(candidates[0..3]));
    try std.testing.expectEqual(@as(?usize, null), best(candidates[2..3]));
}

test "a GPU that cannot trace rays is as good as one that can" {
    const ok = [_]Candidate.Family{.{ .graphics = true, .present = true }};
    var no_rays = testCandidate(.discrete_gpu, &ok);
    no_rays.ray_queries = false;
    try std.testing.expectEqual(evaluate(testCandidate(.discrete_gpu, &ok)), evaluate(no_rays));
    try std.testing.expectEqual(@as(?usize, 0), best(&.{ no_rays, testCandidate(.discrete_gpu, &ok) }));
}

test "tracing rays takes every one of its extensions" {
    var extensions: [ray_query_extensions.len]vk.ExtensionProperties = undefined;
    for (&extensions, ray_query_extensions) |*extension, wanted| {
        extension.* = .{ .extension_name = @splat(0), .spec_version = 1 };
        const text = std.mem.span(wanted);
        @memcpy(extension.extension_name[0..text.len], text);
    }
    try std.testing.expect(hasExtensions(&extensions, &ray_query_extensions));
    try std.testing.expect(hasExtensions(&extensions, &.{}));
    for (0..extensions.len) |missing| {
        var fewer = extensions;
        fewer[missing] = extensions[(missing + 1) % extensions.len];
        try std.testing.expect(!hasExtensions(&fewer, &ray_query_extensions));
    }
}

//! Draws a draw list's static world: its surfaces that the camera can see,
//! one indexed draw each, textured and lightmapped through the bindless set
//! and depth-tested with reverse depth. Reads the scene constants `scene_constants` writes.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Meshes = @import("Meshes.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const TraceablePipelines = @import("TraceablePipelines.zig").TraceablePipelines;
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const Texture = @import("../Texture.zig");
const Material = @import("../Material.zig");
const GlassTargets = @import("GlassTargets.zig");
const MeshParts = @import("MeshParts.zig");

const log = core.log;

/// Owns its pipelines; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const WorldPass = @This();

/// Must match `DrawConstants` in `shaders/world_pass.slang`.
const DrawConstants = extern struct {
    material: MaterialConstants,
    vertices: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    /// What a game's shader reads; 0 without one.
    shader_data: vk.DeviceAddress,
    /// The material's `MaterialSections`; 0 without any.
    sections: vk.DeviceAddress,
    /// 0 when the surface has no lightmap.
    lightmap: u32,
    /// The slots of `Surface.sky_lightmap`'s colour in the low 16 bits and
    /// direction in the high; 0 when it has none.
    sky_lightmaps: u32,
};

/// Surfaces with an alpha cutoff are drawn apart because a shader that can
/// discard loses early depth rejection (measured at about 10% of a frame),
/// and detailed materials because the parts of OpenPBR few materials use cost
/// the others about as much. Transparent ones blend over the target and are
/// drawn one at a time, far to near, by `recordOne`, glass with its back
/// faces drawn first into `GlassTargets.back_format` (or tinting what is
/// behind when there is no copy of it), and their layers
/// peeled when they need ordering per pixel (see `MeshParts.Variant`). Those
/// with a subsurface are masked or not alike, being few, and `recordOne`
/// draws them with that light split off for `SubsurfacePass` to spread.
const Variant = enum {
    plain,
    masked,
    detailed,
    detailed_masked,
    subsurface,
    subsurface_split,
    blended,
    detailed_blended,
    glass,
    glass_tinted,
    glass_back,
    peel,

    fn of(material: *const Material) Variant {
        return if (material.scattersInside() and !material.isTransparent()) .subsurface else .usual(material);
    }

    /// As `material` is drawn without its subsurface.
    pub fn usual(material: *const Material) Variant {
        if (material.letsLightThrough()) return .glass;
        const detailed = MaterialConstants.isDetailed(material);
        if (material.isTransparent()) return if (detailed) .detailed_blended else .blended;
        const masked = material.alpha_cutoff > 0;
        if (detailed) return if (masked) .detailed_masked else .detailed;
        return if (masked) .masked else .plain;
    }

    /// Drawn one at a time by `recordOne`, never by `record`.
    fn isTransparent(variant: Variant) bool {
        return switch (variant) {
            .blended, .detailed_blended, .glass, .glass_tinted, .glass_back, .peel => true,
            else => false,
        };
    }

    fn fragmentEntry(variant: Variant) [:0]const u8 {
        return switch (variant) {
            .plain => "fragmentMain",
            .masked => "fragmentMasked",
            .detailed => "fragmentDetailed",
            .detailed_masked => "fragmentDetailedMasked",
            .subsurface => "fragmentSubsurface",
            .subsurface_split => "fragmentSubsurfaceSplit",
            .blended => "fragmentBlended",
            .detailed_blended => "fragmentDetailedBlended",
            .glass => "fragmentGlass",
            .glass_tinted => "fragmentGlassTinted",
            .glass_back => "fragmentGlassBack",
            .peel => "fragmentPeel",
        };
    }

    fn key(variant: Variant, pass_key: PipelineVariants.Key) PipelineVariants.Key {
        return switch (variant) {
            .blended, .detailed_blended, .glass => pass_key.blended(),
            .subsurface_split => pass_key.splitting(),
            .glass_tinted => pass_key.tinted(),
            .glass_back => .{ .color_format = GlassTargets.back_format, .depth_format = pass_key.depth_format },
            .peel => .{ .color_format = .undefined, .depth_format = pass_key.depth_format },
            else => pass_key,
        };
    }

    /// Those not for subsurfaces are always needed.
    fn need(variant: Variant, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Need {
        return switch (variant) {
            .subsurface => subsurface.joined,
            .subsurface_split => subsurface.split,
            else => .now,
        };
    }
};

variants: std.EnumArray(Variant, PipelineVariants) = .initFill(.{}),
/// Those that a surface needed to trace with.
traced_wanted: Pipelines.Wanted = .empty,
/// Each set once its problem was logged, so a bad list does not flood the log.
warned_stale_mesh: bool = false,
warned_stale_texture: bool = false,
warned_stale_lightmap: bool = false,
warned_bad_surface: bool = false,

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *WorldPass, builder: PipelineVariants.Builder) void {
    for (&pass.variants.values) |*variants| variants.free(builder);
}

/// One pipeline per kind of surface.
pub const Pipelines = TraceablePipelines(Variant);

/// The pipelines for targets like `key`, built if they are the first; those
/// tracing too if it is `traced`, for materials under `roughness_max`, each
/// compiled in the background once one of those needs it. Those for
/// subsurfaces are there as soon as `subsurface` says.
pub fn pipelinesFor(pass: *WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, roughness_max: f32, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!Pipelines {
    return .{
        .plain = try pass.pipelineSet(builder, key.tracing(false), subsurface),
        .traced = if (key.traced) try pass.tracedSet(builder, key) else null,
        .wanted = &pass.traced_wanted,
        .roughness_max = roughness_max,
    };
}

fn pipelineSet(pass: *WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!Pipelines.Set {
    var pipelines: Pipelines.Set = undefined;
    for (std.enums.values(Variant)) |variant| {
        pipelines.set(variant, try pass.variants.getPtr(variant).getNeeded(builder, variant.key(key), variantDesc(variant, key), variant.need(subsurface)));
    }
    return pipelines;
}

fn tracedSet(pass: *WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key) std.mem.Allocator.Error!Pipelines.Set {
    var pipelines: Pipelines.Set = .initFill(null);
    var wanted = pass.traced_wanted.iterator();
    while (wanted.next()) |variant| {
        pipelines.set(variant, try pass.variants.getPtr(variant).getCompiled(builder, variant.key(key), variantDesc(variant, key)));
    }
    return pipelines;
}

/// Adds the pipelines for targets like `key`, which does not trace, to
/// `warm_up`, but those for subsurfaces, as few scenes have any.
pub fn warmUp(pass: *const WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    for (std.enums.values(Variant)) |variant| {
        if (variant.need(.{}) == .not) continue;
        try pass.variants.getPtrConst(variant).warmUp(builder, variant.key(key), variantDesc(variant, key), warm_up);
    }
}

fn variantDesc(variant: Variant, key: PipelineVariants.Key) Pipeline.Desc {
    var desc = pipelineDesc();
    desc.fragment_entry = key.sceneEntry(variant.fragmentEntry());
    desc.depth_write = !variant.isTransparent();
    switch (variant) {
        // Into targets of their own, keeping the nearest back face and the farthest layer.
        .glass_back, .peel => {
            desc.fragment_entry = variant.fragmentEntry();
            desc.depth_write = true;
            desc.depth_farthest = variant == .peel;
        },
        else => {},
    }
    return desc;
}

/// Without its fragment entry.
pub fn pipelineDesc() Pipeline.Desc {
    return .{
        .spirv = &shaders.world,
        .traced_spirv = &shaders.world_traced,
        .vertex_entry = "vertexMain",
        .fragment_entry = undefined, // by `variantDesc` and `Shaders`
        .depth_test = true,
        .dynamic_cull_mode = true,
        // A face whose (b - a) x (c - a) points at the camera winds clockwise on screen.
        .front_face = .clockwise,
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .name = "world",
    };
}

/// What a recording works with.
const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    mesh: Meshes.Drawable,
    textures: *const Textures,
    surfaces: SurfaceDrawing,
    scene: vk.DeviceAddress,
    frustum: Frustum,
    /// What the last surface was drawn with.
    bound: ?vk.Pipeline = null,
    /// Null culls as each surface's material says.
    cull: ?vk.CullModeFlags = null,
};

/// Records `world`'s surfaces that `frustum` may see, but the transparent
/// ones and those left for `SubsurfacePass` (see `recordOne`), with the scene at
/// `scene` (from `scene_constants.write`), drawn into `viewport` and clipped to
/// `scissor`. A destroyed mesh draws nothing, a destroyed texture or shader is
/// left out, and a destroyed lightmap draws with the fixed light (each logged once).
pub fn record(
    pass: *WorldPass,
    pipelines: Pipelines,
    surfaces: SurfaceDrawing,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    world: DrawList.World,
    scene: vk.DeviceAddress,
    frustum: Frustum,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) SurfaceDrawing.Error!void {
    vkd.cmdSetViewport(command_buffer, 0, &.{viewport});
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    var recording = pass.begin(vkd, command_buffer, meshes, textures, surfaces, world, scene, frustum) orelse return;
    for (std.enums.values(Variant)) |variant| {
        if (variant.isTransparent()) continue;
        for (std.enums.values(Pipelines.Choice)) |choice| {
            if (choice == .traced and pipelines.traced == null) continue;
            for (world.surfaces, 0..) |*surface, i| {
                const material = surface.material;
                if (material.shader != null or Variant.of(material) != variant or pipelines.choose(material) != choice) continue;
                if (try leaves(surfaces, pipelines, material, i)) continue;
                try pass.recordSurface(&recording, pipelines.get(variant, material), surface);
            }
        }
    }
    for (world.surfaces, 0..) |*surface, i| {
        if (surface.material.shader == null or surface.material.isTransparent()) continue;
        if (try leaves(surfaces, pipelines, surface.material, i)) continue;
        const own = try surfaces.pipeline(surface.material, .world, .front);
        try pass.recordSurface(&recording, own orelse pipelines.get(.of(surface.material), surface.material), surface);
    }
}

/// Whether surface `index` is left for `recordOne`; see `SurfaceDrawing.leavesForSpreading`.
fn leaves(surfaces: SurfaceDrawing, pipelines: Pipelines, material: *const Material, index: usize) SurfaceDrawing.Error!bool {
    return surfaces.leavesForSpreading(material, .{ .pass = .world, .index = @intCast(index) }, pipelines.plain.get(.subsurface_split) != null);
}

/// Records `side` of surface `index` of `world`, transparent or not, as
/// `record` does, with the viewport and scissor already set.
pub fn recordOne(
    pass: *WorldPass,
    pipelines: Pipelines,
    surfaces: SurfaceDrawing,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    world: DrawList.World,
    scene: vk.DeviceAddress,
    frustum: Frustum,
    index: u32,
    side: MeshParts.Side,
) SurfaceDrawing.Error!void {
    var recording = pass.begin(vkd, command_buffer, meshes, textures, surfaces, world, scene, frustum) orelse return;
    const surface = &world.surfaces[index];
    recording.cull = side.cullMode(surface.material);
    const pipeline = switch (side) {
        .front_split => try surfaces.pipeline(surface.material, .world, side) orelse pipelines.get(.subsurface_split, surface.material),
        .front => try surfaces.pipeline(surface.material, .world, side) orelse pipelines.get(.of(surface.material), surface.material),
        .front_tinted => try surfaces.pipeline(surface.material, .world, side) orelse pipelines.get(if (surface.material.letsLightThrough()) .glass_tinted else .of(surface.material), surface.material),
        .glass_back => pipelines.get(.glass_back, surface.material),
        .peel => pipelines.get(.peel, surface.material),
    };
    try pass.recordSurface(&recording, pipeline, surface);
}

/// Binds the world's indices; null for a destroyed mesh (logged once).
fn begin(pass: *WorldPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, meshes: *const Meshes, textures: *const Textures, surfaces: SurfaceDrawing, world: DrawList.World, scene: vk.DeviceAddress, frustum: Frustum) ?Recording {
    const mesh = meshes.get(world.mesh) orelse {
        warnOnce(&pass.warned_stale_mesh, "a draw list's world used a destroyed mesh; skipping it (logged once)");
        return null;
    };
    vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
    return .{
        .vkd = vkd,
        .command_buffer = command_buffer,
        .mesh = mesh,
        .textures = textures,
        .surfaces = surfaces,
        .scene = scene,
        .frustum = frustum,
    };
}

fn recordSurface(pass: *WorldPass, r: *Recording, pipeline: Pipeline, surface: *const DrawList.World.Surface) SurfaceDrawing.Error!void {
    if (@as(u64, surface.first_index) + surface.index_count > r.mesh.index_count) {
        return warnOnce(&pass.warned_bad_surface, "a world surface reaches past its mesh's indices; skipping it (logged once)");
    }
    if (!r.frustum.intersects(surface.bounds)) return;
    if (r.bound != pipeline.handle) {
        r.vkd.cmdBindPipeline(r.command_buffer, .graphics, pipeline.handle);
        // Every pipeline has the same layout, so the set stays bound across them.
        if (r.bound == null) r.vkd.cmdBindDescriptorSets(r.command_buffer, .graphics, pipeline.layout, 0, &.{r.textures.set}, null);
        r.bound = pipeline.handle;
    }
    const lightmap = if (surface.lightmap == null) 0 else r.textures.descriptorIndex(surface.lightmap) orelse lightmap: {
        warnOnce(&pass.warned_stale_lightmap, "a world surface used a destroyed lightmap; lighting it with the fixed light (logged once)");
        break :lightmap 0;
    };
    var stale = false;
    const sky_lightmaps = skyLightmapSlots(r.textures, surface.sky_lightmap, &stale);
    const constants: DrawConstants = .{
        .material = .init(surface.material, r.textures, &stale),
        .vertices = r.mesh.vertices,
        .scene = r.scene,
        .shader_data = try r.surfaces.data(surface.material, &stale),
        .sections = try r.surfaces.sections(surface.material, &stale),
        .lightmap = lightmap,
        .sky_lightmaps = sky_lightmaps,
    };
    if (stale) warnOnce(&pass.warned_stale_texture, "a world surface used a destroyed texture; drawing without it (logged once)");
    r.vkd.cmdSetCullMode(r.command_buffer, r.cull orelse MaterialConstants.cullMode(surface.material));
    r.vkd.cmdPushConstants(r.command_buffer, pipeline.layout, push_constant_stages, 0, @sizeOf(DrawConstants), &constants);
    r.vkd.cmdDrawIndexed(r.command_buffer, surface.index_count, 1, surface.first_index, 0, 0);
}

/// `sky_lightmap`'s slots packed as `DrawConstants.sky_lightmaps`; 0, and
/// `stale` set, when either image was destroyed.
fn skyLightmapSlots(textures: *const Textures, sky_lightmap: ?DrawList.World.SkyLightmap, stale: *bool) u32 {
    const images = sky_lightmap orelse return 0;
    const color = textures.descriptorIndex(images.color) orelse {
        stale.* = true;
        return 0;
    };
    const direction = textures.descriptorIndex(images.direction) orelse {
        stale.* = true;
        return 0;
    };
    return color | direction << 16;
}

/// The fragment stage reads the scene's dynamic lights.
const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

fn warnOnce(warned: *bool, comptime message: []const u8) void {
    if (warned.*) return;
    log.warn(.render, message, .{});
    warned.* = true;
}

comptime {
    std.debug.assert(@offsetOf(DrawConstants, "vertices") == @sizeOf(MaterialConstants) and @offsetOf(DrawConstants, "lightmap") == @sizeOf(MaterialConstants) + 32);
    std.debug.assert(Texture.index_bits <= 16);
}

test "opaque and masked surfaces are drawn with their subsurface, transparent ones without" {
    try std.testing.expectEqual(.subsurface, Variant.of(&.{ .subsurface = .{} }));
    try std.testing.expectEqual(.subsurface, Variant.of(&.{ .subsurface = .{}, .alpha_cutoff = 0.5 }));
    try std.testing.expectEqual(.detailed_masked, Variant.usual(&.{ .subsurface = .{}, .alpha_cutoff = 0.5, .coat = .{} }));
    try std.testing.expectEqual(.plain, Variant.of(&.{ .subsurface = .{ .weight = .of(0) } }));
    try std.testing.expectEqual(.blended, Variant.of(&.{ .subsurface = .{}, .blend = true }));
    try std.testing.expectEqual(.glass, Variant.of(&.{ .subsurface = .{}, .transmission = .{} }));
}

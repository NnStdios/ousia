//! Draws a draw list's static world: its surfaces that the camera can see,
//! one indexed draw each, textured and lightmapped through the bindless set
//! and depth-tested with reverse depth. Reads the scene constants `scene_constants` writes.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Extra = @import("MaterialPipelines.zig").Extra;
const MaterialPipelines = @import("MaterialPipelines.zig").MaterialPipelines;
const Meshes = @import("Meshes.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const Texture = @import("../Texture.zig");
const Material = @import("../Material.zig");
const GlassTargets = @import("GlassTargets.zig");
const MeshParts = @import("MeshParts.zig");

const Vec3 = core.math.Vec3;
const log = core.log;

/// Owns its pipelines; free with `deinit` once the GPU is done with them.
/// Main thread only.
pub const WorldPass = @This();

/// Must match `DrawConstants` in `shaders/world_pass.slang`.
pub const DrawConstants = extern struct {
    material: MaterialConstants,
    /// Or a `LooseGroundSim.GpuGround`, drawn by `LooseGroundPass`.
    vertices: vk.DeviceAddress,
    scene: vk.DeviceAddress,
    /// What a game's shader reads; 0 without one.
    shader_data: vk.DeviceAddress,
    /// The material's `MaterialSections`; 0 without any.
    sections: vk.DeviceAddress,
    /// The slots of `Surface.lightmap` in the low 16 bits and of its `sky_lightmap`'s lamps in the high; 0 when the
    /// surface has no lightmap.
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
/// Of `depthPipeline`.
depth: PipelineVariants = .{},
/// Those that a surface needed extras in.
wanted: Pipelines.Wanted = .initFill(.empty),
/// What `findOrder` found: each surface's index in the low half, below what it
/// is sorted by. Kept between frames only for its memory.
order: std.ArrayList(u64) = .empty,
/// Each set once its problem was logged, so a bad list does not flood the log.
warned_stale_mesh: bool = false,
warned_stale_texture: bool = false,
warned_stale_lightmap: bool = false,
warned_bad_surface: bool = false,

/// Frees the pipelines. The GPU must be done with them.
pub fn deinit(pass: *WorldPass, builder: PipelineVariants.Builder) void {
    for (&pass.variants.values) |*variants| variants.free(builder);
    pass.depth.free(builder);
    pass.order.deinit(builder.gpa);
}

/// One pipeline per kind of surface.
pub const Pipelines = MaterialPipelines(Variant);

/// The pipelines for targets like `key`, built if they are the first; those
/// tracing too if it is `traced`, for materials under `roughness_max`, and
/// those shading relief or seen through fog if it says so, each compiled in
/// the background once a material needs it. Those for subsurfaces are there as soon as `subsurface`
/// says.
pub fn pipelinesFor(pass: *WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, roughness_max: f32, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!Pipelines {
    return .{
        .sets = try pass.sets(builder, key, subsurface),
        .wanted = &pass.wanted,
        .traces = key.traced,
        .roughness_max = roughness_max,
        .shades_relief = key.relief_shadows,
        .in_fog = key.ground_fog,
    };
}

fn sets(pass: *WorldPass, builder: PipelineVariants.Builder, key: PipelineVariants.Key, subsurface: PipelineVariants.SubsurfaceNeed) PipelineVariants.Error!Pipelines.Sets {
    var all: Pipelines.Sets = .initFill(.initFill(null));
    for (std.enums.values(Extra)) |extra| {
        if (!extra.isIn(key)) continue;
        const own_key = extra.only(key);
        for (std.enums.values(Variant)) |variant| {
            const need: PipelineVariants.Need = if (extra == .none) variant.need(subsurface) else if (pass.wanted.get(extra).contains(variant)) .soon else .not;
            all.getPtr(extra).set(variant, try pass.variants.getPtr(variant).getNeeded(builder, variant.key(own_key), variantDesc(variant, own_key), need));
        }
    }
    return all;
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

/// Records `world`'s surfaces that `frustum`, seen from `eye`, may see, but the
/// transparent ones and those left for `SubsurfacePass` (see `recordOne`), with the scene at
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
    eye: Vec3,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
) SurfaceDrawing.Error!void {
    vkd.cmdSetViewport(command_buffer, 0, &.{viewport});
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    var recording = pass.begin(vkd, command_buffer, meshes, textures, surfaces, world, scene, frustum) orelse return;
    try pass.findOrder(surfaces.builder.gpa, world.surfaces, pipelines, surfaces, frustum, eye);
    for (pass.order.items) |place| {
        const index: u32 = @truncate(place);
        const surface = &world.surfaces[index];
        if (try leaves(surfaces, pipelines, surface.material, index)) continue;
        const own = if (hasOwn(surface, surfaces)) try surfaces.pipeline(surface.material, surface.overlays, .world, .front) else null;
        try pass.recordSurface(&recording, own orelse pipelines.get(.of(surface.material), surface.material), surface);
    }
}

/// Fills `order` with the surfaces to draw that `frustum` may see: the near
/// before the far, as what they hide is then not shaded, and of those about as
/// near the ones drawn alike together, as changing pipelines costs.
fn findOrder(pass: *WorldPass, gpa: std.mem.Allocator, world: []const DrawList.World.Surface, pipelines: Pipelines, surfaces: SurfaceDrawing, frustum: Frustum, eye: Vec3) std.mem.Allocator.Error!void {
    pass.order.clearRetainingCapacity();
    try pass.order.ensureTotalCapacity(gpa, world.len);
    for (world, 0..) |*surface, i| {
        if (surface.material.isTransparent() or !frustum.intersects(surface.bounds)) continue;
        const alike: u16 = if (hasOwn(surface, surfaces)) std.math.maxInt(u16) else @as(u16, @backingInt(pipelines.extraOf(surface.material))) << 8 | @backingInt(Variant.of(surface.material));
        const band: u16 = @intFromFloat(@min(distanceTo(surface.bounds, eye) / band_width, std.math.maxInt(u16)));
        pass.order.appendAssumeCapacity(@as(u64, band) << 48 | @as(u64, alike) << 32 | @as(u32, @intCast(i)));
    }
    std.mem.sortUnstable(u64, pass.order.items, {}, std.sort.asc(u64));
}

/// How much farther than the surfaces themselves `recordDepth` has them, in the steps `Pipeline.Desc.depth_bias` counts:
/// 1/8192 of the distance, much more than rounding, so that they are not hidden by it.
const depth_behind = 1024;

/// What `recordDepth` draws with into depth like `format`; null until it is compiled in the background.
pub fn depthPipeline(pass: *WorldPass, builder: PipelineVariants.Builder, format: vk.Format) std.mem.Allocator.Error!?Pipeline {
    var desc = pipelineDesc();
    desc.fragment_entry = null;
    desc.depth_bias = -depth_behind;
    desc.name = "world depth";
    return pass.depth.getCompiled(builder, .{ .color_format = .undefined, .depth_format = format }, desc);
}

/// Records only the depth of `world`'s surfaces that `frustum` may see and that hide all behind them, as `record` has it
/// but for `depth_behind`.
pub fn recordDepth(pass: *WorldPass, pipeline: Pipeline, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, meshes: *const Meshes, textures: *const Textures, world: DrawList.World, scene: vk.DeviceAddress, frustum: Frustum, viewport: vk.Viewport, scissor: vk.Rect2D) void {
    const mesh = meshes.get(world.mesh) orelse return warnOnce(&pass.warned_stale_mesh, stale_mesh_message);
    vkd.cmdSetViewport(command_buffer, 0, &.{viewport});
    vkd.cmdSetScissor(command_buffer, 0, &.{scissor});
    vkd.cmdBindIndexBuffer(command_buffer, mesh.buffer, mesh.index_offset, .uint32);
    vkd.cmdBindPipeline(command_buffer, .graphics, pipeline.handle);
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, pipeline.layout, 0, &.{textures.set}, null);
    const constants: DrawConstants = .{ .material = undefined, .vertices = mesh.vertices, .scene = scene, .shader_data = 0, .sections = 0, .lightmap = 0, .sky_lightmaps = 0 };
    vkd.cmdPushConstants(command_buffer, pipeline.layout, push_constant_stages, 0, @sizeOf(DrawConstants), &constants);
    var run: DepthRun = .{};
    for (world.surfaces) |*surface| {
        if (!hidesAll(surface.material) or @as(u64, surface.first_index) + surface.index_count > mesh.index_count or !frustum.intersects(surface.bounds)) continue;
        const cull = MaterialConstants.cullMode(surface.material);
        if (run.first_index + run.index_count == surface.first_index and run.cull == cull) {
            run.index_count += surface.index_count;
            continue;
        }
        run.record(vkd, command_buffer);
        run = .{ .first_index = surface.first_index, .index_count = surface.index_count, .cull = cull };
    }
    run.record(vkd, command_buffer);
}

/// Neighbouring surfaces drawn as one.
const DepthRun = struct {
    first_index: u32 = 0,
    index_count: u32 = 0,
    cull: vk.CullModeFlags = .{},

    fn record(run: DepthRun, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer) void {
        if (run.index_count == 0) return;
        vkd.cmdSetCullMode(command_buffer, run.cull);
        vkd.cmdDrawIndexed(command_buffer, run.index_count, 1, run.first_index, 0, 0);
    }
};

/// Whether nothing behind a surface of `material` is seen. A game's shader may cut holes, or move its corners.
fn hidesAll(material: *const Material) bool {
    return !material.isTransparent() and material.alpha_cutoff == 0 and material.shader == null;
}

/// How much farther a surface may be than another and still count as about as near, m.
const band_width = 4;

/// 0 inside `box`.
fn distanceTo(box: core.math.Aabb, point: Vec3) f32 {
    const x = @max(box.min.x - point.x, 0, point.x - box.max.x);
    const y = @max(box.min.y - point.y, 0, point.y - box.max.y);
    const z = @max(box.min.z - point.z, 0, point.z - box.max.z);
    return @sqrt(x * x + y * y + z * z);
}

/// Whether `surface` is drawn with a pipeline of its own: a game's shader, or its overlays.
fn hasOwn(surface: *const DrawList.World.Surface, surfaces: SurfaceDrawing) bool {
    return surface.material.shader != null or surfaces.reaches(surface.overlays);
}

/// Whether surface `index` is left for `recordOne`; see `SurfaceDrawing.leavesApart`.
fn leaves(surfaces: SurfaceDrawing, pipelines: Pipelines, material: *const Material, index: usize) SurfaceDrawing.Error!bool {
    return surfaces.leavesApart(material, .{ .pass = .world, .index = @intCast(index) }, pipelines);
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
        .front_split => try surfaces.pipeline(surface.material, surface.overlays, .world, side) orelse pipelines.get(.subsurface_split, surface.material),
        .front => try surfaces.pipeline(surface.material, surface.overlays, .world, side) orelse pipelines.get(.of(surface.material), surface.material),
        .front_tinted => try surfaces.pipeline(surface.material, surface.overlays, .world, side) orelse pipelines.get(if (surface.material.letsLightThrough()) .glass_tinted else .of(surface.material), surface.material),
        .glass_back => pipelines.get(.glass_back, surface.material),
        .peel => pipelines.get(.peel, surface.material),
    };
    try pass.recordSurface(&recording, pipeline, surface);
}

/// Binds the world's indices; null for a destroyed mesh (logged once).
fn begin(pass: *WorldPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, meshes: *const Meshes, textures: *const Textures, surfaces: SurfaceDrawing, world: DrawList.World, scene: vk.DeviceAddress, frustum: Frustum) ?Recording {
    const mesh = meshes.get(world.mesh) orelse {
        warnOnce(&pass.warned_stale_mesh, stale_mesh_message);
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
    const lightmaps: LightmapSlots = .of(surface, r.textures);
    if (lightmaps.stale) warnOnce(&pass.warned_stale_lightmap, "a world surface used a destroyed lightmap; lighting it without it (logged once)");
    var stale = false;
    const constants: DrawConstants = .{
        .material = .init(surface.material, r.textures, &stale),
        .vertices = r.mesh.vertices,
        .scene = r.scene,
        .shader_data = try r.surfaces.data(surface.material, &stale),
        .sections = try r.surfaces.sections(surface.material, &stale),
        .lightmap = lightmaps.lightmap,
        .sky_lightmaps = lightmaps.sky_lightmaps,
    };
    if (stale) warnOnce(&pass.warned_stale_texture, "a world surface used a destroyed texture; drawing without it (logged once)");
    r.vkd.cmdSetCullMode(r.command_buffer, r.cull orelse MaterialConstants.cullMode(surface.material));
    r.vkd.cmdPushConstants(r.command_buffer, pipeline.layout, push_constant_stages, 0, @sizeOf(DrawConstants), &constants);
    r.vkd.cmdDrawIndexed(r.command_buffer, surface.index_count, 1, surface.first_index, 0, 0);
}

/// Where shaders find the baked light of a surface, as `DrawConstants` has it.
pub const LightmapSlots = struct {
    lightmap: u32 = 0,
    sky_lightmaps: u32 = 0,
    /// Whether an image was destroyed, and is left out.
    stale: bool = false,

    pub fn of(surface: *const DrawList.World.Surface, textures: *const Textures) LightmapSlots {
        return .ofImages(surface.lightmap, surface.sky_lightmap, textures);
    }

    pub fn ofImages(lightmap: ?Texture, sky_lightmap: ?DrawList.World.SkyLightmap, textures: *const Textures) LightmapSlots {
        var slots: LightmapSlots = .{};
        if (lightmap) |image| slots.lightmap = slots.slotOf(image, textures);
        if (sky_lightmap) |images| {
            const color = slots.slotOf(images.color, textures);
            const direction = slots.slotOf(images.direction, textures);
            const lamps = slots.slotOf(images.lamps, textures);
            if (color != 0 and direction != 0 and lamps != 0 and slots.lightmap != 0) {
                slots.sky_lightmaps = color | direction << 16;
                slots.lightmap |= lamps << 16;
            }
        }
        return slots;
    }

    fn slotOf(slots: *LightmapSlots, image: Texture, textures: *const Textures) u32 {
        return textures.descriptorIndex(image) orelse {
            slots.stale = true;
            return 0;
        };
    }
};

/// The fragment stage reads the scene's dynamic lights.
pub const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

const stale_mesh_message = "a draw list's world used a destroyed mesh; skipping it (logged once)";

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

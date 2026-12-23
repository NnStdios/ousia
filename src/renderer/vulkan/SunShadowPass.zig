//! The shadow maps of a sky's suns (`Sky.Sun.Use.shadowed`), as the scene
//! shaders read them (`shaders/sun_shadows.slang`). Each sun has two layers
//! of maps per level (`SunShadowLevels`): one of the world, drawn again only
//! when a level is due, and one of the meshes that may move, drawn each
//! frame where there are any. Drawn before the frame's scenes, once for all
//! of them, around one's camera.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const depth = @import("depth.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const FrameSync = @import("FrameSync.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuTimers = @import("GpuTimers.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Meshes = @import("Meshes.zig");
const MeshPass = @import("MeshPass.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const SkinnedPass = @import("SkinnedPass.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Frame = @import("../Frame.zig");
const Material = @import("../Material.zig");
const Sky = @import("../Sky.zig");
const SunShadowLevels = @import("../SunShadowLevels.zig");
const SunShadows = @import("../SunShadows.zig");

const log = core.log;
const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;
const Level = SunShadowLevels.Level;

/// Owns its pipelines and every sun's maps; free with `deinit` once the GPU
/// is idle. Main thread only.
pub const SunShadowPass = @This();

pub const Error = error{SunShadowsFailed} || GpuAllocator.Error || FrameArena.Error || PipelineVariants.Error;

/// Must match `SunShadowLevel` in `shaders/sun_shadows.slang`.
const GpuLevel = extern struct {
    rows: [3][4]f32,
    pixel_size: f32,
    depth_per_meter: f32,
    depth_bias: f32,
    pixel_uv: f32,
    moving_tiles: SunShadowLevels.TileMask,
};

/// Must match `SunShadow` in `shaders/sun_shadows.slang`.
const GpuShadow = extern struct {
    levels: [SunShadowLevels.levels_max]GpuLevel,
    level_count: u32,
    static_map: u32,
    moving_map: u32,
    fades: u32,
};

/// Must match `DrawConstants` in `shaders/shadow.slang`.
const DrawConstants = extern struct {
    level: vk.DeviceAddress,
    vertices: vk.DeviceAddress,
    draw: vk.DeviceAddress = 0,
    skin: vk.DeviceAddress = 0,
    joints: vk.DeviceAddress = 0,
    material: MaterialConstants = undefined,
};

/// How many depths apart a surface and what shades it must be stored.
const depth_bias_steps = 2;
/// How far under the horizon an atmosphere has hidden a sun's light, as its direction's height: 1 deg.
const hidden_sun_height = -0.01745;

/// What the scenes' shaders read of the suns' shadows; see `Scene` in `shaders/scene.slang`.
pub const ForScene = struct {
    /// Of a shadow per sun that casts any; 0 when none does.
    address: vk.DeviceAddress = 0,
    filter: u32 = 0,
    /// Whether the moving things in the maps are the scene's own.
    moving: bool = false,
};

/// The scene the maps are drawn for.
pub const Source = struct {
    list: *const DrawList,
    /// World position.
    camera: Vec3,
};

const Shape = enum {
    world,
    mesh,
    skinned,

    fn vertexEntry(shape: Shape) [:0]const u8 {
        return switch (shape) {
            .world => "worldVertex",
            .mesh => "meshVertex",
            .skinned => "skinnedVertex",
        };
    }
};

/// Cut ones have holes, so a fragment stage.
const Cut = enum { solid, cut };

/// One image with a layer per level.
const Map = struct {
    handle: vk.Image,
    allocation: GpuAllocator.Allocation,
    /// Of every level, for sampling.
    view: vk.ImageView,
    level_views: [SunShadowLevels.levels_max]vk.ImageView = @splat(.null),
    /// Among the shadow map descriptors; see `Textures.writeShadowMap`.
    slot: u32,
};

const Maps = struct {
    size: u32,
    level_count: u32,
    static: Map,
    moving: Map,
    /// Whether the images are in the layout they are sampled in yet.
    ready: bool = false,
    /// Frames submitted when they were last wanted; set while they wait to be freed.
    retired_at: u64 = 0,
};

/// A mesh or skinned mesh of the source list, by index, and the levels it is drawn into.
const Caster = struct {
    shape: Shape,
    index: u32,
    levels: SunShadowLevels.Set,
};

const Sun = struct {
    levels: SunShadowLevels = .{},
    maps: ?Maps = null,
    /// Levels whose static layer is still to be drawn, so none is lost with a frame that was not.
    due: SunShadowLevels.Set = .empty,
    /// Whether it casts shadows this frame.
    is_up: bool = false,
    /// Its part of `casters` this frame.
    first_caster: usize = 0,
    caster_count: usize = 0,
};

const Pipelines = std.EnumArray(Shape, std.EnumArray(Cut, PipelineVariants));

gpa: std.mem.Allocator,
settings: SunShadows = .{},
/// Of the maps.
format: vk.Format,
pipelines: Pipelines = .initFill(.initFill(.{})),
/// By shadow slot; see `Sky.shadowSlot`.
suns: [Sky.shadowed_suns_max]Sun = @splat(.{}),
casters: std.ArrayList(Caster) = .empty,
retired: std.ArrayList(Maps) = .empty,
free_slots: std.StaticBitSet(Textures.shadow_maps_max) = .full,
/// This frame's; null draws no shadows.
source: ?Source = null,
/// This frame's shadows, a `GpuShadow` per sun, and how many.
address: vk.DeviceAddress = 0,
count: u32 = 0,

pub fn init(gpa: std.mem.Allocator, context: *const Context) SunShadowPass {
    return .{ .gpa = gpa, .format = depth.shadowFormat(context) };
}

/// Frees the maps and pipelines. The GPU must be done with them.
pub fn deinit(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder) void {
    for (&pass.suns) |*sun| if (sun.maps) |maps| pass.destroyMaps(context, allocator, maps);
    for (pass.retired.items) |maps| pass.destroyMaps(context, allocator, maps);
    pass.retired.deinit(pass.gpa);
    pass.casters.deinit(pass.gpa);
    for (&pass.pipelines.values) |*cuts| for (&cuts.values) |*variants| variants.free(builder);
}

/// Plans the shadows of `sky`'s suns (`Sky.drawable`) for the frame's
/// scenes, around `source`, and readies their maps, freeing those of suns
/// that cast none any more. Call before the scenes are prepared, after
/// waiting for the fence of the frame about to record, `submitted` frames in.
pub fn prepare(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, meshes: *const Meshes, arena: *FrameArena, sky: ?Sky, source: ?Source, submitted: u64) Error!void {
    pass.collect(context, allocator, submitted);
    pass.source = source;
    pass.count = 0;
    pass.casters.clearRetainingCapacity();
    if (source) |from| {
        var shadows: [Sky.shadowed_suns_max]GpuShadow = undefined;
        const stack = if (sky) |*s| s.active() else &.{};
        const world = worldOf(from);
        for (stack, 0..) |layer, i| {
            const slot = sky.?.shadowSlot(i) orelse continue;
            const sun = &pass.suns[slot];
            sun.is_up = shinesOn(layer.sun, stack[i + 1 ..]);
            shadows[slot] = std.mem.zeroes(GpuShadow);
            if (sun.is_up) {
                sun.due.setUnion(sun.levels.update(.{
                    .toward_sun = layer.sun.direction,
                    .camera = from.camera,
                    .volume = world.volume,
                    .size = pass.settings.size,
                    .fingerprint = world.fingerprint,
                }));
                try pass.readyMaps(context, allocator, textures, sun, submitted);
                shadows[slot] = try pass.plan(sun, meshes, from.list);
            }
            pass.count = slot + 1;
        }
        pass.address = (try arena.write(std.mem.sliceAsBytes(shadows[0..pass.count]))).address;
    }
    for (pass.suns[pass.count..]) |*sun| {
        if (sun.maps) |maps| try pass.retire(maps, submitted);
        sun.* = .{};
    }
}

/// Whether any sun of this frame's sky is up and casts shadows.
pub fn hasShadows(pass: *const SunShadowPass) bool {
    return pass.source != null and pass.count > 0;
}

/// What a scene drawing `list` lit by `light` reads of this frame's shadows:
/// nothing when its world is not the one they were drawn from.
pub fn forScene(pass: *const SunShadowPass, list: *const DrawList, light: Frame.SceneLight) ForScene {
    if (!pass.hasShadows()) return .{};
    const source = pass.source.?;
    if (!(list == source.list or sameWorld(list.world, source.list.world))) return .{};
    return .{
        .address = pass.address,
        .filter = pass.settings.filter,
        .moving = list == source.list and light == .all,
    };
}

/// Whether a sun with `front` drawn over it can light anything.
fn shinesOn(sun: Sky.Sun, front: []const Sky.Layer) bool {
    if (@max(sun.illuminance[0], sun.illuminance[1], sun.illuminance[2]) <= 0) return false;
    if (sun.direction.y >= hidden_sun_height) return true;
    for (front) |layer| if (layer == .atmosphere) return false;
    return true;
}

fn sameWorld(a: ?DrawList.World, b: ?DrawList.World) bool {
    const first = a orelse return false;
    const second = b orelse return false;
    return first.mesh.handle.id == second.mesh.handle.id and first.surfaces.ptr == second.surfaces.ptr and first.surfaces.len == second.surfaces.len;
}

const WorldShape = struct {
    volume: SunShadowLevels.Volume,
    fingerprint: u64,
};

fn worldOf(source: Source) WorldShape {
    const world = source.list.world orelse return .{ .volume = .withoutWorld(source.camera), .fingerprint = 0 };
    if (world.surfaces.len == 0) return .{ .volume = .withoutWorld(source.camera), .fingerprint = 0 };
    var box = world.surfaces[0].bounds;
    for (world.surfaces[1..]) |surface| box = box.merged(surface.bounds);
    return .{ .volume = .around(box), .fingerprint = fingerprintOf(world) };
}

/// Changes when the shadow of `world` does, as when the image cutting holes
/// in a fence arrives; a new lightmap leaves it.
fn fingerprintOf(world: DrawList.World) u64 {
    var hash: std.hash.Wyhash = .init(0);
    hash.update(std.mem.asBytes(&world.mesh.handle.id));
    for (world.surfaces) |*surface| {
        const material = surface.material;
        const is_solid = !material.isTransparent();
        hash.update(std.mem.asBytes(&[_]u32{ surface.first_index, surface.index_count, @intFromBool(is_solid) }));
        if (is_solid) hash.update(std.mem.asBytes(&material.alpha_cutoff));
        if (is_solid and material.alpha_cutoff > 0) hashOpacity(&hash, material.geometry_opacity);
    }
    return hash.final();
}

fn hashOpacity(hash: *std.hash.Wyhash, opacity: Material.Value) void {
    hash.update(std.mem.asBytes(&opacity.value));
    const image = opacity.image orelse return;
    hash.update(std.mem.asBytes(&image.texture.handle.id));
    hash.update(&.{ @intCast(@backingInt(image.wrap_u)), @intCast(@backingInt(image.wrap_v)), @intCast(@backingInt(opacity.channel)) });
}

/// Finds what moves in `sun`'s levels, and describes them for the shaders.
fn plan(pass: *SunShadowPass, sun: *Sun, meshes: *const Meshes, list: *const DrawList) Error!GpuShadow {
    const maps = sun.maps.?;
    var shadow: GpuShadow = .{
        .levels = std.mem.zeroes([SunShadowLevels.levels_max]GpuLevel),
        .level_count = sun.levels.count,
        .static_map = maps.static.slot,
        .moving_map = maps.moving.slot,
        .fades = @intFromBool(!sun.levels.holdsWorld()),
    };
    const size: f32 = @floatFromInt(sun.levels.size);
    for (shadow.levels[0..sun.levels.count], sun.levels.levels[0..sun.levels.count]) |*out, level| {
        out.* = .{
            .rows = level.?.rows(),
            .pixel_size = 2 * level.?.half_width / size,
            .depth_per_meter = 1 / level.?.depthRange(),
            .depth_bias = depth_bias_steps * depth.shadowStep(pass.format),
            .pixel_uv = 1 / size,
            .moving_tiles = @splat(0),
        };
    }
    sun.first_caster = pass.casters.items.len;
    for (list.meshes.items, 0..) |draw, i| {
        if (!casts(draw)) continue;
        const bounds = meshes.boundsOf(draw.mesh) orelse continue;
        try pass.addCaster(sun, &shadow, .mesh, i, bounds.placed(draw.transform));
    }
    for (list.skinned.items, 0..) |skinned, i| {
        if (!casts(skinned.draw)) continue;
        const bounds = meshes.boundsOf(skinned.draw.mesh) orelse continue;
        try pass.addCaster(sun, &shadow, .skinned, i, bounds.posed(skinned.draw.transform, list.joints.items[skinned.first_joint..][0..skinned.joint_count]));
    }
    sun.caster_count = pass.casters.items.len - sun.first_caster;
    return shadow;
}

fn addCaster(pass: *SunShadowPass, sun: *const Sun, shadow: *GpuShadow, shape: Shape, index: usize, box: Aabb) std.mem.Allocator.Error!void {
    const levels = sun.levels.levelsFor(box);
    if (levels.count() == 0) return;
    var each = levels.iterator(.{});
    while (each.next()) |i| sun.levels.markTiles(&shadow.levels[i].moving_tiles, sun.levels.levels[i].?.rectOf(box));
    try pass.casters.append(pass.gpa, .{ .shape = shape, .index = @intCast(index), .levels = levels });
}

/// Held things cast none, as they are not where they seem to be.
fn casts(draw: DrawList.MeshDraw) bool {
    if (draw.layer != .scene) return false;
    for (draw.parts orelse return true) |part| if (!part.material.isTransparent()) return true;
    return false;
}

/// Draws what `prepare` planned into the maps, before anything else of the
/// frame reads them, the meshes with the data at `draws` and `skinned` that
/// the scene drawing the source list was prepared with.
pub fn record(pass: *SunShadowPass, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, builder: PipelineVariants.Builder, textures: *const Textures, meshes: *const Meshes, draws: vk.DeviceAddress, skinned: SkinnedPass.Prepared, timers: *GpuTimers) Error!void {
    if (pass.count == 0) return;
    const list = pass.source.?.list;
    var r: Recording = .{
        .vkd = vkd,
        .command_buffer = command_buffer,
        .pipelines = try pass.pipelinesFor(builder),
        .textures = textures,
        .meshes = meshes,
        .list = list,
        .draws = draws,
        .skinned = skinned,
    };
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, r.pipelines.get(.world).get(.solid).layout, 0, &.{textures.set}, null);
    for (pass.suns[0..pass.count], 0..) |*sun, slot| {
        if (!sun.is_up) continue;
        const maps = &sun.maps.?;
        if (!maps.ready) readyLayouts(vkd, command_buffer, maps);
        var due = sun.due.iterator(.{});
        while (due.next()) |i| {
            begin(vkd, command_buffer, maps.static, maps.size, i);
            if (list.world) |world| r.world(world, pass.levelAddress(slot, i), sun.levels.levels[i].?);
            end(vkd, command_buffer, maps.static, i);
        }
        sun.due = .empty;
    }
    timers.mark(vkd, command_buffer, "sun shadows", "static");
    for (pass.suns[0..pass.count], 0..) |*sun, slot| {
        if (!sun.is_up) continue;
        const maps = &sun.maps.?;
        const casters = pass.casters.items[sun.first_caster..][0..sun.caster_count];
        var used: SunShadowLevels.Set = .empty;
        for (casters) |caster| used.setUnion(caster.levels);
        var each = used.iterator(.{});
        while (each.next()) |i| {
            begin(vkd, command_buffer, maps.moving, maps.size, i);
            for (casters) |caster| if (caster.levels.isSet(i)) r.caster(caster, pass.levelAddress(slot, i));
            end(vkd, command_buffer, maps.moving, i);
        }
    }
    timers.mark(vkd, command_buffer, "sun shadows", "moving");
}

fn levelAddress(pass: *const SunShadowPass, slot: usize, level: usize) vk.DeviceAddress {
    return pass.address + slot * @sizeOf(GpuShadow) + level * @sizeOf(GpuLevel);
}

/// What one call of `record` draws with.
const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    pipelines: std.EnumArray(Shape, std.EnumArray(Cut, Pipeline)),
    textures: *const Textures,
    meshes: *const Meshes,
    list: *const DrawList,
    draws: vk.DeviceAddress,
    skinned: SkinnedPass.Prepared,
    bound: vk.Pipeline = .null,

    /// Draws the surfaces of `w` the level sees, neighbouring solid ones as one.
    fn world(r: *Recording, w: DrawList.World, address: vk.DeviceAddress, level: Level) void {
        const mesh = r.meshes.get(w.mesh) orelse return;
        r.vkd.cmdBindIndexBuffer(r.command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        var constants: DrawConstants = .{ .level = address, .vertices = mesh.vertices };
        var run: DrawList.Part = .{ .first_index = 0, .index_count = 0 };
        for (w.surfaces) |*surface| {
            const part: DrawList.Part = .{ .first_index = surface.first_index, .index_count = surface.index_count, .material = surface.material };
            if (!isDrawn(part, mesh.index_count) or !level.sees(surface.bounds)) continue;
            if (surface.material.alpha_cutoff > 0) {
                r.draw(.world, part, &constants);
            } else if (run.first_index + run.index_count == part.first_index) {
                run.index_count += part.index_count;
            } else {
                r.draw(.world, run, &constants);
                run = .{ .first_index = part.first_index, .index_count = part.index_count };
            }
        }
        r.draw(.world, run, &constants);
    }

    fn caster(r: *Recording, c: Caster, address: vk.DeviceAddress) void {
        const mesh_draw = switch (c.shape) {
            .mesh => r.list.meshes.items[c.index],
            .skinned => r.list.skinned.items[c.index].draw,
            .world => unreachable, // never a `Caster`
        };
        const mesh = r.meshes.get(mesh_draw.mesh) orelse return;
        if (c.shape == .skinned and mesh.skin == 0) return;
        var constants: DrawConstants = .{ .level = address, .vertices = mesh.vertices, .draw = r.draws + c.index * @sizeOf(MeshPass.DrawData) };
        if (c.shape == .skinned) {
            constants.draw = r.skinned.draws + c.index * @sizeOf(MeshPass.DrawData);
            constants.skin = mesh.skin;
            constants.joints = r.skinned.joints + @as(u64, r.list.skinned.items[c.index].first_joint) * @sizeOf(Mat4);
        }
        r.vkd.cmdBindIndexBuffer(r.command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = mesh.index_count }};
        for (mesh_draw.parts orelse &whole) |part| {
            if (isDrawn(part, mesh.index_count)) r.draw(c.shape, part, &constants);
        }
    }

    /// Transparent parts let light past, and bad ranges are logged where the scene draws them.
    fn isDrawn(part: DrawList.Part, index_count: u32) bool {
        return !part.material.isTransparent() and @as(u64, part.first_index) + part.index_count <= index_count;
    }

    fn draw(r: *Recording, shape: Shape, part: DrawList.Part, constants: *DrawConstants) void {
        if (part.index_count == 0) return;
        const cut: Cut = if (part.material.alpha_cutoff > 0) .cut else .solid;
        const pipeline = r.pipelines.get(shape).get(cut);
        if (r.bound != pipeline.handle) r.vkd.cmdBindPipeline(r.command_buffer, .graphics, pipeline.handle);
        r.bound = pipeline.handle;
        // A destroyed texture is logged where the scene draws it.
        var stale = false;
        if (cut == .cut) constants.material = .init(part.material, r.textures, &stale);
        const size: u32 = if (cut == .cut) @sizeOf(DrawConstants) else @offsetOf(DrawConstants, "material");
        r.vkd.cmdPushConstants(r.command_buffer, pipeline.layout, push_constant_stages, 0, size, constants);
        r.vkd.cmdDrawIndexed(r.command_buffer, part.index_count, 1, part.first_index, 0, 0);
    }
};

const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

/// Adds the pipelines `record` draws with to `warm_up`.
pub fn warmUp(pass: *const SunShadowPass, builder: PipelineVariants.Builder, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    for (std.enums.values(Shape)) |shape| {
        for (std.enums.values(Cut)) |cut| try pass.pipelines.getPtrConst(shape).getPtrConst(cut).warmUp(builder, pass.pipelineKey(), pipelineDesc(shape, cut), warm_up);
    }
}

fn pipelinesFor(pass: *SunShadowPass, builder: PipelineVariants.Builder) PipelineVariants.Error!std.EnumArray(Shape, std.EnumArray(Cut, Pipeline)) {
    var pipelines: std.EnumArray(Shape, std.EnumArray(Cut, Pipeline)) = undefined;
    for (std.enums.values(Shape)) |shape| {
        for (std.enums.values(Cut)) |cut| {
            pipelines.getPtr(shape).set(cut, try pass.pipelines.getPtr(shape).getPtr(cut).get(builder, pass.pipelineKey(), pipelineDesc(shape, cut)));
        }
    }
    return pipelines;
}

fn pipelineKey(pass: *const SunShadowPass) PipelineVariants.Key {
    return .{ .color_format = .undefined, .depth_format = pass.format };
}

fn pipelineDesc(shape: Shape, cut: Cut) Pipeline.Desc {
    return .{
        .spirv = &shaders.shadow,
        .vertex_entry = shape.vertexEntry(),
        .fragment_entry = if (cut == .cut) "fragmentCut" else null,
        .depth_test = true,
        // Both sides, so a ceiling that is one downward plane stops the sun.
        .cull_mode = .{},
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .name = "shadow",
    };
}

/// How shadow maps wait to be sampled.
const sampled: struct { stage: vk.PipelineStageFlags2, access: vk.AccessFlags2, layout: vk.ImageLayout } = .{
    // Compute too, for `GroundFogSim` finding what of the fog a sun reaches.
    .stage = .{ .fragment_shader = true, .compute_shader = true },
    .access = .{ .shader_sampled_read = true },
    .layout = .shader_read_only_optimal,
};
const drawn_stages: vk.PipelineStageFlags2 = .{ .early_fragment_tests = true, .late_fragment_tests = true };

/// Puts every level in the layout it is sampled in, as the shaders may name one never drawn.
fn readyLayouts(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, maps: *Maps) void {
    for ([_]Map{ maps.static, maps.moving }) |map| barrier.transition(vkd, command_buffer, map.handle, .{
        .dst_stage_mask = sampled.stage,
        .dst_access_mask = sampled.access,
        .old_layout = .undefined,
        .new_layout = sampled.layout,
        .layer_count = maps.level_count,
        .aspect = .{ .depth = true },
    });
    maps.ready = true;
}

/// Begins drawing into a cleared level, once the last frames have read it.
fn begin(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, map: Map, size: u32, level: usize) void {
    barrier.transition(vkd, command_buffer, map.handle, .{
        .src_stage_mask = sampled.stage,
        .dst_stage_mask = drawn_stages,
        .dst_access_mask = .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true },
        .old_layout = .undefined,
        .new_layout = .depth_attachment_optimal,
        .base_layer = @intCast(level),
        .aspect = .{ .depth = true },
    });
    const area: vk.Rect2D = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = size, .height = size } };
    vkd.cmdBeginRendering(command_buffer, &.{
        .render_area = area,
        .layer_count = 1,
        .view_mask = 0,
        .p_depth_attachment = &.{
            .image_view = map.level_views[level],
            .image_layout = .depth_attachment_optimal,
            .resolve_mode = .{},
            .resolve_image_layout = .undefined,
            .load_op = .clear,
            .store_op = .store,
            .clear_value = .{ .depth_stencil = .{ .depth = depth.clear_depth, .stencil = 0 } },
        },
    });
    const pixels: f32 = @floatFromInt(size);
    // Not flipped, so a level's place 0 to 1 is where it is sampled.
    vkd.cmdSetViewport(command_buffer, 0, &.{.{ .x = 0, .y = 0, .width = pixels, .height = pixels, .min_depth = 0, .max_depth = 1 }});
    vkd.cmdSetScissor(command_buffer, 0, &.{area});
}

fn end(vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, map: Map, level: usize) void {
    vkd.cmdEndRendering(command_buffer);
    barrier.transition(vkd, command_buffer, map.handle, .{
        .src_stage_mask = drawn_stages,
        .src_access_mask = .{ .depth_stencil_attachment_write = true },
        .dst_stage_mask = sampled.stage,
        .dst_access_mask = sampled.access,
        .old_layout = .depth_attachment_optimal,
        .new_layout = sampled.layout,
        .base_layer = @intCast(level),
        .aspect = .{ .depth = true },
    });
}

/// Makes `sun`'s maps, unless they already are as its levels want them.
fn readyMaps(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, sun: *Sun, submitted: u64) Error!void {
    if (sun.maps) |maps| {
        if (maps.size == sun.levels.size and maps.level_count == sun.levels.count) return;
        sun.maps = null;
        try pass.retire(maps, submitted);
    }
    const static = try pass.createMap(context, allocator, textures, sun.levels.size, sun.levels.count);
    errdefer pass.destroyMap(context, allocator, static);
    const moving = try pass.createMap(context, allocator, textures, sun.levels.size, sun.levels.count);
    sun.maps = .{ .size = sun.levels.size, .level_count = sun.levels.count, .static = static, .moving = moving };
    log.debug(.render, "sun shadow maps: {d} levels of {d} px, {t}", .{ sun.levels.count, sun.levels.size, pass.format });
}

fn retire(pass: *SunShadowPass, maps: Maps, submitted: u64) std.mem.Allocator.Error!void {
    var retired = maps;
    retired.retired_at = submitted;
    try pass.retired.append(pass.gpa, retired);
}

/// Frees the maps no frame in flight still reads.
fn collect(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    var i: usize = 0;
    while (i < pass.retired.items.len) {
        if (!FrameSync.isRetired(pass.retired.items[i].retired_at, submitted)) {
            i += 1;
            continue;
        }
        pass.destroyMaps(context, allocator, pass.retired.swapRemove(i));
    }
}

fn createMap(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, size: u32, level_count: u32) Error!Map {
    const vkd = context.device.api();
    const slot = pass.free_slots.findFirstSet() orelse return failed("finding a descriptor", error.TooManyMaps);
    const handle = vkd.createImage(&.{
        .image_type = .@"2d",
        .format = pass.format,
        .extent = .{ .width = size, .height = size, .depth = 1 },
        .mip_levels = 1,
        .array_layers = level_count,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .sampled = true, .depth_stencil_attachment = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null) catch |err| return failed("creating a map", err);
    errdefer vkd.destroyImage(handle, null);
    const allocation = try allocator.alloc(vkd.getImageMemoryRequirements(handle), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindImageMemory(handle, allocation.memory, allocation.offset) catch |err| return failed("binding a map's memory", err);

    var map: Map = .{ .handle = handle, .allocation = allocation, .view = .null, .slot = @intCast(slot) };
    errdefer destroyViews(vkd, map);
    map.view = try pass.createView(vkd, handle, .@"2d_array", 0, level_count);
    for (map.level_views[0..level_count], 0..) |*view, i| view.* = try pass.createView(vkd, handle, .@"2d", @intCast(i), 1);
    textures.writeShadowMap(vkd, map.slot, map.view);
    pass.free_slots.unset(slot);
    return map;
}

fn createView(pass: *const SunShadowPass, vkd: vk.DeviceProxy, image: vk.Image, view_type: vk.ImageViewType, first_level: u32, level_count: u32) Error!vk.ImageView {
    return vkd.createImageView(&.{
        .image = image,
        .view_type = view_type,
        .format = pass.format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{ .aspect_mask = .{ .depth = true }, .base_mip_level = 0, .level_count = 1, .base_array_layer = first_level, .layer_count = level_count },
    }, null) catch |err| failed("creating a map's view", err);
}

fn destroyMaps(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, maps: Maps) void {
    pass.destroyMap(context, allocator, maps.static);
    pass.destroyMap(context, allocator, maps.moving);
}

fn destroyMap(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, map: Map) void {
    const vkd = context.device.api();
    destroyViews(vkd, map);
    vkd.destroyImage(map.handle, null);
    allocator.free(map.allocation);
    pass.free_slots.set(map.slot);
}

/// Ones never made are null, which Vulkan ignores.
fn destroyViews(vkd: vk.DeviceProxy, map: Map) void {
    vkd.destroyImageView(map.view, null);
    for (map.level_views) |view| vkd.destroyImageView(view, null);
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "sun shadows: {s} failed: {t}", .{ what, err });
    return error.SunShadowsFailed;
}

comptime {
    std.debug.assert(@sizeOf(GpuLevel) == 96 and @sizeOf(GpuShadow) == 400);
    std.debug.assert(@offsetOf(DrawConstants, "material") == 40 and @sizeOf(DrawConstants) == 112);
}

const testing = std.testing;

test "the world's fingerprint follows what cuts holes in it, not its light" {
    var texture: @import("../Texture.zig") = .{ .handle = undefined };
    texture.handle.id = 7;
    var material: Material = .{ .alpha_cutoff = 0.5 };
    var surfaces = [_]DrawList.World.Surface{.{
        .first_index = 0,
        .index_count = 3,
        .bounds = .{ .min = .zero, .max = .zero },
        .material = &material,
    }};
    var world: DrawList.World = .{ .mesh = undefined, .surfaces = &surfaces };
    world.mesh.handle.id = 1;
    const before = fingerprintOf(world);
    surfaces[0].lightmap = texture;
    try testing.expectEqual(before, fingerprintOf(world));
    material.geometry_opacity.image = .{ .texture = texture };
    const with_holes = fingerprintOf(world);
    try testing.expect(before != with_holes);
    material.blend = true;
    try testing.expect(with_holes != fingerprintOf(world));
}

test "a sun under the horizon shines only with no atmosphere in front" {
    const front = [_]Sky.Layer{.{ .atmosphere = .{} }};
    const night: Sky.Sun = .{ .direction = .{ .x = 0.6, .y = -0.8, .z = 0 } };
    try testing.expect(!shinesOn(night, &front));
    try testing.expect(shinesOn(night, &.{}));
    try testing.expect(shinesOn(.{}, &front));
    try testing.expect(!shinesOn(.{ .illuminance = @splat(0) }, &.{}));
}

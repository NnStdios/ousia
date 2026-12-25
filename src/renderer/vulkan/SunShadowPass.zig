//! The shadow maps of a sky's suns (`Sky.Sun.Use.shadowed`), as the scene
//! shaders read them (`shaders/sun_shadows.slang`). Each sun has two layers
//! of maps per level (`SunShadowLevels`): one of the world, drawn again only
//! when a level is due, and one of the meshes that may move, drawn each
//! frame where there are any. Drawn before the frame's scenes, once for all
//! of them, around one's camera.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const depth = @import("depth.zig");
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuTimers = @import("GpuTimers.zig");
const ShadowDraws = @import("ShadowDraws.zig");
const ShadowImages = @import("ShadowImages.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Frame = @import("../Frame.zig");
const Sky = @import("../Sky.zig");
const SunShadowLevels = @import("../SunShadowLevels.zig");
const SunShadows = @import("../SunShadows.zig");

const log = core.log;
const Aabb = core.math.Aabb;
const Vec3 = core.math.Vec3;
const Level = SunShadowLevels.Level;

/// Owns every sun's maps; free with `deinit` once the GPU
/// is idle. Main thread only.
pub const SunShadowPass = @This();

pub const Error = ShadowImages.Error || FrameArena.Error;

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

const Maps = struct {
    static: ShadowImages.Image,
    moving: ShadowImages.Image,
    /// Whether the images are in the layout they are sampled in yet.
    ready: bool = false,
};

/// Something that moves, and the levels it is drawn into.
const Caster = struct {
    caster: ShadowDraws.Caster,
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

gpa: std.mem.Allocator,
settings: SunShadows = .{},
/// By shadow slot; see `Sky.shadowSlot`.
suns: [Sky.shadowed_suns_max]Sun = @splat(.{}),
casters: std.ArrayList(Caster) = .empty,
/// This frame's; null draws no shadows.
source: ?ShadowDraws.Source = null,
/// This frame's shadows, a `GpuShadow` per sun, and how many.
address: vk.DeviceAddress = 0,
count: u32 = 0,
/// A `ShadowDraws.View` for each level of each of them.
views: vk.DeviceAddress = 0,

pub fn init(gpa: std.mem.Allocator) SunShadowPass {
    return .{ .gpa = gpa };
}

/// Frees the maps, which `images` made. The GPU must be done with them.
pub fn deinit(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, images: *ShadowImages) void {
    for (&pass.suns) |*sun| if (sun.maps) |maps| {
        images.destroy(context, allocator, maps.static);
        images.destroy(context, allocator, maps.moving);
    };
    pass.casters.deinit(pass.gpa);
}

/// Plans the shadows of `sky`'s suns (`Sky.drawable`) for the frame's
/// scenes, around `source`, and readies their maps, freeing those of suns
/// that cast none any more. `moving` is what of the source may move
/// (`ShadowDraws.findCasters`). Call before the scenes are prepared, after
/// waiting for the fence of the frame about to record, `submitted` frames in.
pub fn prepare(pass: *SunShadowPass, context: *const Context, allocator: *GpuAllocator, images: *ShadowImages, textures: *const Textures, arena: *FrameArena, moving: []const ShadowDraws.Boxed, sky: ?Sky, source: ?ShadowDraws.Source, submitted: u64) Error!void {
    pass.source = source;
    pass.count = 0;
    pass.casters.clearRetainingCapacity();
    if (source) |from| {
        var shadows: [Sky.shadowed_suns_max]GpuShadow = undefined;
        var views: [Sky.shadowed_suns_max * SunShadowLevels.levels_max]ShadowDraws.View = undefined;
        @memset(&views, std.mem.zeroes(ShadowDraws.View));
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
                try readyMaps(context, allocator, images, textures, sun, submitted);
                shadows[slot] = try pass.plan(sun, depth.shadowStep(images.format), moving);
                for (views[slot * SunShadowLevels.levels_max ..][0..sun.levels.count], sun.levels.levels[0..sun.levels.count]) |*view, level| view.* = viewOf(level.?);
            }
            pass.count = slot + 1;
        }
        pass.address = (try arena.write(std.mem.sliceAsBytes(shadows[0..pass.count]))).address;
        pass.views = (try arena.write(std.mem.sliceAsBytes(views[0 .. pass.count * SunShadowLevels.levels_max]))).address;
    }
    for (pass.suns[pass.count..]) |*sun| {
        if (sun.maps) |maps| try retire(images, maps, submitted);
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

fn worldOf(source: ShadowDraws.Source) WorldShape {
    const world = source.list.world orelse return .{ .volume = .withoutWorld(source.camera), .fingerprint = 0 };
    if (world.surfaces.len == 0) return .{ .volume = .withoutWorld(source.camera), .fingerprint = 0 };
    var box = world.surfaces[0].bounds;
    for (world.surfaces[1..]) |surface| box = box.merged(surface.bounds);
    return .{ .volume = .around(box), .fingerprint = ShadowDraws.fingerprintOf(world) };
}

/// How a sun sees `level`.
fn viewOf(level: Level) ShadowDraws.View {
    const rows = level.rows();
    return .{ .to_u = rows[0], .to_v = rows[1], .to_depth = rows[2], .to_w = .{ 0, 0, 0, 1 }, .flattens = 1 };
}

/// Finds which of `moving` are in `sun`'s levels, and describes them for the
/// shaders. `depth_step` is how far apart the depths its maps store are.
fn plan(pass: *SunShadowPass, sun: *Sun, depth_step: f32, moving: []const ShadowDraws.Boxed) Error!GpuShadow {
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
            .depth_bias = depth_bias_steps * depth_step,
            .pixel_uv = 1 / size,
            .moving_tiles = @splat(0),
        };
    }
    sun.first_caster = pass.casters.items.len;
    for (moving) |boxed| try pass.addCaster(sun, &shadow, boxed);
    sun.caster_count = pass.casters.items.len - sun.first_caster;
    return shadow;
}

fn addCaster(pass: *SunShadowPass, sun: *const Sun, shadow: *GpuShadow, boxed: ShadowDraws.Boxed) std.mem.Allocator.Error!void {
    const levels = sun.levels.levelsFor(boxed.box);
    if (levels.count() == 0) return;
    var each = levels.iterator(.{});
    while (each.next()) |i| sun.levels.markTiles(&shadow.levels[i].moving_tiles, sun.levels.levels[i].?.rectOf(boxed.box));
    try pass.casters.append(pass.gpa, .{ .caster = boxed.caster, .levels = levels });
}

/// Draws what `prepare` planned into the maps, before anything else of the
/// frame reads them; `r` draws the source's list.
pub fn record(pass: *SunShadowPass, r: *ShadowDraws.Recording, timers: *GpuTimers) void {
    if (pass.count == 0) return;
    const vkd = r.vkd;
    const command_buffer = r.command_buffer;
    for (pass.suns[0..pass.count], 0..) |*sun, slot| {
        if (!sun.is_up) continue;
        const maps = &sun.maps.?;
        if (!maps.ready) {
            maps.static.ready(vkd, command_buffer);
            maps.moving.ready(vkd, command_buffer);
            maps.ready = true;
        }
        var due = sun.due.iterator(.{});
        while (due.next()) |i| {
            maps.static.begin(vkd, command_buffer, i);
            r.world(pass.viewAddress(slot, i), sun.levels.levels[i].?);
            maps.static.end(vkd, command_buffer, i);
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
            maps.moving.begin(vkd, command_buffer, i);
            for (casters) |caster| if (caster.levels.isSet(i)) r.caster(caster.caster, pass.viewAddress(slot, i));
            maps.moving.end(vkd, command_buffer, i);
        }
    }
    timers.mark(vkd, command_buffer, "sun shadows", "moving");
}

fn viewAddress(pass: *const SunShadowPass, slot: usize, level: usize) vk.DeviceAddress {
    return pass.views + (slot * SunShadowLevels.levels_max + level) * @sizeOf(ShadowDraws.View);
}

/// Makes `sun`'s maps, unless they already are as its levels want them.
fn readyMaps(context: *const Context, allocator: *GpuAllocator, images: *ShadowImages, textures: *const Textures, sun: *Sun, submitted: u64) Error!void {
    const size = sun.levels.size;
    const count = sun.levels.count;
    if (sun.maps) |maps| {
        if (maps.static.size == size and maps.static.layerCount() == count) return;
        sun.maps = null;
        try retire(images, maps, submitted);
    }
    const static = try images.create(context, allocator, textures, size, count);
    errdefer images.destroy(context, allocator, static);
    sun.maps = .{ .static = static, .moving = try images.create(context, allocator, textures, size, count) };
    log.debug(.render, "sun shadow maps: {d} levels of {d} px, {t}", .{ count, size, images.format });
}

fn retire(images: *ShadowImages, maps: Maps, submitted: u64) std.mem.Allocator.Error!void {
    try images.retire(maps.static, submitted);
    try images.retire(maps.moving, submitted);
}

comptime {
    std.debug.assert(@sizeOf(GpuLevel) == 96 and @sizeOf(GpuShadow) == 400);
}

const testing = std.testing;

test "a sun under the horizon shines only with no atmosphere in front" {
    const front = [_]Sky.Layer{.{ .atmosphere = .{} }};
    const night: Sky.Sun = .{ .direction = .{ .x = 0.6, .y = -0.8, .z = 0 } };
    try testing.expect(!shinesOn(night, &front));
    try testing.expect(shinesOn(night, &.{}));
    try testing.expect(shinesOn(.{}, &front));
    try testing.expect(!shinesOn(.{ .illuminance = @splat(0) }, &.{}));
}

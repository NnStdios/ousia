//! The shadow maps of dynamic lights, as the scene shaders read them
//! (`shaders/light_shadows.slang`). Each light with a place
//! (`LightShadowPlan`) has two maps for each of its faces
//! (`LightShadowFace`): one of the world, drawn when the light moves, and one
//! of what may move, drawn when that does. Drawn before the frame's scenes.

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
const DynamicLights = @import("../DynamicLights.zig");
const Frame = @import("../Frame.zig");
const LightShadowFace = @import("../LightShadowFace.zig");
const LightShadowPlan = @import("../LightShadowPlan.zig");
const LightShadows = @import("../LightShadows.zig");

const log = core.log;
const faces_max = LightShadowFace.count_max;

/// Owns the maps of every light; free with `deinit` once the GPU is idle.
/// Main thread only.
pub const LightShadowPass = @This();

pub const Error = ShadowImages.Error || FrameArena.Error;

/// Must match `LightShadow` in `shaders/light_shadows.slang`.
const GpuShadow = extern struct {
    position: [3]f32,
    near: f32,
    u: [3]f32,
    uv_scale: f32,
    v: [3]f32,
    pixel_angle: f32,
    forward: [3]f32,
    depth_bias: f32,
    static_map: u32,
    moving_map: u32,
    first_layer: u32,
    face_count: u32,
    moving_faces: u32,
    pixel_uv: f32,
    padding: [2]u32 = @splat(0),
};

/// How many depths apart a surface and what shades it must be stored.
const depth_bias_steps = 2;

/// What the scenes' shaders read of the lights' shadows; see `Scene` in `shaders/scene.slang`.
pub const ForScene = struct {
    /// Of a `GpuShadow` per place; 0 when no light casts any.
    address: vk.DeviceAddress = 0,
    filter: u32 = 0,
    /// Whether the moving things in the maps are the scene's own.
    moving: bool = false,
    /// For each light of the scene's list; empty when all just shine.
    casts: []const DynamicLights.Cast = &.{},
};

const Maps = struct {
    static: ShadowImages.Image,
    moving: ShadowImages.Image,
    /// Whether the images are in the layout they are sampled in yet.
    ready: bool = false,
};

/// What moving things one face is to be drawn with.
const MovingFace = struct {
    layer: u32,
    /// Among `casters`.
    first: usize,
    count: usize,
    fingerprint: u64,
};

gpa: std.mem.Allocator,
settings: LightShadows = .{},
plan: LightShadowPlan,
maps: ?Maps = null,
/// This frame's; null draws no shadows.
source: ?ShadowDraws.Source = null,
address: vk.DeviceAddress = 0,
/// A `ShadowDraws.View` per layer.
views: vk.DeviceAddress = 0,
/// Faces whose moving things are not as last drawn.
moving_faces: std.ArrayList(MovingFace) = .empty,
casters: std.ArrayList(ShadowDraws.Caster) = .empty,
/// What each layer of the moving maps shows (`fingerprintOf`), 0 for nothing.
shown: [LightShadows.count_max * faces_max]u64 = @splat(0),

pub fn init(gpa: std.mem.Allocator) LightShadowPass {
    return .{ .gpa = gpa, .plan = .init(gpa) };
}

/// Frees the maps, which `images` made. The GPU must be done with them.
pub fn deinit(pass: *LightShadowPass, context: *const Context, allocator: *GpuAllocator, images: *ShadowImages) void {
    if (pass.maps) |maps| {
        images.destroy(context, allocator, maps.static);
        images.destroy(context, allocator, maps.moving);
    }
    pass.plan.deinit();
    pass.moving_faces.deinit(pass.gpa);
    pass.casters.deinit(pass.gpa);
}

/// Plans the shadows of `source`'s lights for the frame's scenes and readies
/// their maps, made with the first light. `moving` is what of the source may
/// move (`ShadowDraws.findCasters`). Call before the scenes are prepared,
/// `submitted` frames in.
pub fn prepare(pass: *LightShadowPass, context: *const Context, allocator: *GpuAllocator, images: *ShadowImages, textures: *const Textures, arena: *FrameArena, moving: []const ShadowDraws.Boxed, source: ?ShadowDraws.Source, submitted: u64) Error!void {
    pass.source = null;
    pass.address = 0;
    pass.moving_faces.clearRetainingCapacity();
    pass.casters.clearRetainingCapacity();
    if (!pass.settings.enabled) return pass.retireMaps(images, submitted);
    const from = source orelse return;
    const lights = from.list.lights.items;
    if (lights.len == 0) return;

    try pass.readyMaps(context, allocator, images, textures, submitted);
    const count = pass.settings.count;
    const fingerprint = if (from.list.world) |world| ShadowDraws.fingerprintOf(world) else 0;
    try pass.plan.update(lights, from.camera, fingerprint, count);
    if (pass.settings.traced) for (pass.plan.casts.items) |*cast| {
        cast.traced = true;
    };

    var shadows: [LightShadows.count_max]GpuShadow = undefined;
    var views: [LightShadows.count_max * faces_max]ShadowDraws.View = undefined;
    @memset(shadows[0..count], std.mem.zeroes(GpuShadow));
    @memset(views[0 .. count * faces_max], std.mem.zeroes(ShadowDraws.View));
    for (shadows[0..count], 0..) |*shadow, slot| {
        if (!pass.plan.isUsed(slot)) continue;
        try pass.planLight(shadow, views[slot * faces_max ..][0..faces_max], @intCast(slot), from.list, moving, depth.shadowStep(images.format));
    }
    pass.address = (try arena.write(std.mem.sliceAsBytes(shadows[0..count]))).address;
    pass.views = (try arena.write(std.mem.sliceAsBytes(views[0 .. count * faces_max]))).address;
    pass.source = from;
}

/// Describes the light in `slot`, and finds which of its faces must be drawn with what moves.
fn planLight(pass: *LightShadowPass, shadow: *GpuShadow, views: *[faces_max]ShadowDraws.View, slot: u32, list: *const DrawList, moving: []const ShadowDraws.Boxed, depth_step: f32) Error!void {
    const light = pass.plan.slots[slot].light.?;
    const maps = pass.maps.?;
    const size: f32 = @floatFromInt(maps.static.size);
    const first_layer = slot * faces_max;
    // The last looks along +Z, so its axes are the world's.
    const face_count = LightShadowFace.countOf(light);
    const last: LightShadowFace = .of(light, face_count - 1, maps.static.size);
    shadow.* = .{
        .position = .{ last.position.x, last.position.y, last.position.z },
        .near = last.near,
        .u = .{ last.u.x, last.u.y, last.u.z },
        .uv_scale = 0.5 / last.slope,
        .v = .{ last.v.x, last.v.y, last.v.z },
        .pixel_angle = 2 * last.slope / size,
        .forward = .{ last.forward.x, last.forward.y, last.forward.z },
        .depth_bias = depth_bias_steps * depth_step,
        .static_map = maps.static.slot,
        .moving_map = maps.moving.slot,
        .first_layer = first_layer,
        .face_count = face_count,
        .moving_faces = 0,
        .pixel_uv = 1 / size,
    };
    for (0..face_count) |i| {
        const index: u32 = @intCast(i);
        const face: LightShadowFace = .of(light, index, maps.static.size);
        const rows = face.rows();
        views[i] = .{ .to_u = rows[0], .to_v = rows[1], .to_depth = rows[2], .to_w = rows[3], .flattens = 0 };
        const first = pass.casters.items.len;
        var hash: std.hash.Wyhash = .init(0);
        hash.update(std.mem.asBytes(&rows));
        var changes = false;
        for (moving) |boxed| {
            if (!face.sees(boxed.box)) continue;
            try pass.casters.append(pass.gpa, boxed.caster);
            if (!ShadowDraws.hashCaster(&hash, list, boxed.caster)) changes = true;
        }
        const count = pass.casters.items.len - first;
        if (count == 0) continue;
        shadow.moving_faces |= @as(u32, 1) << @intCast(i);
        const layer = first_layer + index;
        const fingerprint = hash.final() | 1;
        if (!changes and pass.shown[layer] == fingerprint) continue;
        try pass.moving_faces.append(pass.gpa, .{ .layer = layer, .first = first, .count = count, .fingerprint = if (changes) 0 else fingerprint });
    }
}

/// What a scene drawing `list` lit by `light` reads of this frame's shadows:
/// nothing when its world is not the one they were drawn from.
pub fn forScene(pass: *const LightShadowPass, list: *const DrawList, light: Frame.SceneLight) ForScene {
    const source = pass.source orelse return .{};
    if (light != .all or list != source.list) return .{};
    return .{ .address = pass.address, .filter = pass.settings.filter, .moving = true, .casts = pass.plan.casts.items };
}

/// Draws what `prepare` planned into the maps, before anything else of the
/// frame reads them; `r` draws the source's list.
pub fn record(pass: *LightShadowPass, r: *ShadowDraws.Recording, timers: *GpuTimers) void {
    if (pass.source == null) return;
    const maps = &pass.maps.?;
    if (!maps.ready) {
        maps.static.ready(r.vkd, r.command_buffer);
        maps.moving.ready(r.vkd, r.command_buffer);
        maps.ready = true;
    }
    for (pass.plan.slots[0..pass.settings.count], 0..) |*slot, i| {
        if (!pass.plan.isUsed(i) or !slot.is_due) continue;
        for (0..LightShadowFace.countOf(slot.light.?)) |index| {
            const face: LightShadowFace = .of(slot.light.?, @intCast(index), maps.static.size);
            const layer = i * faces_max + index;
            maps.static.begin(r.vkd, r.command_buffer, layer);
            r.world(pass.viewAddress(layer), face);
            maps.static.end(r.vkd, r.command_buffer, layer);
        }
        slot.is_due = false;
    }
    timers.mark(r.vkd, r.command_buffer, "light shadows", "static");
    for (pass.moving_faces.items) |moving| {
        maps.moving.begin(r.vkd, r.command_buffer, moving.layer);
        for (pass.casters.items[moving.first..][0..moving.count]) |caster| r.caster(caster, pass.viewAddress(moving.layer));
        maps.moving.end(r.vkd, r.command_buffer, moving.layer);
        pass.shown[moving.layer] = moving.fingerprint;
    }
    timers.mark(r.vkd, r.command_buffer, "light shadows", "moving");
}

fn viewAddress(pass: *const LightShadowPass, layer: usize) vk.DeviceAddress {
    return pass.views + layer * @sizeOf(ShadowDraws.View);
}

/// Makes the maps, unless they already are as the settings want them.
fn readyMaps(pass: *LightShadowPass, context: *const Context, allocator: *GpuAllocator, images: *ShadowImages, textures: *const Textures, submitted: u64) Error!void {
    const size = pass.settings.size;
    const layers = pass.settings.count * faces_max;
    if (pass.maps) |maps| {
        if (maps.static.size == size and maps.static.layerCount() == layers) return;
        try pass.retireMaps(images, submitted);
    }
    const static = try images.create(context, allocator, textures, size, layers);
    errdefer images.destroy(context, allocator, static);
    pass.maps = .{ .static = static, .moving = try images.create(context, allocator, textures, size, layers) };
    pass.plan.reset();
    pass.shown = @splat(0);
    log.debug(.render, "light shadow maps: {d} lights of {d} px, {t}", .{ pass.settings.count, size, images.format });
}

fn retireMaps(pass: *LightShadowPass, images: *ShadowImages, submitted: u64) std.mem.Allocator.Error!void {
    const maps = pass.maps orelse return;
    pass.maps = null;
    try images.retire(maps.static, submitted);
    try images.retire(maps.moving, submitted);
}

comptime {
    std.debug.assert(@sizeOf(GpuShadow) == 96 and @offsetOf(GpuShadow, "static_map") == 64);
}

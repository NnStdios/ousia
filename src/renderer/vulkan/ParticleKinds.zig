//! What living particles of one emitter share, such as their colours: a
//! table the particle shaders index, written anew each frame so a texture
//! destroyed under a living particle draws white and not another texture.

const std = @import("std");
const core = @import("core");
const DrawList = @import("../DrawList.zig");
const ParticleEmitter = @import("../ParticleEmitter.zig");
const Texture = @import("../Texture.zig");
const Textures = @import("Textures.zig");

const Vec3 = core.math.Vec3;

const log = core.log;

/// Owns the table; free with `deinit`. Main thread only.
pub const ParticleKinds = @This();

/// The most kinds alive at once.
pub const kinds_max = 1024;

/// Must match `ParticleKind` in `shaders/particle_model.slang`.
pub const GpuKind = extern struct {
    color_start: DrawList.Color,
    color_end: DrawList.Color,
    gravity: f32,
    drag: f32,
    texture: u32,
    additive: u32,
    collides: u32,
    bounce: f32,
    friction: f32,
    /// A `Weather.Course`, or 0.
    weather: u32,
    center: Vec3,
    reach: f32,
    wind: Vec3,
    landed_seconds: f32,
    light: [3]f32,
    has_light: u32,
    fade_reach: f32,
    fade_exponent: f32,
    standoff: f32,
    appear_share: f32,
    streak_seconds: f32,
    landed_growth: f32,
    lit: u32,
    padding: f32 = 0,
};

/// What only the particles of weather need, and may change while they live.
pub const Weather = struct {
    pub const Course = enum(u32) {
        /// Those that die are born again.
        on = 1,
        /// None is born again, and those alive are gone after `renderer.Weather.ending_seconds`.
        ending,
        /// None is left.
        gone,
    };

    course: Course,
    /// See `renderer.Weather`.
    center: Vec3,
    wind: Vec3,
};

/// How weather that says nothing of collision lands: it stays where it is, also when it only grazes a wall.
const dead_landing: ParticleEmitter.Collision = .{ .bounce = 0, .friction = 1e4 };

/// The part of an emitter its living particles still need.
const Look = struct {
    texture: ?Texture,
    blend: DrawList.Sprite.Blend,
    color_start: DrawList.Color,
    color_end: DrawList.Color,
    appear_share: f32,
    gravity: f32,
    drag: f32,
    wind: Vec3,
    collision: ?ParticleEmitter.Collision,
    landed_seconds: f32,
    landed_growth: f32,
    streak_seconds: f32,
    fade: ?ParticleEmitter.Fade,
    lit: bool,
    /// Another number for each weather, which shares its kind with nothing; 0 for bursts.
    weather: u32 = 0,

    fn of(emitter: ParticleEmitter) Look {
        return .{
            .texture = emitter.texture,
            .blend = emitter.blend,
            .color_start = emitter.color_start,
            .color_end = emitter.color_end,
            .appear_share = emitter.appear_share,
            .gravity = emitter.gravity,
            .drag = emitter.drag,
            .wind = emitter.wind,
            .collision = emitter.collision,
            .landed_seconds = emitter.landed_seconds,
            .landed_growth = emitter.landed_growth,
            .streak_seconds = emitter.streak_seconds,
            .fade = emitter.fade,
            .lit = emitter.lit,
        };
    }
};

const Record = struct {
    look: Look,
    /// When its last particle is dead.
    ends: f64,
    weather: ?Weather = null,
    reach: f32 = 0,
};

gpa: std.mem.Allocator,
records: std.ArrayList(Record) = .empty,
/// See `Renderer.setParticleLight`.
baked_light: ?[3]f32 = null,
/// How many were weather so far.
weathers: u32 = 0,
/// Each set once its problem was logged.
warned_full: bool = false,
warned_stale_texture: bool = false,

pub fn init(gpa: std.mem.Allocator) ParticleKinds {
    return .{ .gpa = gpa };
}

pub fn deinit(kinds: *ParticleKinds) void {
    kinds.records.deinit(kinds.gpa);
}

/// The index of `emitter`'s kind, kept until `ends`, at time `now`. Null
/// (logged once) when too many others are alive.
pub fn take(kinds: *ParticleKinds, emitter: ParticleEmitter, now: f64, ends: f64) std.mem.Allocator.Error!?u32 {
    return kinds.takeLook(.of(emitter), now, ends);
}

/// The same for `emitter` as weather, kept until `endWeather`.
pub fn takeWeather(kinds: *ParticleKinds, emitter: ParticleEmitter, weather: Weather, now: f64) std.mem.Allocator.Error!?u32 {
    kinds.weathers += 1;
    var look: Look = .of(emitter);
    look.weather = kinds.weathers;
    if (look.collision == null) look.collision = dead_landing;
    const kind = try kinds.takeLook(look, now, std.math.inf(f64)) orelse return null;
    kinds.records.items[kind].weather = weather;
    kinds.records.items[kind].reach = emitter.start_radius.max;
    return kind;
}

/// Has weather `kind` end by `course`, its last particle being dead at `ends`.
pub fn endWeather(kinds: *ParticleKinds, kind: u32, course: Weather.Course, ends: f64) void {
    const record = &kinds.records.items[kind];
    record.weather.?.course = course;
    record.ends = ends;
}

/// Moves all weather, also what is ending.
pub fn moveWeather(kinds: *ParticleKinds, center: Vec3, wind: Vec3) void {
    for (kinds.records.items) |*record| {
        const weather = &(record.weather orelse continue);
        weather.* = .{ .course = weather.course, .center = center, .wind = wind };
    }
}

fn takeLook(kinds: *ParticleKinds, look: Look, now: f64, ends: f64) std.mem.Allocator.Error!?u32 {
    var free: ?usize = null;
    for (kinds.records.items, 0..) |*record, i| {
        if (std.meta.eql(record.look, look)) {
            record.ends = @max(record.ends, ends);
            return @intCast(i);
        }
        if (free == null and record.ends < now) free = i;
    }
    if (free) |i| {
        kinds.records.items[i] = .{ .look = look, .ends = ends };
        return @intCast(i);
    }
    if (kinds.records.items.len == kinds_max) {
        if (!kinds.warned_full) log.warn(.render, "over {d} kinds of particles are alive; more are not played (logged once)", .{kinds_max});
        kinds.warned_full = true;
        return null;
    }
    try kinds.records.append(kinds.gpa, .{ .look = look, .ends = ends });
    return @intCast(kinds.records.items.len - 1);
}

/// Forgets every kind; no particle may be alive.
pub fn clear(kinds: *ParticleKinds) void {
    kinds.records.clearRetainingCapacity();
}

/// How many `write` writes.
pub fn count(kinds: *const ParticleKinds) usize {
    return kinds.records.items.len;
}

/// Writes the table for the shaders into `out`, of `count` entries. A
/// destroyed texture becomes white (logged once).
pub fn write(kinds: *ParticleKinds, out: []GpuKind, textures: *const Textures) void {
    for (kinds.records.items, out) |record, *gpu| {
        const look = record.look;
        const collision: ParticleEmitter.Collision = look.collision orelse .{};
        gpu.* = .{
            .color_start = look.color_start,
            .color_end = look.color_end,
            .gravity = look.gravity,
            .drag = look.drag,
            .texture = textures.descriptorIndex(look.texture) orelse white: {
                kinds.warnStaleTexture();
                break :white textures.descriptorIndex(null).?;
            },
            .additive = @intFromBool(look.blend == .additive),
            .collides = @intFromBool(look.collision != null),
            .bounce = collision.bounce,
            .friction = collision.friction,
            .weather = if (record.weather) |weather| @backingInt(weather.course) else 0,
            .center = if (record.weather) |weather| weather.center else .zero,
            .reach = record.reach,
            .wind = if (record.weather) |weather| weather.wind else look.wind,
            .landed_seconds = look.landed_seconds,
            .light = kinds.baked_light orelse @splat(0),
            .has_light = @intFromBool(kinds.baked_light != null),
            .fade_reach = if (look.fade) |fade| fade.reach else 0,
            .fade_exponent = if (look.fade) |fade| fade.exponent else 1,
            .standoff = collision.standoff,
            .appear_share = look.appear_share,
            .streak_seconds = look.streak_seconds,
            .landed_growth = look.landed_growth,
            .lit = @intFromBool((look.lit or record.weather != null) and look.blend != .additive),
        };
    }
}

fn warnStaleTexture(kinds: *ParticleKinds) void {
    if (kinds.warned_stale_texture) return;
    log.warn(.render, "particles used a destroyed texture; drawing them white (logged once)", .{});
    kinds.warned_stale_texture = true;
}

comptime {
    std.debug.assert(@offsetOf(GpuKind, "gravity") == 32 and @sizeOf(GpuKind) == 144);
    std.debug.assert(@offsetOf(GpuKind, "center") == 64 and @offsetOf(GpuKind, "wind") == 80 and @offsetOf(GpuKind, "light") == 96);
}

const testing = std.testing;

fn testEmitter(gravity: f32) ParticleEmitter {
    return .{
        .count = 1,
        .texture = null,
        .blend = .alpha,
        .lifetime_seconds = .exactly(1),
        .size_start = .exactly(1),
        .size_end = .exactly(1),
        .color_start = @splat(1),
        .color_end = @splat(0),
        .gravity = gravity,
    };
}

test "bursts alike in what lives on share a kind, however else they differ" {
    var kinds: ParticleKinds = .init(testing.allocator);
    defer kinds.deinit();
    var faster = testEmitter(1);
    faster.speed = .exactly(9);
    faster.count = 50;
    const first = try kinds.take(testEmitter(1), 0, 1);
    try testing.expectEqual(first, try kinds.take(faster, 0, 5));
    try testing.expect(first.? != (try kinds.take(testEmitter(2), 0, 1)).?);
    var additive = testEmitter(1);
    additive.blend = .additive;
    try testing.expect(first.? != (try kinds.take(additive, 0, 1)).?);
    var blown = testEmitter(1);
    blown.wind.x = 3;
    try testing.expect(first.? != (try kinds.take(blown, 0, 1)).?);
}

test "a kind is taken over only after the end of its longest burst" {
    var kinds: ParticleKinds = .init(testing.allocator);
    defer kinds.deinit();
    const first = (try kinds.take(testEmitter(1), 0, 5)).?;
    _ = try kinds.take(testEmitter(1), 1, 2);
    try testing.expect(first != (try kinds.take(testEmitter(2), 5, 5.5)).?);
    try testing.expectEqual(first, (try kinds.take(testEmitter(3), 5.25, 9)).?);
}

test "with every kind alive the next is refused, until one ends" {
    var kinds: ParticleKinds = .init(testing.allocator);
    defer kinds.deinit();
    kinds.warned_full = true;
    for (0..kinds_max) |i| {
        const ends: f64 = if (i == 7) 1 else 10;
        try testing.expectEqual(i, (try kinds.take(testEmitter(@floatFromInt(i)), 0, ends)).?);
    }
    try testing.expectEqual(null, try kinds.take(testEmitter(-1), 0.5, 10));
    try testing.expectEqual(7, (try kinds.take(testEmitter(-1), 2, 10)).?);
}

test "weather shares its kind with no burst or other weather, until it has ended" {
    var kinds: ParticleKinds = .init(testing.allocator);
    defer kinds.deinit();
    const weather: Weather = .{ .course = .on, .center = .zero, .wind = .zero };
    const burst = (try kinds.take(testEmitter(1), 0, 1)).?;
    const first = (try kinds.takeWeather(testEmitter(1), weather, 0)).?;
    const second = (try kinds.takeWeather(testEmitter(1), weather, 0)).?;
    try testing.expect(first != burst and second != burst and first != second);
    kinds.endWeather(first, .ending, 5);
    kinds.moveWeather(.{ .x = 1, .y = 2, .z = 3 }, .zero);
    try testing.expectEqual(.ending, kinds.records.items[first].weather.?.course);
    try testing.expectEqual(1, kinds.records.items[first].weather.?.center.x);
    const third = (try kinds.take(testEmitter(9), 6, 7)).?;
    try testing.expect(third == burst or third == first);
    const fourth = (try kinds.take(testEmitter(8), 6, 7)).?;
    try testing.expect(fourth != third and fourth != second);
    try testing.expectEqual(null, kinds.records.items[first].weather);
}

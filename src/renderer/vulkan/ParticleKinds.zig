//! What living particles of one emitter share, such as their colours: a
//! table the particle shaders index, written anew each frame so a texture
//! destroyed under a living particle draws white and not another texture.

const std = @import("std");
const core = @import("core");
const DrawList = @import("../DrawList.zig");
const ParticleEmitter = @import("../ParticleEmitter.zig");
const Texture = @import("../Texture.zig");
const Textures = @import("Textures.zig");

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
    padding: u32 = 0,
};

/// The part of an emitter its living particles still need.
const Look = struct {
    texture: ?Texture,
    blend: DrawList.Sprite.Blend,
    color_start: DrawList.Color,
    color_end: DrawList.Color,
    gravity: f32,
    drag: f32,
    collision: ?ParticleEmitter.Collision,

    fn of(emitter: ParticleEmitter) Look {
        return .{
            .texture = emitter.texture,
            .blend = emitter.blend,
            .color_start = emitter.color_start,
            .color_end = emitter.color_end,
            .gravity = emitter.gravity,
            .drag = emitter.drag,
            .collision = emitter.collision,
        };
    }
};

const Record = struct {
    look: Look,
    /// When its last particle is dead.
    ends: f64,
};

gpa: std.mem.Allocator,
records: std.ArrayList(Record) = .empty,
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
    const look: Look = .of(emitter);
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
        };
    }
}

fn warnStaleTexture(kinds: *ParticleKinds) void {
    if (kinds.warned_stale_texture) return;
    log.warn(.render, "particles used a destroyed texture; drawing them white (logged once)", .{});
    kinds.warned_stale_texture = true;
}

comptime {
    std.debug.assert(@offsetOf(GpuKind, "gravity") == 32 and @sizeOf(GpuKind) == 64);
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

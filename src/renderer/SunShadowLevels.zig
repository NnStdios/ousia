//! Where one sun's shadow maps lie: square levels around the camera's
//! position, each coarser than the last, the last over the whole world. A
//! level stays where it was drawn until the camera moves a step, the sun
//! turns, or the world changes, so most frames redraw none, and turning the
//! camera never does. Only maths; `vulkan/SunShadowPass.zig` draws them.

const std = @import("std");
const core = @import("core");

const Aabb = core.math.Aabb;
const Vec3 = core.math.Vec3;

/// Plain data; starts with nothing drawn.
pub const SunShadowLevels = @This();

/// The most levels a sun has; must match `sun_shadow_levels_max` in `shaders/sun_shadows.slang`.
pub const levels_max = 4;
/// Tiles along each side of a level's `TileMask`; must match `moving_tiles_per_side` in `shaders/sun_shadows.slang`.
pub const tiles_per_side = 16;
/// Pixels along each side of a level must be a multiple of this, so it moves by whole pixels.
pub const size_multiple = steps_per_width;

/// Half the width of the finest level, m.
const finest_half_width = 10;
/// The farthest from the camera a sun's shadows reach when the world is larger, m.
const distance_max = 250;
/// How much coarser a level may be than the one inside it, before there is one more.
const coarser_max = 4;
/// Levels follow the camera in steps of this share of their width.
const steps_per_width = 8;
/// The share of a level's width at each edge that is not used, where filters
/// would read past it; must match `border` in `shaders/sun_shadows.slang`.
const border = 1.0 / 16.0;
/// The share inside that in which a level blends into the next; must match
/// `blend_width` in `shaders/sun_shadows.slang`.
const blend_width = 1.0 / 16.0;
/// How far from a point its filters read, normal offset included, in pixels.
const filter_reach = 6;
/// How far above the world casters keep their own depth, m; higher ones are flattened onto its top.
const headroom = 16;
/// Turning this far redraws a level when its turn comes, degrees.
const turn_small = 0.05;
/// Turning this far redraws every level at once, degrees.
const turn_large = 1;
/// The world's radius where there is no world, m, and the grid its centre keeps to.
const no_world_radius = 100;
const no_world_step = 50;

/// Which levels, by index.
pub const Set = std.StaticBitSet(levels_max);

/// One bit per tile, rows after each other.
pub const TileMask = [tiles_per_side * tiles_per_side / 32]u32;

/// What the levels must hold: a sphere, so it is as deep from every direction.
pub const Volume = struct {
    center: Vec3,
    radius: f32,

    /// Around `box`.
    pub fn around(box: Aabb) Volume {
        const half = box.max.sub(box.min).scale(0.5);
        return .{ .center = box.min.add(half), .radius = @max(half.length(), 1) };
    }

    /// Around the camera, for a scene without a world.
    pub fn withoutWorld(camera: Vec3) Volume {
        return .{
            .center = .{ .x = snapped(camera.x, no_world_step), .y = snapped(camera.y, no_world_step), .z = snapped(camera.z, no_world_step) },
            .radius = no_world_radius + no_world_step,
        };
    }
};

/// What the levels are wanted for.
pub const View = struct {
    /// Unit length, toward the sun.
    toward_sun: Vec3,
    camera: Vec3,
    volume: Volume,
    /// Pixels along each side of a level, a multiple of `size_multiple`.
    size: u32,
    /// Changes when the world's shadow does.
    fingerprint: u64,
};

/// Light space: `toward_sun` is depth, the others lie across it.
const Axes = struct {
    u: Vec3,
    v: Vec3,
    toward_sun: Vec3,

    fn of(toward_sun: Vec3) Axes {
        const near_z = @abs(toward_sun.z) > @cos(std.math.degreesToRadians(25.0));
        const reference: Vec3 = if (near_z) .{ .x = 1, .y = 0, .z = 0 } else .{ .x = 0, .y = 0, .z = 1 };
        const u = reference.cross(toward_sun).normalized();
        return .{ .u = u, .v = toward_sun.cross(u), .toward_sun = toward_sun };
    }
};

/// A rectangle of a level, 0..1 across it.
pub const Rect = struct {
    min: [2]f32,
    max: [2]f32,

    /// Whether any of it lies less than `margin` outside the level.
    fn touches(rect: Rect, margin: f32) bool {
        for (rect.min, rect.max) |low, high| if (high < -margin or low > 1 + margin) return false;
        return true;
    }

    /// Whether all of it lies more than `inset` inside the level.
    fn isInside(rect: Rect, inset: f32) bool {
        for (rect.min, rect.max) |low, high| if (low < inset or high > 1 - inset) return false;
        return true;
    }
};

/// A square of the world as the sun sees it, as its static layer was last drawn.
pub const Level = struct {
    axes: Axes,
    /// Along `axes.u` and `axes.v`, m.
    center: [2]f32,
    half_width: f32,
    volume: Volume,
    fingerprint: u64,

    /// Rows giving a world point's place in the level: the dot products of
    /// (point, 1) with them are its x and y, 0..1, and its depth, 0 at the
    /// farthest from the sun and 1 at the nearest.
    pub fn rows(level: Level) [3][4]f32 {
        const width = 2 * level.half_width;
        const farthest = level.volume.center.dot(level.axes.toward_sun) - level.volume.radius;
        return .{
            row(level.axes.u, level.center[0] - level.half_width, width),
            row(level.axes.v, level.center[1] - level.half_width, width),
            row(level.axes.toward_sun, farthest, level.depthRange()),
        };
    }

    fn row(axis: Vec3, start: f32, length: f32) [4]f32 {
        return .{ axis.x / length, axis.y / length, axis.z / length, -start / length };
    }

    /// What its depths 0 to 1 span, m.
    pub fn depthRange(level: Level) f32 {
        return 2 * level.volume.radius + headroom;
    }

    /// What `box` covers of it, as the sun sees it.
    pub fn rectOf(level: Level, box: Aabb) Rect {
        const half = box.max.sub(box.min).scale(0.5);
        const middle = box.min.add(half);
        const width = 2 * level.half_width;
        var rect: Rect = undefined;
        for ([_]Vec3{ level.axes.u, level.axes.v }, level.center, &rect.min, &rect.max) |axis, center, *low, *high| {
            const at = (middle.dot(axis) - center) / width + 0.5;
            const extent = (half.x * @abs(axis.x) + half.y * @abs(axis.y) + half.z * @abs(axis.z)) / width;
            low.* = at - extent;
            high.* = at + extent;
        }
        return rect;
    }

    /// Whether anything in `box` can shade what the level holds.
    pub fn sees(level: Level, box: Aabb) bool {
        return level.rectOf(box).touches(0);
    }

    /// How out of date it is as level `index` of `count`: 0 for not at all,
    /// infinity when it cannot wait its turn.
    fn staleness(level: Level, view: View, count: u32, index: u32) f32 {
        // The chord, as the angle's cosine is too close to 1 for a float.
        const turned = std.math.radiansToDegrees(level.axes.toward_sun.sub(view.toward_sun).length());
        if (turned > turn_large or level.fingerprint != view.fingerprint or !std.meta.eql(level.volume, view.volume)) return std.math.inf(f32);
        // In the axes it was drawn with, so turning alone does not count as moving.
        const wanted = place(view, level.axes, count, index);
        const moved = @max(@abs(wanted.center[0] - level.center[0]), @abs(wanted.center[1] - level.center[1])) / stepOf(level.half_width);
        return moved + if (turned > turn_small) turned / turn_small else 0;
    }
};

/// `levels[0..count]` are used, finest first; null until drawn.
levels: [levels_max]?Level = @splat(null),
count: u32 = 0,
size: u32 = 0,

/// Moves the levels to where `view` wants them and returns those whose
/// static layer must be drawn again: all of them at once when the sun turned
/// far or the world changed, else at most the one most out of date.
pub fn update(shadows: *SunShadowLevels, view: View) Set {
    std.debug.assert(view.size % size_multiple == 0);
    const count = levelCount(@min(view.volume.radius, distance_max));
    if (count != shadows.count or view.size != shadows.size) shadows.* = .{ .count = count, .size = view.size };

    var due: Set = .empty;
    var stalest: ?usize = null;
    var staleness_max: f32 = 0;
    for (shadows.levels[0..count], 0..) |*slot, i| {
        const staleness = if (slot.*) |level| level.staleness(view, count, @intCast(i)) else std.math.inf(f32);
        if (staleness == std.math.inf(f32)) {
            slot.* = place(view, .of(view.toward_sun), count, @intCast(i));
            due.set(i);
        } else if (staleness > staleness_max) {
            staleness_max = staleness;
            stalest = i;
        }
    }
    if (due.count() == 0) if (stalest) |i| {
        shadows.levels[i] = place(view, .of(view.toward_sun), count, @intCast(i));
        due.set(i);
    };
    return due;
}

/// Whether the last level holds the whole world, so nothing lies past it.
pub fn holdsWorld(shadows: *const SunShadowLevels) bool {
    const last = shadows.levels[shadows.count - 1] orelse return true;
    return last.volume.radius <= distance_max;
}

/// The levels a moving caster inside `box` is drawn into: those it touches,
/// up to the first in which everything it can shade uses that level alone.
pub fn levelsFor(shadows: *const SunShadowLevels, box: Aabb) Set {
    var set: Set = .empty;
    for (shadows.levels[0..shadows.count], 0..) |slot, i| {
        const rect = (slot orelse continue).rectOf(box);
        if (!rect.touches(shadows.reach())) continue;
        set.set(i);
        if (rect.isInside(border + blend_width + shadows.reach())) break;
    }
    return set;
}

/// Sets the tiles of `mask` in which `rect`'s shadow can be seen.
pub fn markTiles(shadows: *const SunShadowLevels, mask: *TileMask, rect: Rect) void {
    const first_x = tileOf(rect.min[0] - shadows.reach());
    const last_x = tileOf(rect.max[0] + shadows.reach());
    const last_y = tileOf(rect.max[1] + shadows.reach());
    var y = tileOf(rect.min[1] - shadows.reach());
    while (y <= last_y) : (y += 1) {
        for (first_x..last_x + 1) |x| {
            const tile = y * tiles_per_side + x;
            mask[tile / 32] |= @as(u32, 1) << @intCast(tile % 32);
        }
    }
}

fn reach(shadows: *const SunShadowLevels) f32 {
    return filter_reach / @as(f32, @floatFromInt(shadows.size));
}

fn tileOf(at: f32) usize {
    return @intFromFloat(std.math.clamp(at * tiles_per_side, 0, tiles_per_side - 1));
}

fn levelCount(radius: f32) u32 {
    const more = @ceil(@log(@max(radius / finest_half_width, 1)) / @log(@as(f32, coarser_max)));
    return @min(1 + @as(u32, @intFromFloat(more)), levels_max);
}

/// Evenly spaced in ratio from the finest to `radius`.
fn halfWidth(radius: f32, count: u32, index: u32) f32 {
    // Keeps what touches the world's sphere off the last level's edge.
    if (index + 1 == count) return radius * 1.01;
    const share = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(count - 1));
    return finest_half_width * std.math.pow(f32, radius / finest_half_width, share);
}

/// Where `view` wants level `index` of `count`: around the camera, but the
/// last around the world when it holds all of it.
fn place(view: View, axes: Axes, count: u32, index: u32) Level {
    const follows = index + 1 < count or view.volume.radius > distance_max;
    const half_width = halfWidth(@min(view.volume.radius, distance_max), count, index);
    const step = stepOf(half_width);
    const middle = if (follows) view.camera else view.volume.center;
    const across = [2]f32{ middle.dot(axes.u), middle.dot(axes.v) };
    return .{
        .axes = axes,
        .center = if (follows) .{ snapped(across[0], step), snapped(across[1], step) } else across,
        .half_width = half_width,
        .volume = view.volume,
        .fingerprint = view.fingerprint,
    };
}

fn stepOf(half_width: f32) f32 {
    return 2 * half_width / steps_per_width;
}

fn snapped(at: f32, step: f32) f32 {
    return @round(at / step) * step;
}

comptime {
    std.debug.assert(tiles_per_side * tiles_per_side % 32 == 0);
}

const testing = std.testing;

const test_view: View = .{
    .toward_sun = Vec3.normalized(.{ .x = 0.45, .y = 0.8, .z = -0.35 }),
    .camera = .{ .x = 3, .y = 1.6, .z = -8 },
    .volume = .{ .center = .{ .x = 5, .y = 2, .z = 1 }, .radius = 120 },
    .size = 2048,
    .fingerprint = 1,
};

/// `degrees` up from the horizon, turned `azimuth` from +Z toward +X.
fn testSun(degrees: f32, azimuth: f32) Vec3 {
    const e = std.math.degreesToRadians(degrees);
    const a = std.math.degreesToRadians(azimuth);
    return .{ .x = @cos(e) * @sin(a), .y = @sin(e), .z = @cos(e) * @cos(a) };
}

/// The x and y in the level of `point`, and its depth.
fn placeIn(level: Level, point: Vec3) [3]f32 {
    var result: [3]f32 = undefined;
    for (level.rows(), &result) |r, *out| out.* = point.x * r[0] + point.y * r[1] + point.z * r[2] + r[3];
    return result;
}

fn settled(view: View) SunShadowLevels {
    var shadows: SunShadowLevels = .{};
    _ = shadows.update(view);
    return shadows;
}

test "the first update draws every level and the next none" {
    var shadows: SunShadowLevels = .{};
    try testing.expectEqual(3, shadows.update(test_view).count());
    try testing.expectEqual(3, shadows.count);
    try testing.expectEqual(0, shadows.update(test_view).count());
}

test "more levels cover larger worlds, none over four times coarser" {
    try testing.expectEqual(1, levelCount(8));
    try testing.expectEqual(2, levelCount(23));
    try testing.expectEqual(3, levelCount(125));
    try testing.expectEqual(4, levelCount(250));
    try testing.expectEqual(4, levelCount(10_000));
    try testing.expectApproxEqAbs(35.4, halfWidth(125, 3, 1), 0.1);
}

test "moving less than a step redraws nothing, a step moves a level by whole pixels" {
    var shadows = settled(test_view);
    const before = shadows.levels[0].?;
    var view = test_view;
    // From the middle of a step, so a small move stays in it.
    view.camera = before.axes.u.scale(before.center[0]).add(before.axes.v.scale(before.center[1]));
    _ = shadows.update(view);
    const step = stepOf(before.half_width);
    view.camera = view.camera.add(before.axes.u.scale(step * 0.4));
    try testing.expectEqual(0, shadows.update(view).count());
    view.camera = view.camera.add(before.axes.u.scale(step));
    const due = shadows.update(view);
    try testing.expectEqual(1, due.count());
    try testing.expect(due.isSet(0));
    const pixel = 2 * before.half_width / @as(f32, @floatFromInt(view.size));
    const pixels = (shadows.levels[0].?.center[0] - before.center[0]) / pixel;
    try testing.expectApproxEqAbs(256, pixels, 1e-2);
}

test "the last level holds every corner of the world for any sun" {
    const box: Aabb = .{ .min = .{ .x = -40, .y = -3, .z = 10 }, .max = .{ .x = 70, .y = 20, .z = 90 } };
    var view = test_view;
    view.volume = .around(box);
    for ([_]f32{ -90, -30, 0, 2, 30, 60, 90 }) |elevation| {
        for ([_]f32{ 0, 10, 45, 90, 180, 200, 300 }) |azimuth| {
            view.toward_sun = testSun(elevation, azimuth);
            const shadows = settled(view);
            try testing.expect(shadows.holdsWorld());
            const last = shadows.levels[shadows.count - 1].?;
            for (0..8) |i| {
                const corner: Vec3 = .{
                    .x = if (i & 1 == 0) box.min.x else box.max.x,
                    .y = if (i & 2 == 0) box.min.y else box.max.y,
                    .z = if (i & 4 == 0) box.min.z else box.max.z,
                };
                for (placeIn(last, corner)) |value| try testing.expect(value > 0 and value < 1);
            }
        }
    }
}

test "a small turn redraws one level a frame, a large one all at once" {
    var shadows = settled(test_view);
    var view = test_view;
    view.toward_sun = testSun(50, 100);
    try testing.expectEqual(3, shadows.update(view).count());
    view.toward_sun = testSun(50, 100.02);
    try testing.expectEqual(0, shadows.update(view).count());
    view.toward_sun = testSun(50.3, 100);
    var drawn: Set = .empty;
    for (0..3) |_| {
        const due = shadows.update(view);
        try testing.expectEqual(1, due.count());
        drawn.setUnion(due);
    }
    try testing.expectEqual(3, drawn.count());
    try testing.expectEqual(0, shadows.update(view).count());
}

test "the level most out of date is drawn first" {
    var shadows = settled(test_view);
    var view = test_view;
    // Many of the finest level's steps, one or none of the next one's.
    view.camera = view.camera.add(shadows.levels[0].?.axes.u.scale(9));
    try testing.expect(shadows.update(view).isSet(0));
}

test "a changed world redraws every level" {
    var shadows = settled(test_view);
    var view = test_view;
    view.fingerprint = 2;
    try testing.expectEqual(3, shadows.update(view).count());
    view.volume.radius = 121;
    try testing.expectEqual(3, shadows.update(view).count());
}

test "a world past the farthest shadow is followed and never held whole" {
    var view = test_view;
    view.volume.radius = 900;
    var shadows = settled(view);
    try testing.expect(!shadows.holdsWorld());
    view.camera = view.camera.add(shadows.levels[3].?.axes.v.scale(400));
    for (0..4) |_| try testing.expectEqual(1, shadows.update(view).count());
    const place_of_camera = placeIn(shadows.levels[3].?, view.camera);
    try testing.expect(place_of_camera[0] > 0.4 and place_of_camera[0] < 0.6);
}

test "points nearer the sun are deeper toward 1, and light runs along one place" {
    const shadows = settled(test_view);
    for (shadows.levels[0..shadows.count]) |level| {
        const low = placeIn(level.?, test_view.camera);
        const high = placeIn(level.?, test_view.camera.add(test_view.toward_sun.scale(5)));
        try testing.expect(high[2] > low[2]);
        try testing.expectApproxEqAbs(low[0], high[0], 1e-5);
        try testing.expectApproxEqAbs(low[1], high[1], 1e-5);
        try testing.expectApproxEqAbs(5, (high[2] - low[2]) * level.?.depthRange(), 1e-2);
    }
}

test "a caster well inside a level is left out of the coarser ones" {
    const shadows = settled(test_view);
    const near = shadows.levelsFor(.fromCenterHalf(test_view.camera, .{ .x = 0.5, .y = 1, .z = 0.5 }));
    try testing.expect(near.isSet(0) and !near.isSet(1) and !near.isSet(2));
    // Over the finest level's edge, whose pixels also use the next one.
    const level = shadows.levels[0].?;
    const edge = level.axes.u.scale(level.center[0] + level.half_width * 0.8).add(level.axes.v.scale(level.center[1]));
    const both = shadows.levelsFor(.fromCenterHalf(edge, .{ .x = 0.5, .y = 1, .z = 0.5 }));
    try testing.expect(both.isSet(0) and both.isSet(1) and !both.isSet(2));
    const far = shadows.levelsFor(.fromCenterHalf(edge.add(level.axes.u.scale(20)), .{ .x = 0.5, .y = 1, .z = 0.5 }));
    try testing.expect(!far.isSet(0) and far.isSet(1));
}

test "a caster on a tile's edge sets the tiles on both sides" {
    const shadows = settled(test_view);
    var mask: TileMask = @splat(0);
    shadows.markTiles(&mask, .{ .min = .{ 3.0 / 16.0, 0.5 / 16.0 }, .max = .{ 3.0 / 16.0, 0.5 / 16.0 } });
    try testing.expectEqual(0b1100, mask[0]);
    for (mask[1..]) |word| try testing.expectEqual(0, word);
    shadows.markTiles(&mask, .{ .min = .{ -5, -5 }, .max = .{ 5, 5 } });
    for (mask) |word| try testing.expectEqual(~@as(u32, 0), word);
}

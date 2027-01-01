//! What glows, and the few very bright spots of a lightmap, as those beside
//! lamps, for gather rays to aim at. Rays that spread evenly rarely find such a small spot, and
//! the texels whose rays do turn out as bright dots. So all light of what glows,
//! and a spot's above `threshold`, is found both ways, each ray weighed by how likely either way
//! was to take it (Veach and Guibas 1995), which keeps the average exact.

const std = @import("std");
const core = @import("core");
const RayScene = @import("RayScene.zig");
const lightmap_bake = @import("lightmap_bake.zig");
const Vec3 = core.math.Vec3;
const Rgb = [3]f32;

/// Owns its lists; free with `deinit`. Read-only once built, so any number of
/// threads may use it at once.
const BrightSpots = @This();

/// Each one bright texel, those of a group side by side.
spots: std.ArrayList(Spot) = .empty,
groups: std.ArrayList(Group) = .empty,
/// Per texel, its place in `spots`, or `none`; empty when nothing is bright.
places: []u32 = &.{},
/// Per triangle, likewise, by what it gives off by itself; empty when nothing glows.
glowing: []u32 = &.{},

const Spot = struct {
    /// A corner of it, and two sides from there: of a triangle that glows, or of a texel.
    corner: Vec3,
    sides: [2]Vec3,
    is_triangle: bool,
    /// The triangle's own, unit length.
    normal: Vec3,
    /// m^2.
    area: f32,
    /// Light it gives off by itself, or past the threshold, its colour counted, over pi.
    excess: Rgb,
    /// How much of all its light that is.
    excess_share: f32 = 1,
    /// What its colour leaves of each of `lightmap_bake.Sources`.
    tints: lightmap_bake.Sources = @splat(1),
    /// Of a triangle, which kind of lamp it is.
    kind: usize = 0,
    /// Or its triangle.
    texel: u32,
    /// How likely its group's rays go to it or a spot before it.
    share_until: f32 = 0,
    share: f32 = 0,
    group: u32 = 0,

    fn middle(spot: *const Spot) Vec3 {
        return spot.corner.add(spot.sides[0].add(spot.sides[1]).scale(if (spot.is_triangle) 1.0 / 3.0 else 0.5));
    }

    /// Any point on it, as likely as any other.
    fn point(spot: *const Spot, random: std.Random) Vec3 {
        var at = [2]f32{ random.float(f32), random.float(f32) };
        if (spot.is_triangle and at[0] + at[1] > 1) at = .{ 1 - at[0], 1 - at[1] };
        return spot.corner.add(spot.sides[0].scale(at[0])).add(spot.sides[1].scale(at[1]));
    }
};

/// Bright texels near each other that face about the same way, and all glow or none.
const Group = struct {
    first: u32,
    count: u32 = 0,
    /// The middle of its light, and how far its spots are from there, m.
    centre: Vec3 = .zero,
    radius: f32 = 0,
    power: f32 = 0,
    /// Whether it gives off light by itself, and is not just lit.
    glows: bool,
};

const none = std.math.maxInt(u32);

/// Groups are no wider than this, m.
const group_size = 1.0;
/// Bright is this many times the average.
const threshold_multiplier = 4;
/// At most this share of the texels is bright.
const share_max = 0.01;

/// Finds the bright texels of `light`, the light each sample's texel gets.
pub fn init(allocator: std.mem.Allocator, scene: *const RayScene, samples: []const lightmap_bake.Sample, light: []const Rgb) error{OutOfMemory}!BrightSpots {
    var bright: BrightSpots = .{};
    errdefer bright.deinit(allocator);
    try bright.addGlowing(allocator, scene);
    const threshold = try thresholdOf(allocator, samples, light) orelse return bright;
    bright.places = try allocator.alloc(u32, light.len);
    @memset(bright.places, none);

    var by_cell: std.array_hash_map.Auto([4]i32, std.ArrayList(Spot)) = .empty;
    defer {
        for (by_cell.values()) |*list| list.deinit(allocator);
        by_cell.deinit(allocator);
    }
    for (samples) |sample| {
        const value = light[sample.texel];
        const brightness = lightmap_bake.luminance(value);
        if (!(brightness > threshold)) continue;
        const area = sample.across[0].cross(sample.across[1]).length();
        const color = scene.surfaceAt(sample.triangle, sample.position).color;
        var spot: Spot = .{
            .corner = sample.position.sub(sample.across[0].add(sample.across[1]).scale(0.5)),
            .sides = sample.across,
            .is_triangle = false,
            .normal = sample.face_normal,
            .area = area,
            .excess = undefined,
            .excess_share = 1 - threshold / brightness,
            .tints = lightmap_bake.tintsOf(color),
            .texel = sample.texel,
        };
        for (&spot.excess, value, color) |*excess, v, c| excess.* = v * spot.excess_share * c;
        if (!(area * lightmap_bake.luminance(spot.excess) > 0)) continue;
        const key = cellOf(sample.position, sample.face_normal);
        const cell = try by_cell.getOrPutValue(allocator, key, .empty);
        try cell.value_ptr.append(allocator, spot);
    }
    for (by_cell.values()) |cell| try bright.addGroup(allocator, cell.items, false);
    for (bright.spots.items, 0..) |spot, place| if (!spot.is_triangle) {
        bright.places[spot.texel] = @intCast(place);
    };
    return bright;
}

/// All triangles that glow, those of a lamp in one group.
fn addGlowing(bright: *BrightSpots, allocator: std.mem.Allocator, scene: *const RayScene) error{OutOfMemory}!void {
    if (scene.triangle_glows.len == 0) return;
    bright.glowing = try allocator.alloc(u32, scene.triangle_glows.len);
    @memset(bright.glowing, none);
    var by_cell: std.array_hash_map.Auto([4]i32, std.ArrayList(Spot)) = .empty;
    defer {
        for (by_cell.values()) |*list| list.deinit(allocator);
        by_cell.deinit(allocator);
    }
    for (scene.triangle_glows, scene.triangles, scene.face_normals, 0..) |glow, triangle, normal, number| {
        const corner = scene.map.vertices[triangle[0]].position;
        const sides = [2]Vec3{ scene.map.vertices[triangle[1]].position.sub(corner), scene.map.vertices[triangle[2]].position.sub(corner) };
        const spot: Spot = .{
            .corner = corner,
            .sides = sides,
            .is_triangle = true,
            .normal = normal,
            .area = sides[0].cross(sides[1]).length() / 2,
            .excess = glow,
            .kind = scene.kindOf(glow),
            .texel = @intCast(number),
        };
        if (!(spot.area * lightmap_bake.luminance(glow) > 0)) continue;
        const cell = try by_cell.getOrPutValue(allocator, cellOf(spot.middle(), normal), .empty);
        try cell.value_ptr.append(allocator, spot);
    }
    for (by_cell.values()) |cell| try bright.addGroup(allocator, cell.items, true);
    for (bright.spots.items, 0..) |spot, place| bright.glowing[spot.texel] = @intCast(place);
}

pub fn deinit(bright: *BrightSpots, allocator: std.mem.Allocator) void {
    bright.spots.deinit(allocator);
    bright.groups.deinit(allocator);
    allocator.free(bright.places);
    allocator.free(bright.glowing);
    bright.* = undefined;
}

/// The brightness past which a texel is bright, or null when the light is
/// too even for any to be.
fn thresholdOf(allocator: std.mem.Allocator, samples: []const lightmap_bake.Sample, light: []const Rgb) error{OutOfMemory}!?f32 {
    if (samples.len == 0) return null;
    const values = try allocator.alloc(f32, samples.len);
    defer allocator.free(values);
    var sum: f64 = 0;
    for (values, samples) |*value, sample| {
        value.* = lightmap_bake.luminance(light[sample.texel]);
        sum += value.*;
    }
    std.mem.sortUnstable(f32, values, {}, std.sort.asc(f32));
    const kept: usize = @intFromFloat(@as(f32, @floatFromInt(values.len)) * (1 - share_max));
    const average: f32 = @floatCast(sum / @as(f64, @floatFromInt(samples.len)));
    const threshold = @max(average * threshold_multiplier, values[@min(kept, values.len - 1)]);
    return if (values[values.len - 1] > threshold and threshold > 0) threshold else null;
}

/// The cell of space a spot is in, and which way it mostly faces.
fn cellOf(position: Vec3, normal: Vec3) [4]i32 {
    const n = [3]f32{ normal.x, normal.y, normal.z };
    var axis: usize = 0;
    for (1..3) |i| {
        if (@abs(n[i]) > @abs(n[axis])) axis = i;
    }
    const facing: i32 = @intCast(axis * 2 + @intFromBool(n[axis] < 0));
    return .{
        @intFromFloat(@floor(position.x / group_size)),
        @intFromFloat(@floor(position.y / group_size)),
        @intFromFloat(@floor(position.z / group_size)),
        facing,
    };
}

fn addGroup(bright: *BrightSpots, allocator: std.mem.Allocator, spots: []const Spot, glows: bool) error{OutOfMemory}!void {
    const index: u32 = @intCast(bright.groups.items.len);
    var group: Group = .{ .first = @intCast(bright.spots.items.len), .count = @intCast(spots.len), .glows = glows };
    for (spots) |spot| {
        const power = spot.area * lightmap_bake.luminance(spot.excess);
        group.power += power;
        group.centre = group.centre.add(spot.middle().scale(power));
    }
    group.centre = group.centre.scale(1 / group.power);
    var until: f32 = 0;
    for (spots) |spot| {
        const size = if (spot.is_triangle) spot.sides[0].add(spot.sides[1]).length() / 2 else 0;
        group.radius = @max(group.radius, spot.middle().sub(group.centre).length() + size);
        var placed = spot;
        placed.group = index;
        placed.share = spot.area * lightmap_bake.luminance(spot.excess) / group.power;
        until += placed.share;
        placed.share_until = until;
        try bright.spots.append(allocator, placed);
    }
    try bright.groups.append(allocator, group);
}

/// How the rays of one point are shared out over the groups. Holds one
/// thread's scratch; free with `deinit`.
pub const Aim = struct {
    bright: *const BrightSpots,
    /// Per group, how likely a ray goes to it.
    shares: []f32,
    /// How likely to it or a group before it.
    shares_until: []f32,
    origin: Vec3 = .zero,
    normal: Vec3 = .zero,
    /// Rays aimed at bright spots, and rays spread evenly beside them.
    aimed: f32 = 0,
    spread: f32 = 0,

    pub fn init(allocator: std.mem.Allocator, bright: *const BrightSpots) error{OutOfMemory}!Aim {
        const shares = try allocator.alloc(f32, bright.groups.items.len);
        errdefer allocator.free(shares);
        return .{ .bright = bright, .shares = shares, .shares_until = try allocator.alloc(f32, shares.len) };
    }

    pub fn deinit(aim: *Aim, allocator: std.mem.Allocator) void {
        allocator.free(aim.shares);
        allocator.free(aim.shares_until);
        aim.* = undefined;
    }

    /// Readies it for a point at `origin` facing `normal`, which spreads
    /// `spread` rays by the cosine and may aim `aimed` more.
    pub fn turnTo(aim: *Aim, origin: Vec3, normal: Vec3, spread: u32, aimed: u32) void {
        aim.origin = origin;
        aim.normal = normal;
        aim.spread = @floatFromInt(spread);
        // What is lit takes no more than half of the rays from what glows, by which all light may come that is not the sun's.
        var sums: [2]f32 = @splat(0);
        for (aim.shares, aim.bright.groups.items) |*share, group| {
            const to = group.centre.sub(origin);
            const distance = to.length();
            // 0 for a group wholly behind the point.
            const ahead = @max(0, normal.dot(to) + group.radius) / (distance + group.radius + 1e-3);
            share.* = group.power * ahead / (distance * distance + group.radius * group.radius + 1e-3);
            sums[@intFromBool(group.glows)] += share.*;
        }
        aim.aimed = if (sums[0] + sums[1] > 0) @floatFromInt(aimed) else 0;
        const each: f32 = if (sums[0] > 0 and sums[1] > 0) 0.5 else 1;
        var before: f32 = 0;
        for (aim.shares, aim.shares_until, aim.bright.groups.items) |*share, *until, group| {
            const sum = sums[@intFromBool(group.glows)];
            share.* = if (sum > 0) share.* * each / sum else 0;
            before += share.*;
            until.* = before;
        }
    }

    /// Light from the bright spots by the aimed rays, summed over them, and where it is from, by what `sources` has for
    /// each texel; that may be empty.
    pub fn gather(aim: *const Aim, scene: *const RayScene, face_normal: Vec3, sources: []const lightmap_bake.Sources, random: std.Random) struct { light: Rgb, sources: lightmap_bake.Sources } {
        var sum: Rgb = @splat(0);
        var from: lightmap_bake.Sources = @splat(0);
        for (0..@intFromFloat(aim.aimed)) |i| {
            // Evenly over the groups, or chance would leave some out that are all the light there is.
            const group_at = (@as(f32, @floatFromInt(i)) + random.float(f32)) / aim.aimed;
            const spot = aim.pick(group_at, random.float(f32));
            const to = spot.point(random).sub(aim.origin);
            const distance = to.length();
            if (distance < 1e-4) continue;
            const direction = to.scale(1 / distance);
            if (direction.dot(face_normal) <= 0) continue;
            const spread = spreadDensity(aim.normal, direction, spot.normal, distance);
            if (spread <= 0) continue;
            if (scene.blocked(aim.origin, direction, distance * 0.999, random)) continue;
            const weight = spread / (aim.spread * spread + aim.aimed * aim.density(spot));
            for (&sum, spot.excess) |*s, e| s.* += e * weight;
            if (spot.is_triangle) {
                lightmap_bake.addLamp(&from, spot.kind, .{ spot.excess[0] * weight, spot.excess[1] * weight, spot.excess[2] * weight });
            } else if (sources.len > 0) for (&from, sources[spot.texel], spot.tints) |*f, source, tint| {
                f.* += source * tint * spot.excess_share * weight;
            };
        }
        return .{ .light = sum, .sources = from };
    }

    /// How much of the light of `texel` a ray of the evenly spread ones that
    /// met it takes: all but the share the aimed rays account for.
    pub fn kept(aim: *const Aim, texel: u32, direction: Vec3, distance: f32) f32 {
        if (aim.aimed == 0) return 1;
        return if (aim.bright.places.len > 0) aim.keptOf(aim.bright.places[texel], direction, distance) else 1;
    }

    /// Likewise of the light that `triangle` gives off by itself.
    pub fn keptOfGlow(aim: *const Aim, triangle: u32, direction: Vec3, distance: f32) f32 {
        return if (aim.aimed > 0) aim.keptOf(aim.bright.glowing[triangle], direction, distance) else 1;
    }

    fn keptOf(aim: *const Aim, place: u32, direction: Vec3, distance: f32) f32 {
        if (place == none) return 1;
        const spot = &aim.bright.spots.items[place];
        const spread = aim.spread * spreadDensity(aim.normal, direction, spot.normal, distance);
        const aimed = aim.aimed * aim.density(spot);
        if (!(spread + aimed > 0)) return 1;
        return 1 - spot.excess_share * aimed / (spread + aimed);
    }

    fn pick(aim: *const Aim, group_at: f32, spot_at: f32) *const Spot {
        const chosen = std.sort.partitionPoint(f32, aim.shares_until, group_at * aim.shares_until[aim.shares.len - 1], isUntil);
        const group = aim.bright.groups.items[@min(chosen, aim.shares.len - 1)];
        const spots = aim.bright.spots.items[group.first..][0..group.count];
        const index = std.sort.partitionPoint(Spot, spots, spot_at, struct {
            fn before(at: f32, spot: Spot) bool {
                return spot.share_until <= at;
            }
        }.before);
        return &spots[@min(index, spots.len - 1)];
    }

    fn isUntil(at: f32, until: f32) bool {
        return until <= at;
    }

    /// How likely an aimed ray goes to a point on `spot`, per m^2.
    fn density(aim: *const Aim, spot: *const Spot) f32 {
        return aim.shares[spot.group] * spot.share / spot.area;
    }
};

/// How likely a ray spread by the cosine around `normal` goes to a point
/// `distance` along `direction` on a surface facing `facing`, per m^2.
fn spreadDensity(normal: Vec3, direction: Vec3, facing: Vec3, distance: f32) f32 {
    const leaving = @max(0, normal.dot(direction));
    const arriving = @max(0, -facing.dot(direction));
    return leaving * arriving / (std.math.pi * distance * distance);
}

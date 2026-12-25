//! The few very bright spots of a lightmap, as those beside lamps, for gather
//! rays to aim at. Rays that spread evenly rarely find such a small spot, and
//! the texels whose rays do turn out as bright dots. So a spot's light above
//! `threshold` is found both ways, each ray weighed by how likely either way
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

const Spot = struct {
    position: Vec3,
    /// How far the next texel is along the lightmap's u and v, m.
    across: [2]Vec3,
    /// The triangle's own, unit length.
    normal: Vec3,
    /// m^2.
    area: f32,
    /// Light it gives off past the threshold, its colour counted, over pi.
    excess: Rgb,
    /// `excess` before its colour, as the lightmap holds it.
    excess_light: Rgb,
    /// How likely its group's rays go to it or a spot before it.
    share_until: f32,
    share: f32,
    group: u32,
};

/// Bright texels near each other that face about the same way.
const Group = struct {
    first: u32,
    count: u32 = 0,
    /// The middle of its light, and how far its spots are from there, m.
    centre: Vec3 = .zero,
    radius: f32 = 0,
    power: f32 = 0,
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
    const threshold = try thresholdOf(allocator, samples, light) orelse return bright;
    bright.places = try allocator.alloc(u32, light.len);
    @memset(bright.places, none);

    var by_cell: std.array_hash_map.Auto([4]i32, std.ArrayList(Spot)) = .empty;
    defer {
        for (by_cell.values()) |*list| list.deinit(allocator);
        by_cell.deinit(allocator);
    }
    var texels: std.array_hash_map.Auto([4]i32, std.ArrayList(u32)) = .empty;
    defer {
        for (texels.values()) |*list| list.deinit(allocator);
        texels.deinit(allocator);
    }
    for (samples) |sample| {
        const value = light[sample.texel];
        const brightness = lightmap_bake.luminance(value);
        if (!(brightness > threshold)) continue;
        const area = sample.across[0].cross(sample.across[1]).length();
        const color = scene.surfaceAt(sample.triangle, sample.position).color;
        var spot: Spot = .{
            .position = sample.position,
            .across = sample.across,
            .normal = sample.face_normal,
            .area = area,
            .excess = undefined,
            .excess_light = undefined,
            .share_until = 0,
            .share = 0,
            .group = 0,
        };
        for (&spot.excess, &spot.excess_light, value, color) |*excess, *excess_light, v, c| {
            excess_light.* = v * (1 - threshold / brightness);
            excess.* = excess_light.* * c;
        }
        if (!(area * lightmap_bake.luminance(spot.excess) > 0)) continue;
        const key = cellOf(sample.position, sample.face_normal);
        const cell = try by_cell.getOrPutValue(allocator, key, .empty);
        try cell.value_ptr.append(allocator, spot);
        const cell_texels = try texels.getOrPutValue(allocator, key, .empty);
        try cell_texels.value_ptr.append(allocator, sample.texel);
    }
    for (by_cell.values(), texels.values()) |cell, cell_texels| try bright.addGroup(allocator, cell.items, cell_texels.items);
    return bright;
}

pub fn deinit(bright: *BrightSpots, allocator: std.mem.Allocator) void {
    bright.spots.deinit(allocator);
    bright.groups.deinit(allocator);
    allocator.free(bright.places);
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

fn addGroup(bright: *BrightSpots, allocator: std.mem.Allocator, spots: []const Spot, texels: []const u32) error{OutOfMemory}!void {
    const index: u32 = @intCast(bright.groups.items.len);
    var group: Group = .{ .first = @intCast(bright.spots.items.len), .count = @intCast(spots.len) };
    for (spots) |spot| {
        const power = spot.area * lightmap_bake.luminance(spot.excess);
        group.power += power;
        group.centre = group.centre.add(spot.position.scale(power));
    }
    group.centre = group.centre.scale(1 / group.power);
    var until: f32 = 0;
    for (spots, texels) |spot, texel| {
        group.radius = @max(group.radius, spot.position.sub(group.centre).length());
        var placed = spot;
        placed.group = index;
        placed.share = spot.area * lightmap_bake.luminance(spot.excess) / group.power;
        until += placed.share;
        placed.share_until = until;
        bright.places[texel] = @intCast(bright.spots.items.len);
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
    origin: Vec3 = .zero,
    normal: Vec3 = .zero,
    /// Rays aimed at bright spots, and rays spread evenly beside them.
    aimed: f32 = 0,
    spread: f32 = 0,

    pub fn init(allocator: std.mem.Allocator, bright: *const BrightSpots) error{OutOfMemory}!Aim {
        return .{ .bright = bright, .shares = try allocator.alloc(f32, bright.groups.items.len) };
    }

    pub fn deinit(aim: *Aim, allocator: std.mem.Allocator) void {
        allocator.free(aim.shares);
        aim.* = undefined;
    }

    /// Readies it for a point at `origin` facing `normal`, which spreads
    /// `spread` rays by the cosine and may aim `aimed` more.
    pub fn turnTo(aim: *Aim, origin: Vec3, normal: Vec3, spread: u32, aimed: u32) void {
        aim.origin = origin;
        aim.normal = normal;
        aim.spread = @floatFromInt(spread);
        var sum: f32 = 0;
        for (aim.shares, aim.bright.groups.items) |*share, group| {
            const to = group.centre.sub(origin);
            const distance = to.length();
            // 0 for a group wholly behind the point.
            const ahead = @max(0, normal.dot(to) + group.radius) / (distance + group.radius + 1e-3);
            share.* = group.power * ahead / (distance * distance + group.radius * group.radius + 1e-3);
            sum += share.*;
        }
        aim.aimed = if (sum > 0) @floatFromInt(aimed) else 0;
        if (sum > 0) for (aim.shares) |*share| {
            share.* /= sum;
        };
    }

    /// Light from the bright spots by the aimed rays, summed over them.
    pub fn gather(aim: *const Aim, scene: *const RayScene, face_normal: Vec3, random: std.Random) Rgb {
        var sum: Rgb = @splat(0);
        for (0..@intFromFloat(aim.aimed)) |_| {
            const spot = aim.pick(random.float(f32), random.float(f32));
            // Anywhere on the texel, as the evenly spread rays meet it.
            const point = spot.position.add(spot.across[0].scale(random.float(f32) - 0.5)).add(spot.across[1].scale(random.float(f32) - 0.5));
            const to = point.sub(aim.origin);
            const distance = to.length();
            if (distance < 1e-4) continue;
            const direction = to.scale(1 / distance);
            if (direction.dot(face_normal) <= 0) continue;
            const spread = spreadDensity(aim.normal, direction, spot.normal, distance);
            if (spread <= 0) continue;
            if (scene.blocked(aim.origin, direction, distance * 0.999, random)) continue;
            const weight = spread / (aim.spread * spread + aim.aimed * aim.density(spot));
            for (&sum, spot.excess) |*s, e| s.* += e * weight;
        }
        return sum;
    }

    /// What a ray of the evenly spread ones that met `texel` takes from it:
    /// `light` less the share the aimed rays account for.
    pub fn less(aim: *const Aim, texel: u32, direction: Vec3, distance: f32, light: Rgb) Rgb {
        if (aim.aimed == 0) return light;
        const place = aim.bright.places[texel];
        if (place == none) return light;
        const spot = &aim.bright.spots.items[place];
        const spread = aim.spread * spreadDensity(aim.normal, direction, spot.normal, distance);
        const aimed = aim.aimed * aim.density(spot);
        if (!(spread + aimed > 0)) return light;
        var kept = light;
        for (&kept, spot.excess_light) |*k, e| k.* -= e * aimed / (spread + aimed);
        return kept;
    }

    fn pick(aim: *const Aim, group_at: f32, spot_at: f32) *const Spot {
        var left = group_at;
        var chosen: usize = 0;
        for (aim.shares, 0..) |share, i| {
            if (share <= 0) continue;
            chosen = i;
            if (left < share) break;
            left -= share;
        }
        const group = aim.bright.groups.items[chosen];
        const spots = aim.bright.spots.items[group.first..][0..group.count];
        const index = std.sort.partitionPoint(Spot, spots, spot_at, struct {
            fn before(at: f32, spot: Spot) bool {
                return spot.share_until <= at;
            }
        }.before);
        return &spots[@min(index, spots.len - 1)];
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

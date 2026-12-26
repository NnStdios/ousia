//! The mesh a `LooseGround` is drawn with: square patches of as many
//! triangles each, larger the farther they are, whose corners move onto those
//! of the next larger before that takes over, so nothing pops (Strugar,
//! "Continuous Distance-Dependent Level of Detail", 2010). Finer where
//! something was pressed in, as only that has more shape than its slopes show.
//! A strip hanging down round each closes the seams between the two kinds. No Vulkan.

const std = @import("std");
const core = @import("core");
const Frustum = @import("Frustum.zig");
const LooseGround = @import("LooseGround.zig");
const LooseGroundTiles = @import("LooseGroundTiles.zig");

const Vec3 = core.math.Vec3;

/// Squares along each side of a patch, an even number.
pub const quads = 8;
/// How long the sides of the smallest squares are, m.
const spacing_min: f32 = 0.01;
/// How far from the camera those go, m, before ones twice as long take over,
/// and how many times as far each next size goes. Less than twice, as the
/// ground is seen the flatter the farther it is, and triangles less than a
/// pixel high cost the most.
const reach_min: f32 = 2.2;
/// How many times as far they go where nothing was pressed in.
const reach_untouched: f32 = 0.4;
const reach_growth: f32 = 1.6;
/// The share of its reach over which a size's corners move.
const morph_share: f32 = 0.2;
/// Larger ones would not have the room to move before the next takes over.
const size_max = 5;
/// Squares of this many patches are more than the largest ground.
const root_max = 10;

/// One patch; must match `Patch` in `shaders/loose_ground.slang`.
pub const Patch = extern struct {
    /// World x and z of its first corner.
    corner: [2]f32,
    /// Between two corners, m.
    spacing: f32,
    /// How far from the camera its corners start to move, and are there, m.
    morph_from: f32,
    morph_to: f32,
    padding: [3]f32 = @splat(0),
};

/// Appends the patches of `ground`, lying `depth` deep with `tiles` over all of it, that `frustum` may see
/// from `eye`, the nearest about first.
pub fn select(gpa: std.mem.Allocator, out: *std.ArrayList(Patch), ground: *const LooseGround, depth: f32, tiles: *const LooseGroundTiles, frustum: Frustum, eye: Vec3) std.mem.Allocator.Error!void {
    const longest = @max(ground.size[0], ground.size[1]);
    var size: u5 = 0;
    while (sideOf(size) < longest and size < root_max) size += 1;
    const selection: Selection = .{ .gpa = gpa, .out = out, .ground = ground, .height = 2 * depth, .tiles = tiles, .frustum = frustum, .eye = eye };
    try selection.visit(.{ ground.corner.x, ground.corner.z }, size);
}

fn spacingOf(size: u5) f32 {
    return spacing_min * @as(f32, @floatFromInt(@as(u32, 1) << size));
}

fn sideOf(size: u5) f32 {
    return spacingOf(size) * quads;
}

/// How far from the camera squares of `size` go.
fn reachOf(size: u5) f32 {
    return reach_min * std.math.pow(f32, reach_growth, @floatFromInt(size));
}

const Selection = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(Patch),
    ground: *const LooseGround,
    height: f32,
    tiles: *const LooseGroundTiles,
    frustum: Frustum,
    eye: Vec3,

    /// Adds the square of `size` at `corner`, or what it is made of.
    fn visit(s: Selection, corner: [2]f32, size: u5) std.mem.Allocator.Error!void {
        const side = sideOf(size);
        const box: core.math.Aabb = .{
            .min = .{ .x = corner[0], .y = s.ground.corner.y, .z = corner[1] },
            .max = .{ .x = corner[0] + side, .y = s.ground.corner.y + s.height, .z = corner[1] + side },
        };
        if (corner[0] >= s.ground.corner.x + s.ground.size[0] or corner[1] >= s.ground.corner.z + s.ground.size[1]) return;
        if (!s.frustum.intersects(box)) return;
        const from_corner = [2]f32{ corner[0] - s.ground.corner.x, corner[1] - s.ground.corner.z };
        const scale: f32 = if (s.tiles.anyTouched(from_corner, .{ from_corner[0] + side, from_corner[1] + side })) 1 else reach_untouched;
        if (size > size_max or (size > 0 and distanceTo(box, s.eye) < scale * reachOf(size - 1))) {
            const half = side / 2;
            // From the quarter the camera is over or nearest to.
            const right: u1 = @intFromBool(s.eye.x > corner[0] + half);
            const far: u1 = @intFromBool(s.eye.z > corner[1] + half);
            for ([_][2]u1{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |flip| {
                try s.visit(.{ corner[0] + half * @as(f32, @floatFromInt(right ^ flip[0])), corner[1] + half * @as(f32, @floatFromInt(far ^ flip[1])) }, size - 1);
            }
            return;
        }
        // The largest have none to move onto.
        const reach = if (size == size_max) 4 * LooseGround.side_max else scale * reachOf(size);
        try s.out.append(s.gpa, .{ .corner = corner, .spacing = spacingOf(size), .morph_from = reach * (1 - morph_share), .morph_to = reach });
    }
};

/// 0 inside `box`.
fn distanceTo(box: core.math.Aabb, point: Vec3) f32 {
    const x = @max(box.min.x - point.x, 0, point.x - box.max.x);
    const y = @max(box.min.y - point.y, 0, point.y - box.max.y);
    const z = @max(box.min.z - point.z, 0, point.z - box.max.z);
    return @sqrt(x * x + y * y + z * z);
}

const testing = std.testing;

/// Sees everything.
const open: Frustum = .{ .planes = @splat(.{ .normal = .{ .x = 0, .y = 1, .z = 0 }, .d = 1e6 }) };

fn patchesFrom(eye: Vec3, pressed: []const LooseGround.Press) !std.ArrayList(Patch) {
    const ground: LooseGround = .{ .corner = .{ .x = -20, .y = 0, .z = 3 }, .size = .{ 40, 30 } };
    var out: std.ArrayList(Patch) = .empty;
    errdefer out.deinit(testing.allocator);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground.cell_size, .{ 42, 32 });
    defer tiles.deinit();
    tiles.moveTo(.{ 21 * tiles.tile_size, 16 * tiles.tile_size });
    try tiles.plan(pressed, 0, .{ ground.corner.x, ground.corner.z }, 0);
    try select(testing.allocator, &out, &ground, 0.2, &tiles, open, eye);
    return out;
}

test "patches cover the ground once, and are finer where something was pressed in" {
    const press: LooseGround.Press = .{ .at = .{ 3, 12 }, .half_width = 0.1, .half_length = 0.1, .share = 1 };
    var out = try patchesFrom(.{ .x = 1, .y = 1.7, .z = 10 }, &.{press});
    defer out.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    for (0..500) |_| {
        const x = -20 + 40 * prng.random().float(f32);
        const z = 3 + 30 * prng.random().float(f32);
        var over: u32 = 0;
        for (out.items) |patch| {
            const side = patch.spacing * quads;
            if (x >= patch.corner[0] and x < patch.corner[0] + side and z >= patch.corner[1] and z < patch.corner[1] + side) over += 1;
        }
        try testing.expectEqual(1, over);
    }
    try testing.expect(spacingAt(out.items, press.at) < spacingAt(out.items, .{ -1, 8 }));
}

fn spacingAt(patches: []const Patch, at: [2]f32) f32 {
    for (patches) |patch| {
        const side = patch.spacing * quads;
        if (at[0] >= patch.corner[0] and at[0] < patch.corner[0] + side and at[1] >= patch.corner[1] and at[1] < patch.corner[1] + side) return patch.spacing;
    }
    unreachable;
}

test "where patches of two sizes meet, the smaller one's corners are there and the larger one's have not begun to move" {
    // Pressed in all over, as only between equally fine ones they have to meet.
    const press: LooseGround.Press = .{ .at = .{ 0, 18 }, .half_width = 16, .half_length = 16, .share = 1 };
    var out = try patchesFrom(.{ .x = 1, .y = 1.7, .z = 10 }, &.{press});
    defer out.deinit(testing.allocator);
    const eye: Vec3 = .{ .x = 1, .y = 1.7, .z = 10 };
    var meetings: u32 = 0;
    for (out.items) |small| for (out.items) |large| {
        if (small.spacing >= large.spacing) continue;
        const side = small.spacing * quads;
        const large_side = large.spacing * quads;
        const beside_x = small.corner[0] + side == large.corner[0] or large.corner[0] + large_side == small.corner[0];
        if (!beside_x or small.corner[1] < large.corner[1] or small.corner[1] + side > large.corner[1] + large_side) continue;
        meetings += 1;
        try testing.expectEqual(2 * small.spacing, large.spacing);
        const x = if (small.corner[0] + side == large.corner[0]) large.corner[0] else small.corner[0];
        for (0..quads + 1) |i| {
            const at: Vec3 = .{ .x = x, .y = 0, .z = small.corner[1] + small.spacing * @as(f32, @floatFromInt(i)) };
            const distance = at.sub(eye).length();
            try testing.expect(distance >= small.morph_to);
            try testing.expect(distance <= large.morph_from);
        }
    };
    try testing.expect(meetings > 10);
}

//! Fog lying in a box over the ground, level on top, which what moves
//! through it stirs; see `Renderer.setGroundFogs`. It is thickest at the
//! box's floor and gone at its top, and fades out toward its sides.

const std = @import("std");
const core = @import("core");

const Aabb = core.math.Aabb;
const Vec3 = core.math.Vec3;

/// Plain data; copy freely.
pub const GroundFog = @This();

/// The most fogs at once; each keeps images of its own.
pub const fogs_max = 4;

/// The middle of the box's floor, world metres.
position: Vec3,
/// Width along X, height, and depth along Z, m.
size: Vec3,
/// Light lost per metre in the thickest fog at the floor.
density: f32 = 3,
/// Linear RGB, 0 to 1: the share of light it scatters.
color: [3]f32 = @splat(0.9),

/// A fog with what the map around it does to it, one value per cell of its
/// `grid`, row by row along X, the rows going along Z.
pub const Desc = struct {
    fog: GroundFog,
    /// Per cell, whether a wall is there, which the flow goes round. Empty is no walls.
    blocked: []const bool = &.{},
    /// Per light cell, the baked light. Empty lights it by the open sky, or
    /// a fixed sun and sky without one, as what has no baked light is.
    light: []const Light = &.{},
};

/// The light around a point, the mean over every direction.
pub const Light = struct {
    /// Linear RGB: the mean of a `DrawList.AmbientCube`'s faces.
    ambient: [3]f32 = @splat(0),
    /// Of the mean of a `DrawList.SkyCube`'s faces, which adds the sky's light live.
    sky_color: [3]f32 = @splat(0),
    sky_direction: [3]f32 = @splat(0),
    /// See `DrawList.SkyResponse.lamps`.
    lamps: f32 = 1,
};

/// Something moving through fog, as an upright cylinder.
pub const Stirrer = struct {
    /// The middle of its foot, world metres.
    position: Vec3,
    /// m/s. What stands still stirs nothing.
    velocity: Vec3,
    /// m.
    radius: f32,
    /// m.
    height: f32,
};

/// Why a fog cannot be made.
pub const Error = error{InvalidGroundFog};

/// Finds a fog that cannot be made: a side that is no positive number, a
/// density or colour under 0, or arrays of `desc` that are not one value per cell.
pub fn validate(desc: *const Desc) Error!void {
    const fog = desc.fog;
    const positive = [_]f32{ fog.size.x, fog.size.y, fog.size.z };
    for (positive) |side| if (!(side > 0) or side > size_max) return error.InvalidGroundFog;
    const finite = [_]f32{ fog.position.x, fog.position.y, fog.position.z, fog.density } ++ fog.color;
    for (finite) |value| if (!std.math.isFinite(value)) return error.InvalidGroundFog;
    if (fog.density < 0 or @min(fog.color[0], fog.color[1], fog.color[2]) < 0) return error.InvalidGroundFog;
    const cells = fog.grid();
    if (desc.blocked.len != 0 and desc.blocked.len != cells.count()) return error.InvalidGroundFog;
    if (desc.light.len != 0 and desc.light.len != cells.lightCount()) return error.InvalidGroundFog;
}

/// The longest a side may be, m.
const size_max = 10_000;

/// The world-space box holding it.
pub fn bounds(fog: GroundFog) Aabb {
    const half: Vec3 = .{ .x = fog.size.x / 2, .y = 0, .z = fog.size.z / 2 };
    return .{ .min = fog.position.sub(half), .max = fog.position.add(half).add(.{ .x = 0, .y = fog.size.y, .z = 0 }) };
}

/// The square cells a fog is worked out in, seen from above. They may reach
/// a little past its box on every side, as their numbers are rounded up.
pub const Grid = struct {
    /// Along each side, m.
    cell_size: f32,
    /// Cells along X, a multiple of `cells_multiple`.
    width: u32,
    /// Cells along Z, a multiple of `cells_multiple`.
    depth: u32,
    /// World X and Z of the first cell's outer corner.
    corner: [2]f32,

    pub fn count(grid_: Grid) usize {
        return @as(usize, grid_.width) * grid_.depth;
    }

    /// Light cells are `light_cells` cells wide each way.
    pub fn lightCount(grid_: Grid) usize {
        return @as(usize, grid_.width / light_cells) * (grid_.depth / light_cells);
    }

    /// World X and Z of the middle of cell `x`, `z`.
    pub fn cellMiddle(grid_: Grid, x: usize, z: usize) [2]f32 {
        return grid_.middle(x, z, grid_.cell_size);
    }

    /// World X and Z of the middle of light cell `x`, `z`.
    pub fn lightMiddle(grid_: Grid, x: usize, z: usize) [2]f32 {
        return grid_.middle(x, z, grid_.cell_size * light_cells);
    }

    fn middle(grid_: Grid, x: usize, z: usize, size: f32) [2]f32 {
        return .{
            grid_.corner[0] + (@as(f32, @floatFromInt(x)) + 0.5) * size,
            grid_.corner[1] + (@as(f32, @floatFromInt(z)) + 0.5) * size,
        };
    }
};

/// Cells along each side of a light cell.
pub const light_cells = 8;
/// So that the smallest copy of the density, 16 times smaller, has whole cells.
pub const cells_multiple = 16;
/// The most cells along a side.
pub const cells_max = 512;
/// The smallest cells, m: a player's wake is several wide.
const cell_size_min: f32 = 0.125;

/// How many cells the fog is worked out in, and where they are. `size` must be valid.
pub fn grid(fog: GroundFog) Grid {
    var cell_size = cell_size_min;
    while (@max(fog.size.x, fog.size.z) > cell_size * cells_max) cell_size *= 2;
    const width = cellsAlong(fog.size.x, cell_size);
    const depth = cellsAlong(fog.size.z, cell_size);
    return .{
        .cell_size = cell_size,
        .width = width,
        .depth = depth,
        .corner = .{
            fog.position.x - @as(f32, @floatFromInt(width)) * cell_size / 2,
            fog.position.z - @as(f32, @floatFromInt(depth)) * cell_size / 2,
        },
    };
}

fn cellsAlong(side: f32, cell_size: f32) u32 {
    const cells: u32 = @intFromFloat(@max(@ceil(side / cell_size), 1));
    return std.mem.alignForward(u32, cells, cells_multiple);
}

const testing = std.testing;

fn testFog(width: f32, depth: f32) GroundFog {
    return .{ .position = .{ .x = 10, .y = 1, .z = -5 }, .size = .{ .x = width, .y = 0.6, .z = depth } };
}

test "grids of tiny, long, and huge fogs hold the whole box in few enough cells" {
    const Case = struct { width: f32, depth: f32, cell_size: f32, cells: [2]u32 };
    for ([_]Case{
        .{ .width = 0.01, .depth = 0.5, .cell_size = 0.125, .cells = .{ 16, 16 } },
        .{ .width = 16, .depth = 16, .cell_size = 0.125, .cells = .{ 128, 128 } },
        .{ .width = 16.1, .depth = 2.1, .cell_size = 0.125, .cells = .{ 144, 32 } },
        .{ .width = 64, .depth = 1, .cell_size = 0.125, .cells = .{ 512, 16 } },
        .{ .width = 64.1, .depth = 1, .cell_size = 0.25, .cells = .{ 272, 16 } },
        .{ .width = 10_000, .depth = 9_000, .cell_size = 32, .cells = .{ 320, 288 } },
    }) |case| {
        const fog = testFog(case.width, case.depth);
        const cells = fog.grid();
        try testing.expectEqual(case.cell_size, cells.cell_size);
        try testing.expectEqual(case.cells, [2]u32{ cells.width, cells.depth });
        const box = fog.bounds();
        const last = cells.cellMiddle(cells.width - 1, cells.depth - 1);
        try testing.expect(cells.corner[0] <= box.min.x and cells.corner[1] <= box.min.z);
        try testing.expect(last[0] + cells.cell_size / 2 >= box.max.x - 1e-3 and last[1] + cells.cell_size / 2 >= box.max.z - 1e-3);
    }
}

test "light cells cover the same ground as the cells they hold" {
    const cells = testFog(16, 32).grid();
    try testing.expectEqual(cells.count(), cells.lightCount() * light_cells * light_cells);
    const first = cells.cellMiddle(0, 0);
    const eighth = cells.cellMiddle(light_cells - 1, light_cells - 1);
    const light = cells.lightMiddle(0, 0);
    try testing.expectApproxEqAbs((first[0] + eighth[0]) / 2, light[0], 1e-4);
    try testing.expectApproxEqAbs((first[1] + eighth[1]) / 2, light[1], 1e-4);
}

test "fogs without a size, with broken numbers, or with arrays of another grid are refused" {
    var desc: Desc = .{ .fog = testFog(2, 2) };
    try validate(&desc);
    var blocked: [256]bool = @splat(false);
    desc.blocked = &blocked;
    try validate(&desc);
    desc.blocked = blocked[1..];
    try testing.expectError(error.InvalidGroundFog, validate(&desc));
    desc.blocked = &.{};
    desc.light = &.{.{}};
    try testing.expectError(error.InvalidGroundFog, validate(&desc));
    desc.light = &.{};
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32) }) |side| {
        desc.fog = testFog(side, 2);
        try testing.expectError(error.InvalidGroundFog, validate(&desc));
    }
    desc.fog = testFog(2, 2);
    desc.fog.density = std.math.nan(f32);
    try testing.expectError(error.InvalidGroundFog, validate(&desc));
}

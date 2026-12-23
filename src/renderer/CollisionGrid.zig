//! Triangles sorted into the cells of a uniform grid, so a shader finds the
//! few a short path may cross. `shaders/particle_collision.slang` walks it.
//! Knows nothing of the GPU.

const std = @import("std");
const core = @import("core");

const Vec3 = core.math.Vec3;

/// Owns its lists; free with `deinit`.
pub const CollisionGrid = @This();

/// The most cells; a larger mesh gets larger cells instead.
const cells_max = 1 << 20;
/// Side of a cell unless there would be too many, m.
const cell_size_min = 1.0;
/// A triangle is listed in every cell it comes this close to, m, so one on
/// a cell's edge is found from both sides, however a position is rounded.
const cell_margin = 0.005;

/// Triangles wound so that `(b - a) x (c - a)` points out of the solid: a
/// path only hits them from there. Each index is one of `vertices`.
pub const Mesh = struct {
    vertices: []const Vec3 = &.{},
    triangles: []const [3]u32 = &.{},
};

/// Must match `CollisionCell` in `shaders/particle_collision.slang`.
pub const Cell = extern struct {
    /// Of its run of `references`. In an empty cell, how many cells away
    /// the nearest that is not empty is, diagonal steps counting as one.
    first: u32,
    count: u32,
};

/// Must match `CollisionTriangle` in `shaders/particle_collision.slang`.
pub const Triangle = extern struct {
    corner: Vec3,
    /// The normal, out of the solid, fills the gaps: a shader may not read
    /// three floats that cross a multiple of 16 bytes.
    normal_x: f32,
    /// From `corner` to the second and third.
    edge_b: Vec3,
    normal_y: f32,
    edge_c: Vec3,
    normal_z: f32,

    /// Unit length.
    pub fn normal(triangle: Triangle) Vec3 {
        return .{ .x = triangle.normal_x, .y = triangle.normal_y, .z = triangle.normal_z };
    }
};

/// A triangle in a cell.
const Listing = struct { cell: u32, triangle: u32 };

/// The corner of cell 0, m.
low: Vec3 = .zero,
/// Side of a cell, m.
cell_size: f32 = cell_size_min,
/// Cells along x, y, and z; all 0 without triangles.
counts: [3]u32 = @splat(0),
/// Along x first, then y, then z.
cells: []Cell = &.{},
/// Into `triangles`, cell by cell.
references: []u32 = &.{},
triangles: []Triangle = &.{},
/// Farthest a corner is from the mesh's origin, m.
reach: f32 = 0,

/// Sorts `mesh`, which is only read during the call. Triangles without an
/// area are left out.
pub fn init(gpa: std.mem.Allocator, mesh: Mesh) std.mem.Allocator.Error!CollisionGrid {
    var grid: CollisionGrid = .{};
    errdefer grid.deinit(gpa);
    grid.triangles = try facing(gpa, mesh);
    if (grid.triangles.len == 0) return grid;
    grid.fit();
    var listings: std.ArrayList(Listing) = .empty;
    defer listings.deinit(gpa);
    for (grid.triangles, 0..) |triangle, i| try grid.list(gpa, &listings, triangle, @intCast(i));
    grid.cells = try gpa.alloc(Cell, grid.cellCount());
    grid.references = try gpa.alloc(u32, listings.items.len);
    grid.sort(listings.items);
    grid.measureGaps();
    return grid;
}

pub fn deinit(grid: *CollisionGrid, gpa: std.mem.Allocator) void {
    gpa.free(grid.cells);
    gpa.free(grid.references);
    gpa.free(grid.triangles);
}

/// Its cells, references, and triangles, as bytes for the GPU.
pub fn parts(grid: *const CollisionGrid) [3][]const u8 {
    return .{ std.mem.sliceAsBytes(grid.cells), std.mem.sliceAsBytes(grid.references), std.mem.sliceAsBytes(grid.triangles) };
}

/// The most triangles in one cell: what a path there is tested against.
pub fn fullestCell(grid: *const CollisionGrid) u32 {
    var fullest: u32 = 0;
    for (grid.cells) |cell| fullest = @max(fullest, cell.count);
    return fullest;
}

fn facing(gpa: std.mem.Allocator, mesh: Mesh) std.mem.Allocator.Error![]Triangle {
    var triangles: std.ArrayList(Triangle) = try .initCapacity(gpa, mesh.triangles.len);
    errdefer triangles.deinit(gpa);
    for (mesh.triangles) |corners| {
        const a = mesh.vertices[corners[0]];
        const edge_b = mesh.vertices[corners[1]].sub(a);
        const edge_c = mesh.vertices[corners[2]].sub(a);
        const out = edge_b.cross(edge_c);
        const area = out.length();
        if (!(area > 0) or !std.math.isFinite(area)) continue;
        const normal = out.scale(1 / area);
        triangles.appendAssumeCapacity(.{ .corner = a, .normal_x = normal.x, .edge_b = edge_b, .normal_y = normal.y, .edge_c = edge_c, .normal_z = normal.z });
    }
    return triangles.toOwnedSlice(gpa);
}

/// Picks the cells' size and number so that they hold every triangle.
fn fit(grid: *CollisionGrid) void {
    var low = grid.triangles[0].corner;
    var high = low;
    for (grid.triangles) |triangle| {
        for (cornersOf(triangle)) |corner| {
            low = .{ .x = @min(low.x, corner.x), .y = @min(low.y, corner.y), .z = @min(low.z, corner.z) };
            high = .{ .x = @max(high.x, corner.x), .y = @max(high.y, corner.y), .z = @max(high.z, corner.z) };
            grid.reach = @max(grid.reach, corner.length());
        }
    }
    const margin: Vec3 = .{ .x = cell_margin, .y = cell_margin, .z = cell_margin };
    grid.low = low.sub(margin);
    const size = array(high.add(margin).sub(grid.low));
    while (true) : (grid.cell_size *= 2) {
        var total: f64 = 1;
        for (size) |length| total *= @ceil(length / grid.cell_size);
        if (total <= cells_max) break;
    }
    for (&grid.counts, size) |*count, length| count.* = @max(1, @as(u32, @ceil(length / grid.cell_size)));
}

fn cellCount(grid: *const CollisionGrid) usize {
    return @as(usize, grid.counts[0]) * grid.counts[1] * grid.counts[2];
}

/// Adds the cells `triangle`, number `index`, comes within `cell_margin` of.
fn list(grid: *const CollisionGrid, gpa: std.mem.Allocator, listings: *std.ArrayList(Listing), triangle: Triangle, index: u32) std.mem.Allocator.Error!void {
    var first: [3]u32 = undefined;
    var last: [3]u32 = undefined;
    var corners: [3][3]f32 = undefined;
    for (&corners, cornersOf(triangle)) |*corner, position| corner.* = array(position.sub(grid.low));
    for (&first, &last, grid.counts, 0..) |*from, *to, count, axis| {
        const least = @min(corners[0][axis], corners[1][axis], corners[2][axis]) - cell_margin;
        const most = @max(corners[0][axis], corners[1][axis], corners[2][axis]) + cell_margin;
        from.* = @min(@as(u32, @floor(@max(least, 0) / grid.cell_size)), count - 1);
        to.* = @min(@as(u32, @floor(most / grid.cell_size)), count - 1);
    }
    const half = grid.cell_size / 2 + cell_margin;
    for (first[2]..last[2] + 1) |z| for (first[1]..last[1] + 1) |y| for (first[0]..last[0] + 1) |x| {
        const middle: Vec3 = .{ .x = grid.middleOf(x), .y = grid.middleOf(y), .z = grid.middleOf(z) };
        if (!touches(triangle, triangle.corner.sub(grid.low).sub(middle), half)) continue;
        const cell = (z * grid.counts[1] + y) * grid.counts[0] + x;
        try listings.append(gpa, .{ .cell = @intCast(cell), .triangle = index });
    };
}

fn middleOf(grid: *const CollisionGrid, cell: usize) f32 {
    return (@as(f32, @floatFromInt(cell)) + 0.5) * grid.cell_size;
}

/// Whether `triangle`, its first corner at `corner`, reaches into the cube
/// around the origin with sides of twice `half`: no axis tells them apart
/// (Akenine-Moller). The cube's own axes are left to the caller.
fn touches(triangle: Triangle, corner: Vec3, half: f32) bool {
    const normal = triangle.normal();
    if (@abs(normal.dot(corner)) > half * (@abs(normal.x) + @abs(normal.y) + @abs(normal.z))) return false;
    for ([_]Vec3{ triangle.edge_b, triangle.edge_c, triangle.edge_c.sub(triangle.edge_b) }) |edge| {
        const axes = [3]Vec3{
            .{ .x = 0, .y = -edge.z, .z = edge.y },
            .{ .x = edge.z, .y = 0, .z = -edge.x },
            .{ .x = -edge.y, .y = edge.x, .z = 0 },
        };
        for (axes) |axis| {
            const a = axis.dot(corner);
            const b = a + axis.dot(triangle.edge_b);
            const c = a + axis.dot(triangle.edge_c);
            const extent = half * (@abs(axis.x) + @abs(axis.y) + @abs(axis.z));
            if (@min(a, b, c) > extent or @max(a, b, c) < -extent) return false;
        }
    }
    return true;
}

/// Writes `cells` and `references` from `listings`.
fn sort(grid: *CollisionGrid, listings: []const Listing) void {
    @memset(grid.cells, .{ .first = 0, .count = 0 });
    for (listings) |listing| grid.cells[listing.cell].count += 1;
    var first: u32 = 0;
    for (grid.cells) |*cell| {
        cell.first = first;
        first += cell.count;
        cell.count = 0;
    }
    for (listings) |listing| {
        const cell = &grid.cells[listing.cell];
        grid.references[cell.first + cell.count] = listing.triangle;
        cell.count += 1;
    }
}

/// Writes how far each empty cell is from the nearest that is not, in two
/// sweeps, each cell learning from those the sweep has passed (Rosenfeld
/// and Pfaltz).
fn measureGaps(grid: *CollisionGrid) void {
    for (grid.cells) |*cell| {
        if (cell.count == 0) cell.first = std.math.maxInt(u32) - 1;
    }
    for (0..grid.cells.len) |i| grid.measureGap(i, -1);
    for (0..grid.cells.len) |i| grid.measureGap(grid.cells.len - 1 - i, 1);
}

/// Learns from the half of `index`'s neighbours on the side `toward`.
fn measureGap(grid: *CollisionGrid, index: usize, toward: i32) void {
    const cell = &grid.cells[index];
    if (cell.count > 0) return;
    const row = index / grid.counts[0];
    const x: i32 = @intCast(index % grid.counts[0]);
    const y: i32 = @intCast(row % grid.counts[1]);
    const z: i32 = @intCast(row / grid.counts[1]);
    // The row's own neighbour, the rows beside it, and those of the next layer.
    const steps = [_][2]i32{ .{ 0, 0 }, .{ toward, 0 }, .{ -toward, toward }, .{ 0, toward }, .{ toward, toward } };
    for (steps) |step| {
        const near_y = y + step[0];
        const near_z = z + step[1];
        if (near_y < 0 or near_y >= grid.counts[1] or near_z < 0 or near_z >= grid.counts[2]) continue;
        const near_row = (@as(usize, @intCast(near_z)) * grid.counts[1] + @as(usize, @intCast(near_y))) * grid.counts[0];
        const is_own_row = step[0] == 0 and step[1] == 0;
        for ([_]i32{ toward, 0, -toward }) |step_x| {
            if (is_own_row and step_x != toward) break;
            const near_x = x + step_x;
            if (near_x < 0 or near_x >= grid.counts[0]) continue;
            const near = grid.cells[near_row + @as(usize, @intCast(near_x))];
            cell.first = @min(cell.first, if (near.count > 0) 1 else near.first + 1);
        }
    }
}

fn cornersOf(triangle: Triangle) [3]Vec3 {
    return .{ triangle.corner, triangle.corner.add(triangle.edge_b), triangle.corner.add(triangle.edge_c) };
}

fn array(v: Vec3) [3]f32 {
    return .{ v.x, v.y, v.z };
}

comptime {
    std.debug.assert(@sizeOf(Cell) == 8 and @sizeOf(Triangle) == 48 and @offsetOf(Triangle, "edge_c") == 32);
}

const testing = std.testing;

/// The cell holding `position`, or null outside the grid.
fn cellAt(grid: *const CollisionGrid, position: Vec3) ?Cell {
    var at: [3]usize = undefined;
    for (&at, array(position.sub(grid.low)), grid.counts) |*cell, offset, count| {
        if (offset < 0 or offset >= grid.cell_size * @as(f32, @floatFromInt(count))) return null;
        cell.* = @min(@as(usize, @floor(offset / grid.cell_size)), count - 1);
    }
    return grid.cells[(at[2] * grid.counts[1] + at[1]) * grid.counts[0] + at[0]];
}

fn randomSoup(random: std.Random, vertices: []Vec3, triangles: [][3]u32, spread: f32, size: f32) void {
    for (triangles, 0..) |*triangle, i| {
        const middle = randomPoint(random, spread);
        for (triangle, 0..) |*index, corner| {
            index.* = @intCast(i * 3 + corner);
            vertices[index.*] = middle.add(randomPoint(random, size));
        }
    }
}

fn randomPoint(random: std.Random, reach: f32) Vec3 {
    return .{ .x = (random.float(f32) * 2 - 1) * reach, .y = (random.float(f32) * 2 - 1) * reach, .z = (random.float(f32) * 2 - 1) * reach };
}

test "every point of a triangle is in a cell that lists it, and few cells list it for nothing" {
    var prng: std.Random.DefaultPrng = .init(11);
    const random = prng.random();
    var vertices: [600]Vec3 = undefined;
    var triangles: [200][3]u32 = undefined;
    randomSoup(random, &vertices, &triangles, 12, 4);
    var grid: CollisionGrid = try .init(testing.allocator, .{ .vertices = &vertices, .triangles = &triangles });
    defer grid.deinit(testing.allocator);
    const seen = try testing.allocator.alloc(bool, grid.references.len);
    defer testing.allocator.free(seen);
    @memset(seen, false);
    for (grid.triangles, 0..) |triangle, i| {
        for (0..4000) |_| {
            var u = random.float(f32);
            var v = random.float(f32);
            if (u + v > 1) {
                u = 1 - u;
                v = 1 - v;
            }
            const cell = grid.cellAt(triangle.corner.add(triangle.edge_b.scale(u)).add(triangle.edge_c.scale(v))).?;
            const run = grid.references[cell.first..][0..cell.count];
            seen[cell.first + std.mem.indexOfScalar(u32, run, @intCast(i)).?] = true;
        }
    }
    // Corners only just cut are missed by random points.
    const hit = std.mem.count(bool, seen, &.{true});
    try testing.expect(hit * 100 > seen.len * 85);
}

test "an empty cell says exactly how far the nearest triangle's is" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var vertices: [18]Vec3 = undefined;
    var triangles: [6][3]u32 = undefined;
    randomSoup(random, &vertices, &triangles, 8, 1);
    var grid: CollisionGrid = try .init(testing.allocator, .{ .vertices = &vertices, .triangles = &triangles });
    defer grid.deinit(testing.allocator);
    for (grid.cells, 0..) |cell, i| {
        if (cell.count > 0) continue;
        var nearest: u32 = std.math.maxInt(u32);
        for (grid.cells, 0..) |other, j| {
            if (other.count == 0) continue;
            nearest = @min(nearest, @max(
                difference(i % grid.counts[0], j % grid.counts[0]),
                difference(i / grid.counts[0] % grid.counts[1], j / grid.counts[0] % grid.counts[1]),
                difference(i / grid.counts[0] / grid.counts[1], j / grid.counts[0] / grid.counts[1]),
            ));
        }
        try testing.expectEqual(nearest, cell.first);
    }
}

fn difference(a: usize, b: usize) u32 {
    return @intCast(@max(a, b) - @min(a, b));
}

test "a floor on the edge between cells is listed on both sides of it" {
    // The grid starts `cell_margin` below the lowest corner.
    const height = 1 - cell_margin;
    const vertices = [_]Vec3{
        .{ .x = 0, .y = height, .z = 0 }, .{ .x = 0, .y = height, .z = 4 }, .{ .x = 4, .y = height, .z = 0 },
        .{ .x = 0, .y = 0, .z = 0 },      .{ .x = 1, .y = 3, .z = 1 },      .{ .x = 0, .y = 3, .z = 1 },
    };
    var grid: CollisionGrid = try .init(testing.allocator, .{ .vertices = &vertices, .triangles = &.{ .{ 0, 1, 2 }, .{ 3, 4, 5 } } });
    defer grid.deinit(testing.allocator);
    for ([_]f32{ 0.5, 1.5 }) |y| {
        const cell = grid.cellAt(.{ .x = 1.5, .y = y, .z = 0.5 }).?;
        try testing.expect(std.mem.indexOfScalar(u32, grid.references[cell.first..][0..cell.count], 0) != null);
    }
}

test "no triangles, and triangles without an area, make no cells" {
    var none: CollisionGrid = try .init(testing.allocator, .{});
    defer none.deinit(testing.allocator);
    const line = [_]Vec3{ .zero, .{ .x = 1, .y = 1, .z = 1 }, .{ .x = 2, .y = 2, .z = 2 } };
    var flat: CollisionGrid = try .init(testing.allocator, .{ .vertices = &line, .triangles = &.{ .{ 0, 1, 2 }, .{ 1, 1, 1 } } });
    defer flat.deinit(testing.allocator);
    for ([_]CollisionGrid{ none, flat }) |grid| {
        try testing.expectEqual(0, grid.cells.len);
        try testing.expectEqual([3]u32{ 0, 0, 0 }, grid.counts);
        try testing.expectEqual(0, grid.fullestCell());
    }
}

test "a mesh too large for its cells gets larger ones" {
    const far = 3000;
    const vertices = [_]Vec3{ .{ .x = -far, .y = 0, .z = -far }, .{ .x = -far, .y = 0, .z = far }, .{ .x = far, .y = 900, .z = -far } };
    var grid: CollisionGrid = try .init(testing.allocator, .{ .vertices = &vertices, .triangles = &.{.{ 0, 1, 2 }} });
    defer grid.deinit(testing.allocator);
    try testing.expect(grid.cells.len <= cells_max and grid.cells.len > cells_max / 16);
    try testing.expect(grid.cellAt(vertices[2]) != null and grid.cellAt(vertices[1]) != null);
    try testing.expectApproxEqRel(@sqrt(2.0 * far * far + 900 * 900), grid.reach, 1e-5);
}

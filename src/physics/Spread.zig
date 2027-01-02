//! How far it is through the open from a point to all that lies around it, as
//! a blast, a fire, or smoke goes: straight where nothing is in the way, else
//! round corners, and nowhere behind what is closed. Worked out on a grid,
//! some of it at a time, so that no frame has to wait.

const std = @import("std");
const core = @import("core");
const CollisionWorld = @import("CollisionWorld.zig");

const Vec3 = core.math.Vec3;

/// Large; keep it on the heap. Free with `deinit`. Not thread-safe.
pub const Spread = @This();

/// Cells along each side of the grid; the point is in the middle of the middle one.
pub const side = 25;
/// Cells from the middle to the last ones.
pub const middle = side / 2;
const count = side * side * side;

/// Where to spread from and how.
pub const Start = struct {
    from: Vec3,
    /// m.
    cell_size: f32,
    /// As far as it goes, m, bends included.
    reach: f32,
    /// How much longer a bend by a right angle makes the way, m: hardly for a slight one, and twice that straight back.
    bend_length: f32 = 0,
};

const Cell = struct {
    /// Of the way there, m.
    length: f32,
    /// The last bend on the way, or where it starts, and how long the way to that is.
    bend: Vec3,
    bend_length: f32,
    /// Which way it came to that, unit length; zero where it starts.
    into: Vec3,
    /// Where in the cell it gets to: the middle, or beside that in a gap that is narrower than a cell.
    at: Vec3,
    state: enum { unreached, open, settled, solid },
    /// Of one whose middle is solid, the shortest way to its face, m: a gap in it may be farther round.
    to_face: f32 = std.math.inf(f32),
};

const Waiting = struct { length: f32, cell: u16 };

fn isSooner(_: void, a: Waiting, b: Waiting) std.math.Order {
    return std.math.order(a.length, b.length);
}

/// Up to so far to either side of a cell's middle, of its size, a gap is looked for if that is solid; and half as far in x
/// and z each for one that goes from corner to corner.
const aside = 0.3;

const diagonals = [_][3]i32{ .{ 1, 0, 1 }, .{ 1, 0, -1 }, .{ -1, 0, 1 }, .{ -1, 0, -1 } };
const steps = [_][3]i32{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, -1, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 } };

gpa: std.mem.Allocator,
start: Start = .{ .from = .zero, .cell_size = 1, .reach = 0 },
cells: [count]Cell = undefined,
waiting: std.PriorityQueue(Waiting, void, isSooner) = .empty,

pub fn deinit(spread: *Spread) void {
    spread.waiting.deinit(spread.gpa);
}

/// Forgets what was found and starts anew; `advance` does the work.
pub fn begin(spread: *Spread, start: Start) std.mem.Allocator.Error!void {
    spread.start = start;
    @memset(&spread.cells, .{ .length = std.math.inf(f32), .bend = start.from, .bend_length = 0, .into = .zero, .at = start.from, .state = .unreached });
    spread.waiting.clearRetainingCapacity();
    const first = indexOf(.{ middle, middle, middle });
    spread.cells[first].length = 0;
    spread.cells[first].state = .open;
    try spread.waiting.push(spread.gpa, .{ .length = 0, .cell = first });
}

/// Goes on through `world`, with about `rays_max` rays at most; true once all is found.
pub fn advance(spread: *Spread, world: *const CollisionWorld, rays_max: u32) std.mem.Allocator.Error!bool {
    var rays: u32 = 0;
    while (rays < rays_max) {
        const next = spread.waiting.pop() orelse return true;
        const cell = &spread.cells[next.cell];
        if (cell.state == .settled or next.length > cell.length) continue;
        cell.state = .settled;
        for (steps) |step| {
            const to = placeBeside(next.cell, step) orelse continue;
            try spread.tryWay(world, next.cell, to, &rays);
        }
        for (diagonals) |step| {
            const to = placeBeside(next.cell, step) orelse continue;
            // Elsewhere it gets there round the corner.
            if (spread.isOpen(to) or spread.isOpen(placeBeside(next.cell, .{ step[0], 0, 0 }).?) or spread.isOpen(placeBeside(next.cell, .{ 0, 0, step[2] }).?)) continue;
            try spread.tryGap(world, next.cell, to, &rays);
        }
    }
    return spread.waiting.count() == 0;
}

/// As far as this, m, bends included, all is found already; infinitely far once nothing is left.
pub fn reached(spread: *const Spread) f32 {
    return if (spread.waiting.peek()) |next| next.length else std.math.inf(f32);
}

/// Goes from the settled cell `from` on to the one beside it, if that is a shorter way there.
fn tryWay(spread: *Spread, world: *const CollisionWorld, from: u16, to: u16, rays: *u32) std.mem.Allocator.Error!void {
    const near = spread.cells[from];
    const cell = &spread.cells[to];
    if (cell.state == .settled) return;
    if (cell.state == .solid) return spread.tryGap(world, from, to, rays);
    const here = near.at;
    const there = spread.positionOf(to);
    const straight = near.bend_length + spread.lengthPast(near.into, there.sub(near.bend));
    if (straight >= cell.length - 1e-4) return;
    rays.* += 1;
    if (isClear(world, near.bend, there)) return spread.reach(to, there, straight, near.bend, near.bend_length, near.into);
    const came = here.sub(near.bend);
    const into = if (came.length() > 1e-6) came.normalized() else near.into;
    const bent = near.length + spread.lengthPast(into, there.sub(here));
    if (bent >= cell.length - 1e-4) return;
    rays.* += 2;
    if (isClear(world, here, there)) return spread.reach(to, there, bent, here, near.length, into);
    // Of what is solid only the outside stops rays: none comes back from a spot that is
    // open and only behind it. What lies on the solid's face is as far as what is before it.
    if (cell.state == .unreached and isClear(world, there, here)) {
        cell.state = .solid;
        cell.length = near.length + there.sub(spread.start.from).length() - here.sub(spread.start.from).length();
        cell.to_face = cell.length;
        return spread.tryGap(world, from, to, rays);
    }
}

/// Goes from the settled cell `from` into one next to it, whose middle is solid, if there is a gap between walls beside that.
fn tryGap(spread: *Spread, world: *const CollisionWorld, from: u16, to: u16, rays: *u32) std.mem.Allocator.Error!void {
    const here = spread.cells[from].at;
    const step = spread.positionOf(to).sub(spread.positionOf(from));
    if (step.y != 0) {
        // Up and down in one that it is in already.
        if (here.sub(spread.positionOf(from)).length() > 1e-3) _ = try spread.tryAt(world, from, to, here.add(step), rays);
        return;
    }
    const is_diagonal = step.x != 0 and step.z != 0;
    const farthest: f32 = if (is_diagonal) aside / 2.0 else aside;
    for ([_]f32{ 0, farthest, -farthest }) |share| {
        // The middle was tried.
        if (share == 0 and !is_diagonal) continue;
        const there = spread.positionOf(to).add(.{ .x = step.z * share, .y = 0, .z = -step.x * share });
        if (try spread.tryAt(world, from, to, there, rays)) return;
    }
}

/// Goes to `there` in the cell `to`, from right before it. Getting before it is no bend: that is only as cells are too
/// large for the gap.
fn tryAt(spread: *Spread, world: *const CollisionWorld, from: u16, to: u16, there: Vec3, rays: *u32) std.mem.Allocator.Error!bool {
    const near = spread.cells[from];
    const step = spread.positionOf(to).sub(spread.positionOf(from));
    const before = there.sub(step);
    rays.* += 3;
    if (!isClear(world, near.at, before) or !isClear(world, before, there)) return false;
    if (isClear(world, near.bend, there)) {
        try spread.reach(to, there, near.bend_length + spread.lengthPast(near.into, there.sub(near.bend)), near.bend, near.bend_length, near.into);
        return true;
    }
    const came = near.at.sub(near.bend);
    const into = if (came.length() > 1e-6) came.normalized() else near.into;
    const length = near.length + spread.lengthPast(into, step);
    try spread.reach(to, there, length, there, length, step.normalized());
    return true;
}

fn isOpen(spread: *const Spread, cell: u16) bool {
    return switch (spread.cells[cell].state) {
        .open, .settled => true,
        .unreached, .solid => false,
    };
}

/// How long the way `past` a bend that it comes `into` is, m, with what that makes it longer.
fn lengthPast(spread: *const Spread, into: Vec3, past: Vec3) f32 {
    const length = past.length();
    if (length < 1e-6) return 0;
    const turned = if (into.length() == 0) 0 else 1 - into.dot(past) / length;
    return length + spread.start.bend_length * turned;
}

fn reach(spread: *Spread, to: u16, at: Vec3, length: f32, bend: Vec3, bend_length: f32, into: Vec3) std.mem.Allocator.Error!void {
    if (length > spread.start.reach) return;
    spread.cells[to] = .{ .length = length, .bend = bend, .bend_length = bend_length, .into = into, .at = at, .state = .open, .to_face = spread.cells[to].to_face };
    try spread.waiting.push(spread.gpa, .{ .length = length, .cell = to });
}

fn isClear(world: *const CollisionWorld, from: Vec3, to: Vec3) bool {
    return world.castRay(from, to.sub(from)) == null;
}

/// How much longer the way to a cell is than straight through all that is in
/// it, m; null where it does not get to. `at` is counted from the first cell.
pub fn detourTo(spread: *const Spread, at: [3]usize) ?f32 {
    const index = indexOf(at);
    const cell = &spread.cells[index];
    if (cell.state == .unreached) return null;
    return @max(@min(cell.length, cell.to_face) - spread.positionOf(index).sub(spread.start.from).length(), 0);
}

/// How much open space it gets to within `radius` m, of what there would be over level ground.
pub fn openShare(spread: *const Spread, radius: f32) f32 {
    var open: f32 = 0;
    for (&spread.cells) |*cell| {
        if (cell.state == .settled and cell.length <= radius) open += 1;
    }
    const volume = open * spread.start.cell_size * spread.start.cell_size * spread.start.cell_size;
    return volume / (2.0 / 3.0 * std.math.pi * radius * radius * radius);
}

fn positionOf(spread: *const Spread, index: u16) Vec3 {
    const at = placeOf(index);
    const size = spread.start.cell_size;
    return spread.start.from.add(.{
        .x = @as(f32, @floatFromInt(at[0] - middle)) * size,
        .y = @as(f32, @floatFromInt(at[1] - middle)) * size,
        .z = @as(f32, @floatFromInt(at[2] - middle)) * size,
    });
}

fn indexOf(at: [3]usize) u16 {
    return @intCast((at[1] * side + at[2]) * side + at[0]);
}

fn placeOf(index: u16) [3]i32 {
    return .{ index % side, index / (side * side), index / side % side };
}

fn placeBeside(index: u16, step: [3]i32) ?u16 {
    var at = placeOf(index);
    for (&at, step) |*value, by| {
        value.* += by;
        if (value.* < 0 or value.* >= side) return null;
    }
    return indexOf(.{ @intCast(at[0]), @intCast(at[1]), @intCast(at[2]) });
}

const testing = std.testing;

/// Those of a box, which a ray from outside meets, by its corners: the first bit is x, then y and z.
const box_faces = [_][3]u32{
    .{ 0, 4, 6 }, .{ 0, 6, 2 }, .{ 1, 3, 7 }, .{ 1, 7, 5 },
    .{ 0, 1, 5 }, .{ 0, 5, 4 }, .{ 2, 6, 7 }, .{ 2, 7, 3 },
    .{ 0, 2, 3 }, .{ 0, 3, 1 }, .{ 4, 5, 7 }, .{ 4, 7, 6 },
};

fn addBox(world: *CollisionWorld, min: Vec3, max: Vec3) !void {
    var corners: [8]Vec3 = undefined;
    for (&corners, 0..) |*corner, i| corner.* = .{
        .x = if (i & 1 == 0) min.x else max.x,
        .y = if (i & 2 == 0) min.y else max.y,
        .z = if (i & 4 == 0) min.z else max.z,
    };
    try world.addMesh(&corners, &box_faces);
}

/// Spreads from just over the ground, 0.25 m a cell, on ground 1 m thick with `boxes` on it.
fn spreadAmong(boxes: []const [2]Vec3, from: Vec3, bend_length: f32) !*Spread {
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    try addBox(&world, .{ .x = -20, .y = -1, .z = -20 }, .{ .x = 20, .y = 0, .z = 20 });
    for (boxes) |box| try addBox(&world, box[0], box[1]);
    const spread = try testing.allocator.create(Spread);
    spread.* = .{ .gpa = testing.allocator };
    errdefer free(spread);
    try spread.begin(.{ .from = from, .cell_size = 0.25, .reach = 6, .bend_length = bend_length });
    while (!try spread.advance(&world, 100)) {}
    return spread;
}

fn free(spread: *Spread) void {
    spread.deinit();
    testing.allocator.destroy(spread);
}

test "over open ground the way is straight to everywhere, and no farther than the ground's face" {
    const spread = try spreadAmong(&.{}, .{ .x = 0, .y = 0.1, .z = 0 }, 1);
    defer free(spread);
    for (0..side) |x| for (0..side) |z| {
        for (middle..side) |y| try testing.expectApproxEqAbs(0, spread.detourTo(.{ x, y, z }).?, 1e-3);
        // Just under its face it is solid, which reads as what lies on it; farther down nothing gets.
        try testing.expectApproxEqAbs(0, spread.detourTo(.{ x, middle - 1, z }).?, 1e-3);
        try testing.expectEqual(null, spread.detourTo(.{ x, middle - 2, z }));
    };
    try testing.expectApproxEqAbs(1, spread.openShare(2), 0.15);
}

test "behind a wall it goes round its end, and not through it" {
    const spread = try spreadAmong(&.{.{ .{ .x = 0.55, .y = -0.5, .z = -1 }, .{ .x = 0.65, .y = 8, .z = 20 } }}, .{ .x = 0, .y = 0.1, .z = 0 }, 0);
    defer free(spread);
    try testing.expectApproxEqAbs(0, spread.detourTo(.{ middle + 2, middle, middle }).?, 1e-3);
    // Straight it is 1 m, and round the end at z = -1 about 1.14 + 1.06.
    const behind = spread.detourTo(.{ middle + 4, middle, middle }).?;
    try testing.expect(behind > 1.1 and behind < 1.8);
    try testing.expect(spread.openShare(2) < 0.88);
}

test "beside a corner it gets to all of a wall's face that it sees, wherever the grid lies" {
    const corner: Vec3 = .{ .x = 0, .y = 0, .z = 0 };
    for (0..9) |i| for (0..7) |k| {
        const from: Vec3 = .{ .x = -0.6 + 0.13 * @as(f32, @floatFromInt(i)), .y = 0.05, .z = -0.15 - 0.07 * @as(f32, @floatFromInt(k)) };
        const spread = try spreadAmong(&.{.{ .{ .x = -20, .y = -0.5, .z = corner.z }, .{ .x = corner.x, .y = 8, .z = 20 } }}, from, 1.5);
        defer free(spread);
        // The cells before the face, and those just behind it, which are read together with them.
        for (0..side) |x| for (0..side) |z| {
            const at = spread.positionOf(indexOf(.{ x, middle + 1, z }));
            if (at.x > corner.x or at.x < -1.5 or at.z > 0.95 * spread.start.cell_size or at.z < -1) continue;
            try testing.expect(spread.detourTo(.{ x, middle + 1, z }).? < 0.1);
        };
    };
}

test "nothing of it gets into a closed room or through a floor" {
    const spread = try spreadAmong(&.{
        .{ .{ .x = -20, .y = 1.0, .z = -20 }, .{ .x = 20, .y = 1.1, .z = 20 } },
    }, .{ .x = 0, .y = 1.2, .z = 0 }, 0);
    defer free(spread);
    try testing.expectApproxEqAbs(0, spread.detourTo(.{ middle + 3, middle, middle }).?, 1e-3);
    try testing.expectEqual(null, spread.detourTo(.{ middle, middle - 2, middle }));
    try testing.expectEqual(null, spread.detourTo(.{ middle + 5, middle - 4, middle }));
}

test "out of a gap it goes on straight, and the less to the side the sharper it has to turn" {
    // Two boxes 0.3 m apart, whose gap ends at z = 1.
    const spread = try spreadAmong(&.{
        .{ .{ .x = 0.15, .y = -0.5, .z = -1 }, .{ .x = 4, .y = 4, .z = 1 } },
        .{ .{ .x = -4, .y = -0.5, .z = -1 }, .{ .x = -0.15, .y = 4, .z = 1 } },
    }, .{ .x = 0, .y = 0.1, .z = 0 }, 1.5);
    defer free(spread);
    try testing.expectApproxEqAbs(0, spread.detourTo(.{ middle, middle, middle + 11 }).?, 1e-3);
    // From one place to the next at the same distance from the gap's end, ever farther round.
    var before: f32 = 0;
    for ([_][2]usize{ .{ 1, 10 }, .{ 3, 9 }, .{ 5, 7 }, .{ 6, 5 } }) |at| {
        const detour = spread.detourTo(.{ middle + at[0], middle, middle + at[1] }).?;
        try testing.expect(detour > before - 0.02 and detour < before + 1);
        before = detour;
    }
    try testing.expect(before > 1);
}

test "it gets through a gap that is narrower than a cell and between the middles of two, but not through what is closed" {
    for ([_]f32{ 0.55, 0.7 }) |begins| {
        const spread = try spreadAmong(&.{
            .{ .{ .x = -4, .y = -0.5, .z = 0.6 }, .{ .x = begins, .y = 4, .z = 1.8 } },
            .{ .{ .x = 0.7, .y = -0.5, .z = 0.6 }, .{ .x = 4, .y = 4, .z = 1.8 } },
        }, .{ .x = 0.5, .y = 0.1, .z = 0 }, 1.5);
        defer free(spread);
        const is_open = begins < 0.7;
        for ([_]usize{ 4, 8 }) |far| {
            const detour = spread.detourTo(.{ middle, middle, middle + far });
            try testing.expectEqual(is_open, detour != null and detour.? < 0.2);
        }
    }
}

test "it gets along a narrow gap that lies across the grid" {
    var world: CollisionWorld = .init(testing.allocator);
    defer world.deinit();
    try addBox(&world, .{ .x = -20, .y = -1, .z = -20 }, .{ .x = 20, .y = 0, .z = 20 });
    // Two walls from corner to corner, 0.14 m apart, that begin 0.7 m off.
    const along: Vec3 = .{ .x = @sqrt(0.5), .y = 0, .z = @sqrt(0.5) };
    const across: Vec3 = .{ .x = -@sqrt(0.5), .y = 0, .z = @sqrt(0.5) };
    for ([_][2]f32{ .{ 0.1, 6 }, .{ -6, -0.04 } }) |sides| try addTurnedBox(&world, along, across, .{ 0.7, 2.2 }, sides);
    const spread = try testing.allocator.create(Spread);
    spread.* = .{ .gpa = testing.allocator };
    defer free(spread);
    try spread.begin(.{ .from = .{ .x = 0, .y = 0.1, .z = 0 }, .cell_size = 0.25, .reach = 6, .bend_length = 1.5 });
    while (!try spread.advance(&world, 100)) {}
    for ([_]usize{ 4, 8 }) |far| {
        const detour = spread.detourTo(.{ middle + far, middle, middle + far });
        try testing.expect(detour != null and detour.? < 0.25);
    }
}

/// 4 m high, from and to so far along two ways, m.
fn addTurnedBox(world: *CollisionWorld, along: Vec3, across: Vec3, far: [2]f32, sides: [2]f32) !void {
    var corners: [8]Vec3 = undefined;
    for (&corners, 0..) |*corner, i| {
        corner.* = along.scale(far[i & 1]).add(across.scale(sides[i >> 2]));
        corner.y = if (i & 2 == 0) -0.5 else 4;
    }
    try world.addMesh(&corners, &box_faces);
}

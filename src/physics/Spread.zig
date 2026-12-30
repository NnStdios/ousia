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
    state: enum { unreached, open, settled, solid },
};

const Waiting = struct { length: f32, cell: u16 };

fn isSooner(_: void, a: Waiting, b: Waiting) std.math.Order {
    return std.math.order(a.length, b.length);
}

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
    @memset(&spread.cells, .{ .length = std.math.inf(f32), .bend = start.from, .bend_length = 0, .into = .zero, .state = .unreached });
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
    if (cell.state == .settled or cell.state == .solid) return;
    const here = spread.positionOf(from);
    const there = spread.positionOf(to);
    const straight = near.bend_length + spread.lengthPast(near.into, there.sub(near.bend));
    if (straight >= cell.length - 1e-4) return;
    rays.* += 1;
    if (isClear(world, near.bend, there)) return spread.reach(to, straight, near.bend, near.bend_length, near.into);
    const came = here.sub(near.bend);
    const into = if (came.length() > 1e-6) came.normalized() else near.into;
    const bent = near.length + spread.lengthPast(into, there.sub(here));
    if (bent >= cell.length - 1e-4) return;
    rays.* += 2;
    if (isClear(world, here, there)) return spread.reach(to, bent, here, near.length, into);
    // Of what is solid only the outside stops rays: none comes back from a spot that is
    // open and only behind it. What lies on the solid's face is as far as what is before it.
    if (cell.state == .unreached and isClear(world, there, here)) {
        cell.state = .solid;
        cell.length = near.length + there.sub(spread.start.from).length() - here.sub(spread.start.from).length();
    }
}

/// How long the way `past` a bend that it comes `into` is, m, with what that makes it longer.
fn lengthPast(spread: *const Spread, into: Vec3, past: Vec3) f32 {
    const length = past.length();
    if (length < 1e-6) return 0;
    const turned = if (into.length() == 0) 0 else 1 - into.dot(past) / length;
    return length + spread.start.bend_length * turned;
}

fn reach(spread: *Spread, to: u16, length: f32, bend: Vec3, bend_length: f32, into: Vec3) std.mem.Allocator.Error!void {
    if (length > spread.start.reach) return;
    spread.cells[to] = .{ .length = length, .bend = bend, .bend_length = bend_length, .into = into, .state = .open };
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
    return @max(cell.length - spread.positionOf(index).sub(spread.start.from).length(), 0);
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

/// The faces of a box, which a ray from outside meets.
fn addBox(world: *CollisionWorld, min: Vec3, max: Vec3) !void {
    var corners: [8]Vec3 = undefined;
    for (&corners, 0..) |*corner, i| corner.* = .{
        .x = if (i & 1 == 0) min.x else max.x,
        .y = if (i & 2 == 0) min.y else max.y,
        .z = if (i & 4 == 0) min.z else max.z,
    };
    try world.addMesh(&corners, &.{
        .{ 0, 4, 6 }, .{ 0, 6, 2 }, .{ 1, 3, 7 }, .{ 1, 7, 5 },
        .{ 0, 1, 5 }, .{ 0, 5, 4 }, .{ 2, 6, 7 }, .{ 2, 7, 3 },
        .{ 0, 2, 3 }, .{ 0, 3, 1 }, .{ 4, 5, 7 }, .{ 4, 7, 6 },
    });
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

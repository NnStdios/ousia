//! Divides the area inside of outlines into triangles as even as the points allow, with every piece of the outlines a
//! side of some (a constrained Delaunay triangulation: Bowyer and Watson's way for the points, Sloan's for the outlines).
//! All in whole numbers, so that nothing depends on rounding.

const std = @import("std");

/// Can be used again after each `make`. Free with `deinit`.
pub const Triangulation = @This();

/// Which way does not matter, as long as it is the same for all.
pub const Point = [2]i32;

/// Points must be this close to 0 each way.
pub const reach_most = 1 << 20;

pub const Error = error{
    /// Two pieces of outlines cross, or one is open.
    OutlinesCross,
} || std.mem.Allocator.Error;

gpa: std.mem.Allocator,
points: std.ArrayList(Point) = .empty,
triangles: std.ArrayList(Triangle) = .empty,
/// By point, a triangle it is a corner of.
of_point: std.ArrayList(u32) = .empty,
/// By point, the one it lies on, which is itself but for those at the place of an earlier one.
same_as: std.ArrayList(u32) = .empty,
/// By triangle, the last search that came by.
stamps: std.ArrayList(u32) = .empty,
stamp: u32 = 0,
free: std.ArrayList(u32) = .empty,
stack: std.ArrayList(u32) = .empty,
border: std.ArrayList(Border) = .empty,
/// By point, the new triangle that begins there; only those of `border` are right.
begins: std.ArrayList(u32) = .empty,
crossing: std.ArrayList([2]u32) = .empty,
last: u32 = 0,

const none = std.math.maxInt(u32);
/// The first points are the corners of a triangle round all others.
const outer = 3;

/// Its corners turn left, x to the right and y up.
const Triangle = struct {
    corners: [3]u32,
    /// Past the side from each corner to the next.
    beside: [3]u32,
    /// Whether that side is one of an outline.
    is_outline: [3]bool = @splat(false),
};

const Border = struct { from: u32, to: u32, past: u32 };

pub fn init(gpa: std.mem.Allocator) Triangulation {
    return .{ .gpa = gpa };
}

pub fn deinit(t: *Triangulation) void {
    inline for (.{ "points", "triangles", "of_point", "same_as", "stamps", "free", "stack", "border", "begins", "crossing" }) |name| @field(t, name).deinit(t.gpa);
    t.* = undefined;
}

/// Adds the corners of all triangles inside of `outlines` to `found`, three numbers of `points` each, turning left.
/// Inside is what an odd number of outlines is crossed to from far away. Of points at one place only the first is used.
pub fn make(t: *Triangulation, points: []const Point, outlines: []const [2]u32, found: *std.ArrayList([3]u32), gpa: std.mem.Allocator) Error!void {
    inline for (.{ "points", "triangles", "of_point", "same_as", "stamps", "free" }) |name| @field(t, name).clearRetainingCapacity();
    t.stamp = 0;
    const far = reach_most * 16;
    try t.points.appendSlice(t.gpa, &.{ .{ -far, -far }, .{ far, -far }, .{ 0, far } });
    try t.points.appendSlice(t.gpa, points);
    try t.of_point.appendNTimes(t.gpa, 0, t.points.items.len);
    try t.begins.resize(t.gpa, t.points.items.len);
    for (0..t.points.items.len) |i| try t.same_as.append(t.gpa, @intCast(i));
    t.last = try t.add(.{ .corners = .{ 0, 1, 2 }, .beside = @splat(none) });
    for (outer..t.points.items.len) |i| try t.insert(@intCast(i));
    for (outlines) |line| try t.hold(t.same_as.items[line[0] + outer], t.same_as.items[line[1] + outer], 0);
    try t.takeInside(found, gpa);
}

/// The first of the points at the place of one, by `points` of the last `make`.
pub fn firstAt(t: *const Triangulation, point: u32) u32 {
    return t.same_as.items[point + outer] - outer;
}

fn add(t: *Triangulation, triangle: Triangle) std.mem.Allocator.Error!u32 {
    const number = t.free.pop() orelse new: {
        try t.triangles.append(t.gpa, triangle);
        try t.stamps.append(t.gpa, 0);
        break :new @as(u32, @intCast(t.triangles.items.len - 1));
    };
    t.triangles.items[number] = triangle;
    for (triangle.corners) |corner| t.of_point.items[corner] = number;
    return number;
}

/// Above 0 where `c` is to the left of the way from `a` to `b`.
fn turn(a: Point, b: Point, c: Point) i64 {
    return (@as(i64, b[0]) - a[0]) * (@as(i64, c[1]) - a[1]) - (@as(i64, b[1]) - a[1]) * (@as(i64, c[0]) - a[0]);
}

fn turnOf(t: *const Triangulation, a: u32, b: u32, c: u32) i64 {
    return turn(t.points.items[a], t.points.items[b], t.points.items[c]);
}

/// Whether `at` is inside of the circle through a triangle's corners.
fn isInCircle(t: *const Triangulation, number: u32, at: Point) bool {
    var rows: [3][3]i128 = undefined;
    for (&rows, t.triangles.items[number].corners) |*row, corner| {
        const x = @as(i128, t.points.items[corner][0]) - at[0];
        const y = @as(i128, t.points.items[corner][1]) - at[1];
        row.* = .{ x, y, x * x + y * y };
    }
    const a, const b, const c = rows;
    return a[0] * (b[1] * c[2] - b[2] * c[1]) - a[1] * (b[0] * c[2] - b[2] * c[0]) + a[2] * (b[0] * c[1] - b[1] * c[0]) > 0;
}

/// A triangle that `at` is in, or on a side of.
fn find(t: *Triangulation, at: Point) u32 {
    var number = t.last;
    var from: usize = 0;
    walk: while (true) {
        const triangle = &t.triangles.items[number];
        for (0..3) |step| {
            // Begins elsewhere each time, or it could go round forever.
            const i = (from + step) % 3;
            if (turn(t.points.items[triangle.corners[i]], t.points.items[triangle.corners[(i + 1) % 3]], at) < 0) {
                number = triangle.beside[i];
                from += 1;
                continue :walk;
            }
        }
        return number;
    }
}

fn insert(t: *Triangulation, point: u32) std.mem.Allocator.Error!void {
    const at = t.points.items[point];
    const start = t.find(at);
    for (t.triangles.items[start].corners) |corner| if (std.mem.eql(i32, &t.points.items[corner], &at)) {
        t.same_as.items[point] = corner;
        return;
    };
    // All whose circle it is in are taken out, and what is left open is joined to it.
    t.stamp += 1;
    t.border.clearRetainingCapacity();
    t.stack.clearRetainingCapacity();
    try t.stack.append(t.gpa, start);
    t.stamps.items[start] = t.stamp;
    var next: usize = 0;
    while (next < t.stack.items.len) : (next += 1) {
        const triangle = t.triangles.items[t.stack.items[next]];
        for (triangle.beside, 0..) |beside, i| {
            if (beside != none and t.stamps.items[beside] == t.stamp) continue;
            if (beside != none and t.isInCircle(beside, at)) {
                t.stamps.items[beside] = t.stamp;
                try t.stack.append(t.gpa, beside);
            } else try t.border.append(t.gpa, .{ .from = triangle.corners[i], .to = triangle.corners[(i + 1) % 3], .past = beside });
        }
    }
    try t.free.appendSlice(t.gpa, t.stack.items);
    for (t.border.items) |side| {
        const number = try t.add(.{ .corners = .{ side.from, side.to, point }, .beside = .{ side.past, none, none } });
        t.begins.items[side.from] = number;
        t.last = number;
        if (side.past == none) continue;
        const past = &t.triangles.items[side.past];
        for (&past.beside, 0..) |*beside, i| if (past.corners[i] == side.to and past.corners[(i + 1) % 3] == side.from) {
            beside.* = number;
        };
    }
    for (t.border.items) |side| {
        const own = t.begins.items[side.from];
        const after = t.begins.items[side.to];
        t.triangles.items[own].beside[1] = after;
        t.triangles.items[after].beside[2] = own;
    }
}

const Side = struct { triangle: u32, index: usize };

/// The side from `a` to `b`, if there is one.
fn sideOf(t: *const Triangulation, a: u32, b: u32) ?Side {
    var number = t.of_point.items[a];
    const first = number;
    while (true) {
        const triangle = &t.triangles.items[number];
        const i = std.mem.indexOfScalar(u32, &triangle.corners, a).?;
        if (triangle.corners[(i + 1) % 3] == b) return .{ .triangle = number, .index = i };
        number = triangle.beside[(i + 2) % 3];
        // Only the corners round all others have an open side, and no outline goes to them.
        if (number == first or number == none) return null;
    }
}

/// Makes the way from `a` to `b` one side, or some if other points lie right on it.
fn hold(t: *Triangulation, a: u32, b: u32, depth: u32) Error!void {
    if (a == b) return;
    if (depth > 64) return error.OutlinesCross;
    if (t.sideOf(a, b)) |side| return t.mark(side);
    // The sides it crosses, from the triangle at `a` that it goes through on.
    t.crossing.clearRetainingCapacity();
    var number = t.of_point.items[a];
    const first = number;
    var side: usize = while (true) {
        const triangle = &t.triangles.items[number];
        const i = std.mem.indexOfScalar(u32, &triangle.corners, a).?;
        const from = triangle.corners[(i + 1) % 3];
        const to = triangle.corners[(i + 2) % 3];
        const off = [2]i64{ t.turnOf(a, b, from), t.turnOf(a, b, to) };
        if (off[0] == 0 and t.isAhead(a, b, from)) {
            try t.hold(a, from, depth + 1);
            return t.hold(from, b, depth + 1);
        }
        if (off[0] < 0 and off[1] > 0) break (i + 1) % 3;
        number = triangle.beside[(i + 2) % 3];
        if (number == first or number == none) return error.OutlinesCross;
    };
    while (true) {
        const triangle = &t.triangles.items[number];
        if (triangle.is_outline[side]) return error.OutlinesCross;
        const from = triangle.corners[side];
        const to = triangle.corners[(side + 1) % 3];
        try t.crossing.append(t.gpa, .{ from, to });
        number = triangle.beside[side];
        const past = &t.triangles.items[number];
        const i = std.mem.indexOfScalar(u32, &past.corners, to).?;
        const ahead = past.corners[(i + 2) % 3];
        if (ahead == b) break;
        const off = t.turnOf(a, b, ahead);
        if (off == 0) {
            try t.hold(a, ahead, depth + 1);
            return t.hold(ahead, b, depth + 1);
        }
        // From `to`, on the left, to `from`, and on to the one ahead.
        side = if (off > 0) (i + 1) % 3 else (i + 2) % 3;
    }
    // Each is turned into the other diagonal, until none crosses any more.
    var next: usize = 0;
    var left: usize = 64 + t.crossing.items.len * t.crossing.items.len * 4;
    while (next < t.crossing.items.len) : (next += 1) {
        if (left == 0) return error.OutlinesCross;
        left -= 1;
        const from, const to = t.crossing.items[next];
        const at = t.sideOf(from, to) orelse continue;
        const other = t.flip(at) orelse {
            try t.crossing.append(t.gpa, .{ from, to });
            continue;
        };
        if (other[0] == a or other[0] == b or other[1] == a or other[1] == b) continue;
        if ((t.turnOf(a, b, other[0]) > 0) != (t.turnOf(a, b, other[1]) > 0)) try t.crossing.append(t.gpa, other);
    }
    return t.mark(t.sideOf(a, b) orelse return error.OutlinesCross);
}

fn isAhead(t: *const Triangulation, a: u32, b: u32, at: u32) bool {
    const from = t.points.items[a];
    const to = t.points.items[b];
    const point = t.points.items[at];
    return (@as(i64, to[0]) - from[0]) * (@as(i64, point[0]) - from[0]) + (@as(i64, to[1]) - from[1]) * (@as(i64, point[1]) - from[1]) > 0;
}

fn mark(t: *Triangulation, side: Side) void {
    const triangle = &t.triangles.items[side.triangle];
    triangle.is_outline[side.index] = true;
    const beside = triangle.beside[side.index];
    if (beside == none) return;
    const other = &t.triangles.items[beside];
    for (&other.beside, &other.is_outline, 0..) |number, *is_outline, i| if (number == side.triangle and other.corners[i] == triangle.corners[(side.index + 1) % 3]) {
        is_outline.* = true;
    };
}

/// Turns the side between two triangles into the other diagonal of both, and returns that; null if they make no
/// convex shape.
fn flip(t: *Triangulation, side: Side) ?[2]u32 {
    const own = side.triangle;
    const i = side.index;
    const one = t.triangles.items[own];
    const other_number = one.beside[i];
    if (other_number == none) return null;
    const other = t.triangles.items[other_number];
    const a = one.corners[i];
    const b = one.corners[(i + 1) % 3];
    const c = one.corners[(i + 2) % 3];
    const j = std.mem.indexOfScalar(u32, &other.corners, b).?;
    const d = other.corners[(j + 2) % 3];
    if (t.turnOf(c, a, d) <= 0 or t.turnOf(d, b, c) <= 0) return null;
    t.triangles.items[own] = .{
        .corners = .{ c, a, d },
        .beside = .{ one.beside[(i + 2) % 3], other.beside[(j + 1) % 3], other_number },
        .is_outline = .{ one.is_outline[(i + 2) % 3], other.is_outline[(j + 1) % 3], false },
    };
    t.triangles.items[other_number] = .{
        .corners = .{ d, b, c },
        .beside = .{ other.beside[(j + 2) % 3], one.beside[(i + 1) % 3], own },
        .is_outline = .{ other.is_outline[(j + 2) % 3], one.is_outline[(i + 1) % 3], false },
    };
    t.relink(other.beside[(j + 1) % 3], other_number, own);
    t.relink(one.beside[(i + 1) % 3], own, other_number);
    for ([_]u32{ c, a, d }) |corner| t.of_point.items[corner] = own;
    t.of_point.items[b] = other_number;
    return .{ c, d };
}

fn relink(t: *Triangulation, number: u32, from: u32, to: u32) void {
    if (number == none) return;
    for (&t.triangles.items[number].beside) |*beside| if (beside.* == from) {
        beside.* = to;
    };
}

/// Goes from outside over every side, and changes between out and in at those of outlines.
fn takeInside(t: *Triangulation, found: *std.ArrayList([3]u32), gpa: std.mem.Allocator) Error!void {
    const outside = t.stamp + 1;
    const inside = t.stamp + 2;
    t.stamp += 2;
    t.stack.clearRetainingCapacity();
    const first = t.of_point.items[0];
    t.stamps.items[first] = outside;
    try t.stack.append(t.gpa, first);
    while (t.stack.pop()) |number| {
        const triangle = t.triangles.items[number];
        const is_inside = t.stamps.items[number] == inside;
        // An outline that is open lets everything in.
        if (is_inside and std.mem.min(u32, &triangle.corners) < outer) return error.OutlinesCross;
        if (is_inside) try found.append(gpa, .{ triangle.corners[0] - outer, triangle.corners[1] - outer, triangle.corners[2] - outer });
        for (triangle.beside, triangle.is_outline) |beside, is_outline| {
            if (beside == none) continue;
            const wanted = if (is_inside != is_outline) inside else outside;
            if (t.stamps.items[beside] >= outside) {
                if (t.stamps.items[beside] != wanted) return error.OutlinesCross;
                continue;
            }
            t.stamps.items[beside] = wanted;
            try t.stack.append(t.gpa, beside);
        }
    }
}

const testing = std.testing;

/// Twice the area of all of them, each of which must turn left.
fn areaOf(points: []const Point, triangles: []const [3]u32) !i64 {
    var area: i64 = 0;
    for (triangles) |corners| {
        const own = turn(points[corners[0]], points[corners[1]], points[corners[2]]);
        try testing.expect(own > 0);
        area += own;
    }
    return area;
}

test "a square with a hole is filled but for that" {
    var t: Triangulation = .init(testing.allocator);
    defer t.deinit();
    var found: std.ArrayList([3]u32) = .empty;
    defer found.deinit(testing.allocator);
    const points = [_]Point{ .{ 0, 0 }, .{ 100, 0 }, .{ 100, 100 }, .{ 0, 100 }, .{ 40, 40 }, .{ 40, 60 }, .{ 60, 60 }, .{ 60, 40 }, .{ 20, 20 }, .{ 50, 50 }, .{ 20, 20 } };
    try t.make(&points, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 }, .{ 4, 5 }, .{ 5, 6 }, .{ 6, 7 }, .{ 7, 4 } }, &found, testing.allocator);
    try testing.expectEqual(2 * (100 * 100 - 20 * 20), try areaOf(&points, found.items));
    for (found.items) |corners| for (corners) |corner| try testing.expect(corner != 10 and corner != 9);
}

test "an outline is kept through points that are nearer to each other across it, and may go through some" {
    var t: Triangulation = .init(testing.allocator);
    defer t.deinit();
    var found: std.ArrayList([3]u32) = .empty;
    defer found.deinit(testing.allocator);
    // A long strip with many points close to both of its long sides, and one right on one.
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(testing.allocator);
    try points.appendSlice(testing.allocator, &.{ .{ 0, 0 }, .{ 1000, 10 }, .{ 1000, 40 }, .{ 0, 30 }, .{ 500, 5 } });
    for (0..49) |i| {
        const x: i32 = @intCast(i * 20 + 13);
        try points.append(testing.allocator, .{ x, @divFloor(x, 100) - 2 });
        try points.append(testing.allocator, .{ x + 7, @divFloor(x, 100) + 3 });
        try points.append(testing.allocator, .{ x + 3, @divFloor(x, 100) + 33 });
    }
    try t.make(points.items, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 } }, &found, testing.allocator);
    try testing.expectEqual(2 * 30 * 1000, try areaOf(points.items, found.items));
}

test "outlines that cross are told" {
    var t: Triangulation = .init(testing.allocator);
    defer t.deinit();
    var found: std.ArrayList([3]u32) = .empty;
    defer found.deinit(testing.allocator);
    const points = [_]Point{ .{ 0, 0 }, .{ 100, 100 }, .{ 100, 0 }, .{ 0, 100 } };
    try testing.expectError(error.OutlinesCross, t.make(&points, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 }, .{ 3, 0 } }, &found, testing.allocator));
}

test "many points anywhere, and outlines between them" {
    var t: Triangulation = .init(testing.allocator);
    defer t.deinit();
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for (0..40) |_| {
        var found: std.ArrayList([3]u32) = .empty;
        defer found.deinit(testing.allocator);
        // A star, whose outline crosses nothing, with points strewn over it. Few places, so that many lie on others and on lines.
        var points: [140]Point = undefined;
        var lines: [40][2]u32 = undefined;
        var area: i64 = 0;
        for (points[0..40], 0..) |*point, i| {
            const angle = @as(f32, @floatFromInt(i)) / 40.0 * std.math.tau;
            const far = 100 + 400 * random.float(f32);
            point.* = .{ @intFromFloat(far * @cos(angle)), @intFromFloat(far * @sin(angle)) };
            lines[i] = .{ @intCast(i), @intCast((i + 1) % 40) };
        }
        for (lines) |line| area += turn(.{ 0, 0 }, points[line[0]], points[line[1]]);
        for (points[40..]) |*point| point.* = .{ random.intRangeAtMost(i32, -50, 50) * 10, random.intRangeAtMost(i32, -50, 50) * 10 };
        try t.make(&points, &lines, &found, testing.allocator);
        try testing.expectEqual(area, try areaOf(&points, found.items));
    }
}

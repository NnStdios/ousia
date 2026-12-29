//! Makes a `LooseGroundSkin` from the outlines of a scene's floors. Points are laid along each outline first, for all
//! of it at once, and also where it goes from one sheet into the next, so that both have the same ones there; then each
//! sheet is filled with triangles up to them.

const std = @import("std");
const core = @import("core");
const LooseGround = @import("LooseGround.zig");
const LooseGroundSkin = @import("LooseGroundSkin.zig");
const Triangulation = @import("Triangulation.zig");

const Vec3 = core.math.Vec3;
const Ring = LooseGroundSkin.Ring;
const Vertex = LooseGroundSkin.Vertex;

const LooseGroundSkinMaker = @This();

/// Where floors end. Free with whatever made it.
pub const Outlines = struct {
    points: []const Vec3,
    edges: []const Edge,
};

/// A piece of an outline. Seen from above, with x to the right and z down, the floor lies to its left.
pub const Edge = struct {
    from: u32,
    to: u32,
    past: Past,
    /// How far the floor drops there, or how wide the gap is, m.
    size: f32 = 0,
};

pub const Past = enum { ledge, wall, gap };

/// The floors themselves.
pub const Floors = struct {
    context: *const anyopaque,
    /// The height of the floor at x and z that is the nearest to `near`, at most `apart` over or under it, all world m.
    heightAt: *const fn (context: *const anyopaque, at: [2]f32, near: f32, apart: f32) ?f32,
};

/// What was made, and of what nothing could be. Free with `deinit`.
pub const Made = struct {
    gpa: std.mem.Allocator,
    skin: LooseGroundSkin,
    /// Outlines that do not close, and sheets whose outlines do not fit each other: those have no piece.
    open_outlines: u32,
    failed_sheets: u32,

    pub fn deinit(made: *Made) void {
        inline for (.{ "vertices", "indices", "rings", "runs", "pieces" }) |name| made.gpa.free(@field(made.skin, name));
        made.* = undefined;
    }
};

/// How far apart points are along edges that drop, and along walls, where little is to be seen of them, m.
const ledge_step = 0.014;
const wall_step = 0.056;
/// Round a corner that sticks out, points for each quarter turn.
const corner_points = 10;
/// How far in from a ledge two rows of points follow it, m.
const rows = [2]f32{ 0.018, 0.045 };
/// How far apart points are elsewhere, m, and how far those are from ledges and walls at least.
const inner_step = 0.04;
const inner_from_ledge = 0.06;
const inner_from_wall = 0.024;
/// Nearer to each other than this none are, m, but along edges.
const apart_least = 0.0135;
/// Points of an outline as near as this to a straight line are left out, m, and pieces shorter than the other.
const straight_most = 0.0015;
const straight_up_most = 0.003;
const short_most = 0.003;
/// How far from a ledge it is told how far that is, m, and from where on less and less.
const ledge_reach = 1.2;
const ledge_fades = 0.9;
/// How far a sheet's floor may be from a point's to be the same, m.
const same_floor = 0.35;
/// How far a floor is followed at once, m, and how much higher or lower it may be there.
const follow_step = 0.01;
const follow_apart = 0.021;
const lost_most = 4;
/// How far off the floor may be where it was followed to from the other end of a tile's border, m.
const seam_apart = 0.05;
/// Deeper ones are all the same, m.
const drop_most = 5;
/// To whole numbers for `Triangulation`, 1/m.
const grain = 16384;

arena: std.mem.Allocator,
ground: *const LooseGround,
floors: Floors,
/// The lines of all outlines, as straight as they can be, and by tile those near it that are no walls.
lines: std.ArrayList(Line) = .empty,
lines_near: std.AutoHashMapUnmanaged([2]i32, std.ArrayList(u32)) = .empty,
sheets_at: std.AutoHashMapUnmanaged([2]i32, std.ArrayList(u32)) = .empty,
points: std.ArrayList(Point) = .empty,
chains: std.ArrayList(Chain) = .empty,
/// Of one line.
cuts: std.ArrayList(Cut) = .empty,
open_outlines: u32 = 0,

const Line = struct {
    from: Vec3,
    to: Vec3,
    past: Past,
    size: f32,

    fn length(line: *const Line) f32 {
        return std.math.hypot(line.to.x - line.from.x, line.to.z - line.from.z);
    }

    /// Away from the floor, unit length, x and z.
    fn out(line: *const Line) [2]f32 {
        const size = line.length();
        return .{ -(line.to.z - line.from.z) / size, (line.to.x - line.from.x) / size };
    }
};

/// One on an outline.
const Point = struct {
    at: Vec3,
    out: [2]f32,
    /// 0 to 1.
    wall: f32,
    gap: f32,
    /// m, whichever of the two it is.
    drop: f32,
    width: f32,
};

/// Consecutive points of an outline inside of one tile, the square of a sheet.
const Chain = struct {
    tile: [2]i32,
    first: u32,
    count: u32,
    /// Whether it goes round by itself; or else it begins and ends on the tile's border.
    is_closed: bool = false,
    sheet: u32 = none,

    fn isBefore(_: void, a: Chain, b: Chain) bool {
        for (a.tile, b.tile) |own, other| if (own != other) return own < other;
        return a.first < b.first;
    }
};

const none = std.math.maxInt(u32);

/// Only reads what it is given, during the call. Any thread. `ground` need not be shown yet.
pub fn make(gpa: std.mem.Allocator, ground: *const LooseGround, outlines: Outlines, floors: Floors) std.mem.Allocator.Error!Made {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var maker: LooseGroundSkinMaker = .{ .arena = arena.allocator(), .ground = ground, .floors = floors };
    for (ground.sheets, 0..) |*sheet, number| {
        const entry = try maker.sheets_at.getOrPutValue(maker.arena, sheet.at, .empty);
        try entry.value_ptr.append(maker.arena, @intCast(number));
    }
    try maker.trace(outlines);
    for (maker.chains.items) |*chain| chain.sheet = maker.sheetOf(chain);
    std.mem.sortUnstable(Chain, maker.chains.items, {}, Chain.isBefore);

    var built: Built = .{ .gpa = gpa };
    errdefer built.deinit();
    var filler: Filler = .{ .maker = &maker, .triangulation = .init(gpa), .built = &built, .spot_of_point = try maker.arena.alloc(u32, maker.points.items.len), .scratch = .init(gpa) };
    defer filler.scratch.deinit();
    defer filler.triangulation.deinit();
    var failed: u32 = 0;
    var first: usize = 0;
    while (first < maker.chains.items.len) {
        const tile = maker.chains.items[first].tile;
        var end = first + 1;
        while (end < maker.chains.items.len and std.meta.eql(maker.chains.items[end].tile, tile)) end += 1;
        failed += try filler.fillTile(tile, maker.chains.items[first..end]);
        first = end;
    }
    std.mem.sortUnstable(LooseGroundSkin.Piece, built.pieces.items, {}, isPieceBefore);
    return .{ .gpa = gpa, .skin = try built.take(), .open_outlines = maker.open_outlines, .failed_sheets = failed };
}

fn isPieceBefore(_: void, a: LooseGroundSkin.Piece, b: LooseGroundSkin.Piece) bool {
    return a.sheet < b.sheet;
}

/// What the skin is made of, as it grows.
const Built = struct {
    gpa: std.mem.Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    indices: std.ArrayList(u16) = .empty,
    rings: std.ArrayList(Ring) = .empty,
    runs: std.ArrayList(LooseGroundSkin.Run) = .empty,
    pieces: std.ArrayList(LooseGroundSkin.Piece) = .empty,

    const names = .{ "vertices", "indices", "rings", "runs", "pieces" };

    fn deinit(built: *Built) void {
        inline for (names) |name| @field(built, name).deinit(built.gpa);
    }

    fn lengths(built: *const Built) [names.len]usize {
        var found: [names.len]usize = undefined;
        inline for (names, &found) |name, *length| length.* = @field(built, name).items.len;
        return found;
    }

    fn shrink(built: *Built, to: [names.len]usize) void {
        inline for (names, to) |name, length| @field(built, name).shrinkRetainingCapacity(length);
    }

    fn take(built: *Built) std.mem.Allocator.Error!LooseGroundSkin {
        // All of them have room for themselves, so that none is lost if one fails.
        inline for (names) |name| try @field(built, name).ensureTotalCapacityPrecise(built.gpa, @field(built, name).items.len);
        return .{
            .vertices = try built.vertices.toOwnedSlice(built.gpa),
            .indices = try built.indices.toOwnedSlice(built.gpa),
            .rings = try built.rings.toOwnedSlice(built.gpa),
            .runs = try built.runs.toOwnedSlice(built.gpa),
            .pieces = try built.pieces.toOwnedSlice(built.gpa),
        };
    }
};

/// World x or z of the border before the tile `number`, by `axis`; the same for the tiles on both sides of it.
fn borderAt(maker: *const LooseGroundSkinMaker, axis: usize, number: i32) f32 {
    return maker.ground.origin[axis] + @as(f32, @floatFromInt(number)) * maker.ground.sheetSize();
}

fn tileAt(maker: *const LooseGroundSkinMaker, axis: usize, at: f32) i32 {
    var number: i32 = @intFromFloat(@floor((at - maker.ground.origin[axis]) / maker.ground.sheetSize()));
    if (at < maker.borderAt(axis, number)) number -= 1;
    if (at >= maker.borderAt(axis, number + 1)) number += 1;
    return number;
}

/// Follows each outline round, and lays points along it.
fn trace(maker: *LooseGroundSkinMaker, outlines: Outlines) std.mem.Allocator.Error!void {
    const arena = maker.arena;
    const starts = try arena.alloc(u32, outlines.points.len + 1);
    @memset(starts, 0);
    for (outlines.edges) |edge| starts[edge.from + 1] += 1;
    for (starts[1..], 0..) |*start, i| start.* += starts[i];
    const filled = try arena.dupe(u32, starts);
    const leaving = try arena.alloc(u32, outlines.edges.len);
    for (outlines.edges, 0..) |edge, number| {
        leaving[filled[edge.from]] = @intCast(number);
        filled[edge.from] += 1;
    }
    const is_used = try arena.alloc(bool, outlines.edges.len);
    @memset(is_used, false);
    var round: std.ArrayList(Line) = .empty;
    for (0..outlines.edges.len) |first| {
        if (is_used[first]) continue;
        round.clearRetainingCapacity();
        var number: u32 = @intCast(first);
        const is_closed = while (true) {
            is_used[number] = true;
            const edge = outlines.edges[number];
            const from = outlines.points[edge.from];
            const to = outlines.points[edge.to];
            if (from.x != to.x or from.z != to.z) try round.append(arena, .{ .from = from, .to = to, .past = edge.past, .size = @min(edge.size, drop_most) });
            // Of several that go on from there the one that turns to the floor's side the most keeps to one floor.
            const back = [2]f32{ from.x - to.x, from.z - to.z };
            var best: ?u32 = null;
            var least: f32 = std.math.inf(f32);
            for (leaving[starts[edge.to]..starts[edge.to + 1]]) |after| {
                if (is_used[after] and after != first) continue;
                const way = outlines.points[outlines.edges[after].to].sub(to);
                const angle = clockwise(back, .{ way.x, way.z });
                if (angle >= least) continue;
                least = angle;
                best = after;
            }
            number = best orelse break false;
            if (number == first) break true;
        };
        if (!is_closed) {
            maker.open_outlines += 1;
            continue;
        }
        const straight = try maker.straightened(round.items);
        if (straight.len >= 3) try maker.layPoints(straight);
    }
}

/// How far one turns from `from` to `to` toward the floor's side of what comes in from there, above 0 to a whole turn.
fn clockwise(from: [2]f32, to: [2]f32) f32 {
    const turned = std.math.atan2(-from[1], from[0]) - std.math.atan2(-to[1], to[0]);
    const whole = std.math.tau;
    const angle = turned - whole * @floor(turned / whole);
    return if (angle < 1e-6) whole else angle;
}

/// `round` with as few lines as show the same.
fn straightened(maker: *LooseGroundSkinMaker, round: []const Line) std.mem.Allocator.Error![]const Line {
    if (round.len < 3) return &.{};
    // From a corner on, or a line would be cut where nothing is.
    const first = for (0..round.len) |i| {
        if (!isOneLine(round, i, 2)) break i + 1;
    } else 0;
    var straight: std.ArrayList(Line) = .empty;
    var i: usize = 0;
    while (i < round.len) {
        var count: usize = 1;
        while (i + count < round.len and isOneLine(round, first + i, count + 1)) count += 1;
        var line = round[(first + i) % round.len];
        line.to = round[(first + i + count - 1) % round.len].to;
        i += count;
        if (line.length() < short_most) {
            // The one before goes on up to there.
            if (straight.items.len > 0) straight.items[straight.items.len - 1].to = line.to;
            continue;
        }
        if (straight.items.len > 0) line.from = straight.items[straight.items.len - 1].to;
        try straight.append(maker.arena, line);
    }
    if (straight.items.len < 3) return &.{};
    straight.items[0].from = straight.items[straight.items.len - 1].to;
    return straight.items;
}

fn isOneLine(round: []const Line, first: usize, count: usize) bool {
    if (count > round.len) return false;
    const from = round[first % round.len];
    const last = round[(first + count - 1) % round.len];
    if (last.past != from.past or @abs(last.size - from.size) > 0.1 * @max(from.size, 0.02)) return false;
    const way = last.to.sub(from.from);
    const length = std.math.hypot(way.x, way.z);
    if (length < short_most) return false;
    var before: f32 = 0;
    for (0..count - 1) |i| {
        const at = round[(first + i) % round.len].to.sub(from.from);
        const along = (at.x * way.x + at.z * way.z) / length;
        if (along < before or along > length) return false;
        before = along;
        if (@abs(at.x * way.z - at.z * way.x) / length > straight_most or @abs(at.y - way.y * along / length) > straight_up_most) return false;
    }
    return true;
}

/// Lays points along an outline, and one wherever it goes from one tile into another.
fn layPoints(maker: *LooseGroundSkinMaker, round: []const Line) std.mem.Allocator.Error!void {
    const arena = maker.arena;
    const first_line: u32 = @intCast(maker.lines.items.len);
    try maker.lines.appendSlice(arena, round);
    for (round, first_line..) |*line, number| if (line.past != .wall) try maker.noteNear(line, @intCast(number));

    const first_chain = maker.chains.items.len;
    var tile = [2]i32{ maker.tileAt(0, round[0].from.x), maker.tileAt(1, round[0].from.z) };
    var start: u32 = @intCast(maker.points.items.len);
    var was_cut = false;
    for (round, 0..) |*line, i| {
        try maker.addCorner(&round[(i + round.len - 1) % round.len], line);
        const length = line.length();
        const step: f32 = if (line.past == .wall) wall_step else ledge_step;
        const pieces = @max(@round(length / step), 1);
        try maker.findCuts(line);
        const cuts = maker.cuts.items;
        var next_cut: usize = 0;
        var piece: f32 = 1;
        while (piece < pieces or next_cut < cuts.len) {
            const share = piece / pieces;
            const cut_share = if (next_cut < cuts.len) cuts[next_cut].share else 2;
            if (piece < pieces and share < cut_share) {
                piece += 1;
                const is_near_cut = (next_cut > 0 and share - cuts[next_cut - 1].share < 0.35 / pieces) or cut_share - share < 0.35 / pieces;
                if (!is_near_cut) try maker.points.append(arena, pointOn(line, share));
                continue;
            }
            const cut = &cuts[next_cut];
            next_cut += 1;
            var point = pointOn(line, cut.share);
            if (cut.axis == 0) point.at.x = cut.at else point.at.z = cut.at;
            try maker.points.append(arena, point);
            try maker.chains.append(arena, .{ .tile = tile, .first = start, .count = @as(u32, @intCast(maker.points.items.len)) - start });
            tile[cut.axis] += cut.step;
            start = @intCast(maker.points.items.len);
            try maker.points.append(arena, point);
            was_cut = true;
        }
    }
    const count = @as(u32, @intCast(maker.points.items.len)) - start;
    if (!was_cut) return maker.chains.append(arena, .{ .tile = tile, .first = start, .count = count, .is_closed = true });
    // The last goes on into the first.
    const head = &maker.chains.items[first_chain];
    const from = head.first;
    const more = head.count;
    try maker.points.ensureUnusedCapacity(arena, more);
    maker.points.appendSliceAssumeCapacity(maker.points.items[from..][0..more]);
    head.first = start;
    head.count = count + more;
}

/// Where a line goes over the border of a tile.
const Cut = struct {
    share: f32,
    axis: u1,
    at: f32,
    step: i32,

    fn isBefore(_: void, a: Cut, b: Cut) bool {
        return a.share < b.share;
    }
};

/// Fills `cuts` with those of `line`, in order.
fn findCuts(maker: *LooseGroundSkinMaker, line: *const Line) std.mem.Allocator.Error!void {
    maker.cuts.clearRetainingCapacity();
    inline for (0..2) |axis| {
        const from = if (axis == 0) line.from.x else line.from.z;
        const to = if (axis == 0) line.to.x else line.to.z;
        var number = maker.tileAt(axis, from);
        const last = maker.tileAt(axis, to);
        const step: i32 = if (last > number) 1 else -1;
        while (number != last) : (number += step) {
            const at = maker.borderAt(axis, if (step > 0) number + 1 else number);
            try maker.cuts.append(maker.arena, .{ .share = std.math.clamp((at - from) / (to - from), 0, 1), .axis = axis, .at = at, .step = step });
        }
    }
    std.mem.sortUnstable(Cut, maker.cuts.items, {}, Cut.isBefore);
}

fn pointOn(line: *const Line, share: f32) Point {
    var point = pointOf(line);
    point.at = line.from.add(line.to.sub(line.from).scale(share));
    return point;
}

/// The first of a line.
fn pointOf(line: *const Line) Point {
    return .{
        .at = line.from,
        .out = line.out(),
        .wall = if (line.past == .wall) 1 else 0,
        .gap = if (line.past == .gap) 1 else 0,
        .drop = if (line.past == .ledge) line.size else 0,
        .width = if (line.past == .gap) line.size else 0,
    };
}

/// Where `line` begins after `before`: round corners that stick out go several points, all at the same place.
fn addCorner(maker: *LooseGroundSkinMaker, before: *const Line, line: *const Line) std.mem.Allocator.Error!void {
    const a = pointOf(before);
    const b = pointOf(line);
    // To the left, with x to the right and z down, is toward the floor.
    const turned = std.math.atan2(a.out[1] * b.out[0] - a.out[0] * b.out[1], a.out[0] * b.out[0] + a.out[1] * b.out[1]);
    if (turned < 0.02) {
        var point = b;
        const sum = [2]f32{ a.out[0] + b.out[0], a.out[1] + b.out[1] };
        const size = std.math.hypot(sum[0], sum[1]);
        if (size > 0.1) point.out = .{ sum[0] / size, sum[1] / size };
        point.wall = @min(a.wall, b.wall);
        point.gap = @max(a.gap, b.gap);
        point.drop = @max(a.drop, b.drop);
        point.width = @max(a.width, b.width);
        return maker.points.append(maker.arena, point);
    }
    const quarter = std.math.pi / 2.0;
    const count: usize = @intFromFloat(@max(@round(turned / quarter * corner_points), 1));
    for (0..count + 1) |i| {
        const share = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
        const angle = std.math.atan2(-a.out[1], a.out[0]) + turned * share;
        try maker.points.append(maker.arena, .{
            .at = line.from,
            .out = .{ @cos(angle), -@sin(angle) },
            .wall = std.math.lerp(a.wall, b.wall, share),
            .gap = std.math.lerp(a.gap, b.gap, share),
            .drop = if (a.drop == 0) b.drop else if (b.drop == 0) a.drop else std.math.lerp(a.drop, b.drop, share),
            .width = @max(a.width, b.width),
        });
    }
}

fn noteNear(maker: *LooseGroundSkinMaker, line: *const Line, number: u32) std.mem.Allocator.Error!void {
    var z = maker.tileAt(1, @min(line.from.z, line.to.z) - ledge_reach);
    while (z <= maker.tileAt(1, @max(line.from.z, line.to.z) + ledge_reach)) : (z += 1) {
        var x = maker.tileAt(0, @min(line.from.x, line.to.x) - ledge_reach);
        while (x <= maker.tileAt(0, @max(line.from.x, line.to.x) + ledge_reach)) : (x += 1) {
            const entry = try maker.lines_near.getOrPutValue(maker.arena, .{ x, z }, .empty);
            try entry.value_ptr.append(maker.arena, number);
        }
    }
}

/// The sheet of the floor before a chain.
fn sheetOf(maker: *const LooseGroundSkinMaker, chain: *const Chain) u32 {
    const sheets = maker.sheets_at.get(chain.tile) orelse return none;
    const point = &maker.points.items[chain.first + chain.count / 2];
    const inward = 0.03;
    const at = [2]f32{ point.at.x - point.out[0] * inward, point.at.z - point.out[1] * inward };
    var best: u32 = none;
    var nearest: f32 = same_floor;
    for (sheets.items) |number| {
        const off = @abs(maker.heightOn(number, at) - point.at.y);
        if (off >= nearest) continue;
        nearest = off;
        best = number;
    }
    return best;
}

/// How high the floor of a sheet is by its samples, world m.
fn heightOn(maker: *const LooseGroundSkinMaker, number: u32, at: [2]f32) f32 {
    const ground = maker.ground;
    const sheet = &ground.sheets[number];
    const samples = ground.samplesOf(number);
    const corner = ground.cornerOf(sheet);
    var place: [2]f32 = undefined;
    var low: [2]i32 = undefined;
    for (0..2) |axis| {
        const own = std.math.clamp((at[axis] - corner[axis]) / ground.spacing, 0, LooseGround.sheet_quads);
        low[axis] = @min(@as(i32, @intFromFloat(own)), LooseGround.sheet_quads - 1);
        place[axis] = own - @as(f32, @floatFromInt(low[axis]));
    }
    const before = std.math.lerp(@as(f32, samples[LooseGround.sampleIndex(low[0], low[1])].height), samples[LooseGround.sampleIndex(low[0] + 1, low[1])].height, place[0]);
    const after = std.math.lerp(@as(f32, samples[LooseGround.sampleIndex(low[0], low[1] + 1)].height), samples[LooseGround.sampleIndex(low[0] + 1, low[1] + 1)].height, place[0]);
    return sheet.base + std.math.lerp(before, after, place[1]);
}

/// The height of the floor at `to`, followed there from `from`.
fn follow(maker: *const LooseGroundSkinMaker, from: Vec3, to: [2]f32) f32 {
    const way = [2]f32{ to[0] - from.x, to[1] - from.z };
    const steps = @max(@ceil(std.math.hypot(way[0], way[1]) / follow_step), 1);
    var height = from.y;
    var rise: f32 = 0;
    // Where it is lost for a little, such as right on an edge, it goes on as before, and may be the farther off after.
    var lost: f32 = 1;
    var i: f32 = 1;
    while (i <= steps) : (i += 1) {
        const share = i / steps;
        if (maker.floors.heightAt(maker.floors.context, .{ from.x + way[0] * share, from.z + way[1] * share }, height, follow_apart * lost)) |found| {
            rise = (found - height + rise * (lost - 1)) / lost;
            height = found;
            lost = 1;
        } else {
            height += rise;
            lost = @min(lost + 1, lost_most);
        }
    }
    return height;
}

/// What a spot knows of the edges near it.
const Near = struct { away: f32, drop: f32, gap: f32 };

/// Smooth everywhere: the sum over all of the lines, piece by piece, of one over the distance to the fourth. For one
/// that is long that is the distance to it, and lines in pieces are the same as whole.
fn nearAt(maker: *const LooseGroundSkinMaker, near: []const u32, at: Vec3, slope: [2]f32) Near {
    var sum: f64 = 0;
    var drops: f64 = 0;
    var gaps: f64 = 0;
    for (near) |number| {
        const line = &maker.lines.items[number];
        const length: f64 = line.length();
        const way = [2]f64{ (line.to.x - line.from.x) / length, (line.to.z - line.from.z) / length };
        const from = [2]f64{ line.from.x - at.x, line.from.z - at.z };
        const off = @abs(from[0] * way[1] - from[1] * way[0]);
        if (off > ledge_reach) continue;
        const begins = from[0] * way[0] + from[1] * way[1];
        const ends = begins + length;
        const past = std.math.clamp(0, begins, ends);
        const away = std.math.hypot(off, past);
        if (away > ledge_reach) continue;
        const place = [2]f64{ from[0] + (past - begins) * way[0], from[1] + (past - begins) * way[1] };
        const height = line.from.y + (line.to.y - line.from.y) * (past - begins) / length;
        const apart = @abs(height - at.y - slope[0] * place[0] - slope[1] * place[1]) / (0.04 + 0.3 * away);
        const weight = (1 - smoothstep(1, 2, apart)) * (1 - smoothstep(ledge_fades, ledge_reach, away));
        if (weight <= 0) continue;
        const own = weight * (upTo(ends, @max(off, 0.004)) - upTo(begins, @max(off, 0.004)));
        sum += own;
        if (line.past == .gap) gaps += own else drops += own * line.size;
    }
    if (sum <= 0) return .{ .away = drop_most, .drop = 0, .gap = 0 };
    return .{
        .away = @floatCast(@min(std.math.pow(f64, sum * 2 / std.math.pi, -1.0 / 3.0), drop_most)),
        .drop = @floatCast(if (sum - gaps > 1e-9 * sum) drops / (sum - gaps) else 0),
        .gap = @floatCast(gaps / sum),
    };
}

/// The integral of 1 / (off^2 + s^2)^2 for s up to `end`.
fn upTo(end: f64, off: f64) f64 {
    const square = off * off;
    return end / (2 * square * (square + end * end)) + std.math.atan(end / off) / (2 * square * off);
}

fn smoothstep(from: f64, to: f64, at: f64) f64 {
    const share = std.math.clamp((at - from) / (to - from), 0, 1);
    return share * share * (3 - 2 * share);
}

/// Fills one sheet at a time.
const Filler = struct {
    maker: *const LooseGroundSkinMaker,
    triangulation: Triangulation,
    built: *Built,
    sheet: u32 = 0,
    corner: [2]f32 = undefined,
    far_corner: [2]f32 = undefined,
    near: []const u32 = &.{},
    /// Those of the area being filled: first of its outlines, then inside.
    spots: std.ArrayList(Spot) = .empty,
    lines: std.ArrayList([2]u32) = .empty,
    /// By square of `cell_size`, the spots there and the lines that have their middle there.
    cells: [cells_across * cells_across]Cell = @splat(.{}),
    triangles: std.ArrayList([3]u32) = .empty,
    /// By spot, its vertex, or `none`.
    numbers: []u32 = &.{},
    /// By point of an outline.
    spot_of_point: []u32,
    /// The first of the points at the last spot.
    first_there: usize = 0,
    /// For what only one sheet needs.
    scratch: std.heap.ArenaAllocator,

    const Seam = struct { first: u32, end: u32, last: u32 };

    const Error = error{ OutlinesCross, NoFit } || std.mem.Allocator.Error;

    const cell_size = 0.1;
    const cells_across = 16;

    const Cell = struct { spots: std.ArrayList(u32) = .empty, lines: std.ArrayList(u32) = .empty };

    const Spot = struct {
        at: Vec3,
        /// Its number among the points of outlines, or `none`.
        point: u32 = none,
        is_known: bool = true,
    };

    const Area = struct {
        /// Chains and pieces of the border between them, in the order they come.
        parts: std.ArrayList(Part) = .empty,
        holes: std.ArrayList(u32) = .empty,
        sheet: u32,
        /// Whether its outline does not go all round.
        is_open: bool = false,
    };

    const Part = union(enum) {
        chain: u32,
        /// From where to where along the border, as `alongBorder` has it, and the heights there.
        border: Border,
    };

    const Border = struct { from: f32, to: f32, from_height: f32, to_height: ?f32 };

    /// Fills all sheets there, and returns of how many nothing could be made.
    fn fillTile(filler: *Filler, tile: [2]i32, chains: []const Chain) std.mem.Allocator.Error!u32 {
        const maker = filler.maker;
        const built = filler.built;
        const sheets = maker.sheets_at.get(tile) orelse return 0;
        _ = filler.scratch.reset(.retain_capacity);
        inline for (0..2) |axis| {
            filler.corner[axis] = maker.borderAt(axis, tile[axis]);
            filler.far_corner[axis] = maker.borderAt(axis, tile[axis] + 1);
        }
        filler.near = if (maker.lines_near.get(tile)) |found| found.items else &.{};
        const areas = try filler.areasOf(chains);
        var failed: u32 = 0;
        for (sheets.items) |sheet| {
            const before = built.lengths();
            filler.fillSheet(sheet, areas, chains) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.OutlinesCross, error.NoFit => {
                    built.shrink(before);
                    failed += 1;
                },
            };
        }
        return failed;
    }

    fn fillSheet(filler: *Filler, sheet: u32, areas: []const Area, chains: []const Chain) Error!void {
        filler.sheet = sheet;
        const built = filler.built;
        const first_vertex: u32 = @intCast(built.vertices.items.len);
        const first_index: u32 = @intCast(built.indices.items.len);
        const first_run: u32 = @intCast(built.runs.items.len);
        for (areas) |*area| if (area.sheet == sheet) {
            if (area.is_open) return error.NoFit;
            try filler.fillArea(area, chains, first_vertex);
        };
        const index_count = @as(u32, @intCast(built.indices.items.len)) - first_index;
        if (index_count == 0) return;
        try built.pieces.append(built.gpa, .{
            .sheet = sheet,
            .first_vertex = first_vertex,
            .first_index = first_index,
            .index_count = index_count,
            .first_run = first_run,
            .run_count = @as(u32, @intCast(built.runs.items.len)) - first_run,
        });
    }

    fn pointsOf(filler: *const Filler, chain: *const Chain) []const Point {
        return filler.maker.points.items[chain.first..][0..chain.count];
    }

    /// How far round the tile's border a spot on it is, m, with the floor to the left as in outlines.
    fn alongBorder(filler: *const Filler, at: Vec3) f32 {
        const size = [2]f32{ filler.far_corner[0] - filler.corner[0], filler.far_corner[1] - filler.corner[1] };
        const x = at.x - filler.corner[0];
        const z = at.z - filler.corner[1];
        const off = [4]f32{ @abs(size[1] - z), @abs(size[0] - x), @abs(z), @abs(x) };
        return switch (std.mem.indexOfMin(f32, &off)) {
            0 => x,
            1 => size[0] + size[1] - z,
            2 => 2 * size[0] + size[1] - x,
            else => 2 * size[0] + size[1] + z,
        };
    }

    fn borderLength(filler: *const Filler) f32 {
        return 2 * (filler.far_corner[0] - filler.corner[0] + filler.far_corner[1] - filler.corner[1]);
    }

    /// Joins chains along the border, and finds in which area each hole is.
    fn areasOf(filler: *Filler, chains: []const Chain) std.mem.Allocator.Error![]const Area {
        const arena = filler.scratch.allocator();
        var areas: std.ArrayList(Area) = .empty;
        const is_used = try arena.alloc(bool, chains.len);
        @memset(is_used, false);
        for (chains, 0..) |*chain, i| {
            if (is_used[i] or (chain.is_closed and filler.areaOf(chain) <= 0)) continue;
            var area: Area = .{ .sheet = chain.sheet };
            if (chain.is_closed) try area.parts.append(arena, .{ .chain = @intCast(i) });
            var number = i;
            while (!chain.is_closed) {
                is_used[number] = true;
                try area.parts.append(arena, .{ .chain = @intCast(number) });
                const next = try filler.nextOf(chains, number) orelse {
                    area.is_open = true;
                    break;
                };
                try area.parts.append(arena, .{ .border = next.border });
                number = next.chain;
                if (number == i) break;
                if (is_used[number]) {
                    area.is_open = true;
                    break;
                }
            }
            try areas.append(arena, area);
        }
        for (chains, 0..) |*chain, i| {
            if (!chain.is_closed or filler.areaOf(chain) > 0) continue;
            const point = &filler.pointsOf(chain)[0];
            const at = [2]f32{ point.at.x - point.out[0] * 0.004, point.at.z - point.out[1] * 0.004 };
            const number = for (areas.items, 0..) |*area, number| {
                if (area.sheet == chain.sheet and !area.is_open and try filler.isIn(area, chains, at)) break number;
            } else new: {
                // It is in floor that goes all over the tile.
                const round = filler.borderLength();
                var area: Area = .{ .sheet = chain.sheet };
                const height = filler.maker.follow(point.at, .{ filler.corner[0], filler.far_corner[1] });
                try area.parts.append(arena, .{ .border = .{ .from = 0, .to = round, .from_height = height, .to_height = null } });
                try areas.append(arena, area);
                break :new areas.items.len - 1;
            };
            try areas.items[number].holes.append(arena, @intCast(i));
        }
        return areas.items;
    }

    const Next = struct { chain: usize, border: Border };

    /// The chain that the floor goes on to along the border from the end of another; null if there is none.
    fn nextOf(filler: *Filler, chains: []const Chain, number: usize) std.mem.Allocator.Error!?Next {
        const arena = filler.scratch.allocator();
        const round = filler.borderLength();
        const points = filler.pointsOf(&chains[number]);
        const last = points[points.len - 1].at;
        const from = filler.alongBorder(last);
        const Ahead = struct {
            chain: usize,
            far: f32,

            fn isBefore(_: void, a: @This(), b: @This()) bool {
                return a.far < b.far;
            }
        };
        var ahead: std.ArrayList(Ahead) = .empty;
        for (chains, 0..) |*other, i| {
            if (other.is_closed) continue;
            var far = filler.alongBorder(filler.pointsOf(other)[0].at) - from;
            if (far < 1e-5) far += round;
            try ahead.append(arena, .{ .chain = i, .far = far });
        }
        std.mem.sortUnstable(Ahead, ahead.items, {}, Ahead.isBefore);
        var at = last;
        var gone = from;
        for (ahead.items) |other| {
            // Round the corners, not straight over the tile.
            while (gone < from + other.far) {
                const to = @min(filler.cornerAfter(gone), from + other.far);
                const place = filler.onBorder(to);
                const height = filler.maker.follow(at, place);
                at = .{ .x = place[0], .y = height, .z = place[1] };
                gone = to;
            }
            const start = filler.pointsOf(&chains[other.chain])[0].at;
            if (@abs(start.y - at.y) < seam_apart) return .{ .chain = other.chain, .border = .{ .from = from, .to = from + other.far, .from_height = last.y, .to_height = start.y } };
        }
        return null;
    }

    /// Twice what a closed chain goes round, below 0 for a hole.
    fn areaOf(filler: *const Filler, chain: *const Chain) f32 {
        const points = filler.pointsOf(chain);
        const from = points[0].at;
        var area: f32 = 0;
        for (points[1 .. points.len - 1], points[2..]) |a, b| area += (b.at.x - from.x) * (a.at.z - from.z) - (a.at.x - from.x) * (b.at.z - from.z);
        return area;
    }

    /// The places its outline goes through, first to last.
    fn outlineOf(filler: *Filler, area: *const Area, chains: []const Chain) std.mem.Allocator.Error![]const Vec3 {
        const arena = filler.scratch.allocator();
        var places: std.ArrayList(Vec3) = .empty;
        for (area.parts.items) |part| switch (part) {
            .chain => |number| for (filler.pointsOf(&chains[number])) |point| try places.append(arena, point.at),
            .border => |border| {
                var at = border.from;
                while (filler.cornerAfter(at) < border.to) {
                    at = filler.cornerAfter(at);
                    const place = filler.onBorder(at);
                    try places.append(arena, .{ .x = place[0], .y = 0, .z = place[1] });
                }
            },
        };
        return places.items;
    }

    fn isIn(filler: *Filler, area: *const Area, chains: []const Chain, at: [2]f32) std.mem.Allocator.Error!bool {
        const outline = try filler.outlineOf(area, chains);
        var is_in = false;
        var a = outline[outline.len - 1];
        for (outline) |b| {
            if ((a.z > at[1]) != (b.z > at[1]) and at[0] < (b.x - a.x) * (at[1] - a.z) / (b.z - a.z) + a.x) is_in = !is_in;
            a = b;
        }
        return is_in;
    }

    /// The next of the tile's corners along the border, which goes on round.
    fn cornerAfter(filler: *const Filler, from: f32) f32 {
        const size = [2]f32{ filler.far_corner[0] - filler.corner[0], filler.far_corner[1] - filler.corner[1] };
        const round = filler.borderLength();
        const rounds = @floor(from / round) * round;
        for ([_]f32{ size[0], size[0] + size[1], 2 * size[0] + size[1], round, round + size[0] }) |corner| if (rounds + corner > from + 1e-5) return rounds + corner;
        unreachable; // The last of them is more than a round on.
    }

    fn onBorder(filler: *const Filler, along: f32) [2]f32 {
        const size = [2]f32{ filler.far_corner[0] - filler.corner[0], filler.far_corner[1] - filler.corner[1] };
        const round = filler.borderLength();
        var at = along - @floor(along / round + 1e-6) * round;
        if (at <= size[0]) return .{ filler.corner[0] + @max(at, 0), filler.far_corner[1] };
        at -= size[0];
        if (at <= size[1]) return .{ filler.far_corner[0], filler.far_corner[1] - at };
        at -= size[1];
        if (at <= size[0]) return .{ filler.far_corner[0] - at, filler.corner[1] };
        return .{ filler.corner[0], filler.corner[1] + @min(at - size[0], size[1]) };
    }

    fn fillArea(filler: *Filler, area: *const Area, chains: []const Chain, first_vertex: u32) Error!void {
        const arena = filler.scratch.allocator();
        filler.spots.clearRetainingCapacity();
        filler.lines.clearRetainingCapacity();
        filler.triangles.clearRetainingCapacity();
        for (&filler.cells) |*cell| {
            cell.spots.clearRetainingCapacity();
            cell.lines.clearRetainingCapacity();
        }
        var seams: std.ArrayList(Seam) = .empty;
        for (area.parts.items, 1..) |part, count| switch (part) {
            .chain => |number| try filler.addChain(&chains[number]),
            .border => |border| {
                const first: u32 = @intCast(filler.spots.items.len -| 1);
                try filler.addBorder(border.from, border.to, border.from_height, border.to_height);
                const end: u32 = @intCast(filler.spots.items.len);
                try seams.append(arena, .{ .first = first, .end = end, .last = if (count < area.parts.items.len) end else 0 });
            },
        };
        try filler.closeLoop(0);
        for (area.holes.items) |number| {
            const first: u32 = @intCast(filler.spots.items.len);
            try filler.addChain(&chains[number]);
            try filler.closeLoop(first);
        }
        try filler.addInside();
        try filler.divide();
        try filler.findHeights();
        try filler.write(first_vertex);
        for (area.parts.items) |part| switch (part) {
            .chain => |number| try filler.addRings(&chains[number], first_vertex),
            .border => {},
        };
        for (area.holes.items) |number| try filler.addRings(&chains[number], first_vertex);
        for (seams.items) |seam| try filler.addSeam(seam, first_vertex);
    }

    fn addSpot(filler: *Filler, spot: Spot) std.mem.Allocator.Error!void {
        try filler.cellAt(.{ spot.at.x, spot.at.z }).spots.append(filler.maker.arena, @intCast(filler.spots.items.len));
        try filler.spots.append(filler.maker.arena, spot);
    }

    fn cellAt(filler: *Filler, at: [2]f32) *Cell {
        const place = filler.placeOf(at);
        return &filler.cells[place[1] * cells_across + place[0]];
    }

    fn placeOf(filler: *const Filler, at: [2]f32) [2]usize {
        var place: [2]usize = undefined;
        for (&place, at, filler.corner) |*own, value, corner| own.* = @intFromFloat(std.math.clamp((value - corner) / cell_size, 0, cells_across - 1));
        return place;
    }

    fn addLine(filler: *Filler, from: u32, to: u32) std.mem.Allocator.Error!void {
        const a = filler.spots.items[from].at;
        const b = filler.spots.items[to].at;
        try filler.cellAt(.{ (a.x + b.x) / 2, (a.z + b.z) / 2 }).lines.append(filler.maker.arena, @intCast(filler.lines.items.len));
        try filler.lines.append(filler.maker.arena, .{ from, to });
    }

    /// Of points at one place only the first is needed.
    fn isAtLast(filler: *const Filler, at: Vec3) bool {
        const last = filler.spots.items[filler.spots.items.len - 1];
        return last.at.x == at.x and last.at.z == at.z;
    }

    fn addChain(filler: *Filler, chain: *const Chain) std.mem.Allocator.Error!void {
        const starts = filler.spots.items.len;
        for (filler.pointsOf(chain), chain.first..) |point, number| {
            const goes_on = filler.spots.items.len > starts or !chain.is_closed;
            if (filler.spots.items.len > starts and filler.isAtLast(point.at)) {
                // Of those round a corner the middle one says how it lies.
                const last = &filler.spots.items[filler.spots.items.len - 1];
                filler.spot_of_point[number] = @intCast(filler.spots.items.len - 1);
                if (number - filler.first_there >= 2) last.point = @intCast((filler.first_there + number) / 2);
                continue;
            }
            const own: u32 = @intCast(filler.spots.items.len);
            filler.spot_of_point[number] = own;
            filler.first_there = number;
            try filler.addSpot(.{ .at = point.at, .point = @intCast(number) });
            if (own > 0 and goes_on) try filler.addLine(own - 1, own);
        }
    }

    fn closeLoop(filler: *Filler, first: u32) Error!void {
        const last: u32 = @intCast(filler.spots.items.len - 1);
        if (last < first + 2) return error.NoFit;
        const a = filler.spots.items[first].at;
        const b = filler.spots.items[last].at;
        if (a.x == b.x and a.z == b.z) {
            // The last is the first again.
            const line = &filler.lines.items[filler.lines.items.len - 1];
            line[1] = first;
        } else try filler.addLine(last, first);
    }

    /// Lays points along the tile's border, at the same places as the next tile does.
    fn addBorder(filler: *Filler, from: f32, to: f32, from_height: f32, to_height: ?f32) Error!void {
        const step = filler.maker.ground.sheetSize() / @round(filler.maker.ground.sheetSize() / inner_step);
        const start = filler.onBorder(from);
        var before = Vec3{ .x = start[0], .y = from_height, .z = start[1] };
        if (to_height == null) try filler.addSpot(.{ .at = before });
        // Whole steps from each corner, as those are multiples of it round all of the border.
        var number = @floor(from / step);
        while (number * step < to) : (number += 1) {
            const at = number * step;
            if (at < from + apart_least or at > to - apart_least) continue;
            const place = filler.onSteps(number, step);
            const height = filler.maker.follow(before, place);
            before = .{ .x = place[0], .y = height, .z = place[1] };
            const own: u32 = @intCast(filler.spots.items.len);
            try filler.addSpot(.{ .at = before });
            if (own > 0) try filler.addLine(own - 1, own);
        }
        // Outlines that do not belong together were joined.
        const end = filler.onBorder(to);
        if (to_height) |height| if (@abs(filler.maker.follow(before, end) - height) > seam_apart) return error.NoFit;
    }

    /// The place `number` steps along the border, counted from the corner before it, so that both tiles have the same.
    fn onSteps(filler: *const Filler, number: f32, step: f32) [2]f32 {
        const across = @round(filler.maker.ground.sheetSize() / step);
        const own = number - @floor(number / (4 * across)) * 4 * across;
        const side = @floor(own / across);
        const along = own - side * across;
        if (side == 0) return .{ filler.corner[0] + along * step, filler.far_corner[1] };
        if (side == 1) return .{ filler.far_corner[0], if (along == 0) filler.far_corner[1] else filler.corner[1] + (across - along) * step };
        if (side == 2) return .{ if (along == 0) filler.far_corner[0] else filler.corner[0] + (across - along) * step, filler.corner[1] };
        return .{ filler.corner[0], filler.corner[1] + along * step };
    }

    /// Whether `at` is so far from the lines, by what is past them, and from all spots.
    fn isFree(filler: *const Filler, at: [2]f32, from_ledge: f32, from_wall: f32, from_spots: f32) bool {
        const place = filler.placeOf(at);
        for (place[1] -| 1..@min(place[1] + 2, cells_across)) |z| for (place[0] -| 1..@min(place[0] + 2, cells_across)) |x| {
            const cell = &filler.cells[z * cells_across + x];
            for (cell.lines.items) |number| {
                const line = filler.lines.items[number];
                const a = filler.spots.items[line[0]];
                const b = filler.spots.items[line[1]];
                const way = [2]f32{ b.at.x - a.at.x, b.at.z - a.at.z };
                const size = way[0] * way[0] + way[1] * way[1];
                const share = if (size == 0) 0 else std.math.clamp(((at[0] - a.at.x) * way[0] + (at[1] - a.at.z) * way[1]) / size, 0, 1);
                const off = std.math.hypot(a.at.x + way[0] * share - at[0], a.at.z + way[1] * share - at[1]);
                if (off < if (filler.isLedge(a) and filler.isLedge(b)) from_ledge else from_wall) return false;
            }
            for (cell.spots.items) |number| {
                const spot = &filler.spots.items[number];
                if (std.math.hypot(spot.at.x - at[0], spot.at.z - at[1]) < from_spots) return false;
            }
        };
        return true;
    }

    fn isLedge(filler: *const Filler, spot: Spot) bool {
        return spot.point != none and filler.maker.points.items[spot.point].wall < 0.5;
    }

    /// Adds the spots inside: rows along ledges, and even ones everywhere else. Those outside of the area do no harm.
    fn addInside(filler: *Filler) std.mem.Allocator.Error!void {
        const outline_count = filler.spots.items.len;
        for (rows, 1..) |row, every| {
            var number: usize = 0;
            while (number < outline_count) : (number += every) {
                const spot = filler.spots.items[number];
                if (!filler.isLedge(spot)) continue;
                const point = &filler.maker.points.items[spot.point];
                const at = [2]f32{ spot.at.x - point.out[0] * row, spot.at.z - point.out[1] * row };
                if (!filler.isInTile(at) or !filler.isFree(at, 0.92 * row, 0.7 * row, apart_least)) continue;
                try filler.addSpot(.{ .at = .{ .x = at[0], .y = 0, .z = at[1] }, .is_known = false });
            }
        }
        const down = inner_step * 0.866;
        var z = filler.corner[1] + down / 2.0;
        var row: u32 = 0;
        while (z < filler.far_corner[1]) : (z += down) {
            row += 1;
            var x = filler.corner[0] + (if (row % 2 == 0) @as(f32, inner_step) else inner_step / 2.0);
            while (x < filler.far_corner[0]) : (x += inner_step) {
                if (filler.isFree(.{ x, z }, inner_from_ledge, inner_from_wall, inner_from_wall)) try filler.addSpot(.{ .at = .{ .x = x, .y = 0, .z = z }, .is_known = false });
            }
        }
    }

    fn isInTile(filler: *const Filler, at: [2]f32) bool {
        const least = apart_least;
        return at[0] > filler.corner[0] + least and at[0] < filler.far_corner[0] - least and at[1] > filler.corner[1] + least and at[1] < filler.far_corner[1] - least;
    }

    fn divide(filler: *Filler) Error!void {
        const points = try filler.scratch.allocator().alloc(Triangulation.Point, filler.spots.items.len);
        for (points, filler.spots.items) |*point, spot| point.* = .{
            @intFromFloat(@round((spot.at.x - filler.corner[0]) * grain)),
            @intFromFloat(@round((filler.corner[1] - spot.at.z) * grain)),
        };
        try filler.triangulation.make(points, filler.lines.items, &filler.triangles, filler.maker.arena);
        if (filler.triangles.items.len == 0) return error.NoFit;
    }

    /// Follows the floor from the spots of the outlines to all others, along the triangles.
    fn findHeights(filler: *Filler) std.mem.Allocator.Error!void {
        const spots = filler.spots.items;
        var is_changed = true;
        while (is_changed) {
            is_changed = false;
            for (filler.triangles.items) |corners| {
                const from = for (corners) |corner| {
                    if (spots[corner].is_known) break corner;
                } else continue;
                for (corners) |corner| {
                    const spot = &spots[corner];
                    if (spot.is_known) continue;
                    spot.at.y = filler.maker.follow(spots[from].at, .{ spot.at.x, spot.at.z });
                    spot.is_known = true;
                    is_changed = true;
                }
            }
        }
    }

    /// Adds the triangles, and those of the spots that any of them has.
    fn write(filler: *Filler, first_vertex: u32) Error!void {
        const arena = filler.scratch.allocator();
        const built = filler.built;
        const spots = filler.spots.items;
        const rises = try arena.alloc([3]f32, spots.len);
        @memset(rises, @splat(0));
        for (filler.triangles.items) |corners| {
            const a = spots[corners[0]].at;
            const b = spots[corners[1]].at.sub(a);
            const c = spots[corners[2]].at.sub(a);
            const up = b.cross(c);
            for (corners) |corner| for (&rises[corner], [_]f32{ up.x, up.y, up.z }) |*sum, value| {
                sum.* += value;
            };
        }
        const numbers = try arena.alloc(u32, spots.len);
        @memset(numbers, none);
        filler.numbers = numbers;
        for (filler.triangles.items) |corners| for (corners) |corner| {
            if (numbers[corner] == none) {
                const up = rises[corner];
                const slope: [2]f32 = if (up[1] > 0) .{ -up[0] / up[1], -up[2] / up[1] } else .{ 0, 0 };
                numbers[corner] = @as(u32, @intCast(built.vertices.items.len)) - first_vertex;
                if (numbers[corner] > std.math.maxInt(u16)) return error.NoFit;
                try built.vertices.append(built.gpa, filler.vertexAt(&spots[corner], slope));
            }
            try built.indices.append(built.gpa, @intCast(numbers[corner]));
        };
    }

    fn vertexAt(filler: *const Filler, spot: *const Spot, slope: [2]f32) Vertex {
        const maker = filler.maker;
        const at = spot.at;
        const near = maker.nearAt(filler.near, at, slope);
        const apart = 0.002;
        var toward: [2]f32 = undefined;
        for (&toward, [_]Vec3{ .{ .x = apart, .y = slope[0] * apart, .z = 0 }, .{ .x = 0, .y = slope[1] * apart, .z = apart } }) |*way, step| {
            way.* = if (near.away >= drop_most) 0 else (maker.nearAt(filler.near, at.add(step), slope).away - maker.nearAt(filler.near, at.sub(step), slope).away) / (2 * apart);
        }
        var vertex: Vertex = .{
            .at = .{ at.x, at.y, at.z },
            .away = @floatCast(near.away),
            .drop = @floatCast(near.drop),
            .toward = .{ partOf(toward[0]), partOf(toward[1]) },
            .slope = .{ partOf(slope[0] / Vertex.slope_most), partOf(slope[1] / Vertex.slope_most) },
            .gap = shareOf(near.gap),
        };
        if (filler.isLedge(spot.*)) onEdge(&vertex, &maker.points.items[spot.point]);
        return vertex;
    }

    /// Right on a ledge it is that one alone that counts.
    fn onEdge(vertex: *Vertex, point: *const Point) void {
        vertex.away = 0;
        vertex.toward = .{ partOf(-point.out[0]), partOf(-point.out[1]) };
        vertex.gap = shareOf(point.gap);
        if (point.drop > 0) vertex.drop = @floatCast(point.drop);
    }

    fn partOf(value: f32) i8 {
        return @intFromFloat(@round(std.math.clamp(value, -1, 1) * 127));
    }

    fn shareOf(value: f32) u8 {
        return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
    }

    /// Adds the rows that go round the edge at a chain, whose spots are the last ones written.
    fn addRings(filler: *Filler, chain: *const Chain, first_vertex: u32) Error!void {
        const built = filler.built;
        const first: u32 = @intCast(built.rings.items.len);
        for (filler.pointsOf(chain), chain.first..) |*point, number| {
            // As the top has it, or the two would come apart.
            const vertex = filler.writtenOf(filler.spot_of_point[number], first_vertex) orelse return error.NoFit;
            try built.rings.append(built.gpa, .{
                .vertex = vertex,
                .out = .{ partOf(point.out[0]), partOf(point.out[1]) },
                .wall = shareOf(point.wall),
                .width = @intFromFloat(@round(std.math.clamp(point.width / Ring.gap_most, 0, 1) * 254)),
            });
        }
        if (chain.is_closed) try built.rings.append(built.gpa, built.rings.items[first]);
        try filler.addRuns(first);
    }

    /// The vertex of a spot of an outline, which is that of the first one at its place.
    fn writtenOf(filler: *const Filler, spot: u32, first_vertex: u32) ?Vertex {
        const number = filler.numbers[filler.triangulation.firstAt(spot)];
        return if (number == none) null else filler.built.vertices.items[first_vertex + number];
    }

    /// The same where only the sheet ends, straight down, to hide the cracks that rounding may leave there.
    fn addSeam(filler: *Filler, seam: Seam, first_vertex: u32) Error!void {
        const built = filler.built;
        const first: u32 = @intCast(built.rings.items.len);
        for (seam.first..seam.end + 1) |i| {
            const spot: u32 = if (i < seam.end) @intCast(i) else seam.last;
            const vertex = filler.writtenOf(spot, first_vertex) orelse return error.NoFit;
            try built.rings.append(built.gpa, .{ .vertex = vertex, .out = .{ 0, 0 }, .wall = 255, .width = Ring.seam });
        }
        try filler.addRuns(first);
    }

    fn addRuns(filler: *Filler, first: u32) std.mem.Allocator.Error!void {
        const built = filler.built;
        const end: u32 = @intCast(built.rings.items.len);
        var at = first;
        while (at + 1 < end) : (at += LooseGroundSkin.run_quads) {
            try built.runs.append(built.gpa, .{ .sheet = filler.sheet, .first = at, .count = @min(end - at, LooseGroundSkin.run_quads + 1) });
        }
    }
};

const testing = std.testing;

/// A floor that rises a little along x, with corners given counterclockwise as seen from below, and what is made of it.
const Tried = struct {
    arena: std.heap.ArenaAllocator,
    made: Made,

    const rise = 0.1;

    fn init(tiles: usize, corners: []const []const [2]f32, past: Past) !Tried {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const gpa = arena.allocator();
        const sheets = try gpa.alloc(LooseGround.Sheet, tiles * tiles);
        const samples = try gpa.alloc(LooseGround.Sample, sheets.len * LooseGround.samples_per_sheet);
        const size = LooseGround.sheet_quads * 0.08;
        for (sheets, 0..) |*sheet, i| {
            const at = [2]usize{ i % tiles, i / tiles };
            sheet.* = .{ .at = .{ @intCast(at[0]), @intCast(at[1]) }, .base = 0 };
            for (samples[i * LooseGround.samples_per_sheet ..][0..LooseGround.samples_per_sheet], 0..) |*sample, j| {
                const x = @as(f32, @floatFromInt(at[0])) * size + (@as(f32, @floatFromInt(j % LooseGround.sheet_side)) - 1) * 0.08;
                sample.* = .{ .height = @floatCast(x * rise), .inside = 1, .inside_other = 1, .light = .{ 0, 0 } };
            }
        }
        var points: std.ArrayList(Vec3) = .empty;
        var edges: std.ArrayList(Edge) = .empty;
        for (corners) |round| {
            const first: u32 = @intCast(points.items.len);
            for (round, 0..) |corner, i| {
                try points.append(gpa, .{ .x = corner[0], .y = corner[0] * rise, .z = corner[1] });
                try edges.append(gpa, .{ .from = first + @as(u32, @intCast(i)), .to = first + @as(u32, @intCast((i + 1) % round.len)), .past = past, .size = 1 });
            }
        }
        const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = sheets, .samples = samples, .outlines = &.{} };
        var made = try make(testing.allocator, &ground, .{ .points = points.items, .edges = edges.items }, .{ .context = &rise, .heightAt = heightAt });
        errdefer made.deinit();
        try made.skin.validate(sheets.len);
        return .{ .arena = arena, .made = made };
    }

    fn deinit(tried: *Tried) void {
        tried.made.deinit();
        tried.arena.deinit();
    }

    fn heightAt(_: *const anyopaque, at: [2]f32, near: f32, apart: f32) ?f32 {
        return if (@abs(at[0] * rise - near) <= apart) at[0] * rise else null;
    }

    /// The size of all triangles as seen from above, m^2; each of them must face up.
    fn areaSeen(tried: *const Tried) !f32 {
        const skin = &tried.made.skin;
        var sum: f32 = 0;
        for (skin.pieces) |piece| {
            const indices = skin.indices[piece.first_index..][0..piece.index_count];
            var i: usize = 0;
            while (i < indices.len) : (i += 3) {
                const a = skin.vertices[piece.first_vertex + indices[i]].at;
                const b = skin.vertices[piece.first_vertex + indices[i + 1]].at;
                const c = skin.vertices[piece.first_vertex + indices[i + 2]].at;
                const twice = (b[2] - a[2]) * (c[0] - a[0]) - (b[0] - a[0]) * (c[2] - a[2]);
                try testing.expect(twice > 0);
                sum += twice / 2;
            }
        }
        return sum;
    }

    /// Whether each side that a sheet leaves open at its border is there the other way in another.
    fn expectSeamsMet(tried: *const Tried) !void {
        const skin = &tried.made.skin;
        var sides: std.ArrayList([2][3]f32) = .empty;
        defer sides.deinit(testing.allocator);
        for (skin.runs) |run| {
            const rings = skin.rings[run.first..][0..run.count];
            for (rings[0 .. rings.len - 1], rings[1..]) |*a, *b| if (a.width == Ring.seam) try sides.append(testing.allocator, .{ a.vertex.at, b.vertex.at });
        }
        try testing.expect(sides.items.len > 0);
        for (sides.items) |side| {
            for (sides.items) |other| {
                if (isSame(side[0], other[1]) and isSame(side[1], other[0])) break;
            } else return error.TestExpectedEqual;
        }
    }

    fn isSame(a: [3]f32, b: [3]f32) bool {
        for (a, b) |own, other| if (@abs(own - other) > 1e-3) return false;
        return true;
    }
};

test "the top of a crate is filled to its edges, which point away from it" {
    var tried: Tried = try .init(1, &.{&.{ .{ 0.3, 0.3 }, .{ 0.3, 0.9 }, .{ 0.9, 0.9 }, .{ 0.9, 0.3 } }}, .ledge);
    defer tried.deinit();
    const skin = &tried.made.skin;
    try testing.expectEqual(0, tried.made.failed_sheets);
    try testing.expectEqual(1, skin.pieces.len);
    try testing.expectApproxEqAbs(0.36, try tried.areaSeen(), 1e-3);
    for (skin.rings) |ring| {
        const at = ring.vertex.at;
        const out = [2]f32{ @floatFromInt(ring.out[0]), @floatFromInt(ring.out[1]) };
        try testing.expect((at[0] - 0.6) * out[0] + (at[2] - 0.6) * out[1] > 0);
        try testing.expectApproxEqAbs(at[0] * Tried.rise, at[1], 1e-3);
        try testing.expect(ring.vertex.away < 0.01);
        try testing.expectApproxEqAbs(1, @as(f32, ring.vertex.drop), 0.01);
    }
}

test "a floor over many sheets with a hole across their borders fits from sheet to sheet" {
    var tried: Tried = try .init(3, &.{
        &.{ .{ 0.2, 0.2 }, .{ 0.2, 3.5 }, .{ 3.5, 3.5 }, .{ 3.5, 0.2 } },
        &.{ .{ 1, 1 }, .{ 1.6, 1 }, .{ 1.6, 1.7 }, .{ 1, 1.7 } },
    }, .ledge);
    defer tried.deinit();
    try testing.expectEqual(0, tried.made.failed_sheets);
    try testing.expectEqual(0, tried.made.open_outlines);
    try testing.expectEqual(9, tried.made.skin.pieces.len);
    try testing.expectApproxEqAbs(3.3 * 3.3 - 0.6 * 0.7, try tried.areaSeen(), 5e-3);
    try tried.expectSeamsMet();
}

test "a hole within a sheet that has no other edge is found, and without any there is nothing" {
    var tried: Tried = try .init(1, &.{&.{ .{ 0.4, 0.4 }, .{ 0.8, 0.4 }, .{ 0.8, 0.8 }, .{ 0.4, 0.8 } }}, .wall);
    defer tried.deinit();
    try testing.expectEqual(1, tried.made.skin.pieces.len);
    try testing.expectApproxEqAbs(1.28 * 1.28 - 0.16, try tried.areaSeen(), 2e-3);

    var none_there: Tried = try .init(1, &.{}, .ledge);
    defer none_there.deinit();
    try testing.expectEqual(0, none_there.made.skin.pieces.len);
}

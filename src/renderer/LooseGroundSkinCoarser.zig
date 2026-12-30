//! Makes the mesh of a piece of a `LooseGroundSkin` coarser, level by level: corners are taken away one by one, each onto a
//! neighbour that stays for that level, so that no gap can open and none has to be drawn anew. Which one each goes onto is
//! kept, for it to slide there as one gets farther away, before what is drawn has no such corner any more.

const std = @import("std");
const core = @import("core");
const LooseGroundSkin = @import("LooseGroundSkin.zig");

const Vec3 = core.math.Vec3;
const Vertex = LooseGroundSkin.Vertex;
const Ring = LooseGroundSkin.Ring;

/// Of one piece. All of it is of the arena that it is given.
pub const LooseGroundSkinCoarser = @This();

arena: std.mem.Allocator,
/// Of the sheet, world x and z.
corner: [2]f32,
/// The piece's, which are told when and where they go.
vertices: []Vertex,
/// Those of the level it is at; one that is gone has the same corner twice.
triangles: std.ArrayList([3]u16) = .empty,
/// By vertex, the numbers of its triangles.
around: []std.ArrayList(u32),
/// By vertex, how many places of `chains` it is; those with none are inside.
uses: []u8,
/// Whether it is on the border of the sheet.
is_border: []bool,
/// Whether another one was taken onto it at this level, so that it has to stay.
is_held: []bool,
rings: std.ArrayList(Ring) = .empty,
/// By ring, its vertex.
vertex_of: std.ArrayList(u16) = .empty,
chains: std.ArrayList(Chain) = .empty,

/// Consecutive rings along an edge.
pub const Chain = struct { first: u32, count: u32 };

/// How far apart corners along edges are after each level, m, and those inside at least about, where nearly all is even.
const spacings = [LooseGroundSkin.level_count - 1]f32{ 0.028, 0.056, 0.112, 0.224, 0.448 };
const spacings_inside = [spacings.len]f32{ 0.06, 0.11, 0.2, 0.36, 0.6 };
/// How far the edge may then be from where it was, of that.
const off_share = 0.11;
/// Rows round a corner with less than this between them become one, rad.
const turns = [spacings.len]f32{ 0.2, 0.4, 0.9, 1.7, 1.7 };
/// How far what a ring knows may be from what lies between those that stay, of 255, up close and far off.
const uneven_most = [2]f32{ 30, 120 };
/// How far apart they are along a sheet's border at the finest level, m: `inner_step` in `LooseGroundSkinMaker`.
const seam_step = 0.04;
/// Triangles may not get smaller than this, m^2, twice their size.
const twice_least = 1e-7;

/// `indices` are of `vertices`, three for each triangle; `corner` is where the sheet begins, world x and z.
pub fn init(arena: std.mem.Allocator, corner_of_sheet: [2]f32, vertices: []Vertex, indices: []const u16) std.mem.Allocator.Error!LooseGroundSkinCoarser {
    var coarser: LooseGroundSkinCoarser = .{
        .arena = arena,
        .corner = corner_of_sheet,
        .vertices = vertices,
        .around = try arena.alloc(std.ArrayList(u32), vertices.len),
        .uses = try arena.alloc(u8, vertices.len),
        .is_border = try arena.alloc(bool, vertices.len),
        .is_held = try arena.alloc(bool, vertices.len),
    };
    @memset(coarser.around, .empty);
    try coarser.triangles.ensureTotalCapacityPrecise(arena, indices.len / 3);
    var i: usize = 0;
    while (i < indices.len) : (i += 3) {
        const corners = indices[i..][0..3].*;
        for (corners) |corner| try coarser.around[corner].append(arena, @intCast(coarser.triangles.items.len));
        coarser.triangles.appendAssumeCapacity(corners);
    }
    return coarser;
}

/// The rings of an edge, with the vertex of each.
pub fn addChain(coarser: *LooseGroundSkinCoarser, rings: []const Ring, vertex_of: []const u16) std.mem.Allocator.Error!void {
    try coarser.chains.append(coarser.arena, .{ .first = @intCast(coarser.rings.items.len), .count = @intCast(rings.len) });
    try coarser.rings.appendSlice(coarser.arena, rings);
    try coarser.vertex_of.appendSlice(coarser.arena, vertex_of);
}

/// Finds what goes at `level`, and has the vertices and `rings` know where to. Returns whether any does. The triangles are those of the next level then, and the
/// rings are so after `dropRings`.
pub fn coarsen(coarser: *LooseGroundSkinCoarser, level: u3) std.mem.Allocator.Error!bool {
    @memset(coarser.is_held, false);
    @memset(coarser.uses, 0);
    @memset(coarser.is_border, false);
    for (coarser.rings.items) |*ring| ring.back = 0;
    for (coarser.chains.items) |chain| {
        const vertex_of = coarser.vertex_of.items[chain.first..][0..chain.count];
        const is_seam = coarser.rings.items[chain.first].width == Ring.seam;
        for (vertex_of, 0..) |vertex, i| {
            if (is_seam) coarser.is_border[vertex] = true;
            if (i == 0 or vertex != vertex_of[i - 1]) coarser.uses[vertex] +|= 1;
        }
    }
    var is_changed = false;
    for (coarser.chains.items) |chain| {
        const rings = coarser.rings.items[chain.first..][0..chain.count];
        if (rings[0].width != Ring.seam and try coarser.thinEdge(rings, coarser.vertex_of.items[chain.first..][0..chain.count], level)) is_changed = true;
    }
    // The next sheet leaves out the same along the border, so what is inside gives way first. The few that are stuck in a
    // corner all the same stay, which what hangs down there hides.
    for ([_]bool{ false, true }) |onto_border| {
        for (coarser.chains.items) |chain| {
            const rings = coarser.rings.items[chain.first..][0..chain.count];
            if (rings[0].width == Ring.seam and try coarser.thinSeam(rings, coarser.vertex_of.items[chain.first..][0..chain.count], level)) is_changed = true;
        }
        if (try coarser.thinInside(level, onto_border)) is_changed = true;
    }
    return is_changed;
}

/// Takes the rings away that go.
pub fn dropRings(coarser: *LooseGroundSkinCoarser) void {
    var count: u32 = 0;
    for (coarser.chains.items) |*chain| {
        const first = count;
        for (chain.first..chain.first + chain.count) |i| {
            if (coarser.rings.items[i].back != 0) continue;
            coarser.rings.items[count] = coarser.rings.items[i];
            coarser.vertex_of.items[count] = coarser.vertex_of.items[i];
            count += 1;
        }
        chain.* = .{ .first = first, .count = count - first };
    }
    coarser.rings.shrinkRetainingCapacity(count);
    coarser.vertex_of.shrinkRetainingCapacity(count);
}

fn placeOf(coarser: *const LooseGroundSkinCoarser, vertex: u16) Vec3 {
    const at = coarser.vertices[vertex].at;
    return .{ .x = at[0], .y = at[1], .z = at[2] };
}

/// Along an edge each goes onto the last one that stays, where that is near, and the edge as good as straight between them.
fn thinEdge(coarser: *LooseGroundSkinCoarser, rings: []Ring, vertex_of: []const u16, level: u3) std.mem.Allocator.Error!bool {
    var is_changed = false;
    var last: usize = 0;
    // Where the first one since then is that went.
    var gone_from: usize = 0;
    var first: usize = 0;
    while (first < rings.len) {
        var end = first + 1;
        while (end < rings.len and vertex_of[end] == vertex_of[first]) end += 1;
        defer first = end;
        if (end - first > 1) {
            if (thinCorner(rings, first, end, level)) is_changed = true;
            last = end - 1;
            while (rings[last].back != 0) last -= 1;
            gone_from = end;
            continue;
        }
        const is_end = first == 0 or end == rings.len;
        if (!is_end and coarser.canGo(rings, vertex_of, .{ .last = last, .gone_from = gone_from, .own = first, .next = end }, level) and try coarser.take(vertex_of[first], vertex_of[last], level)) {
            rings[first].back = @intCast(@as(isize, @intCast(last)) - @as(isize, @intCast(first)));
            is_changed = true;
            continue;
        }
        last = first;
        gone_from = end;
    }
    return is_changed;
}

/// Rows round a corner, all at one place: only every other one stays, and one alone where it hardly turns.
fn thinCorner(rings: []Ring, first: usize, end: usize, level: u3) bool {
    const most = turns[level];
    var is_changed = false;
    if (first > 0 and end < rings.len and turnOf(&rings[first], &rings[end - 1]) < most) {
        const middle = (first + end) / 2;
        for (first..end) |i| if (i != middle) {
            rings[i].back = @intCast(@as(isize, @intCast(middle)) - @as(isize, @intCast(i)));
        };
        return true;
    }
    var last = first;
    for (first + 1..end - 1) |i| {
        if (turnOf(&rings[last], &rings[i]) < most) {
            rings[i].back = @intCast(@as(isize, @intCast(last)) - @as(isize, @intCast(i)));
            is_changed = true;
        } else last = i;
    }
    return is_changed;
}

fn turnOf(a: *const Ring, b: *const Ring) f32 {
    const from = [2]f32{ @floatFromInt(a.out[0]), @floatFromInt(a.out[1]) };
    const to = [2]f32{ @floatFromInt(b.out[0]), @floatFromInt(b.out[1]) };
    return @abs(std.math.atan2(from[0] * to[1] - from[1] * to[0], from[0] * to[0] + from[1] * to[1]));
}

const Spot = struct { last: usize, gone_from: usize, own: usize, next: usize };

fn canGo(coarser: *const LooseGroundSkinCoarser, rings: []const Ring, vertex_of: []const u16, spot: Spot, level: u3) bool {
    // Where edges meet they hold on to each other.
    if (coarser.uses[vertex_of[spot.own]] != 1 or spot.own - spot.last > 100) return false;
    const spacing = spacings[level];
    const from = coarser.placeOf(vertex_of[spot.last]);
    const to = coarser.placeOf(vertex_of[spot.next]);
    const at = coarser.placeOf(vertex_of[spot.own]);
    if (at.sub(from).length() >= 0.9 * spacing) return false;
    for (vertex_of[spot.gone_from .. spot.own + 1]) |gone| if (offLine(from, to, coarser.placeOf(gone)) > off_share * spacing) return false;
    const share = at.sub(from).length() / @max(at.sub(from).length() + to.sub(at).length(), 1e-6);
    const most = uneven_most[@intFromBool(level > 2)];
    inline for (.{ "wall", "gap", "over", "wraps", "width" }) |name| {
        const between = std.math.lerp(@as(f32, @floatFromInt(@field(rings[spot.last], name))), @as(f32, @floatFromInt(@field(rings[spot.next], name))), share);
        if (@abs(between - @as(f32, @floatFromInt(@field(rings[spot.own], name)))) > most) return false;
    }
    return turnOf(&rings[spot.last], &rings[spot.own]) < turns[level];
}

/// How far `at` is from the line between two places, m.
fn offLine(from: Vec3, to: Vec3, at: Vec3) f32 {
    const way = to.sub(from);
    const size = way.dot(way);
    const share = if (size == 0) 0 else std.math.clamp(at.sub(from).dot(way) / size, 0, 1);
    return at.sub(from.add(way.scale(share))).length();
}

/// Along the border of a sheet, which has two sheets go the same way: by where on it they are, and each toward the lower x or z.
fn thinSeam(coarser: *LooseGroundSkinCoarser, rings: []Ring, vertex_of: []const u16, level: u3) std.mem.Allocator.Error!bool {
    if (level == 0 or rings.len < 3) return false;
    const every = seam_step * @as(f32, @floatFromInt(@as(u32, 1) << level));
    var is_changed = false;
    for ([_]bool{ true, false }) |is_forward| {
        var last: usize = if (is_forward) 0 else rings.len - 1;
        for (1..rings.len - 1) |i| {
            const own = if (is_forward) i else rings.len - 1 - i;
            if (rings[own].back != 0) continue;
            const before = if (is_forward) own - 1 else own + 1;
            const after = if (is_forward) own + 1 else own - 1;
            const at = coarser.vertices[vertex_of[own]].at;
            const at_before = coarser.vertices[vertex_of[before]].at;
            const at_after = coarser.vertices[vertex_of[after]].at;
            const axis: usize = if (@abs(at[0] - at_before[0]) > 1e-4) 0 else 2;
            const is_straight = @abs(at[2 - axis] - at_before[2 - axis]) < 1e-4 and @abs(at[2 - axis] - at_after[2 - axis]) < 1e-4;
            const is_up = at[axis] > at_before[axis] and at_after[axis] > at[axis];
            const steps = (at[axis] - coarser.corner[axis / 2]) / every;
            const stays = !is_straight or !is_up or @abs(steps - @round(steps)) * every < 1e-3 or coarser.uses[vertex_of[own]] != 1;
            const apart = if (own > last) own - last else last - own;
            if (stays or apart > 100 or !try coarser.take(vertex_of[own], vertex_of[last], level)) {
                last = own;
                continue;
            }
            rings[own].back = @intCast(@as(isize, @intCast(last)) - @as(isize, @intCast(own)));
            is_changed = true;
        }
    }
    return is_changed;
}

fn thinInside(coarser: *LooseGroundSkinCoarser, level: u3, onto_border: bool) std.mem.Allocator.Error!bool {
    const most = spacings_inside[level];
    var is_changed = false;
    var near: std.ArrayList(Neighbour) = .empty;
    for (0..coarser.vertices.len) |i| {
        const own: u16 = @intCast(i);
        if (coarser.uses[own] != 0 or coarser.is_held[own] or coarser.around[own].items.len == 0) continue;
        near.clearRetainingCapacity();
        const at = coarser.placeOf(own);
        for (coarser.around[own].items) |number| for (coarser.triangles.items[number]) |corner| {
            if (corner == own or (coarser.is_border[corner] and !onto_border)) continue;
            const known = for (near.items) |other| {
                if (other.vertex == corner) break true;
            } else false;
            const away = coarser.placeOf(corner).sub(at).length();
            if (known or away > most) continue;
            // It gets thin toward an edge, which would then begin farther in.
            try near.append(coarser.arena, .{ .vertex = corner, .away = if (coarser.uses[corner] == 0) away else away + most });
        };
        std.mem.sortUnstable(Neighbour, near.items, {}, Neighbour.isBefore);
        for (near.items) |other| if (try coarser.take(own, other.vertex, level)) {
            is_changed = true;
            break;
        };
    }
    return is_changed;
}

const Neighbour = struct {
    vertex: u16,
    away: f32,

    fn isBefore(_: void, a: Neighbour, b: Neighbour) bool {
        return if (a.away != b.away) a.away < b.away else a.vertex < b.vertex;
    }
};

/// Takes a vertex away, onto a neighbour, unless that would fold the mesh or pinch it, or move the floor too far.
fn take(coarser: *LooseGroundSkinCoarser, own: u16, onto: u16, level: u3) std.mem.Allocator.Error!bool {
    if (own == onto or coarser.is_held[own]) return false;
    const at = coarser.placeOf(own);
    const is_inside = coarser.uses[own] == 0;
    var shared: u32 = 0;
    for (coarser.around[own].items) |number| {
        var corners = coarser.triangles.items[number];
        if (std.mem.indexOfScalar(u16, &corners, onto) != null) {
            shared += 1;
            continue;
        }
        for (&corners) |*corner| if (corner.* == own) {
            corner.* = onto;
        };
        var places: [3]Vec3 = undefined;
        for (&places, corners) |*place, corner| place.* = coarser.placeOf(corner);
        if (twiceSeen(places[0], places[1], places[2]) < twice_least) return false;
        if (is_inside and offFace(places, at) > off_share * spacings[level]) return false;
    }
    if (shared != @as(u32, if (is_inside) 2 else 1)) return false;
    // Two that have more neighbours in common than those beside their line would leave the mesh on itself.
    var common: u32 = 0;
    for (coarser.around[own].items, 0..) |number, i| for (coarser.triangles.items[number]) |corner| {
        if (corner == own or corner == onto) continue;
        const known = for (coarser.around[own].items[0..i]) |earlier| {
            if (std.mem.indexOfScalar(u16, &coarser.triangles.items[earlier], corner) != null) break true;
        } else false;
        if (!known and coarser.areNeighbours(corner, onto)) common += 1;
    };
    if (common != shared) return false;

    for (coarser.around[own].items) |number| {
        const corners = &coarser.triangles.items[number];
        if (std.mem.indexOfScalar(u16, corners, onto) != null) {
            for (corners) |corner| if (corner != own) {
                const list = &coarser.around[corner];
                _ = list.swapRemove(std.mem.indexOfScalar(u32, list.items, number).?);
            };
            corners.* = @splat(0);
            continue;
        }
        for (corners) |*corner| if (corner.* == own) {
            corner.* = onto;
        };
        try coarser.around[onto].append(coarser.arena, number);
    }
    coarser.around[own].clearRetainingCapacity();
    coarser.is_held[onto] = true;
    coarser.vertices[own].of.leaves = level;
    coarser.vertices[own].onto = onto;
    return true;
}

fn areNeighbours(coarser: *const LooseGroundSkinCoarser, a: u16, b: u16) bool {
    for (coarser.around[a].items) |number| if (std.mem.indexOfScalar(u16, &coarser.triangles.items[number], b) != null) return true;
    return false;
}

/// Twice how large a triangle is from above, m^2; above 0 for one that faces up.
fn twiceSeen(a: Vec3, b: Vec3, c: Vec3) f32 {
    return (b.z - a.z) * (c.x - a.x) - (b.x - a.x) * (c.z - a.z);
}

/// How much higher or lower than `at` a triangle is there, m; 0 where it is not over or under it.
fn offFace(places: [3]Vec3, at: Vec3) f32 {
    var height: f32 = 0;
    const whole = twiceSeen(places[0], places[1], places[2]);
    for (0..3) |i| {
        const share = twiceSeen(places[(i + 1) % 3], places[(i + 2) % 3], at) / whole;
        if (share < 0) return 0;
        height += share * places[i].y;
    }
    return @abs(height - at.y);
}

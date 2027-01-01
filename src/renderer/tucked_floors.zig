//! Where a floor goes a little way under the edge of another that it goes on into farther on, as a roof does under the
//! eave of the next one, their common outline crosses itself as seen from above, and nothing could be filled up to it.
//! What is tucked under there is hidden, so the lower floor ends right below that edge instead.

const std = @import("std");
const core = @import("core");
const LooseGroundSkinMaker = @import("LooseGroundSkinMaker.zig");

const Vec3 = core.math.Vec3;
const Line = LooseGroundSkinMaker.Line;

/// Floors nearer to each other in height than this go on into each other, and none is under the other that is farther
/// than `under_most` below it, m.
const joined_most = 0.07;
const under_most = 2.5;
/// No more than this is tucked under, m: more may be seen, and is a floor of its own.
const tucked_most = 0.45;
/// So far beside an edge, and in from its end, the floor below is looked for, m.
const beside = 0.02;
const in_most = 0.01;
/// How long the pieces are that the new edge of the lower floor is made of at most, m.
const piece_most = 0.1;
/// More than this a floor behind a wall is not told to be higher, m.
const over_most = 0.6;
/// Shorter lines than this are none, m.
const length_least = 1e-4;
/// Nearer to its end than this a line does not go on under an edge, m.
const ends_most = 0.002;
/// The most places of one outline that are changed.
const places_most = 64;

/// One line that crosses another, each so much of the way along.
const Crossing = struct { low: usize, low_share: f32, high: usize, high_share: f32 };

/// `round`, or the same with nothing tucked under. In the arena of `maker`, which has all floors already.
pub fn cutOff(maker: *const LooseGroundSkinMaker, round: []const Line) std.mem.Allocator.Error![]const Line {
    var lines = round;
    for (0..places_most) |_| lines = try cutOne(maker, lines) orelse return lines;
    return lines;
}

/// The first place that can be changed, changed; null if there is none.
fn cutOne(maker: *const LooseGroundSkinMaker, lines: []const Line) std.mem.Allocator.Error!?[]const Line {
    const order = try maker.arena.alloc(u32, lines.len);
    for (order, 0..) |*number, i| number.* = @intCast(i);
    std.mem.sortUnstable(u32, order, lines, startsBefore);
    for (order, 1..) |number, next| {
        const line = &lines[number];
        const end = @max(line.from.x, line.to.x);
        for (order[next..]) |other| {
            if (@min(lines[other].from.x, lines[other].to.x) > end) break;
            const crossing = crossingOf(lines, number, other) orelse continue;
            if (try cutAt(maker, lines, crossing)) |changed| return changed;
        }
    }
    return null;
}

fn startsBefore(lines: []const Line, a: u32, b: u32) bool {
    return @min(lines[a].from.x, lines[a].to.x) < @min(lines[b].from.x, lines[b].to.x);
}

/// Where two lines cross as seen from above, one of them under the other.
fn crossingOf(lines: []const Line, a: usize, b: usize) ?Crossing {
    const from = lines[a].from;
    const way = lines[a].to.sub(from);
    const other = lines[b].to.sub(lines[b].from);
    const turn = way.x * other.z - way.z * other.x;
    if (@abs(turn) < 1e-9) return null;
    const to = lines[b].from.sub(from);
    const share = (to.x * other.z - to.z * other.x) / turn;
    const other_share = (to.x * way.z - to.z * way.x) / turn;
    if (share < 0 or share > 1 or other_share < 0 or other_share > 1) return null;
    const higher = from.y + way.y * share - lines[b].from.y - other.y * other_share;
    if (@abs(higher) < joined_most or @abs(higher) > under_most) return null;
    const crossing: Crossing = if (higher > 0)
        .{ .low = b, .low_share = other_share, .high = a, .high_share = share }
    else
        .{ .low = a, .low_share = share, .high = b, .high_share = other_share };
    // One that ends there was cut off already.
    const length = lines[crossing.low].length();
    return if (@min(crossing.low_share, 1 - crossing.low_share) * length < ends_most) null else crossing;
}

/// Has the lower floor at a crossing end below the edge of the higher one, from there to where they go on into each
/// other. Null if they do not, or if more is under there than may be left out.
fn cutAt(maker: *const LooseGroundSkinMaker, lines: []const Line, crossing: Crossing) std.mem.Allocator.Error!?[]const Line {
    const arena = maker.arena;
    const count = lines.len;
    const low = &lines[crossing.low];
    const high = &lines[crossing.high];
    const out = low.out();
    const way = high.to.sub(high.from);
    // The edge above goes on over the lower floor one way, and past its end the other way.
    const is_onward = way.x * out[0] + way.z * out[1] < 0;
    var edge: std.ArrayList(Vec3) = .empty;
    try edge.append(arena, pointAt(high, crossing.high_share));
    var last = crossing.high;
    const is_joined = while (last != crossing.low) {
        const line = &lines[last];
        try edge.append(arena, if (is_onward) line.to else line.from);
        if (isJoinedAtEnd(maker, line, is_onward)) break true;
        last = if (is_onward) (last + 1) % count else (last + count - 1) % count;
    } else false;
    if (!is_joined) return null;
    // What is left out of the lower one's outline, all near the edge above.
    var left_out = if (is_onward) (last + 1) % count else (crossing.low + 1) % count;
    const left_out_end = if (is_onward) crossing.low else last;
    while (left_out != left_out_end) : (left_out = (left_out + 1) % count) {
        if (awayFrom(edge.items, lines[left_out].from) > tucked_most) return null;
        if (awayFrom(edge.items, lines[left_out].to) > tucked_most) return null;
    }

    const at = pointAt(low, crossing.low_share);
    const below = try floorBelow(maker, edge.items, at, is_onward);
    var changed: std.ArrayList(Line) = .empty;
    var rest = low.*;
    if (is_onward) {
        rest.from = at;
        rest.size[0] = low.sizeAt(crossing.low_share);
        if (rest.length() > length_least) try changed.append(arena, rest);
        var number = (crossing.low + 1) % count;
        while (number != (last + 1) % count) : (number = (number + 1) % count) try changed.append(arena, lines[number]);
        try changed.appendSlice(arena, below);
    } else {
        rest.to = at;
        rest.size[1] = low.sizeAt(crossing.low_share);
        if (rest.length() > length_least) try changed.append(arena, rest);
        try changed.appendSlice(arena, below);
        var number = last;
        while (number != crossing.low) : (number = (number + 1) % count) try changed.append(arena, lines[number]);
    }
    return changed.items;
}

fn pointAt(line: *const Line, share: f32) Vec3 {
    return line.from.add(line.to.sub(line.from).scale(share));
}

/// Whether the floor right past a line, near its end or its start, is as high.
fn isJoinedAtEnd(maker: *const LooseGroundSkinMaker, line: *const Line, at_end: bool) bool {
    const in = @min(in_most / line.length(), 0.5);
    const spot = pointAt(line, if (at_end) 1 - in else in);
    const out = line.out();
    return maker.floors.heightAt(maker.floors.context, .{ spot.x + out[0] * beside, spot.z + out[1] * beside }, spot.y, joined_most) != null;
}

/// How far a point is from a row of lines, as seen from above, m.
fn awayFrom(edge: []const Vec3, at: Vec3) f32 {
    var nearest: f32 = std.math.inf(f32);
    for (edge[0 .. edge.len - 1], edge[1..]) |from, to| {
        const way = [2]f32{ to.x - from.x, to.z - from.z };
        const off = [2]f32{ at.x - from.x, at.z - from.z };
        const share = std.math.clamp((off[0] * way[0] + off[1] * way[1]) / @max(way[0] * way[0] + way[1] * way[1], 1e-12), 0, 1);
        nearest = @min(nearest, std.math.hypot(off[0] - way[0] * share, off[1] - way[1] * share));
    }
    return nearest;
}

/// The lines along `edge`, on the floor under it, which is at `at` where `edge` starts and as high as it where that ends.
/// They go from its end to its start if `is_back`, as the outline of that floor does.
fn floorBelow(maker: *const LooseGroundSkinMaker, edge: []const Vec3, at: Vec3, is_back: bool) std.mem.Allocator.Error![]const Line {
    const arena = maker.arena;
    var lines: std.ArrayList(Line) = .empty;
    var i = edge.len - 1;
    var before = edge[i];
    while (i > 0) : (i -= 1) {
        const way = edge[i - 1].sub(edge[i]);
        const length = std.math.hypot(way.x, way.z);
        if (length < length_least) continue;
        // To the side of the lower floor, which the edge above ends toward.
        const side = [2]f32{ way.z / length * beside, -way.x / length * beside };
        const out = if (is_back) side else [2]f32{ -side[0], -side[1] };
        const pieces = @max(@ceil(length / piece_most), 1);
        var piece: f32 = 1;
        while (piece <= pieces) : (piece += 1) {
            const over = edge[i].add(way.scale(piece / pieces));
            var point = over;
            point.y = maker.follow(.{ .x = before.x + out[0], .y = before.y, .z = before.z + out[1] }, .{ over.x + out[0], over.z + out[1] });
            const was_over = edge[i].y + way.y * (piece - 1) / pieces - before.y;
            const sizes = [2]f32{ std.math.clamp(was_over, 0, over_most), std.math.clamp(over.y - point.y, 0, over_most) };
            try lines.append(arena, if (is_back)
                .{ .from = before, .to = point, .past = .wall, .size = sizes }
            else
                .{ .from = point, .to = before, .past = .wall, .size = .{ sizes[1], sizes[0] } });
            before = point;
        }
    }
    if (lines.items.len == 0) return lines.items;
    const last = &lines.items[lines.items.len - 1];
    if (is_back) last.to = at else last.from = at;
    if (!is_back) std.mem.reverse(Line, lines.items);
    return lines.items;
}

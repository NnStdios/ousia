//! Rebuilds the heights a normal map was made from, and how high they stand
//! around each point: the horizons materials shadow themselves with (see
//! `core.material_format.Horizons`).

const std = @import("std");
const core = @import("core");
const texture_import = @import("texture_import.zig");
const Pixels = texture_import.Pixels;
const Wrap = core.material_format.Wrap;

/// Directions, 45 deg apart, from +U toward up the image.
const direction_count = 8;
/// Horizons are this much smaller per side than their normal map.
const shrink_factor = 4;
/// But no smaller than this, unless the normal map is.
const size_min = 128;
/// Below this a normal's Z would make a cliff of one bad texel.
const normal_z_min = 0.05;
/// The largest image heights are first solved for, per side.
const coarsest_size = 4;
/// Rounds of weighted Jacobi at each size, and how much of each is taken.
const rounds = 40;
const relaxation = 0.8;

/// One value a texel, rows top first.
pub const Field = struct {
    width: u32,
    height: u32,
    values: []f32,

    fn init(allocator: std.mem.Allocator, width: u32, height: u32) error{OutOfMemory}!Field {
        return .{ .width = width, .height = height, .values = try allocator.alloc(f32, @as(usize, width) * height) };
    }

    fn row(field: Field, y: usize) []f32 {
        return field.values[y * field.width ..][0..field.width];
    }

    /// Averaged down to `width` by `height`, each texel over the area it covers.
    fn shrunk(field: Field, allocator: std.mem.Allocator, width: u32, height: u32) error{OutOfMemory}!Field {
        const rows: Field = try .init(allocator, width, field.height);
        for (0..field.height) |y| {
            for (rows.row(y), 0..) |*value, x| value.* = Span.of(x, width, field.width).average(field.row(y), 1);
        }
        const result: Field = try .init(allocator, width, height);
        for (0..height) |y| {
            const span: Span = .of(y, height, field.height);
            for (result.row(y), 0..) |*value, x| value.* = span.average(rows.values[x..], width);
        }
        return result;
    }
};

/// The texels one of a smaller image covers, on one axis.
const Span = struct {
    begin: f64,
    end: f64,

    fn of(at: usize, size: u32, source_size: u32) Span {
        const scale = @as(f64, @floatFromInt(source_size)) / @as(f64, @floatFromInt(size));
        const begin = @as(f64, @floatFromInt(at)) * scale;
        return .{ .begin = begin, .end = @min(begin + scale, @as(f64, @floatFromInt(source_size))) };
    }

    fn average(span: Span, values: []const f32, stride: usize) f32 {
        var sum: f64 = 0;
        var i: usize = @intFromFloat(@floor(span.begin));
        while (@as(f64, @floatFromInt(i)) < span.end) : (i += 1) {
            const at: f64 = @floatFromInt(i);
            sum += values[i * stride] * (@min(span.end, at + 1) - @max(span.begin, at));
        }
        return @floatCast(sum / (span.end - span.begin));
    }
};

/// How much the surface rises per texel, to the right and down the image.
const Slopes = struct {
    right: Field,
    down: Field,

    /// Of the normal map `pixels`, its X and Y times `scale`.
    fn of(allocator: std.mem.Allocator, pixels: Pixels, scale: f32) error{OutOfMemory}!Slopes {
        const slopes: Slopes = .{
            .right = try .init(allocator, pixels.width, pixels.height),
            .down = try .init(allocator, pixels.width, pixels.height),
        };
        for (slopes.right.values, slopes.down.values, 0..) |*right, *down, i| {
            const texel = pixels.rgba[i * 4 ..][0..3];
            const z = @max(@as(f32, @floatFromInt(texel[2])) / 127.5 - 1, normal_z_min);
            right.* = -component(texel[0]) * scale / z;
            // Green points up the image, rows go down it.
            down.* = component(texel[1]) * scale / z;
        }
        return slopes;
    }

    /// A byte holds no exact 0, so either next to it is.
    fn component(byte: u8) f32 {
        return if (byte == 127 or byte == 128) 0 else @as(f32, @floatFromInt(byte)) / 127.5 - 1;
    }
};

/// The heights whose slopes come closest to those of the normal map `pixels`,
/// its X and Y times `scale`: in its texels, around no particular level.
/// Allocates more than the result, so give it an arena.
pub fn heights(arena: std.mem.Allocator, pixels: Pixels, scale: f32, wrap_u: Wrap, wrap_v: Wrap) error{OutOfMemory}!Field {
    const slopes: Slopes = try .of(arena, pixels, scale);
    var level = std.math.log2_int(u32, @max(pixels.width, pixels.height));
    level -|= std.math.log2_int(u32, coarsest_size);
    var solved: ?Field = null;
    while (true) : (level -= 1) {
        const width = @max(1, pixels.width >> level);
        const height = @max(1, pixels.height >> level);
        const equations: Equations = try .of(arena, if (level == 0) slopes else .{
            .right = try slopes.right.shrunk(arena, width, height),
            .down = try slopes.down.shrunk(arena, width, height),
        }, pixels, wrap_u, wrap_v);
        const start: Field = try .init(arena, width, height);
        if (solved) |coarser| enlarge(start, coarser, wrap_u, wrap_v) else @memset(start.values, 0);
        solved = try equations.solve(arena, start);
        if (level == 0) return solved.?;
    }
}

/// `coarser` at the size of `to`, blended between its texels.
fn enlarge(to: Field, coarser: Field, wrap_u: Wrap, wrap_v: Wrap) void {
    const step_x = @as(f32, @floatFromInt(coarser.width)) / @as(f32, @floatFromInt(to.width));
    const step_y = @as(f32, @floatFromInt(coarser.height)) / @as(f32, @floatFromInt(to.height));
    for (0..to.height) |y| {
        const from_y = (@as(f32, @floatFromInt(y)) + 0.5) * step_y - 0.5;
        for (to.row(y), 0..) |*value, x| {
            value.* = sample(coarser, (@as(f32, @floatFromInt(x)) + 0.5) * step_x - 0.5, from_y, wrap_u, wrap_v);
        }
    }
}

/// `field` between its texels, whose centres are at whole numbers. Past an
/// edge that does not repeat it goes on as steeply as it got there.
fn sample(field: Field, x: f32, y: f32, wrap_u: Wrap, wrap_v: Wrap) f32 {
    const across: Pair = .of(x, field.width, wrap_u);
    const along: Pair = .of(y, field.height, wrap_v);
    const upper = field.row(along.first);
    const lower = field.row(along.second);
    return std.math.lerp(
        std.math.lerp(upper[across.first], upper[across.second], across.share),
        std.math.lerp(lower[across.first], lower[across.second], across.share),
        along.share,
    );
}

/// The two texels around a point, on one axis.
const Pair = struct {
    first: usize,
    second: usize,
    /// Of `second`; below 0 or above 1 past an edge that does not repeat.
    share: f32,

    fn of(at: f32, size: u32, wrap: Wrap) Pair {
        const floor: i32 = @intFromFloat(@floor(at));
        const last: i32 = @as(i32, @intCast(size)) - 1;
        if (wrap == .repeat) return .{ .first = @intCast(@mod(floor, last + 1)), .second = @intCast(@mod(floor + 1, last + 1)), .share = at - @floor(at) };
        const first = std.math.clamp(floor, 0, @max(last - 1, 0));
        return .{ .first = @intCast(first), .second = @intCast(@min(first + 1, last)), .share = at - @as(f32, @floatFromInt(first)) };
    }
};

/// Says of each texel's height that it is the average of its four neighbours'
/// and `offset`, which is what least squares asks of heights with given slopes.
const Equations = struct {
    offset: Field,
    wrap_u: Wrap,
    wrap_v: Wrap,

    /// `slopes` may be smaller than the image `full` they are of, whose texels heights are in.
    fn of(allocator: std.mem.Allocator, slopes: Slopes, full: Pixels, wrap_u: Wrap, wrap_v: Wrap) error{OutOfMemory}!Equations {
        const width = slopes.right.width;
        const height = slopes.right.height;
        const cell = cellSize(full.width, full.height, width, height);
        const offset: Field = try .init(allocator, width, height);
        for (0..height) |y| {
            const right = slopes.right.row(y);
            const down = slopes.down.row(y);
            const above = neighbour(y, -1, height, wrap_v);
            const below = neighbour(y, 1, height, wrap_v);
            for (offset.row(y), 0..) |*value, x| {
                // Over an edge that does not repeat there is no slope.
                var sum: f32 = 0;
                if (neighbour(x, -1, width, wrap_u)) |other| sum += (right[other] + right[x]) * cell[0];
                if (neighbour(x, 1, width, wrap_u)) |other| sum -= (right[other] + right[x]) * cell[0];
                if (above) |other| sum += (slopes.down.row(other)[x] + down[x]) * cell[1];
                if (below) |other| sum -= (slopes.down.row(other)[x] + down[x]) * cell[1];
                // A step's slope is the average of its two ends'.
                value.* = sum / 2 / 4;
            }
        }
        return .{ .offset = offset, .wrap_u = wrap_u, .wrap_v = wrap_v };
    }

    /// Improves `start`, which it overwrites.
    fn solve(equations: Equations, allocator: std.mem.Allocator, start: Field) error{OutOfMemory}!Field {
        var current = start;
        var next: Field = try .init(allocator, start.width, start.height);
        for (0..rounds) |_| {
            for (0..start.height) |y| {
                const above = current.row(neighbour(y, -1, start.height, equations.wrap_v) orelse y);
                const below = current.row(neighbour(y, 1, start.height, equations.wrap_v) orelse y);
                equations.relaxRow(next.row(y), current.row(y), above, below, equations.offset.row(y));
            }
            std.mem.swap(Field, &current, &next);
        }
        return current;
    }

    fn relaxRow(equations: Equations, to: []f32, own: []const f32, above: []const f32, below: []const f32, offset: []const f32) void {
        const last = own.len - 1;
        for ([_]usize{ 0, last }) |x| {
            const left = neighbour(x, -1, @intCast(own.len), equations.wrap_u) orelse x;
            const right = neighbour(x, 1, @intCast(own.len), equations.wrap_u) orelse x;
            to[x] = relaxed(own[x], own[left], own[right], above[x], below[x], offset[x]);
        }
        if (own.len < 3) return;
        for (to[1..last], own[1..last], own[0 .. last - 1], own[2..], above[1..last], below[1..last], offset[1..last]) |*value, h, left, right, up, down, o| {
            value.* = relaxed(h, left, right, up, down, o);
        }
    }

    fn relaxed(own: f32, left: f32, right: f32, above: f32, below: f32, offset: f32) f32 {
        return own + relaxation * ((left + right + above + below) / 4 + offset - own);
    }
};

/// The texel `step` from `at`, or null past an edge that does not repeat.
fn neighbour(at: usize, step: i32, size: u32, wrap: Wrap) ?usize {
    const to = @as(i32, @intCast(at)) + step;
    if (to >= 0 and to < size) return @intCast(to);
    return if (wrap == .repeat) @intCast(@mod(to, @as(i32, @intCast(size)))) else null;
}

/// How many texels of a `full` image one of a smaller image spans, right and down.
fn cellSize(full_width: u32, full_height: u32, width: u32, height: u32) [2]f32 {
    return .{
        @as(f32, @floatFromInt(full_width)) / @as(f32, @floatFromInt(width)),
        @as(f32, @floatFromInt(full_height)) / @as(f32, @floatFromInt(height)),
    };
}

/// Which directions an image of horizons holds, in its red, green, blue, and alpha.
pub const Directions = enum {
    /// 0, 90, 180, and 270 deg.
    even,
    /// 45, 135, 225, and 315 deg.
    odd,
};

/// The horizons of the normal map `pixels`, its X and Y times `scale`,
/// smaller than it by `shrink_factor` per side. The result is allocated with `allocator`.
pub fn horizons(allocator: std.mem.Allocator, pixels: Pixels, scale: f32, wrap_u: Wrap, wrap_v: Wrap, directions: Directions) error{OutOfMemory}!Pixels {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full = try heights(arena, pixels, scale, wrap_u, wrap_v);
    const factor = shrinkOf(pixels.width, pixels.height);
    const relief: Relief = .{
        .heights = try full.shrunk(arena, @max(1, pixels.width / factor), @max(1, pixels.height / factor)),
        .full_width = pixels.width,
        .full_height = pixels.height,
        .wrap_u = wrap_u,
        .wrap_v = wrap_v,
    };
    return relief.pack(allocator, directions);
}

/// The same for both sides, so texels keep their shape.
fn shrinkOf(width: u32, height: u32) u32 {
    var factor: u32 = shrink_factor;
    while (factor > 1 and @min(width, height) / factor < size_min) factor /= 2;
    return factor;
}

/// Heights to look out over, in texels of the full image they were shrunk from.
const Relief = struct {
    heights: Field,
    full_width: u32,
    full_height: u32,
    wrap_u: Wrap,
    wrap_v: Wrap,

    fn pack(relief: Relief, allocator: std.mem.Allocator, directions: Directions) error{OutOfMemory}!Pixels {
        const field = relief.heights;
        const rgba = try allocator.alloc(u8, field.values.len * 4);
        const first: usize = if (directions == .odd) 1 else 0;
        for (0..4) |lane| {
            const walk: Walk = .toward(relief, first + lane * 2);
            for (0..field.height) |y| {
                for (0..field.width) |x| {
                    const tangent = walk.steepest(relief, x, y);
                    const sine = tangent / @sqrt(1 + tangent * tangent);
                    rgba[(y * field.width + x) * 4 + lane] = @intFromFloat(@round(sine * 255));
                }
            }
        }
        return .{ .width = field.width, .height = field.height, .rgba = rgba };
    }
};

/// Steps over a relief in one direction.
const Walk = struct {
    /// One step, in the heights' texels.
    step: [2]f32,
    /// Its length, in the full image's.
    length: f32,
    highest: f32,
    /// Enough to cross half the image.
    count: u32,

    fn toward(relief: Relief, direction: usize) Walk {
        const cell = cellSize(relief.full_width, relief.full_height, relief.heights.width, relief.heights.height);
        const angle = @as(f32, @floatFromInt(direction)) * (2 * std.math.pi / @as(f32, direction_count));
        const length = @min(cell[0], cell[1]);
        return .{
            // Angles go up the image, rows down it.
            .step = .{ @cos(angle) * length / cell[0], -@sin(angle) * length / cell[1] },
            .length = length,
            .highest = std.mem.max(f32, relief.heights.values),
            .count = @max(relief.heights.width, relief.heights.height) / 2,
        };
    }

    /// The tangent of the highest thing seen from texel (`x`, `y`), at least 0.
    fn steepest(walk: Walk, relief: Relief, x: usize, y: usize) f32 {
        const field = relief.heights;
        const own = field.row(y)[x];
        const right: f32 = @floatFromInt(field.width - 1);
        const bottom: f32 = @floatFromInt(field.height - 1);
        var best: f32 = 0;
        for (1..walk.count + 1) |i| {
            const steps: f32 = @floatFromInt(i);
            const distance = steps * walk.length;
            // Nothing farther can stand higher than this.
            if (walk.highest - own <= best * distance) break;
            const at_x = @as(f32, @floatFromInt(x)) + walk.step[0] * steps;
            const at_y = @as(f32, @floatFromInt(y)) + walk.step[1] * steps;
            // Of what is past an edge that does not repeat, nothing is known.
            if (relief.wrap_u != .repeat and (at_x < 0 or at_x > right)) break;
            if (relief.wrap_v != .repeat and (at_y < 0 or at_y > bottom)) break;
            best = @max(best, (sample(field, at_x, at_y, relief.wrap_u, relief.wrap_v) - own) / distance);
        }
        return best;
    }
};

const testing = std.testing;

/// A normal map of the heights `heightAt(x, y)` gives, texels wide and high
/// with rows going down, by the slopes between each texel's neighbours.
fn testMap(allocator: std.mem.Allocator, width: u32, height: u32, comptime heightAt: fn (x: f32, y: f32) f32) !Pixels {
    const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |row| {
        for (0..width) |column| {
            const x: f32 = @floatFromInt(column);
            const y: f32 = @floatFromInt(row);
            const right = (heightAt(x + 0.5, y) - heightAt(x - 0.5, y));
            const up = (heightAt(x, y - 0.5) - heightAt(x, y + 0.5));
            const length = @sqrt(right * right + up * up + 1);
            for (rgba[(row * width + column) * 4 ..][0..4], [_]f32{ -right / length, -up / length, 1 / length, 1 }) |*byte, value| {
                byte.* = @intFromFloat(@round((value + 1) * 127.5));
            }
        }
    }
    return .{ .width = width, .height = height, .rgba = rgba };
}

/// A round bump 8 texels high around (`at_x`, `at_y`), falling to 0 within 24.
fn bump(x: f32, y: f32, at_x: f32, at_y: f32) f32 {
    const distance = @sqrt((x - at_x) * (x - at_x) + (y - at_y) * (y - at_y));
    return if (distance >= 24) 0 else 4 + 4 * @cos(distance / 24 * std.math.pi);
}

/// The horizon of `made` at texel (`x`, `y`) in its channel `lane`, 0 to 1.
fn horizonAt(made: Pixels, x: usize, y: usize, lane: usize) f32 {
    return @as(f32, @floatFromInt(made.rgba[(y * made.width + x) * 4 + lane])) / 255;
}

test "a bump's normal map gives its heights back" {
    const shape = struct {
        fn middle(x: f32, y: f32) f32 {
            return bump(x, y, 50, 40);
        }
        /// Over the left and right edges of an image 128 wide.
        fn edge(x: f32, y: f32) f32 {
            return bump(x, y, 0, 40) + bump(x, y, 128, 40);
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{ shape.middle, shape.edge }, .{ 50, 0 }) |heightAt, peak_x| {
        const map = try testMap(arena, 128, 96, heightAt);
        for ([_]Wrap{ .repeat, .clamp, .mirror }) |wrap| {
            const solved = try heights(arena, map, 1, wrap, wrap);
            // Only differences mean anything.
            const base = solved.row(90)[64] - heightAt(64, 90);
            for (0..map.height) |y| {
                for (solved.row(y), 0..) |value, x| {
                    try testing.expectApproxEqAbs(heightAt(@floatFromInt(x), @floatFromInt(y)), value - base, 8 * 0.05);
                }
            }
            try testing.expect(solved.row(40)[peak_x] - base > 7.6);
        }
    }
}

test "a flat normal map has no horizon anywhere" {
    var rgba: [64 * 64 * 4]u8 = undefined;
    for (0..64 * 64) |i| rgba[i * 4 ..][0..4].* = if (i % 3 == 0) .{ 128, 127, 255, 255 } else .{ 127, 128, 255, 255 };
    for ([_]Wrap{ .repeat, .clamp }) |wrap| {
        const made = try horizons(testing.allocator, .{ .width = 64, .height = 64, .rgba = &rgba }, 1, wrap, wrap, .even);
        defer testing.allocator.free(made.rgba);
        for (made.rgba) |byte| try testing.expectEqual(0, byte);
    }
}

test "a ridge stands over what is beside it, on the side it is on" {
    const shape = struct {
        /// Along V, at x = 64.
        fn ridge(x: f32, y: f32) f32 {
            return bump(x, y, 64, y);
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const map = try testMap(arena, 128, 128, shape.ridge);
    const even = try horizons(arena, map, 1, .clamp, .clamp, .even);
    const odd = try horizons(arena, map, 1, .clamp, .clamp, .odd);
    for ([_]usize{ 10, 64, 120 }) |y| {
        // To its left +U looks at it, to its right -U does.
        try testing.expect(horizonAt(even, 44, y, 0) > 0.25 and horizonAt(even, 44, y, 2) < 0.02);
        try testing.expect(horizonAt(even, 84, y, 2) > 0.25 and horizonAt(even, 84, y, 0) < 0.02);
        for ([_]usize{ 20, 44, 64, 84 }) |x| {
            try testing.expect(horizonAt(even, x, y, 1) < 0.02 and horizonAt(even, x, y, 3) < 0.02);
        }
    }
    // 45 and 315 deg look toward it from the left, 135 and 225 away.
    try testing.expect(horizonAt(odd, 44, 64, 0) > 0.15 and horizonAt(odd, 44, 64, 3) > 0.15);
    try testing.expect(horizonAt(odd, 44, 64, 1) < 0.02 and horizonAt(odd, 44, 64, 2) < 0.02);
}

test "a bump high in the image stands over what is under it" {
    const shape = struct {
        fn high(x: f32, y: f32) f32 {
            return bump(x, y, 64, 30);
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const even = try horizons(arena, try testMap(arena, 128, 128, shape.high), 1, .clamp, .clamp, .even);
    try testing.expect(horizonAt(even, 64, 50, 1) > 0.25);
    try testing.expect(horizonAt(even, 64, 50, 3) < 0.02);
    try testing.expect(horizonAt(even, 64, 10, 3) > 0.25);
    try testing.expect(horizonAt(even, 64, 10, 1) < 0.02);
}

test "a slope's horizon does not change with the size it is kept at" {
    const shape = struct {
        fn rising(x: f32, _: f32) f32 {
            return x;
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]u32{ 64, 512 }, [_]u32{ 64, 128 }) |size, kept| {
        const made = try horizons(arena, try testMap(arena, size, size, shape.rising), 1, .clamp, .clamp, .even);
        try testing.expectEqual(kept, made.width);
        try testing.expectApproxEqAbs(@sqrt(0.5), horizonAt(made, kept / 2, kept / 2, 0), 0.01);
        try testing.expectEqual(0, horizonAt(made, kept / 2, kept / 2, 2));
    }
}

test "a normal map's scale makes its relief as much higher" {
    const shape = struct {
        fn rising(x: f32, _: f32) f32 {
            return x / 4;
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const made = try horizons(arena, try testMap(arena, 64, 64, shape.rising), 4, .clamp, .clamp, .even);
    try testing.expectApproxEqAbs(@sqrt(0.5), horizonAt(made, 32, 32, 0), 0.01);
}

test "a ridge by the edge shades across it only where the image repeats" {
    const shape = struct {
        fn ridge(x: f32, y: f32) f32 {
            return bump(x, y, 26, y);
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const map = try testMap(arena, 128, 128, shape.ridge);
    const across = try horizons(arena, map, 1, .repeat, .clamp, .even);
    const clamped = try horizons(arena, map, 1, .clamp, .repeat, .even);
    // Seen from 6 texels before the right edge, its top 32 away.
    try testing.expectApproxEqAbs(8.0 / 32.0, horizonAt(across, 122, 64, 0), 0.03);
    try testing.expect(horizonAt(clamped, 122, 64, 0) < 0.02);
}

test "images of any size have horizons" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shape = struct {
        fn waves(x: f32, y: f32) f32 {
            return @sin(x * 0.7) + @cos(y * 0.9);
        }
    };
    for ([_][4]u32{ .{ 1, 1, 1, 1 }, .{ 1, 7, 1, 7 }, .{ 2, 3, 2, 3 }, .{ 37, 20, 37, 20 }, .{ 601, 1023, 150, 255 }, .{ 515, 300, 257, 150 } }) |size| {
        const map = try testMap(arena, size[0], size[1], shape.waves);
        for ([_]Wrap{ .repeat, .clamp, .mirror }) |wrap| {
            const made = try horizons(arena, map, 1, wrap, wrap, .odd);
            try testing.expectEqual([2]u32{ size[2], size[3] }, [2]u32{ made.width, made.height });
        }
    }
}

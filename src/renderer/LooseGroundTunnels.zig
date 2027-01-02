//! Which of a `LooseGround`'s tunnels are near each place of it, and the
//! stretches of their walls that are drawn, by the sheet each lies over.

const std = @import("std");
const core = @import("core");
const LooseGround = @import("LooseGround.zig");
const Frustum = @import("Frustum.zig");

const Tunnel = LooseGround.Tunnel;

/// Free with `deinit`. Main thread only.
pub const LooseGroundTunnels = @This();

/// Side of the squares they are looked up by, m, and by how many numbers. Must match `tunnel_cell` and `tunnel_buckets` in
/// `shaders/loose_ground.slang`.
const cell = 0.25;
pub const bucket_count = 1024;
/// How uneven a wall is at most, m. Must match `tunnel_torn` there.
const torn = 0.011;
/// The longest stretch drawn as one, m, for its rings to be near enough to each other.
const piece_most = 0.5;
/// From this far off, m, a wall is even, and is drawn with few corners. Must match the second of `tunnel_smooth` there.
const far_from = 10;
/// How many times as far off as it is wide a tunnel is no more seen.
const seen_most = 2500;
/// How far past the edge of a floor what lies on it may hang, m, with some to spare.
const lip_past = LooseGround.skin_wraps_most + 0.03;
/// How far past a tunnel one can see into the ground through it, m. No less than `skin_through` in `shaders/world_pass.slang`
/// and what is near one there.
const seen_past = 0.45;
/// How much higher than usual ground is piled up at most.
const rise_most = LooseGround.share_most;

/// A stretch of a tunnel over one sheet, m from its start on. Must match `LooseTunnelPiece` there.
pub const Piece = extern struct {
    tunnel: u32,
    sheet: u32,
    start: f32,
    end: f32,
};

/// Of the pieces, those that are seen: near ones first in `all`, which is the caller's.
pub const Seen = struct { all: []Piece, near: u32 };

/// Picks what `frustum` may see from `eye` into `into`, as long as `pieces`.
pub fn select(found: *const LooseGroundTunnels, frustum: Frustum, eye: core.math.Vec3, into: []Piece) Seen {
    var near: usize = 0;
    var far: usize = into.len;
    for (found.pieces.items) |piece| {
        const tunnel = &found.tunnels.items[piece.tunnel];
        const from: core.math.Vec3 = .{ .x = tunnel.from[0], .y = tunnel.from[1], .z = tunnel.from[2] };
        const way = (core.math.Vec3{ .x = tunnel.to[0], .y = tunnel.to[1], .z = tunnel.to[2] }).sub(from).normalized();
        const middle = from.add(way.scale((piece.start + piece.end) / 2));
        const reach = (piece.end - piece.start) / 2 + tunnel.half_width + torn;
        const away = middle.sub(eye).length() - reach;
        if (away > seen_most * tunnel.half_width) continue;
        const half: core.math.Vec3 = .{ .x = reach, .y = reach, .z = reach };
        if (!frustum.intersects(.{ .min = middle.sub(half), .max = middle.add(half) })) continue;
        if (away < far_from) {
            into[near] = piece;
            near += 1;
        } else {
            far -= 1;
            into[far] = piece;
        }
    }
    std.mem.copyForwards(Piece, into[near..], into[far..]);
    return .{ .all = into[0 .. near + into.len - far], .near = @intCast(near) };
}

gpa: std.mem.Allocator,
/// As last given.
tunnels: std.ArrayList(Tunnel) = .empty,
/// How deep the ground was for `pieces`, m.
depth: f32 = 0,
pieces: std.ArrayList(Piece) = .empty,
/// Where the numbers of those near a bucket's squares start in `near`.
starts: [bucket_count + 1]u32 = @splat(0),
near: std.ArrayList(u32) = .empty,
/// Reused for `near`: a bucket in the upper half, a tunnel in the lower.
pairs: std.ArrayList(u64) = .empty,
/// By sheet, whether the inside of what lies there may be seen through a tunnel.
is_opened: std.ArrayList(bool) = .empty,
/// Of the ground, the sheets over each square of it.
sheets: std.AutoHashMapUnmanaged([2]i32, std.ArrayList(u32)) = .empty,

pub fn init(gpa: std.mem.Allocator) LooseGroundTunnels {
    return .{ .gpa = gpa };
}

pub fn deinit(found: *LooseGroundTunnels) void {
    found.forget();
    found.sheets.deinit(found.gpa);
    found.tunnels.deinit(found.gpa);
    found.pieces.deinit(found.gpa);
    found.near.deinit(found.gpa);
    found.pairs.deinit(found.gpa);
    found.is_opened.deinit(found.gpa);
}

fn forget(found: *LooseGroundTunnels) void {
    var lists = found.sheets.valueIterator();
    while (lists.next()) |list| list.deinit(found.gpa);
    found.sheets.clearRetainingCapacity();
    found.tunnels.clearRetainingCapacity();
}

/// Has them be in `ground` from now on; call for each new one.
pub fn setGround(found: *LooseGroundTunnels, ground: *const LooseGround) std.mem.Allocator.Error!void {
    found.forget();
    try found.is_opened.resize(found.gpa, ground.sheets.len);
    @memset(found.is_opened.items, false);
    for (ground.sheets, 0..) |*sheet, i| {
        const entry = try found.sheets.getOrPutValue(found.gpa, sheet.at, .empty);
        try entry.value_ptr.append(found.gpa, @intCast(i));
    }
}

/// Takes `tunnels`, in `ground` up to `depth` m deep. Cheap when none is anywhere else than before nor wider.
pub fn update(found: *LooseGroundTunnels, ground: *const LooseGround, depth: f32, tunnels: []const Tunnel) std.mem.Allocator.Error!void {
    const wanted = tunnels[0..@min(tunnels.len, LooseGround.tunnels_max)];
    const is_same = found.tunnels.items.len == wanted.len and depth <= found.depth and for (found.tunnels.items, wanted) |*before, *now| {
        if (!std.meta.eql(before.from, now.from) or !std.meta.eql(before.to, now.to) or before.is_closed != now.is_closed or before.half_width < now.half_width) break false;
    } else true;
    if (is_same) {
        // Those looked up by a wider one still hold, but it may not get wider again unseen.
        for (found.tunnels.items, wanted) |*before, *now| before.half_width = now.half_width;
        return;
    }
    // Some more, for not every centimetre that falls to have all looked for again.
    found.depth = depth + 0.1;
    found.pieces.clearRetainingCapacity();
    found.pairs.clearRetainingCapacity();
    @memset(found.is_opened.items, false);
    for (wanted, 0..) |*tunnel, i| try found.add(ground, tunnel, @intCast(i));
    std.mem.sortUnstable(u64, found.pairs.items, {}, std.sort.asc(u64));
    found.near.clearRetainingCapacity();
    var bucket: usize = 0;
    var before: ?u64 = null;
    for (found.pairs.items) |pair| {
        if (before == pair) continue;
        before = pair;
        while (bucket <= pair >> 32) : (bucket += 1) found.starts[bucket] = @intCast(found.near.items.len);
        try found.near.append(found.gpa, @truncate(pair));
    }
    while (bucket <= bucket_count) : (bucket += 1) found.starts[bucket] = @intCast(found.near.items.len);
    try found.tunnels.resize(found.gpa, wanted.len);
    @memcpy(found.tunnels.items, wanted);
}

/// Adds what is drawn of `tunnel`, the `index`th, and the places it is near.
fn add(found: *LooseGroundTunnels, ground: *const LooseGround, tunnel: *const Tunnel, index: u32) std.mem.Allocator.Error!void {
    var way: [3]f32 = undefined;
    for (&way, tunnel.from, tunnel.to) |*own, from, to| own.* = to - from;
    const length = @sqrt(way[0] * way[0] + way[1] * way[1] + way[2] * way[2]);
    if (!(length > 1e-4) or !(tunnel.half_width > 0) or !std.math.isFinite(length)) return;
    const count: usize = @intFromFloat(@ceil(@min(length / piece_most, 1000)));
    const wide = tunnel.half_width + torn;
    const size = ground.sheetSize();
    for (0..count) |i| {
        const shares = [2]f32{ @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count)), @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(count)) };
        var low: [3]f32 = undefined;
        var high: [3]f32 = undefined;
        for (&low, &high, tunnel.from, way) |*least, *most, from, own| {
            least.* = from + @min(own * shares[0], own * shares[1]) - wide;
            most.* = from + @max(own * shares[0], own * shares[1]) + wide;
        }
        var is_near = false;
        // What wraps round an edge at the side of a sheet is past that.
        var z = squareOf(low[2] - ground.origin[1] - lip_past, size);
        while (z <= squareOf(high[2] - ground.origin[1] + lip_past, size)) : (z += 1) {
            var x = squareOf(low[0] - ground.origin[0] - lip_past, size);
            while (x <= squareOf(high[0] - ground.origin[0] + lip_past, size)) : (x += 1) {
                const list = found.sheets.get(.{ x, z }) orelse continue;
                for (list.items) |sheet| {
                    const outline = &ground.outlines[sheet];
                    if (outline.is_bare or low[1] > outline.high + rise_most * found.depth or high[1] < outline.low - LooseGround.skin_wraps_most) continue;
                    is_near = true;
                    try found.pieces.append(found.gpa, .{ .tunnel = index, .sheet = sheet, .start = shares[0] * length, .end = shares[1] * length });
                }
            }
        }
        if (!is_near) continue;
        found.open(ground, low, high);
        var row = squareOf(low[2], cell);
        while (row <= squareOf(high[2], cell)) : (row += 1) {
            var column = squareOf(low[0], cell);
            while (column <= squareOf(high[0], cell)) : (column += 1) try found.pairs.append(found.gpa, @as(u64, bucketOf(column, row)) << 32 | index);
        }
    }
}

/// Marks the sheets that are seen into through a tunnel in the box from `low` to `high`.
fn open(found: *LooseGroundTunnels, ground: *const LooseGround, low: [3]f32, high: [3]f32) void {
    const size = ground.sheetSize();
    const past = lip_past + seen_past;
    var z = squareOf(low[2] - ground.origin[1] - past, size);
    while (z <= squareOf(high[2] - ground.origin[1] + past, size)) : (z += 1) {
        var x = squareOf(low[0] - ground.origin[0] - past, size);
        while (x <= squareOf(high[0] - ground.origin[0] + past, size)) : (x += 1) {
            const list = found.sheets.get(.{ x, z }) orelse continue;
            for (list.items) |sheet| {
                const outline = &ground.outlines[sheet];
                if (low[1] <= outline.high + rise_most * found.depth + seen_past and high[1] >= outline.low - past) found.is_opened.items[sheet] = true;
            }
        }
    }
}

fn squareOf(at: f32, size: f32) i32 {
    return @intFromFloat(@floor(at / size));
}

/// Must match `tunnelBucket` in `shaders/loose_ground.slang`.
fn bucketOf(x: i32, z: i32) u32 {
    const mixed = @as(u32, @bitCast(x)) *% 0x9e3779b1 ^ @as(u32, @bitCast(z)) *% 0x85ebca77;
    return (mixed ^ (mixed >> 15)) & (bucket_count - 1);
}

const testing = std.testing;

test "a tunnel is drawn only where the ground may be, and found from every place in it" {
    var samples: [2 * LooseGround.samples_per_sheet]LooseGround.Sample = @splat(.{ .height = 0, .inside = 5, .inside_other = 5, .light = .{ 0, 0 } });
    const sheets = [_]LooseGround.Sheet{ .{ .at = .{ 0, 0 }, .base = 1 }, .{ .at = .{ 1, 0 }, .base = 1 } };
    var ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const outlines = [_]LooseGround.Outline{ .of(&ground, 0), .of(&ground, 1) };
    ground.outlines = &outlines;
    var found: LooseGroundTunnels = .init(testing.allocator);
    defer found.deinit();
    try found.setGround(&ground);
    // From high up through the first sheet into the second.
    const size = ground.sheetSize();
    var tunnel: Tunnel = .{ .from = .{ -4, 6, 0.5 }, .half_width = 0.04, .to = .{ size + 0.5, 1, 0.5 }, .is_closed = 1 };
    try found.update(&ground, 0.4, &.{tunnel});
    try testing.expect(found.pieces.items.len > 1 and found.pieces.items.len < 8);
    var over: [2]u32 = @splat(0);
    for (found.pieces.items) |piece| over[piece.sheet] += 1;
    try testing.expect(over[1] > 0);
    try testing.expectEqualSlices(bool, &.{ true, true }, found.is_opened.items);
    // By any spot in it that is in the ground.
    for (0..100) |i| {
        const share = @as(f32, @floatFromInt(i)) / 100;
        const at = [3]f32{ std.math.lerp(tunnel.from[0], tunnel.to[0], share), std.math.lerp(tunnel.from[1], tunnel.to[1], share), 0.53 };
        if (at[0] < 0 or at[1] > 1.4) continue;
        const bucket = bucketOf(squareOf(at[0], cell), squareOf(at[2], cell));
        try testing.expect(std.mem.findScalar(u32, found.near.items[found.starts[bucket]..found.starts[bucket + 1]], 0) != null);
    }
    // Narrower it stays as it was found.
    const before = found.pieces.items.len;
    tunnel.half_width = 0.02;
    try found.update(&ground, 0.4, &.{tunnel});
    try testing.expectEqual(before, found.pieces.items.len);
    try testing.expectEqual(0.02, found.tunnels.items[0].half_width);
    // Nor beside a sheet, past which it may stand out.
    try found.update(&ground, 0.4, &.{.{ .from = .{ -0.05, 1.05, 0.4 }, .half_width = 0.02, .to = .{ -0.05, 1.05, 0.6 } }});
    try testing.expect(found.starts[bucketOf(squareOf(-0.05, cell), squareOf(0.45, cell)) + 1] > found.starts[bucketOf(squareOf(-0.05, cell), squareOf(0.45, cell))]);
    // Below the floor it may still go through what hangs over its edge.
    try found.update(&ground, 0.4, &.{.{ .from = .{ -0.3, 0.95, 0.5 }, .half_width = 0.02, .to = .{ 0, 0.95, 0.5 }, .is_closed = 1 }});
    try testing.expect(found.pieces.items.len > 0);
    try found.update(&ground, 0.4, &.{});
    try testing.expectEqual(0, found.pieces.items.len);
    try testing.expectEqual(0, found.starts[bucket_count]);
    try testing.expectEqualSlices(bool, &.{ false, false }, found.is_opened.items);
    // One may see through it into the sheet beside the one it is in, but not into one farther off.
    try found.update(&ground, 0.4, &.{.{ .from = .{ 0.9, 1.4, 0.5 }, .half_width = 0.02, .to = .{ 0.9, 1, 0.5 } }});
    try testing.expectEqualSlices(bool, &.{ true, true }, found.is_opened.items);
    try found.update(&ground, 0.4, &.{.{ .from = .{ 0.3, 1.4, 0.5 }, .half_width = 0.02, .to = .{ 0.3, 1, 0.5 } }});
    try testing.expectEqualSlices(bool, &.{ true, false }, found.is_opened.items);
}

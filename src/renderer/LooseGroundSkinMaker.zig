//! Makes a `LooseGroundSkin` from the outlines of a scene's floors. Points are laid along each outline first, for all
//! of it at once, and also where it goes from one sheet into the next, so that both have the same ones there; then each
//! sheet is filled with triangles up to them.

const std = @import("std");
const core = @import("core");
const LooseGround = @import("LooseGround.zig");
const LooseGroundSkin = @import("LooseGroundSkin.zig");
const LooseGroundSkinCoarser = @import("LooseGroundSkinCoarser.zig");
const LooseGroundSkinLight = @import("LooseGroundSkinLight.zig");
const Triangulation = @import("Triangulation.zig");
const tucked_floors = @import("tucked_floors.zig");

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
    /// At both its ends how far the floor drops there, or how wide the gap is, m, of which it goes over
    /// half; at a wall how much higher the next floor
    /// is, or 0 for none that is near.
    size: [2]f32 = @splat(0),
};

pub const Past = enum { ledge, wall, gap };

/// The floors themselves.
pub const Floors = struct {
    context: *const anyopaque,
    /// The height of the floor at x and z that is the nearest to `near`, at most `apart` over or under it, all world m.
    heightAt: *const fn (context: *const anyopaque, at: [2]f32, near: f32, apart: f32) ?f32,
    /// Whether at x and z something stands on, or higher than, a floor at `height`, world m.
    isSolid: *const fn (context: *const anyopaque, at: [2]f32, height: f32) bool,
    /// How what lies at x and z on the floor of a sheet is heaped up, where that is not many samples wide; null for as the
    /// samples say, and without this that is everywhere.
    heapAt: ?*const fn (context: *const anyopaque, sheet: u32, at: [2]f32) ?Heap = null,
};

/// A smooth heap on a small floor, whatever shape that has under it.
pub const Heap = struct {
    /// Of the heap without what lies there as deep everywhere, world m.
    height: f32,
    /// How that rises along x and z.
    slope: [2]f32,
    /// How much has to lie there for the floor's own shape not to be seen any more, m. With less it is in between.
    depth: f32,
    /// How much more the samples say that there is, as a share of what lies there without the heap: it is taken off.
    told: f32,
};

/// What was made, and of what nothing could be. Free with `deinit`.
pub const Made = struct {
    gpa: std.mem.Allocator,
    skin: LooseGroundSkin,
    /// Outlines that do not close, and pieces that are none, as their outlines do not fit each other.
    open_outlines: u32,
    failed_pieces: u32,

    pub fn deinit(made: *Made) void {
        inline for (.{ "vertices", "indices", "rings", "runs", "pieces", "by_sheet" }) |name| made.gpa.free(@field(made.skin, name));
        made.* = undefined;
    }
};

/// How far apart points are along edges that drop, and along walls, where little is to be seen of them, m.
const ledge_step = 0.014;
const wall_step = 0.056;
/// So near where an edge meets what stands flush with it, m, what wraps round it gets less, to end there round.
const flush_reach = 0.09;
/// So far past an edge, and past its end, m, it is looked whether what stands there goes on.
const flush_past = [2]f32{ 0.04, 0.02 };
/// Up to a floor so much higher, m, there is snow against snow.
const low_step = 0.12;
/// Round a corner that sticks out, points for each quarter turn.
const corner_points = 10;
/// How far in from a ledge two rows of points follow it, m.
const rows = [2]f32{ 0.018, 0.045 };
/// How far apart points are elsewhere, m, and how far those are from ledges and walls at least.
const inner_step = 0.04;
const inner_from_ledge = 0.06;
/// Farther from what drops than this, m, they are twice as far apart: what lies there is only wavy.
const open_from = 0.25;
const inner_from_wall = 0.024;
/// Nearer to each other than this none are, m, but along edges.
const apart_least = 0.0135;
/// Points of an outline as near as this to a straight line are left out, m, and pieces shorter than the other.
const straight_most = 0.0015;
const straight_up_most = 0.003;
/// So far off it may be how far one drops, m, if that is less than ten times as much.
const size_same = 0.004;
/// The snow at a step is as high as at one near it that drops less, and less so by this much for each m between them: so
/// that it meets that of a floor beside it, whichever is higher.
const drop_rises = 1.5;
/// Next to a floor that is higher by the first, m, it is as high as at a wall, and that no more counts by the second.
const rise_counts = [2]f32{ 0.3, 0.5 };
/// An edge that drops less than the first, m, is only a step, down which what lies there goes on; one that drops more than
/// the second is a deep one, however much lies there. In between it counts as both.
const deep_from = [2]f32{ 0.35, 0.6 };
const short_most = 0.003;
/// How far from a ledge it is told how far that is, m, and from where on less and less.
const ledge_reach = 1.2;
const ledge_fades = 0.9;
/// How far a sheet's floor may be from a point's to be the same, m.
const same_floor = 0.35;
/// Floors nearer to each other in height than this are as high, m.
const same_height = 0.03;
/// A point is at the end of a sheet's floor if that is nearer in height than this, and ends at most so far before it, m.
const own_height = 0.1;
const own_past = 0.05;
/// No corner is farther past the end of its sheet's floor than this, m.
const past_most = 0.15;
/// How far in from its end a floor is looked for in an outline, m.
const inside_least = 0.01;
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
/// See `Filler.pullOf`, m.
const pulled = 0.0005;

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
/// Where edges end at what stands flush with them, by tile, in those near it, too.
flush_at: std.AutoHashMapUnmanaged([2]i32, std.ArrayList(Vec3)) = .empty,

/// A piece of an outline, with the floor to its left as `Edge` has it.
pub const Line = struct {
    from: Vec3,
    to: Vec3,
    past: Past,
    size: [2]f32,

    /// As seen from above, m.
    pub fn length(line: *const Line) f32 {
        return std.math.hypot(line.to.x - line.from.x, line.to.z - line.from.z);
    }

    /// Away from the floor, unit length, x and z.
    pub fn out(line: *const Line) [2]f32 {
        const size = line.length();
        return .{ -(line.to.z - line.from.z) / size, (line.to.x - line.from.x) / size };
    }

    /// How far it drops `share` of the way along, m, or how wide the gap is there.
    pub fn sizeAt(line: *const Line, share: f32) f32 {
        return std.math.lerp(line.size[0], line.size[1], share);
    }
};

/// One on an outline.
const Point = struct {
    at: Vec3,
    out: [2]f32,
    /// How what lies there falls away from the floor, 1 for as steep as by one straight edge; null for just as `out`.
    /// Round a corner that sticks out all have the same, of both sides.
    falls: ?[2]f32 = null,
    /// 0 to 1.
    wall: f32,
    gap: f32,
    /// How far it drops as what lies there is to know, m, if it is a deep edge and if it is a step, or else 0; how far
    /// right past the edge, or how much higher the next floor is behind a wall; and how wide a gap is.
    drop: f32 = 0,
    step: f32 = 0,
    over: f32,
    width: f32,
    /// How much of what wraps round there is, 0 to 1.
    wraps: f32 = 1,

    /// One that is both counts as each by its share, as what they take away adds up.
    fn dropBy(point: *Point, drop: f32) void {
        point.drop = deepShare(drop) * drop;
        point.step = (1 - deepShare(drop)) * drop;
    }
};

/// How much an edge that drops so far, m, is a deep one, 0 to 1; the rest is a step.
fn deepShare(drop: f32) f32 {
    return @floatCast(smoothstep(deep_from[0], deep_from[1], drop));
}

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

/// Only reads what it is given, during the call. Any thread, and uses more of its own, at most half as many as there are
/// cores: `gpa` and `floors` must be fine with that. `ground` need not be shown yet. Stops soon with
/// `error.Stopped` once `is_stopped` is set, by any thread.
pub fn make(gpa: std.mem.Allocator, ground: *const LooseGround, outlines: Outlines, floors: Floors, is_stopped: *const std.atomic.Value(bool)) (std.mem.Allocator.Error || error{Stopped})!Made {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var maker: LooseGroundSkinMaker = .{ .arena = arena.allocator(), .ground = ground, .floors = floors };
    for (ground.sheets, 0..) |*sheet, number| {
        const entry = try maker.sheets_at.getOrPutValue(maker.arena, sheet.at, .empty);
        try entry.value_ptr.append(maker.arena, @intCast(number));
    }
    try maker.trace(outlines);
    maker.levelPoints();
    maker.endFlush();
    for (maker.chains.items) |*chain| chain.sheet = maker.sheetOf(chain);
    std.mem.sortUnstable(Chain, maker.chains.items, {}, Chain.isBefore);

    if (ground.sheets.len > std.math.maxInt(u21)) return error.OutOfMemory;
    var job: Job = .{ .gpa = gpa, .maker = &maker, .is_stopped = is_stopped, .tiles = try maker.tilesWithSheets(), .spot_of_point = try maker.arena.alloc(u32, maker.points.items.len) };
    defer job.deinit();
    try job.run();
    var failed: u32 = 0;
    for (job.parts.items) |*part| failed += part.failed;
    return .{ .gpa = gpa, .skin = try Built.join(gpa, job.parts.items, ground.sheets.len), .open_outlines = maker.open_outlines, .failed_pieces = failed };
}

/// A square of a sheet's size in which there are any, and the chains there.
const Tile = struct {
    at: [2]i32,
    first_chain: u32 = 0,
    chain_count: u32 = 0,

    fn isBefore(_: void, a: Tile, b: Tile) bool {
        for (a.at, b.at) |own, other| if (own != other) return own < other;
        return false;
    }
};

/// All tiles that have a sheet, in the order of the chains.
fn tilesWithSheets(maker: *LooseGroundSkinMaker) std.mem.Allocator.Error![]const Tile {
    const tiles = try maker.arena.alloc(Tile, maker.sheets_at.count());
    var all = maker.sheets_at.keyIterator();
    for (tiles) |*tile| tile.* = .{ .at = all.next().?.* };
    std.mem.sortUnstable(Tile, tiles, {}, Tile.isBefore);
    var chain: u32 = 0;
    for (tiles) |*tile| {
        const chains = maker.chains.items;
        // Where there is no sheet there is nothing to fill.
        while (chain < chains.len and Tile.isBefore({}, .{ .at = chains[chain].tile }, tile.*)) chain += 1;
        tile.first_chain = chain;
        while (chain < chains.len and std.meta.eql(chains[chain].tile, tile.at)) chain += 1;
        tile.chain_count = chain - tile.first_chain;
    }
    return tiles;
}

/// Filling all tiles, split across threads. What comes of it does not depend on how many there are.
const Job = struct {
    gpa: std.mem.Allocator,
    maker: *const LooseGroundSkinMaker,
    is_stopped: *const std.atomic.Value(bool),
    tiles: []const Tile,
    spot_of_point: []u32,
    /// Of `tiles_at_once` tiles each, in their order.
    parts: std.ArrayList(Built) = .empty,
    next: std.atomic.Value(usize) = .init(0),
    is_out_of_memory: std.atomic.Value(bool) = .init(false),

    const threads_most = 8;
    const tiles_at_once = 16;

    fn deinit(job: *Job) void {
        for (job.parts.items) |*part| part.deinit();
        job.parts.deinit(job.gpa);
    }

    fn run(job: *Job) (std.mem.Allocator.Error || error{Stopped})!void {
        const count = std.math.divCeil(usize, job.tiles.len, tiles_at_once) catch unreachable;
        for (try job.parts.addManyAsSlice(job.gpa, count)) |*part| part.* = .{ .gpa = job.gpa };
        var threads: [threads_most - 1]std.Thread = undefined;
        const spare = @min((std.Thread.getCpuCount() catch 1) / 2, threads_most) -| 1;
        var started: usize = 0;
        while (started < spare and started + 1 < job.parts.items.len) : (started += 1) {
            // With fewer threads it only takes longer.
            threads[started] = std.Thread.spawn(.{}, work, .{job}) catch break;
        }
        job.work();
        for (threads[0..started]) |thread| thread.join();
        if (job.is_out_of_memory.load(.monotonic)) return error.OutOfMemory;
        if (job.is_stopped.load(.monotonic)) return error.Stopped;
    }

    fn work(job: *Job) void {
        var filler: Filler = .{ .maker = job.maker, .triangulation = .init(job.gpa), .built = undefined, .spot_of_point = job.spot_of_point, .arena = .init(job.gpa), .scratch = .init(job.gpa) };
        defer filler.deinit();
        while (!job.is_out_of_memory.load(.monotonic)) {
            const number = job.next.fetchAdd(1, .monotonic);
            if (number >= job.parts.items.len) return;
            filler.built = &job.parts.items[number];
            const first = number * tiles_at_once;
            job.fill(&filler, job.tiles[first..@min(first + tiles_at_once, job.tiles.len)]) catch return job.is_out_of_memory.store(true, .monotonic);
        }
    }

    fn fill(job: *const Job, filler: *Filler, tiles: []const Tile) std.mem.Allocator.Error!void {
        for (tiles) |*tile| {
            if (job.is_stopped.load(.monotonic)) return;
            filler.built.failed += try filler.fillTile(tile.at, job.maker.chains.items[tile.first_chain..][0..tile.chain_count]);
        }
    }
};

/// Part of the skin, as it grows; all of its numbers are within the part.
const Built = struct {
    gpa: std.mem.Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    indices: std.ArrayList(u16) = .empty,
    rings: std.ArrayList(Ring) = .empty,
    runs: std.ArrayList(LooseGroundSkin.Run) = .empty,
    pieces: std.ArrayList(LooseGroundSkin.Piece) = .empty,
    of_sheets: std.ArrayList(OfSheet) = .empty,
    /// Pieces that could not be.
    failed: u32 = 0,

    const OfSheet = struct { sheet: u32, piece: u32 };

    const names = .{ "vertices", "indices", "rings", "runs", "pieces" };

    fn deinit(built: *Built) void {
        inline for (names) |name| @field(built, name).deinit(built.gpa);
        built.of_sheets.deinit(built.gpa);
    }

    fn lengths(built: *const Built) [names.len]usize {
        var found: [names.len]usize = undefined;
        inline for (names, &found) |name, *length| length.* = @field(built, name).items.len;
        return found;
    }

    fn shrink(built: *Built, to: [names.len]usize) void {
        inline for (names, to) |name, length| @field(built, name).shrinkRetainingCapacity(length);
    }

    /// All parts as one, in their order. Empties them on the way, as they are large; free them all the same.
    fn join(gpa: std.mem.Allocator, parts: []Built, sheet_count: usize) std.mem.Allocator.Error!LooseGroundSkin {
        const by_sheet = try gpa.alloc(u32, sheet_count);
        errdefer gpa.free(by_sheet);
        @memset(by_sheet, LooseGroundSkin.none);
        var whole: Built = .{ .gpa = gpa };
        errdefer whole.deinit();
        inline for (names) |name| {
            var length: usize = 0;
            for (parts) |*part| length += @field(part, name).items.len;
            // Its numbers are of 32 bits.
            if (length > std.math.maxInt(u32)) return error.OutOfMemory;
            try @field(whole, name).ensureTotalCapacityPrecise(gpa, length);
        }
        for (parts) |*part| {
            const first_vertex: u32 = @intCast(whole.vertices.items.len);
            const first_index: u32 = @intCast(whole.indices.items.len);
            const first_ring: u32 = @intCast(whole.rings.items.len);
            const first_run: u32 = @intCast(whole.runs.items.len);
            const first_piece: u32 = @intCast(whole.pieces.items.len);
            for (part.rings.items) |*ring| ring.vertex += first_vertex;
            for (part.runs.items) |*run| run.first += first_ring;
            for (part.pieces.items) |*piece| {
                piece.first_vertex += first_vertex;
                for (&piece.levels) |*level| {
                    level.first_index += first_index;
                    level.first_run += first_run;
                }
            }
            for (part.of_sheets.items) |of| by_sheet[of.sheet] = first_piece + of.piece;
            inline for (names) |name| {
                @field(whole, name).appendSliceAssumeCapacity(@field(part, name).items);
                @field(part, name).clearAndFree(gpa);
            }
        }
        return .{
            .vertices = try whole.vertices.toOwnedSlice(gpa),
            .indices = try whole.indices.toOwnedSlice(gpa),
            .rings = try whole.rings.toOwnedSlice(gpa),
            .runs = try whole.runs.toOwnedSlice(gpa),
            .pieces = try whole.pieces.toOwnedSlice(gpa),
            .by_sheet = by_sheet,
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
            if (from.x != to.x or from.z != to.z) try round.append(arena, .{ .from = from, .to = to, .past = edge.past, .size = .{ @min(edge.size[0], drop_most), @min(edge.size[1], drop_most) } });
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
        const straight = try tucked_floors.cutOff(maker, try maker.straightened(round.items));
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
        line.size[1] = round[(first + i + count - 1) % round.len].size[1];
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
    if (last.past != from.past) return false;
    const way = last.to.sub(from.from);
    const length = std.math.hypot(way.x, way.z);
    if (length < short_most) return false;
    var before: f32 = 0;
    for (0..count - 1) |i| {
        const line = &round[(first + i) % round.len];
        const at = line.to.sub(from.from);
        const along = (at.x * way.x + at.z * way.z) / length;
        if (along < before or along > length) return false;
        const size = std.math.lerp(from.size[0], last.size[1], along / length);
        for ([_]f32{ line.size[1], round[(first + i + 1) % round.len].size[0] }) |own| if (@abs(own - size) > @max(0.1 * size, size_same)) return false;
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
    for (round, first_line..) |*line, number| if (line.past != .wall or @max(line.size[0], line.size[1]) > 0) try maker.noteNear(line, @intCast(number));

    const first_chain = maker.chains.items.len;
    var tile = [2]i32{ maker.tileAt(0, round[0].from.x), maker.tileAt(1, round[0].from.z) };
    var start: u32 = @intCast(maker.points.items.len);
    var was_cut = false;
    for (round, 0..) |*line, i| {
        try maker.addCorner(&round[(i + round.len - 1) % round.len], line);
        const length = line.length();
        // What meets over a low step has to be as fine on both sides of it.
        const is_low = @max(line.size[0], line.size[1]) > 0 and @min(line.size[0], line.size[1]) < low_step;
        const step: f32 = if (line.past == .wall and !is_low) wall_step else ledge_step;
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
    if (line.past == .ledge) point.dropBy(line.sizeAt(share));
    if (line.past == .gap) point.width = line.sizeAt(share);
    point.over = if (line.past == .gap) 0 else line.sizeAt(share);
    return point;
}

/// One of a line, as at its start.
fn pointOf(line: *const Line) Point {
    var point: Point = .{
        .at = line.from,
        .out = line.out(),
        .wall = if (line.past == .wall) 1 else 0,
        .gap = if (line.past == .gap) 1 else 0,
        .over = if (line.past == .gap) 0 else line.size[0],
        .width = if (line.past == .gap) line.size[0] else 0,
    };
    if (line.past == .ledge) point.dropBy(line.size[0]);
    return point;
}

/// Where `line` begins after `before`: round corners that stick out go several points, all at the same place.
fn addCorner(maker: *LooseGroundSkinMaker, before: *const Line, line: *const Line) std.mem.Allocator.Error!void {
    const a = pointOn(before, 1);
    const b = pointOf(line);
    // To the left, with x to the right and z down, is toward the floor.
    const turned = std.math.atan2(a.out[1] * b.out[0] - a.out[0] * b.out[1], a.out[0] * b.out[0] + a.out[1] * b.out[1]);
    const is_flush = maker.isFlush(before, line);
    if (is_flush) try maker.noteFlush(line.from);
    if (turned < 0.02) {
        var point = b;
        const sum = [2]f32{ a.out[0] + b.out[0], a.out[1] + b.out[1] };
        const size = std.math.hypot(sum[0], sum[1]);
        if (size > 0.1) point.out = .{ sum[0] / size, sum[1] / size };
        point.wall = @min(a.wall, b.wall);
        point.gap = @max(a.gap, b.gap);
        point.drop = @max(a.drop, b.drop);
        point.step = @max(a.step, b.step);
        point.over = @max(a.over, b.over);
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
            .falls = .{ (a.out[0] + b.out[0]) / 2, (a.out[1] + b.out[1]) / 2 },
            .wall = if (is_flush) @floor(std.math.lerp(a.wall, b.wall, share)) else std.math.lerp(a.wall, b.wall, share),
            .gap = std.math.lerp(a.gap, b.gap, share),
            .drop = if (a.drop == 0) b.drop else if (b.drop == 0) a.drop else std.math.lerp(a.drop, b.drop, share),
            .step = if (a.step == 0) b.step else if (b.step == 0) a.step else std.math.lerp(a.step, b.step, share),
            .over = if (a.over == 0) b.over else if (b.over == 0) a.over else std.math.lerp(a.over, b.over, share),
            .width = @max(a.width, b.width),
        });
    }
}

/// Whether one of the two, which follow each other, drops and the other is the side of something that does not go on past that edge.
fn isFlush(maker: *const LooseGroundSkinMaker, before: *const Line, after: *const Line) bool {
    const is_first = before.past == .ledge;
    const ledge = if (is_first) before else after;
    const wall = if (is_first) after else before;
    if (ledge.past != .ledge or wall.past != .wall) return false;
    // What lies on a floor that is hardly higher goes on there.
    const rise = if (is_first) wall.size[0] else wall.size[1];
    if (rise > 0 and rise < rise_counts[0]) return false;
    const end = if (is_first) ledge.to else ledge.from;
    const out = ledge.out();
    const length = ledge.length() * @as(f32, if (is_first) 1 else -1);
    const way = [2]f32{ (ledge.to.x - ledge.from.x) / length, (ledge.to.z - ledge.from.z) / length };
    return !maker.floors.isSolid(maker.floors.context, .{ end.x + flush_past[0] * out[0] + flush_past[1] * way[0], end.z + flush_past[0] * out[1] + flush_past[1] * way[1] }, end.y);
}

fn noteFlush(maker: *LooseGroundSkinMaker, at: Vec3) std.mem.Allocator.Error!void {
    var z = maker.tileAt(1, at.z - flush_reach);
    while (z <= maker.tileAt(1, at.z + flush_reach)) : (z += 1) {
        var x = maker.tileAt(0, at.x - flush_reach);
        while (x <= maker.tileAt(0, at.x + flush_reach)) : (x += 1) {
            const entry = try maker.flush_at.getOrPutValue(maker.arena, .{ x, z }, .empty);
            try entry.value_ptr.append(maker.arena, at);
        }
    }
}

/// Has what wraps round edges get less toward where they end at something flush with them.
fn endFlush(maker: *LooseGroundSkinMaker) void {
    for (maker.points.items) |*point| {
        const near = maker.flush_at.get(.{ maker.tileAt(0, point.at.x), maker.tileAt(1, point.at.z) }) orelse continue;
        for (near.items) |end| {
            const away = @min(point.at.sub(end).length() / flush_reach, 1);
            point.wraps = @min(point.wraps, @sqrt(away * (2 - away)));
        }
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

/// The sheet of the floor before a chain, or `none` where nothing lies on that.
fn sheetOf(maker: *const LooseGroundSkinMaker, chain: *const Chain) u32 {
    const sheets = maker.sheets_at.get(chain.tile) orelse return none;
    const looked_at = 8;
    for (0..looked_at) |i| {
        // From the middle on.
        const number = (chain.count / 2 + i * chain.count / looked_at) % chain.count;
        if (maker.sheetBefore(sheets.items, &maker.points.items[chain.first + number])) |sheet| return sheet;
    }
    return none;
}

/// The one of `sheets` whose floor ends at a point; null if that is none's.
fn sheetBefore(maker: *const LooseGroundSkinMaker, sheets: []const u32, point: *const Point) ?u32 {
    const inward = 0.03;
    const at = [2]f32{ point.at.x - point.out[0] * inward, point.at.z - point.out[1] * inward };
    const spot: Vec3 = .{ .x = at[0], .y = point.at.y, .z = at[1] };
    const sheet = maker.sheetAt(sheets, spot) orelse return null;
    const is_there = maker.offFrom(sheet, spot) < own_height and maker.blended(sheet, at, LooseGround.Sample.insideOf) > -own_past;
    return if (is_there) sheet else null;
}

/// Of `sheets` in one tile, the one whose floor `at` is on, or else the nearest to end there: of those as high, as the
/// next step of a stair is not.
fn sheetAt(maker: *const LooseGroundSkinMaker, sheets: []const u32, at: Vec3) ?u32 {
    var nearest: f32 = same_floor;
    for (sheets) |number| nearest = @min(nearest, maker.offFrom(number, at));
    if (nearest >= same_floor) return null;
    if (sheets.len == 1) return sheets[0];
    var best: ?u32 = null;
    var most: f32 = undefined;
    for (sheets) |number| {
        if (maker.offFrom(number, at) > nearest + same_height) continue;
        const inside = maker.blended(number, .{ at.x, at.z }, LooseGround.Sample.insideOf);
        if (best != null and inside <= most) continue;
        most = inside;
        best = number;
    }
    return best;
}

/// How far over or under `at` a sheet's floor is, or how it would go on, m.
fn offFrom(maker: *const LooseGroundSkinMaker, number: u32, at: Vec3) f32 {
    return @abs(maker.heightOn(number, .{ at.x, at.z }) - at.y);
}

/// How high the floor of a sheet is by its samples, world m.
fn heightOn(maker: *const LooseGroundSkinMaker, number: u32, at: [2]f32) f32 {
    return maker.ground.sheets[number].base + maker.blended(number, at, heightOf);
}

fn heightOf(sample: *const LooseGround.Sample) f32 {
    return sample.height;
}

/// What `of` says about the samples of a sheet, blended between those round `at`.
fn blended(maker: *const LooseGroundSkinMaker, number: u32, at: [2]f32, comptime of: fn (*const LooseGround.Sample) f32) f32 {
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
    const before = std.math.lerp(of(&samples[LooseGround.sampleIndex(low[0], low[1])]), of(&samples[LooseGround.sampleIndex(low[0] + 1, low[1])]), place[0]);
    const after = std.math.lerp(of(&samples[LooseGround.sampleIndex(low[0], low[1] + 1)]), of(&samples[LooseGround.sampleIndex(low[0] + 1, low[1] + 1)]), place[0]);
    return std.math.lerp(before, after, place[1]);
}

/// The height of the floor at `to`, followed there from `from`.
pub fn follow(maker: *const LooseGroundSkinMaker, from: Vec3, to: [2]f32) f32 {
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

/// Has what lies at each point of a step be as high as what lies past others near it.
fn levelPoints(maker: *LooseGroundSkinMaker) void {
    for (maker.points.items) |*point| {
        if (point.step == 0) continue;
        const near = maker.lines_near.get(.{ maker.tileAt(0, point.at.x), maker.tileAt(1, point.at.z) }) orelse continue;
        point.step = @min(point.step, maker.dropNear(near.items, point.at, .{ 0, 0 }));
    }
}

/// How far it drops at `at` at most, m, by the edges near it that drop less.
fn dropNear(maker: *const LooseGroundSkinMaker, near: []const u32, at: Vec3, slope: [2]f32) f32 {
    var least: f32 = drop_most;
    for (near) |number| {
        const line = &maker.lines.items[number];
        if (line.past == .gap) continue;
        const way = [2]f32{ line.to.x - line.from.x, line.to.z - line.from.z };
        const from = [2]f32{ line.from.x - at.x, line.from.z - at.z };
        const share = std.math.clamp(-(from[0] * way[0] + from[1] * way[1]) / (way[0] * way[0] + way[1] * way[1]), 0, 1);
        const place = [2]f32{ from[0] + way[0] * share, from[1] + way[1] * share };
        const away = std.math.hypot(place[0], place[1]);
        if (away * drop_rises >= least) continue;
        const height = std.math.lerp(line.from.y, line.to.y, share);
        if (@abs(height - at.y - slope[0] * place[0] - slope[1] * place[1]) > 0.04 + 0.6 * away) continue;
        const size = line.sizeAt(share);
        if (line.past == .wall and size == 0) continue;
        const drop: f32 = if (line.past == .ledge) size else @floatCast(drop_most * smoothstep(rise_counts[0], rise_counts[1], size));
        least = @min(least, drop + drop_rises * away);
    }
    return least;
}

/// What a spot knows of the edges near it.
const Near = struct {
    /// Of deep ones.
    away: f32,
    drop: f32,
    step_away: f32,
    step_drop: f32,
    /// How far off gaps are.
    gap: f32,
};

/// Smooth everywhere: the sum over all of the lines, piece by piece, of one over the distance to the fourth. For one
/// that is long that is the distance to it, and lines in pieces are the same as whole.
fn nearAt(maker: *const LooseGroundSkinMaker, near: []const u32, at: Vec3, slope: [2]f32) Near {
    var sum: f64 = 0;
    var drops: f64 = 0;
    var steps: f64 = 0;
    var step_drops: f64 = 0;
    var gaps: f64 = 0;
    for (near) |number| {
        const line = &maker.lines.items[number];
        if (line.past == .wall) continue;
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
        const higher = height - at.y - slope[0] * place[0] - slope[1] * place[1];
        const apart = @abs(higher) / (0.06 + 0.3 * away);
        const weight = (1 - smoothstep(1, 2, apart)) * (1 - smoothstep(ledge_fades, ledge_reach, away));
        if (weight <= 0) continue;
        const own = weight * (upTo(ends, @max(off, 0.004)) - upTo(begins, @max(off, 0.004)));
        if (line.past == .gap) {
            gaps += own;
            continue;
        }
        const drop = line.sizeAt(@floatCast((past - begins) / length));
        const deep = deepShare(drop);
        sum += own * deep;
        drops += own * deep * deep * drop;
        // Not for what lies at its foot.
        const step = own * (1 - deep) * (1 - smoothstep(0.3 * drop, 0.7 * drop + 1e-4, higher));
        steps += step;
        step_drops += step * (1 - deep) * drop;
    }
    return .{
        .away = awayBy(sum),
        .drop = if (sum > 0) @floatCast(drops / sum) else 0,
        .step_away = awayBy(steps),
        .step_drop = if (steps > 0) @min(@as(f32, @floatCast(step_drops / steps)), maker.dropNear(near, at, slope)) else 0,
        .gap = awayBy(gaps),
    };
}

/// How far off lines are with this sum, m.
fn awayBy(sum: f64) f32 {
    if (sum <= 0) return drop_most;
    return @floatCast(@min(std.math.pow(f64, sum * 2 / std.math.pi, -1.0 / 3.0), drop_most));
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

/// Fills one piece at a time.
const Filler = struct {
    maker: *const LooseGroundSkinMaker,
    triangulation: Triangulation,
    built: *Built,
    /// All in the tile, and those of the piece.
    sheets_there: []const u32 = &.{},
    sheets: []const u32 = &.{},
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
    /// Of the piece, the rings, the vertex of each, and which of them go on along an edge.
    rings: std.ArrayList(Ring) = .empty,
    vertex_of: std.ArrayList(u16) = .empty,
    along: std.ArrayList(LooseGroundSkinCoarser.Chain) = .empty,
    /// The first of the points at the last spot.
    first_there: usize = 0,
    /// For what it keeps from one to the next.
    arena: std.heap.ArenaAllocator,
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

    fn deinit(filler: *Filler) void {
        filler.triangulation.deinit();
        filler.scratch.deinit();
        filler.arena.deinit();
    }

    /// Fills all pieces there, and returns of how many nothing could be made.
    fn fillTile(filler: *Filler, tile: [2]i32, chains: []const Chain) std.mem.Allocator.Error!u32 {
        const maker = filler.maker;
        const built = filler.built;
        const sheets = maker.sheets_at.get(tile) orelse return 0;
        _ = filler.scratch.reset(.retain_capacity);
        filler.sheets_there = sheets.items;
        inline for (0..2) |axis| {
            filler.corner[axis] = maker.borderAt(axis, tile[axis]);
            filler.far_corner[axis] = maker.borderAt(axis, tile[axis] + 1);
        }
        filler.near = if (maker.lines_near.get(tile)) |found| found.items else &.{};
        const edged = try filler.areasOf(chains);
        var failed: u32 = 0;
        const joined = try filler.joinedBy(sheets.items, edged, chains);
        const areas = try filler.withWhole(sheets.items, edged, joined);
        for (0..sheets.items.len) |own| {
            if (joined[own] != own) continue;
            filler.sheets = try filler.sheetsJoined(sheets.items, joined, @intCast(own));
            const before = built.lengths();
            filler.fillPiece(areas, chains) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.OutlinesCross, error.NoFit => {
                    built.shrink(before);
                    failed += 1;
                },
            };
        }
        return failed;
    }

    /// By sheet, the first one of its piece: that of all whose floors an area goes over.
    fn joinedBy(filler: *Filler, sheets: []const u32, areas: []const Area, chains: []const Chain) std.mem.Allocator.Error![]const u32 {
        const joined = try filler.scratch.allocator().alloc(u32, sheets.len);
        for (joined, 0..) |*first, own| first.* = @intCast(own);
        if (sheets.len == 1) return joined;
        for (areas) |*area| {
            const own = std.mem.indexOfScalar(u32, sheets, area.sheet) orelse continue;
            if (area.is_open) continue;
            // Narrow ones hold no sample, and those inside have no outline.
            for (area.parts.items) |part| switch (part) {
                .chain => |number| filler.joinAlong(joined, sheets, own, &chains[number]),
                .border => {},
            };
            for (area.holes.items) |number| filler.joinAlong(joined, sheets, own, &chains[number]);
            const outline = try filler.outlineOf(area, chains);
            for (sheets, 0..) |sheet, other| {
                if (joined[own] != joined[other] and filler.goesOver(area, outline, chains, sheet)) join(joined, own, other);
            }
        }
        return joined;
    }

    /// `areas` and one all over the tile for each sheet that none of them has anything of, and whose floor ends nowhere in it.
    fn withWhole(filler: *Filler, sheets: []const u32, areas: []const Area, joined: []const u32) std.mem.Allocator.Error![]const Area {
        const arena = filler.scratch.allocator();
        var all: std.ArrayList(Area) = .fromOwnedSlice(try arena.dupe(Area, areas));
        for (sheets, joined, 0..) |sheet, first, own| {
            if (std.mem.countScalar(u32, joined, first) > 1 or first != own or !filler.isWhole(sheet)) continue;
            const is_known = for (areas) |*area| {
                if (area.sheet == sheet) break true;
            } else false;
            if (is_known) continue;
            var area: Area = .{ .sheet = sheet };
            const start = filler.onBorder(0);
            try area.parts.append(arena, .{ .border = .{ .from = 0, .to = filler.borderLength(), .from_height = filler.maker.heightOn(sheet, start), .to_height = null } });
            try all.append(arena, area);
        }
        return all.items;
    }

    fn isWhole(filler: *const Filler, sheet: u32) bool {
        const ground = filler.maker.ground;
        const samples = ground.samplesOf(sheet);
        const corner = ground.cornerOf(&ground.sheets[sheet]);
        for (0..LooseGround.sheet_quads + 1) |z| for (0..LooseGround.sheet_quads + 1) |x| {
            if (samples[LooseGround.sampleIndex(@intCast(x), @intCast(z))].insideOf() >= 0) continue;
            if (!filler.goesOnBare(sheet, .{ corner[0] + ground.spacing * @as(f32, @floatFromInt(x)), corner[1] + ground.spacing * @as(f32, @floatFromInt(z)) })) return false;
        };
        return true;
    }

    /// Whether the floor of a sheet goes on at a spot past the sheet's end, as nothing gets there to lie on it: a mesh can
    /// go on, too, and is under the floor by itself.
    fn goesOnBare(filler: *const Filler, number: u32, at: [2]f32) bool {
        const maker = filler.maker;
        const height = maker.heightOn(number, at);
        for (filler.sheets_there) |other| {
            if (other != number and maker.offFrom(other, .{ .x = at[0], .y = height, .z = at[1] }) < own_height and maker.blended(other, at, LooseGround.Sample.insideOf) > 0) return false;
        }
        // Right at its edge there is none, but there is to one side.
        for ([_][2]f32{ .{ 0, 0 }, .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } }) |to| {
            const spot = [2]f32{ at[0] + to[0] * inside_least, at[1] + to[1] * inside_least };
            if (maker.floors.heightAt(maker.floors.context, spot, height, own_height) != null) return true;
        }
        return false;
    }

    fn joinAlong(filler: *const Filler, joined: []u32, sheets: []const u32, own: usize, chain: *const Chain) void {
        for (filler.pointsOf(chain)) |*point| {
            const sheet = filler.maker.sheetBefore(sheets, point) orelse continue;
            join(joined, own, std.mem.indexOfScalar(u32, sheets, sheet).?);
        }
    }

    fn join(joined: []u32, a: usize, b: usize) void {
        const first = @min(joined[a], joined[b]);
        const last = @max(joined[a], joined[b]);
        for (joined) |*number| if (number.* == last) {
            number.* = first;
        };
    }

    fn sheetsJoined(filler: *Filler, sheets: []const u32, joined: []const u32, first: u32) std.mem.Allocator.Error![]const u32 {
        var found: std.ArrayList(u32) = .empty;
        for (sheets, joined) |sheet, number| if (number == first) try found.append(filler.scratch.allocator(), sheet);
        return found.items;
    }

    /// Whether some of the floor of `sheet` is in an area, as high as that is.
    fn goesOver(filler: *const Filler, area: *const Area, outline: []const Vec3, chains: []const Chain, sheet: u32) bool {
        const ground = filler.maker.ground;
        const samples = ground.samplesOf(sheet);
        const side = LooseGround.sheet_quads + 1;
        for (0..side * side) |i| {
            const place = [2]i32{ @intCast(i % side), @intCast(i / side) };
            const sample = &samples[LooseGround.sampleIndex(place[0], place[1])];
            // Right at its end it may seem to be in the one next to it.
            if (sample.insideOf() < inside_least) continue;
            const at: Vec3 = .{ .x = filler.corner[0] + @as(f32, @floatFromInt(place[0])) * ground.spacing, .y = ground.sheets[sheet].base + sample.height, .z = filler.corner[1] + @as(f32, @floatFromInt(place[1])) * ground.spacing };
            if (filler.maker.offFrom(area.sheet, at) >= same_floor or !isWithin(outline, .{ at.x, at.z })) continue;
            const is_in_hole = for (area.holes.items) |number| {
                if (isWithinPoints(filler.pointsOf(&chains[number]), .{ at.x, at.z })) break true;
            } else false;
            if (!is_in_hole) return true;
        }
        return false;
    }

    fn fillPiece(filler: *Filler, areas: []const Area, chains: []const Chain) Error!void {
        const built = filler.built;
        const first_vertex: u32 = @intCast(built.vertices.items.len);
        const first_index: u32 = @intCast(built.indices.items.len);
        filler.rings.clearRetainingCapacity();
        filler.vertex_of.clearRetainingCapacity();
        filler.along.clearRetainingCapacity();
        for (areas) |*area| if (std.mem.indexOfScalar(u32, filler.sheets, area.sheet) != null) {
            if (area.is_open) return error.NoFit;
            try filler.fillArea(area, chains, first_vertex);
        };
        if (built.indices.items.len == first_index) return;
        const vertices = built.vertices.items[first_vertex..];
        const number: u32 = @intCast(built.pieces.items.len);
        var piece: LooseGroundSkin.Piece = .{ .first_vertex = first_vertex, .vertex_count = @intCast(vertices.len), .box = boxOf(vertices), .levels = undefined };
        try filler.fillLevels(&piece, vertices, first_index);
        try built.pieces.append(built.gpa, piece);
        for (filler.sheets) |sheet| try built.of_sheets.append(built.gpa, .{ .sheet = sheet, .piece = number });
    }

    fn boxOf(vertices: []const Vertex) core.math.Aabb {
        const first = vertices[0].at;
        var box: core.math.Aabb = .{ .min = .{ .x = first[0], .y = first[1], .z = first[2] }, .max = .{ .x = first[0], .y = first[1], .z = first[2] } };
        for (vertices) |*vertex| inline for (.{ "x", "y", "z" }, 0..) |name, axis| {
            @field(box.min, name) = @min(@field(box.min, name), vertex.at[axis]);
            @field(box.max, name) = @max(@field(box.max, name), vertex.at[axis]);
        };
        return box;
    }

    /// Adds the levels of a piece whose vertices and finest triangles are there, the latter from `first_index` on. What does not
    /// change from one to the next is there once.
    fn fillLevels(filler: *Filler, piece: *LooseGroundSkin.Piece, vertices: []Vertex, first_index: u32) std.mem.Allocator.Error!void {
        const built = filler.built;
        var coarser: LooseGroundSkinCoarser = try .init(filler.scratch.allocator(), filler.corner, vertices, built.indices.items[first_index..]);
        for (filler.along.items) |chain| try coarser.addChain(filler.rings.items[chain.first..][0..chain.count], filler.vertex_of.items[chain.first..][0..chain.count]);
        var was_changed = true;
        for (&piece.levels, 0..) |*level, number| {
            if (number > 0) level.* = piece.levels[number - 1];
            if (number == 0) {
                level.first_index = first_index;
                level.index_count = @as(u32, @intCast(built.indices.items.len)) - first_index;
            } else if (was_changed) {
                level.first_index = @intCast(built.indices.items.len);
                for (coarser.triangles.items) |corners| if (corners[0] != corners[1]) try built.indices.appendSlice(built.gpa, &corners);
                level.index_count = @as(u32, @intCast(built.indices.items.len)) - level.first_index;
            }
            const is_changed = number + 1 < LooseGroundSkin.level_count and try coarser.coarsen(@intCast(number));
            if (was_changed or is_changed) {
                level.first_run = @intCast(built.runs.items.len);
                for ([_]bool{ false, true }) |is_seam| {
                    const before = built.runs.items.len;
                    for (coarser.chains.items) |chain| {
                        const rings = coarser.rings.items[chain.first..][0..chain.count];
                        if ((rings[0].width == Ring.seam) != is_seam) continue;
                        const first: u32 = @intCast(built.rings.items.len);
                        try built.rings.appendSlice(built.gpa, rings);
                        try filler.addRuns(first, @intCast(number));
                    }
                    if (is_seam) level.seam_count = @intCast(built.runs.items.len - before);
                }
                level.run_count = @as(u32, @intCast(built.runs.items.len)) - level.first_run;
            }
            if (is_changed) coarser.dropRings();
            was_changed = is_changed;
        }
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
                if (area.sheet == none) area.sheet = chains[number].sheet;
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
                if (area.sheet == none or area.is_open or filler.maker.offFrom(area.sheet, point.at) >= same_floor) continue;
                if (try filler.isIn(area, chains, at)) break number;
            } else new: {
                if (chain.sheet == none) continue;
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
        return isWithin(try filler.outlineOf(area, chains), at);
    }

    fn isWithinPoints(points: []const Point, at: [2]f32) bool {
        var is_in = false;
        var a = points[points.len - 1].at;
        for (points) |point| {
            if (isCrossed(a, point.at, at)) is_in = !is_in;
            a = point.at;
        }
        return is_in;
    }

    /// Whether the line from `a` to `b` is met on the way from `at` along x.
    fn isCrossed(a: Vec3, b: Vec3, at: [2]f32) bool {
        return (a.z > at[1]) != (b.z > at[1]) and at[0] < (b.x - a.x) * (at[1] - a.z) / (b.z - a.z) + a.x;
    }

    fn isWithin(outline: []const Vec3, at: [2]f32) bool {
        var is_in = false;
        var a = outline[outline.len - 1];
        for (outline) |b| {
            if (isCrossed(a, b, at)) is_in = !is_in;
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
        try filler.cellAt(.{ spot.at.x, spot.at.z }).spots.append(filler.arena.allocator(), @intCast(filler.spots.items.len));
        try filler.spots.append(filler.arena.allocator(), spot);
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
        try filler.cellAt(.{ (a.x + b.x) / 2, (a.z + b.z) / 2 }).lines.append(filler.arena.allocator(), @intCast(filler.lines.items.len));
        try filler.lines.append(filler.arena.allocator(), .{ from, to });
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
        for (0..@intFromFloat(@ceil((filler.far_corner[1] - filler.corner[1]) / down))) |row| {
            const z = filler.corner[1] + down * (@as(f32, @floatFromInt(row)) + 0.5);
            const first: f32 = if (row % 2 == 0) 0.5 else 1;
            for (0..@intFromFloat(@round((filler.far_corner[0] - filler.corner[0]) / inner_step))) |column| {
                const at = [2]f32{ filler.corner[0] + inner_step * (@as(f32, @floatFromInt(column)) + first), z };
                if (at[0] >= filler.far_corner[0] or z >= filler.far_corner[1]) continue;
                // Those are the corners of triangles alike, but twice as large.
                const is_of_open = row % 2 == 0 and (row / 2 + column) % 2 == 0;
                if (!is_of_open and !filler.isNearDrop(at)) continue;
                if (filler.isFree(at, inner_from_ledge, inner_from_wall, inner_from_wall)) try filler.addSpot(.{ .at = .{ .x = at[0], .y = 0, .z = at[1] }, .is_known = false });
            }
        }
    }

    fn isNearDrop(filler: *const Filler, at: [2]f32) bool {
        for (filler.near) |number| {
            const line = &filler.maker.lines.items[number];
            const way = [2]f32{ line.to.x - line.from.x, line.to.z - line.from.z };
            const off = [2]f32{ at[0] - line.from.x, at[1] - line.from.z };
            const share = std.math.clamp((off[0] * way[0] + off[1] * way[1]) / (way[0] * way[0] + way[1] * way[1]), 0, 1);
            if (std.math.hypot(off[0] - way[0] * share, off[1] - way[1] * share) < open_from) return true;
        }
        return false;
    }

    fn isInTile(filler: *const Filler, at: [2]f32) bool {
        const least = apart_least;
        return at[0] > filler.corner[0] + least and at[0] < filler.far_corner[0] - least and at[1] > filler.corner[1] + least and at[1] < filler.far_corner[1] - least;
    }

    fn divide(filler: *Filler) Error!void {
        const points = try filler.scratch.allocator().alloc(Triangulation.Point, filler.spots.items.len);
        for (points, filler.spots.items) |*point, *spot| {
            const pull = filler.pullOf(spot);
            point.* = .{
                @intFromFloat(@round((spot.at.x + pull[0] - filler.corner[0]) * grain)),
                @intFromFloat(@round((filler.corner[1] - spot.at.z - pull[1]) * grain)),
            };
        }
        try filler.triangulation.make(points, filler.lines.items, &filler.triangles, filler.arena.allocator());
        if (filler.triangles.items.len == 0) return error.NoFit;
    }

    /// How far a spot of an outline is moved in over its floor for this, m. A step that ends in the middle of a floor, as
    /// beside a ramp, has an outline up one side of a line and down the other, which would lie on each other.
    fn pullOf(filler: *const Filler, spot: *const Spot) [2]f32 {
        if (spot.point == none) return .{ 0, 0 };
        const out = filler.maker.points.items[spot.point].out;
        var pull = [2]f32{ -out[0] * pulled, -out[1] * pulled };
        // What lies on the tile's border stays there.
        for ([2]f32{ spot.at.x, spot.at.z }, filler.corner, filler.far_corner, 0..) |at, low, high, axis| {
            if (@min(@abs(at - low), @abs(at - high)) > 1e-4) continue;
            pull[axis] = 0;
            pull[1 - axis] = if (out[1 - axis] > 0) -pulled else pulled;
        }
        return pull;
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
                const vertex = filler.vertexAt(&spots[corner], slope);
                const at = [2]f32{ vertex.at[0], vertex.at[2] };
                if (filler.maker.blended(vertex.of.sheet, at, LooseGround.Sample.insideOf) < -past_most and !filler.goesOnBare(vertex.of.sheet, at)) return error.NoFit;
                try built.vertices.append(built.gpa, vertex);
            }
            try built.indices.append(built.gpa, @intCast(numbers[corner]));
        };
    }

    fn vertexAt(filler: *const Filler, spot: *const Spot, slope: [2]f32) Vertex {
        const maker = filler.maker;
        const at = spot.at;
        const near = maker.nearAt(filler.near, at, slope);
        const apart = 0.002;
        var toward: [2]f32 = @splat(0);
        var from_step: [2]f32 = @splat(0);
        var from_gap: [2]f32 = @splat(0);
        if (@min(near.away, near.gap, near.step_away) < drop_most) for (&toward, &from_step, &from_gap, [_]Vec3{ .{ .x = apart, .y = slope[0] * apart, .z = 0 }, .{ .x = 0, .y = slope[1] * apart, .z = apart } }) |*way, *step_way, *gap_way, by| {
            const after = maker.nearAt(filler.near, at.add(by), slope);
            const before = maker.nearAt(filler.near, at.sub(by), slope);
            if (near.away < drop_most) way.* = (after.away - before.away) / (2 * apart);
            if (near.gap < drop_most) gap_way.* = (after.gap - before.gap) / (2 * apart);
            if (near.step_away < drop_most) step_way.* = (after.step_away - before.step_away) / (2 * apart);
        };
        var vertex: Vertex = .{
            .at = .{ at.x, at.y, at.z },
            .away = @floatCast(near.away),
            .drop = @floatCast(near.drop),
            .step = .of(near.step_away, near.step_drop, from_step),
            .toward = .{ partOf(toward[0]), partOf(toward[1]) },
            .slope = .{ partOf(slope[0] / Vertex.slope_most), partOf(slope[1] / Vertex.slope_most) },
            .of = .{
                .gap = shareOf(1 - @min(near.gap / Vertex.gap_reach, 1)),
                .sheet = @intCast(maker.sheetAt(filler.sheets, at) orelse filler.sheets[0]),
            },
            .from_gap = .{ partOf(from_gap[0]), partOf(from_gap[1]) },
        };
        if (filler.isLedge(spot.*)) onEdge(&vertex, &maker.points.items[spot.point]);
        if (maker.floors.heapAt) |heapAt| if (heapAt(maker.floors.context, vertex.of.sheet, .{ at.x, at.z })) |heap| {
            vertex.heap = heaped(heap, at.y, slope);
        };
        const light: LooseGroundSkinLight = .{ .ground = maker.ground, .sheet = vertex.of.sheet };
        for (&vertex.light, light.offset(.{ at.x, at.z })) |*part, by| part.* = @intFromFloat(@round(by / Vertex.light_part));
        return vertex;
    }

    /// What `heap` makes of a floor at `height` that rises by `slope`.
    fn heaped(heap: Heap, height: f32, slope: [2]f32) Vertex.Heap {
        const own = 1 / @max(1 + heap.told, 0.1);
        const more = (heap.height - height) / heap.depth;
        return .of(own * (1 + more), .{ own * (heap.slope[0] - slope[0]) / heap.depth, own * (heap.slope[1] - slope[1]) / heap.depth });
    }

    /// Right on an edge it is that one alone that counts of its kind.
    fn onEdge(vertex: *Vertex, point: *const Point) void {
        vertex.of.gap = @max(vertex.of.gap, shareOf(point.gap));
        const inward = [2]f32{ -point.out[0], -point.out[1] };
        if (point.step > 0) vertex.step = .of(0, point.step, inward);
        if (point.gap > 0) vertex.from_gap = .{ partOf(inward[0]), partOf(inward[1]) };
        if (point.gap == 1 or (point.drop == 0 and point.gap == 0)) return;
        const falls = point.falls orelse point.out;
        vertex.toward = .{ partOf(-falls[0]), partOf(-falls[1]) };
        vertex.away = 0;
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
        const arena = filler.arena.allocator();
        const first: u32 = @intCast(filler.rings.items.len);
        for (filler.pointsOf(chain), chain.first..) |*point, number| {
            // The one of the top, or the two would come apart.
            const vertex = filler.writtenOf(filler.spot_of_point[number]) orelse return error.NoFit;
            try filler.vertex_of.append(arena, vertex);
            filler.built.vertices.items[first_vertex + vertex].of.is_on_ring = true;
            try filler.rings.append(arena, .{
                .vertex = first_vertex + vertex,
                .out = .{ partOf(point.out[0]), partOf(point.out[1]) },
                .wall = shareOf(point.wall),
                .width = @intFromFloat(@round(std.math.clamp(point.width / Ring.gap_most, 0, 1) * 254)),
                .gap = shareOf(point.gap),
                .over = shareOf(point.over / Ring.over_most),
                .wraps = shareOf(point.wraps),
            });
        }
        if (chain.is_closed) {
            try filler.vertex_of.append(arena, filler.vertex_of.items[first]);
            try filler.rings.append(arena, filler.rings.items[first]);
        }
        try filler.along.append(arena, .{ .first = first, .count = @as(u32, @intCast(filler.rings.items.len)) - first });
    }

    /// The vertex of a spot of an outline, which is that of the first one at its place.
    fn writtenOf(filler: *const Filler, spot: u32) ?u16 {
        const number = filler.numbers[filler.triangulation.firstAt(spot)];
        return if (number == none) null else @intCast(number);
    }

    /// The same where only the sheet ends, straight down, to hide the cracks that rounding may leave there.
    fn addSeam(filler: *Filler, seam: Seam, first_vertex: u32) Error!void {
        const arena = filler.arena.allocator();
        const first: u32 = @intCast(filler.rings.items.len);
        for (seam.first..seam.end + 1) |i| {
            const spot: u32 = if (i < seam.end) @intCast(i) else seam.last;
            const vertex = filler.writtenOf(spot) orelse return error.NoFit;
            try filler.vertex_of.append(arena, vertex);
            filler.built.vertices.items[first_vertex + vertex].of.is_on_ring = true;
            try filler.rings.append(arena, .{ .vertex = first_vertex + vertex, .out = .{ 0, 0 }, .wall = 255, .width = Ring.seam });
        }
        try filler.along.append(arena, .{ .first = first, .count = @as(u32, @intCast(filler.rings.items.len)) - first });
    }

    fn addRuns(filler: *Filler, first: u32, level: u16) std.mem.Allocator.Error!void {
        const built = filler.built;
        const end: u32 = @intCast(built.rings.items.len);
        var at = first;
        while (at + 1 < end) : (at += LooseGroundSkin.run_quads) {
            try built.runs.append(built.gpa, .{ .first = at, .count = @intCast(@min(end - at, LooseGroundSkin.run_quads + 1)), .level = level });
        }
    }
};

const testing = std.testing;

fn isNowhere(_: *const anyopaque, _: [2]f32, _: f32) bool {
    return false;
}

fn isEverywhere(_: *const anyopaque, _: [2]f32, _: f32) bool {
    return true;
}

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
                try edges.append(gpa, .{ .from = first + @as(u32, @intCast(i)), .to = first + @as(u32, @intCast((i + 1) % round.len)), .past = past, .size = @splat(1) });
            }
        }
        const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = sheets, .samples = samples, .outlines = &.{} };
        var made = try make(testing.allocator, &ground, .{ .points = points.items, .edges = edges.items }, .{ .context = &rise, .heightAt = heightAt, .isSolid = isNowhere }, &.init(false));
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

    /// The size of all triangles of a level as seen from above, m^2; each of them must face up.
    fn areaSeen(tried: *const Tried, level: usize) !f32 {
        const skin = &tried.made.skin;
        var sum: f32 = 0;
        for (skin.pieces) |piece| {
            const indices = skin.indices[piece.levels[level].first_index..][0..piece.levels[level].index_count];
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

    /// How many of the sides that sheets leave open at their borders are not there the other way in another, at a level.
    fn seamsUnmet(tried: *const Tried, level: usize) !u32 {
        const skin = &tried.made.skin;
        var sides: std.ArrayList([2][3]f32) = .empty;
        defer sides.deinit(testing.allocator);
        for (skin.pieces) |*piece| for (skin.runs[piece.levels[level].first_run..][0..piece.levels[level].run_count]) |run| {
            const rings = skin.rings[run.first..][0..run.count];
            for (rings[0 .. rings.len - 1], rings[1..]) |*a, *b| if (a.width == Ring.seam) try sides.append(testing.allocator, .{ skin.vertices[a.vertex].at, skin.vertices[b.vertex].at });
        };
        try testing.expect(sides.items.len > 0);
        var unmet: u32 = 0;
        for (sides.items) |side| {
            for (sides.items) |other| {
                if (isSame(side[0], other[1]) and isSame(side[1], other[0])) break;
            } else unmet += 1;
        }
        return unmet;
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
    try testing.expectEqual(0, tried.made.failed_pieces);
    try testing.expectEqual(1, skin.pieces.len);
    try testing.expectApproxEqAbs(0.36, try tried.areaSeen(0), 1e-3);
    for (skin.rings) |ring| {
        const vertex = &skin.vertices[ring.vertex];
        const at = vertex.at;
        const out = [2]f32{ @floatFromInt(ring.out[0]), @floatFromInt(ring.out[1]) };
        try testing.expect((at[0] - 0.6) * out[0] + (at[2] - 0.6) * out[1] > 0);
        try testing.expectApproxEqAbs(at[0] * Tried.rise, at[1], 1e-3);
        try testing.expect(vertex.away < 0.01);
        try testing.expectApproxEqAbs(1, @as(f32, vertex.drop), 0.01);
    }
}

test "what lies at a corner of a crate falls away to both of its sides alike" {
    var tried: Tried = try .init(1, &.{&.{ .{ 0.3, 0.3 }, .{ 0.3, 0.9 }, .{ 0.9, 0.9 }, .{ 0.9, 0.3 } }}, .ledge);
    defer tried.deinit();
    var corners: u32 = 0;
    for (tried.made.skin.vertices) |*vertex| {
        const ways = [2]f32{ if (vertex.at[0] < 0.6) 1 else -1, if (vertex.at[2] < 0.6) 1 else -1 };
        if (@abs(@abs(vertex.at[0] - 0.6) - 0.3) > 1e-4 or @abs(@abs(vertex.at[2] - 0.6) - 0.3) > 1e-4) continue;
        for (vertex.toward, ways) |toward, way| try testing.expectApproxEqAbs(63.5 * way, @as(f32, @floatFromInt(toward)), 1.5);
        corners += 1;
    }
    try testing.expectEqual(4, corners);
}

test "a floor over many sheets with a hole across their borders fits from sheet to sheet" {
    var tried: Tried = try .init(3, &.{
        &.{ .{ 0.2, 0.2 }, .{ 0.2, 3.5 }, .{ 3.5, 3.5 }, .{ 3.5, 0.2 } },
        &.{ .{ 1, 1 }, .{ 1.6, 1 }, .{ 1.6, 1.7 }, .{ 1, 1.7 } },
    }, .ledge);
    defer tried.deinit();
    try testing.expectEqual(0, tried.made.failed_pieces);
    try testing.expectEqual(0, tried.made.open_outlines);
    try testing.expectEqual(9, tried.made.skin.pieces.len);
    for (0..LooseGroundSkin.level_count) |level| {
        // An edge may be off by a tenth of how far its corners are apart, which is half a metre at the last.
        try testing.expectApproxEqAbs(3.3 * 3.3 - 0.6 * 0.7, try tried.areaSeen(level), @as(f32, if (level < 5) 5e-3 else 2e-2));
        // What hangs down there hides the few that differ farther off.
        try testing.expect(try tried.seamsUnmet(level) <= @as(u32, if (level < 3) 0 else 10));
    }
}

test "each level has fewer triangles, closed by its rings, and what it leaves out slides onto what the next one has" {
    var tried: Tried = try .init(1, &.{ &.{ .{ 0.2, 0.2 }, .{ 0.2, 1 }, .{ 1, 1.1 }, .{ 1.1, 0.2 } }, &.{ .{ 0.5, 0.5 }, .{ 0.8, 0.5 }, .{ 0.65, 0.8 } } }, .ledge);
    defer tried.deinit();
    const skin = &tried.made.skin;
    const piece = &skin.pieces[0];
    const vertices = skin.vertices[piece.first_vertex..][0..piece.vertex_count];
    var is_there: [LooseGroundSkin.level_count][4096]bool = @splat(@splat(false));
    for (piece.levels, &is_there) |level, *own| for (skin.indices[level.first_index..][0..level.index_count]) |index| {
        own[index] = true;
    };
    for (vertices, 0..) |*vertex, i| for (0..LooseGroundSkin.level_count) |level| {
        try testing.expectEqual(level <= vertex.of.leaves, is_there[level][i]);
        if (vertex.of.leaves == level) try testing.expect(is_there[level + 1][vertex.onto]);
    };
    for (piece.levels, 0..) |level, number| {
        var sides: std.AutoHashMapUnmanaged([2][3]u32, void) = .empty;
        defer sides.deinit(testing.allocator);
        const indices = skin.indices[level.first_index..][0..level.index_count];
        for (0..indices.len) |i| {
            const next = if (i % 3 == 2) i - 2 else i + 1;
            const side = [2][3]u32{ @bitCast(vertices[indices[i]].at), @bitCast(vertices[indices[next]].at) };
            if (!sides.remove(.{ side[1], side[0] })) try sides.put(testing.allocator, side, {});
        }
        for (skin.runs[level.first_run..][0..level.run_count]) |run| {
            const rings = skin.rings[run.first..][0..run.count];
            try testing.expect(rings[0].width != Ring.seam);
            for (rings[0 .. rings.len - 1], rings[1..]) |*a, *b| {
                const side = [2][3]u32{ @bitCast(skin.vertices[a.vertex].at), @bitCast(skin.vertices[b.vertex].at) };
                if (!std.meta.eql(side[0], side[1])) try testing.expect(sides.remove(side));
            }
        }
        try testing.expectEqual(0, sides.count());
        if (number > 0) try testing.expect(level.index_count < piece.levels[number - 1].index_count);
    }
    try testing.expect(piece.levels[3].index_count * 12 < piece.levels[0].index_count);
}

test "where a sheet ends and the next goes on comes after the edges of each level" {
    var tried: Tried = try .init(3, &.{&.{ .{ 0.2, 0.2 }, .{ 0.2, 3.5 }, .{ 3.5, 3.5 }, .{ 3.5, 0.2 } }}, .ledge);
    defer tried.deinit();
    const skin = &tried.made.skin;
    for (skin.pieces) |*piece| for (piece.levels) |level| {
        try testing.expect(level.seam_count > 0);
        for (skin.runs[level.first_run..][0..level.run_count], 0..) |run, i| {
            for (skin.rings[run.first..][0..run.count]) |ring| try testing.expectEqual(i >= level.edgeCount(), ring.width == Ring.seam);
        }
    };
}

test "a slit in a floor with a step over it, whose two sides lie on each other, is cut" {
    var tried: Tried = try .init(1, &.{&.{ .{ 0.2, 0.2 }, .{ 0.2, 1 }, .{ 1, 1 }, .{ 1, 0.6 }, .{ 0.5, 0.6 }, .{ 0.95, 0.6 }, .{ 0.95, 0.2 } }}, .ledge);
    defer tried.deinit();
    try testing.expectEqual(0, tried.made.failed_pieces);
    try testing.expectApproxEqAbs(0.8 * 0.4 + 0.75 * 0.4, try tried.areaSeen(0), 3e-3);
}

test "two floors at one place that a gap parts are one piece, whose corners each know which of them they are on" {
    var arena_: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_.deinit();
    const arena = arena_.allocator();
    // The first ends at x = 0.6, and the second starts there; the third is far over them.
    const sheets = [_]LooseGround.Sheet{ .{ .at = .{ 0, 0 }, .base = 0 }, .{ .at = .{ 0, 0 }, .base = 0 }, .{ .at = .{ 0, 0 }, .base = 2 } };
    const samples = try arena.alloc(LooseGround.Sample, sheets.len * LooseGround.samples_per_sheet);
    for (samples, 0..) |*sample, i| {
        const x = (@as(f32, @floatFromInt(i % LooseGround.samples_per_sheet % LooseGround.sheet_side)) - 1) * 0.08;
        const inside = switch (i / LooseGround.samples_per_sheet) {
            0 => 0.6 - x,
            1 => x - 0.6,
            else => 1,
        };
        sample.* = .{ .height = 0, .inside = @floatCast(inside), .inside_other = 1, .light = .{ 0, 0 } };
    }
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = samples, .outlines = &.{} };
    const points = [_]Vec3{ .{ .x = 0.2, .y = 0, .z = 0.2 }, .{ .x = 0.2, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 0.2 } };
    const edges = [_]Edge{ .{ .from = 0, .to = 1, .past = .ledge, .size = @splat(1) }, .{ .from = 1, .to = 2, .past = .ledge, .size = @splat(1) }, .{ .from = 2, .to = 3, .past = .ledge, .size = @splat(1) }, .{ .from = 3, .to = 0, .past = .ledge, .size = @splat(1) } };
    const flat = struct {
        fn heightAt(_: *const anyopaque, _: [2]f32, _: f32, _: f32) ?f32 {
            return 0;
        }
    };
    var made = try make(testing.allocator, &ground, .{ .points = &points, .edges = &edges }, .{ .context = &ground, .heightAt = flat.heightAt, .isSolid = isNowhere }, &.init(false));
    defer made.deinit();
    try made.skin.validate(sheets.len);
    try testing.expectEqual(2, made.skin.pieces.len);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 1 }, made.skin.by_sheet);
    for (made.skin.vertices[0..made.skin.pieces[0].vertex_count]) |*vertex| if (@abs(vertex.at[0] - 0.6) > 1e-3) try testing.expectEqual(@as(u20, @intFromBool(vertex.at[0] > 0.6)), vertex.of.sheet);
}

/// A flat floor with a slope up to it that goes a little way under it first, which is how the eaves of two roofs meet.
const Tucked = struct {
    /// Where the slope starts and where it is as high, how far the floor over it goes, and where the slope ends under that.
    const low_x = 0.5;
    const joined_x = 0.8;
    const over_z = 0.3;
    const under_z = 0.4;

    fn slopeAt(x: f32) f32 {
        return 1 - (joined_x - x);
    }

    fn insideOf(sheet: usize, x: f32, z: f32) f32 {
        if (sheet == 0) return if (x < joined_x) z - over_z else 1;
        return if (x < joined_x) @min(under_z - z, x - low_x) else -1;
    }

    /// `context` is whether all is the other way round along x.
    fn heightAt(context: *const anyopaque, at: [2]f32, near: f32, apart: f32) ?f32 {
        const is_mirrored: *const bool = @ptrCast(context);
        const x = if (is_mirrored.*) LooseGround.sheet_quads * 0.08 - at[0] else at[0];
        var best: ?f32 = null;
        for ([_]f32{ 1, slopeAt(x) }, 0..) |height, sheet| {
            if (insideOf(sheet, x, at[1]) < 0 or @abs(height - near) > @min(apart, if (best) |found| @abs(found - near) else apart)) continue;
            best = height;
        }
        return best;
    }
};

test "a slope that goes a little way under the edge of a floor it leads up to ends below that edge, either way round" {
    const size = LooseGround.sheet_quads * 0.08;
    const sheets = [_]LooseGround.Sheet{ .{ .at = .{ 0, 0 }, .base = 1 }, .{ .at = .{ 0, 0 }, .base = 0.5 } };
    const corners = [_]Vec3{
        .{ .x = 1.2, .y = 1, .z = 0.1 },                        .{ .x = Tucked.joined_x, .y = 1, .z = 0.1 },
        .{ .x = Tucked.low_x, .y = 0.7, .z = 0.1 },             .{ .x = Tucked.low_x, .y = 0.7, .z = Tucked.under_z },
        .{ .x = Tucked.joined_x, .y = 1, .z = Tucked.under_z }, .{ .x = Tucked.joined_x, .y = 1, .z = Tucked.over_z },
        .{ .x = 0.1, .y = 1, .z = Tucked.over_z },              .{ .x = 0.1, .y = 1, .z = 1 },
        .{ .x = 1.2, .y = 1, .z = 1 },
    };
    for ([_]bool{ false, true }) |is_mirrored| {
        var tried: Tried = .{ .arena = .init(testing.allocator), .made = undefined };
        errdefer tried.arena.deinit();
        const arena = tried.arena.allocator();
        const samples = try arena.alloc(LooseGround.Sample, sheets.len * LooseGround.samples_per_sheet);
        for (samples, 0..) |*sample, i| {
            const sheet = i / LooseGround.samples_per_sheet;
            const at = i % LooseGround.samples_per_sheet;
            const along = (@as(f32, @floatFromInt(at % LooseGround.sheet_side)) - 1) * 0.08;
            const x = if (is_mirrored) size - along else along;
            const z = (@as(f32, @floatFromInt(at / LooseGround.sheet_side)) - 1) * 0.08;
            sample.* = .{ .height = @floatCast(if (sheet == 0) 0 else Tucked.slopeAt(x) - 0.5), .inside = @floatCast(Tucked.insideOf(sheet, x, z)), .inside_other = 1, .light = .{ 0, 0 } };
        }
        var points: [corners.len]Vec3 = corners;
        var edges: [corners.len]Edge = undefined;
        for (&points, &edges, 0..) |*point, *edge, i| {
            if (is_mirrored) point.x = size - point.x;
            const next = (i + 1) % corners.len;
            edge.* = .{ .from = @intCast(if (is_mirrored) next else i), .to = @intCast(if (is_mirrored) i else next), .past = if (i == 3) .wall else .ledge, .size = @splat(0.3) };
        }
        const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = samples, .outlines = &.{} };
        tried.made = try make(testing.allocator, &ground, .{ .points = &points, .edges = &edges }, .{ .context = &is_mirrored, .heightAt = Tucked.heightAt, .isSolid = isNowhere }, &.init(false));
        defer tried.deinit();
        try tried.made.skin.validate(sheets.len);
        try testing.expectEqual(0, tried.made.open_outlines);
        try testing.expectEqual(0, tried.made.failed_pieces);
        const flat = 0.4 * 0.9;
        const over = 0.7 * (1 - Tucked.over_z);
        const slope = (Tucked.joined_x - Tucked.low_x) * (Tucked.over_z - 0.1);
        try testing.expectApproxEqAbs(flat + over + slope, try tried.areaSeen(0), 3e-3);
        // The slope is seen up to the edge above it, as low as it is.
        var lowest: f32 = 1;
        for (tried.made.skin.vertices) |*vertex| lowest = @min(lowest, vertex.at[1]);
        try testing.expectApproxEqAbs(0.7, lowest, 1e-3);
    }
}

test "a corner at the edge of a step is on that step, not on the next one" {
    const sheets = [_]LooseGround.Sheet{ .{ .at = .{ 0, 0 }, .base = 0 }, .{ .at = .{ 0, 0 }, .base = 0.2 } };
    var samples: [sheets.len * LooseGround.samples_per_sheet]LooseGround.Sample = undefined;
    for (&samples, 0..) |*sample, i| {
        const x = (@as(f32, @floatFromInt(i % LooseGround.samples_per_sheet % LooseGround.sheet_side)) - 1) * 0.08;
        const inside = if (i < LooseGround.samples_per_sheet) x - 0.6 else 0.6 - x;
        sample.* = .{ .height = 0, .inside = @floatCast(inside), .inside_other = 1, .light = .{ 0, 0 } };
    }
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const maker: LooseGroundSkinMaker = .{ .arena = testing.failing_allocator, .ground = &ground, .floors = undefined };
    for ([_]f32{ 0.5, 0.6, 0.62 }) |x| try testing.expectEqual(1, maker.sheetAt(&.{ 0, 1 }, .{ .x = x, .y = 0.2, .z = 0.5 }));
    for ([_]f32{ 0.58, 0.6, 0.7 }) |x| try testing.expectEqual(0, maker.sheetAt(&.{ 0, 1 }, .{ .x = x, .y = 0, .z = 0.5 }));
    try testing.expectEqual(null, maker.sheetAt(&.{ 0, 1 }, .{ .x = 0.5, .y = 1, .z = 0.5 }));
}

test "a sheet that ends as nothing gets any farther has a mesh if its floor goes on, and none if that does not" {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = undefined;
    for (&samples, 0..) |*sample, i| {
        const x = (@as(f32, @floatFromInt(i % LooseGround.sheet_side)) - 1) * 0.08;
        sample.* = .{ .height = 0, .inside = @floatCast(0.6 - x), .inside_other = 1, .light = .{ 0, 0 } };
    }
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 0 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const floor = struct {
        fn heightAt(goes_on: *const anyopaque, at: [2]f32, _: f32, _: f32) ?f32 {
            return if (at[0] < 0.6 or @as(*const bool, @ptrCast(goes_on)).*) 0 else null;
        }
    };
    for ([_]bool{ true, false }) |goes_on| {
        var made = try make(testing.allocator, &ground, .{ .points = &.{}, .edges = &.{} }, .{ .context = &goes_on, .heightAt = floor.heightAt, .isSolid = isNowhere }, &.init(false));
        defer made.deinit();
        try testing.expectEqual(@intFromBool(goes_on), made.skin.pieces.len);
    }
}

test "a hole within a sheet that has no other edge is found, and one without any is whole and fits those next to it" {
    var tried: Tried = try .init(1, &.{&.{ .{ 0.4, 0.4 }, .{ 0.8, 0.4 }, .{ 0.8, 0.8 }, .{ 0.4, 0.8 } }}, .wall);
    defer tried.deinit();
    try testing.expectEqual(1, tried.made.skin.pieces.len);
    try testing.expectApproxEqAbs(1.28 * 1.28 - 0.16, try tried.areaSeen(0), 2e-3);

    // Only the one in the middle has an edge.
    var whole: Tried = try .init(3, &.{&.{ .{ 1.7, 1.7 }, .{ 2.1, 1.7 }, .{ 2.1, 2.1 }, .{ 1.7, 2.1 } }}, .ledge);
    defer whole.deinit();
    try testing.expectEqual(9, whole.made.skin.pieces.len);
    for (0..LooseGroundSkin.level_count) |level| {
        try testing.expectApproxEqAbs(9 * 1.28 * 1.28 - 0.16, try whole.areaSeen(level), 2e-2);
        // All but those round the whole of it.
        if (level == 0) try testing.expectEqual(3 * 4 * 32, try whole.seamsUnmet(level));
    }
}

test "steps and deep edges near each other are told apart, and a step knows of one beside it that drops less" {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = @splat(.{ .height = 0, .inside = 1, .inside_other = 1, .light = .{ 0, 0 } });
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 0 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const points = [_]Vec3{ .{ .x = 0.2, .y = 0, .z = 0.2 }, .{ .x = 0.2, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 0.2 } };
    // The side at x = 0.2 is beside a ramp, 0.05 to 0.1 m lower, that at z = 0.2 on a stair, and the others drop far.
    const edges = [_]Edge{ .{ .from = 0, .to = 1, .past = .ledge, .size = .{ 0.05, 0.1 } }, .{ .from = 1, .to = 2, .past = .ledge, .size = @splat(0.8) }, .{ .from = 2, .to = 3, .past = .ledge, .size = @splat(0.8) }, .{ .from = 3, .to = 0, .past = .ledge, .size = @splat(0.2) } };
    const flat = struct {
        fn heightAt(_: *const anyopaque, _: [2]f32, _: f32, _: f32) ?f32 {
            return 0;
        }
    };
    var made = try make(testing.allocator, &ground, .{ .points = &points, .edges = &edges }, .{ .context = &ground, .heightAt = flat.heightAt, .isSolid = isNowhere }, &.init(false));
    defer made.deinit();
    var on_ramp: usize = 0;
    var on_stair: usize = 0;
    for (made.skin.rings) |*ring| {
        const vertex = &made.skin.vertices[ring.vertex];
        const at = vertex.at;
        // Round a corner it goes over from one side to the other.
        if (@abs(at[0] - 0.2) < 1e-3 and at[2] > 0.25 and at[2] < 0.95) {
            // What it is away from the far side, 0.8 m off, and from the end at z = 1.
            try testing.expect(vertex.away > 0.04);
            try testing.expectApproxEqAbs(0.05 + 0.05 * (at[2] - 0.2) / 0.8, vertex.step.dropOf(), 0.002);
            on_ramp += 1;
        }
        if (@abs(at[2] - 0.2) < 1e-3 and at[0] > 0.25 and at[0] < 0.95) {
            try testing.expectApproxEqAbs(@min(0.05 + drop_rises * (at[0] - 0.2), 0.2), vertex.step.dropOf(), 0.01);
            try testing.expectApproxEqAbs(0.2, @as(f32, @floatFromInt(ring.over)) / 255 * Ring.over_most, 0.01);
            on_stair += 1;
        }
    }
    try testing.expect(on_ramp > 20 and on_stair > 20);
}

test "what wraps round an edge ends toward a wall flush with it, but not toward one that goes on past it" {
    var samples: [LooseGround.samples_per_sheet]LooseGround.Sample = @splat(.{ .height = 0, .inside = 1, .inside_other = 1, .light = .{ 0, 0 } });
    const sheets = [_]LooseGround.Sheet{.{ .at = .{ 0, 0 }, .base = 0 }};
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = &sheets, .samples = &samples, .outlines = &.{} };
    const points = [_]Vec3{ .{ .x = 0.2, .y = 0, .z = 0.2 }, .{ .x = 0.2, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 0.2 } };
    // A wall at x = 0.2.
    const edges = [_]Edge{ .{ .from = 0, .to = 1, .past = .wall }, .{ .from = 1, .to = 2, .past = .ledge, .size = @splat(1) }, .{ .from = 2, .to = 3, .past = .ledge, .size = @splat(1) }, .{ .from = 3, .to = 0, .past = .ledge, .size = @splat(1) } };
    const flat = struct {
        fn heightAt(_: *const anyopaque, _: [2]f32, _: f32, _: f32) ?f32 {
            return 0;
        }
    };
    for ([_]bool{ true, false }) |is_flush| {
        var made = try make(testing.allocator, &ground, .{ .points = &points, .edges = &edges }, .{ .context = &ground, .heightAt = flat.heightAt, .isSolid = if (is_flush) isNowhere else isEverywhere }, &.init(false));
        defer made.deinit();
        var ending: usize = 0;
        for (made.skin.rings) |*ring| {
            const at = made.skin.vertices[ring.vertex].at;
            const away = @min(std.math.hypot(at[0] - 0.2, at[2] - 0.2), std.math.hypot(at[0] - 0.2, at[2] - 1));
            if (!is_flush or away > flush_reach) try testing.expectEqual(255, ring.wraps);
            if (is_flush and away < 1e-3) try testing.expectEqual(0, ring.wraps);
            // Nothing between an edge and a wall that would stick out from there.
            if (is_flush and away < 1e-3) try testing.expect(ring.wall == 0 or ring.wall == 255);
            ending += @intFromBool(ring.wraps < 255);
        }
        try testing.expect(if (is_flush) ending > 20 else ending == 0);
    }
}

test "an edge between a step and a deep one takes away no more than either" {
    var before: f32 = 0;
    for (0..100) |i| {
        const drop = 0.01 * @as(f32, @floatFromInt(i));
        var point: Point = .{ .at = .zero, .out = .{ 1, 0 }, .wall = 0, .gap = 0, .over = drop, .width = 0 };
        point.dropBy(drop);
        try testing.expectApproxEqAbs(drop, point.drop + point.step, 1e-5);
        try testing.expect(@abs(point.drop - before) < 0.08);
        before = point.drop;
    }
}

test "a vertex takes off what the samples say of a heap, and has the heap's own height and slope instead" {
    // 0.1 m over the floor, where the samples already say a quarter more.
    const packed_heap = Filler.heaped(.{ .height = 1.3, .slope = .{ 0.5, -1 }, .depth = 0.2, .told = 0.25 }, 1.2, .{ 1, 0 });
    const by_samples = 0.2 * 1.25;
    const share = @as(f32, @floatFromInt(packed_heap.share)) / std.math.maxInt(u12) * Vertex.Heap.share_most;
    try std.testing.expectApproxEqAbs(0.2 + 0.1, by_samples * share, 1e-3);
    for ([_]i10{ packed_heap.rises_x, packed_heap.rises_z }, [_]f32{ 0.5 - 1, -1 }) |rises, expected| {
        try std.testing.expectApproxEqAbs(expected, by_samples * @as(f32, @floatFromInt(rises)) / std.math.maxInt(i10) * Vertex.Heap.rise_most, 0.01);
    }
}

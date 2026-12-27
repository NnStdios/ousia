//! Which cells of a `LooseGround` there are, and which have work to do. Cells
//! come in tiles, made where something was pressed in: one for all of a sheet,
//! and near the camera finer ones for parts of it. A tile at rest is in no
//! list. No Vulkan.

const std = @import("std");
const core = @import("core");
const LooseGround = @import("LooseGround.zig");

const Press = LooseGround.Press;
const Sheet = LooseGround.Sheet;
const Vec3 = core.math.Vec3;

/// Free with `deinit`. Main thread only.
pub const LooseGroundTiles = @This();

/// Cells along each side of a tile. Must match `tile_cells` in `shaders/loose_ground.slang`.
pub const tile_cells = 32;
/// The most tiles there can be; those farthest away go first.
pub const slots_max = 2704;
/// How many steps a tile goes on sliding after something was pressed into it or beside it.
const settle_steps = 60;
/// How long after its last change a tile is still moved toward what its cells hold, s. By then nothing is left to see of it.
const ease_seconds = 0.25;
/// How far floors may be higher or lower than a press and still take it, m. Must match `press_height` in `shaders/loose_ground_sim.slang`.
const press_height = 0.6;
/// Tiles are given what was laid on top in steps of this, m, all the same ones, or edges would
/// show between them; what is drawn has the rest added (`LooseTiles.readDrawn` in `shaders/loose_ground.slang`).
const laid_step = 0.002;
/// How much the depth has to change, m, before tiles are given it.
const depth_step = 0.002;
/// How many tiles are given either in a frame.
const changed_per_frame = 192;

/// No tile.
pub const none = std.math.maxInt(u32);

/// One tile of a list for the GPU; must match `Job` in `shaders/loose_ground_sim.slang`.
pub const Job = extern struct {
    sheet: u32,
    slot: u32,
    /// Which part of the sheet, along x and z.
    part: [2]u32,
    cell_size: f32,
    /// Its presses among the plan's.
    first_press: u32 = 0,
    press_count: u32 = 0,
    /// 1 to empty it first.
    reset: u32 = 0,
    /// The slots of the tiles around it, by `Sheet.neighbors`, or `none`.
    around: [8]u32,
    /// A bit for each of those that slides too.
    sliding: u32 = 0,
    /// How much was laid on top since it was last given some, m.
    fill: f32 = 0,
    /// 1 where what is pressed in was there before, so is shown at once.
    jumps: u32 = 0,
    /// 1 to be shown as its cells hold it from now on.
    arrives: u32 = 0,
};

const Key = struct {
    sheet: u32,
    /// 0 for all of the sheet, else 1 more than the part's index, row by row.
    part: u32,

    const per_sheet = LooseGround.fine_parts_max * LooseGround.fine_parts_max + 1;

    fn index(key: Key) usize {
        return @as(usize, key.sheet) * per_sheet + key.part;
    }
};

const Tile = struct {
    key: Key,
    /// Everything pressed into it has to be pressed in again.
    stale: bool = true,
    /// How many more steps it slides.
    steps: u8 = 0,
    /// How much longer what is shown of it moves, s.
    easing: f32 = 0,
    /// Its place in `stamped` while planning.
    job: u32 = none,
    /// `Moment.laid` and `depth` as its cells have them.
    laid: f32 = 0,
    depth: f32 = 0,

    fn wake(tile: *Tile) void {
        tile.steps = settle_steps;
        tile.easing = ease_seconds;
    }
};

gpa: std.mem.Allocator,
ground: LooseGround,
/// How far a sheet's floor goes down and up, world m.
bounds: [][2]f32,
/// The first sheet at a place, and for each sheet the next at the same place.
places: std.AutoHashMapUnmanaged([2]i32, u32) = .empty,
next_there: []u32,
/// By slot; null where none is.
tiles: []?Tile,
/// The slot of every tile there may be, by `Key.index`, or `none`. A hash map gets
/// slower with every tile that goes, until asking for one it lacks looks through all of it.
slots: []u32,
/// The slots by how far their tiles are, the farthest last; made for a frame once there is no room, else empty.
by_distance: std.ArrayList(u32) = .empty,
free: std.ArrayList(u32) = .empty,
/// By sheet, what was pressed into it, the oldest first, as indices of presses.
pressed: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList(u32)) = .empty,
/// Where the camera was when the tiles near it were last looked for.
looked_from: ?Vec3 = null,
/// Of the last `Moment`.
eye: Vec3 = .zero,
/// Where to go on giving tiles what was laid.
change_next: usize = 0,
/// What the last `plan` found: the tiles to press into, those that slide,
/// and those whose picture changed.
stamped: std.ArrayList(Job) = .empty,
sliding: std.ArrayList(Job) = .empty,
changed: std.ArrayList(Job) = .empty,
/// Indices of presses, which `Job.first_press` is an index into.
press_indices: std.ArrayList(u32) = .empty,

/// None pressed yet. `ground` must be valid.
pub fn init(gpa: std.mem.Allocator, ground: LooseGround) std.mem.Allocator.Error!LooseGroundTiles {
    const bounds = try gpa.alloc([2]f32, ground.sheets.len);
    errdefer gpa.free(bounds);
    const next_there = try gpa.alloc(u32, ground.sheets.len);
    errdefer gpa.free(next_there);
    const tiles = try gpa.alloc(?Tile, slots_max);
    errdefer gpa.free(tiles);
    @memset(tiles, null);
    const slots = try gpa.alloc(u32, ground.sheets.len * Key.per_sheet);
    errdefer gpa.free(slots);
    @memset(slots, none);
    var result: LooseGroundTiles = .{ .gpa = gpa, .ground = ground, .bounds = bounds, .next_there = next_there, .tiles = tiles, .slots = slots };
    errdefer result.by_distance.deinit(gpa);
    try result.by_distance.ensureTotalCapacity(gpa, slots_max);
    errdefer result.places.deinit(gpa);
    errdefer result.free.deinit(gpa);
    try result.places.ensureTotalCapacity(gpa, @intCast(ground.sheets.len));
    for (ground.sheets, bounds, next_there, 0..) |*sheet, *bound, *next, i| {
        var low = std.math.floatMax(f32);
        var high = -std.math.floatMax(f32);
        for (ground.samplesOf(i)) |sample| {
            if (sample.inside <= 0) continue;
            low = @min(low, sample.height);
            high = @max(high, sample.height);
        }
        bound.* = if (low > high) .{ sheet.base, sheet.base } else .{ sheet.base + low, sheet.base + high };
        const entry = result.places.getOrPutAssumeCapacity(sheet.at);
        next.* = if (entry.found_existing) entry.value_ptr.* else none;
        entry.value_ptr.* = @intCast(i);
    }
    try result.free.ensureTotalCapacity(gpa, slots_max);
    var slot: u32 = slots_max;
    while (slot > 0) : (slot -= 1) result.free.appendAssumeCapacity(slot - 1);
    return result;
}

pub fn deinit(tiles: *LooseGroundTiles) void {
    const gpa = tiles.gpa;
    tiles.smooth();
    tiles.pressed.deinit(gpa);
    gpa.free(tiles.bounds);
    gpa.free(tiles.next_there);
    gpa.free(tiles.tiles);
    tiles.places.deinit(gpa);
    gpa.free(tiles.slots);
    tiles.by_distance.deinit(gpa);
    tiles.free.deinit(gpa);
    tiles.stamped.deinit(gpa);
    tiles.sliding.deinit(gpa);
    tiles.changed.deinit(gpa);
    tiles.press_indices.deinit(gpa);
}

/// Forgets all presses, and their tiles.
pub fn smooth(tiles: *LooseGroundTiles) void {
    for (tiles.pressed.values()) |*list| list.deinit(tiles.gpa);
    tiles.pressed.clearRetainingCapacity();
    tiles.clear();
}

/// How much of `State.laid` the cells of tiles are given by then.
pub fn laidInCells(laid: f32) f32 {
    return @floor(laid / laid_step) * laid_step;
}

/// Writes by slot how much the cells of its tile were given, into as many as there are slots.
pub fn writeLaid(tiles: *const LooseGroundTiles, out: []f32) void {
    for (tiles.tiles, out) |*slot, *laid| laid.* = if (slot.*) |*tile| tile.laid else 0;
}

/// Has every tile made again, as when it is to slide in another way.
pub fn restart(tiles: *LooseGroundTiles) void {
    for (tiles.tiles) |*slot| if (slot.*) |*tile| {
        tile.stale = true;
    };
}

/// Has the ground cut into other fine parts, with nothing pressed in.
pub fn setFineParts(tiles: *LooseGroundTiles, parts: u32) void {
    tiles.smooth();
    tiles.ground.fine_parts = parts;
}

/// Forgets the first `count` presses. What they left stays until its tile is made anew.
pub fn forget(tiles: *LooseGroundTiles, count: u32) void {
    var i: usize = 0;
    while (i < tiles.pressed.count()) {
        const list = &tiles.pressed.values()[i];
        const gone = std.sort.lowerBound(u32, list.items, count, order);
        list.replaceRangeAssumeCapacity(0, gone, &.{});
        for (list.items) |*index| index.* -= count;
        if (list.items.len > 0) {
            i += 1;
            continue;
        }
        list.deinit(tiles.gpa);
        tiles.pressed.swapRemoveAt(i);
    }
}

fn order(wanted: u32, index: u32) std.math.Order {
    return std.math.order(wanted, index);
}

/// The slot of the tile for all of `sheet`, or of its fine `part`; `none` without one.
pub fn slotOf(tiles: *const LooseGroundTiles, sheet: u32, part: ?usize) u32 {
    return tiles.slotAt(.{ .sheet = sheet, .part = if (part) |index| @intCast(index + 1) else 0 });
}

fn slotAt(tiles: *const LooseGroundTiles, key: Key) u32 {
    return tiles.slots[key.index()];
}

/// The fine parts of `sheet`, a bit each, row by row, into which anything was pressed
/// or slid; all of them where it is known only for the whole sheet, as that is too far away for fine ones.
pub fn touchedParts(tiles: *const LooseGroundTiles, sheet: u32) u64 {
    if (tiles.slotOf(sheet, null) == none) return 0;
    var touched: u64 = 0;
    for (0..tiles.ground.fine_parts * tiles.ground.fine_parts) |part| {
        if (tiles.slotOf(sheet, part) != none) touched |= @as(u64, 1) << @intCast(part);
    }
    return if (touched == 0) std.math.maxInt(u64) else touched;
}

/// Those of a sheet's `parts` by `parts` parts, each `size` m long, that lie from `low` to `high`, m from its corner; as `touchedParts` has them.
pub fn partsIn(low: [2]f32, high: [2]f32, size: f32, parts: u32) u64 {
    const from = [2]usize{ partAt(low[0], size, parts), partAt(low[1], size, parts) };
    const to = [2]usize{ partAt(high[0] - size * 0.01, size, parts), partAt(high[1] - size * 0.01, size, parts) };
    var found: u64 = 0;
    for (from[1]..to[1] + 1) |z| for (from[0]..to[0] + 1) |x| {
        found |= @as(u64, 1) << @intCast(z * parts + x);
    };
    return found;
}

fn partAt(along: f32, size: f32, parts: u32) usize {
    return @intFromFloat(std.math.clamp(@floor(along / size), 0, @as(f32, @floatFromInt(parts - 1))));
}

/// What `plan` is told of the frame.
pub const Moment = struct {
    eye: Vec3,
    /// Of sliding.
    steps: u32,
    /// Since the last.
    seconds: f32,
    /// Whether there are finer cells near the camera.
    fine: bool = true,
    /// By `laidInCells`.
    laid: f32 = 0,
    depth: f32 = 0,
};

/// Lists the work of a frame, `presses[new_first..]` having come since the
/// last. Then notes it as done.
pub fn plan(tiles: *LooseGroundTiles, presses: []const Press, new_first: u32, moment: Moment) std.mem.Allocator.Error!void {
    const gpa = tiles.gpa;
    for ([_]*std.ArrayList(Job){ &tiles.stamped, &tiles.sliding, &tiles.changed }) |list| {
        list.clearRetainingCapacity();
        try list.ensureTotalCapacity(gpa, tiles.tiles.len);
    }
    tiles.press_indices.clearRetainingCapacity();
    tiles.by_distance.clearRetainingCapacity();
    tiles.eye = moment.eye;
    for (tiles.tiles) |*slot| if (slot.*) |*tile| {
        tile.job = none;
    };
    for (presses[new_first..], new_first..) |*press, i| try tiles.take(press, @intCast(i), &moment);
    try tiles.followEye(presses, &moment);
    // Those woken may need tiles of their own, which must be there before any is listed.
    for (0..tiles.tiles.len) |slot| {
        const tile = tiles.tiles[slot] orelse continue;
        if (tiles.isPressedInto(tile, presses, new_first)) try tiles.wake(tile.key, &moment);
    }
    for (0..tiles.tiles.len) |slot| if (tiles.tiles[slot] != null) try tiles.listPresses(@intCast(slot), presses, new_first, &moment);
    tiles.listChanged(&moment);
    for (tiles.tiles, 0..) |*slot, i| if (slot.*) |*tile| {
        const slides = moment.steps > 0 and tile.steps > 0;
        if (slides) {
            var job = tiles.jobOf(@intCast(i));
            for (job.around, 0..) |beside, bit| if (beside != none and tiles.tiles[beside].?.steps > 0) {
                job.sliding |= @as(u32, 1) << @intCast(bit);
            };
            tiles.sliding.appendAssumeCapacity(job);
        }
        if (slides or tile.job != none or tile.easing > 0 or tiles.isBesideStamped(tile.key)) {
            var job = tiles.jobOf(@intCast(i));
            tile.easing = if (slides) ease_seconds else @max(tile.easing - moment.seconds, 0);
            job.arrives = @intFromBool(tile.easing == 0);
            tiles.changed.appendAssumeCapacity(job);
        }
    };
    for (tiles.tiles) |*slot| if (slot.*) |*tile| {
        tile.stale = false;
        if (moment.steps > 0) tile.steps -|= @intCast(@min(moment.steps, settle_steps));
    };
}

/// Notes a new press for the sheets it reaches, and makes the tiles it needs.
fn take(tiles: *LooseGroundTiles, press: *const Press, index: u32, moment: *const Moment) std.mem.Allocator.Error!void {
    const out = press.reachOut();
    const size = tiles.ground.sheetSize();
    const low = [2]i32{ placeAt(press.at.x - out - tiles.ground.origin[0], size), placeAt(press.at.z - out - tiles.ground.origin[1], size) };
    const high = [2]i32{ placeAt(press.at.x + out - tiles.ground.origin[0], size), placeAt(press.at.z + out - tiles.ground.origin[1], size) };
    var z = low[1];
    while (z <= high[1]) : (z += 1) {
        var x = low[0];
        while (x <= high[0]) : (x += 1) {
            var sheet = tiles.places.get(.{ x, z }) orelse none;
            while (sheet != none) : (sheet = tiles.next_there[sheet]) {
                const bound = tiles.bounds[sheet];
                const down = if (press.ball) press.radius() + moment.depth else press_height;
                const up = if (press.ball) press.radius() else press_height;
                if (press.at.y < bound[0] - up or press.at.y > bound[1] + down) continue;
                const entry = try tiles.pressed.getOrPutValue(tiles.gpa, sheet, .empty);
                try entry.value_ptr.append(tiles.gpa, index);
                try tiles.ensure(.{ .sheet = sheet, .part = 0 });
                if (moment.fine) try tiles.ensureParts(sheet, press, moment);
            }
        }
    }
}

fn placeAt(along: f32, size: f32) i32 {
    // Nothing is this far off.
    return @intFromFloat(std.math.clamp(@floor(along / size), -1 << 20, 1 << 20));
}

/// Makes the fine tiles of `sheet` near the camera that `press` reaches.
fn ensureParts(tiles: *LooseGroundTiles, sheet: u32, press: *const Press, moment: *const Moment) std.mem.Allocator.Error!void {
    for (0..tiles.ground.fine_parts * tiles.ground.fine_parts) |part| {
        const key: Key = .{ .sheet = sheet, .part = @intCast(part + 1) };
        if (tiles.isNear(key, moment.eye, 0) and tiles.reaches(press, key)) try tiles.ensure(key);
    }
}

/// Once the camera moved, makes the fine tiles that came near, and frees those that are no more.
fn followEye(tiles: *LooseGroundTiles, presses: []const Press, moment: *const Moment) std.mem.Allocator.Error!void {
    const step = tiles.partSize() / 2;
    if (moment.fine) if (tiles.looked_from) |from| if (@abs(from.x - moment.eye.x) < step and @abs(from.z - moment.eye.z) < step) return;
    tiles.looked_from = if (moment.fine) moment.eye else null;
    for (tiles.tiles, 0..) |slot, i| if (slot) |tile| {
        if (tile.key.part != 0 and (!moment.fine or !tiles.isNear(tile.key, moment.eye, tiles.partSize()))) tiles.drop(@intCast(i));
    };
    // It may list some of those.
    tiles.by_distance.clearRetainingCapacity();
    if (!moment.fine) return;
    const reach = tiles.ground.fine_reach + tiles.ground.sheetSize();
    for (tiles.pressed.keys(), tiles.pressed.values()) |sheet, list| {
        const corner = tiles.ground.cornerOf(&tiles.ground.sheets[sheet]);
        const half = tiles.ground.sheetSize() / 2;
        if (@abs(corner[0] + half - moment.eye.x) > reach + half or @abs(corner[1] + half - moment.eye.z) > reach + half) continue;
        for (list.items) |index| try tiles.ensureParts(sheet, &presses[index], moment);
    }
}

fn partSize(tiles: *const LooseGroundTiles) f32 {
    return tiles.ground.sheetSize() / @as(f32, @floatFromInt(tiles.ground.fine_parts));
}

/// Its corner with the lowest x and z, and how long its sides are, world m.
fn squareOf(tiles: *const LooseGroundTiles, key: Key) struct { [2]f32, f32 } {
    const corner = tiles.ground.cornerOf(&tiles.ground.sheets[key.sheet]);
    if (key.part == 0) return .{ corner, tiles.ground.sheetSize() };
    const size = tiles.partSize();
    const part = tiles.partOf(key);
    return .{ .{ corner[0] + size * @as(f32, @floatFromInt(part[0])), corner[1] + size * @as(f32, @floatFromInt(part[1])) }, size };
}

fn partOf(tiles: *const LooseGroundTiles, key: Key) [2]u32 {
    if (key.part == 0) return .{ 0, 0 };
    return .{ (key.part - 1) % tiles.ground.fine_parts, (key.part - 1) / tiles.ground.fine_parts };
}

/// Whether any of a fine tile is within the reach of fine ones, and `slack` m.
fn isNear(tiles: *const LooseGroundTiles, key: Key, eye: Vec3, slack: f32) bool {
    const corner, const size = tiles.squareOf(key);
    const reach = tiles.ground.fine_reach + slack;
    const x = @max(corner[0] - eye.x, eye.x - corner[0] - size);
    const z = @max(corner[1] - eye.z, eye.z - corner[1] - size);
    return @max(x, z) <= reach;
}

fn reaches(tiles: *const LooseGroundTiles, press: *const Press, key: Key) bool {
    const corner, const size = tiles.squareOf(key);
    const out = press.reachOut();
    return press.at.x + out >= corner[0] and press.at.x - out <= corner[0] + size and press.at.z + out >= corner[1] and press.at.z - out <= corner[1] + size;
}

/// Makes the tile unless it is there, or there is no room and it is farther away than all others.
fn ensure(tiles: *LooseGroundTiles, key: Key) std.mem.Allocator.Error!void {
    if (tiles.slotAt(key) != none) return;
    if (tiles.free.items.len == 0) tiles.makeRoom(key);
    if (tiles.free.items.len == 0) return;
    const slot = tiles.free.pop().?;
    tiles.tiles[slot] = .{ .key = key };
    tiles.slots[key.index()] = slot;
    if (tiles.by_distance.items.len == 0) return;
    const place = std.sort.upperBound(u32, tiles.by_distance.items, Distance{ .tiles = tiles, .of = tiles.distanceTo(key) }, Distance.order);
    tiles.by_distance.insertAssumeCapacity(place, slot);
}

const Distance = struct {
    tiles: *const LooseGroundTiles,
    of: f32,

    fn order(wanted: Distance, slot: u32) std.math.Order {
        return std.math.order(wanted.of, wanted.tiles.distanceTo(wanted.tiles.tiles[slot].?.key));
    }
};

/// Drops the tile farthest from the eye, if `wanted` is nearer.
fn makeRoom(tiles: *LooseGroundTiles, wanted: Key) void {
    if (tiles.by_distance.items.len == 0) {
        for (tiles.tiles, 0..) |slot, i| if (slot != null) tiles.by_distance.appendAssumeCapacity(@intCast(i));
        std.mem.sortUnstable(u32, tiles.by_distance.items, tiles, isNearer);
    }
    const farthest = tiles.by_distance.getLast();
    if (tiles.distanceTo(tiles.tiles[farthest].?.key) <= tiles.distanceTo(wanted)) return;
    _ = tiles.by_distance.pop();
    tiles.drop(farthest);
}

fn isNearer(tiles: *const LooseGroundTiles, a: u32, b: u32) bool {
    return tiles.distanceTo(tiles.tiles[a].?.key) < tiles.distanceTo(tiles.tiles[b].?.key);
}

/// From where `plan` was last told the eye is.
fn distanceTo(tiles: *const LooseGroundTiles, key: Key) f32 {
    const eye = tiles.eye;
    const corner, const size = tiles.squareOf(key);
    return std.math.hypot(corner[0] + size / 2 - eye.x, corner[1] + size / 2 - eye.z);
}

fn drop(tiles: *LooseGroundTiles, slot: u32) void {
    tiles.slots[tiles.tiles[slot].?.key.index()] = none;
    tiles.tiles[slot] = null;
    tiles.free.appendAssumeCapacity(slot);
}

fn clear(tiles: *LooseGroundTiles) void {
    for (0..tiles.tiles.len) |slot| if (tiles.tiles[slot] != null) tiles.drop(@intCast(slot));
    tiles.looked_from = null;
}

/// Whether a press that is new to `tile` reaches it.
fn isPressedInto(tiles: *const LooseGroundTiles, tile: Tile, presses: []const Press, new_first: u32) bool {
    const list = tiles.pressed.getPtr(tile.key.sheet) orelse return false;
    const from = if (tile.stale) 0 else std.sort.lowerBound(u32, list.items, new_first, order);
    for (list.items[from..]) |index| if (tiles.reaches(&presses[index], tile.key)) return true;
    return false;
}

/// Has the tile and those around it slide for a while.
fn wake(tiles: *LooseGroundTiles, key: Key, moment: *const Moment) std.mem.Allocator.Error!void {
    const own = tiles.slotAt(key);
    if (own != none) tiles.tiles[own].?.wake();
    for (0..Sheet.neighbors.len) |side| {
        const beside = tiles.keyBeside(key, side) orelse continue;
        if (beside.part != 0) {
            if (!tiles.isNear(beside, moment.eye, 0)) continue;
            // What is drawn finely is found by its coarse tile.
            try tiles.ensure(.{ .sheet = beside.sheet, .part = 0 });
        }
        try tiles.ensure(beside);
        const slot = tiles.slotAt(beside);
        if (slot != none) tiles.tiles[slot].?.wake();
    }
}

/// The tile as fine as `key` on that side of it; null where the ground ends.
fn keyBeside(tiles: *const LooseGroundTiles, key: Key, side: usize) ?Key {
    const to = Sheet.neighbors[side];
    const parts: i32 = if (key.part == 0) 1 else @intCast(tiles.ground.fine_parts);
    const part = tiles.partOf(key);
    var over: [2]i32 = undefined;
    var within: [2]i32 = undefined;
    for (&over, &within, part, to) |*sheet, *inside, from, step| {
        const at = @as(i32, @intCast(from)) + step;
        sheet.* = @divFloor(at, parts);
        inside.* = @mod(at, parts);
    }
    const index: u32 = if (key.part == 0) 0 else @intCast(within[1] * parts + within[0] + 1);
    if (over[0] == 0 and over[1] == 0) return .{ .sheet = key.sheet, .part = index };
    for (Sheet.neighbors, tiles.ground.sheets[key.sheet].links) |way, link| {
        if (way[0] == over[0] and way[1] == over[1]) return if (link == Sheet.none) null else .{ .sheet = link, .part = index };
    }
    unreachable; // one step leads at most one sheet on
}

/// Lists the tile at `slot` with the presses it has to take, if there are any or it is new.
fn listPresses(tiles: *LooseGroundTiles, slot: u32, presses: []const Press, new_first: u32, moment: *const Moment) std.mem.Allocator.Error!void {
    const tile = &tiles.tiles[slot].?;
    const first: u32 = @intCast(tiles.press_indices.items.len);
    if (tiles.pressed.getPtr(tile.key.sheet)) |list| {
        const from = if (tile.stale) 0 else std.sort.lowerBound(u32, list.items, new_first, order);
        for (list.items[from..]) |index| {
            if (tiles.reaches(&presses[index], tile.key)) try tiles.press_indices.append(tiles.gpa, index);
        }
    }
    const count: u32 = @as(u32, @intCast(tiles.press_indices.items.len)) - first;
    if (count == 0 and !tile.stale) return;
    const is_old = count > 0 and tiles.press_indices.items[first] < new_first;
    tiles.listFor(slot, moment, first, count);
    tiles.stamped.items[tile.job].jumps = @intFromBool(is_old);
}

/// Lists the tile at `slot` to be given what was laid, and `count` presses.
fn listFor(tiles: *LooseGroundTiles, slot: u32, moment: *const Moment, first: u32, count: u32) void {
    const tile = &tiles.tiles[slot].?;
    var job = tiles.jobOf(slot);
    job.first_press = first;
    job.press_count = count;
    job.reset = @intFromBool(tile.stale);
    job.fill = @max(moment.laid - tile.laid, 0);
    tile.laid = moment.laid;
    tile.depth = moment.depth;
    tile.job = @intCast(tiles.stamped.items.len);
    tiles.stamped.appendAssumeCapacity(job);
}

/// Lists some of the tiles that were not given what was laid since, or lie on ground of another depth.
fn listChanged(tiles: *LooseGroundTiles, moment: *const Moment) void {
    var left: u32 = changed_per_frame;
    for (0..tiles.tiles.len) |i| {
        const slot = (tiles.change_next + i) % tiles.tiles.len;
        const tile = &(tiles.tiles[slot] orelse continue);
        if (tile.job != none) continue;
        if (moment.laid == tile.laid and @abs(moment.depth - tile.depth) < depth_step) continue;
        tiles.listFor(@intCast(slot), moment, 0, 0);
        left -= 1;
        if (left > 0) continue;
        tiles.change_next = slot + 1;
        return;
    }
}

fn jobOf(tiles: *const LooseGroundTiles, slot: u32) Job {
    const key = tiles.tiles[slot].?.key;
    var around: [Sheet.neighbors.len]u32 = undefined;
    for (&around, 0..) |*beside, side| beside.* = if (tiles.keyBeside(key, side)) |other| tiles.slotAt(other) else none;
    _, const size = tiles.squareOf(key);
    return .{ .sheet = key.sheet, .slot = slot, .part = tiles.partOf(key), .cell_size = size / tile_cells, .around = around };
}

/// Whether what is drawn of the tile reaches into one that was just stamped.
fn isBesideStamped(tiles: *const LooseGroundTiles, key: Key) bool {
    if (tiles.stamped.items.len == 0) return false;
    for (0..Sheet.neighbors.len) |side| {
        const beside = tiles.keyBeside(key, side) orelse continue;
        const slot = tiles.slotAt(beside);
        if (slot != none and tiles.tiles[slot].?.job != none) return true;
    }
    return false;
}

const testing = std.testing;

/// Two storeys of 3 by 1 sheets, 3 m apart, each linked along x. Free with `freeGround`.
fn testGround() !LooseGround {
    const sheets = try testing.allocator.alloc(Sheet, 6);
    errdefer testing.allocator.free(sheets);
    for (sheets, 0..) |*sheet, i| {
        const x = i % 3;
        sheet.* = .{ .at = .{ @intCast(x), 0 }, .base = 3 * @as(f32, @floatFromInt(i / 3)) };
        if (x > 0) sheet.links[3] = @intCast(i - 1);
        if (x < 2) sheet.links[4] = @intCast(i + 1);
    }
    const samples = try testing.allocator.alloc(LooseGround.Sample, sheets.len * LooseGround.samples_per_sheet);
    @memset(samples, .{ .height = 0, .inside = 1, .ledge = 1, .drop = 0, .light = .{ 0, 0 } });
    const outlines = try testing.allocator.alloc(LooseGround.Outline, sheets.len);
    @memset(outlines, .{ .low = 0, .high = 0, .errors = @splat(0), .covered = std.math.maxInt(u64) });
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = sheets, .samples = samples, .outlines = outlines };
    try ground.validate();
    return ground;
}

fn freeGround(ground: *const LooseGround) void {
    testing.allocator.free(ground.sheets);
    testing.allocator.free(ground.samples);
    testing.allocator.free(ground.outlines);
}

fn testPress(x: f32, y: f32) Press {
    return .{ .at = .{ .x = x, .y = y, .z = 0.6 }, .half_width = 0.05, .half_length = 0.05, .share = 1 };
}

const far: Vec3 = .{ .x = 100, .y = 0, .z = 0 };
const near: Vec3 = .{ .x = 2, .y = 1.7, .z = 0.6 };

test "nothing is kept until something is pressed in, which wakes its tile and those around for a while" {
    const ground = try testGround();
    defer freeGround(&ground);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    try tiles.plan(&.{}, 0, .{ .eye = far, .steps = 1, .seconds = 1 });
    try testing.expectEqual(0, tiles.changed.items.len);
    const presses = [_]Press{testPress(1.9, 0)};
    try tiles.plan(&presses, 0, .{ .eye = far, .steps = 1, .seconds = 1 });
    // Its own and both beside it, on its storey only.
    try testing.expectEqual(3, tiles.sliding.items.len);
    try testing.expectEqual(none, tiles.slotOf(4, null));
    for (1..settle_steps) |_| {
        try tiles.plan(&presses, 1, .{ .eye = far, .steps = 1, .seconds = 1 });
        try testing.expectEqual(0, tiles.stamped.items.len);
        try testing.expectEqual(3, tiles.sliding.items.len);
    }
    try tiles.plan(&presses, 1, .{ .eye = far, .steps = 1, .seconds = 1 });
    try testing.expectEqual(0, tiles.sliding.items.len);
    for (tiles.changed.items) |job| try testing.expectEqual(1, job.arrives);
    try tiles.plan(&presses, 1, .{ .eye = far, .steps = 1, .seconds = 1 });
    try testing.expectEqual(0, tiles.changed.items.len);
}

test "sliding tiles know which of those around them slide, so that none is lost over the edge" {
    const ground = try testGround();
    defer freeGround(&ground);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    try tiles.plan(&.{ testPress(1.3, 0), testPress(1.9, 3) }, 0, .{ .eye = near, .steps = 1, .seconds = 1 });
    try testing.expect(tiles.sliding.items.len > 12);
    for (tiles.sliding.items) |job| for (job.around, 0..) |beside, side| {
        const slides = for (tiles.sliding.items) |other| {
            if (other.slot != beside) continue;
            // It sees this one on its other side.
            try testing.expectEqual(job.slot, other.around[Sheet.opposite(side)]);
            break true;
        } else false;
        try testing.expectEqual(slides, job.sliding >> @intCast(side) & 1 != 0);
    };
}

test "fine tiles come with the camera, with every press in them in order, and go when it leaves" {
    const ground = try testGround();
    defer freeGround(&ground);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    const presses = [_]Press{ testPress(1.9, 0), testPress(0.2, 0), testPress(1.91, 0) };
    try tiles.plan(&presses, 0, .{ .eye = far, .steps = 0, .seconds = 1 });
    const part = 1 * 4 + 1;
    try testing.expectEqual(none, tiles.slotOf(1, part));
    try tiles.plan(&presses, 3, .{ .eye = near, .steps = 0, .seconds = 1 });
    const slot = tiles.slotOf(1, part);
    const job = for (tiles.stamped.items) |job| {
        if (job.slot == slot) break job;
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(1, job.reset);
    try testing.expectEqual([2]u32{ 1, 1 }, job.part);
    try testing.expectEqualSlices(u32, &.{ 0, 2 }, tiles.press_indices.items[job.first_press..][0..job.press_count]);
    try tiles.plan(&presses, 3, .{ .eye = far, .steps = 0, .seconds = 1 });
    try testing.expectEqual(none, tiles.slotOf(1, part));
    try testing.expect(tiles.slotOf(1, null) != none);
}

test "what is laid on top reaches every tile once, and presses nothing in again" {
    const ground = try testGround();
    defer freeGround(&ground);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    const presses = [_]Press{testPress(1.9, 0)};
    try tiles.plan(&presses, 0, .{ .eye = far, .steps = 0, .seconds = 1 });
    const before = tiles.stamped.items.len;
    try tiles.plan(&presses, 1, .{ .eye = far, .steps = 0, .seconds = 1, .laid = 0.004 });
    try testing.expectEqual(before, tiles.stamped.items.len);
    for (tiles.stamped.items) |job| {
        try testing.expectEqual(0, job.reset + job.press_count);
        try testing.expectApproxEqAbs(0.004, job.fill, 1e-6);
    }
    try tiles.plan(&presses, 1, .{ .eye = far, .steps = 0, .seconds = 1, .laid = 0.004 });
    try testing.expectEqual(0, tiles.changed.items.len);
}

test "tiles are given what is laid in the same steps, whenever they were made" {
    const ground = try testGround();
    defer freeGround(&ground);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    const presses = [_]Press{ testPress(0.2, 0), testPress(4.1, 0) };
    try tiles.plan(presses[0..1], 0, .{ .eye = far, .steps = 0, .seconds = 1, .laid = laidInCells(0.0101) });
    try tiles.plan(&presses, 1, .{ .eye = far, .steps = 0, .seconds = 1, .laid = laidInCells(0.0119) });
    var laid: [slots_max]f32 = undefined;
    tiles.writeLaid(&laid);
    for (tiles.tiles, laid) |slot, given| try testing.expectApproxEqAbs(if (slot != null) @as(f32, 0.01) else 0, given, 1e-6);
    try tiles.plan(&presses, 2, .{ .eye = far, .steps = 0, .seconds = 1, .laid = laidInCells(0.0119) });
    try testing.expectEqual(0, tiles.changed.items.len);
    try tiles.plan(&presses, 2, .{ .eye = far, .steps = 0, .seconds = 1, .laid = laidInCells(0.0121) });
    try testing.expect(tiles.changed.items.len > 0);
}

test "forgotten presses leave the others in their places" {
    const ground = try testGround();
    defer freeGround(&ground);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    const presses = [_]Press{ testPress(0.2, 0), testPress(1.9, 0), testPress(1.91, 0) };
    try tiles.plan(&presses, 0, .{ .eye = far, .steps = 0, .seconds = 1 });
    tiles.forget(2);
    tiles.restart();
    try tiles.plan(presses[2..], 1, .{ .eye = far, .steps = 0, .seconds = 1 });
    var count: u32 = 0;
    for (tiles.stamped.items) |job| count += job.press_count;
    try testing.expectEqual(1, count);
}

test "once there is no room for more, those nearest to the eye have it, and each is found by its place" {
    const across = 60;
    const gpa = testing.allocator;
    const sheets = try gpa.alloc(Sheet, across * across);
    defer gpa.free(sheets);
    for (sheets, 0..) |*sheet, i| sheet.* = .{ .at = .{ @intCast(i % across), @intCast(i / across) }, .base = 0 };
    const samples = try gpa.alloc(LooseGround.Sample, sheets.len * LooseGround.samples_per_sheet);
    defer gpa.free(samples);
    @memset(samples, .{ .height = 0, .inside = 1, .ledge = 1, .drop = 0, .light = .{ 0, 0 } });
    const ground: LooseGround = .{ .origin = .{ 0, 0 }, .sheets = sheets, .samples = samples, .outlines = &.{} };
    var tiles: LooseGroundTiles = try .init(gpa, ground);
    defer tiles.deinit();
    const size = ground.sheetSize();
    const presses = try gpa.alloc(Press, sheets.len);
    defer gpa.free(presses);
    // The farthest first, so that nearer ones have to take their room.
    for (presses, 0..) |*press, i| {
        const sheet = sheets[sheets.len - 1 - i];
        press.* = testPress((@as(f32, @floatFromInt(sheet.at[0])) + 0.5) * size, 0);
        press.at.z = (@as(f32, @floatFromInt(sheet.at[1])) + 0.5) * size;
    }
    try tiles.plan(presses, 0, .{ .eye = .zero, .steps = 0, .seconds = 1, .fine = false });
    try testing.expectEqual(0, tiles.free.items.len);
    var farthest: f32 = 0;
    var nearest_left: f32 = std.math.floatMax(f32);
    for (0..sheets.len) |i| {
        const key: Key = .{ .sheet = @intCast(i), .part = 0 };
        const slot = tiles.slotAt(key);
        if (slot == none) nearest_left = @min(nearest_left, tiles.distanceTo(key)) else {
            try testing.expectEqual(key, tiles.tiles[slot].?.key);
            farthest = @max(farthest, tiles.distanceTo(key));
        }
    }
    try testing.expect(farthest <= nearest_left);
}

test "what is pressed in is shown bit by bit, but what a new tile finds there at once" {
    const ground = try testGround();
    defer freeGround(&ground);
    var tiles: LooseGroundTiles = try .init(testing.allocator, ground);
    defer tiles.deinit();
    const presses = [_]Press{ testPress(1.9, 0), testPress(1.95, 0) };
    try tiles.plan(presses[0..1], 0, .{ .eye = far, .steps = 0, .seconds = 0.1 });
    try testing.expectEqual(0, tiles.stamped.items[0].jumps);
    try testing.expectEqual(3, tiles.changed.items.len);
    try testing.expectEqual(0, tiles.changed.items[0].arrives);
    // The camera comes near, and so do finer tiles, with an old press and a new one.
    try tiles.plan(&presses, 1, .{ .eye = near, .steps = 0, .seconds = 0.1 });
    for (tiles.stamped.items) |job| if (job.press_count > 0) try testing.expectEqual(@intFromBool(job.part[0] + job.part[1] > 0), job.jumps);
    var frames: usize = 0;
    while (tiles.changed.items.len > 0) : (frames += 1) {
        if (frames == 2) for (tiles.changed.items) |job| try testing.expectEqual(1, job.arrives);
        try tiles.plan(&presses, 2, .{ .eye = near, .steps = 0, .seconds = 0.1 });
    }
    try testing.expectEqual(3, frames);
}

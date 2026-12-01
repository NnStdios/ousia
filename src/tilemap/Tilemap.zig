//! A grid of square tiles with +X right and +Y down, its top-left corner at
//! the origin, read from text with a character per tile.

const std = @import("std");
const Vec2 = @import("core").math.Vec2;

/// Owns its tiles; free with `deinit`.
pub const Tilemap = @This();

/// A tile that is not there.
pub const empty = std.math.maxInt(u16);

/// What a character of a map's text stands for.
pub const Symbol = struct {
    char: u8,
    /// The tile's number, such as its cell in an atlas.
    tile: u16 = empty,
    /// Stops whatever moves with `move`.
    solid: bool = false,
};

pub const ParseError = error{
    /// The text has no tiles.
    EmptyMap,
    /// A line is longer or shorter than the first.
    UnevenRows,
    /// A character is not among the symbols.
    UnknownSymbol,
} || std.mem.Allocator.Error;

/// Where a box ended up.
pub const Moved = struct {
    position: Vec2,
    /// Something solid stopped it, along X or Y.
    hit_x: bool = false,
    hit_y: bool = false,
};

/// How much two edges may overlap and still only touch, in tiles; hides
/// rounding, so a box against a wall slides along it.
const touch_tiles = 1.0 / 1024.0;

width: u32,
height: u32,
/// The side of a tile, in world units.
tile_size: f32,
/// Rows top first.
tiles: []u16,
solid: []bool,
/// The text's characters, laid out as `tiles`; see `find`.
chars: []u8,

/// Reads a map from `text`, a line per row. Trailing empty lines are ignored.
pub fn parse(gpa: std.mem.Allocator, text: []const u8, symbols: []const Symbol, tile_size: f32) ParseError!Tilemap {
    std.debug.assert(tile_size > 0);
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    if (trimmed.len == 0) return error.EmptyMap;
    var chars: std.ArrayList(u8) = .empty;
    defer chars.deinit(gpa);
    var width: usize = 0;
    var rows = std.mem.splitScalar(u8, trimmed, '\n');
    while (rows.next()) |line| {
        const row = std.mem.trimEnd(u8, line, "\r");
        if (row.len == 0 or (chars.items.len > 0 and row.len != width)) return error.UnevenRows;
        width = row.len;
        try chars.appendSlice(gpa, row);
    }
    const count = chars.items.len;
    const tiles = try gpa.alloc(u16, count);
    errdefer gpa.free(tiles);
    const solid = try gpa.alloc(bool, count);
    errdefer gpa.free(solid);
    for (chars.items, tiles, solid) |char, *tile, *is_solid| {
        const symbol = findSymbol(symbols, char) orelse return error.UnknownSymbol;
        tile.* = symbol.tile;
        is_solid.* = symbol.solid;
    }
    return .{
        .width = @intCast(width),
        .height = @intCast(count / width),
        .tile_size = tile_size,
        .tiles = tiles,
        .solid = solid,
        .chars = try chars.toOwnedSlice(gpa),
    };
}

fn findSymbol(symbols: []const Symbol, char: u8) ?Symbol {
    for (symbols) |symbol| {
        if (symbol.char == char) return symbol;
    }
    return null;
}

/// Frees the tiles; `gpa` is the one given to `parse`.
pub fn deinit(map: *Tilemap, gpa: std.mem.Allocator) void {
    gpa.free(map.tiles);
    gpa.free(map.solid);
    gpa.free(map.chars);
    map.* = undefined;
}

/// The map's far corner, in world units.
pub fn size(map: *const Tilemap) Vec2 {
    return .{ .x = @as(f32, @floatFromInt(map.width)) * map.tile_size, .y = @as(f32, @floatFromInt(map.height)) * map.tile_size };
}

/// The tile in a column and row, `empty` outside the map.
pub fn tileAt(map: *const Tilemap, column: i32, row: i32) u16 {
    return map.tiles[map.index(column, row) orelse return empty];
}

/// Whether the tile in a column and row is solid, as everything outside the map is.
pub fn solidAt(map: *const Tilemap, column: i32, row: i32) bool {
    return map.solid[map.index(column, row) orelse return true];
}

fn index(map: *const Tilemap, column: i32, row: i32) ?usize {
    if (column < 0 or row < 0 or column >= map.width or row >= map.height) return null;
    return @as(usize, @intCast(row)) * map.width + @as(usize, @intCast(column));
}

/// The centre of every tile written as `char`, row by row: where a map's
/// text marks a start or an object.
pub fn find(map: *const Tilemap, char: u8) Finder {
    return .{ .map = map, .char = char };
}

pub const Finder = struct {
    map: *const Tilemap,
    char: u8,
    next_index: usize = 0,

    /// The next one's centre, in world units.
    pub fn next(finder: *Finder) ?Vec2 {
        const map = finder.map;
        const found = std.mem.findScalarPos(u8, map.chars, finder.next_index, finder.char) orelse return null;
        finder.next_index = found + 1;
        const column: f32 = @floatFromInt(found % map.width);
        const row: f32 = @floatFromInt(found / map.width);
        return .{ .x = (column + 0.5) * map.tile_size, .y = (row + 0.5) * map.tile_size };
    }
};

/// Moves a box centred on `position` by `delta`, along X and then Y, up to
/// the first solid tile in each. A box already inside solid tiles can leave them.
pub fn move(map: *const Tilemap, position: Vec2, half_size: Vec2, delta: Vec2) Moved {
    const x = map.moveAxis(.x, position, half_size, delta.x);
    const at_x: Vec2 = .{ .x = x.center, .y = position.y };
    const y = map.moveAxis(.y, at_x, half_size, delta.y);
    return .{ .position = .{ .x = x.center, .y = y.center }, .hit_x = x.hit, .hit_y = y.hit };
}

const Axis = enum { x, y };

const AxisMove = struct { center: f32, hit: bool };

fn moveAxis(map: *const Tilemap, axis: Axis, position: Vec2, half_size: Vec2, delta: f32) AxisMove {
    const along, const along_half, const across, const across_half, const count = switch (axis) {
        .x => .{ position.x, half_size.x, position.y, half_size.y, map.width },
        .y => .{ position.y, half_size.y, position.x, half_size.x, map.height },
    };
    if (delta == 0) return .{ .center = along, .hit = false };
    const direction: f32 = std.math.sign(delta);
    // In tiles, and as if moving towards +: mirrored otherwise.
    const edge = (along * direction + along_half) / map.tile_size;
    const target = edge + @abs(delta) / map.tile_size;
    const first_across: i32 = @floor((across - across_half) / map.tile_size + touch_tiles);
    const last_across: i32 = @as(i32, @ceil((across + across_half) / map.tile_size - touch_tiles)) - 1;

    // The tile's near side, in the mirrored direction. Past the map all is solid, so one beyond is enough.
    var near: i32 = @ceil(edge - touch_tiles);
    const near_max: i32 = if (delta > 0) @intCast(count) else 0;
    while (near <= near_max and @as(f32, @floatFromInt(near)) < target) : (near += 1) {
        const tile = if (delta > 0) near else -near - 1;
        var other = first_across;
        while (other <= last_across) : (other += 1) {
            const blocked = switch (axis) {
                .x => map.solidAt(tile, other),
                .y => map.solidAt(other, tile),
            };
            if (!blocked) continue;
            const stop = @as(f32, @floatFromInt(near)) * map.tile_size - along_half;
            return .{ .center = stop * direction, .hit = true };
        }
    }
    return .{ .center = along + delta, .hit = false };
}

const testing = std.testing;

const test_symbols = [_]Symbol{
    .{ .char = '#', .tile = 3, .solid = true },
    .{ .char = '.', .tile = 1 },
    .{ .char = 'o', .tile = 1 },
    .{ .char = ' ' },
};

fn testMap(text: []const u8) !Tilemap {
    return parse(testing.allocator, text, &test_symbols, 16);
}

test "text becomes tiles, solidity, and marked places" {
    var map = try testMap("#.#\r\n#o \r\n\r\n");
    defer map.deinit(testing.allocator);
    try testing.expectEqual(3, map.width);
    try testing.expectEqual(2, map.height);
    try testing.expectEqualSlices(u16, &.{ 3, 1, 3, 3, 1, empty }, map.tiles);
    try testing.expect(map.solidAt(0, 1) and !map.solidAt(1, 1) and map.solidAt(-1, 0) and map.solidAt(0, 2));
    try testing.expectEqual(empty, map.tileAt(3, 0));
    var marks = map.find('o');
    try testing.expectEqual(Vec2{ .x = 24, .y = 24 }, marks.next().?);
    try testing.expectEqual(null, marks.next());
}

test "bad text is refused" {
    try testing.expectError(error.EmptyMap, testMap("\n"));
    try testing.expectError(error.UnevenRows, testMap("##\n#\n"));
    try testing.expectError(error.UnevenRows, testMap("##\n\n##"));
    try testing.expectError(error.UnknownSymbol, testMap("#?"));
}

test "a box stops flush against walls on every side and slides along them" {
    var map = try testMap("#####\n#...#\n#...#\n#...#\n#####");
    defer map.deinit(testing.allocator);
    const half: Vec2 = .{ .x = 5, .y = 5 };
    const centre: Vec2 = .{ .x = 40, .y = 40 };
    for ([_][2]f32{ .{ 100, 59 }, .{ -100, 21 } }) |case| {
        const x = map.move(centre, half, .{ .x = case[0], .y = 0 });
        try testing.expectEqual(Vec2{ .x = case[1], .y = 40 }, x.position);
        try testing.expect(x.hit_x and !x.hit_y);
        const y = map.move(centre, half, .{ .x = 0, .y = case[0] });
        try testing.expectEqual(Vec2{ .x = 40, .y = case[1] }, y.position);
        try testing.expect(y.hit_y and !y.hit_x);
        const slid = map.move(x.position, half, .{ .x = case[0], .y = 7 });
        try testing.expectEqual(Vec2{ .x = case[1], .y = 47 }, slid.position);
        try testing.expect(slid.hit_x and !slid.hit_y);
    }
}

test "a fast box cannot pass through a thin wall" {
    var map = try testMap("..#..");
    defer map.deinit(testing.allocator);
    const right = map.move(.{ .x = 8, .y = 8 }, .{ .x = 4, .y = 4 }, .{ .x = 1000, .y = 0 });
    try testing.expectEqual(28, right.position.x);
    const left = map.move(.{ .x = 72, .y = 8 }, .{ .x = 4, .y = 4 }, .{ .x = -1000, .y = 0 });
    try testing.expectEqual(52, left.position.x);
}

test "a box as wide as a gap fits through it" {
    var map = try testMap("#.#\n#.#\n#.#");
    defer map.deinit(testing.allocator);
    const moved = map.move(.{ .x = 24, .y = 8 }, .{ .x = 8, .y = 8 }, .{ .x = 3, .y = 20 });
    try testing.expectEqual(Vec2{ .x = 24, .y = 28 }, moved.position);
    try testing.expect(moved.hit_x and !moved.hit_y);
}

test "rounding never lets a resting box creep into a wall" {
    var map = try parse(testing.allocator, "#.......#", &test_symbols, 0.7);
    defer map.deinit(testing.allocator);
    const half: Vec2 = .{ .x = 0.23, .y = 0.23 };
    var position: Vec2 = .{ .x = 3, .y = 0.35 };
    for (0..2000) |_| position = map.move(position, half, .{ .x = -0.013, .y = 0 }).position;
    try testing.expectApproxEqAbs(0.93, position.x, 1e-4);
    for (0..2000) |_| position = map.move(position, half, .{ .x = 0.017, .y = 0 }).position;
    try testing.expectApproxEqAbs(8 * 0.7 - 0.23, position.x, 1e-4);
}

test "the map's edge is solid" {
    var map = try testMap("..\n..");
    defer map.deinit(testing.allocator);
    const moved = map.move(.{ .x = 16, .y = 16 }, .{ .x = 4, .y = 4 }, .{ .x = 100, .y = -100 });
    try testing.expectEqual(Vec2{ .x = 28, .y = 4 }, moved.position);
}

test "a box inside a wall can leave it" {
    var map = try testMap("..#.");
    defer map.deinit(testing.allocator);
    const moved = map.move(.{ .x = 40, .y = 8 }, .{ .x = 4, .y = 4 }, .{ .x = 16, .y = 0 });
    try testing.expectEqual(56, moved.position.x);
}

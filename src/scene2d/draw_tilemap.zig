const std = @import("std");
const Vec2 = @import("core").math.Vec2;
const DrawList = @import("renderer").DrawList;
const Tilemap = @import("tilemap").Tilemap;
const Atlas = @import("Atlas.zig");
const Camera2d = @import("Camera2d.zig");

/// Adds the tiles of `map` that `view` sees to `list`, each the cell of
/// `atlas` its number names, tinted by `color`.
pub fn drawTilemap(list: *DrawList, view: Camera2d.View, map: *const Tilemap, atlas: Atlas, color: DrawList.Color) std.mem.Allocator.Error!void {
    const seen = view.bounds();
    const columns = visible(seen.x, seen.width, map.tile_size, map.width);
    const rows = visible(seen.y, seen.height, map.tile_size, map.height);
    for (rows.first..rows.end) |row| {
        for (columns.first..columns.end) |column| {
            const tile = map.tileAt(@intCast(column), @intCast(row));
            if (tile == Tilemap.empty) continue;
            const image = atlas.image(tile);
            try list.addQuad(.{
                .rect = tileRect(view, map.tile_size, column, row),
                .color = color,
                .texture = image.texture,
                .uv = image.uv,
                .rotation = view.rotation,
                .filter = image.filter,
            });
        }
    }
}

const Range = struct { first: usize, end: usize };

/// The tiles of `count` along one side that `start..start + length` reaches.
fn visible(start: f32, length: f32, tile_size: f32, count: u32) Range {
    const end_max: f32 = @floatFromInt(count);
    const first: usize = @floor(std.math.clamp(start / tile_size, 0, end_max));
    const end: usize = @ceil(std.math.clamp((start + length) / tile_size, 0, end_max));
    return .{ .first = first, .end = @max(first, end) };
}

/// Where a tile goes. Upright, its edges are on whole pixels, the same ones
/// its neighbours get, so no line shows between them at any zoom.
fn tileRect(view: Camera2d.View, tile_size: f32, column: usize, row: usize) DrawList.Rect {
    const start: Vec2 = .{ .x = @as(f32, @floatFromInt(column)) * tile_size, .y = @as(f32, @floatFromInt(row)) * tile_size };
    const size: Vec2 = .{ .x = tile_size, .y = tile_size };
    if (view.rotation != 0) return view.contentRect(start.add(size.scale(0.5)), size);
    const from = view.toContent(start);
    const to = view.toContent(.{ .x = @as(f32, @floatFromInt(column + 1)) * tile_size, .y = @as(f32, @floatFromInt(row + 1)) * tile_size });
    const left = @round(from.x);
    const top = @round(from.y);
    return .{ .x = left, .y = top, .width = @round(to.x) - left, .height = @round(to.y) - top };
}

const testing = std.testing;

fn drawn(list: *DrawList, camera: Camera2d) !void {
    var map = try Tilemap.parse(testing.allocator, "####\n#  #\n####", &.{ .{ .char = '#', .tile = 1 }, .{ .char = ' ' } }, 16);
    defer map.deinit(testing.allocator);
    const atlas: Atlas = .{ .texture = .{ .handle = .{ .id = 1 } }, .width = 32, .height = 16, .cell_width = 16, .cell_height = 16 };
    try drawTilemap(list, camera.view(.{ .width = 32, .height = 32 }), &map, atlas, .{ 1, 1, 1, 1 });
}

test "only tiles in view are drawn, and empty ones never" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    try drawn(&list, .{ .position = .{ .x = 16, .y = 16 } });
    try testing.expectEqual(3, list.quads.items.len);
    list.reset(.{ 0, 0, 0, 1 });
    try drawn(&list, .{ .position = .{ .x = 32, .y = 24 }, .zoom = 0.1 });
    try testing.expectEqual(10, list.quads.items.len);
    list.reset(.{ 0, 0, 0, 1 });
    try drawn(&list, .{ .position = .{ .x = -500, .y = 900 } });
    try testing.expectEqual(0, list.quads.items.len);
}

test "neighbouring tiles share an edge at any zoom" {
    for ([_]f32{ 0.37, 1, 1.3, 2.77 }) |zoom| {
        const view = (Camera2d{ .zoom = zoom, .position = .{ .x = 3.1, .y = 5.7 } }).view(.{ .width = 640, .height = 480 });
        for (0..40) |column| {
            const a = tileRect(view, 16, column, 2);
            const b = tileRect(view, 16, column + 1, 2);
            try testing.expectEqual(b.x, a.x + a.width);
        }
    }
}

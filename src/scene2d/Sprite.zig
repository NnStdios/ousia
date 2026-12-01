//! One image in a 2D world. Sprites drawn later cover earlier ones.

const std = @import("std");
const Vec2 = @import("core").math.Vec2;
const renderer = @import("renderer");
const DrawList = renderer.DrawList;
const Camera2d = @import("Camera2d.zig");
const Image = @import("Image.zig");

/// Plain data; does not own its image.
pub const Sprite = @This();

/// Its centre, world units.
position: Vec2,
/// World units.
size: Vec2,
/// Radians, from +X towards +Y (clockwise on screen).
rotation: f32 = 0,
/// Null is a solid rectangle.
image: ?Image = null,
/// Multiplies the image.
color: DrawList.Color = .{ 1, 1, 1, 1 },
/// Mirrored left to right, and top to bottom.
flip_x: bool = false,
flip_y: bool = false,
blend: DrawList.Quad.Blend = .alpha,
/// Draws the sprite instead of its image; see `DrawList.Quad.shader`.
shader: ?renderer.Shader = null,
params: [4]f32 = @splat(0),

/// Adds the sprite to `list` as `view` sees it, unless it is out of view.
pub fn draw(sprite: Sprite, list: *DrawList, view: Camera2d.View) std.mem.Allocator.Error!void {
    const rect = view.contentRect(sprite.position, sprite.size);
    if (!mayBeSeen(rect, view.half_size)) return;
    try list.addQuad(.{
        .rect = rect,
        .color = sprite.color,
        .texture = if (sprite.image) |image| image.texture else null,
        .uv = sprite.uv(),
        .rotation = sprite.rotation + view.rotation,
        .blend = sprite.blend,
        .filter = if (sprite.image) |image| image.filter else .linear,
        .shader = sprite.shader,
        .params = sprite.params,
    });
}

fn uv(sprite: Sprite) DrawList.Rect {
    var rect: DrawList.Rect = if (sprite.image) |image| image.uv else .full_uv;
    if (sprite.flip_x) {
        rect.x += rect.width;
        rect.width = -rect.width;
    }
    if (sprite.flip_y) {
        rect.y += rect.height;
        rect.height = -rect.height;
    }
    return rect;
}

/// Whether `rect`, however turned, reaches the content.
fn mayBeSeen(rect: DrawList.Rect, half_content: Vec2) bool {
    const radius = std.math.hypot(rect.width, rect.height) / 2;
    const x = rect.x + rect.width / 2 - half_content.x;
    const y = rect.y + rect.height / 2 - half_content.y;
    return @abs(x) <= half_content.x + radius and @abs(y) <= half_content.y + radius;
}

const testing = std.testing;
const test_view = (Camera2d{}).view(.{ .width = 200, .height = 100 });

test "a sprite turns with the view and lands around its centre" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const camera: Camera2d = .{ .zoom = 2, .rotation = 0.5 };
    const sprite: Sprite = .{ .position = .{ .x = 0, .y = 0 }, .size = .{ .x = 10, .y = 20 }, .rotation = 0.75 };
    try sprite.draw(&list, camera.view(.{ .width = 200, .height = 100 }));
    const quad = list.quads.items[0];
    try testing.expectEqual(DrawList.Rect{ .x = 90, .y = 30, .width = 20, .height = 40 }, quad.rect);
    try testing.expectEqual(0.25, quad.rotation);
}

test "flipping mirrors the texture, not the quad" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const image: Image = .{ .texture = .{ .handle = .{ .id = 1 } }, .uv = .{ .x = 0.25, .y = 0.5, .width = 0.25, .height = 0.5 } };
    const sprite: Sprite = .{ .position = .{ .x = 0, .y = 0 }, .size = .{ .x = 8, .y = 8 }, .image = image, .flip_x = true, .flip_y = true };
    try sprite.draw(&list, test_view);
    const quad = list.quads.items[0];
    try testing.expectEqual(DrawList.Rect{ .x = 0.5, .y = 1, .width = -0.25, .height = -0.5 }, quad.uv);
    try testing.expect(quad.rect.width > 0 and quad.rect.height > 0);
}

test "only sprites that may be seen are drawn" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const size: Vec2 = .{ .x = 10, .y = 10 };
    for ([_]f32{ -120, -106, 0, 106, 120 }) |x| try (Sprite{ .position = .{ .x = x, .y = 0 }, .size = size }).draw(&list, test_view);
    for ([_]f32{ -70, 70 }) |y| try (Sprite{ .position = .{ .x = 0, .y = y }, .size = size }).draw(&list, test_view);
    try testing.expectEqual(3, list.quads.items.len);
}

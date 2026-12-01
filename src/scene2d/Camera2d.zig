//! Where a 2D world is seen from. `view` turns it into the mapping between
//! the world and the content pixels of a frame.

const std = @import("std");
const Vec2 = @import("core").math.Vec2;
const renderer = @import("renderer");
const Rect = renderer.DrawList.Rect;

/// Plain data; change it freely between frames.
pub const Camera2d = @This();

/// The world point in the middle of the content.
position: Vec2 = .{ .x = 0, .y = 0 },
/// Content pixels per world unit; must be over 0.
zoom: f32 = 1,
/// Turns the camera, radians, from +X towards +Y (clockwise on screen), so
/// the world turns the other way.
rotation: f32 = 0,
/// Keeps the world's origin on a whole content pixel while `rotation` is 0,
/// so pixel art does not shimmer as the camera moves.
snap_to_pixels: bool = true,

/// The camera's view of content `size` pixels large.
pub fn view(camera: Camera2d, size: renderer.scaling.Size) View {
    std.debug.assert(camera.zoom > 0);
    const half: Vec2 = .{ .x = @as(f32, @floatFromInt(size.width)) / 2, .y = @as(f32, @floatFromInt(size.height)) / 2 };
    var result: View = .{
        .origin = .{ .x = 0, .y = 0 },
        .zoom = camera.zoom,
        .rotation = -camera.rotation,
        .sine = @sin(-camera.rotation),
        .cosine = @cos(-camera.rotation),
        .half_size = half,
    };
    result.origin = half.sub(result.toContent(camera.position));
    if (camera.snap_to_pixels and camera.rotation == 0) {
        result.origin = .{ .x = @round(result.origin.x), .y = @round(result.origin.y) };
    }
    return result;
}

/// One frame's mapping between the world and content pixels.
pub const View = struct {
    /// The world's origin, in content pixels.
    origin: Vec2,
    /// Content pixels per world unit.
    zoom: f32,
    /// How far the world is turned on screen, radians, from +X towards +Y.
    rotation: f32,
    sine: f32,
    cosine: f32,
    /// Half the content's size, pixels.
    half_size: Vec2,

    /// The content pixel a world point is at.
    pub fn toContent(self: View, world: Vec2) Vec2 {
        return self.origin.add(.{
            .x = (world.x * self.cosine - world.y * self.sine) * self.zoom,
            .y = (world.x * self.sine + world.y * self.cosine) * self.zoom,
        });
    }

    /// The world point at a content pixel, such as under the cursor.
    pub fn toWorld(self: View, content: Vec2) Vec2 {
        const offset = content.sub(self.origin).scale(1 / self.zoom);
        return .{
            .x = offset.x * self.cosine + offset.y * self.sine,
            .y = offset.y * self.cosine - offset.x * self.sine,
        };
    }

    /// The smallest upright world rectangle holding everything in view.
    pub fn bounds(self: View) Rect {
        const center = self.toWorld(self.half_size);
        const cosine = @abs(self.cosine);
        const sine = @abs(self.sine);
        const half_x = (self.half_size.x * cosine + self.half_size.y * sine) / self.zoom;
        const half_y = (self.half_size.x * sine + self.half_size.y * cosine) / self.zoom;
        return .{ .x = center.x - half_x, .y = center.y - half_y, .width = half_x * 2, .height = half_y * 2 };
    }

    /// The content rectangle of a world one centred on `center`, before the
    /// view's rotation turns it about its own centre.
    pub fn contentRect(self: View, center: Vec2, world_size: Vec2) Rect {
        const size = world_size.scale(self.zoom);
        const middle = self.toContent(center);
        return .{ .x = middle.x - size.x / 2, .y = middle.y - size.y / 2, .width = size.x, .height = size.y };
    }
};

const testing = std.testing;
const test_size: renderer.scaling.Size = .{ .width = 800, .height = 600 };

fn expectNear(want: Vec2, got: Vec2) !void {
    try testing.expectApproxEqAbs(want.x, got.x, 1e-3);
    try testing.expectApproxEqAbs(want.y, got.y, 1e-3);
}

test "the camera's position is in the middle, and zoom scales around it" {
    const camera: Camera2d = .{ .position = .{ .x = 10, .y = 20 }, .zoom = 4 };
    const seen = camera.view(test_size);
    try expectNear(.{ .x = 400, .y = 300 }, seen.toContent(camera.position));
    try expectNear(.{ .x = 404, .y = 308 }, seen.toContent(.{ .x = 11, .y = 22 }));
    try testing.expectEqual(Rect{ .x = -90, .y = -55, .width = 200, .height = 150 }, seen.bounds());
}

test "turning the camera clockwise turns the world the other way" {
    const camera: Camera2d = .{ .rotation = std.math.pi / 2.0 };
    const seen = camera.view(test_size);
    try expectNear(.{ .x = 400, .y = 290 }, seen.toContent(.{ .x = 10, .y = 0 }));
    const bounds = seen.bounds();
    try expectNear(.{ .x = -300, .y = -400 }, .{ .x = bounds.x, .y = bounds.y });
}

test "toWorld undoes toContent" {
    const camera: Camera2d = .{ .position = .{ .x = -7, .y = 3.3 }, .zoom = 2.5, .rotation = 0.7 };
    const seen = camera.view(test_size);
    const point: Vec2 = .{ .x = 12.25, .y = -40 };
    try expectNear(point, seen.toWorld(seen.toContent(point)));
}

test "snapping puts the world's grid on whole pixels" {
    const camera: Camera2d = .{ .position = .{ .x = 10.37, .y = 20.81 }, .zoom = 3 };
    const at = camera.view(.{ .width = 801, .height = 600 }).toContent(.{ .x = 5, .y = 6 });
    try testing.expectEqual(@round(at.x), at.x);
    try testing.expectEqual(@round(at.y), at.y);
}

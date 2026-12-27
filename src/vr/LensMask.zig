//! The parts of an eye's picture its lens never shows, such as the corners,
//! so that nothing need be drawn there: about a tenth of it, and more with a
//! camera that sees past the lens (`EyeView`).

const std = @import("std");
const core = @import("core");
const xr = @import("openxr.zig");
const EyeView = @import("EyeView.zig");
const Session = @import("Session.zig");

const c = xr.c;
const Quat = core.math.Quat;

/// Free with `deinit`. Empty when the runtime knows of none.
pub const LensMask = @This();

pub const Error = xr.Error || std.mem.Allocator.Error;

/// Whole pixels, origin top-left, +Y down.
pub const Rect = struct { x: u32, y: u32, width: u32, height: u32 };

/// How finely what is hidden is cut into rectangles, pixels: small enough to
/// follow a lens' rim, and large enough that a GPU skips whole blocks of it.
const tile_size = 16;
/// Kept past the edge of what a lens shows, as a tangent: a pixel or two, which smooth reads reach.
const rim = 0.003;

gpa: std.mem.Allocator,
/// Right and up of straight ahead, as tangents.
points: [][2]f32,
/// Three of `points` for each hidden triangle.
indices: []u32,

/// What the lens of `eye`, 0 left and 1 right, hides now; `Session.masks_changed` says when to ask anew.
pub fn init(gpa: std.mem.Allocator, session: *const Session, eye: u32) Error!LensMask {
    const get = session.headset.visibility_mask orelse return .{ .gpa = gpa, .points = &.{}, .indices = &.{} };
    const instance = session.headset.instance;
    var found: c.XrVisibilityMaskKHR = .{ .type = c.XR_TYPE_VISIBILITY_MASK_KHR };
    const kind = c.XR_VISIBILITY_MASK_TYPE_HIDDEN_TRIANGLE_MESH_KHR;
    try xr.check(instance, "xrGetVisibilityMaskKHR", get(session.handle, Session.view_type, eye, kind, &found));
    const vertices = try gpa.alloc(c.XrVector2f, found.vertexCountOutput);
    defer gpa.free(vertices);
    const indices = try gpa.alloc(u32, found.indexCountOutput);
    errdefer gpa.free(indices);
    found.vertexCapacityInput = found.vertexCountOutput;
    found.vertices = vertices.ptr;
    found.indexCapacityInput = found.indexCountOutput;
    found.indices = indices.ptr;
    if (vertices.len > 0) try xr.check(instance, "xrGetVisibilityMaskKHR", get(session.handle, Session.view_type, eye, kind, &found));
    for (indices) |index| if (index >= vertices.len) return error.OpenXrFailed;
    const points = try gpa.alloc([2]f32, vertices.len);
    for (points, vertices) |*point, vertex| point.* = .{ vertex.x, vertex.y };
    return .{ .gpa = gpa, .points = points, .indices = indices[0 .. indices.len - indices.len % 3] };
}

pub fn deinit(mask: *LensMask) void {
    mask.gpa.free(mask.points);
    mask.gpa.free(mask.indices);
    mask.* = undefined;
}

/// What of a picture of `size`, drawn with `camera` for a lens showing `fov`
/// to an eye turned as `eye`, that lens never shows. The caller frees it.
pub fn hiddenRects(mask: *const LensMask, gpa: std.mem.Allocator, eye: Quat, fov: EyeView.Fov, camera: EyeView.Camera, size: EyeView.Size) std.mem.Allocator.Error![]Rect {
    const columns = std.math.divCeil(u32, size.width, tile_size) catch unreachable;
    const rows = std.math.divCeil(u32, size.height, tile_size) catch unreachable;
    // Whether each corner of each tile is hidden.
    const corners = try gpa.alloc(bool, (columns + 1) * (rows + 1));
    defer gpa.free(corners);
    const from_camera = camera.pose.rotation.mul(eye.conjugate());
    for (0..rows + 1) |row| for (0..columns + 1) |column| {
        const x = @min(column * tile_size, size.width);
        const y = @min(row * tile_size, size.height);
        const ray = from_camera.rotate(.{
            .x = (2 * share(x, size.width) - 1) * camera.tan_half_width,
            .y = (1 - 2 * share(y, size.height)) * camera.tan_half_height,
            .z = 1,
        });
        corners[row * (columns + 1) + column] = ray.z <= 0 or mask.hides(fov, .{ ray.x / ray.z, ray.y / ray.z });
    };

    var rects: std.ArrayList(Rect) = .empty;
    errdefer rects.deinit(gpa);
    var above: usize = 0;
    for (0..rows) |row| {
        const first_here = rects.items.len;
        const y: u32 = @intCast(row * tile_size);
        const height = @min(tile_size, size.height - y);
        var column: usize = 0;
        while (column < columns) : (column += 1) {
            const start = column;
            while (column < columns and tileHidden(corners, columns + 1, row, column)) column += 1;
            if (column == start) continue;
            const x: u32 = @intCast(start * tile_size);
            const width = @min(@as(u32, @intCast(column * tile_size)), size.width) - x;
            // A row like the one over it only makes that one's rectangle longer.
            for (rects.items[above..first_here]) |*over| {
                if (over.x != x or over.width != width or over.y + over.height != y) continue;
                over.height += height;
                break;
            } else try rects.append(gpa, .{ .x = x, .y = y, .width = width, .height = height });
        }
        // Those the next row cannot make longer go before the others.
        above = keepGrowing(rects.items, above, y + height);
    }
    return rects.toOwnedSlice(gpa);
}

/// Moves the rectangles from `from` on that reach down to `bottom` to the
/// end, and returns where they begin.
fn keepGrowing(rects: []Rect, from: usize, bottom: u32) usize {
    var first = from;
    for (rects[from..], from..) |rect, i| {
        if (rect.y + rect.height == bottom) continue;
        std.mem.swap(Rect, &rects[first], &rects[i]);
        first += 1;
    }
    return first;
}

/// Whether the lens never shows what lies `at`, right and up of straight ahead as tangents.
fn hides(mask: *const LensMask, fov: EyeView.Fov, at: [2]f32) bool {
    if (at[0] < @tan(fov.left) - rim or at[0] > @tan(fov.right) + rim) return true;
    if (at[1] < @tan(fov.down) - rim or at[1] > @tan(fov.up) + rim) return true;
    // Triangles end where the lens does, so a point there is taken from just inside.
    const point: [2]f32 = .{
        std.math.clamp(at[0], @tan(fov.left) + rim, @tan(fov.right) - rim),
        std.math.clamp(at[1], @tan(fov.down) + rim, @tan(fov.up) - rim),
    };
    var i: usize = 0;
    while (i < mask.indices.len) : (i += 3) {
        const corners = [3][2]f32{ mask.points[mask.indices[i]], mask.points[mask.indices[i + 1]], mask.points[mask.indices[i + 2]] };
        if (inside(corners, point)) return true;
    }
    return false;
}

/// Whether `at` is in a triangle, wound either way, or on its edge.
fn inside(corners: [3][2]f32, at: [2]f32) bool {
    var least: f32 = std.math.inf(f32);
    var most: f32 = -std.math.inf(f32);
    for (corners, 0..) |a, k| {
        const b = corners[(k + 1) % 3];
        const side = (b[0] - a[0]) * (at[1] - a[1]) - (b[1] - a[1]) * (at[0] - a[0]);
        least = @min(least, side);
        most = @max(most, side);
    }
    const edge = 1e-6;
    return least >= -edge or most <= edge;
}

/// Lenses show a round area, so with all its corners hidden all of a tile is.
fn tileHidden(corners: []const bool, stride: usize, row: usize, column: usize) bool {
    const at = row * stride + column;
    return corners[at] and corners[at + 1] and corners[at + stride] and corners[at + stride + 1];
}

fn share(at: usize, of: u32) f32 {
    return @as(f32, @floatFromInt(at)) / @as(f32, @floatFromInt(of));
}

const testing = std.testing;

test "the corner a triangle hides, and what the camera sees past the lens, are cut out, and nothing the lens shows" {
    const gpa = testing.allocator;
    // The left lower corner, from the middle of the left edge to the middle of the lower one.
    var points = [_][2]f32{ .{ -1, 0 }, .{ -1, -1 }, .{ 0, -1 } };
    var indices = [_]u32{ 0, 1, 2 };
    const mask: LensMask = .{ .gpa = gpa, .points = &points, .indices = &indices };
    const quarter = std.math.pi / 4.0;
    const fov: EyeView.Fov = .{ .left = -quarter, .right = quarter, .up = quarter, .down = -quarter };
    const eye: Quat = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 1);
    // It sees a quarter more than the lens every way.
    const size: EyeView.Size = .{ .width = 640, .height = 640 };
    const rects = try mask.hiddenRects(gpa, eye, fov, .{ .pose = .{ .rotation = eye }, .tan_half_width = 1.25, .tan_half_height = 1.25 }, size);
    defer gpa.free(rects);

    var hidden: u64 = 0;
    for (rects, 0..) |rect, i| {
        try testing.expect(rect.x + rect.width <= size.width and rect.y + rect.height <= size.height);
        hidden += rect.width * rect.height;
        for (rects[i + 1 ..]) |other| {
            const apart = rect.x + rect.width <= other.x or other.x + other.width <= rect.x or rect.y + rect.height <= other.y or other.y + other.height <= rect.y;
            try testing.expect(apart);
        }
        for ([_]u32{ rect.x, rect.x + rect.width }) |x| for ([_]u32{ rect.y, rect.y + rect.height }) |y| {
            const right = (2 * share(x, size.width) - 1) * 1.25;
            const up = (1 - 2 * share(y, size.height)) * 1.25;
            try testing.expect(@max(@abs(right), @abs(up)) >= 1 or right + up <= -1 + 1e-4);
        };
    }
    // Around the lens 36% of the picture, and an eighth of what is in it.
    const whole = 640.0 * 640.0;
    const all = @as(f64, @floatFromInt(hidden)) / whole;
    try testing.expect(all > 0.34 and all <= 0.36 + 0.64 / 8.0);
    try testing.expect(rects.len < 120);
}

test "without a mask and a camera that sees just what the lens does, nothing is hidden" {
    const mask: LensMask = .{ .gpa = testing.allocator, .points = &.{}, .indices = &.{} };
    const fov: EyeView.Fov = .{ .left = -0.7, .right = 0.7, .up = 0.6, .down = -0.6 };
    const view: EyeView = .init(.{}, fov);
    const size: EyeView.Size = .{ .width = 500, .height = 400 };
    const rects = try mask.hiddenRects(testing.allocator, .identity, fov, .{ .pose = view.pose, .tan_half_width = view.tan_half_width, .tan_half_height = view.tan_half_height }, size);
    defer testing.allocator.free(rects);
    try testing.expectEqual(0, rects.len);
}

//! The order transparent things are drawn in: blended world surfaces, mesh
//! and skinned parts, and sprites in one list, far to near, so each is
//! drawn over everything behind it.

const std = @import("std");
const core = @import("core");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

pub const Kind = enum(u8) { world, mesh, skinned, sprite };

/// One transparent thing in the draw order.
pub const Item = struct {
    kind: Kind,
    layer: DrawList.Layer = .scene,
    /// Of the world's surfaces, the list's mesh or skinned draws, or its sprites.
    index: u32,
    /// Of the draw's parts, for meshes and skinned meshes.
    part: u32 = 0,
    /// Distance along the view direction, m.
    depth: f32,

    /// Far to near, held things after the rest; ties keep the list's order,
    /// so equal depths do not swap from frame to frame.
    fn drawnBefore(_: void, a: Item, b: Item) bool {
        if (a.layer != b.layer) return a.layer == .scene;
        if (a.depth != b.depth) return a.depth > b.depth;
        if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
        if (a.index != b.index) return a.index < b.index;
        return a.part < b.part;
    }
};

/// Appends the transparent things of `list` that `frustum` may see, in
/// draw order as `view` sees them.
pub fn collect(gpa: std.mem.Allocator, items: *std.ArrayList(Item), list: *const DrawList, view: Mat4, frustum: Frustum) std.mem.Allocator.Error!void {
    const start = items.items.len;
    if (list.world) |world| {
        for (world.surfaces, 0..) |*surface, i| {
            if (!surface.material.isTransparent() or !frustum.intersects(surface.bounds)) continue;
            try items.append(gpa, .{ .kind = .world, .index = @intCast(i), .depth = depthOf(view, center(surface.bounds)) });
        }
    }
    for (list.meshes.items, 0..) |draw, i| try appendParts(gpa, items, .mesh, draw, @intCast(i), view);
    for (list.skinned.items, 0..) |skinned, i| try appendParts(gpa, items, .skinned, skinned.draw, @intCast(i), view);
    for (list.sprites.items, 0..) |sprite, i| {
        try items.append(gpa, .{ .kind = .sprite, .index = @intCast(i), .depth = depthOf(view, sprite.position) });
    }
    std.mem.sortUnstable(Item, items.items[start..], {}, Item.drawnBefore);
}

fn appendParts(gpa: std.mem.Allocator, items: *std.ArrayList(Item), kind: Kind, draw: DrawList.MeshDraw, index: u32, view: Mat4) std.mem.Allocator.Error!void {
    const parts = draw.parts orelse return;
    for (parts, 0..) |part, i| {
        if (!part.material.isTransparent()) continue;
        const middle = if (part.bounds) |bounds| center(bounds) else Vec3{ .x = 0, .y = 0, .z = 0 };
        try items.append(gpa, .{
            .kind = kind,
            .layer = draw.layer,
            .index = index,
            .part = @intCast(i),
            .depth = depthOf(view, draw.transform.transformPoint(middle)),
        });
    }
}

fn center(box: Aabb) Vec3 {
    return box.min.add(box.max).scale(0.5);
}

/// View space has +Z forward.
fn depthOf(view: Mat4, point: Vec3) f32 {
    return view.transformPoint(point).z;
}

const testing = std.testing;

const glass: DrawList.Material = .{ .blend = true };
const solid: DrawList.Material = .{};
const looking_along_z: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });

fn testFrustum(view: Mat4) Frustum {
    return .fromViewProjection(view.mul(.perspective(1.5, 1, 0.1)));
}

fn at(z: f32) Mat4 {
    return .fromTranslation(.{ .x = 0, .y = 0, .z = z });
}

fn collectTest(list: *const DrawList, view: Mat4) !std.ArrayList(Item) {
    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(testing.allocator);
    try collect(testing.allocator, &items, list, view, testFrustum(view));
    return items;
}

test "surfaces and sprites are drawn together, far to near" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass }};
    try list.drawMesh(.{ .mesh = undefined, .transform = at(5), .parts = &parts });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 8 }, .size = .{ 1, 1 } });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 2 }, .size = .{ 1, 1 }, .blend = .additive });

    var items = try collectTest(&list, looking_along_z);
    defer items.deinit(testing.allocator);

    try testing.expectEqual(3, items.items.len);
    try testing.expectEqual(Kind.sprite, items.items[0].kind);
    try testing.expectEqual(0, items.items[0].index);
    try testing.expectEqual(Kind.mesh, items.items[1].kind);
    try testing.expectEqual(1, items.items[2].index);
}

test "held things come after the rest, however far" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass }};
    try list.drawMesh(.{ .mesh = undefined, .transform = at(50), .parts = &parts, .layer = .held });
    try list.drawMesh(.{ .mesh = undefined, .transform = at(1), .parts = &parts });

    var items = try collectTest(&list, looking_along_z);
    defer items.deinit(testing.allocator);

    try testing.expectEqual(1, items.items[0].index);
    try testing.expectEqual(.held, items.items[1].layer);
}

test "only transparent parts are listed, sorted by their own boxes" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const near_box: Aabb = .fromCenterHalf(.{ .x = 0, .y = 0, .z = -3 }, .{ .x = 1, .y = 1, .z = 1 });
    const far_box: Aabb = .fromCenterHalf(.{ .x = 0, .y = 0, .z = 3 }, .{ .x = 1, .y = 1, .z = 1 });
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = near_box },
        .{ .first_index = 3, .index_count = 3, .material = &solid, .bounds = far_box },
        .{ .first_index = 6, .index_count = 3, .material = &glass, .bounds = far_box },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = at(5), .parts = &parts });
    try list.drawMesh(.{ .mesh = undefined, .transform = at(4) });

    var items = try collectTest(&list, looking_along_z);
    defer items.deinit(testing.allocator);

    try testing.expectEqual(2, items.items.len);
    try testing.expectEqual(2, items.items[0].part);
    try testing.expectEqual(0, items.items[1].part);
}

test "equal depths keep the list's order" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    for (0..4) |_| try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 3 }, .size = .{ 1, 1 } });

    var items = try collectTest(&list, looking_along_z);
    defer items.deinit(testing.allocator);

    for (items.items, 0..) |item, i| try testing.expectEqual(i, item.index);
}

test "depth is measured along the view, not from the origin" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 8 }, .size = .{ 1, 1 } });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 2 }, .size = .{ 1, 1 } });
    const view: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 10 }, .{ .x = 0, .y = 0, .z = -1 }, .{ .x = 0, .y = 1, .z = 0 });

    var items = try collectTest(&list, view);
    defer items.deinit(testing.allocator);

    try testing.expectEqual(1, items.items[0].index);
}

test "world surfaces out of view or solid are left out" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const ahead: Aabb = .fromCenterHalf(.{ .x = 0, .y = 0, .z = 5 }, .{ .x = 1, .y = 1, .z = 0.1 });
    const behind: Aabb = .fromCenterHalf(.{ .x = 0, .y = 0, .z = -5 }, .{ .x = 1, .y = 1, .z = 0.1 });
    const surfaces = [_]DrawList.World.Surface{
        .{ .first_index = 0, .index_count = 3, .bounds = ahead, .material = &glass },
        .{ .first_index = 0, .index_count = 3, .bounds = behind, .material = &glass },
        .{ .first_index = 0, .index_count = 3, .bounds = ahead, .material = &solid },
    };
    list.world = .{ .mesh = undefined, .surfaces = &surfaces };

    var items = try collectTest(&list, looking_along_z);
    defer items.deinit(testing.allocator);

    try testing.expectEqual(1, items.items.len);
    try testing.expectEqual(Kind.world, items.items[0].kind);
    try testing.expectEqual(0, items.items[0].index);
}

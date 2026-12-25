//! Where particles go among a scene's transparent things. Only the GPU knows
//! where each is, so here are the depths to place them by: those of the
//! surfaces that may be behind one particle and in front of another, and
//! the groups peeled because particles may cross them. Each particle then
//! finds the group it is in (`particleCrossing` in
//! `shaders/particle_model.slang`), or its gap between the rest (`particleGap`).

const std = @import("std");
const core = @import("core");
const transparent_order = @import("transparent_order.zig");
const DrawList = @import("../DrawList.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Item = transparent_order.Item;
const Group = transparent_order.Group;
const Reach = transparent_order.Reach;

/// The most clouds told apart; see `ParticleBursts.clouds`.
pub const clouds_max = 64;
/// The most surfaces particles are placed between; the rest, farther, are
/// drawn before all particles.
pub const boundaries_max = 500;
/// The most groups particles are drawn among the layers of; the rest,
/// farther, are drawn as if no particle crossed them.
pub const crossed_max = 500;

/// A transparent surface, or a batch of groups, particles are drawn before or after.
pub const Boundary = struct {
    /// Of the scene's items: particles farther than `depth` are drawn just before it.
    item: u32,
    /// Distance along the view direction, m.
    depth: f32,
};

/// Appends the boundaries among `items` of `list`, with their `groups`, none
/// where they are not peeled, far to near: the surfaces drawn by themselves
/// and the batches of groups that share pixels with one of `clouds`. Held
/// things are not among them, as they are drawn after all particles.
pub fn appendBoundaries(
    gpa: std.mem.Allocator,
    boundaries: *std.ArrayList(Boundary),
    items: []const Item,
    groups: []const Group,
    clouds: []const Aabb,
    list: *const DrawList,
    view: Mat4,
    view_projection: Mat4,
) std.mem.Allocator.Error!void {
    std.debug.assert(clouds.len <= clouds_max);
    var buffer: [clouds_max]Reach = undefined;
    const reaches = buffer[0..clouds.len];
    for (clouds, reaches) |cloud, *reach| reach.* = .of(cloud, .identity, view, view_projection);
    const start = boundaries.items.len;
    for (items, 0..) |item, i| {
        if (item.layer == .held) break;
        const is_boundary = if (groups.len > 0 and item.group != transparent_order.no_group)
            groups[item.group].first == i and batchOverlapsAny(groups, item.group, reaches)
        else
            item.kind != .sprite and overlapsAny(transparent_order.reachOf(list, item, view, view_projection), reaches);
        if (!is_boundary) continue;
        // Of surfaces a plane parts, the first drawn may have the nearer middle.
        const last = if (boundaries.items.len > start) boundaries.getLast().depth else item.depth;
        try boundaries.append(gpa, .{ .item = @intCast(i), .depth = @min(item.depth, last) });
    }
    const found = boundaries.items.len - start;
    if (found > boundaries_max) boundaries.replaceRangeAssumeCapacity(start, found - boundaries_max, &.{});
}

/// Whether a group of the batch group `leader` leads, if it leads one,
/// shares pixels with one of `others`.
fn batchOverlapsAny(groups: []const Group, leader: u32, others: []const Reach) bool {
    for (groups[leader..]) |group| {
        if (group.batch == leader and overlapsAny(group.reach, others)) return true;
    }
    return false;
}

/// Appends which of `groups` particles may cross, far to near.
pub fn appendCrossed(gpa: std.mem.Allocator, crossed: *std.ArrayList(u32), groups: []const Group) std.mem.Allocator.Error!void {
    const start = crossed.items.len;
    for (groups, 0..) |group, id| if (group.particles) try crossed.append(gpa, @intCast(id));
    const found = crossed.items.len - start;
    if (found > crossed_max) crossed.replaceRangeAssumeCapacity(start, found - crossed_max, &.{});
}

fn overlapsAny(reach: Reach, others: []const Reach) bool {
    for (others) |other| if (reach.overlapsOnScreen(other)) return true;
    return false;
}

const testing = std.testing;
const Vec3 = core.math.Vec3;

const glass: DrawList.Material = .{ .blend = true };
const looking_along_z: Mat4 = .lookTo(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 });
const projected = looking_along_z.mul(.perspective(std.math.pi / 2.0, 1, 0.05));

/// A flat pane at `position`, 1 m wide, that one line of sight crosses once.
const pane_part: DrawList.Part = .{
    .material = &glass,
    .first_index = 0,
    .index_count = 0,
    .bounds = .{ .min = .{ .x = -0.5, .y = -0.5, .z = 0 }, .max = .{ .x = 0.5, .y = 0.5, .z = 0 } },
    .front_layers = 1,
};

fn addPane(list: *DrawList, position: Vec3, layer: DrawList.Layer) !void {
    try list.drawMesh(.{ .mesh = undefined, .transform = .fromTranslation(position), .parts = (&pane_part)[0..1], .layer = layer });
}

fn cloudAt(position: Vec3) Aabb {
    return .fromCenterHalf(position, .{ .x = 0.25, .y = 0.25, .z = 0.25 });
}

const Ordered = struct {
    items: std.ArrayList(Item) = .empty,
    boundaries: std.ArrayList(Boundary) = .empty,

    fn of(list: *const DrawList, clouds: []const Aabb) !Ordered {
        var ordered: Ordered = .{};
        errdefer ordered.deinit();
        try transparent_order.collect(testing.allocator, &ordered.items, list, looking_along_z, projected, .fromViewProjection(projected), .{});
        try appendBoundaries(testing.allocator, &ordered.boundaries, ordered.items.items, &.{}, clouds, list, looking_along_z, projected);
        return ordered;
    }

    fn deinit(ordered: *Ordered) void {
        ordered.items.deinit(testing.allocator);
        ordered.boundaries.deinit(testing.allocator);
    }
};

test "with no glass, particles share one gap" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 5 }, .size = .{ 1, 1 } });
    var ordered: Ordered = try .of(&list, &.{cloudAt(.{ .x = 0, .y = 0, .z = 4 })});
    defer ordered.deinit();
    try testing.expectEqual(0, ordered.boundaries.items.len);
}

test "glass a cloud shares pixels with bounds it, far to near, before or behind" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    try addPane(&list, .{ .x = 0, .y = 0, .z = 3 }, .scene);
    try addPane(&list, .{ .x = 0, .y = 0, .z = 8 }, .scene);
    try addPane(&list, .{ .x = 4, .y = 0, .z = 5 }, .scene);
    try addPane(&list, .{ .x = 0, .y = 0, .z = 1 }, .held);
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 6 }, .size = .{ 1, 1 } });
    var ordered: Ordered = try .of(&list, &.{cloudAt(.{ .x = 0, .y = 0, .z = 5 })});
    defer ordered.deinit();
    const found = ordered.boundaries.items;
    try testing.expectEqual(2, found.len);
    try testing.expectEqual(8, found[0].depth);
    try testing.expectEqual(3, found[1].depth);
    try testing.expectEqual(1, ordered.items.items[found[0].item].index);
    try testing.expectEqual(0, ordered.items.items[found[1].item].index);
}

test "every surface of a group bounds particles where it is not peeled" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    try addPane(&list, .{ .x = 0, .y = 0, .z = 5 }, .scene);
    try addPane(&list, .{ .x = 0, .y = 0, .z = 5.2 }, .scene);
    const items = [_]Item{
        .{ .kind = .mesh, .index = 1, .depth = 5.2, .group = 0 },
        .{ .kind = .mesh, .index = 0, .depth = 5, .group = 0 },
    };
    var boundaries: std.ArrayList(Boundary) = .empty;
    defer boundaries.deinit(testing.allocator);
    try appendBoundaries(testing.allocator, &boundaries, &items, &.{}, &.{cloudAt(.{ .x = 0, .y = 0, .z = 5 })}, &list, looking_along_z, projected);
    try testing.expectEqualSlices(Boundary, &.{ .{ .item = 0, .depth = 5.2 }, .{ .item = 1, .depth = 5 } }, boundaries.items);
}

test "a batch of groups a cloud shares pixels with is one boundary, where it is drawn" {
    const items = [_]Item{
        .{ .kind = .sprite, .index = 0, .depth = 9, .group = 0 },
        .{ .kind = .mesh, .index = 0, .depth = 8, .group = 0 },
        .{ .kind = .mesh, .index = 1, .depth = 7, .group = 1 },
        .{ .kind = .mesh, .index = 2, .depth = 6, .group = 2 },
    };
    const clear_of_it: Reach = .{ .low = @splat(0.8), .high = @splat(0.9), .near = 6, .far = 9, .size = 1 };
    const over_it: Reach = .{ .low = @splat(-0.1), .high = @splat(0.1), .near = 6, .far = 9, .size = 1 };
    const group: Group = .{ .first = 0, .layers = 1, .rest = .none, .glass = true, .sprites = false, .particles = false, .reach = clear_of_it, .bends = true, .batch = 0 };
    var groups: [3]Group = @splat(group);
    groups[1].first = 2;
    groups[1].reach = over_it;
    groups[2].first = 3;
    groups[2].batch = 2;
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    var boundaries: std.ArrayList(Boundary) = .empty;
    defer boundaries.deinit(testing.allocator);
    try appendBoundaries(testing.allocator, &boundaries, &items, &groups, &.{cloudAt(.{ .x = 0, .y = 0, .z = 5 })}, &list, looking_along_z, projected);
    try testing.expectEqualSlices(Boundary, &.{.{ .item = 0, .depth = 9 }}, boundaries.items);
    groups[2].reach = over_it;
    try appendBoundaries(testing.allocator, &boundaries, &items, &groups, &.{cloudAt(.{ .x = 0, .y = 0, .z = 5 })}, &list, looking_along_z, projected);
    try testing.expectEqualSlices(Boundary, &.{ .{ .item = 0, .depth = 9 }, .{ .item = 3, .depth = 6 } }, boundaries.items[1..]);
}

test "of too many groups particles cross, the nearest are kept" {
    const group: Group = .{ .first = 0, .layers = 1, .rest = .none, .glass = true, .sprites = false, .particles = true, .reach = .of(cloudAt(.{ .x = 0, .y = 0, .z = 5 }), .identity, looking_along_z, projected), .bends = true, .batch = 0 };
    var groups: [crossed_max + 3]Group = @splat(group);
    groups[5].particles = false;
    var crossed: std.ArrayList(u32) = .empty;
    defer crossed.deinit(testing.allocator);
    try appendCrossed(testing.allocator, &crossed, &groups);
    try testing.expectEqual(crossed_max, crossed.items.len);
    try testing.expectEqualSlices(u32, &.{ 2, 3, 4, 6 }, crossed.items[0..4]);
    try testing.expectEqual(crossed_max + 2, crossed.items[crossed_max - 1]);
}

test "of too many surfaces, the nearest bound particles" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    for (0..boundaries_max + 20) |i| try addPane(&list, .{ .x = 0, .y = 0, .z = 2 + @as(f32, @floatFromInt(i)) * 0.01 }, .scene);
    var ordered: Ordered = try .of(&list, &.{cloudAt(.{ .x = 0, .y = 0, .z = 4 })});
    defer ordered.deinit();
    const found = ordered.boundaries.items;
    try testing.expectEqual(boundaries_max, found.len);
    try testing.expectEqual(2, found[boundaries_max - 1].depth);
    try testing.expectEqual(20, found[0].item);
}

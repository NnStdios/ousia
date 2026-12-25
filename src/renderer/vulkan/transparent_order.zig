//! The order transparent things are drawn in: blended world surfaces, mesh
//! and skinned parts, and sprites in one list, far to near, so each is
//! drawn over everything behind it. Of surfaces as far away as each other that
//! a plane parts, the one past it is drawn first (`parting`). Things that one such order cannot get
//! right everywhere (concave surfaces, surfaces crossing each other, and
//! sprites and particles crossing them) are put in groups, whose layers are
//! peeled one at a time so they are in order per pixel. Where each particle
//! is only the GPU knows: here are boxes holding them (`clouds`).

const std = @import("std");
const core = @import("core");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const Material = @import("../Material.zig");
const GlassDetail = @import("../GlassDetail.zig");
const parting = @import("parting.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

pub const Kind = enum(u8) { world, mesh, skinned, sprite };

/// `Item.group` of things drawn by themselves.
pub const no_group = std.math.maxInt(u32);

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
    /// Of the scene's groups (see `group`), or `no_group`.
    group: u32 = no_group,
    /// Across its box, its diagonal, m; infinite without one.
    size: f32 = std.math.inf(f32),
    /// View depth of its nearest and farthest points, m; endless without a box.
    nearest: f32 = -std.math.inf(f32),
    far: f32 = std.math.inf(f32),
    /// How far its nearest point may look, in apparent metres (`GlassDetail.apparent`).
    near: f32 = 0,
    /// Whether, as glass, it still bends what is behind it at `near`, or only tints it.
    bends: bool = true,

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

/// What glass gives up with distance, and how far things look.
pub const Distances = struct {
    detail: GlassDetail = .full,
    /// The camera's: one over the tangent of half its vertical field of view.
    projection_scale: f32 = GlassDetail.reference_projection_scale,

    /// `item`'s material's own detail; nothing given up for things that are not glass.
    fn detailOf(distances: Distances, list: *const DrawList, item: Item) GlassDetail {
        if (item.kind == .sprite) return .full;
        const material = materialOf(list, item);
        if (!material.letsLightThrough()) return .full;
        return material.glass_detail.apply(distances.detail);
    }
};

/// Appends the transparent things of `list` that `frustum` may see and
/// that may cover a pixel of the screen `view_projection` draws, in draw
/// order as `view` sees them, with how near each is and whether it bends
/// what is behind it at that distance.
pub fn collect(gpa: std.mem.Allocator, items: *std.ArrayList(Item), list: *const DrawList, view: Mat4, view_projection: Mat4, frustum: Frustum, distances: Distances) std.mem.Allocator.Error!void {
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
    var kept = start;
    for (items.items[start..]) |item| {
        const reach = reachOf(list, item, view, view_projection);
        if (!reach.isOnScreen()) continue;
        var placed = item;
        placed.size = reach.size;
        placed.nearest = reach.near;
        placed.far = reach.far;
        placed.near = GlassDetail.apparent(reach.near, distances.projection_scale, reach.size);
        placed.bends = distances.detailOf(list, item).refraction.amount(placed.near) < 1;
        items.items[kept] = placed;
        kept += 1;
    }
    items.shrinkRetainingCapacity(kept);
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

/// What of a group may be left once its layers are peeled.
pub const Rest = enum {
    /// Nothing: its front layers were all counted.
    none,
    /// Only where a thin spot was missed counting a concave surface's
    /// front layers at load (`Mesh.indexedFrontLayers`).
    unlikely,
    /// Layers past the most allowed, or of surfaces whose front layers are not known.
    likely,
};

/// Transparent things drawn together, their layers peeled one at a time
/// far to near, so they are in order per pixel.
pub const Group = struct {
    /// Of the scene's items, the first in the group: where it is drawn.
    first: u32,
    /// How many layers to peel, at most the most asked for.
    layers: u32,
    /// What may be left once `layers` are peeled, drawn after.
    rest: Rest,
    /// Whether some of its surfaces let light through.
    glass: bool,
    /// Whether sprites cross it, drawn between its layers.
    sprites: bool,
    /// Whether particles may cross it, drawn between its layers.
    particles: bool,
    /// Where its surfaces may be.
    reach: Reach,
    /// Whether some of its glass still bends what is behind it; see `Item.bends`.
    bends: bool,
    /// Of the scene's groups, the first of those drawn together with it,
    /// sharing each layer's pause and copies; its own when it is that one.
    batch: u32,
};

/// The most groups drawn together.
pub const batch_groups_max = 8;

/// What `group` works with; reused from frame to frame. Free with `deinit`.
pub const Scratch = struct {
    reaches: std.ArrayList(Reach) = .empty,
    /// Of each group, at its root.
    joined: std.ArrayList(Reach) = .empty,
    parents: std.ArrayList(u32) = .empty,
    counts: std.ArrayList(Counts) = .empty,
    /// Of each surface, the layers a line of sight through it may cross.
    layers: std.ArrayList(u32) = .empty,
    /// Of each group, where its things and the clouds crossing it may be.
    group_reaches: std.ArrayList(Reach) = .empty,
    /// Of each cloud of particles on screen.
    clouds: std.ArrayList(Reach) = .empty,
    /// Which of each two things is drawn first, a row per thing in the order
    /// they came in; empty for too many to compare.
    relations: std.ArrayList(Relation) = .empty,
    /// Of each thing, its row in `relations`.
    rows: std.ArrayList(u32) = .empty,
    /// Of each group, at its root, its first thing.
    firsts: std.ArrayList(u32) = .empty,

    pub fn deinit(scratch: *Scratch, gpa: std.mem.Allocator) void {
        scratch.reaches.deinit(gpa);
        scratch.joined.deinit(gpa);
        scratch.parents.deinit(gpa);
        scratch.counts.deinit(gpa);
        scratch.layers.deinit(gpa);
        scratch.group_reaches.deinit(gpa);
        scratch.clouds.deinit(gpa);
        scratch.relations.deinit(gpa);
        scratch.rows.deinit(gpa);
        scratch.firsts.deinit(gpa);
    }

    /// How things `a` and `b` have to be drawn.
    fn relation(scratch: *const Scratch, a: usize, b: usize) Relation {
        const count = scratch.rows.items.len;
        if (scratch.relations.items.len == 0) return if (scratch.reaches.items[a].overlaps(scratch.reaches.items[b])) .together else .any;
        return scratch.relations.items[scratch.rows.items[a] * count + scratch.rows.items[b]];
    }

    fn root(scratch: *Scratch, index: u32) u32 {
        var node = index;
        while (scratch.parents.items[node] != node) {
            const parent = scratch.parents.items[node];
            scratch.parents.items[node] = scratch.parents.items[parent];
            node = parent;
        }
        return node;
    }

    /// Joins `other`'s group to `into`'s, both roots.
    fn join(scratch: *Scratch, into: u32, other: u32) void {
        scratch.parents.items[other] = into;
        scratch.firsts.items[into] = @min(scratch.firsts.items[into], scratch.firsts.items[other]);
        scratch.joined.items[into] = scratch.joined.items[into].merged(scratch.joined.items[other]);
    }
};

/// How two things have to be drawn to look right.
const Relation = enum(u8) {
    /// They share no pixel.
    any,
    first_before,
    second_before,
    /// Neither is behind the other everywhere, as far as is known.
    together,

    fn swapped(relation: Relation) Relation {
        return switch (relation) {
            .first_before => .second_before,
            .second_before => .first_before,
            .any, .together => relation,
        };
    }
};

/// More things than this are only told apart by how far away they are.
const related_max = 256;

/// What a group holds, gathered at its root.
const Counts = struct {
    surfaces: u32 = 0,
    sprites: u32 = 0,
    /// Whether particles may cross it.
    particles: bool = false,
    /// Front faces a line of sight may cross, summed and capped.
    layers: u32 = 0,
    concave: bool = false,
    /// Whether some surface's front layers are not known.
    unknown: bool = false,
    glass: bool = false,
    bends: bool = false,
    /// The least of its surfaces' layers given up with distance (`GlassDetail.Step.amount`).
    layers_given_up: f32 = 1,
    id: u32 = no_group,

    fn rest(counts: Counts, layers_max: u32) Rest {
        if (counts.unknown or counts.layers > layers_max) return .likely;
        return if (counts.concave) .unlikely else .none;
    }

    fn peeled(counts: Counts) bool {
        if (counts.surfaces == 0) return false;
        return counts.surfaces > 1 or counts.layers > 1 or counts.sprites > 0 or counts.particles;
    }
};

/// Where a thing may be: a box in normalised device x and y, and a range of
/// view depth in metres.
pub const Reach = struct {
    low: [2]f32,
    high: [2]f32,
    near: f32,
    far: f32,
    /// Across the box, its diagonal, in metres.
    size: f32,

    const everywhere: Reach = .{
        .low = @splat(-std.math.inf(f32)),
        .high = @splat(std.math.inf(f32)),
        .near = -std.math.inf(f32),
        .far = std.math.inf(f32),
        .size = std.math.inf(f32),
    };

    /// On no pixel; overlaps nothing.
    const nowhere: Reach = .{
        .low = @splat(std.math.inf(f32)),
        .high = @splat(-std.math.inf(f32)),
        .near = std.math.inf(f32),
        .far = -std.math.inf(f32),
        .size = 0,
    };

    /// About a pixel of a large target, for the edge pixels a triangle touches.
    pub const margin = 2e-3;

    /// Whether they may share a pixel and a depth.
    pub fn overlaps(a: Reach, b: Reach) bool {
        return a.overlapsOnScreen(b) and a.near <= b.far and b.near <= a.far;
    }

    /// Whether they may share a pixel, at any depth.
    pub fn overlapsOnScreen(a: Reach, b: Reach) bool {
        for (0..2) |axis| {
            if (a.low[axis] > b.high[axis] + margin or b.low[axis] > a.high[axis] + margin) return false;
        }
        return true;
    }

    /// Whether `point`, in normalised device x and y, is on its box.
    fn holds(reach: Reach, point: [2]f32) bool {
        for (0..2) |axis| {
            if (point[axis] < reach.low[axis] - margin or point[axis] > reach.high[axis] + margin) return false;
        }
        return true;
    }

    /// Whether it may cover a pixel of the screen.
    fn isOnScreen(reach: Reach) bool {
        return reach.overlaps(.{ .low = @splat(-1), .high = @splat(1), .near = reach.near, .far = reach.far, .size = reach.size });
    }

    fn merged(a: Reach, b: Reach) Reach {
        return .{
            .low = .{ @min(a.low[0], b.low[0]), @min(a.low[1], b.low[1]) },
            .high = .{ @max(a.high[0], b.high[0]), @max(a.high[1], b.high[1]) },
            .near = @min(a.near, b.near),
            .far = @max(a.far, b.far),
            .size = @max(a.size, b.size),
        };
    }

    /// `reach`, on screen as wide as both and as deep as before.
    fn widened(reach: Reach, other: Reach) Reach {
        var both = reach.merged(other);
        both.near = reach.near;
        both.far = reach.far;
        return both;
    }

    /// Of `box` placed by `transform`, as `view` and `view_projection` see it.
    pub fn of(box: Aabb, transform: Mat4, view: Mat4, view_projection: Mat4) Reach {
        const diagonal = transform.transformPoint(box.max).sub(transform.transformPoint(box.min));
        var reach: Reach = .{ .low = @splat(std.math.inf(f32)), .high = @splat(-std.math.inf(f32)), .near = std.math.inf(f32), .far = -std.math.inf(f32), .size = diagonal.length() };
        var behind_camera = false;
        // Which sides of the view, left, right, bottom, top, and near, every corner is past.
        var past: [5]bool = @splat(true);
        for (0..8) |corner| {
            const p = transform.transformPoint(.{
                .x = if (corner & 1 == 0) box.min.x else box.max.x,
                .y = if (corner & 2 == 0) box.min.y else box.max.y,
                .z = if (corner & 4 == 0) box.min.z else box.max.z,
            });
            const z = depthOf(view, p);
            reach.near = @min(reach.near, z);
            reach.far = @max(reach.far, z);
            const clip = view_projection.transformPoint4(p);
            const edge = clip[3] + margin * @abs(clip[3]);
            for (&past, [_]bool{ -clip[0] > edge, clip[0] > edge, -clip[1] > edge, clip[1] > edge, clip[3] <= 1e-4 }) |*all, is_past| all.* = all.* and is_past;
            if (clip[3] <= 1e-4) {
                behind_camera = true;
                continue;
            }
            for (0..2) |axis| {
                reach.low[axis] = @min(reach.low[axis], clip[axis] / clip[3]);
                reach.high[axis] = @max(reach.high[axis], clip[axis] / clip[3]);
            }
        }
        if (std.mem.indexOfScalar(bool, &past, true) != null) {
            reach.low = nowhere.low;
            reach.high = nowhere.high;
        } else if (behind_camera) {
            reach.low = everywhere.low;
            reach.high = everywhere.high;
        }
        return reach;
    }
};

/// Puts the things of `items` (`collect`ed from `list`) that need their
/// layers peeled into groups, appended to `groups`: surfaces that may be
/// seen through themselves, those that cross others on screen and in depth,
/// sprites crossing them, and those particles in one of the boxes `clouds`
/// may cross. At most `layers_max` layers are peeled, fewer far away as
/// `distances` says; 0 peels none. Items' `group` counts from the first
/// group this appends, so each scene's groups are numbered from 0.
pub fn group(
    gpa: std.mem.Allocator,
    items: []Item,
    groups: *std.ArrayList(Group),
    scratch: *Scratch,
    list: *const DrawList,
    clouds: []const Aabb,
    view: Mat4,
    view_projection: Mat4,
    layers_max: u32,
    distances: Distances,
) std.mem.Allocator.Error!void {
    if (layers_max == 0 or items.len == 0) return;
    const first_group = groups.items.len;
    try scratch.reaches.resize(gpa, items.len);
    try scratch.joined.resize(gpa, items.len);
    try scratch.parents.resize(gpa, items.len);
    try scratch.counts.resize(gpa, items.len);
    try scratch.layers.resize(gpa, items.len);
    try scratch.rows.resize(gpa, items.len);
    try scratch.firsts.resize(gpa, items.len);
    for (items, scratch.reaches.items, scratch.parents.items, scratch.rows.items, scratch.firsts.items, 0..) |item, *reach, *parent, *row, *first, i| {
        reach.* = reachOf(list, item, view, view_projection);
        parent.* = @intCast(i);
        row.* = @intCast(i);
        first.* = @intCast(i);
    }
    try relate(gpa, items, scratch, list, view);
    partInOrder(items, scratch);
    @memcpy(scratch.joined.items, scratch.reaches.items);
    for (items, scratch.layers.items) |item, *layers| layers.* = if (item.kind == .sprite) 0 else layersOf(list, item, layers_max);
    scratch.clouds.clearRetainingCapacity();
    for (clouds) |cloud| {
        const reach: Reach = .of(cloud, .identity, view, view_projection);
        if (reach.isOnScreen()) try scratch.clouds.append(gpa, reach);
    }
    while (true) {
        joinSurfaces(items, scratch);
        const joined_by_sprites = joinSprites(items, scratch);
        const joined_by_clouds = joinClouds(items, scratch, layers_max);
        if (!joined_by_sprites and !joined_by_clouds) break;
    }
    @memset(scratch.counts.items, .{});
    for (items, 0..) |item, i| {
        const counts = &scratch.counts.items[scratch.root(@intCast(i))];
        if (item.kind == .sprite) {
            counts.sprites += 1;
            continue;
        }
        const material = materialOf(list, item);
        counts.surfaces += 1;
        counts.glass = counts.glass or material.letsLightThrough();
        counts.bends = counts.bends or (material.letsLightThrough() and item.bends);
        counts.layers_given_up = @min(counts.layers_given_up, distances.detailOf(list, item).layers.amount(item.near));
        const front_layers = frontLayers(list, item);
        counts.concave = counts.concave or front_layers != 1;
        counts.unknown = counts.unknown or front_layers == 0;
        counts.layers = @min(counts.layers + scratch.layers.items[i], layers_max + 1);
    }
    for (scratch.counts.items, 0..) |*counts, root| {
        if (counts.surfaces == 0) continue;
        if (items[root].layer == .scene) counts.particles = overlapsAny(scratch.joined.items[root], scratch.clouds.items);
        if (counts.surfaces > 1 and counts.surfaces <= stacked_surfaces_max) counts.layers = @min(counts.layers, mostStacked(items, scratch, @intCast(root)));
    }
    for (items, 0..) |*item, i| {
        const counts = &scratch.counts.items[scratch.root(@intCast(i))];
        if (!counts.peeled()) continue;
        if (counts.id == no_group) {
            counts.id = @intCast(groups.items.len - first_group);
            const layers = GlassDetail.layersKept(@min(counts.layers, layers_max), counts.layers_given_up);
            try groups.append(gpa, .{
                .first = @intCast(i),
                .layers = layers,
                .rest = counts.rest(layers),
                .glass = counts.glass,
                .sprites = counts.sprites > 0,
                .particles = counts.particles,
                .reach = scratch.joined.items[scratch.root(@intCast(i))],
                .bends = counts.bends,
                .batch = counts.id,
            });
        }
        item.group = counts.id;
    }
    const scene_groups = groups.items[first_group..];
    try scratch.group_reaches.resize(gpa, scene_groups.len);
    for (scene_groups, scratch.group_reaches.items) |the_group, *reach| reach.* = scratch.reaches.items[the_group.first];
    for (items, scratch.reaches.items) |item, reach| {
        if (item.group == no_group) continue;
        scratch.group_reaches.items[item.group] = scratch.group_reaches.items[item.group].merged(reach);
    }
    for (scene_groups, scratch.group_reaches.items) |the_group, *reach| {
        if (!the_group.particles) continue;
        for (scratch.clouds.items) |cloud| {
            if (cloud.overlaps(the_group.reach)) reach.* = reach.widened(cloud);
        }
    }
    batch(items, scene_groups, scratch);
}

/// Whether `reach` overlaps one of `others`.
fn overlapsAny(reach: Reach, others: []const Reach) bool {
    for (others) |other| if (reach.overlaps(other)) return true;
    return false;
}

/// Draws groups apart on screen together: each joins the batch of the first
/// group before it that it overlaps neither on screen nor with anything
/// drawn between them, so nothing wholly behind it is drawn after it.
fn batch(items: []const Item, groups: []Group, scratch: *const Scratch) void {
    for (groups, 0..) |leader, a| {
        if (leader.batch != a) continue;
        var count: u32 = 1;
        for (groups[a + 1 ..], a + 1..) |*candidate, b| {
            if (count == batch_groups_max) break;
            if (candidate.batch != b or items[candidate.first].layer != items[leader.first].layer) continue;
            if (!fitsBatch(items, groups, scratch, @intCast(a), @intCast(b))) continue;
            candidate.batch = @intCast(a);
            count += 1;
        }
    }
}

/// Whether group `b` may be drawn in the batch group `a` leads.
fn fitsBatch(items: []const Item, groups: []const Group, scratch: *const Scratch, a: u32, b: u32) bool {
    const reach = scratch.group_reaches.items[b];
    for (groups[a..b], scratch.group_reaches.items[a..b]) |member, member_reach| {
        if (member.batch == a and reach.overlapsOnScreen(member_reach)) return false;
    }
    const start = groups[a].first;
    const end = groups[b].first;
    for (items[start..end], scratch.reaches.items[start..end]) |item, item_reach| {
        if (item.group != no_group and groups[item.group].batch == a) continue;
        if (reach.overlapsOnScreen(item_reach)) return false;
    }
    // Particles nearer than where the batch is drawn are drawn after it, also those behind `b`.
    const behind = groups[b].reach;
    for (scratch.clouds.items) |cloud| {
        if (cloud.far > behind.far and cloud.near < items[start].depth and cloud.overlapsOnScreen(behind)) return false;
    }
    return true;
}

/// Groups with more surfaces than this count their layers as all of them
/// stacked, as finding how many stack at most takes this cubed.
const stacked_surfaces_max = 32;

/// The most layers of group `root`'s surfaces that stack anywhere on screen:
/// those whose boxes hold a point, summed. The most is at a corner where one
/// box's low x meets another's low y, so only those are tried.
fn mostStacked(items: []const Item, scratch: *Scratch, root: u32) u32 {
    var most: u32 = 0;
    for (items, 0..) |a, i| {
        if (a.kind == .sprite or scratch.root(@intCast(i)) != root) continue;
        for (items, 0..) |b, j| {
            if (b.kind == .sprite or scratch.root(@intCast(j)) != root) continue;
            const point: [2]f32 = .{ scratch.reaches.items[i].low[0], scratch.reaches.items[j].low[1] };
            var stacked: u32 = 0;
            for (items, 0..) |c, k| {
                if (c.kind == .sprite or scratch.root(@intCast(k)) != root) continue;
                if (scratch.reaches.items[k].holds(point)) stacked += scratch.layers.items[k];
            }
            most = @max(most, stacked);
        }
    }
    return most;
}

/// Fills `scratch.relations` for `items`, whose reaches are known.
fn relate(gpa: std.mem.Allocator, items: []const Item, scratch: *Scratch, list: *const DrawList, view: Mat4) std.mem.Allocator.Error!void {
    scratch.relations.clearRetainingCapacity();
    if (items.len > related_max) return;
    const eye = (view.invert() orelse return).transformPoint(.zero);
    const relations = try scratch.relations.addManyAsSlice(gpa, items.len * items.len);
    @memset(relations, .any);
    for (0..items.len) |a| {
        for (a + 1..items.len) |b| {
            const relation = relationOf(items, scratch, list, eye, a, b);
            relations[a * items.len + b] = relation;
            relations[b * items.len + a] = relation.swapped();
        }
    }
}

/// How `items[a]` and `items[b]`, `a` before `b`, have to be drawn seen from `eye`.
fn relationOf(items: []const Item, scratch: *const Scratch, list: *const DrawList, eye: Vec3, a: usize, b: usize) Relation {
    if (items[a].layer != items[b].layer) return .first_before;
    const reach_a = scratch.reaches.items[a];
    const reach_b = scratch.reaches.items[b];
    if (!reach_a.overlapsOnScreen(reach_b)) return .any;
    // Far to near already, and sprites are ordered among themselves by their middles.
    if (reach_a.near > reach_b.far or (items[a].kind == .sprite and items[b].kind == .sprite)) return .first_before;
    if (reach_b.near > reach_a.far) return .second_before;
    if (items[a].kind == .sprite or items[b].kind == .sprite) return .together;
    const box_a = boxOf(list, items[a]) orelse return .together;
    const box_b = boxOf(list, items[b]) orelse return .together;
    return switch (parting.behind(box_a, box_b, eye) orelse return .together) {
        .first => .first_before,
        .second => .second_before,
    };
}

/// The tightest box surface `item` has, in the world; null without one, and
/// for a skinned one, which may be bent out of it.
fn boxOf(list: *const DrawList, item: Item) ?DrawList.OrientedBox {
    switch (item.kind) {
        .world => {
            const surface = list.world.?.surfaces[item.index];
            return surface.oriented_bounds orelse .ofAabb(surface.bounds);
        },
        .mesh => {
            const draw = list.meshes.items[item.index];
            const own = draw.parts.?[item.part];
            const box = own.oriented_bounds orelse DrawList.OrientedBox.ofAabb(own.bounds orelse return null);
            return parting.placed(box, draw.transform);
        },
        .skinned => return null,
        .sprite => unreachable, // sprites are not surfaces
    }
}

/// Moves each of `items` that has to be drawn before one ahead of it to right
/// before that one, with its reach and row. Of things each behind the next
/// all round, one stays where it is, for `joinSurfaces` to find.
fn partInOrder(items: []Item, scratch: *Scratch) void {
    if (scratch.relations.items.len == 0) return;
    for (0..items.len) |i| {
        var next = i;
        for (0..items.len) |_| {
            next = for (i..items.len) |other| {
                if (other != next and scratch.relation(other, next) == .first_before) break other;
            } else break;
        } else next = i;
        std.mem.rotate(Item, items[i .. next + 1], next - i);
        std.mem.rotate(Reach, scratch.reaches.items[i .. next + 1], next - i);
        std.mem.rotate(u32, scratch.rows.items[i .. next + 1], next - i);
    }
}

/// Joins the groups of surfaces that drawing one group after the other does not get right.
fn joinSurfaces(items: []const Item, scratch: *Scratch) void {
    var joined_any = true;
    while (joined_any) {
        joined_any = false;
        for (items, 0..) |a, i| {
            if (a.kind == .sprite) continue;
            for (items[i + 1 ..], i + 1..) |b, j| {
                if (b.kind == .sprite or a.layer != b.layer) continue;
                const root_a = scratch.root(@intCast(i));
                const root_b = scratch.root(@intCast(j));
                if (root_a == root_b) continue;
                const drawn: Relation = if (scratch.firsts.items[root_a] < scratch.firsts.items[root_b]) .first_before else .second_before;
                const wanted = scratch.relation(i, j);
                if (wanted == .any or wanted == drawn) continue;
                scratch.join(root_a, root_b);
                joined_any = true;
            }
        }
    }
}

/// Puts each sprite in the groups of the surfaces it overlaps; whether that
/// joined two groups, which may now overlap others. A sprite does not widen
/// its group: sprites are ordered among themselves by their middles.
fn joinSprites(items: []const Item, scratch: *Scratch) bool {
    var joined_groups = false;
    for (items, 0..) |sprite, i| {
        if (sprite.kind != .sprite) continue;
        for (items, 0..) |surface, j| {
            if (surface.kind == .sprite or surface.layer != sprite.layer) continue;
            const surface_root = scratch.root(@intCast(j));
            if (!scratch.joined.items[surface_root].overlaps(scratch.reaches.items[i])) continue;
            const sprite_root = scratch.root(@intCast(i));
            if (sprite_root == surface_root) continue;
            if (sprite_root == i) {
                scratch.parents.items[i] = surface_root;
            } else {
                scratch.join(sprite_root, surface_root);
                joined_groups = true;
            }
        }
    }
    return joined_groups;
}

/// Joins the groups each cloud crosses, as a particle crossing two is drawn
/// among the layers of only one; whether that joined any. Not where they
/// have more than `layers_max` layers in all, or a cloud as large as a room
/// would have all glass in it peeled together, most of it never.
fn joinClouds(items: []const Item, scratch: *Scratch, layers_max: u32) bool {
    var joined_any = false;
    for (scratch.clouds.items) |cloud| {
        var layers: u32 = 0;
        for (items, scratch.layers.items, 0..) |item, item_layers, i| {
            if (crossedRoot(item, scratch, @intCast(i), cloud) != null) layers +|= item_layers;
        }
        if (layers > layers_max) continue;
        var into: ?u32 = null;
        for (items, 0..) |item, i| {
            const root = crossedRoot(item, scratch, @intCast(i), cloud) orelse continue;
            if (into == null) into = root;
            if (root == into.?) continue;
            scratch.join(into.?, root);
            joined_any = true;
        }
    }
    return joined_any;
}

/// The root of the group of surface `item`, the `index`-th, if `cloud` crosses it.
fn crossedRoot(item: Item, scratch: *Scratch, index: u32, cloud: Reach) ?u32 {
    if (item.kind == .sprite or item.layer != .scene) return null;
    const root = scratch.root(index);
    return if (scratch.joined.items[root].overlaps(cloud)) root else null;
}

/// Layers a line of sight through surface `item` may cross, `layers_max` when not known.
fn layersOf(list: *const DrawList, item: Item, layers_max: u32) u32 {
    const front_layers = frontLayers(list, item);
    return if (front_layers == 0) layers_max else front_layers * faceLayers(materialOf(list, item));
}

/// Layers each front face a line of sight crosses makes with `material`:
/// two when its back is drawn too.
fn faceLayers(material: *const Material) u32 {
    const front_only = material.letsLightThrough() and !material.thin_walled;
    return if (material.double_sided and !front_only) 2 else 1;
}

fn materialOf(list: *const DrawList, item: Item) *const Material {
    return switch (item.kind) {
        .world => list.world.?.surfaces[item.index].material,
        .mesh => list.meshes.items[item.index].parts.?[item.part].material,
        .skinned => list.skinned.items[item.index].draw.parts.?[item.part].material,
        .sprite => unreachable, // sprites have no material
    };
}

fn frontLayers(list: *const DrawList, item: Item) u32 {
    return switch (item.kind) {
        .world => list.world.?.surfaces[item.index].front_layers,
        .mesh => list.meshes.items[item.index].parts.?[item.part].front_layers,
        .skinned => list.skinned.items[item.index].draw.parts.?[item.part].front_layers,
        .sprite => unreachable, // sprites are not surfaces
    };
}

/// Where `item` of `list` may be.
pub fn reachOf(list: *const DrawList, item: Item, view: Mat4, view_projection: Mat4) Reach {
    return switch (item.kind) {
        .world => .of(list.world.?.surfaces[item.index].bounds, .identity, view, view_projection),
        .mesh, .skinned => reach: {
            const draw = if (item.kind == .mesh) list.meshes.items[item.index] else list.skinned.items[item.index].draw;
            const box = draw.parts.?[item.part].bounds orelse break :reach .everywhere;
            break :reach .of(box, draw.transform, view, view_projection);
        },
        .sprite => .of(spriteBox(list.sprites.items[item.index]), .identity, view, view_projection),
    };
}

/// A box holding `sprite` turned any way.
pub fn spriteBox(sprite: DrawList.Sprite) Aabb {
    const radius = 0.5 * @sqrt(sprite.size[0] * sprite.size[0] + sprite.size[1] * sprite.size[1]);
    return .fromCenterHalf(sprite.position, .{ .x = radius, .y = radius, .z = radius });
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
    return collectTestAt(list, view, .{});
}

fn collectTestAt(list: *const DrawList, view: Mat4, distances: Distances) !std.ArrayList(Item) {
    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(testing.allocator);
    try collect(testing.allocator, &items, list, view, view.mul(.perspective(1.5, 1, 0.1)), testFrustum(view), distances);
    return items;
}

test "models behind the camera or beside it are left out, those it is inside of are not" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, -5, 1) },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(5, -1, 2) },
        .{ .first_index = 6, .index_count = 3, .material = &glass, .bounds = pane(0, -1, 2) },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = -5 }, .size = .{ 1, 1 } });
    var items = try collectTest(&list, looking_along_z);
    defer items.deinit(testing.allocator);

    try testing.expectEqual(1, items.items.len);
    try testing.expectEqual(2, items.items[0].part);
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

fn groupTest(list: *const DrawList, items: *std.ArrayList(Item), groups: *std.ArrayList(Group), layers_max: u32) !void {
    try groupTestAt(list, items, groups, layers_max, .{});
}

fn groupTestAt(list: *const DrawList, items: *std.ArrayList(Item), groups: *std.ArrayList(Group), layers_max: u32, distances: Distances) !void {
    try groupTestAmong(list, items, groups, &.{}, layers_max, distances);
}

fn groupTestAmong(list: *const DrawList, items: *std.ArrayList(Item), groups: *std.ArrayList(Group), clouds: []const Aabb, layers_max: u32, distances: Distances) !void {
    var scratch: Scratch = .{};
    defer scratch.deinit(testing.allocator);
    const view_projection = looking_along_z.mul(.perspective(1.5, 1, 0.1));
    try collect(testing.allocator, items, list, looking_along_z, view_projection, testFrustum(looking_along_z), distances);
    try group(testing.allocator, items.items, groups, &scratch, list, clouds, looking_along_z, view_projection, layers_max, distances);
}

/// A thin pane facing the camera at `x`, from `z` to `z + depth`.
fn pane(x: f32, z: f32, depth: f32) Aabb {
    return .{ .min = .{ .x = x - 0.5, .y = -0.5, .z = z }, .max = .{ .x = x + 0.5, .y = 0.5, .z = z + depth } };
}

test "panes crossing on screen and in depth are peeled together" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 1 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(0.3, 5, 2), .front_layers = 1 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(2, groups.items[0].layers);
    try testing.expectEqual(.none, groups.items[0].rest);
    try testing.expectEqual(0, groups.items[0].first);
    for (items.items) |item| try testing.expectEqual(0, item.group);
}

test "glass far away peels fewer layers and only tints, unless its material keeps them" {
    const clear: DrawList.Material = .{ .transmission = .{} };
    const kept: DrawList.Material = .{ .transmission = .{}, .glass_detail = .{ .layers = .{ .mode = .off, .distance = 0 }, .refraction = .{ .mode = .off, .distance = 0 } } };
    const near_steps: Distances = .{ .detail = .{
        .layers = .{ .mode = .fade, .distance = 0.5, .fade = 0.5 },
        .refraction = .{ .mode = .cut, .distance = 1 },
    } };
    for ([_]*const DrawList.Material{ &clear, &kept }) |material| {
        var list: DrawList = .init(testing.allocator);
        defer list.deinit();
        const parts = [_]DrawList.Part{
            .{ .first_index = 0, .index_count = 3, .material = material, .bounds = pane(0, 4, 2), .front_layers = 1 },
            .{ .first_index = 3, .index_count = 3, .material = material, .bounds = pane(0.3, 5, 2), .front_layers = 1 },
        };
        try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(testing.allocator);
        var groups: std.ArrayList(Group) = .empty;
        defer groups.deinit(testing.allocator);
        try groupTestAt(&list, &items, &groups, 4, near_steps);

        try testing.expectEqual(1, groups.items.len);
        const far = material == &clear;
        try testing.expectEqual(@as(u32, if (far) 1 else 2), groups.items[0].layers);
        try testing.expectEqual(if (far) Rest.likely else Rest.none, groups.items[0].rest);
        try testing.expectEqual(!far, groups.items[0].bends);
        for (items.items) |item| try testing.expectEqual(!far, item.bends);
    }
}

test "zooming in brings glass's full detail back" {
    const clear: DrawList.Material = .{ .transmission = .{} };
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &clear, .bounds = pane(0, 4, 0.1), .front_layers = 1 }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    const steps: GlassDetail = .{ .refraction = .{ .mode = .cut, .distance = 2 } };
    for ([_]f32{ 1, 4 }, [_]bool{ false, true }) |zoom, bends| {
        var items = try collectTestAt(&list, looking_along_z, .{ .detail = steps, .projection_scale = zoom * GlassDetail.reference_projection_scale });
        defer items.deinit(testing.allocator);
        try testing.expectEqual(bends, items.items[0].bends);
    }
}

test "a second scene's groups are numbered from 0" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 1 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(0.3, 5, 2), .front_layers = 1 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    for (0..2) |_| {
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(testing.allocator);
        try groupTest(&list, &items, &groups, 4);
        for (items.items) |item| try testing.expectEqual(0, item.group);
    }
    try testing.expectEqual(2, groups.items.len);
}

test "of panes as far away as each other that a plane parts, the one past it is drawn first, each alone" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    // A long pane running away to the right, its middle nearer than the block before it.
    const long: DrawList.OrientedBox = .{ .center = .{ .x = 0, .y = 0, .z = 4 }, .half_axes = .{ .{ .x = 2, .y = 0, .z = 2 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = -0.01, .y = 0, .z = 0.01 } } };
    const block: Aabb = .{ .min = .{ .x = 0.8, .y = -0.2, .z = 4.1 }, .max = .{ .x = 1.1, .y = 0.2, .z = 4.4 } };
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .front_layers = 1, .bounds = block },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .front_layers = 1, .bounds = .{ .min = .{ .x = -2, .y = -1, .z = 2 }, .max = .{ .x = 2, .y = 1, .z = 6 } }, .oriented_bounds = long },
    };
    try list.drawMesh(.{ .mesh = undefined, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);
    try testing.expectEqual(0, groups.items.len);
    try testing.expectEqual(1, items.items[0].part);
}

test "panes apart on screen, or one wholly behind the other, are drawn alone" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(-3, 6, 0.1), .front_layers = 1 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(3, 6, 0.1), .front_layers = 1 },
        .{ .first_index = 6, .index_count = 3, .material = &glass, .bounds = pane(6, 12, 0.1), .front_layers = 1 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(0, groups.items.len);
    for (items.items) |item| try testing.expectEqual(no_group, item.group);
}

test "a surface of unknown front layers alone is peeled as deep as allowed, the rest after" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2) }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 3);

    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(3, groups.items[0].layers);
    try testing.expectEqual(.likely, groups.items[0].rest);
}

test "a concave surface whose front layers are known is peeled that deep, a missed thin spot after" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 2 }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 16);

    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(2, groups.items[0].layers);
    try testing.expectEqual(.unlikely, groups.items[0].rest);
}

test "a concave surface with more front layers than allowed leaves a rest that is likely there" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 6 }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(4, groups.items[0].layers);
    try testing.expectEqual(.likely, groups.items[0].rest);
}

test "a convex surface showing both sides has two layers" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const both_sides: DrawList.Material = .{ .blend = true, .double_sided = true };
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &both_sides, .bounds = pane(0, 4, 2), .front_layers = 1 }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(2, groups.items[0].layers);
    try testing.expectEqual(.none, groups.items[0].rest);
}

test "a sprite crossing a pane is drawn between its layers; one far from it is not" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 1 }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 5 }, .size = .{ 1, 1 } });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 20 }, .size = .{ 1, 1 } });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(1, groups.items[0].layers);
    try testing.expect(groups.items[0].sprites);
    try testing.expectEqual(no_group, items.items[0].group);
    try testing.expectEqual(0, items.items[1].group);
    try testing.expectEqual(0, items.items[2].group);
}

test "a sprite crossing two groups joins them" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(-1, 4, 2), .front_layers = 1 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(1, 4, 2), .front_layers = 1 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 5 }, .size = .{ 1, 1 } });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(1, groups.items[0].layers);
    for (items.items) |item| try testing.expectEqual(0, item.group);
}

test "a group peels only as many layers as stack anywhere on screen" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    // Each crosses the next on screen and in depth, but the first and last do not meet.
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 1 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(0.8, 4, 2), .front_layers = 1 },
        .{ .first_index = 6, .index_count = 3, .material = &glass, .bounds = pane(1.6, 4, 2), .front_layers = 1 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(2, groups.items[0].layers);
    try testing.expectEqual(.none, groups.items[0].rest);
}

test "things wholly off screen are left out, adding no layers to a group" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    // The two right of the view cross each other, but only off screen.
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 2 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(8, 4, 2), .front_layers = 2 },
        .{ .first_index = 6, .index_count = 3, .material = &glass, .bounds = pane(8.3, 4, 2), .front_layers = 2 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    try list.drawSprite(.{ .position = .{ .x = -9, .y = 0, .z = 5 }, .size = .{ 1, 1 } });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(1, items.items.len);
    try testing.expectEqual(0, items.items[0].part);
    try testing.expectEqual(1, groups.items.len);
    try testing.expectEqual(2, groups.items[0].layers);
}

test "groups apart on screen are drawn together" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(-2, 10, 1), .front_layers = 2 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(2, 5, 1), .front_layers = 3 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(2, groups.items.len);
    try testing.expectEqual(0, groups.items[0].batch);
    try testing.expectEqual(0, groups.items[1].batch);
    try testing.expectEqual(3, groups.items[1].layers);
}

test "a group is not drawn before something between it and its batch that it overlaps" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(-2, 10, 1), .front_layers = 2 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(2, 8, 0.1), .front_layers = 1 },
        .{ .first_index = 6, .index_count = 3, .material = &glass, .bounds = pane(2, 5, 1), .front_layers = 2 },
    };
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 4);

    try testing.expectEqual(3, items.items.len);
    try testing.expectEqual(no_group, items.items[1].group);
    try testing.expectEqual(2, groups.items.len);
    try testing.expectEqual(0, groups.items[0].batch);
    try testing.expectEqual(1, groups.items[1].batch);
}

test "no layers allowed peels nothing" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2) }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTest(&list, &items, &groups, 0);

    try testing.expectEqual(0, groups.items.len);
}

fn cube(half: f32) Vec3 {
    return .{ .x = half, .y = half, .z = half };
}

/// Panes 1 m deep, `apart` on screen, the second nearer.
fn twoPanes(apart: f32) [2]DrawList.Part {
    return .{
        .{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(-apart, 10, 1), .front_layers = 1 },
        .{ .first_index = 3, .index_count = 3, .material = &glass, .bounds = pane(apart, 5, 1), .front_layers = 1 },
    };
}

test "a cloud crossing a pane has it peeled; one behind it or beside it does not" {
    for ([_]Vec3{ .{ .x = 0, .y = 0, .z = 5 }, .{ .x = 0, .y = 0, .z = 9 }, .{ .x = 3, .y = 0, .z = 5 } }, [_]usize{ 1, 0, 0 }) |position, expected| {
        var list: DrawList = .init(testing.allocator);
        defer list.deinit();
        const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 1 }};
        try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(testing.allocator);
        var groups: std.ArrayList(Group) = .empty;
        defer groups.deinit(testing.allocator);
        try groupTestAmong(&list, &items, &groups, &.{.fromCenterHalf(position, cube(0.5))}, 4, .{});

        try testing.expectEqual(expected, groups.items.len);
        if (expected == 0) continue;
        try testing.expect(groups.items[0].particles);
        try testing.expect(!groups.items[0].sprites);
        try testing.expectEqual(1, groups.items[0].layers);
        try testing.expectEqual(4, groups.items[0].reach.near);
    }
}

test "a cloud crossing two panes joins them; one crossing more layers than are peeled does not, nor their batches" {
    for ([_]u32{ 2, 1 }, [_]usize{ 1, 2 }) |layers_max, expected| {
        var list: DrawList = .init(testing.allocator);
        defer list.deinit();
        const parts = twoPanes(2);
        try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(testing.allocator);
        var groups: std.ArrayList(Group) = .empty;
        defer groups.deinit(testing.allocator);
        try groupTestAmong(&list, &items, &groups, &.{.fromCenterHalf(.{ .x = 0, .y = 0, .z = 8 }, cube(6))}, layers_max, .{});

        try testing.expectEqual(expected, groups.items.len);
        for (groups.items, 0..) |the_group, i| {
            try testing.expect(the_group.particles);
            try testing.expectEqual(1, the_group.layers);
            try testing.expectEqual(i, the_group.batch);
        }
    }
}

test "clouds each crossing their own pane leave them one batch; one behind the nearer pane does not" {
    const beside: [2]Aabb = .{ .fromCenterHalf(.{ .x = -2, .y = 0, .z = 10 }, cube(0.2)), .fromCenterHalf(.{ .x = 2, .y = 0, .z = 5 }, cube(0.2)) };
    const behind: Aabb = .fromCenterHalf(.{ .x = 3, .y = 0, .z = 8 }, cube(0.2));
    for ([_][]const Aabb{ &beside, &(beside ++ .{behind}) }, [_]u32{ 0, 1 }) |clouds, second_batch| {
        var list: DrawList = .init(testing.allocator);
        defer list.deinit();
        const parts = twoPanes(2);
        try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts });
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(testing.allocator);
        var groups: std.ArrayList(Group) = .empty;
        defer groups.deinit(testing.allocator);
        try groupTestAmong(&list, &items, &groups, clouds, 4, .{});

        try testing.expectEqual(2, groups.items.len);
        try testing.expectEqual(0, groups.items[0].batch);
        try testing.expectEqual(second_batch, groups.items[1].batch);
    }
}

test "particles never cross held glass" {
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const parts = [_]DrawList.Part{.{ .first_index = 0, .index_count = 3, .material = &glass, .bounds = pane(0, 4, 2), .front_layers = 1 }};
    try list.drawMesh(.{ .mesh = undefined, .transform = .identity, .parts = &parts, .layer = .held });
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(testing.allocator);
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(testing.allocator);
    try groupTestAmong(&list, &items, &groups, &.{.fromCenterHalf(.{ .x = 0, .y = 0, .z = 5 }, cube(1))}, 4, .{});
    try testing.expectEqual(0, groups.items.len);
}

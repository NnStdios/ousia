//! Draws a scene's transparent things in `transparent_order`'s order, each
//! by the pass that draws its kind, after everything solid. Glass is drawn
//! after `GlassPass` copied what is behind it and drew its back faces.
//! Groups of things one order cannot get right are drawn layer by layer,
//! far to near: each layer's depth is peeled first, then the group's sprites
//! behind it are drawn, then the layer itself, as glass reading what is
//! behind it so far. With refraction off, or where nothing can be copied,
//! glass tints what is behind it by blending instead, and nothing is copied.

const std = @import("std");
const vk = @import("vulkan");
const depth = @import("depth.zig");
const GlassPass = @import("GlassPass.zig");
const GlassTargets = @import("GlassTargets.zig");
const DrawList = @import("../DrawList.zig");
const Frame = @import("../Frame.zig");
const Frustum = @import("../Frustum.zig");
const core = @import("core");
const material_sections = @import("MaterialSections.zig");
const Meshes = @import("Meshes.zig");
const MeshParts = @import("MeshParts.zig");
const MeshPass = @import("MeshPass.zig");
const SkinnedPass = @import("SkinnedPass.zig");
const SpritePass = @import("SpritePass.zig");
const SurfaceDrawing = @import("SurfaceDrawing.zig");
const Textures = @import("Textures.zig");
const transparent_order = @import("transparent_order.zig");
const WorldPass = @import("WorldPass.zig");

const Item = transparent_order.Item;
const Group = transparent_order.Group;
const Peel = material_sections.Peel;
const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;

pub const Error = SurfaceDrawing.Error || GlassTargets.Error;

/// Owns the frame's draw order; free with `deinit`. Main thread only.
pub const TransparentPass = @This();

/// How many layers of a group are peeled unless `layers_max` is changed.
pub const layers_max_default = 4;
/// The most `layers_max` may be: each layer redraws its group.
pub const layers_limit = 16;

/// One scene's share of the draw order.
pub const Prepared = struct {
    first: u32,
    count: u32,
    first_group: u32,
    group_count: u32,
};

/// The draw order of every scene this frame, each a run of its own.
items: std.ArrayList(Item) = .empty,
/// The groups of every scene this frame, each a run of its own.
groups: std.ArrayList(Group) = .empty,
scratch: transparent_order.Scratch = .{},
/// The most layers of a group peeled; past them, the rest is drawn in the
/// list's order. 0 peels none.
layers_max: u32 = layers_max_default,
/// Whether glass bends and blurs a copy of what is behind it; off tints
/// what is behind by blending, copying nothing.
refraction: bool = true,

pub fn deinit(pass: *TransparentPass, gpa: std.mem.Allocator) void {
    pass.items.deinit(gpa);
    pass.groups.deinit(gpa);
    pass.scratch.deinit(gpa);
}

/// Forgets the last frame's scenes.
pub fn reset(pass: *TransparentPass) void {
    pass.items.clearRetainingCapacity();
    pass.groups.clearRetainingCapacity();
}

/// Orders and groups the transparent things of `list` as `view` and
/// `view_projection` see them, for `record`.
pub fn prepare(pass: *TransparentPass, gpa: std.mem.Allocator, list: *const DrawList, view: Mat4, view_projection: Mat4, frustum: Frustum) std.mem.Allocator.Error!Prepared {
    const first = pass.items.items.len;
    const first_group = pass.groups.items.len;
    try transparent_order.collect(gpa, &pass.items, list, view, frustum);
    try transparent_order.group(gpa, pass.items.items[first..], &pass.groups, &pass.scratch, list, view, view_projection, pass.layers_max);
    return .{
        .first = @intCast(first),
        .count = @intCast(pass.items.items.len - first),
        .first_group = @intCast(first_group),
        .group_count = @intCast(pass.groups.items.len - first_group),
    };
}

/// The order `prepared` holds.
pub fn order(pass: *const TransparentPass, prepared: Prepared) []const Item {
    return pass.items.items[prepared.first..][0..prepared.count];
}

/// The passes that draw each kind, and what they draw with.
pub const Recording = struct {
    world_pass: *WorldPass,
    glass: *GlassPass,
    mesh_pass: *MeshPass,
    skinned_pass: *SkinnedPass,
    world_pipelines: WorldPass.Pipelines,
    mesh_pipelines: MeshParts.Pipelines,
    skinned_pipelines: MeshParts.Pipelines,
    sprite_pipelines: SpritePass.Pair,
    surfaces: SurfaceDrawing,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    meshes: *const Meshes,
    textures: *const Textures,
    list: *const DrawList,
    parts: Frame.Parts,
    /// The scene constants, from `scene_constants.write`.
    scene: vk.DeviceAddress,
    /// From `MeshPass.prepare`.
    draws: vk.DeviceAddress,
    skinned: SkinnedPass.Prepared,
    sprites: SpritePass.Prepared,
    frustum: Frustum,
    view_projection: Mat4,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
    /// Of the target.
    extent: vk.Extent2D,
};

/// Records what `prepared` orders and `r.parts` asks for: sprites with
/// `sprites`, and transparent surfaces with `transparent` and their kind's
/// part. Groups are peeled where glass can read what is behind it and their
/// surfaces are drawn, and drawn in the list's order elsewhere, as masks need no more.
pub fn record(pass: *const TransparentPass, prepared: Prepared, r: Recording) Error!void {
    const items = pass.order(prepared);
    if (items.len == 0) return;
    const groups = pass.groups.items[prepared.first_group..][0..prepared.group_count];
    r.vkd.cmdSetScissor(r.command_buffer, 0, &.{r.scissor});
    var d: Drawing = .{
        .r = r,
        .items = items,
        .peeled = r.glass.canCopy() and r.parts.transparent,
        .bends = r.glass.canCopy() and pass.refraction,
    };
    var i: usize = 0;
    while (i < items.len) {
        const item = items[i];
        if (d.isGrouped(item)) {
            if (groups[item.group].first == i) try d.group(groups[item.group], item.group, i);
            if (item.kind == .sprite) d.sprite_instance += 1;
            i += 1;
            continue;
        }
        if (item.kind == .sprite) {
            const count = d.spriteRun(i);
            d.sprites(i, d.sprite_instance, count, .{});
            d.sprite_instance += count;
            i += count;
            continue;
        }
        i += 1;
        if (isDrawn(item, r.parts)) try d.alone(item, .{});
    }
}

/// A recording under way.
const Drawing = struct {
    r: Recording,
    items: []const Item,
    /// Whether groups are peeled.
    peeled: bool,
    /// Whether glass reads a copy of what is behind it, or tints it.
    bends: bool,
    state: State = .{},
    /// Of the next sprite item.
    sprite_instance: u32 = 0,

    fn isGrouped(d: *const Drawing, item: Item) bool {
        return d.peeled and item.group != transparent_order.no_group;
    }

    /// Draws surface `item` by itself, kept to `peel`: glass that bends
    /// after a copy of what is behind it and its back faces.
    fn alone(d: *Drawing, item: Item, peel: Peel) Error!void {
        const r = d.r;
        const rect = itemRect(r, item);
        var surfaces = r.surfaces;
        if (materialOf(r.list, item).letsLightThrough() and d.bends) {
            try r.glass.pause(r.vkd, r.command_buffer);
            r.glass.refresh(r.vkd, r.command_buffer);
            r.glass.beginBack(r.vkd, r.command_buffer, rect);
            surfaces.peel = .{ .scene = r.glass.sceneDepthSlot() };
            try d.surface(surfaces, item, .glass_back);
            r.glass.endBack(r.vkd, r.command_buffer);
            r.glass.proceed(r.vkd, r.command_buffer);
            d.state = .{};
            surfaces.glass = r.glass.frame(item.layer, depth.layerViewport(r.viewport, item.layer), rect);
        } else {
            surfaces.glass = tintedGlass(r, item);
        }
        surfaces.peel = peel;
        try d.surface(surfaces, item, d.frontSide());
        r.glass.drew(rect);
    }

    fn frontSide(d: *const Drawing) MeshParts.Side {
        return if (d.bends) .front else .front_tinted;
    }

    /// Draws group `id`, `the_group`, whose first item is `first`, layer by
    /// layer far to near; then what is nearer than its last layer.
    fn group(d: *Drawing, the_group: Group, id: u32, first: usize) Error!void {
        const r = d.r;
        const rect = d.groupRect(id, first);
        const glass_reads = the_group.glass and d.bends;
        var layer: u32 = 0;
        var farther: u32 = 0;
        while (layer < the_group.layers) : (layer += 1) {
            const which: GlassPass.PeelImage = @intCast(layer % 2);
            try r.glass.pause(r.vkd, r.command_buffer);
            r.glass.beginPeel(r.vkd, r.command_buffer, which, rect);
            d.state = .{};
            try d.members(id, first, .peel, .{ .farther = farther, .scene = r.glass.sceneDepthSlot() }, .{}, false);
            r.glass.endPeel(r.vkd, r.command_buffer, which);
            const nearer = r.glass.peelSlot(which);
            if (the_group.sprites) {
                r.glass.proceed(r.vkd, r.command_buffer);
                d.state = .{};
                d.groupSprites(id, first, .{ .farther = farther, .nearer = nearer });
                r.glass.drew(rect);
                if (glass_reads) try r.glass.pause(r.vkd, r.command_buffer);
            }
            if (glass_reads) {
                r.glass.refresh(r.vkd, r.command_buffer);
                r.glass.beginBack(r.vkd, r.command_buffer, rect);
                d.state = .{};
                try d.members(id, first, .glass_back, .{ .nearer = nearer, .scene = r.glass.sceneDepthSlot() }, .{}, true);
                r.glass.endBack(r.vkd, r.command_buffer);
            }
            if (!the_group.sprites or glass_reads) r.glass.proceed(r.vkd, r.command_buffer);
            d.state = .{};
            const layer_of = d.items[first].layer;
            const glass: material_sections.Glass = if (glass_reads) r.glass.frame(layer_of, depth.layerViewport(r.viewport, layer_of), rect) else .{};
            try d.members(id, first, d.frontSide(), .{ .farther = farther, .layer = nearer }, glass, false);
            r.glass.drew(rect);
            farther = nearer;
        }
        d.groupSprites(id, first, .{ .farther = farther });
        if (the_group.rest) try d.rest(id, first, farther);
        r.glass.drew(rect);
    }

    /// Draws `side` of the surfaces of group `id` from item `first` on, kept
    /// to `peel` and reading `glass`, only those letting light through when `only_glass`.
    fn members(d: *Drawing, id: u32, first: usize, side: MeshParts.Side, peel: Peel, glass: material_sections.Glass, only_glass: bool) Error!void {
        var surfaces = d.r.surfaces;
        surfaces.peel = peel;
        surfaces.glass = glass;
        for (d.items[first..]) |item| {
            if (item.group != id or item.kind == .sprite or !isDrawn(item, d.r.parts)) continue;
            if (only_glass and !materialOf(d.r.list, item).letsLightThrough()) continue;
            if (side == .front_tinted) surfaces.glass = tintedGlass(d.r, item);
            try d.surface(surfaces, item, side);
        }
    }

    /// Draws the surfaces of group `id` nearer than the layer in `farther`,
    /// each by itself in the list's order.
    fn rest(d: *Drawing, id: u32, first: usize, farther: u32) Error!void {
        for (d.items[first..]) |item| {
            if (item.group != id or item.kind == .sprite or !isDrawn(item, d.r.parts)) continue;
            try d.alone(item, .{ .farther = farther });
        }
    }

    /// Draws the sprites of group `id` from item `first` on, only their
    /// fragments `between`, in runs of one blend.
    fn groupSprites(d: *Drawing, id: u32, first: usize, between: SpritePass.Between) void {
        if (!d.r.parts.sprites) return;
        var instance = d.sprite_instance;
        var run_first: u32 = 0;
        var run_count: u32 = 0;
        var run_blend: DrawList.Sprite.Blend = .alpha;
        for (d.items[first..]) |item| {
            if (item.kind != .sprite) continue;
            defer instance += 1;
            if (item.group != id) continue;
            const blend = d.r.list.sprites.items[item.index].blend;
            if (run_count > 0 and run_first + run_count == instance and run_blend == blend) {
                run_count += 1;
                continue;
            }
            if (run_count > 0) d.spriteDraw(run_first, run_count, run_blend, between);
            run_first = instance;
            run_count = 1;
            run_blend = blend;
        }
        if (run_count > 0) d.spriteDraw(run_first, run_count, run_blend, between);
    }

    /// Draws the run of `count` sprite items from item `first`, instance
    /// `instance` on, only their fragments `between`.
    fn sprites(d: *Drawing, first: usize, instance: u32, count: u32, between: SpritePass.Between) void {
        if (!d.r.parts.sprites) return;
        d.spriteDraw(instance, count, d.r.list.sprites.items[d.items[first].index].blend, between);
        for (d.items[first..][0..count]) |sprite| d.r.glass.drew(spriteRect(d.r, d.r.list.sprites.items[sprite.index]));
    }

    fn spriteDraw(d: *Drawing, instance: u32, count: u32, blend: DrawList.Sprite.Blend, between: SpritePass.Between) void {
        const r = d.r;
        d.state.use(r, .sprite, .scene);
        SpritePass.recordRun(r.sprite_pipelines, r.vkd, r.command_buffer, r.textures, r.sprites, r.scene, blend, instance, count, between);
    }

    /// How many sprite items from `first` draw as one: of one blend, and in no group.
    fn spriteRun(d: *const Drawing, first: usize) u32 {
        const blend = d.r.list.sprites.items[d.items[first].index].blend;
        var count: u32 = 0;
        for (d.items[first..]) |item| {
            if (item.kind != .sprite or d.isGrouped(item) or d.r.list.sprites.items[item.index].blend != blend) break;
            count += 1;
        }
        return count;
    }

    fn surface(d: *Drawing, surfaces: SurfaceDrawing, item: Item, side: MeshParts.Side) SurfaceDrawing.Error!void {
        const r = d.r;
        d.state.use(r, item.kind, item.layer);
        switch (item.kind) {
            .world => try r.world_pass.recordOne(r.world_pipelines, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, r.list.world.?, r.scene, r.frustum, item.index, side),
            .mesh => try r.mesh_pass.recordPart(r.mesh_pipelines, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, r.list, r.draws, r.scene, item.index, item.part, side),
            .skinned => try r.skinned_pass.recordPart(r.skinned_pipelines, surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, r.list, r.skinned, r.scene, item.index, item.part, side),
            .sprite => unreachable, // drawn in runs
        }
    }

    /// The pixels group `id` may cover, its first item `first`.
    fn groupRect(d: *const Drawing, id: u32, first: usize) GlassPass.Rect {
        var rect: GlassPass.Rect = .empty;
        for (d.items[first..]) |item| {
            if (item.group != id) continue;
            const covered = if (item.kind == .sprite) spriteRect(d.r, d.r.list.sprites.items[item.index]) else itemRect(d.r, item);
            rect = rect.merged(covered);
        }
        return rect;
    }
};

fn materialOf(list: *const DrawList, item: Item) *const DrawList.Material {
    return switch (item.kind) {
        .world => list.world.?.surfaces[item.index].material,
        .mesh => list.meshes.items[item.index].parts.?[item.part].material,
        .skinned => list.skinned.items[item.index].draw.parts.?[item.part].material,
        .sprite => unreachable, // sprites have no material
    };
}

/// The bounds of surface `item` and what places them; null when its part has none.
fn placedBounds(r: Recording, item: Item) ?struct { box: Aabb, oriented: ?DrawList.OrientedBox, transform: Mat4 } {
    return switch (item.kind) {
        .world => world: {
            const surface = r.list.world.?.surfaces[item.index];
            break :world .{ .box = surface.bounds, .oriented = surface.oriented_bounds, .transform = .identity };
        },
        .mesh, .skinned => placed: {
            const draw = if (item.kind == .mesh) r.list.meshes.items[item.index] else r.list.skinned.items[item.index].draw;
            const part = draw.parts.?[item.part];
            break :placed .{ .box = part.bounds orelse return null, .oriented = part.oriented_bounds, .transform = draw.transform };
        },
        .sprite => unreachable, // see `spriteRect`
    };
}

/// The pixels `item` may cover; all of them when its part has no bounds.
fn itemRect(r: Recording, item: Item) GlassPass.Rect {
    const placed = placedBounds(r, item) orelse return .whole(r.extent);
    return GlassPass.pixelRect(placed.box, placed.transform, r.view_projection, depth.layerViewport(r.viewport, item.layer), r.extent);
}

/// What glass `item` reads when it tints what is behind it: only its box,
/// the tightest one it has.
fn tintedGlass(r: Recording, item: Item) material_sections.Glass {
    const placed = placedBounds(r, item) orelse return .{};
    return .{ .box = .ofOriented(placed.oriented orelse .ofAabb(placed.box), placed.transform) };
}

/// The pixels `sprite` may cover, turned any way.
fn spriteRect(r: Recording, sprite: DrawList.Sprite) GlassPass.Rect {
    return GlassPass.pixelRect(transparent_order.spriteBox(sprite), .identity, r.view_projection, r.viewport, r.extent);
}

fn isDrawn(item: Item, parts: Frame.Parts) bool {
    if (!parts.transparent) return false;
    return switch (item.kind) {
        .world => parts.world,
        .mesh, .skinned => parts.hasLayer(item.layer),
        .sprite => parts.sprites,
    };
}

/// What the recording last drew, so switching kinds rebinds what they share.
const State = struct {
    kind: ?transparent_order.Kind = null,
    layer: ?DrawList.Layer = null,

    fn use(state: *State, r: Recording, kind: transparent_order.Kind, layer: DrawList.Layer) void {
        if (state.layer != layer) {
            state.layer = layer;
            r.vkd.cmdSetViewport(r.command_buffer, 0, &.{depth.layerViewport(r.viewport, layer)});
        }
        if (state.kind == kind) return;
        state.kind = kind;
        switch (kind) {
            .mesh => r.mesh_pass.beginParts(r.vkd, r.command_buffer, r.mesh_pipelines, r.textures),
            .skinned => r.skinned_pass.beginParts(r.vkd, r.command_buffer, r.skinned_pipelines, r.textures),
            // Each of their draws binds what it needs.
            .world, .sprite => {},
        }
    }
};

test "a run of sprites ends at another blend, kind, or a group" {
    var list: DrawList = .init(std.testing.allocator);
    defer list.deinit();
    for (0..4) |_| try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 0 }, .size = .{ 1, 1 } });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 0 }, .size = .{ 1, 1 }, .blend = .additive });
    const items = [_]Item{
        .{ .kind = .sprite, .index = 0, .depth = 5 },
        .{ .kind = .sprite, .index = 1, .depth = 4 },
        .{ .kind = .sprite, .index = 4, .depth = 3 },
        .{ .kind = .mesh, .index = 0, .depth = 2 },
        .{ .kind = .sprite, .index = 2, .depth = 1 },
        .{ .kind = .sprite, .index = 3, .depth = 0, .group = 0 },
    };
    const r: Recording = undefined;
    var d: Drawing = .{ .r = r, .items = &items, .peeled = true, .bends = true };
    d.r.list = &list;
    try std.testing.expectEqual(2, d.spriteRun(0));
    try std.testing.expectEqual(1, d.spriteRun(2));
    try std.testing.expectEqual(1, d.spriteRun(4));
    d.peeled = false;
    try std.testing.expectEqual(2, d.spriteRun(4));
}

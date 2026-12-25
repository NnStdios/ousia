//! Draws a scene's transparent things in `transparent_order`'s order, each
//! by the pass that draws its kind, after everything solid, with particles
//! in the gaps `particle_order` leaves between them and in the groups they
//! cross. Glass is drawn
//! after `GlassPass` copied what is behind it and drew its back faces.
//! Groups of things one order cannot get right are drawn layer by layer,
//! far to near: each layer's depth is peeled first, then the group's sprites
//! and particles behind it are drawn, then the layer itself, as glass reading what is
//! behind it so far; groups apart on screen share each layer's pause. With
//! refraction off, or where nothing can be copied, glass tints what is
//! behind it by blending instead, and nothing is copied.

const std = @import("std");
const vk = @import("vulkan");
const depth = @import("depth.zig");
const GlassChain = @import("GlassChain.zig");
const glass_cover = @import("glass_cover.zig");
const GlassPass = @import("GlassPass.zig");
const GlassTargets = @import("GlassTargets.zig");
const GlassDetail = @import("../GlassDetail.zig");
const DrawList = @import("../DrawList.zig");
const Frame = @import("../Frame.zig");
const Frustum = @import("../Frustum.zig");
const core = @import("core");
const material_sections = @import("MaterialSections.zig");
const Meshes = @import("Meshes.zig");
const ParticlePass = @import("ParticlePass.zig");
const PixelRect = @import("PixelRect.zig");
const Mesh = @import("../Mesh.zig");
const MeshParts = @import("MeshParts.zig");
const MeshPass = @import("MeshPass.zig");
const particle_order = @import("particle_order.zig");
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
/// What glass gives up with distance, before each material's own override.
detail: GlassDetail = .{},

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
/// `view_projection` see them, for `record`, with particles only in `clouds`.
pub fn prepare(pass: *TransparentPass, gpa: std.mem.Allocator, list: *const DrawList, clouds: []const Aabb, view: Mat4, view_projection: Mat4, frustum: Frustum, projection_scale: f32) std.mem.Allocator.Error!Prepared {
    const first = pass.items.items.len;
    const first_group = pass.groups.items.len;
    const distances: transparent_order.Distances = .{ .detail = pass.detail, .projection_scale = projection_scale };
    try transparent_order.collect(gpa, &pass.items, list, view, view_projection, frustum, distances);
    try transparent_order.group(gpa, pass.items.items[first..], &pass.groups, &pass.scratch, list, clouds, view, view_projection, pass.layers_max, distances);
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

/// Whether drawing `prepared` may pause the scene's drawing, for glass or for peeling.
pub fn mayPause(pass: *const TransparentPass, prepared: Prepared) bool {
    for (pass.order(prepared)) |item| if (item.kind != .sprite) return true;
    return false;
}

/// The groups `prepared` holds.
pub fn groupsOf(pass: *const TransparentPass, prepared: Prepared) []const Group {
    return pass.groups.items[prepared.first_group..][0..prepared.group_count];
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
    /// Drawn in the scene's layer, with the sprites; null for none.
    particles: ?ParticlePass.Drawing,
    frustum: Frustum,
    view: Mat4,
    view_projection: Mat4,
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
    /// Of the target.
    extent: vk.Extent2D,
};

/// Records what of `layer` `prepared` orders and `r.parts` asks for:
/// sprites with `sprites`, and transparent surfaces with `transparent` and
/// their kind's part. Groups are peeled where glass can read what is behind
/// it and their surfaces are drawn, and drawn in the list's order elsewhere,
/// as masks need no more. The scene's layer goes before held solids are
/// drawn, so its glass never shows them; the held layer after.
pub fn record(pass: *const TransparentPass, prepared: Prepared, layer: DrawList.Layer, r: Recording) Error!void {
    const items = pass.order(prepared);
    const held_first = firstHeld(items);
    const begin, const end = switch (layer) {
        .scene => .{ 0, held_first },
        .held => .{ held_first, items.len },
    };
    const particles = if (layer == .scene and r.parts.sprites) r.particles else null;
    if (begin == end and particles == null) return;
    const groups = pass.groupsOf(prepared);
    r.vkd.cmdSetScissor(r.command_buffer, 0, &.{r.scissor});
    var with_detail = r;
    with_detail.surfaces.detail = pass.detail;
    var clouds: [particle_order.clouds_max]Cloud = undefined;
    var d: Drawing = .{
        .r = with_detail,
        .items = items,
        .peeled = r.glass.canCopy() and r.parts.transparent,
        .bends = r.glass.canCopy() and pass.refraction,
        .particles = particles,
        .clouds = if (particles) |p| cloudsOf(r, p, &clouds) else &.{},
    };
    var i = begin;
    while (i < end) {
        const item = items[i];
        d.particlesBefore(i);
        if (d.isGrouped(item)) {
            const the_group = groups[item.group];
            if (the_group.first == i and the_group.batch == item.group) try d.batch(groups, item.group, i);
            if (item.kind == .sprite) d.sprite_instance += 1;
            i += 1;
            continue;
        }
        if (item.group != transparent_order.no_group and groups[item.group].first == i) d.crossingParticles(item.group);
        if (item.kind == .sprite) {
            const count = d.spriteRun(i);
            d.sprites(i, d.sprite_instance, count, .{});
            d.sprite_instance += count;
            i += count;
            continue;
        }
        i += 1;
        if (isDrawn(item, r.parts)) try d.alone(item);
    }
    d.particlesLeft();
}

/// A box particles may be anywhere in.
const Cloud = struct {
    reach: transparent_order.Reach,
    /// The pixels they may cover.
    rect: PixelRect,
};

/// A group in a batch drawn together.
const Member = struct {
    id: u32,
    group: Group,
    /// Of the particles crossing it; null when none may.
    particle_gap: ?u32,
    /// The pixels it and they may cover.
    rect: PixelRect,
    /// The descriptor slot of its last layer peeled, 0 before the first.
    farther: u32 = 0,

    fn has(member: Member, layer: u32) bool {
        return layer < member.group.layers;
    }

    /// Whether anything is drawn between its layers.
    fn isCrossed(member: Member) bool {
        return member.group.sprites or member.particle_gap != null;
    }
};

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
    particles: ?ParticlePass.Drawing = null,
    /// Hold all of `particles`.
    clouds: []const Cloud = &.{},
    /// The next gap of `particles` to draw.
    particle_gap: u32 = 0,

    /// Draws the particles farther than the boundaries up to item `item`.
    fn particlesBefore(d: *Drawing, item: usize) void {
        const particles = d.particles orelse return;
        for (particles.ordered.boundaries[d.particle_gap..]) |boundary| {
            if (boundary.item > item) break;
            d.particleGap(particles);
        }
    }

    /// Draws the particles not drawn yet.
    fn particlesLeft(d: *Drawing) void {
        const particles = d.particles orelse return;
        while (d.particle_gap <= particles.ordered.boundaries.len) d.particleGap(particles);
    }

    /// Draws the next gap, unless no cloud is as deep as it is.
    fn particleGap(d: *Drawing, particles: ParticlePass.Drawing) void {
        const gap = d.particle_gap;
        d.particle_gap += 1;
        const boundaries = particles.ordered.boundaries;
        const far = if (gap == 0) std.math.inf(f32) else boundaries[gap - 1].depth;
        const near = if (gap == boundaries.len) -std.math.inf(f32) else boundaries[gap].depth;
        const rect = cloudsRect(d.clouds, near, far);
        if (rect.isEmpty()) return;
        d.particlesIn(particles, gap, .{});
        d.r.glass.drew(rect);
    }

    /// Draws all particles crossing group `id` where its layers are not
    /// peeled, and which of them are behind which surface is not known.
    fn crossingParticles(d: *Drawing, id: u32) void {
        const particles = d.particles orelse return;
        d.particlesIn(particles, particles.ordered.gapIn(id) orelse return, .{});
        d.r.glass.drew(cloudsRect(d.clouds, -std.math.inf(f32), std.math.inf(f32)));
    }

    /// Draws the particles of gap `gap`, only their fragments `between`.
    fn particlesIn(d: *Drawing, particles: ParticlePass.Drawing, gap: u32, between: SpritePass.Between) void {
        d.state.use(d.r, .sprite, .scene);
        particles.record(d.r.vkd, d.r.command_buffer, d.r.textures, d.r.scene, gap, between);
    }

    fn isGrouped(d: *const Drawing, item: Item) bool {
        return d.peeled and item.group != transparent_order.no_group;
    }

    /// Draws surface `item` by itself: glass that bends after a copy of what
    /// is behind it and its back faces.
    fn alone(d: *Drawing, item: Item) Error!void {
        const r = d.r;
        const rect = itemRect(r, item);
        var surfaces = r.surfaces;
        var sides: [Mesh.flat_sides_max]DrawList.FlatSide = undefined;
        surfaces.flat_sides = flatSidesOf(r, item, &sides);
        const bends = d.bends and item.bends;
        if (materialOf(r.list, item).letsLightThrough() and bends) {
            try r.glass.pause(r.vkd, r.command_buffer);
            r.glass.refresh(r.vkd, r.command_buffer, coverOf(r, item));
            if (surfaces.flat_sides.len == 0) {
                r.glass.beginBack(r.vkd, r.command_buffer, &.{rect});
                surfaces.peel = .{ .scene = r.glass.sceneDepthSlot() };
                try d.surface(surfaces, item, .glass_back);
                r.glass.endBack(r.vkd, r.command_buffer);
            }
            r.glass.proceed(r.vkd, r.command_buffer);
            d.state = .{};
            surfaces.glass = r.glass.frame(item.layer, depth.layerViewport(r.viewport, item.layer), rect, item.nearest);
        } else {
            surfaces.glass = .{};
        }
        surfaces.glass.box = boxOf(r, item);
        surfaces.glass.piece_size = item.size;
        surfaces.peel = .{};
        try d.surface(surfaces, item, frontSide(bends));
        r.glass.drew(rect);
    }

    /// The front side's drawing: reading a copy of what is behind when `bends`, tinting it otherwise.
    fn frontSide(bends: bool) MeshParts.Side {
        return if (bends) .front else .front_tinted;
    }

    /// Whether `the_group`'s glass reads a copy of what is behind it.
    fn reads(d: *const Drawing, the_group: Group) bool {
        return the_group.glass and the_group.bends and d.bends;
    }

    /// Draws the groups of the batch group `leader` leads, from item `start`
    /// on, layer by layer far to near, sharing each layer's pause and copies;
    /// then what is nearer than each group's last layer, as `rest`.
    fn batch(d: *Drawing, groups: []const Group, leader: u32, start: usize) Error!void {
        var buffer: [transparent_order.batch_groups_max]Member = undefined;
        var count: usize = 0;
        var layers: u32 = 0;
        for (groups[leader..], leader..) |the_group, id| {
            if (the_group.batch != leader) continue;
            buffer[count] = d.memberOf(the_group, @intCast(id), start);
            count += 1;
            layers = @max(layers, the_group.layers);
        }
        const batched = buffer[0..count];
        for (0..layers) |layer| try d.batchLayer(batched, @intCast(layer), start);
        for (batched) |member| {
            d.memberSprites(member, start, .{ .farther = member.farther });
            try d.rest(member.group, member.id, start, member.rect, member.farther);
            d.r.glass.drew(member.rect);
        }
    }

    /// Group `id`, `the_group`, none of its layers drawn yet, of items from `start` on.
    fn memberOf(d: *const Drawing, the_group: Group, id: u32, start: usize) Member {
        var member: Member = .{ .id = id, .group = the_group, .particle_gap = null, .rect = d.groupRect(id, start) };
        const particles = d.particles orelse return member;
        member.particle_gap = particles.ordered.gapIn(id) orelse return member;
        for (d.clouds) |cloud| {
            if (cloud.reach.overlaps(the_group.reach)) member.rect = member.rect.merged(cloud.rect);
        }
        return member;
    }

    /// Draws the sprites, then the particles, that cross `member`, of items
    /// from `start` on, only their fragments `between`.
    fn memberSprites(d: *Drawing, member: Member, start: usize, between: SpritePass.Between) void {
        if (member.group.sprites) d.groupSprites(member.id, start, between);
        if (member.particle_gap) |gap| d.particlesIn(d.particles.?, gap, between);
    }

    /// Peels and draws layer `layer` of the groups in `batched` that have
    /// it. The peel images keep the others' last layers, as only the rects
    /// of those peeled are cleared.
    fn batchLayer(d: *Drawing, batched: []Member, layer: u32, start: usize) Error!void {
        const r = d.r;
        var rects_buffer: [transparent_order.batch_groups_max]PixelRect = undefined;
        var rect_count: usize = 0;
        var any_sprites = false;
        var glass_reads = false;
        for (batched) |member| {
            if (!member.has(layer)) continue;
            rects_buffer[rect_count] = member.rect;
            rect_count += 1;
            any_sprites = any_sprites or member.isCrossed();
            glass_reads = glass_reads or d.reads(member.group);
        }
        const rects = rects_buffer[0..rect_count];
        const which: GlassPass.PeelImage = @intCast(layer % 2);
        try r.glass.pause(r.vkd, r.command_buffer);
        r.glass.beginPeel(r.vkd, r.command_buffer, which, rects);
        d.state = .{};
        for (batched) |member| {
            if (member.has(layer)) try d.members(member.id, start, .peel, .{ .farther = member.farther, .scene = r.glass.sceneDepthSlot() }, .{}, false);
        }
        r.glass.endPeel(r.vkd, r.command_buffer, which);
        const nearer = r.glass.peelSlot(which);
        if (any_sprites) {
            r.glass.proceed(r.vkd, r.command_buffer);
            d.state = .{};
            for (batched) |member| {
                if (!member.has(layer) or !member.isCrossed()) continue;
                d.memberSprites(member, start, .{ .farther = member.farther, .nearer = nearer });
                r.glass.drew(member.rect);
            }
            if (glass_reads) try r.glass.pause(r.vkd, r.command_buffer);
        }
        if (glass_reads) {
            r.glass.refresh(r.vkd, r.command_buffer, d.sharedCover(batched, layer, start));
            r.glass.beginBack(r.vkd, r.command_buffer, rects);
            d.state = .{};
            for (batched) |member| {
                if (member.has(layer) and member.group.glass) try d.members(member.id, start, .glass_back, .{ .nearer = nearer, .scene = r.glass.sceneDepthSlot() }, .{}, true);
            }
            r.glass.endBack(r.vkd, r.command_buffer);
        }
        if (!any_sprites or glass_reads) r.glass.proceed(r.vkd, r.command_buffer);
        d.state = .{};
        for (batched) |*member| {
            if (!member.has(layer)) continue;
            const layer_of = d.items[member.group.first].layer;
            const member_reads = d.reads(member.group);
            const glass: material_sections.Glass = if (member_reads) r.glass.frame(layer_of, depth.layerViewport(r.viewport, layer_of), member.rect, member.group.reach.far) else .{};
            try d.members(member.id, start, frontSide(member_reads), .{ .farther = member.farther, .layer = nearer }, glass, false);
            r.glass.drew(member.rect);
            member.farther = nearer;
        }
    }

    /// What the copy read by layer `layer` of the groups in `batched`, of items
    /// from `start` on, leaves out: all that is nearer than them, if some of
    /// their glass blurs.
    fn sharedCover(d: *const Drawing, batched: []const Member, layer: u32, start: usize) ?GlassChain.Cover {
        var nearest = std.math.inf(f32);
        var blurs = false;
        for (d.items[start..]) |item| {
            if (item.kind == .sprite) continue;
            const read = for (batched) |member| {
                if (item.group == member.id and member.has(layer) and d.reads(member.group)) break true;
            } else false;
            if (!read) continue;
            nearest = @min(nearest, item.nearest);
            blurs = blurs or glass_cover.blurs(materialOf(d.r.list, item));
        }
        return if (blurs) glass_cover.nearerThan(nearest, seenBy(d.r, d.items[start].layer)) else null;
    }

    /// Draws `side` of the surfaces of group `id` from item `first` on, kept
    /// to `peel` and reading `glass`, only those letting light through when `only_glass`.
    fn members(d: *Drawing, id: u32, first: usize, side: MeshParts.Side, peel: Peel, glass: material_sections.Glass, only_glass: bool) Error!void {
        var surfaces = d.r.surfaces;
        surfaces.peel = peel;
        surfaces.glass = glass;
        for (d.items[first..]) |item| {
            if (item.group != id or item.kind == .sprite or !isDrawn(item, d.r.parts)) continue;
            var sides: [Mesh.flat_sides_max]DrawList.FlatSide = undefined;
            surfaces.flat_sides = flatSidesOf(d.r, item, &sides);
            // Glass whose sides are known needs no picture of its back faces.
            if (only_glass and (!materialOf(d.r.list, item).letsLightThrough() or surfaces.flat_sides.len > 0)) continue;
            surfaces.glass = if (side == .front_tinted) .{} else glass;
            surfaces.glass.box = boxOf(d.r, item);
            surfaces.glass.piece_size = item.size;
            try d.surface(surfaces, item, side);
        }
    }

    /// Draws what is left of group `id`, `the_group`, covering `rect`: its
    /// surfaces nearer than the layer in `farther`, all at once, so in no
    /// order among themselves.
    fn rest(d: *Drawing, the_group: Group, id: u32, first: usize, rect: PixelRect, farther: u32) Error!void {
        const r = d.r;
        switch (the_group.rest) {
            .none => {},
            // Seldom anything is there, so it is tinted rather than paused for.
            .unlikely => try d.members(id, first, .front_tinted, .{ .farther = farther }, .{}, false),
            .likely => {
                const glass_reads = d.reads(the_group);
                if (glass_reads) {
                    try r.glass.pause(r.vkd, r.command_buffer);
                    r.glass.refresh(r.vkd, r.command_buffer, null);
                    r.glass.beginBack(r.vkd, r.command_buffer, &.{rect});
                    d.state = .{};
                    try d.members(id, first, .glass_back, .{ .scene = r.glass.sceneDepthSlot() }, .{}, true);
                    r.glass.endBack(r.vkd, r.command_buffer);
                    r.glass.proceed(r.vkd, r.command_buffer);
                    d.state = .{};
                }
                const layer_of = d.items[first].layer;
                const glass: material_sections.Glass = if (glass_reads) r.glass.frame(layer_of, depth.layerViewport(r.viewport, layer_of), rect, the_group.reach.far) else .{};
                try d.members(id, first, frontSide(glass_reads), .{ .farther = farther }, glass, false);
            },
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
    fn groupRect(d: *const Drawing, id: u32, first: usize) PixelRect {
        var rect: PixelRect = .empty;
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

/// The flat sides of surface `item` in the world, in `buffer`; none for what
/// is not glass, or may be bent out of the shape it was loaded in.
fn flatSidesOf(r: Recording, item: Item, buffer: *[Mesh.flat_sides_max]DrawList.FlatSide) []const DrawList.FlatSide {
    if (!materialOf(r.list, item).letsLightThrough()) return &.{};
    return switch (item.kind) {
        .world => r.list.world.?.surfaces[item.index].flat_sides,
        .mesh => {
            const draw = r.list.meshes.items[item.index];
            return material_sections.placedSides(draw.parts.?[item.part].flat_sides, draw.transform, buffer);
        },
        .skinned => &.{},
        .sprite => unreachable, // sprites are not glass
    };
}

/// What the copy glass `item` reads leaves out: what is before it, if it blurs; null if it does not, or may be bent out of its box.
fn coverOf(r: Recording, item: Item) ?GlassChain.Cover {
    if (item.kind == .skinned or !glass_cover.blurs(materialOf(r.list, item))) return null;
    const placed = placedBounds(r, item) orelse return null;
    const box: material_sections.Box = .ofOriented(placed.oriented orelse .ofAabb(placed.box), placed.transform);
    return glass_cover.of(box, seenBy(r, item.layer));
}

/// How things of `layer` are seen.
fn seenBy(r: Recording, layer: DrawList.Layer) glass_cover.Seen {
    return .{
        .view = r.view,
        .view_projection = r.view_projection,
        .viewport = depth.layerViewport(r.viewport, layer),
        .range = depth.layerRange(layer),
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
fn itemRect(r: Recording, item: Item) PixelRect {
    const placed = placedBounds(r, item) orelse return .whole(r.extent);
    return PixelRect.of(placed.box, placed.transform, r.view_projection, depth.layerViewport(r.viewport, item.layer), r.extent);
}

/// The tightest box `item` has, for glass tinting what is behind it, or
/// fading into that look far away; none when its part has no bounds.
fn boxOf(r: Recording, item: Item) material_sections.Box {
    const placed = placedBounds(r, item) orelse return .{};
    return .ofOriented(placed.oriented orelse .ofAabb(placed.box), placed.transform);
}

/// The pixels `sprite` may cover, turned any way.
fn spriteRect(r: Recording, sprite: DrawList.Sprite) PixelRect {
    return PixelRect.of(transparent_order.spriteBox(sprite), .identity, r.view_projection, r.viewport, r.extent);
}

/// The clouds holding all of `particles`, in `buffer`.
fn cloudsOf(r: Recording, particles: ParticlePass.Drawing, buffer: *[particle_order.clouds_max]Cloud) []const Cloud {
    const boxes = particles.ordered.clouds;
    for (boxes, buffer[0..boxes.len]) |box, *cloud| cloud.* = .{
        .reach = .of(box, .identity, r.view, r.view_projection),
        .rect = PixelRect.of(box, .identity, r.view_projection, depth.layerViewport(r.viewport, .scene), r.extent),
    };
    return buffer[0..boxes.len];
}

/// The pixels particles `near` to `far` deep may cover; empty when none can
/// be that deep. A hair wider in depth, as the GPU rounds depths its own way.
fn cloudsRect(clouds: []const Cloud, near: f32, far: f32) PixelRect {
    var rect: PixelRect = .empty;
    for (clouds) |cloud| {
        const slack = 1e-3 + 1e-5 * @abs(cloud.reach.far);
        if (cloud.reach.far + slack >= near and cloud.reach.near - slack <= far) rect = rect.merged(cloud.rect);
    }
    return rect;
}

/// Where held things start in `items`, which has them after the rest.
fn firstHeld(items: []const Item) usize {
    for (items, 0..) |item, i| {
        if (item.layer == .held) return i;
    }
    return items.len;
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

test "a gap is drawn over the clouds that are as deep as it is, and only those" {
    const near_rect: PixelRect = .whole(.{ .width = 4, .height = 4 });
    const far_rect: PixelRect = .whole(.{ .width = 9, .height = 2 });
    const reach: transparent_order.Reach = .{ .low = @splat(-1), .high = @splat(1), .near = 1, .far = 2, .size = 1 };
    var clouds: [2]Cloud = .{ .{ .reach = reach, .rect = near_rect }, .{ .reach = reach, .rect = far_rect } };
    clouds[1].reach.near = 8;
    clouds[1].reach.far = 9;
    const inf = std.math.inf(f32);
    try std.testing.expectEqual(near_rect, cloudsRect(&clouds, 1.5, 1.6));
    try std.testing.expectEqual(near_rect, cloudsRect(&clouds, -inf, 5));
    try std.testing.expectEqual(far_rect, cloudsRect(&clouds, 5, inf));
    try std.testing.expect(cloudsRect(&clouds, 3, 7).isEmpty());
    try std.testing.expectEqual(near_rect.merged(far_rect), cloudsRect(&clouds, -inf, inf));
}

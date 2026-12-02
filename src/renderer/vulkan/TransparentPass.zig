//! Draws a scene's transparent things in `transparent_order`'s order, each
//! by the pass that draws its kind, after everything solid.

const std = @import("std");
const vk = @import("vulkan");
const depth = @import("depth.zig");
const DrawList = @import("../DrawList.zig");
const Frame = @import("../Frame.zig");
const Frustum = @import("../Frustum.zig");
const core = @import("core");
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
const Mat4 = core.math.Mat4;

/// Owns the frame's draw order; free with `deinit`. Main thread only.
pub const TransparentPass = @This();

/// One scene's share of the draw order.
pub const Prepared = struct {
    first: u32,
    count: u32,
};

/// The draw order of every scene this frame, each a run of its own.
items: std.ArrayList(Item) = .empty,

pub fn deinit(pass: *TransparentPass, gpa: std.mem.Allocator) void {
    pass.items.deinit(gpa);
}

/// Forgets the last frame's scenes.
pub fn reset(pass: *TransparentPass) void {
    pass.items.clearRetainingCapacity();
}

/// Orders the transparent things of `list` as `view` sees them, for `record`.
pub fn prepare(pass: *TransparentPass, gpa: std.mem.Allocator, list: *const DrawList, view: Mat4, frustum: Frustum) std.mem.Allocator.Error!Prepared {
    const first = pass.items.items.len;
    try transparent_order.collect(gpa, &pass.items, list, view, frustum);
    return .{ .first = @intCast(first), .count = @intCast(pass.items.items.len - first) };
}

/// The order `prepared` holds.
pub fn order(pass: *const TransparentPass, prepared: Prepared) []const Item {
    return pass.items.items[prepared.first..][0..prepared.count];
}

/// The passes that draw each kind, and what they draw with.
pub const Recording = struct {
    world_pass: *WorldPass,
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
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
};

/// Records what `prepared` orders and `r.parts` asks for: sprites with
/// `sprites`, and transparent surfaces with `transparent` and their kind's part.
pub fn record(pass: *const TransparentPass, prepared: Prepared, r: Recording) SurfaceDrawing.Error!void {
    const items = pass.order(prepared);
    if (items.len == 0) return;
    r.vkd.cmdSetScissor(r.command_buffer, 0, &.{r.scissor});
    var state: State = .{};
    var sprite_instance: u32 = 0;
    var i: usize = 0;
    while (i < items.len) {
        const item = items[i];
        if (item.kind == .sprite) {
            const blend = r.list.sprites.items[item.index].blend;
            const count = spriteRun(items[i..], r.list, blend);
            if (r.parts.sprites) {
                state.use(r, .sprite, .scene);
                SpritePass.recordRun(r.sprite_pipelines, r.vkd, r.command_buffer, r.textures, r.sprites, r.scene, blend, sprite_instance, count);
            }
            sprite_instance += count;
            i += count;
            continue;
        }
        i += 1;
        if (!isDrawn(item, r.parts)) continue;
        state.use(r, item.kind, item.layer);
        switch (item.kind) {
            .world => try r.world_pass.recordOne(r.world_pipelines, r.surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, r.list.world.?, r.scene, r.frustum, item.index),
            .mesh => try r.mesh_pass.recordPart(r.mesh_pipelines, r.surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, r.list, r.draws, r.scene, item.index, item.part),
            .skinned => try r.skinned_pass.recordPart(r.skinned_pipelines, r.surfaces, r.vkd, r.command_buffer, r.meshes, r.textures, r.list, r.skinned, r.scene, item.index, item.part),
            .sprite => unreachable, // drawn in runs above
        }
    }
}

/// How many sprites of `blend` lead `items`, which draw as one.
fn spriteRun(items: []const Item, list: *const DrawList, blend: DrawList.Sprite.Blend) u32 {
    var count: u32 = 0;
    for (items) |item| {
        if (item.kind != .sprite or list.sprites.items[item.index].blend != blend) break;
        count += 1;
    }
    return count;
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

test "a run of sprites ends at another blend or kind" {
    var list: DrawList = .init(std.testing.allocator);
    defer list.deinit();
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 0 }, .size = .{ 1, 1 } });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 0 }, .size = .{ 1, 1 } });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0, .z = 0 }, .size = .{ 1, 1 }, .blend = .additive });
    const items = [_]Item{
        .{ .kind = .sprite, .index = 0, .depth = 3 },
        .{ .kind = .sprite, .index = 1, .depth = 2 },
        .{ .kind = .sprite, .index = 2, .depth = 1 },
        .{ .kind = .mesh, .index = 0, .depth = 0 },
    };
    try std.testing.expectEqual(2, spriteRun(&items, &list, .alpha));
    try std.testing.expectEqual(1, spriteRun(items[2..], &list, .additive));
    try std.testing.expectEqual(0, spriteRun(items[3..], &list, .alpha));
}

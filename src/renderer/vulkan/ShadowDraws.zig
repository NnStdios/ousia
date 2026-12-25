//! Draws what casts shadows into shadow maps, only its depth: the world and
//! what moves in it. For suns (`SunShadowPass`) and dynamic lights
//! (`LightShadowPass`), which say through which `View` each is seen.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Meshes = @import("Meshes.zig");
const MeshPass = @import("MeshPass.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const SkinnedPass = @import("SkinnedPass.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Material = @import("../Material.zig");

const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

/// Owns its pipelines; free with `deinit` once the GPU is idle. Main thread only.
pub const ShadowDraws = @This();

/// How a light sees the world. The dot products of (world point, 1) with
/// `to_u`, `to_v`, and `to_depth`, over that with `to_w`, are its place in
/// the map, 0 to 1, and its depth, 1 nearest the light. Must match
/// `ShadowView` in `shaders/shadow.slang`.
pub const View = extern struct {
    to_u: [4]f32,
    to_v: [4]f32,
    to_depth: [4]f32,
    to_w: [4]f32,
    /// 1 flattens what is nearer than depth 1 onto it, 0 leaves it out.
    flattens: u32,
    padding: [3]u32 = @splat(0),
};

/// The scene shadow maps are drawn for.
pub const Source = struct {
    list: *const DrawList,
    /// World position.
    camera: Vec3,
};

/// Something of a list that may move and casts a shadow.
pub const Caster = struct {
    shape: Shape,
    /// Among the list's meshes or skinned meshes.
    index: u32,
};

/// Must match `DrawConstants` in `shaders/shadow.slang`.
const DrawConstants = extern struct {
    view: vk.DeviceAddress,
    vertices: vk.DeviceAddress,
    draw: vk.DeviceAddress = 0,
    skin: vk.DeviceAddress = 0,
    joints: vk.DeviceAddress = 0,
    material: MaterialConstants = undefined,
};

/// What a shadow is of.
pub const Shape = enum {
    world,
    mesh,
    skinned,

    fn vertexEntry(shape: Shape) [:0]const u8 {
        return switch (shape) {
            .world => "worldVertex",
            .mesh => "meshVertex",
            .skinned => "skinnedVertex",
        };
    }
};

/// Cut ones have holes, so a fragment stage.
const Cut = enum { solid, cut };

const Pipelines = std.EnumArray(Shape, std.EnumArray(Cut, PipelineVariants));

/// Of the maps; see `ShadowImages.format`.
format: vk.Format,
pipelines: Pipelines = .initFill(.initFill(.{})),

pub fn deinit(draws: *ShadowDraws, builder: PipelineVariants.Builder) void {
    for (&draws.pipelines.values) |*cuts| for (&cuts.values) |*variants| variants.free(builder);
}

/// Something moving, and the world-space box around it.
pub const Boxed = struct { caster: Caster, box: Aabb };

/// Replaces `out` with everything of `list` that may move and casts shadows.
pub fn findCasters(gpa: std.mem.Allocator, out: *std.ArrayList(Boxed), list: *const DrawList, meshes: *const Meshes) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    for (list.meshes.items, 0..) |draw, i| {
        if (!casts(draw)) continue;
        const bounds = meshes.boundsOf(draw.mesh) orelse continue;
        try out.append(gpa, .{ .caster = .{ .shape = .mesh, .index = @intCast(i) }, .box = bounds.placed(draw.transform) });
    }
    for (list.skinned.items, 0..) |skinned, i| {
        if (!casts(skinned.draw)) continue;
        const bounds = meshes.boundsOf(skinned.draw.mesh) orelse continue;
        const joints = list.joints.items[skinned.first_joint..][0..skinned.joint_count];
        try out.append(gpa, .{ .caster = .{ .shape = .skinned, .index = @intCast(i) }, .box = bounds.posed(skinned.draw.transform, joints) });
    }
}

/// Held things cast none, as they are not where they seem to be.
pub fn casts(draw: DrawList.MeshDraw) bool {
    if (draw.layer != .scene) return false;
    for (draw.parts orelse return true) |part| if (!part.material.isTransparent()) return true;
    return false;
}

/// Changes when the shadow of `world` does, as when the image cutting holes
/// in a fence arrives; a new lightmap leaves it.
pub fn fingerprintOf(world: DrawList.World) u64 {
    var hash: std.hash.Wyhash = .init(0);
    hash.update(std.mem.asBytes(&world.mesh.handle.id));
    for (world.surfaces) |*surface| {
        const material = surface.material;
        const is_solid = !material.isTransparent();
        hash.update(std.mem.asBytes(&[_]u32{ surface.first_index, surface.index_count, @intFromBool(is_solid) }));
        if (is_solid) hash.update(std.mem.asBytes(&material.alpha_cutoff));
        if (is_solid and material.alpha_cutoff > 0) hashOpacity(&hash, material.geometry_opacity);
    }
    return hash.final();
}

/// Adds what decides the shadow of `caster`, of `list`, to `hash`. False when
/// it may change without the hash doing so.
pub fn hashCaster(hash: *std.hash.Wyhash, list: *const DrawList, caster: Caster) bool {
    // Posed anew each frame.
    if (caster.shape != .mesh) return false;
    const draw = list.meshes.items[caster.index];
    hash.update(std.mem.asBytes(&draw.mesh.handle.id));
    hash.update(std.mem.asBytes(&draw.transform));
    for (draw.parts orelse &.{}) |part| {
        const is_solid = !part.material.isTransparent();
        // Its image may still be loading.
        if (is_solid and part.material.alpha_cutoff > 0) return false;
        hash.update(std.mem.asBytes(&[_]u32{ part.first_index, part.index_count, @intFromBool(is_solid) }));
    }
    return true;
}

fn hashOpacity(hash: *std.hash.Wyhash, opacity: Material.Value) void {
    hash.update(std.mem.asBytes(&opacity.value));
    const image = opacity.image orelse return;
    hash.update(std.mem.asBytes(&image.texture.handle.id));
    hash.update(&.{ @intCast(@backingInt(image.wrap_u)), @intCast(@backingInt(image.wrap_v)), @intCast(@backingInt(opacity.channel)) });
}

/// Begins drawing into maps, with the meshes of `list` whose data at `draws`
/// and `skinned` the scene drawing it was prepared with.
pub fn begin(self: *ShadowDraws, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, builder: PipelineVariants.Builder, textures: *const Textures, meshes: *const Meshes, list: *const DrawList, draws: vk.DeviceAddress, skinned: SkinnedPass.Prepared) PipelineVariants.Error!Recording {
    const r: Recording = .{
        .vkd = vkd,
        .command_buffer = command_buffer,
        .pipelines = try self.pipelinesFor(builder),
        .textures = textures,
        .meshes = meshes,
        .list = list,
        .draws = draws,
        .skinned = skinned,
    };
    vkd.cmdBindDescriptorSets(command_buffer, .graphics, r.pipelines.get(.world).get(.solid).layout, 0, &.{textures.set}, null);
    return r;
}

/// What draws into the maps of one frame.
pub const Recording = struct {
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    pipelines: std.EnumArray(Shape, std.EnumArray(Cut, Pipeline)),
    textures: *const Textures,
    meshes: *const Meshes,
    list: *const DrawList,
    draws: vk.DeviceAddress,
    skinned: SkinnedPass.Prepared,
    bound: vk.Pipeline = .null,

    /// Draws the surfaces of the list's world that `seer.sees` into the view at `address`, neighbouring solid ones as one.
    pub fn world(r: *Recording, address: vk.DeviceAddress, seer: anytype) void {
        const w = r.list.world orelse return;
        const mesh = r.meshes.get(w.mesh) orelse return;
        r.vkd.cmdBindIndexBuffer(r.command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        var constants: DrawConstants = .{ .view = address, .vertices = mesh.vertices };
        var run: DrawList.Part = .{ .first_index = 0, .index_count = 0 };
        for (w.surfaces) |*surface| {
            const part: DrawList.Part = .{ .first_index = surface.first_index, .index_count = surface.index_count, .material = surface.material };
            if (!isDrawn(part, mesh.index_count) or !seer.sees(surface.bounds)) continue;
            if (surface.material.alpha_cutoff > 0) {
                r.draw(.world, part, &constants);
            } else if (run.first_index + run.index_count == part.first_index) {
                run.index_count += part.index_count;
            } else {
                r.draw(.world, run, &constants);
                run = .{ .first_index = part.first_index, .index_count = part.index_count };
            }
        }
        r.draw(.world, run, &constants);
    }

    /// Draws `c`, of the list, into the view at `address`.
    pub fn caster(r: *Recording, c: Caster, address: vk.DeviceAddress) void {
        const mesh_draw = switch (c.shape) {
            .mesh => r.list.meshes.items[c.index],
            .skinned => r.list.skinned.items[c.index].draw,
            .world => unreachable, // never a `Caster`
        };
        const mesh = r.meshes.get(mesh_draw.mesh) orelse return;
        if (c.shape == .skinned and mesh.skin == 0) return;
        var constants: DrawConstants = .{ .view = address, .vertices = mesh.vertices, .draw = r.draws + c.index * @sizeOf(MeshPass.DrawData) };
        if (c.shape == .skinned) {
            constants.draw = r.skinned.draws + c.index * @sizeOf(MeshPass.DrawData);
            constants.skin = mesh.skin;
            constants.joints = r.skinned.joints + @as(u64, r.list.skinned.items[c.index].first_joint) * @sizeOf(Mat4);
        }
        r.vkd.cmdBindIndexBuffer(r.command_buffer, mesh.buffer, mesh.index_offset, .uint32);
        const whole = [_]DrawList.Part{.{ .first_index = 0, .index_count = mesh.index_count }};
        for (mesh_draw.parts orelse &whole) |part| {
            if (isDrawn(part, mesh.index_count)) r.draw(c.shape, part, &constants);
        }
    }

    /// Transparent parts let light past, and bad ranges are logged where the scene draws them.
    fn isDrawn(part: DrawList.Part, index_count: u32) bool {
        return !part.material.isTransparent() and @as(u64, part.first_index) + part.index_count <= index_count;
    }

    fn draw(r: *Recording, shape: Shape, part: DrawList.Part, constants: *DrawConstants) void {
        if (part.index_count == 0) return;
        const cut: Cut = if (part.material.alpha_cutoff > 0) .cut else .solid;
        const pipeline = r.pipelines.get(shape).get(cut);
        if (r.bound != pipeline.handle) r.vkd.cmdBindPipeline(r.command_buffer, .graphics, pipeline.handle);
        r.bound = pipeline.handle;
        // A destroyed texture is logged where the scene draws it.
        var stale = false;
        if (cut == .cut) constants.material = .init(part.material, r.textures, &stale);
        const size: u32 = if (cut == .cut) @sizeOf(DrawConstants) else @offsetOf(DrawConstants, "material");
        r.vkd.cmdPushConstants(r.command_buffer, pipeline.layout, push_constant_stages, 0, size, constants);
        r.vkd.cmdDrawIndexed(r.command_buffer, part.index_count, 1, part.first_index, 0, 0);
    }
};

const push_constant_stages: vk.ShaderStageFlags = .{ .vertex = true, .fragment = true };

/// Adds the pipelines it draws with to `warm_up`.
pub fn warmUp(draws: *const ShadowDraws, builder: PipelineVariants.Builder, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    for (std.enums.values(Shape)) |shape| {
        for (std.enums.values(Cut)) |cut| try draws.pipelines.getPtrConst(shape).getPtrConst(cut).warmUp(builder, draws.pipelineKey(), pipelineDesc(shape, cut), warm_up);
    }
}

fn pipelinesFor(draws: *ShadowDraws, builder: PipelineVariants.Builder) PipelineVariants.Error!std.EnumArray(Shape, std.EnumArray(Cut, Pipeline)) {
    var pipelines: std.EnumArray(Shape, std.EnumArray(Cut, Pipeline)) = undefined;
    for (std.enums.values(Shape)) |shape| {
        for (std.enums.values(Cut)) |cut| {
            pipelines.getPtr(shape).set(cut, try draws.pipelines.getPtr(shape).getPtr(cut).get(builder, draws.pipelineKey(), pipelineDesc(shape, cut)));
        }
    }
    return pipelines;
}

fn pipelineKey(draws: *const ShadowDraws) PipelineVariants.Key {
    return .{ .color_format = .undefined, .depth_format = draws.format };
}

fn pipelineDesc(shape: Shape, cut: Cut) Pipeline.Desc {
    return .{
        .spirv = &shaders.shadow,
        .vertex_entry = shape.vertexEntry(),
        .fragment_entry = if (cut == .cut) "fragmentCut" else null,
        .depth_test = true,
        // Both sides, so a ceiling that is one downward plane stops the light.
        .cull_mode = .{},
        .push_constant_size = @sizeOf(DrawConstants),
        .push_constant_stages = push_constant_stages,
        .name = "shadow",
    };
}

comptime {
    std.debug.assert(@sizeOf(View) == 80);
    std.debug.assert(@offsetOf(DrawConstants, "material") == 40 and @sizeOf(DrawConstants) == 112);
}

const testing = std.testing;

test "the world's fingerprint follows what cuts holes in it, not its light" {
    var texture: @import("../Texture.zig") = .{ .handle = undefined };
    texture.handle.id = 7;
    var material: Material = .{ .alpha_cutoff = 0.5 };
    var surfaces = [_]DrawList.World.Surface{.{
        .first_index = 0,
        .index_count = 3,
        .bounds = .{ .min = .zero, .max = .zero },
        .material = &material,
    }};
    var world: DrawList.World = .{ .mesh = undefined, .surfaces = &surfaces };
    world.mesh.handle.id = 1;
    const before = fingerprintOf(world);
    surfaces[0].lightmap = texture;
    try testing.expectEqual(before, fingerprintOf(world));
    material.geometry_opacity.image = .{ .texture = texture };
    const with_holes = fingerprintOf(world);
    try testing.expect(before != with_holes);
    material.blend = true;
    try testing.expect(with_holes != fingerprintOf(world));
}

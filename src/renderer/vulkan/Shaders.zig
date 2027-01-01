//! The games' own shaders and the pipelines made of them.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const engine_spirv = @import("shaders");
const zpool = @import("zpool");
const slot_pool = @import("slot_pool.zig");
const FrameSync = @import("FrameSync.zig");
const FullscreenPass = @import("FullscreenPass.zig");
const LooseGroundPass = @import("LooseGroundPass.zig");
const MaterialConstants = @import("MaterialConstants.zig").MaterialConstants;
const Extra = @import("MaterialPipelines.zig").Extra;
const MeshPass = @import("MeshPass.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const QuadPass = @import("QuadPass.zig");
const SkinnedPass = @import("SkinnedPass.zig");
const WorldPass = @import("WorldPass.zig");
const Material = @import("../Material.zig");
const Overlay = @import("../Overlay.zig");
const Shader = @import("../Shader.zig");

const log = core.log;

/// Owns every shader; free with `deinit` once the GPU is idle. Main thread only.
pub const Shaders = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{ TooManyShaders, InvalidShader };

/// A pass that draws games' surface shaders.
pub const ScenePass = enum { world, mesh, skinned };

/// What a surface shader is built into, one for each way of drawing with it.
pub const SurfacePipeline = enum {
    world,
    world_masked,
    world_detailed,
    world_detailed_masked,
    world_blended,
    world_detailed_blended,
    world_glass,
    world_glass_tinted,
    world_subsurface,
    world_subsurface_split,
    /// Of `LooseGroundPass`; only for shaders that something loose is drawn with.
    loose_ground,
    /// The same with triangles divided into finer ones where something was pressed in; only where `Device.tessellation` is.
    loose_ground_finer,
    mesh,
    mesh_detailed,
    mesh_blended,
    mesh_detailed_blended,
    mesh_glass,
    mesh_glass_tinted,
    mesh_subsurface,
    mesh_subsurface_split,
    skinned,
    skinned_detailed,
    skinned_blended,
    skinned_detailed_blended,
    skinned_glass,
    skinned_glass_tinted,
    skinned_subsurface,
    skinned_subsurface_split,

    /// As `material` is drawn by itself.
    pub fn of(scene_pass: ScenePass, material: *const Material) SurfacePipeline {
        if (!material.scattersInside() or material.isTransparent()) return .usual(scene_pass, material);
        return switch (scene_pass) {
            .world => .world_subsurface,
            .mesh => .mesh_subsurface,
            .skinned => .skinned_subsurface,
        };
    }

    /// As `material` is drawn without its subsurface.
    pub fn usual(scene_pass: ScenePass, material: *const Material) SurfacePipeline {
        if (material.letsLightThrough()) return switch (scene_pass) {
            .world => .world_glass,
            .mesh => .mesh_glass,
            .skinned => .skinned_glass,
        };
        const detailed = MaterialConstants.isDetailed(material);
        if (material.isTransparent()) return switch (scene_pass) {
            .world => if (detailed) .world_detailed_blended else .world_blended,
            .mesh => if (detailed) .mesh_detailed_blended else .mesh_blended,
            .skinned => if (detailed) .skinned_detailed_blended else .skinned_blended,
        };
        return switch (scene_pass) {
            .world => if (material.alpha_cutoff > 0)
                if (detailed) .world_detailed_masked else .world_masked
            else if (detailed) .world_detailed else .world,
            .mesh => if (detailed) .mesh_detailed else .mesh,
            .skinned => if (detailed) .skinned_detailed else .skinned,
        };
    }

    /// As glass reading no copy of what is behind is drawn instead; see `Pipeline.Blend.tinted`.
    pub fn tinted(which: SurfacePipeline) SurfacePipeline {
        return switch (which) {
            .world_glass => .world_glass_tinted,
            .mesh_glass => .mesh_glass_tinted,
            .skinned_glass => .skinned_glass_tinted,
            else => which,
        };
    }

    /// As a surface is drawn with the light entering it split off, for `SubsurfacePass` to spread.
    pub fn split(scene_pass: ScenePass) SurfacePipeline {
        return switch (scene_pass) {
            .world => .world_subsurface_split,
            .mesh => .mesh_subsurface_split,
            .skinned => .skinned_subsurface_split,
        };
    }

    /// Whether it is left out until something needs it, as few scenes do.
    pub fn isSubsurface(which: SurfacePipeline) bool {
        return switch (which) {
            .world_subsurface, .mesh_subsurface, .skinned_subsurface => true,
            .world_subsurface_split, .mesh_subsurface_split, .skinned_subsurface_split => true,
            else => false,
        };
    }

    fn isLooseGround(which: SurfacePipeline) bool {
        return which == .loose_ground or which == .loose_ground_finer;
    }

    fn pass(which: SurfacePipeline) ScenePass {
        return switch (which) {
            .loose_ground, .loose_ground_finer, .world, .world_masked, .world_detailed, .world_detailed_masked, .world_blended, .world_detailed_blended, .world_glass, .world_glass_tinted, .world_subsurface, .world_subsurface_split => .world,
            .mesh, .mesh_detailed, .mesh_blended, .mesh_detailed_blended, .mesh_glass, .mesh_glass_tinted, .mesh_subsurface, .mesh_subsurface_split => .mesh,
            .skinned, .skinned_detailed, .skinned_blended, .skinned_detailed_blended, .skinned_glass, .skinned_glass_tinted, .skinned_subsurface, .skinned_subsurface_split => .skinned,
        };
    }

    /// Drawn over the target, writing no depth.
    fn isBlended(which: SurfacePipeline) bool {
        return switch (which) {
            .world_blended, .world_detailed_blended, .mesh_blended, .mesh_detailed_blended, .skinned_blended, .skinned_detailed_blended => true,
            .world_glass, .mesh_glass, .skinned_glass => true,
            .world_glass_tinted, .mesh_glass_tinted, .skinned_glass_tinted => true,
            else => false,
        };
    }

    /// In `shaders/surface_shader.slang`.
    fn fragmentEntry(which: SurfacePipeline) [:0]const u8 {
        return switch (which) {
            .world => "worldMain",
            .world_masked => "worldMasked",
            .world_detailed => "worldDetailed",
            .world_detailed_masked => "worldDetailedMasked",
            .world_blended => "worldBlended",
            .world_detailed_blended => "worldDetailedBlended",
            .world_glass => "worldGlass",
            .world_glass_tinted => "worldGlassTinted",
            .world_subsurface => "worldSubsurface",
            .world_subsurface_split => "worldSubsurfaceSplit",
            .loose_ground, .loose_ground_finer => "looseMain",
            .mesh => "meshMain",
            .mesh_detailed => "meshDetailed",
            .mesh_blended => "meshBlended",
            .mesh_detailed_blended => "meshDetailedBlended",
            .mesh_glass => "meshGlass",
            .mesh_glass_tinted => "meshGlassTinted",
            .mesh_subsurface => "meshSubsurface",
            .mesh_subsurface_split => "meshSubsurfaceSplit",
            .skinned => "skinnedMain",
            .skinned_detailed => "skinnedDetailed",
            .skinned_blended => "skinnedBlended",
            .skinned_detailed_blended => "skinnedDetailedBlended",
            .skinned_glass => "skinnedGlass",
            .skinned_glass_tinted => "skinnedGlassTinted",
            .skinned_subsurface => "skinnedSubsurface",
            .skinned_subsurface_split => "skinnedSubsurfaceSplit",
        };
    }

    /// The one for `desc`, which may want details the material does not.
    fn withDetails(which: SurfacePipeline, desc: Shader.Desc) SurfacePipeline {
        if (!desc.detailed) return which;
        return switch (which) {
            .world, .world_detailed => .world_detailed,
            .world_masked, .world_detailed_masked => .world_detailed_masked,
            .world_blended, .world_detailed_blended => .world_detailed_blended,
            .mesh, .mesh_detailed => .mesh_detailed,
            .mesh_blended, .mesh_detailed_blended => .mesh_detailed_blended,
            .skinned, .skinned_detailed => .skinned_detailed,
            .skinned_blended, .skinned_detailed_blended => .skinned_detailed_blended,
            // These read everything already.
            .world_glass, .mesh_glass, .skinned_glass, .world_glass_tinted, .mesh_glass_tinted, .skinned_glass_tinted => which,
            .loose_ground, .loose_ground_finer, .world_subsurface, .mesh_subsurface, .skinned_subsurface => which,
            .world_subsurface_split, .mesh_subsurface_split, .skinned_subsurface_split => which,
        };
    }

    /// The targets it draws into, given those of the pass.
    fn keyFor(which: SurfacePipeline, key: PipelineVariants.Key) PipelineVariants.Key {
        return switch (which) {
            .world_glass_tinted, .mesh_glass_tinted, .skinned_glass_tinted => key.tinted(),
            .world_subsurface_split, .mesh_subsurface_split, .skinned_subsurface_split => key.splitting(),
            else => if (which.isBlended()) key.blended() else key,
        };
    }
};

const Slot = struct {
    desc: Shader.Desc,
    /// Of a quad or fullscreen shader.
    pipelines: PipelineVariants = .{},
    /// Of a surface shader.
    surface_pipelines: std.EnumArray(SurfacePipeline, PipelineVariants) = .initFill(.{}),
    /// Frames submitted when it was destroyed; set while it waits to be freed.
    destroyed_at: ?u64 = null,
};

/// Handles from this pool are exactly `Shader.Handle`.
const Slots = zpool.Pool(Shader.index_bits, Shader.generation_bits, Shader, Slot);

slots: Slots,
/// Draws materials without a shader of their own that overlays reach; null
/// while the game has no overlays.
overlaid: ?Shader = null,
/// The overlays drawn with everything a material can have.
detailed_overlays: Overlay.Set = .empty,
warned_unusable: bool = false,

pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Shaders {
    return .{ .slots = slot_pool.init(Slots, gpa) catch return error.OutOfMemory };
}

/// Frees every shader, dying ones included.
pub fn deinit(shaders: *Shaders, builder: PipelineVariants.Builder) void {
    var live = shaders.slots.liveHandles();
    while (live.next()) |handle| shaders.freePipelines(handle, builder);
    shaders.slots.deinit();
}

/// Creates a shader; see `Renderer.createShader`.
pub fn create(shaders: *Shaders, desc: Shader.Desc) Error!Shader {
    const entry = switch (desc.kind) {
        .quad, .fullscreen => "fragmentMain",
        .surface => SurfacePipeline.world.fragmentEntry(),
    };
    const traced_fits = if (desc.traced_spirv) |traced| desc.kind == .surface and hasEntryPoint(traced, entry) else true;
    if (!hasEntryPoint(desc.spirv, entry) or !traced_fits) {
        log.err(.render, "cannot create shader {s}: it was not compiled as a {t} shader", .{ desc.name, desc.kind });
        return error.InvalidShader;
    }
    const handle = shaders.slots.add(.{ .desc = desc }) catch {
        log.err(.render, "cannot create shader {s}: all {d} shader slots are in use", .{ desc.name, Shader.max_count });
        return error.TooManyShaders;
    };
    return .{ .handle = handle };
}

/// Replaces the overlays; see `Renderer.setOverlays`.
pub fn setOverlays(shaders: *Shaders, overlays: ?Overlay.Shaders, submitted: u64, warm_up: *PipelineWarmUp) Error!void {
    const made: ?Shader = if (overlays) |of| try shaders.create(.{ .kind = .surface, .name = "overlays", .spirv = of.spirv, .traced_spirv = of.traced_spirv }) else null;
    if (shaders.overlaid) |old| shaders.destroy(old, submitted, warm_up);
    shaders.overlaid = made;
    shaders.detailed_overlays = if (overlays) |of| of.detailed else .empty;
}

/// Frees a shader; see `Renderer.destroyShader`.
pub fn destroy(shaders: *Shaders, shader: Shader, submitted: u64, warm_up: *PipelineWarmUp) void {
    if (shaders.liveKind(shader) == null) {
        log.warn(.render, "destroying shader {f}, which was already destroyed", .{shader.handle});
        return;
    }
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    log.debug(.render, "destroying shader {s}", .{desc.name});
    warm_up.forget(desc.spirv);
    if (desc.traced_spirv) |traced| warm_up.forget(traced);
    shaders.slots.getColumnPtrAssumeLive(shader.handle, .destroyed_at).* = submitted;
}

/// Frees destroyed shaders no frame can still draw with. Call after waiting
/// for the fence of the frame about to record, `submitted` frames in.
pub fn collect(shaders: *Shaders, builder: PipelineVariants.Builder, submitted: u64) void {
    var live = shaders.slots.liveHandles();
    while (live.next()) |handle| {
        const destroyed_at = shaders.slots.getColumnAssumeLive(handle, .destroyed_at) orelse continue;
        if (!FrameSync.isRetired(destroyed_at, submitted)) continue;
        shaders.freePipelines(handle, builder);
        shaders.slots.removeAssumeLive(handle);
    }
}

/// Adds every quad shader's pipeline for targets like `key` to `warm_up`.
pub fn warmUpQuads(shaders: *Shaders, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    var live = shaders.slots.liveHandles();
    while (live.next()) |handle| try shaders.warmUp(builder, .{ .handle = handle }, .quad, key, warm_up);
}

/// Adds what `pipeline` would build to `warm_up`; nothing for a shader
/// destroyed or of another kind.
pub fn warmUp(shaders: *Shaders, builder: PipelineVariants.Builder, shader: Shader, kind: Shader.Kind, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    if (shaders.liveKind(shader) != kind) return;
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    try shaders.slots.getColumnPtrAssumeLive(shader.handle, .pipelines).warmUp(builder, key, pipelineDesc(desc), warm_up);
}

/// The pipeline drawing with `shader` into targets like `key`, built if it is
/// the first. Null (logged once) for one destroyed or of another kind.
pub fn pipeline(shaders: *Shaders, builder: PipelineVariants.Builder, shader: Shader, kind: Shader.Kind, key: PipelineVariants.Key) PipelineVariants.Error!?Pipeline {
    if (!shaders.isUsable(shader, kind)) return null;
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    return try shaders.slots.getColumnPtrAssumeLive(shader.handle, .pipelines).get(builder, key, pipelineDesc(desc));
}

/// Adds every surface shader's pipelines for targets like `key` to
/// `warm_up`, but those for subsurfaces.
pub fn warmUpSurfaces(shaders: *Shaders, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    var live = shaders.slots.liveHandles();
    while (live.next()) |handle| {
        if (shaders.liveKind(.{ .handle = handle }) != .surface) continue;
        // Drawn with only under overlays, each compiled once some surface has it.
        if (shaders.overlaid) |overlaid| if (std.meta.eql(overlaid.handle, handle)) continue;
        const desc = shaders.slots.getColumnAssumeLive(handle, .desc);
        for (std.enums.values(SurfacePipeline)) |which| {
            if (which != which.withDetails(desc) or which.isSubsurface() or which.isLooseGround()) continue;
            try shaders.slots.getColumnPtrAssumeLive(handle, .surface_pipelines).getPtr(which).warmUp(builder, which.keyFor(key), surfaceDesc(desc, which, key), warm_up);
        }
    }
}

/// The pipeline drawing surfaces with `shader` into targets like `key`, built
/// if it is the first; one that traces, shades relief, or shows fog only once it is
/// compiled in the background. Null (logged once) for one destroyed or of
/// another kind, and for one not compiled in the background yet when `need`
/// is `.soon`.
pub fn surfacePipeline(shaders: *Shaders, builder: PipelineVariants.Builder, shader: Shader, wanted: SurfacePipeline, key: PipelineVariants.Key, need: PipelineVariants.Need) PipelineVariants.Error!?Pipeline {
    if (!shaders.isUsable(shader, .surface)) return null;
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    const which = wanted.withDetails(desc);
    const variants = shaders.slots.getColumnPtrAssumeLive(shader.handle, .surface_pipelines).getPtr(which);
    const own = key.tracing(key.traced and desc.traced_spirv != null);
    if (own.traced or own.relief_shadows or own.ground_fog) {
        if (try variants.getCompiled(builder, which.keyFor(own), surfaceDesc(desc, which, own))) |compiled| return compiled;
    }
    const plain = Extra.none.only(key);
    return variants.getNeeded(builder, which.keyFor(plain), surfaceDesc(desc, which, plain), need);
}

/// What draws in place of `surfacePipeline` until that is compiled: the same but for how suns and relief light it. Null without any.
pub fn surfaceStandIn(shaders: *Shaders, shader: Shader, wanted: SurfacePipeline, key: PipelineVariants.Key) ?Pipeline {
    if (!shaders.isUsable(shader, .surface)) return null;
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    const which = wanted.withDetails(desc);
    const own = key.tracing(key.traced and desc.traced_spirv != null);
    return shaders.slots.getColumnPtrAssumeLive(shader.handle, .surface_pipelines).getPtr(which).findOtherwiseLit(which.keyFor(own));
}

/// The pipeline drawing surfaces that the overlays of `key` reach into targets
/// like it, with `shader` or, for a material without one, as it is by itself.
/// Until it is compiled in the background, one with the most of its overlays
/// that is; null without any, when the surface is to be drawn plainly, and for a
/// shader that cannot be drawn.
pub fn overlaidPipeline(shaders: *Shaders, builder: PipelineVariants.Builder, shader: ?Shader, wanted: SurfacePipeline, key: PipelineVariants.Key) PipelineVariants.Error!?Pipeline {
    const base = shader orelse shaders.overlaid orelse return null;
    if (!shaders.isUsable(base, .surface)) return null;
    var desc = shaders.slots.getColumnAssumeLive(base.handle, .desc);
    const without = wanted.withDetails(desc);
    if (key.overlays.intersectWith(shaders.detailed_overlays).count() > 0) desc.detailed = true;
    const which = wanted.withDetails(desc);
    const pipelines = shaders.slots.getColumnPtrAssumeLive(base.handle, .surface_pipelines);
    const variants = pipelines.getPtr(which);
    const own = key.tracing(key.traced and desc.traced_spirv != null);
    if (try variants.getCompiled(builder, which.keyFor(own), surfaceDesc(desc, which, own))) |compiled| return compiled;
    const plain = Extra.none.only(key);
    if (!std.meta.eql(plain, own)) {
        if (try variants.getCompiled(builder, which.keyFor(plain), surfaceDesc(desc, which, plain))) |compiled| return compiled;
    }
    for ([_]SurfacePipeline{ which, without }) |look| {
        for ([_]PipelineVariants.Key{ own, plain }) |like| if (pipelines.getPtr(look).findFewerOverlays(look.keyFor(like))) |fewer| return fewer;
    }
    return null;
}

fn isUsable(shaders: *Shaders, shader: Shader, kind: Shader.Kind) bool {
    if (shaders.liveKind(shader) == kind) return true;
    if (!shaders.warned_unusable) log.warn(.render, "drawing a {t} used shader {f}, which was destroyed or is of another kind; drawing without it (logged once)", .{ kind, shader.handle });
    shaders.warned_unusable = true;
    return false;
}

fn freePipelines(shaders: *Shaders, handle: Shader.Handle, builder: PipelineVariants.Builder) void {
    shaders.slots.getColumnPtrAssumeLive(handle, .pipelines).free(builder);
    for (&shaders.slots.getColumnPtrAssumeLive(handle, .surface_pipelines).values) |*variants| variants.free(builder);
}

fn liveKind(shaders: *const Shaders, shader: Shader) ?Shader.Kind {
    const slot = shaders.slots.getColumnsIfLive(shader.handle) orelse return null;
    return if (slot.destroyed_at == null) slot.desc.kind else null;
}

fn pipelineDesc(desc: Shader.Desc) Pipeline.Desc {
    return switch (desc.kind) {
        .quad => QuadPass.pipelineDesc(desc),
        .fullscreen => FullscreenPass.pipelineDesc(desc),
        .surface => unreachable, // `surfaceDesc` makes these
    };
}

fn surfaceDesc(desc: Shader.Desc, which: SurfacePipeline, key: PipelineVariants.Key) Pipeline.Desc {
    var result = switch (which.pass()) {
        .world => WorldPass.pipelineDesc(),
        .mesh => MeshPass.pipelineDesc(),
        .skinned => SkinnedPass.pipelineDesc(),
    };
    result.vertex_entry = switch (which.pass()) {
        .world => "vertexMain",
        .mesh, .skinned => "vertexShaded",
    };
    if (which.isLooseGround()) {
        result.spirv = &engine_spirv.loose_ground_draw;
        result.vertex_entry = "looseVertex";
    }
    if (which == .loose_ground_finer) {
        result.vertex_entry = "looseFinerVertex";
        result.tessellation = .{ .control_entry = "looseFinerSides", .evaluation_entry = "looseFinerCorner" };
        result.push_constant_stages = LooseGroundPass.finer_stages;
    }
    result.fragment_spirv = desc.spirv;
    result.traced_spirv = desc.traced_spirv;
    result.depth_write = !which.isBlended();
    result.fragment_entry = if (!key.isMask()) which.fragmentEntry() else switch (which.pass()) {
        .world => "worldMask",
        .mesh => "meshMask",
        .skinned => "skinnedMask",
    };
    result.name = desc.name;
    return result;
}

const spirv_magic = 0x07230203;
/// Words before the first instruction.
const spirv_header_words = 5;
const op_entry_point = 15;
/// Words of `OpEntryPoint` before its name.
const entry_point_name_word = 3;

/// Whether the SPIR-V module defines entry point `name`; false for broken ones.
fn hasEntryPoint(spirv: []align(4) const u8, name: []const u8) bool {
    if (spirv.len % 4 != 0) return false;
    const words = std.mem.bytesAsSlice(u32, spirv);
    if (words.len < spirv_header_words or words[0] != spirv_magic) return false;
    var at: usize = spirv_header_words;
    while (at < words.len) {
        const length = words[at] >> 16;
        if (length == 0 or length > words.len - at) return false;
        if (words[at] & 0xffff == op_entry_point and length > entry_point_name_word) {
            const bytes = std.mem.sliceAsBytes(words[at + entry_point_name_word ..][0 .. length - entry_point_name_word]);
            if (std.mem.eql(u8, std.mem.sliceTo(bytes, 0), name)) return true;
        }
        at += length;
    }
    return false;
}

test "entry points are found by name, and broken modules have none" {
    const name: [8]u8 = "mainA\x00\x00\x00".*;
    const words = [_]u32{ spirv_magic, 0, 0, 0, 0, (2 << 16) | 17, 1, (5 << 16) | op_entry_point, 4, 1 } ++ @as([2]u32, @bitCast(name));
    const bytes: []align(4) const u8 = std.mem.sliceAsBytes(&words);
    try std.testing.expect(hasEntryPoint(bytes, "mainA"));
    try std.testing.expect(!hasEntryPoint(bytes, "main"));
    try std.testing.expect(!hasEntryPoint(bytes[0 .. bytes.len - 4], "mainA"));
    try std.testing.expect(!hasEntryPoint(bytes[0..8], "mainA"));
    try std.testing.expect(!hasEntryPoint(bytes[4..], "mainA"));
}

test "a surface shader's details are drawn if it or the material wants them" {
    const plain: Shader.Desc = .{ .spirv = &.{}, .kind = .surface, .name = "" };
    var detailed = plain;
    detailed.detailed = true;
    const anisotropic: Material = .{ .specular_roughness_anisotropy = .of(0.5), .alpha_cutoff = 0.5 };
    try std.testing.expectEqual(.world, SurfacePipeline.of(.world, &.{}).withDetails(plain));
    try std.testing.expectEqual(.world_detailed, SurfacePipeline.of(.world, &.{}).withDetails(detailed));
    try std.testing.expectEqual(.world_detailed_masked, SurfacePipeline.of(.world, &anisotropic).withDetails(plain));
    try std.testing.expectEqual(.skinned_detailed, SurfacePipeline.of(.skinned, &anisotropic).withDetails(plain));
    try std.testing.expectEqual(.mesh, SurfacePipeline.of(.mesh, &.{ .alpha_cutoff = 0.5 }).withDetails(plain));
    try std.testing.expectEqual(.world_blended, SurfacePipeline.of(.world, &.{ .blend = true, .alpha_cutoff = 0.5 }).withDetails(plain));
    try std.testing.expectEqual(.skinned_detailed_blended, SurfacePipeline.of(.skinned, &.{ .blend = true }).withDetails(detailed));
    try std.testing.expectEqual(.mesh_glass, SurfacePipeline.of(.mesh, &.{ .transmission = .{} }).withDetails(detailed));
    try std.testing.expectEqual(.world_glass_tinted, SurfacePipeline.of(.world, &.{ .transmission = .{} }).tinted().withDetails(detailed));
    try std.testing.expectEqual(.mesh_blended, SurfacePipeline.of(.mesh, &.{ .blend = true }).tinted());
}

test "a surface shader draws the subsurface of opaque and masked materials" {
    const detailed: Shader.Desc = .{ .spirv = &.{}, .kind = .surface, .name = "", .detailed = true };
    try std.testing.expectEqual(.world_subsurface, SurfacePipeline.of(.world, &.{ .subsurface = .{}, .alpha_cutoff = 0.5 }).withDetails(detailed));
    try std.testing.expectEqual(.mesh_subsurface, SurfacePipeline.of(.mesh, &.{ .subsurface = .{} }));
    try std.testing.expectEqual(.world_masked, SurfacePipeline.usual(.world, &.{ .subsurface = .{}, .alpha_cutoff = 0.5 }));
    try std.testing.expectEqual(.skinned, SurfacePipeline.of(.skinned, &.{ .subsurface = .{ .weight = .of(0) } }));
    try std.testing.expectEqual(.skinned_blended, SurfacePipeline.of(.skinned, &.{ .subsurface = .{}, .blend = true }));
    try std.testing.expectEqual(.mesh_glass, SurfacePipeline.of(.mesh, &.{ .subsurface = .{}, .transmission = .{} }));
}

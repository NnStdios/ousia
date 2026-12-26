//! What the scene's passes need to draw materials with games' shaders.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const FrameArena = @import("FrameArena.zig");
const ImageSlot = @import("MaterialConstants.zig").ImageSlot;
const material_sections = @import("MaterialSections.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const MeshParts = @import("MeshParts.zig");
const Shaders = @import("Shaders.zig");
const SubsurfacePass = @import("SubsurfacePass.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const Material = @import("../Material.zig");
const Overlay = @import("../Overlay.zig");
const GlassDetail = @import("../GlassDetail.zig");
const SurfaceShader = @import("../SurfaceShader.zig");

const log = core.log;

/// For one recording.
pub const SurfaceDrawing = @This();

pub const Error = FrameArena.Error || PipelineVariants.Error;

/// What comes before the params; must match `readImage` and `params_offset`
/// in `shaders/ousia_surface.slang`.
const SurfaceData = extern struct {
    images: [SurfaceShader.images_max]ImageSlot,
    padding: [2]u32 = @splat(0),

    fn of(images: *const [SurfaceShader.images_max]?Material.Image, textures: *const Textures, stale: *bool) SurfaceData {
        var result: SurfaceData = .{ .images = undefined };
        for (&result.images, images) |*slot, image| slot.* = .of(image, textures, stale);
        return result;
    }
};

shaders: *Shaders,
builder: PipelineVariants.Builder,
arena: *FrameArena,
textures: *const Textures,
/// The targets being drawn into.
key: PipelineVariants.Key,
/// What glass reads of the frame; see `material_sections.Glass`.
glass: material_sections.Glass = .{},
/// The flat sides of the piece of glass being drawn, in the world; see `DrawList.Part.flat_sides`.
flat_sides: []const DrawList.FlatSide = &.{},
/// Which fragments transparent draws keep; see `material_sections.Peel`.
peel: material_sections.Peel = .{},
/// What glass gives up with distance, before each material's own override.
detail: GlassDetail = .{},
/// When pipelines for subsurfaces have to be there.
subsurface: PipelineVariants.SubsurfaceNeed = .{},
/// Gets the surfaces scattering light inside that are left out of the
/// solids, to be drawn after them; null leaves nothing out.
apart: ?*SubsurfacePass = null,
/// The overlays there is a shader and data for; those of anything drawn that are not among them are left out.
overlays: Overlay.Set = .empty,
/// See `MaterialPipelines.roughness_max`, for materials with overlays but no shader.
roughness_max: f32 = 0,

/// What a front `side` of `material` is drawn with in `pass`; null when it
/// has no shader and none of `overlays` reach it, or a shader that cannot be
/// drawn (logged once). Without its subsurface or its overlays until those are compiled.
pub fn pipeline(drawing: SurfaceDrawing, material: *const Material, overlays: Overlay.Set, pass: Shaders.ScenePass, side: MeshParts.Side) Error!?Pipeline {
    if (drawing.reaches(overlays)) {
        const which: Shaders.SurfacePipeline = switch (side) {
            .front_split => .split(pass),
            .front_tinted => Shaders.SurfacePipeline.usual(pass, material).tinted(),
            else => .of(pass, material),
        };
        const traces = drawing.key.traced and (material.shader != null or material.canMirror(drawing.roughness_max));
        const key = drawing.keyOf(material).tracing(traces).under(overlays.intersectWith(drawing.overlays));
        if (try drawing.shaders.overlaidPipeline(drawing.builder, if (material.shader) |surface| surface.shader else null, which, key)) |own| return own;
    }
    const surface = material.shader orelse return null;
    if (side == .front_split) return drawing.shaders.surfacePipeline(drawing.builder, surface.shader, .split(pass), drawing.keyOf(material), .now);
    const which: Shaders.SurfacePipeline = .of(pass, material);
    if (which.isSubsurface()) {
        if (try drawing.shaders.surfacePipeline(drawing.builder, surface.shader, which, drawing.keyOf(material), drawing.subsurface.joined)) |own| return own;
    }
    const usual: Shaders.SurfacePipeline = .usual(pass, material);
    return drawing.shaders.surfacePipeline(drawing.builder, surface.shader, if (side == .front_tinted) usual.tinted() else usual, drawing.keyOf(material), .now);
}

/// What `material`, lifted by `overlays`, is drawn with; null while that is
/// not compiled, and where it cannot be.
pub fn raisedPipeline(drawing: SurfaceDrawing, material: *const Material, overlays: Overlay.Set) Error!?Pipeline {
    if (!drawing.reaches(overlays) or material.isTransparent() or material.alpha_cutoff > 0) return null;
    const traces = drawing.key.traced and (material.shader != null or material.canMirror(drawing.roughness_max));
    const key = drawing.keyOf(material).tracing(traces).under(overlays.intersectWith(drawing.overlays)).raising();
    return drawing.shaders.overlaidPipeline(drawing.builder, if (material.shader) |surface| surface.shader else null, .usual(.world, material), key);
}

/// What loose ground of `material` is drawn with, shading itself if `shades`;
/// null while that is not compiled, and without a shader.
pub fn looseGroundPipeline(drawing: SurfaceDrawing, material: *const Material, shades: bool) Error!?Pipeline {
    const surface = material.shader orelse return null;
    if (drawing.key.isMask()) return null;
    const key = drawing.key.tracing(false).inGroundFog(false).shadingRelief(drawing.key.relief_shadows and shades);
    return drawing.shaders.surfacePipeline(drawing.builder, surface.shader, .loose_ground, key, .soon);
}

/// Whether any of `overlays` changes what is drawn.
pub fn reaches(drawing: SurfaceDrawing, overlays: Overlay.Set) bool {
    return overlays.intersectWith(drawing.overlays).count() > 0 and !drawing.key.isMask();
}

/// Of its pipeline, which shades relief only for a material that has some,
/// and shows fog only before one that blends.
fn keyOf(drawing: SurfaceDrawing, material: *const Material) PipelineVariants.Key {
    return drawing.key.shadingRelief(drawing.key.relief_shadows and material.hasRelief()).inGroundFog(drawing.key.ground_fog and material.isTransparent());
}

/// Whether `piece`, drawn with `material`, is left out of the solids, noted
/// in `apart`, which draws it after them. Not while what it is then drawn
/// with is not compiled; `pipelines` are the pass's own, for materials without a shader.
pub fn leavesApart(drawing: SurfaceDrawing, material: *const Material, piece: SubsurfacePass.Piece, pipelines: anytype) Error!bool {
    const apart = drawing.apart orelse return false;
    if (!SubsurfacePass.takes(material)) return false;
    const spread = apart.side == .front_split;
    const ready = if (material.shader) |surface|
        try drawing.shaders.surfacePipeline(drawing.builder, surface.shader, if (spread) .split(piece.pass) else .of(piece.pass, material), drawing.keyOf(material), .soon) != null
    else
        pipelines.plain(if (spread) .subsurface_split else .subsurface) != null;
    if (ready) try apart.add(piece);
    return ready;
}

/// What the shader of `material` reads, written for this frame; 0 for one
/// without. A destroyed image sets `stale`, for the caller to log once.
pub fn data(drawing: SurfaceDrawing, material: *const Material, stale: *bool) Error!vk.DeviceAddress {
    const surface = material.shader orelse return 0;
    const header: SurfaceData = .of(&surface.images, drawing.textures, stale);
    const piece = try drawing.arena.alloc(@sizeOf(SurfaceData) + surface.params.len);
    @memcpy(piece.bytes[0..@sizeOf(SurfaceData)], std.mem.asBytes(&header));
    @memcpy(piece.bytes[@sizeOf(SurfaceData)..], surface.params);
    return piece.address;
}

/// What `overlays` read, written for this frame, as `Scene.overlays` in
/// `shaders/scene.slang` has it; 0 for none. A destroyed image sets `stale`,
/// for the caller to log once.
pub fn writeOverlays(arena: *FrameArena, textures: *const Textures, overlays: []const Overlay, stale: *bool) FrameArena.Error!vk.DeviceAddress {
    if (overlays.len == 0) return 0;
    const used = overlays[0..@min(overlays.len, Overlay.max)];
    var starts: [Overlay.max]u32 = @splat(0);
    var size: usize = std.mem.alignForward(usize, @sizeOf(@TypeOf(starts)), overlay_alignment);
    for (used, starts[0..used.len]) |overlay, *start| {
        start.* = @intCast(size / @sizeOf(u32));
        size = std.mem.alignForward(usize, size + @sizeOf(SurfaceData) + overlay.params.len, overlay_alignment);
    }
    const piece = try arena.alloc(size);
    @memcpy(piece.bytes[0..@sizeOf(@TypeOf(starts))], std.mem.asBytes(&starts));
    for (used, starts[0..used.len]) |overlay, start| {
        const header: SurfaceData = .of(&overlay.images, textures, stale);
        const at = start * @sizeOf(u32);
        @memcpy(piece.bytes[at..][0..@sizeOf(SurfaceData)], std.mem.asBytes(&header));
        @memcpy(piece.bytes[at + @sizeOf(SurfaceData) ..][0..overlay.params.len], overlay.params);
    }
    return piece.address;
}

/// Of the vectors that params may hold.
const overlay_alignment = 16;

/// The sections of `material` (see `MaterialSections`), written for this
/// frame; 0 for one without. A destroyed image sets `stale`, for the caller to log once.
pub fn sections(drawing: SurfaceDrawing, material: *const Material, stale: *bool) Error!vk.DeviceAddress {
    if (!material_sections.MaterialSections.has(material, drawing.key.relief_shadows)) return 0;
    var written: material_sections.MaterialSections = .init(material, drawing.textures, drawing.glass, drawing.peel, drawing.detail, stale);
    if (drawing.flat_sides.len > 0) {
        written.flat_side_count = @intCast(drawing.flat_sides.len);
        written.flat_sides = (try drawing.arena.write(std.mem.sliceAsBytes(drawing.flat_sides))).address;
    }
    return (try drawing.arena.write(std.mem.asBytes(&written))).address;
}

comptime {
    std.debug.assert(@sizeOf(SurfaceData) == 16);
}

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

/// What a front `side` of `material` is drawn with in `pass`; null when it
/// has no shader, or one that cannot be drawn (logged once). Without its
/// subsurface until that is compiled.
pub fn pipeline(drawing: SurfaceDrawing, material: *const Material, pass: Shaders.ScenePass, side: MeshParts.Side) Error!?Pipeline {
    const surface = material.shader orelse return null;
    if (side == .front_split) return drawing.shaders.surfacePipeline(drawing.builder, surface.shader, .split(pass), drawing.keyOf(material), .now);
    const which: Shaders.SurfacePipeline = .of(pass, material);
    if (which.isSubsurface()) {
        if (try drawing.shaders.surfacePipeline(drawing.builder, surface.shader, which, drawing.keyOf(material), drawing.subsurface.joined)) |own| return own;
    }
    const usual: Shaders.SurfacePipeline = .usual(pass, material);
    return drawing.shaders.surfacePipeline(drawing.builder, surface.shader, if (side == .front_tinted) usual.tinted() else usual, drawing.keyOf(material), .now);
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
    var header: SurfaceData = .{ .images = undefined };
    for (&header.images, surface.images) |*slot, image| slot.* = .of(image, drawing.textures, stale);
    const piece = try drawing.arena.alloc(@sizeOf(SurfaceData) + surface.params.len);
    @memcpy(piece.bytes[0..@sizeOf(SurfaceData)], std.mem.asBytes(&header));
    @memcpy(piece.bytes[@sizeOf(SurfaceData)..], surface.params);
    return piece.address;
}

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

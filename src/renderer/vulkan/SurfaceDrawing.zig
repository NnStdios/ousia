//! What the scene's passes need to draw materials with games' shaders.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const FrameArena = @import("FrameArena.zig");
const ImageSlot = @import("MaterialConstants.zig").ImageSlot;
const material_sections = @import("MaterialSections.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const Shaders = @import("Shaders.zig");
const Textures = @import("Textures.zig");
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
/// Which fragments transparent draws keep; see `material_sections.Peel`.
peel: material_sections.Peel = .{},
/// What glass gives up with distance, before each material's own override.
detail: GlassDetail = .{},
/// When pipelines for subsurfaces have to be there.
subsurface: PipelineVariants.Need = .not,

/// What `material` is drawn with in `pass`, glass `tinted` when it reads no
/// copy of what is behind; null when it has no shader, or one that cannot
/// be drawn (logged once). Without its subsurface until that is compiled.
pub fn pipeline(drawing: SurfaceDrawing, material: *const Material, pass: Shaders.ScenePass, tinted: bool) Error!?Pipeline {
    const surface = material.shader orelse return null;
    const which: Shaders.SurfacePipeline = .of(pass, material);
    if (which.isSubsurface()) {
        if (try drawing.shaders.surfacePipeline(drawing.builder, surface.shader, which, drawing.key, drawing.subsurface)) |own| return own;
    }
    const usual: Shaders.SurfacePipeline = .usual(pass, material);
    return drawing.shaders.surfacePipeline(drawing.builder, surface.shader, if (tinted) usual.tinted() else usual, drawing.key, .now);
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
    if (!material_sections.MaterialSections.has(material)) return 0;
    const written: material_sections.MaterialSections = .init(material, drawing.textures, drawing.glass, drawing.peel, drawing.detail, stale);
    return (try drawing.arena.write(std.mem.asBytes(&written))).address;
}

comptime {
    std.debug.assert(@sizeOf(SurfaceData) == 16);
}

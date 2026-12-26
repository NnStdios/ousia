//! A game's layer over the surfaces of a scene, such as snow, water, or moss:
//! a shader that changes what a surface is like before it is lit, whatever
//! material or shader the surface has. This is what one reads in a frame; the
//! shaders are given to `Renderer.setOverlays`. Shadows and the holes of
//! cut-out materials are as without overlays.

const std = @import("std");
const Material = @import("Material.zig");
const SurfaceShader = @import("SurfaceShader.zig");

/// Plain data; copy it freely, as long as `params` lives.
pub const Overlay = @This();

/// How many a game can have. Must match `overlays_max` in `tools/ContentTools.zig`.
pub const max = 8;

/// Which overlays reach something, by their place in `ContentTools.addOverlays`.
/// Only these cost anything where it is drawn, so leave out those that would not show.
pub const Set = std.StaticBitSet(max);

/// What `readParams` gives the overlay, as `SurfaceShader.params`.
params: []const u8 = &.{},
/// For `readImage`.
images: [SurfaceShader.images_max]?Material.Image = @splat(null),

/// Every overlay of a game, as `ContentTools.addOverlays` compiled them.
pub const Shaders = struct {
    /// `material_surface` of its module; must outlive the renderer or the next `setOverlays`.
    spirv: []align(4) const u8,
    /// `material_surface_traced`, for overlays on materials that mirror what
    /// moves; see `Shader.Desc.traced_spirv`.
    traced_spirv: ?[]align(4) const u8 = null,
    /// `raised_surface`, for `DrawList.World.raised`; null raises nothing.
    raised_spirv: ?[]align(4) const u8 = null,
    /// Those that set a coat or the like, which shows on nothing else; see `Shader.Desc.detailed`.
    detailed: Set = .empty,
};

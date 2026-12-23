//! A game's shader on a `Material`, with what it reads. Shadows are cast by
//! the plain material, as if it had no shader: holes only the shader cuts do
//! not show in them.

const Material = @import("Material.zig");
const Shader = @import("Shader.zig");

/// Plain data; copy it freely, as long as `params` lives.
pub const SurfaceShader = @This();

/// Must match `readImage` in `shaders/ousia_surface.slang`.
pub const images_max = 4;

/// Of kind `surface`. A destroyed one leaves the material without a shader.
shader: Shader,
/// What `readParams` gives the shader: the bytes of an `extern struct` like
/// its own, whose vectors of four and matrices start at multiples of 16. Read
/// when the list is drawn, so it must stay alive until then.
params: []const u8 = &.{},
/// For `readImage`.
images: [images_max]?Material.Image = @splat(null),

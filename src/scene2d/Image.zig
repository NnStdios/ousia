//! Part of a texture, and how it looks enlarged. Plain data.

const DrawList = @import("renderer").DrawList;
const Texture = @import("renderer").Texture;

texture: Texture,
/// 0..1 from the texture's top-left; a negative size mirrors it.
uv: DrawList.Rect = .full_uv,
filter: DrawList.Quad.Filter = .linear,

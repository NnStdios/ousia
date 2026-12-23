//! How suns' shadows are drawn, the same for every sun that casts them
//! (`Sky.Sun.Use.shadowed`). Plain data; set with `Renderer.setSunShadows`.

const SunShadowLevels = @import("SunShadowLevels.zig");

const SunShadows = @This();

/// Pixels along each side of a shadow map, at most.
pub const size_max = 4096;
/// The widest `filter`.
pub const filter_max = 3;

/// Off lights softly by those suns, without shadows, and costs nothing.
enabled: bool = true,
/// Pixels along each side of each of a sun's 2 to 8 shadow maps, two bytes
/// each; rounded down to a multiple of 8 between 8 and `size_max`.
size: u32 = 2048,
/// How soft edges are: 0 to `filter_max` compare 1, 4, 9, or 16 places,
/// blending over 2, 4, 6, or 8 pixels of the shadow map.
filter: u32 = 2,

/// With every value in its range.
pub fn clamped(shadows: SunShadows) SunShadows {
    const multiple = SunShadowLevels.size_multiple;
    return .{
        .enabled = shadows.enabled,
        .size = @max(@min(shadows.size, size_max) / multiple * multiple, multiple),
        .filter = @min(shadows.filter, filter_max),
    };
}

//! How the shadows of dynamic lights (`DrawList.Light`) are drawn. Plain
//! data; set with `Renderer.setLightShadows`.

const LightShadows = @This();

/// The most `count` may be.
pub const count_max = 32;
/// Pixels along each side of a shadow map, at most and at least.
pub const size_max = 2048;
pub const size_min = 64;
/// The widest `filter`.
pub const filter_max = 3;

/// Off lets every light shine through walls, and costs nothing.
enabled: bool = true,
/// The most lights that cast shadows at once, the nearest for their range;
/// past it lights fade out, as they would shine through walls. Each takes 12
/// maps of `size`.
count: u32 = 8,
/// Pixels along each side of each map, two bytes each. A lamp has six, one
/// for each way it shines, and a narrow spot light only one.
size: u32 = 512,
/// How soft edges are: 0 to `filter_max` compare 1, 4, 9, or 16 places,
/// blending over 2, 4, 6, or 8 pixels of the shadow map.
filter: u32 = 1,
/// On a GPU that has ray tracing, trace a ray from each lit pixel to each
/// light instead of reading the maps: sharp at any distance, for every light
/// and not only `count`, and coloured by glass on the way. Fog still reads the
/// maps, and so do surfaces while their shaders compile the first time.
traced: bool = false,

/// With every value in its range.
pub fn clamped(shadows: LightShadows) LightShadows {
    return .{
        .enabled = shadows.enabled and shadows.count > 0,
        .count = @min(shadows.count, count_max),
        .size = @min(@max(shadows.size, size_min), size_max),
        .filter = @min(shadows.filter, filter_max),
        .traced = shadows.traced,
    };
}

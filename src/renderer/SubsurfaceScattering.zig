//! How surfaces that scatter light inside (`Material.Subsurface`) are drawn;
//! see `Renderer.setSubsurfaceScattering`.

const std = @import("std");

/// Plain data.
pub const SubsurfaceScattering = @This();

/// The fewest and most `blur_samples`.
pub const blur_samples_min = 9;
pub const blur_samples_max = 47;

/// Whether light spreads under them, so shadows on them soften; off only
/// softens it around curves, which needs no images and no pause.
blur: bool = true,
/// How many pixels each way the light of one is gathered from, itself
/// included: odd, an even number counting as the next odd one.
blur_samples: u32 = 23,
/// Whether light from behind comes through their thin parts, such as ears,
/// by how thick they are; off leaves these as dark as the rest.
transmission: bool = true,

/// Whether they are drawn apart from other solids, which pauses these.
pub fn drawsApart(scattering: SubsurfaceScattering) bool {
    return scattering.blur or scattering.transmission;
}

/// With every value in its range.
pub fn clamped(scattering: SubsurfaceScattering) SubsurfaceScattering {
    return .{
        .blur = scattering.blur,
        .blur_samples = std.math.clamp(scattering.blur_samples, blur_samples_min, blur_samples_max) | 1,
        .transmission = scattering.transmission,
    };
}

test "an even number of samples counts as the next odd one, within the range" {
    try std.testing.expectEqual(25, clamped(.{ .blur_samples = 24 }).blur_samples);
    try std.testing.expectEqual(blur_samples_min, clamped(.{ .blur_samples = 0 }).blur_samples);
    try std.testing.expectEqual(blur_samples_max, clamped(.{ .blur_samples = 1000 }).blur_samples);
}

//! How finely ground fog is drawn; see `Renderer.setGroundFogQuality`.

const std = @import("std");

/// Plain data.
pub const GroundFogQuality = @This();

/// The fewest and most `steps`.
pub const steps_min = 4;
pub const steps_max = 32;

/// Along each view ray; fewer blurs thin wisps far away.
steps: u32 = 12,

/// With every value in its range.
pub fn clamped(quality: GroundFogQuality) GroundFogQuality {
    return .{ .steps = std.math.clamp(quality.steps, steps_min, steps_max) };
}

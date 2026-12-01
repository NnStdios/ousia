//! Skeletal animation over packed models.

/// Two looping clips, blended into a pose and joint matrices.
pub const Animation = @import("Animation.zig").Animation;

test {
    _ = @import("Animation.zig");
}

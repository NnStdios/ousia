//! Where sound is heard from: the ears of whoever is playing.

const core = @import("core");

const Vec3 = core.math.Vec3;

/// Plain data, in world metres.
pub const Listener = @This();

position: Vec3 = .zero,
/// The direction faced. Need not be unit length; +Y stays up.
forward: Vec3 = .{ .x = 0, .y = 0, .z = 1 },

/// The listener's own axes, as unit vectors in the world.
pub const Axes = struct {
    right: Vec3,
    up: Vec3,
    ahead: Vec3,

    /// `world` in these axes: +X right, +Y up, +Z ahead.
    pub fn apply(own: Axes, world: Vec3) Vec3 {
        return .{ .x = world.dot(own.right), .y = world.dot(own.up), .z = world.dot(own.ahead) };
    }
};

/// Keeps +Y up, except that looking straight up or down has no such thing, and
/// then right stays +X.
pub fn axes(listener: Listener) Axes {
    const ahead = listener.forward.normalized();
    const sideways = (Vec3{ .x = 0, .y = 1, .z = 0 }).cross(ahead).normalized();
    const right: Vec3 = if (sideways.lengthSq() == 0) .{ .x = 1, .y = 0, .z = 0 } else sideways;
    return .{ .right = right, .up = ahead.cross(right), .ahead = ahead };
}

const testing = @import("std").testing;

test "a listener's axes follow where it faces in the left-handed world" {
    const facing_right: Listener = .{ .forward = .{ .x = 3, .y = 0, .z = 0 } };
    const seen = facing_right.axes().apply(.{ .x = 0, .y = 0, .z = 1 });
    try testing.expectApproxEqAbs(-1, seen.x, 1e-6);
    try testing.expectApproxEqAbs(0, seen.y, 1e-6);
    try testing.expectApproxEqAbs(0, seen.z, 1e-6);
}

test "a listener looking straight up keeps usable axes" {
    const looking_up: Listener = .{ .forward = .{ .x = 0, .y = 1, .z = 0 } };
    const own = looking_up.axes();
    try testing.expectEqual(Vec3{ .x = 1, .y = 0, .z = 0 }, own.right);
    try testing.expectApproxEqAbs(1, own.up.length(), 1e-6);
    try testing.expectApproxEqAbs(1, own.apply(.{ .x = 0, .y = 1, .z = 0 }).z, 1e-6);
}

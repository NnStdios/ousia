//! A placement in the world: where something is and how it is turned.

const Vec3 = @import("Vec3.zig").Vec3;
const Quat = @import("Quat.zig").Quat;

/// Plain data with C layout. `rotation` is unit length.
pub const Pose = extern struct {
    position: Vec3 = .zero,
    rotation: Quat = .identity,

    /// `point` from this pose's space to world space.
    pub fn apply(pose: Pose, point: Vec3) Vec3 {
        return pose.rotation.rotate(point).add(pose.position);
    }

    /// World `point` in this pose's space.
    pub fn unapply(pose: Pose, point: Vec3) Vec3 {
        return pose.rotation.conjugate().rotate(point.sub(pose.position));
    }
};

const testing = @import("std").testing;

test "unapply undoes apply" {
    const pose: Pose = .{ .position = .{ .x = 1, .y = 2, .z = 3 }, .rotation = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 1) };
    const point: Vec3 = .{ .x = -4, .y = 5, .z = 6 };
    const back = pose.unapply(pose.apply(point));
    try testing.expectApproxEqAbs(point.x, back.x, 1e-5);
    try testing.expectApproxEqAbs(point.y, back.y, 1e-5);
    try testing.expectApproxEqAbs(point.z, back.z, 1e-5);
}

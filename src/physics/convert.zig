//! Conversions between engine math types and Box3D's. Internal to `physics`.

const b3 = @import("box3d");
const math = @import("core").math;
const Vec3 = math.Vec3;

/// An engine vector as a Box3D vector.
pub fn toB3(v: Vec3) b3.Vec3 {
    return .init(v.x, v.y, v.z);
}

/// A Box3D vector as an engine vector.
pub fn fromB3(v: b3.Vec3) Vec3 {
    return .{ .x = v.x, .y = v.y, .z = v.z };
}

/// An engine rotation as a Box3D rotation.
pub fn quatToB3(q: math.Quat) b3.Quat {
    return .{ .v = .init(q.x, q.y, q.z), .s = q.w };
}

/// A world point as a Box3D position, which may be double precision.
pub fn toPos(v: Vec3) b3.Pos {
    return b3.toPos(toB3(v));
}

/// A Box3D position as a world point, rounded to `f32`.
pub fn fromPos(p: b3.Pos) Vec3 {
    return fromB3(b3.toVec3(p));
}

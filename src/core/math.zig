//! Engine math: plain-data geometric types over zmath SIMD computation.

const std = @import("std");

pub const Vec2 = @import("math/Vec2.zig").Vec2;
pub const Vec3 = @import("math/Vec3.zig").Vec3;
pub const Quat = @import("math/Quat.zig").Quat;
pub const Pose = @import("math/Pose.zig").Pose;
pub const Mat4 = @import("math/Mat4.zig").Mat4;
pub const Plane = @import("math/Plane.zig").Plane;
pub const Aabb = @import("math/Aabb.zig").Aabb;
pub const Ray = @import("math/Ray.zig").Ray;
pub const angles = @import("math/angles.zig");

test {
    _ = &Vec2;
    _ = &Vec3;
    _ = &Quat;
    _ = &Pose;
    _ = &Mat4;
    _ = &Plane;
    _ = &Aabb;
    _ = &Ray;
    _ = &angles;
}

// Runs only when this file is analyzed (all test builds; any code touching
// `core.math`); builds that never use math skip it.
comptime {
    for (.{ Vec2, Vec3, Quat, Mat4, Plane, Aabb, Ray }) |T| {
        if (@typeInfo(T).@"struct".layout != .@"extern") {
            @compileError("math types must be extern structs: " ++ @typeName(T));
        }
    }
    std.debug.assert(@sizeOf(Vec2) == 8);
    std.debug.assert(@offsetOf(Vec2, "y") == 4);
    std.debug.assert(@sizeOf(Vec3) == 12);
    std.debug.assert(@offsetOf(Vec3, "z") == 8);
    std.debug.assert(@sizeOf(Quat) == 16);
    std.debug.assert(@offsetOf(Quat, "w") == 12);
    std.debug.assert(@sizeOf(Mat4) == 64);
    std.debug.assert(@sizeOf(Plane) == 16);
    std.debug.assert(@offsetOf(Plane, "d") == 12);
    std.debug.assert(@sizeOf(Aabb) == 24);
    std.debug.assert(@offsetOf(Aabb, "max") == 12);
    std.debug.assert(@sizeOf(Ray) == 24);
    std.debug.assert(@offsetOf(Ray, "dir") == 12);
}

//! 3D vector as plain `f32` data, for components, serialization, and public
//! APIs; SIMD paths go through zmath via `toF32x4`/`fromF32x4`.

const std = @import("std");
const zm = @import("zmath");

/// A 3D vector with plain `f32` fields and C layout, for components and
/// serialization.
pub const Vec3 = extern struct {
    x: f32,
    y: f32,
    z: f32,

    /// The zero vector.
    pub const zero: Vec3 = .{ .x = 0, .y = 0, .z = 0 };

    /// Component-wise sum.
    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
    }

    /// Component-wise difference `a - b`.
    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    }

    /// Uniform scale by `s`.
    pub fn scale(v: Vec3, s: f32) Vec3 {
        return .{ .x = v.x * s, .y = v.y * s, .z = v.z * s };
    }

    /// Negated copy.
    pub fn neg(v: Vec3) Vec3 {
        return .{ .x = -v.x, .y = -v.y, .z = -v.z };
    }

    /// Dot product.
    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    /// Cross product `a x b`, by right-hand-rule algebra - independent of
    /// the world's left-handed frame (see `doc/ARCHITECTURE.md`).
    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .{
            .x = a.y * b.z - a.z * b.y,
            .y = a.z * b.x - a.x * b.z,
            .z = a.x * b.y - a.y * b.x,
        };
    }

    /// Squared length.
    pub fn lengthSq(v: Vec3) f32 {
        return dot(v, v);
    }

    /// Length in world units.
    pub fn length(v: Vec3) f32 {
        return @sqrt(lengthSq(v));
    }

    /// Unit-length copy; a (near-)zero vector comes back as zero instead of NaN.
    pub fn normalized(v: Vec3) Vec3 {
        const min_length: f32 = 1e-8;
        const l = length(v);
        if (l < min_length) return zero;
        return scale(v, 1.0 / l);
    }

    /// As a zmath vector `(x, y, z, 0)`: the `w = 0` slot gives direction
    /// semantics (rotation and scale, no translation). Points going through
    /// matrices use `Mat4.transformPoint` instead.
    pub fn toF32x4(v: Vec3) zm.F32x4 {
        return zm.f32x4(v.x, v.y, v.z, 0);
    }

    /// From a zmath vector; drops `w`.
    pub fn fromF32x4(s: zm.F32x4) Vec3 {
        return .{ .x = s[0], .y = s[1], .z = s[2] };
    }
};

test "Vec3 round trips through zmath" {
    const v = Vec3{ .x = 1.5, .y = -2.0, .z = 3.25 };
    const rt = Vec3.fromF32x4(v.toF32x4());
    try std.testing.expectEqual(v.x, rt.x);
    try std.testing.expectEqual(v.y, rt.y);
    try std.testing.expectEqual(v.z, rt.z);
}

test "Vec3 cross is right-handed" {
    const x = Vec3{ .x = 1, .y = 0, .z = 0 };
    const y = Vec3{ .x = 0, .y = 1, .z = 0 };
    const z = Vec3.cross(x, y);
    try std.testing.expectEqual(@as(f32, 0), z.x);
    try std.testing.expectEqual(@as(f32, 0), z.y);
    try std.testing.expectEqual(@as(f32, 1), z.z);
}

test "Vec3 normalized scales to unit length" {
    const n = (Vec3{ .x = 3, .y = 4, .z = 0 }).normalized();
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), n.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), n.y, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), n.z, 1e-6);
}

test "Vec3 normalized of zero stays zero" {
    const n = Vec3.zero.normalized();
    try std.testing.expectEqual(@as(f32, 0), n.x);
    try std.testing.expectEqual(@as(f32, 0), n.y);
    try std.testing.expectEqual(@as(f32, 0), n.z);
}

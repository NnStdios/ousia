//! Random directions and points for the bakers' rays.

const std = @import("std");
const Vec3 = @import("core").math.Vec3;

/// Two unit vectors at right angles to `n` and each other.
pub fn tangents(n: Vec3) [2]Vec3 {
    const helper: Vec3 = if (@abs(n.x) < 0.9) .{ .x = 1, .y = 0, .z = 0 } else .{ .x = 0, .y = 1, .z = 0 };
    const t = n.cross(helper).normalized();
    return .{ t, n.cross(t) };
}

/// The direction around `n` at `u` and `v`, 0 to 1, more likely the closer it
/// is to `n` (cosine weighted). Evenly spread points give evenly spread
/// directions.
pub fn cosineDirection(u: f32, v: f32, n: Vec3) Vec3 {
    const r = @sqrt(u);
    const angle = 2 * std.math.pi * v;
    const t = tangents(n);
    const up = @sqrt(@max(0, 1 - r * r));
    return t[0].scale(r * @cos(angle)).add(t[1].scale(r * @sin(angle))).add(n.scale(up)).normalized();
}

/// A uniformly random direction.
pub fn sphereDirection(random: std.Random) Vec3 {
    const y = 1 - 2 * random.float(f32);
    const r = @sqrt(@max(0, 1 - y * y));
    const angle = 2 * std.math.pi * random.float(f32);
    return .{ .x = r * @cos(angle), .y = y, .z = r * @sin(angle) };
}

/// A uniformly random direction within `half_angle` radians of `axis`.
pub fn randomInCone(random: std.Random, axis: Vec3, half_angle: f32) Vec3 {
    if (half_angle <= 0) return axis;
    const cos_max = @cos(half_angle);
    const cos_theta = 1 - random.float(f32) * (1 - cos_max);
    const sin_theta = @sqrt(@max(0, 1 - cos_theta * cos_theta));
    const angle = 2 * std.math.pi * random.float(f32);
    const t = tangents(axis);
    return t[0].scale(sin_theta * @cos(angle)).add(t[1].scale(sin_theta * @sin(angle))).add(axis.scale(cos_theta)).normalized();
}

/// A uniformly random point in the unit ball.
pub fn randomInBall(random: std.Random) Vec3 {
    while (true) {
        const p: Vec3 = .{ .x = random.float(f32) * 2 - 1, .y = random.float(f32) * 2 - 1, .z = random.float(f32) * 2 - 1 };
        if (p.lengthSq() <= 1) return p;
    }
}

//! A map as the bakers' rays see it: its triangles in a BVH, the colour of
//! each spot on them, and how much of each baked light reaches a point.
//! Shared by the lightmap and light probe bakers. Read-only once built, so
//! any number of threads may trace it at once.

const std = @import("std");
const core = @import("core");
const Bvh = @import("Bvh.zig");
const sampling = @import("sampling.zig");
const srgbToLinear = @import("mipmaps.zig").srgbToLinear;
const format = core.map_format;
const Map = format.Map;
const Vec2 = core.math.Vec2;
const Vec3 = core.math.Vec3;
const Rgb = [3]f32;

/// Owns everything but `map`; free with `deinit`.
pub const RayScene = @This();

/// How shadows from the map's lights are traced.
pub const Shadows = struct {
    /// Shadow rays per point per light; 1 gives hard shadows.
    rays: u16,
    /// Radius of point and spot lights, m.
    light_radius: f32,
    /// Angular diameter of directional lights, degrees.
    sun_angle_degrees: f32,
};

/// Rays that travel this far reach the sky; longer than any map.
pub const far = 1e5;

/// Must outlive the scene; read for vertices, surfaces, and lights.
map: *const Map,
/// Linear light from the sky, where rays leave the map.
sky_color: Rgb,
bvh: Bvh,
/// Per triangle, as `Bvh` numbers them.
triangles: [][3]u32,
triangle_colors: []Rgb,
/// Per vertex, its colour as linear RGB.
vertex_colors: []Rgb,
/// Per triangle, unit length, the side it is seen from.
face_normals: []Vec3,

pub const Error = error{ OutOfMemory, TooManyTriangles };

/// Builds the scene of `map`'s render mesh; `material_colors` holds each
/// material's linear colour averaged over its texture.
pub fn init(allocator: std.mem.Allocator, map: *const Map, material_colors: []const Rgb, sky_color: Rgb) Error!RayScene {
    const triangles = try allocator.dupe([3]u32, std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(map.indices)));
    errdefer allocator.free(triangles);
    const triangle_colors = try allocator.alloc(Rgb, triangles.len);
    errdefer allocator.free(triangle_colors);
    @memset(triangle_colors, @splat(1));
    for (map.surfaces) |surface| {
        if (surface.material == format.none) continue;
        const first = surface.first_index / 3;
        @memset(triangle_colors[first..][0 .. surface.index_count / 3], material_colors[surface.material]);
    }
    const vertex_colors = try allocator.alloc(Rgb, map.vertices.len);
    errdefer allocator.free(vertex_colors);
    for (vertex_colors, map.vertices) |*linear, v| {
        for (linear, v.color[0..3]) |*channel, byte| channel.* = srgbToLinear(@as(f32, @floatFromInt(byte)) / 255);
    }
    const face_normals = try allocator.alloc(Vec3, triangles.len);
    errdefer allocator.free(face_normals);
    const positions = try allocator.alloc(Vec3, map.vertices.len);
    defer allocator.free(positions);
    for (positions, map.vertices) |*p, v| p.* = v.position;
    for (face_normals, triangles) |*n, t| n.* = faceNormal(positions[t[0]], positions[t[1]], positions[t[2]]);
    const bvh: Bvh = try .init(allocator, positions, triangles);
    return .{
        .map = map,
        .sky_color = sky_color,
        .bvh = bvh,
        .triangles = triangles,
        .triangle_colors = triangle_colors,
        .vertex_colors = vertex_colors,
        .face_normals = face_normals,
    };
}

pub fn deinit(scene: *RayScene, allocator: std.mem.Allocator) void {
    scene.bvh.deinit(allocator);
    allocator.free(scene.triangles);
    allocator.free(scene.triangle_colors);
    allocator.free(scene.vertex_colors);
    allocator.free(scene.face_normals);
}

/// A spot on a triangle: its linear colour and lightmap UV.
pub const Surface = struct { color: Rgb, uv: Vec2 };

/// The surface of `triangle` at `point`, which lies on it.
pub fn surfaceAt(scene: *const RayScene, triangle: u32, point: Vec3) Surface {
    const t = scene.triangles[triangle];
    const v = scene.map.vertices;
    const w = barycentric(v[t[0]].position, v[t[1]].position, v[t[2]].position, point);
    var color = scene.triangle_colors[triangle];
    var vertex_color: Rgb = @splat(0);
    var uv: Vec2 = .zero;
    for (t, w) |index, weight| {
        for (&vertex_color, scene.vertex_colors[index]) |*out, linear| out.* += linear * weight;
        uv.x += v[index].lightmap_uv.x * weight;
        uv.y += v[index].lightmap_uv.y * weight;
    }
    for (&color, vertex_color) |*channel, tint| channel.* *= tint;
    return .{ .color = color, .uv = uv };
}

/// Light from one light reaching a point.
pub const Arrival = struct {
    /// Unit length, from the point toward the light.
    direction: Vec3,
    /// Irradiance on a surface facing the light, W/m^2, shadowed; times the light's colour.
    irradiance: f32,
};

/// How much of `light` reaches `origin`, or null when none does. With
/// `facing` (a unit normal), a light behind it is skipped before any shadow
/// ray is traced.
pub fn lightArrival(scene: *const RayScene, shadows: Shadows, light: format.Light, origin: Vec3, facing: ?Vec3, random: std.Random) ?Arrival {
    switch (light.kind) {
        .point, .spot => {
            const to_light = light.position.sub(origin);
            const distance = to_light.length();
            if (distance < 1e-4) return null;
            const direction = to_light.scale(1 / distance);
            if (facing) |n| if (n.dot(direction) <= 0) return null;
            var falloff = 1 / (distance * distance);
            if (light.range > 0) {
                const ratio = distance / light.range;
                falloff *= std.math.pow(f32, std.math.clamp(1 - ratio * ratio * ratio * ratio, 0, 1), 2);
            }
            if (light.kind == .spot) falloff *= spotFactor(light, direction.neg());
            if (falloff == 0) return null;
            const visible = scene.visibility(shadows, origin, random, .{ .point = .{ .centre = light.position, .radius = shadows.light_radius } });
            return .{ .direction = direction, .irradiance = light.intensity * falloff * visible };
        },
        .directional => {
            const towards = light.direction.neg();
            if (facing) |n| if (n.dot(towards) <= 0) return null;
            const half_angle = shadows.sun_angle_degrees * std.math.pi / 360;
            const visible = scene.visibility(shadows, origin, random, .{ .sun = .{ .towards = towards, .half_angle = half_angle } });
            return .{ .direction = towards, .irradiance = light.intensity * visible };
        },
    }
}

/// KHR_lights_punctual's cone falloff, for `direction` from the light.
fn spotFactor(light: format.Light, direction: Vec3) f32 {
    const cos_outer = @cos(light.cone_outer);
    const cos_inner = @cos(light.cone_inner);
    const scale = 1 / @max(1e-3, cos_inner - cos_outer);
    const t = std.math.clamp((light.direction.dot(direction) - cos_outer) * scale, 0, 1);
    return t * t;
}

const Emitter = union(enum) {
    point: struct { centre: Vec3, radius: f32 },
    sun: struct { towards: Vec3, half_angle: f32 },
};

/// Share of shadow rays from `origin` that reach the emitter.
fn visibility(scene: *const RayScene, shadows: Shadows, origin: Vec3, random: std.Random, emitter: Emitter) f32 {
    const rays = @max(shadows.rays, 1);
    var unblocked: u32 = 0;
    for (0..rays) |_| {
        switch (emitter) {
            .point => |p| {
                const target = p.centre.add(sampling.randomInBall(random).scale(p.radius));
                const to = target.sub(origin);
                const distance = to.length();
                if (distance < 1e-4) {
                    unblocked += 1;
                    continue;
                }
                if (!scene.bvh.occluded(origin, to.scale(1 / distance), distance)) unblocked += 1;
            },
            .sun => |s| {
                const direction = sampling.randomInCone(random, s.towards, s.half_angle);
                if (!scene.bvh.occluded(origin, direction, far)) unblocked += 1;
            },
        }
    }
    return @as(f32, @floatFromInt(unblocked)) / @as(f32, @floatFromInt(rays));
}

fn faceNormal(a: Vec3, b: Vec3, c: Vec3) Vec3 {
    const n = b.sub(a).cross(c.sub(a));
    return if (n.lengthSq() > 0) n.normalized() else .{ .x = 0, .y = 1, .z = 0 };
}

/// Corner weights of `p` (on the triangle's plane) in triangle `a b c`.
fn barycentric(a: Vec3, b: Vec3, c: Vec3, p: Vec3) [3]f32 {
    const e0 = b.sub(a);
    const e1 = c.sub(a);
    const e2 = p.sub(a);
    const d00 = e0.dot(e0);
    const d01 = e0.dot(e1);
    const d11 = e1.dot(e1);
    const d20 = e2.dot(e0);
    const d21 = e2.dot(e1);
    const denominator = d00 * d11 - d01 * d01;
    if (@abs(denominator) < 1e-20) return .{ 1, 0, 0 };
    const v = (d11 * d20 - d01 * d21) / denominator;
    const w = (d00 * d21 - d01 * d20) / denominator;
    return .{ 1 - v - w, v, w };
}

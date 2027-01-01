//! A map as the bakers' rays see it: its triangles in BVHs, the colour of
//! each spot on them, and how much of each baked light reaches a point.
//! Shared by the lightmap and light probe bakers. Read-only once built, so
//! any number of threads may trace it at once.

const std = @import("std");
const core = @import("core");
const Bvh = @import("Bvh.zig");
const lightmap_bake = @import("lightmap_bake.zig");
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
/// The triangles nothing passes through.
solid: Part,
/// Those with holes, such as fences; each lets some rays through.
sheer: ?Part,
triangles: [][3]u32,
/// Per triangle, as those below.
triangle_colors: []Rgb,
/// Per triangle, `Look.glow`; empty where nothing glows.
triangle_glows: []Rgb,
/// The different ones of those.
kinds: [lightmap_bake.lamp_kinds - 1]Rgb = @splat(@splat(0)),
kind_count: usize = 0,
/// The share of rays each stops, 1 for solid ones.
covers: []f32,
/// Whether each is a sheet to be seen from both sides, not a wall's outside.
two_sided: []bool,
/// Per vertex, its colour as linear RGB.
vertex_colors: []Rgb,
/// Per triangle, unit length, the side it is seen from.
face_normals: []Vec3,

pub const Error = error{ OutOfMemory, TooManyTriangles };

/// A material as rays see it.
pub const Look = struct {
    /// Linear, averaged over its texture.
    color: Rgb = @splat(1),
    /// The share of it that is there: less than 1 with holes.
    cover: f32 = 1,
    double_sided: bool = false,
    /// What it gives off by itself, linear, averaged over its texture.
    glow: Rgb = @splat(0),

    fn isGlowing(look: Look) bool {
        return std.mem.max(f32, &look.glow) > 0;
    }
};

/// Some of the scene's triangles in a tree of their own.
pub const Part = struct {
    bvh: Bvh,
    triangles: [][3]u32,
    /// Per triangle, its number in the scene.
    numbers: []u32,

    fn init(allocator: std.mem.Allocator, positions: []const Vec3, all: []const [3]u32, numbers: []u32) Error!Part {
        const triangles = try allocator.alloc([3]u32, numbers.len);
        errdefer allocator.free(triangles);
        for (triangles, numbers) |*triangle, number| triangle.* = all[number];
        return .{ .bvh = try .init(allocator, positions, triangles), .triangles = triangles, .numbers = numbers };
    }

    fn deinit(part: *Part, allocator: std.mem.Allocator) void {
        part.bvh.deinit(allocator);
        allocator.free(part.triangles);
        allocator.free(part.numbers);
    }
};

/// Builds the scene of `map`'s render mesh, its materials looking as `looks`.
pub fn init(allocator: std.mem.Allocator, map: *const Map, looks: []const Look, sky_color: Rgb) Error!RayScene {
    const triangles = try allocator.dupe([3]u32, std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(map.indices)));
    errdefer allocator.free(triangles);
    const triangle_colors = try allocator.alloc(Rgb, triangles.len);
    errdefer allocator.free(triangle_colors);
    @memset(triangle_colors, @splat(1));
    const glows = for (map.surfaces) |surface| {
        if (surface.material != format.none and looks[surface.material].isGlowing()) break true;
    } else false;
    const triangle_glows = try allocator.alloc(Rgb, if (glows) triangles.len else 0);
    errdefer allocator.free(triangle_glows);
    @memset(triangle_glows, @splat(0));
    const covers = try allocator.alloc(f32, triangles.len);
    errdefer allocator.free(covers);
    @memset(covers, 1);
    const two_sided = try allocator.alloc(bool, triangles.len);
    errdefer allocator.free(two_sided);
    @memset(two_sided, false);
    for (map.surfaces) |surface| {
        if (surface.material == format.none) continue;
        const look = looks[surface.material];
        const first = surface.first_index / 3;
        const count = surface.index_count / 3;
        if (look.isGlowing()) @memset(triangle_glows[first..][0..count], look.glow);
        @memset(triangle_colors[first..][0..count], look.color);
        @memset(covers[first..][0..count], look.cover);
        @memset(two_sided[first..][0..count], look.double_sided or look.cover < 1);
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
    var solid = try partOf(allocator, positions, triangles, covers, .solid);
    errdefer solid.deinit(allocator);
    const has_sheer = std.mem.indexOfNone(f32, covers, &.{1}) != null;
    const sheer: ?Part = if (has_sheer) try partOf(allocator, positions, triangles, covers, .sheer) else null;
    var scene: RayScene = .{
        .map = map,
        .sky_color = sky_color,
        .solid = solid,
        .sheer = sheer,
        .triangles = triangles,
        .triangle_colors = triangle_colors,
        .triangle_glows = triangle_glows,
        .covers = covers,
        .two_sided = two_sided,
        .vertex_colors = vertex_colors,
        .face_normals = face_normals,
    };
    for (map.surfaces) |surface| {
        const look = if (surface.material == format.none) continue else looks[surface.material];
        if (!look.isGlowing() or scene.kind_count == scene.kinds.len or scene.kindOf(look.glow) < scene.kind_count) continue;
        scene.kinds[scene.kind_count] = look.glow;
        scene.kind_count += 1;
    }
    return scene;
}

pub fn deinit(scene: *RayScene, allocator: std.mem.Allocator) void {
    scene.solid.deinit(allocator);
    if (scene.sheer) |*sheer| sheer.deinit(allocator);
    allocator.free(scene.triangles);
    allocator.free(scene.triangle_colors);
    allocator.free(scene.triangle_glows);
    allocator.free(scene.covers);
    allocator.free(scene.two_sided);
    allocator.free(scene.vertex_colors);
    allocator.free(scene.face_normals);
}

fn partOf(allocator: std.mem.Allocator, positions: []const Vec3, triangles: []const [3]u32, covers: []const f32, kind: enum { solid, sheer }) Error!Part {
    var numbers: std.ArrayList(u32) = .empty;
    errdefer numbers.deinit(allocator);
    for (covers, 0..) |cover, i| {
        const number = std.math.cast(u32, i) orelse return error.TooManyTriangles;
        if ((cover < 1) == (kind == .sheer)) try numbers.append(allocator, number);
    }
    const owned = try numbers.toOwnedSlice(allocator);
    errdefer allocator.free(owned);
    return .init(allocator, positions, triangles, owned);
}

/// What a ray meets first.
pub const Hit = struct {
    /// Distance along the ray, m.
    distance: f32,
    triangle: u32,
    /// Whether it met the back of a wall, so it started inside one.
    from_inside: bool,
};

/// How far past a sheet a ray that it let through goes on from, m.
const past_sheet = 1e-4;

/// What the ray from `origin` along `direction`, unit length, meets before
/// `distance_max`; `random` decides whether a sheet with holes stops it.
pub fn trace(scene: *const RayScene, origin: Vec3, direction: Vec3, distance_max: f32, random: std.Random) ?Hit {
    const solid = scene.solid.bvh.intersect(origin, direction, distance_max);
    if (scene.nearestSheet(origin, direction, if (solid) |hit| hit.t else distance_max, random)) |sheet| return sheet;
    const hit = solid orelse return null;
    const triangle = scene.solid.numbers[hit.triangle];
    return .{ .distance = hit.t, .triangle = triangle, .from_inside = !scene.two_sided[triangle] and direction.dot(scene.face_normals[triangle]) > 0 };
}

/// As `trace`, but only whether anything stops the ray.
pub fn blocked(scene: *const RayScene, origin: Vec3, direction: Vec3, distance_max: f32, random: std.Random) bool {
    return scene.solid.bvh.occluded(origin, direction, distance_max) or scene.nearestSheet(origin, direction, distance_max, random) != null;
}

/// The first sheet with holes to stop the ray.
fn nearestSheet(scene: *const RayScene, origin: Vec3, direction: Vec3, distance_max: f32, random: std.Random) ?Hit {
    const sheer = scene.sheer orelse return null;
    var start: f32 = 0;
    while (start < distance_max) {
        const hit = sheer.bvh.intersect(origin.add(direction.scale(start)), direction, distance_max - start) orelse return null;
        const triangle = sheer.numbers[hit.triangle];
        if (random.float(f32) < scene.covers[triangle]) return .{ .distance = start + hit.t, .triangle = triangle, .from_inside = false };
        start += hit.t + past_sheet;
    }
    return null;
}

/// A spot on a triangle: its linear colour and lightmap UV.
pub const Surface = struct { color: Rgb, uv: Vec2 };

/// What `triangle` gives off by itself.
pub fn glowOf(scene: *const RayScene, triangle: u32) Rgb {
    return if (scene.triangle_glows.len > 0) scene.triangle_glows[triangle] else @splat(0);
}

/// Which of `lightmap_bake.lamp_kinds` a lamp is that gives off `glow`: what glows alike is of one. The last is for
/// those there are too many of, and for the map's own lights.
pub fn kindOf(scene: *const RayScene, glow: Rgb) usize {
    for (scene.kinds[0..scene.kind_count], 0..) |kind, i| if (std.meta.eql(kind, glow)) return i;
    return lightmap_bake.lamp_kinds - 1;
}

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
                if (!scene.blocked(origin, to.scale(1 / distance), distance, random)) unblocked += 1;
            },
            .sun => |s| {
                const direction = sampling.randomInCone(random, s.towards, s.half_angle);
                if (!scene.blocked(origin, direction, far, random)) unblocked += 1;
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

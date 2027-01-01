//! The built-in light probe baker: places a regular grid of probes over a
//! map, with no authoring, and traces the light around each into an
//! ambient cube, so players and models moving through the map are lit like
//! the world around them. Direct light comes from the map's baked lights
//! with shadows; sky and bounced light come from rays that leave the map or
//! hit a surface, which gives off its colour times its lightmap. With a
//! live sky, the same rays find how each face answers the sky instead of
//! taking a constant sky colour. Probes that land inside geometry are
//! marked and filled from their neighbours.
//! Results are the same on every run, whatever the thread count.

const std = @import("std");
const core = @import("core");
const RayScene = @import("RayScene.zig");
const lightmap_bake = @import("lightmap_bake.zig");
const sampling = @import("sampling.zig");
const format = core.map_format;
const Vec2 = core.math.Vec2;
const Vec3 = core.math.Vec3;
const Rgb = [3]f32;

/// How the grid is laid out and how hard each probe is traced. Defaults
/// suit a CS-sized map.
pub const Params = struct {
    /// Distance between neighbouring probes, m; maps that would need more
    /// than `probes_max` get twice the spacing until they fit.
    spacing: f32 = 1.5,
    probes_max: u32 = 1 << 17,
    /// Rays per probe gathering sky and bounced light; fewer is noisier.
    rays: u16 = 512,
    /// A probe whose rays hit more than this share of back faces is inside
    /// geometry.
    inside_share_max: f32 = 0.1,
    /// How far a probe's light is spread into neighbours inside geometry,
    /// in probes.
    fill_steps: u8 = 4,
    shadows: RayScene.Shadows = .{ .rays = 16, .light_radius = 0.1, .sun_angle_degrees = 1 },
};

/// What the bake reads.
pub const Input = struct {
    rays: *const RayScene,
    /// The map's lightmap, on its vertices' lightmap UVs; surfaces rays hit
    /// give off their colour times it. Null leaves bounced light out.
    lightmap: ?lightmap_bake.Image,
    /// Bakes how each probe answers the sky (`format.Probe.sky_color`);
    /// `rays` should then have no sky colour of its own.
    live_sky: bool = false,
    /// How the lightmap's texels answer the sky, for the sky bounced off
    /// surfaces rays hit; null leaves that out.
    sky_lightmap: ?lightmap_bake.SkyImage = null,
    /// How many times as bright each kind of what glows is as its material says, where `lightmap` was made by another baker.
    glow_strengths: [lightmap_bake.lamp_kinds]Rgb = @splat(@splat(1)),
};

/// Per face of an ambient cube, its light (rgb), its answer to the sky
/// (`lightmap_bake.SkyMoment`), and how bright what of the light is that is from lamps, and the rest.
const Cube = [6][11]f32;

/// A baked grid; `probes` is owned by the caller, `grid.count()` long.
pub const Result = struct {
    grid: format.ProbeGrid,
    probes: []format.Probe,
};

pub const Error = error{OutOfMemory} || std.Thread.SpawnError;

/// Places and bakes the probe grid over `input.rays.map`'s render mesh,
/// or returns null when the map has no render mesh. The result is
/// allocated with `allocator`.
pub fn bake(allocator: std.mem.Allocator, input: Input, params: Params, diagnostics: *std.Io.Writer) (Error || std.Io.Writer.Error)!?Result {
    const vertices = input.rays.map.vertices;
    if (vertices.len == 0) return null;
    var low = vertices[0].position;
    var high = low;
    for (vertices[1..]) |v| {
        low = .{ .x = @min(low.x, v.position.x), .y = @min(low.y, v.position.y), .z = @min(low.z, v.position.z) };
        high = .{ .x = @max(high.x, v.position.x), .y = @max(high.y, v.position.y), .z = @max(high.z, v.position.z) };
    }
    var spacing = params.spacing;
    var grid = place(low, high, spacing);
    while (grid.count() > params.probes_max) {
        try diagnostics.print("light probes: {d} at {d} m apart is over {d}; trying {d} m\n", .{ grid.count(), spacing, params.probes_max, spacing * 2 });
        spacing *= 2;
        grid = place(low, high, spacing);
    }

    const count: usize = @intCast(grid.count());
    const cubes = try allocator.alloc(Cube, count);
    defer allocator.free(cubes);
    const inside = try allocator.alloc(bool, count);
    defer allocator.free(inside);
    var job: Job = .{ .input = input, .params = params, .grid = grid, .cubes = cubes, .inside = inside };
    try job.run();
    try fill(allocator, grid, cubes, inside, params.fill_steps);

    const probes = try allocator.alloc(format.Probe, count);
    for (probes, cubes, inside) |*probe, cube, is_inside| {
        probe.* = .{ .light = undefined, .place = if (is_inside) .inside_geometry else .open };
        for (&probe.light, &probe.sky_color, &probe.sky_direction, &probe.lamps, cube) |*light, *sky_color, *sky_direction, *lamps, face| {
            for (light, face[0..3]) |*channel, value| channel.* = @floatCast(value);
            const answer = lightmap_bake.skyAnswer(face[3..9].*);
            for (sky_color, answer.color) |*channel, value| channel.* = @floatCast(value);
            for (sky_direction, answer.direction) |*channel, value| channel.* = @floatCast(value);
            lamps.* = @floatCast(if (face[9] + face[10] > 1e-7) face[9] / (face[9] + face[10]) else 0);
        }
    }
    return .{ .grid = grid, .probes = probes };
}

/// A grid `spacing` apart over the box from `low` to `high`, its probes
/// half a spacing in from the box's faces, so none sits on a floor or wall.
fn place(low: Vec3, high: Vec3, spacing: f32) format.ProbeGrid {
    const size = high.sub(low);
    const counts: [3]u32 = .{ axisCount(size.x, spacing), axisCount(size.y, spacing), axisCount(size.z, spacing) };
    const covered: Vec3 = .{
        .x = @as(f32, @floatFromInt(counts[0] - 1)) * spacing,
        .y = @as(f32, @floatFromInt(counts[1] - 1)) * spacing,
        .z = @as(f32, @floatFromInt(counts[2] - 1)) * spacing,
    };
    return .{ .origin = low.add(size.sub(covered).scale(0.5)), .spacing = spacing, .counts = counts };
}

fn axisCount(size: f32, spacing: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@ceil(size / spacing))));
}

/// Where probe `index` of `grid` sits.
fn position(grid: format.ProbeGrid, index: usize) Vec3 {
    const x = index % grid.counts[0];
    const y = index / grid.counts[0] % grid.counts[1];
    const z = index / grid.counts[0] / grid.counts[1];
    return grid.origin.add(.{
        .x = @as(f32, @floatFromInt(x)) * grid.spacing,
        .y = @as(f32, @floatFromInt(y)) * grid.spacing,
        .z = @as(f32, @floatFromInt(z)) * grid.spacing,
    });
}

/// The six directions of an ambient cube, in `format.Probe.light` order.
const axes = [6]Vec3{
    .{ .x = 1, .y = 0, .z = 0 }, .{ .x = -1, .y = 0, .z = 0 },
    .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = -1, .z = 0 },
    .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 0, .z = -1 },
};

/// Every probe, split across threads.
const Job = struct {
    input: Input,
    params: Params,
    grid: format.ProbeGrid,
    cubes: []Cube,
    inside: []bool,
    next: std.atomic.Value(usize) = .init(0),

    /// Probes a thread takes at a time.
    const chunk = 16;

    fn run(job: *Job) Error!void {
        const thread_count = std.Thread.getCpuCount() catch 1;
        var threads: [256]std.Thread = undefined;
        const spawned = @min(thread_count, threads.len) - 1;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        while (started < spawned) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, work, .{job});
        }
        work(job);
    }

    fn work(job: *Job) void {
        while (true) {
            const first = job.next.fetchAdd(chunk, .monotonic);
            if (first >= job.cubes.len) return;
            for (first..@min(first + chunk, job.cubes.len)) |i| {
                var prng: std.Random.DefaultPrng = .init(std.hash.Wyhash.hash(0, std.mem.asBytes(&@as(u64, i))));
                const traced = trace(job.input, job.params, position(job.grid, i), prng.random());
                job.cubes[i] = traced.cube;
                job.inside[i] = traced.inside;
            }
        }
    }
};

/// The ambient cube at `point`, and whether it lies inside geometry.
fn trace(input: Input, params: Params, point: Vec3, random: std.Random) struct { cube: Cube, inside: bool } {
    const scene = input.rays;
    var cube: Cube = @splat(@splat(0));
    for (scene.map.lights) |light| {
        if (light.mode != .baked) continue;
        const arrival = scene.lightArrival(params.shadows, light, point, null, random) orelse continue;
        for (&cube, axes) |*face, axis| {
            const cosine = axis.dot(arrival.direction);
            if (cosine <= 0) continue;
            for (face[0..3], light.color) |*out, c| out.* += c * arrival.irradiance * cosine / std.math.pi;
            face[if (lightmap_bake.isLamp(light)) 9 else 10] += lightmap_bake.luminance(light.color) * arrival.irradiance * cosine / std.math.pi;
        }
    }

    addGlow(&cube, input, point, random);

    const rays = @max(params.rays, 1);
    var gathered: Cube = @splat(@splat(0));
    var back_faces: u32 = 0;
    for (0..rays) |_| {
        const direction = sampling.sphereDirection(random);
        var arriving: [11]f32 = @splat(0);
        if (scene.trace(point, direction, RayScene.far, random)) |hit| {
            if (hit.from_inside) {
                back_faces += 1;
                continue;
            }
            const surface = scene.surfaceAt(hit.triangle, point.add(direction.scale(hit.distance)));
            if (input.lightmap) |lightmap| {
                const incoming = sampleImage(lightmap, surface.uv);
                for (arriving[0..3], surface.color, incoming) |*out, c, l| out.* = c * l;
            }
            if (input.live_sky) {
                if (input.sky_lightmap) |sky| {
                    arriving[3..9].* = lightmap_bake.bouncedSkyMoment(surface.color, sky.sample(surface.uv));
                    var lamps = sky.lampsAt(surface.uv);
                    for (&lamps, surface.color) |*lamp, c| lamp.* *= c;
                    arriving[9] = lightmap_bake.luminance(lamps);
                    arriving[10] = @max(lightmap_bake.luminance(arriving[0..3].*) - arriving[9], 0);
                }
            }
        } else {
            arriving[0..3].* = scene.sky_color;
            arriving[10] = lightmap_bake.luminance(scene.sky_color);
            if (input.live_sky) arriving[3..9].* = .{ 1, 1, 1, direction.x, direction.y, direction.z };
        }
        for (&gathered, axes) |*face, axis| {
            const cosine = axis.dot(direction);
            if (cosine <= 0) continue;
            for (face, arriving) |*out, a| out.* += a * cosine;
        }
    }
    // Uniform rays over the sphere: irradiance over pi is 4 / rays times the cosine-weighted sum.
    const scale = 4 / @as(f32, @floatFromInt(rays));
    for (&cube, gathered) |*face, sum| {
        for (face, sum) |*out, s| out.* += s * scale;
    }
    const inside = @as(f32, @floatFromInt(back_faces)) > params.inside_share_max * @as(f32, @floatFromInt(rays));
    return .{ .cube = cube, .inside = inside };
}

/// Adds the light of what glows at `point` to `cube`: looked for from there, as few rays to all sides would meet a lamp.
fn addGlow(cube: *Cube, input: Input, point: Vec3, random: std.Random) void {
    const scene = input.rays;
    if (scene.triangle_glows.len == 0) return;
    for (scene.triangle_glows, scene.triangles, scene.face_normals) |glow, triangle, normal| {
        if (std.mem.max(f32, &glow) <= 0) continue;
        const corner = scene.map.vertices[triangle[0]].position;
        if (point.sub(corner).dot(normal) <= 0) continue;
        const sides = [2]Vec3{ scene.map.vertices[triangle[1]].position.sub(corner), scene.map.vertices[triangle[2]].position.sub(corner) };
        const area = sides[0].cross(sides[1]).length() / 2;
        for (0..glow_rays) |_| {
            var along = [2]f32{ random.float(f32), random.float(f32) };
            if (along[0] + along[1] > 1) along = .{ 1 - along[0], 1 - along[1] };
            const to = corner.add(sides[0].scale(along[0])).add(sides[1].scale(along[1])).sub(point);
            const distance = @max(to.length(), glow_near);
            const direction = to.scale(1 / distance);
            if (scene.blocked(point, direction, distance * 0.999, random)) continue;
            // How much of all directions it fills, over pi as all light here is.
            const fills = area * @max(-direction.dot(normal), 0) / (distance * distance * std.math.pi * glow_rays);
            for (cube, axes) |*face, axis| {
                const share = fills * @max(axis.dot(direction), 0);
                var light = glow;
                for (face[0..3], &light, input.glow_strengths[scene.kindOf(glow)]) |*out, *value, strength| {
                    value.* *= strength * share;
                    out.* += value.*;
                }
                face[9] += lightmap_bake.luminance(light);
            }
        }
    }
}

/// To each triangle that glows.
const glow_rays = 4;
/// Nothing counts as nearer to one than this, m.
const glow_near = 0.15;

/// Bilinearly filtered value of `image` at `uv` (0 to 1 across it).
fn sampleImage(image: lightmap_bake.Image, uv: Vec2) Rgb {
    const width: f32 = @floatFromInt(image.width);
    const height: f32 = @floatFromInt(image.height);
    const x = std.math.clamp(uv.x * width - 0.5, 0, width - 1);
    const y = std.math.clamp(uv.y * height - 0.5, 0, height - 1);
    const x0: u32 = @intFromFloat(x);
    const y0: u32 = @intFromFloat(y);
    const x1 = @min(x0 + 1, image.width - 1);
    const y1 = @min(y0 + 1, image.height - 1);
    const fx = x - @as(f32, @floatFromInt(x0));
    const fy = y - @as(f32, @floatFromInt(y0));
    const corners = [4]struct { u32, u32, f32 }{
        .{ x0, y0, (1 - fx) * (1 - fy) }, .{ x1, y0, fx * (1 - fy) },
        .{ x0, y1, (1 - fx) * fy },       .{ x1, y1, fx * fy },
    };
    var result: Rgb = @splat(0);
    for (corners) |corner| {
        const texel = image.texels[@as(usize, corner[1]) * image.width + corner[0]];
        for (&result, texel[0..3]) |*r, v| r.* += v * corner[2];
    }
    return result;
}

/// Gives each probe inside geometry the average of its filled neighbours,
/// `steps` rings outward from the open probes; the rest stay dark.
fn fill(allocator: std.mem.Allocator, grid: format.ProbeGrid, cubes: []Cube, inside: []const bool, steps: u8) error{OutOfMemory}!void {
    const filled = try allocator.alloc(bool, cubes.len);
    defer allocator.free(filled);
    for (filled, inside) |*f, is_inside| f.* = !is_inside;
    const next = try allocator.dupe(bool, filled);
    defer allocator.free(next);
    const nx = grid.counts[0];
    const ny = grid.counts[1];
    const nz = grid.counts[2];
    for (0..steps) |_| {
        for (0..cubes.len) |i| {
            if (filled[i]) continue;
            const x = i % nx;
            const y = i / nx % ny;
            const z = i / nx / ny;
            var sum: Cube = @splat(@splat(0));
            var count: f32 = 0;
            const neighbours = [6]?usize{
                if (x > 0) i - 1 else null,       if (x + 1 < nx) i + 1 else null,
                if (y > 0) i - nx else null,      if (y + 1 < ny) i + nx else null,
                if (z > 0) i - nx * ny else null, if (z + 1 < nz) i + nx * ny else null,
            };
            for (neighbours) |maybe| {
                const n = maybe orelse continue;
                if (!filled[n]) continue;
                for (&sum, cubes[n]) |*s, c| {
                    for (s, c) |*a, b| a.* += b;
                }
                count += 1;
            }
            if (count == 0) continue;
            for (&cubes[i], sum) |*out, s| {
                for (out, s) |*o, v| o.* = v / count;
            }
            next[i] = true;
        }
        @memcpy(filled, next);
    }
}

const testing = std.testing;

/// A floor `size` m square at height 0 facing up and, with `roof`, the same
/// square at `roof_height` facing down at it.
fn testMap(allocator: std.mem.Allocator, size: f32, roof_height: ?f32) !format.Map {
    var vertices: std.ArrayList(format.Vertex) = .empty;
    errdefer vertices.deinit(allocator);
    var indices: std.ArrayList(u32) = .empty;
    errdefer indices.deinit(allocator);
    const h = size / 2;
    const heights: []const f32 = if (roof_height) |r| &.{ 0, r } else &.{0};
    for (heights) |y| {
        const first: u32 = @intCast(vertices.items.len);
        const facing: f32 = if (y == 0) 1 else -1;
        for ([_][2]f32{ .{ -h, -h }, .{ -h, h }, .{ h, h }, .{ h, -h } }) |c| {
            try vertices.append(allocator, .{ .position = .{ .x = c[0], .y = y, .z = c[1] }, .normal = .{ .x = 0, .y = facing, .z = 0 }, .uv = .zero });
        }
        if (y == 0) {
            try indices.appendSlice(allocator, &.{ first, first + 1, first + 2, first, first + 2, first + 3 });
        } else {
            try indices.appendSlice(allocator, &.{ first, first + 2, first + 1, first, first + 3, first + 2 });
        }
    }
    return .{ .vertices = try vertices.toOwnedSlice(allocator), .indices = try indices.toOwnedSlice(allocator) };
}

fn freeTestMap(allocator: std.mem.Allocator, map: format.Map) void {
    allocator.free(map.vertices);
    allocator.free(map.indices);
}

fn testBake(map: *const format.Map, sky: Rgb, params: Params) !Result {
    var rays: RayScene = try .init(testing.allocator, map, &.{}, sky);
    defer rays.deinit(testing.allocator);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    return (try bake(testing.allocator, .{ .rays = &rays, .lightmap = null }, params, &diagnostics.writer)).?;
}

const quick: Params = .{ .rays = 256, .shadows = .{ .rays = 1, .light_radius = 0, .sun_angle_degrees = 0 } };

test "the grid covers the map's bounds with probes half a spacing in" {
    const grid = place(.{ .x = 0, .y = 0, .z = 0 }, .{ .x = 10, .y = 3, .z = 1 }, 2);
    try testing.expectEqual([3]u32{ 5, 2, 1 }, grid.counts);
    try testing.expectApproxEqAbs(1, grid.origin.x, 1e-6);
    try testing.expectApproxEqAbs(0.5, grid.origin.y, 1e-6);
    try testing.expectApproxEqAbs(0.5, grid.origin.z, 1e-6);
    try testing.expectApproxEqAbs(9, position(grid, 4).x, 1e-6);
    try testing.expectApproxEqAbs(2.5, position(grid, 5).y, 1e-6);
}

test "a probe in the open sees the sky above and the dark floor below" {
    const map = try testMap(testing.allocator, 200, null);
    defer freeTestMap(testing.allocator, map);
    var rays: RayScene = try .init(testing.allocator, &map, &.{}, .{ 1, 1, 1 });
    defer rays.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    var params = quick;
    params.rays = 4096;
    const open = trace(.{ .rays = &rays, .lightmap = null }, params, .{ .x = 0, .y = 1, .z = 0 }, prng.random());
    try testing.expect(!open.inside);
    try testing.expectApproxEqAbs(1, open.cube[2][0], 0.05);
    try testing.expectApproxEqAbs(0.5, open.cube[0][0], 0.05);
    try testing.expectApproxEqAbs(0, open.cube[3][0], 1e-3);
}

test "a probe under a roof is not sunlit, while one beside it is" {
    var map = try testMap(testing.allocator, 4, 3);
    defer freeTestMap(testing.allocator, map);
    map.lights = &.{.{ .kind = .directional, .direction = .{ .x = 0, .y = -1, .z = 0 }, .intensity = std.math.pi }};
    var params = quick;
    params.rays = 1;
    var rays: RayScene = try .init(testing.allocator, &map, &.{}, @splat(0));
    defer rays.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    const under = trace(.{ .rays = &rays, .lightmap = null }, params, .{ .x = 0, .y = 1, .z = 0 }, prng.random());
    const beside = trace(.{ .rays = &rays, .lightmap = null }, params, .{ .x = 5, .y = 1, .z = 0 }, prng.random());
    try testing.expectEqual(0, under.cube[2][0]);
    try testing.expectApproxEqAbs(1, beside.cube[2][0], 1e-5);
    try testing.expectEqual(0, beside.cube[3][0]);
}

test "a probe below the floor is inside geometry and takes its neighbour's light" {
    const map = try testMap(testing.allocator, 20, null);
    defer freeTestMap(testing.allocator, map);
    var rays: RayScene = try .init(testing.allocator, &map, &.{}, .{ 1, 1, 1 });
    defer rays.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    const below = trace(.{ .rays = &rays, .lightmap = null }, quick, .{ .x = 0, .y = -1, .z = 0 }, prng.random());
    try testing.expect(below.inside);

    const grid: format.ProbeGrid = .{ .origin = .zero, .spacing = 1, .counts = .{ 3, 1, 1 } };
    var cubes = [3]Cube{ @splat(@splat(2)), @splat(@splat(0)), @splat(@splat(0)) };
    try fill(testing.allocator, grid, &cubes, &.{ false, true, true }, 1);
    try testing.expectEqual(@as([11]f32, @splat(2)), cubes[1][0]);
    try testing.expectEqual(@as([11]f32, @splat(0)), cubes[2][0]);
}

test "a probe in the open answers the sky above it fully and none below" {
    const map = try testMap(testing.allocator, 200, null);
    defer freeTestMap(testing.allocator, map);
    var rays: RayScene = try .init(testing.allocator, &map, &.{}, @splat(0));
    defer rays.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    var params = quick;
    params.rays = 4096;
    const open = trace(.{ .rays = &rays, .lightmap = null, .live_sky = true }, params, .{ .x = 0, .y = 1, .z = 0 }, prng.random());
    const up = lightmap_bake.skyAnswer(open.cube[2][3..9].*);
    try testing.expectApproxEqAbs(1, up.color[0], 0.05);
    try testing.expectApproxEqAbs(2.0 / 3.0, up.direction[1], 0.03);
    try testing.expectApproxEqAbs(0, open.cube[3][3], 1e-3);
    try testing.expectApproxEqAbs(0, open.cube[2][0], 1e-6);
}

test "too many probes widen the spacing" {
    const map = try testMap(testing.allocator, 20, null);
    defer freeTestMap(testing.allocator, map);
    var params = quick;
    params.rays = 1;
    params.spacing = 1;
    params.probes_max = 50;
    const result = try testBake(&map, @splat(0), params);
    defer testing.allocator.free(result.probes);
    try testing.expectEqual(4, result.grid.spacing);
    try testing.expectEqual([3]u32{ 5, 1, 5 }, result.grid.counts);
}

test "a small lamp lights the side of a probe that faces it as its size and distance say, as strongly as it is said to be" {
    var map = try testMap(testing.allocator, 0.4, 3);
    defer freeTestMap(testing.allocator, map);
    map.surfaces = &.{ .{ .first_index = 0, .index_count = 6, .material = 0 }, .{ .first_index = 6, .index_count = 6, .material = 1 } };
    defer map.surfaces = &.{};
    const looks = [_]RayScene.Look{ .{ .color = @splat(0) }, .{ .color = @splat(0), .glow = .{ 1, 0.5, 0 } } };
    var rays: RayScene = try .init(testing.allocator, &map, &looks, @splat(0));
    defer rays.deinit(testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    var input: Input = .{ .rays = &rays, .lightmap = null, .live_sky = true };
    input.glow_strengths[0] = .{ 10, 10, 10 };
    const lit = trace(input, quick, .{ .x = 0, .y = 1, .z = 0 }, prng.random()).cube;
    const expected: f32 = 10 * 0.4 * 0.4 / (4.0 * std.math.pi);
    try testing.expectApproxEqRel(expected, lit[2][0], 0.05);
    try testing.expectApproxEqRel(expected / 2, lit[2][1], 0.05);
    try testing.expectEqual(0, lit[3][0]);
    // All of it is from a lamp.
    try testing.expectApproxEqRel(lightmap_bake.luminance(lit[2][0..3].*), lit[2][9], 1e-3);
    try testing.expectEqual(0, lit[2][10]);
}

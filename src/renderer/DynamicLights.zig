//! Clustered forward lighting, CPU side. The view is cut into clusters:
//! tiles across the screen times slices in depth, the slices growing
//! exponentially with distance. Each frame this picks the lights to draw
//! and lists, per cluster, the lights that may reach it, so a pixel loops
//! only over its own cluster's lights. With at most a few hundred lights
//! this is cheaper on the CPU than a compute pass is to dispatch and sync
//! (as idTech 6 does it). The results are plain arrays the backend copies
//! to the GPU.

const std = @import("std");
const math = @import("core").math;
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;
const DrawList = @import("DrawList.zig");

/// Owns its arrays; free with `deinit`. Main thread only.
pub const DynamicLights = @This();

/// Must match the same constants in `shaders/scene.slang`.
pub const tiles_x = 16;
pub const tiles_y = 9;
pub const slices = 24;
pub const cluster_count = tiles_x * tiles_y * slices;

/// View depth at which slice 1 starts, m; everything nearer is slice 0.
pub const slice_near = 0.5;
/// View depth at which the last slice starts, m; it reaches to infinity.
pub const slice_far = 256.0;
/// Turns `log2(depth)` into a slice: `slice = floor(log2(depth) * slice_scale + slice_bias)`, clamped.
pub const slice_scale: f32 = @as(f32, slices - 2) / std.math.log2(slice_far / slice_near);
pub const slice_bias: f32 = 1 - std.math.log2(slice_near) * slice_scale;

/// The most lights drawn at once whatever the cap asks for.
pub const lights_max = 1024;

/// Must match `Light` in `shaders/scene.slang`.
pub const GpuLight = extern struct {
    position: [3]f32,
    range: f32,
    /// Colour times intensity over pi, so the shader multiplies only by the cosine and falloff.
    color: [3]f32,
    /// The spot cone as `saturate(cos_angle * spot_scale + spot_offset)^2`;
    /// 0 and 1 for a point light.
    spot_scale: f32,
    /// Unit length, the way a spot light shines.
    direction: [3]f32,
    spot_offset: f32,
    /// See `Cast.shadow`.
    shadow: u32 = 0,
    /// How much of it shines where its shadow is read from maps.
    map_share: f32 = 1,
    /// See `DrawList.Light.radius`.
    radius: f32 = 0,
    padding: u32 = 0,
};

/// How a light shines given its shadows; see `LightShadowPlan`.
pub const Cast = struct {
    /// 1 more than its index among the scene's light shadows; 0 casts none.
    shadow: u32 = 0,
    /// How much of it shines where its shadow is read from maps, 0 to 1.
    share: f32 = 1,
    /// Whether rays find its shadow on surfaces, so that all of it shines there.
    traced: bool = false,

    /// Whether none of it shines anywhere.
    pub fn isDark(cast: Cast) bool {
        return cast.share <= 0 and !cast.traced;
    }

    /// That of light `index`, where `casts` is empty when all just shine.
    pub fn of(casts: []const Cast, index: usize) Cast {
        return if (casts.len == 0) .{} else casts[index];
    }
};

/// The cluster's lights are `indices[offset..][0..count]`. Must match
/// `ClusterRange` in `shaders/scene.slang`.
pub const ClusterRange = extern struct {
    offset: u32 = 0,
    count: u32 = 0,
};

/// The projection's x and y scale: a view-space point lands at
/// normalised device coordinates `xy * scale / z`.
pub const Projection = struct {
    scale_x: f32,
    scale_y: f32,

    /// From a `Mat4.perspective` matrix.
    pub fn fromPerspective(projection: Mat4) Projection {
        return .{ .scale_x = projection.m[0], .scale_y = projection.m[5] };
    }
};

gpa: std.mem.Allocator,
/// The lights drawn this frame.
lights: std.ArrayList(GpuLight) = .empty,
/// Per cluster, its range of `indices`; `cluster_count` long.
clusters: []ClusterRange,
/// Indices into `lights`, grouped by cluster.
indices: std.ArrayList(u32) = .empty,
candidates: std.ArrayList(Candidate) = .empty,
rects: std.ArrayList(Rect) = .empty,

/// A light in view space, before the cap.
const Candidate = struct {
    light: *const DrawList.Light,
    cast: Cast,
    center: Vec3,
    /// Distance from the camera to the light's sphere, 0 inside it.
    distance: f32,
};

/// The tiles of one slice a light may reach, inclusive.
const Rect = struct {
    light: u32,
    slice: u32,
    x0: u32,
    x1: u32,
    y0: u32,
    y1: u32,

    fn clusters(rect: Rect) ClusterIterator {
        return .{ .rect = rect, .x = rect.x0, .y = rect.y0 };
    }
};

pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!DynamicLights {
    const clusters = try gpa.alloc(ClusterRange, cluster_count);
    @memset(clusters, .{});
    return .{ .gpa = gpa, .clusters = clusters };
}

pub fn deinit(dynamic: *DynamicLights) void {
    dynamic.lights.deinit(dynamic.gpa);
    dynamic.gpa.free(dynamic.clusters);
    dynamic.indices.deinit(dynamic.gpa);
    dynamic.candidates.deinit(dynamic.gpa);
    dynamic.rects.deinit(dynamic.gpa);
}

/// Picks up to `max` (at most `lights_max`) of `lights` that may be seen
/// from `view` (world to view space), nearest the camera first, and
/// assigns them to clusters. `casts` has one for each, or is empty when all
/// just shine. Replaces the previous frame's results.
pub fn build(dynamic: *DynamicLights, lights: []const DrawList.Light, casts: []const Cast, view: Mat4, projection: Projection, max: u32) std.mem.Allocator.Error!void {
    dynamic.lights.clearRetainingCapacity();
    dynamic.indices.clearRetainingCapacity();
    dynamic.candidates.clearRetainingCapacity();
    dynamic.rects.clearRetainingCapacity();
    @memset(dynamic.clusters, .{});

    for (lights, 0..) |*light, i| {
        const cast: Cast = .of(casts, i);
        if (cast.isDark()) continue;
        const center = view.transformPoint(light.position);
        if (center.z + light.range <= 0) continue;
        try dynamic.candidates.append(dynamic.gpa, .{ .light = light, .cast = cast, .center = center, .distance = @max(center.length() - light.range, 0) });
    }
    const kept = @min(dynamic.candidates.items.len, max, lights_max);
    if (kept < dynamic.candidates.items.len) {
        std.sort.pdq(Candidate, dynamic.candidates.items, {}, nearerFirst);
    }
    for (dynamic.candidates.items[0..kept]) |candidate| {
        const before = dynamic.rects.items.len;
        try dynamic.addRects(@intCast(dynamic.lights.items.len), candidate.center, candidate.light.range, projection);
        if (dynamic.rects.items.len > before) try dynamic.lights.append(dynamic.gpa, gpuLight(candidate.light.*, candidate.cast));
    }
    try dynamic.fillClusters();
}

fn nearerFirst(_: void, a: Candidate, b: Candidate) bool {
    return a.distance < b.distance;
}

/// Adds the tiles each slice the sphere at `center` (view space) reaches
/// may cover; none when it is off screen.
fn addRects(dynamic: *DynamicLights, light: u32, center: Vec3, radius: f32, projection: Projection) std.mem.Allocator.Error!void {
    const near = @max(center.z - radius, 0);
    const far = center.z + radius;
    for (sliceOf(near)..sliceOf(far) + 1) |s| {
        const slice: u32 = @intCast(s);
        const z0 = @max(near, sliceStart(slice));
        const z1 = @min(far, sliceEnd(slice));
        const x = tileRange(center.x - radius, center.x + radius, z0, z1, projection.scale_x, tiles_x) orelse continue;
        const y = tileRange(center.y - radius, center.y + radius, z0, z1, projection.scale_y, tiles_y) orelse continue;
        try dynamic.rects.append(dynamic.gpa, .{ .light = light, .slice = slice, .x0 = x[0], .x1 = x[1], .y0 = y[0], .y1 = y[1] });
    }
}

/// Counts each cluster's lights, lays the clusters out in `indices`, and fills them.
fn fillClusters(dynamic: *DynamicLights) std.mem.Allocator.Error!void {
    for (dynamic.rects.items) |rect| {
        var it = rect.clusters();
        while (it.next()) |cluster| dynamic.clusters[cluster].count += 1;
    }
    var offset: u32 = 0;
    for (dynamic.clusters) |*cluster| {
        cluster.offset = offset;
        offset += cluster.count;
        cluster.count = 0;
    }
    try dynamic.indices.resize(dynamic.gpa, offset);
    for (dynamic.rects.items) |rect| {
        var it = rect.clusters();
        while (it.next()) |cluster| {
            const range = &dynamic.clusters[cluster];
            dynamic.indices.items[range.offset + range.count] = rect.light;
            range.count += 1;
        }
    }
}

const ClusterIterator = struct {
    rect: Rect,
    x: u32,
    y: u32,

    fn next(it: *ClusterIterator) ?u32 {
        if (it.y > it.rect.y1) return null;
        const cluster = clusterIndex(it.x, it.y, it.rect.slice);
        it.x += 1;
        if (it.x > it.rect.x1) {
            it.x = it.rect.x0;
            it.y += 1;
        }
        return cluster;
    }
};

fn clusterIndex(x: u32, y: u32, slice: u32) u32 {
    return (slice * tiles_y + y) * tiles_x + x;
}

/// The cluster holding the view-space point `p`, as the shader finds it.
pub fn clusterOf(p: Vec3, projection: Projection) u32 {
    const x = tileOf(p.x * projection.scale_x / p.z, tiles_x);
    const y = tileOf(p.y * projection.scale_y / p.z, tiles_y);
    return clusterIndex(x, y, sliceOf(p.z));
}

/// The slice holding view depth `depth`, m.
pub fn sliceOf(depth: f32) u32 {
    if (depth <= 0) return 0;
    const s = @floor(std.math.log2(depth) * slice_scale + slice_bias);
    return @intFromFloat(std.math.clamp(s, 0, slices - 1));
}

/// The nearest view depth in `slice`, m.
fn sliceStart(slice: u32) f32 {
    if (slice == 0) return 0;
    return std.math.exp2((@as(f32, @floatFromInt(slice)) - slice_bias) / slice_scale);
}

/// The farthest view depth in `slice`, m; infinite for the last.
fn sliceEnd(slice: u32) f32 {
    if (slice == slices - 1) return std.math.inf(f32);
    return sliceStart(slice + 1);
}

/// The tile holding normalised device coordinate `ndc` (-1..1).
fn tileOf(ndc: f32, count: u32) u32 {
    const tile = @floor((ndc + 1) * 0.5 * @as(f32, @floatFromInt(count)));
    return @intFromFloat(std.math.clamp(tile, 0, @as(f32, @floatFromInt(count - 1))));
}

/// The tiles (inclusive) a box from `low` to `high` across and `z0` to
/// `z1` deep covers on screen, or null when it is off screen. Conservative.
fn tileRange(low: f32, high: f32, z0: f32, z1: f32, scale: f32, count: u32) ?[2]u32 {
    // A box reaching the camera plane projects across the whole screen.
    const near = @max(z0, min_depth);
    const max_ndc = (if (high >= 0) high / near else high / z1) * scale;
    const min_ndc = (if (low <= 0) low / near else low / z1) * scale;
    if (max_ndc < -1 or min_ndc > 1) return null;
    return .{ tileOf(min_ndc, count), tileOf(max_ndc, count) };
}

/// Depth below which a box counts as touching the camera, m.
const min_depth = 1e-3;

/// `light` as shaders read it, shining as `cast` says.
pub fn gpuLight(light: DrawList.Light, cast: Cast) GpuLight {
    const color = light.color;
    const scale = light.intensity / std.math.pi;
    const spot: [2]f32, const direction: Vec3 = if (light.spot) |spot| spot: {
        const cos_outer = @cos(spot.cone_outer);
        const cos_inner = @cos(spot.cone_inner);
        const cone_scale = 1 / @max(1e-3, cos_inner - cos_outer);
        break :spot .{ .{ cone_scale, -cos_outer * cone_scale }, spot.direction };
    } else .{ .{ 0, 1 }, .{ .x = 0, .y = -1, .z = 0 } };
    return .{
        .position = .{ light.position.x, light.position.y, light.position.z },
        .range = light.range,
        .color = .{ color[0] * scale, color[1] * scale, color[2] * scale },
        .spot_scale = spot[0],
        .direction = .{ direction.x, direction.y, direction.z },
        .spot_offset = spot[1],
        .shadow = cast.shadow,
        .map_share = cast.share,
        .radius = light.radius,
    };
}

comptime {
    std.debug.assert(@sizeOf(GpuLight) == 64 and @offsetOf(GpuLight, "color") == 16 and @offsetOf(GpuLight, "direction") == 32);
}

const testing = std.testing;

/// Looking down +Z from the origin, 90 deg vertically, 16:9.
const test_projection: Projection = .fromPerspective(.perspective(std.math.pi / 2.0, 16.0 / 9.0, 0.05));

fn pointLight(x: f32, y: f32, z: f32, range: f32) DrawList.Light {
    return .{ .position = .{ .x = x, .y = y, .z = z }, .intensity = 1, .range = range };
}

fn clusterHolds(dynamic: *const DynamicLights, cluster: u32, light: u32) bool {
    const range = dynamic.clusters[cluster];
    return std.mem.indexOfScalar(u32, dynamic.indices.items[range.offset..][0..range.count], light) != null;
}

test "slices grow with depth and every depth falls inside its own slice" {
    try testing.expectEqual(0, sliceOf(0));
    try testing.expectEqual(0, sliceOf(slice_near * 0.99));
    try testing.expectEqual(1, sliceOf(slice_near * 1.01));
    try testing.expectEqual(slices - 1, sliceOf(slice_far * 1.01));
    try testing.expectEqual(slices - 1, sliceOf(1e9));
    var depth: f32 = 0.01;
    var previous: u32 = 0;
    while (depth < 1000) : (depth *= 1.07) {
        const slice = sliceOf(depth);
        try testing.expect(slice >= previous);
        try testing.expect(sliceStart(slice) <= depth * 1.0001 and depth <= sliceEnd(slice) * 1.0001);
        previous = slice;
    }
}

test "every point a light reaches finds the light in its cluster" {
    var dynamic: DynamicLights = try .init(testing.allocator);
    defer dynamic.deinit();
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    var lights: [64]DrawList.Light = undefined;
    for (&lights) |*light| {
        light.* = pointLight(random.float(f32) * 60 - 30, random.float(f32) * 20 - 10, random.float(f32) * 80 - 10, 0.5 + random.float(f32) * 8);
    }
    try dynamic.build(&lights, &.{}, .identity, test_projection, lights_max);
    for (lights, 0..) |light, i| {
        const index = for (dynamic.lights.items, 0..) |gpu, j| {
            if (gpu.position[0] == light.position.x and gpu.position[2] == light.position.z) break j;
        } else continue;
        for (0..200) |_| {
            const offset = Vec3.normalized(.{ .x = random.float(f32) - 0.5, .y = random.float(f32) - 0.5, .z = random.float(f32) - 0.5 });
            const p = light.position.add(offset.scale(random.float(f32) * light.range));
            if (p.z <= 0.05) continue;
            const ndc_x = p.x * test_projection.scale_x / p.z;
            const ndc_y = p.y * test_projection.scale_y / p.z;
            if (@abs(ndc_x) > 1 or @abs(ndc_y) > 1) continue;
            testing.expect(clusterHolds(&dynamic, clusterOf(p, test_projection), @intCast(index))) catch |err| {
                std.debug.print("light {d} at {any} missing from the cluster of {any}\n", .{ i, light.position, p });
                return err;
            };
        }
    }
}

test "lights behind the camera or off screen are not drawn" {
    var dynamic: DynamicLights = try .init(testing.allocator);
    defer dynamic.deinit();
    const lights = [_]DrawList.Light{ pointLight(0, 0, -5, 2), pointLight(100, 0, 5, 2), pointLight(0, 0, 5, 2) };
    try dynamic.build(&lights, &.{}, .identity, test_projection, lights_max);
    try testing.expectEqual(1, dynamic.lights.items.len);
    try testing.expectEqual(5, dynamic.lights.items[0].position[2]);
}

test "over the cap, the lights nearest the camera are kept" {
    var dynamic: DynamicLights = try .init(testing.allocator);
    defer dynamic.deinit();
    const lights = [_]DrawList.Light{ pointLight(0, 0, 40, 1), pointLight(0, 0, 10, 1), pointLight(0, 0, 30, 1), pointLight(0, 0, 20, 1) };
    try dynamic.build(&lights, &.{}, .identity, test_projection, 2);
    try testing.expectEqual(2, dynamic.lights.items.len);
    try testing.expectEqual(10, dynamic.lights.items[0].position[2]);
    try testing.expectEqual(20, dynamic.lights.items[1].position[2]);
    try dynamic.build(&lights, &.{}, .identity, test_projection, 0);
    try testing.expectEqual(0, dynamic.lights.items.len);
    try testing.expectEqual(0, dynamic.indices.items.len);
}

test "a small light far ahead stays in the clusters around it" {
    var dynamic: DynamicLights = try .init(testing.allocator);
    defer dynamic.deinit();
    try dynamic.build(&.{pointLight(0, 0, 50, 1)}, &.{}, .identity, test_projection, lights_max);
    try testing.expect(clusterHolds(&dynamic, clusterOf(.{ .x = 0, .y = 0, .z = 50 }, test_projection), 0));
    try testing.expect(!clusterHolds(&dynamic, clusterOf(.{ .x = 0, .y = 0, .z = 10 }, test_projection), 0));
    try testing.expect(!clusterHolds(&dynamic, clusterOf(.{ .x = 40, .y = 0, .z = 50 }, test_projection), 0));
    try testing.expect(dynamic.indices.items.len < 20);
}

test "a spot light's cone maps onto the shader's falloff" {
    const light: DrawList.Light = .{
        .position = .zero,
        .intensity = std.math.pi,
        .range = 5,
        .spot = .{ .direction = .{ .x = 0, .y = -1, .z = 0 }, .cone_inner = 0.2, .cone_outer = 0.4 },
    };
    const gpu = gpuLight(light, .{});
    try testing.expectEqual([3]f32{ 1, 1, 1 }, gpu.color);
    const factor = struct {
        fn at(g: GpuLight, angle: f32) f32 {
            return std.math.clamp(@cos(angle) * g.spot_scale + g.spot_offset, 0, 1);
        }
    }.at;
    try testing.expectApproxEqAbs(1, factor(gpu, 0.1), 1e-5);
    try testing.expectApproxEqAbs(1, factor(gpu, 0.2), 1e-4);
    try testing.expectApproxEqAbs(0, factor(gpu, 0.4), 1e-4);
    try testing.expectEqual(1, factor(gpuLight(pointLight(0, 0, 0, 1), .{}), 2.5));
}

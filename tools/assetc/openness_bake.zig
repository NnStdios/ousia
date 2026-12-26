//! Finds from which sides each spot of a map can be reached from the open air,
//! for `core.openness_format`: one ray from every texel of the lightmap toward
//! each side. The rays of neighbouring texels go different ways within a side,
//! so that its edges are blurred once they are averaged, not drawn on the floor.

const std = @import("std");
const core = @import("core");
const Bvh = @import("Bvh.zig");
const RayScene = @import("RayScene.zig");
const lightmap_bake = @import("lightmap_bake.zig");
const lightmap_uv = @import("lightmap_uv.zig");
const format = core.map_format;
const openness_format = core.openness_format;
const Vec3 = core.math.Vec3;

pub const Error = std.mem.Allocator.Error || std.Thread.SpawnError || error{TooManyTriangles};

/// How far rays start off their surface, so they do not hit it, m.
const surface_offset = 0.01;
/// A spot from which more than this share of rays meets the back of a wall is inside it.
const inside_share_max = 0.1;
/// How many texels past a surface's edges take on what is at its edge, for
/// filtering. Must stay within `lighting.Settings.padding` of both neighbours.
const spread_steps = 2;
/// Texels a thread takes at a time.
const chunk = 256;

/// The file for the map of `rays`, whose lightmap UVs cover `atlas`, or null
/// when it has more surfaces than one can name. Allocated with `allocator`.
pub fn bake(allocator: std.mem.Allocator, rays: *const RayScene, atlas: lightmap_uv.Atlas) Error!?[]u8 {
    const map = rays.map;
    if (map.surfaces.len >= openness_format.no_surface) return null;
    const texel_count = @as(usize, atlas.width) * atlas.height;
    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, texel_count);
    defer covered.deinit(allocator);
    const samples = try lightmap_bake.rasterize(allocator, map, rays.triangles, rays.face_normals, atlas, &covered);
    defer allocator.free(samples);
    var shut: Shut = try .init(allocator, map);
    defer shut.deinit(allocator);

    const open = try allocator.alloc(u32, texel_count);
    defer allocator.free(open);
    @memset(open, 0);
    const surfaces = try allocator.alloc(u16, texel_count);
    defer allocator.free(surfaces);
    @memset(surfaces, openness_format.no_surface);
    const triangle_surfaces = try surfacesOfTriangles(allocator, map);
    defer allocator.free(triangle_surfaces);
    const inside = try allocator.alloc(bool, samples.len);
    defer allocator.free(inside);

    var job: Job = .{ .rays = rays, .shut = &shut, .samples = samples, .open = open, .inside = inside };
    try job.run();
    for (samples, inside) |sample, is_inside| {
        surfaces[sample.texel] = triangle_surfaces[sample.triangle];
        if (is_inside) covered.unset(sample.texel);
    }
    for (0..spread_steps) |_| try spread(allocator, open, surfaces, &covered, atlas);
    return try openness_format.encode(allocator, .{ .header = &.{.{ .width = atlas.width, .height = atlas.height }}, .open = open, .surfaces = surfaces });
}

fn surfacesOfTriangles(allocator: std.mem.Allocator, map: *const format.Map) std.mem.Allocator.Error![]u16 {
    const result = try allocator.alloc(u16, map.indices.len / 3);
    @memset(result, openness_format.no_surface);
    for (map.surfaces, 0..) |surface, i| @memset(result[surface.first_index / 3 ..][0 .. surface.index_count / 3], @intCast(i));
    return result;
}

/// The map's movers that stay where they are until something breaks or
/// presses them, such as a window.
const Shut = struct {
    vertices: std.ArrayList(Vec3) = .empty,
    triangles: std.ArrayList([3]u32) = .empty,
    bvh: ?Bvh = null,

    fn init(allocator: std.mem.Allocator, map: *const format.Map) Error!Shut {
        var shut: Shut = .{};
        errdefer shut.deinit(allocator);
        for (map.movers) |mover| {
            if (mover.kind == .door or mover.kind == .elevator) continue;
            const first: u32 = @intCast(shut.vertices.items.len);
            for (map.mover_collision_vertices[mover.first_collision_vertex..][0..mover.collision_vertex_count]) |vertex| {
                try shut.vertices.append(allocator, mover.start.position.add(mover.start.rotation.rotate(vertex)));
            }
            for (map.mover_collision_triangles[mover.first_collision_triangle..][0..mover.collision_triangle_count]) |triangle| {
                try shut.triangles.append(allocator, .{ first + triangle[0], first + triangle[1], first + triangle[2] });
            }
        }
        if (shut.triangles.items.len > 0) shut.bvh = try .init(allocator, shut.vertices.items, shut.triangles.items);
        return shut;
    }

    fn deinit(shut: *Shut, allocator: std.mem.Allocator) void {
        if (shut.bvh) |*bvh| bvh.deinit(allocator);
        shut.triangles.deinit(allocator);
        shut.vertices.deinit(allocator);
    }
};

/// Every texel, split across threads.
const Job = struct {
    rays: *const RayScene,
    shut: *const Shut,
    samples: []const lightmap_bake.Sample,
    /// Per texel; each thread writes only its samples'.
    open: []u32,
    /// Per sample, whether it lies inside a wall.
    inside: []bool,
    next: std.atomic.Value(usize) = .init(0),

    fn run(job: *Job) std.Thread.SpawnError!void {
        var threads: [256]std.Thread = undefined;
        const wanted = @min(std.Thread.getCpuCount() catch 1, threads.len) - 1;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        while (started < wanted) : (started += 1) threads[started] = try std.Thread.spawn(.{}, work, .{job});
        work(job);
    }

    fn work(job: *Job) void {
        while (true) {
            const first = job.next.fetchAdd(chunk, .monotonic);
            if (first >= job.samples.len) return;
            const end = @min(first + chunk, job.samples.len);
            for (job.samples[first..end], job.inside[first..end], first..) |sample, *inside, i| {
                var prng: std.Random.DefaultPrng = .init(i);
                job.open[sample.texel] = job.sidesOpenTo(sample, inside, prng.random());
            }
        }
    }

    fn sidesOpenTo(job: *const Job, sample: lightmap_bake.Sample, inside: *bool, random: std.Random) u32 {
        const origin = sample.position.add(sample.face_normal.scale(surface_offset));
        var open: u32 = 0;
        var looked: f32 = 0;
        var back_faces: f32 = 0;
        for (0..openness_format.side_count) |side| {
            const direction = openness_format.directionWithin(side, random.float(f32), random.float(f32));
            if (direction.dot(sample.face_normal) <= 0) continue;
            looked += 1;
            if (job.rays.trace(origin, direction, RayScene.far, random)) |hit| {
                if (hit.from_inside) back_faces += 1;
                continue;
            }
            if (job.shut.bvh) |*bvh| if (bvh.occluded(origin, direction, RayScene.far)) continue;
            open |= @as(u32, 1) << @intCast(side);
        }
        inside.* = back_faces > inside_share_max * looked;
        return open;
    }
};

/// Gives every texel beside a known one what is there, one texel outward.
fn spread(allocator: std.mem.Allocator, open: []u32, surfaces: []u16, known: *std.bit_set.Dynamic, atlas: lightmap_uv.Atlas) std.mem.Allocator.Error!void {
    var next = try known.clone(allocator);
    defer next.deinit(allocator);
    const width: usize = atlas.width;
    for (0..open.len) |texel| {
        if (known.isSet(texel)) continue;
        const x = texel % width;
        const neighbours = [_]?usize{
            if (x > 0) texel - 1 else null,
            if (x + 1 < width) texel + 1 else null,
            if (texel >= width) texel - width else null,
            if (texel + width < open.len) texel + width else null,
        };
        for (neighbours) |neighbour| {
            const from = neighbour orelse continue;
            if (!known.isSet(from)) continue;
            open[texel] = open[from];
            if (surfaces[texel] == openness_format.no_surface) surfaces[texel] = surfaces[from];
            next.set(texel);
            break;
        }
    }
    known.setUnion(next);
}

const testing = std.testing;

/// Appends a square 2 `half` wide round `middle`, facing up or down.
fn appendSquare(allocator: std.mem.Allocator, vertices: *std.ArrayList(format.Vertex), indices: *std.ArrayList(u32), middle: Vec3, half: f32, up: bool) !void {
    const first: u32 = @intCast(vertices.items.len);
    for ([_][2]f32{ .{ -half, -half }, .{ -half, half }, .{ half, half }, .{ half, -half } }) |at| {
        try vertices.append(allocator, .{ .position = middle.add(.{ .x = at[0], .y = 0, .z = at[1] }), .normal = .{ .x = 0, .y = if (up) 1 else -1, .z = 0 }, .uv = .zero });
    }
    const order: [6]u32 = if (up) .{ 0, 1, 2, 0, 2, 3 } else .{ 0, 2, 1, 0, 3, 2 };
    for (order) |corner| try indices.append(allocator, first + corner);
}

test "a floor is open to every side, less under a roof, from straight above least of all, and a shut window counts as a wall" {
    const allocator = testing.allocator;
    var vertices: std.ArrayList(format.Vertex) = .empty;
    defer vertices.deinit(allocator);
    var indices: std.ArrayList(u32) = .empty;
    defer indices.deinit(allocator);
    try appendSquare(allocator, &vertices, &indices, .zero, 2, true);
    try appendSquare(allocator, &vertices, &indices, .{ .x = 100, .y = 0, .z = 0 }, 2, true);
    try appendSquare(allocator, &vertices, &indices, .{ .x = 100, .y = 1, .z = 0 }, 3, false);
    var charted = try lightmap_uv.generate(allocator, .{ .vertices = vertices.items, .indices = indices.items }, .{ .texel_size = 0.5, .padding = 2 });
    defer charted.deinit(allocator);
    const surfaces = [_]format.Surface{ .{ .first_index = 0, .index_count = 6 }, .{ .first_index = 6, .index_count = 12 } };
    var map: format.Map = .{ .vertices = charted.vertices, .indices = charted.indices, .surfaces = &surfaces };

    var baked = try bakeTest(allocator, &map, charted.atlas);
    defer baked.deinit(allocator);
    var sides: [2]u32 = .{ 0, 0 };
    var texels: [2]u32 = .{ 0, 0 };
    var under_roof: u32 = 0;
    for (baked.open, baked.surfaces) |open, surface| {
        if (surface == openness_format.no_surface) continue;
        sides[surface] += @popCount(open);
        texels[surface] += 1;
        if (surface == 1) under_roof |= open & 1;
    }
    try testing.expectEqual(32 * texels[0], sides[0]);
    try testing.expect(sides[1] > 0 and sides[1] < 16 * texels[1]);
    try testing.expectEqual(0, under_roof);

    // A pane right over the first floor, which it would be open past.
    map.movers = &.{.{ .kind = .breakable, .start = .{ .position = .{ .x = 0, .y = 0.5, .z = 0 } }, .collision_vertex_count = 3, .collision_triangle_count = 1 }};
    map.mover_collision_vertices = &.{ .{ .x = -50, .y = 0, .z = -50 }, .{ .x = 50, .y = 0, .z = -50 }, .{ .x = 0, .y = 0, .z = 50 } };
    map.mover_collision_triangles = &.{.{ 0, 1, 2 }};
    var with_pane = try bakeTest(allocator, &map, charted.atlas);
    defer with_pane.deinit(allocator);
    for (with_pane.open, with_pane.surfaces) |open, surface| if (surface == 0) try testing.expectEqual(0, open & 1);
}

fn bakeTest(allocator: std.mem.Allocator, map: *const format.Map, atlas: lightmap_uv.Atlas) !openness_format.Openness {
    var rays: RayScene = try .init(allocator, map, &.{}, @splat(0));
    defer rays.deinit(allocator);
    const bytes = (try bake(allocator, &rays, atlas)).?;
    defer allocator.free(bytes);
    return openness_format.decode(allocator, bytes);
}

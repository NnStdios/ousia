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
/// A spot facing up with something less than this far over it, m, is taken as
/// covered by it, such as the ground under a floor or a box that stands on it.
/// It gets what is beside it, so that things lie as thick up to where that starts.
const buried_clearance = 0.25;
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
    var blockers: Blockers = try .init(allocator, rays);
    defer blockers.deinit(allocator);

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

    var job: Job = .{ .rays = rays, .blockers = &blockers, .samples = samples, .open = open, .inside = inside };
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

/// What keeps the open air out: what is solid in the map, and its movers
/// that stay where they are until something breaks or presses them, such as
/// a window. As what falls meets it, so that it lies where it is seen to land:
/// not what can be walked through, however it looks.
const Blockers = struct {
    vertices: std.ArrayList(Vec3) = .empty,
    triangles: std.ArrayList([3]u32) = .empty,
    /// Per triangle, the share of rays it stops: less than 1 for those with holes, such as fences, and 1 for glass.
    covers: std.ArrayList(f32) = .empty,
    bvh: ?Bvh = null,

    /// The back of one so near the start of a ray is of a simple shape round a finer one, m.
    const hull_slack = 0.1;
    /// How far past a triangle a ray that it let through goes on from, m.
    const past = 1e-4;

    fn init(allocator: std.mem.Allocator, rays: *const RayScene) Error!Blockers {
        const map = rays.map;
        const covers = try coversOfMaterials(allocator, rays);
        defer allocator.free(covers);
        var blockers: Blockers = .{};
        errdefer blockers.deinit(allocator);
        try blockers.vertices.appendSlice(allocator, map.collision_vertices);
        for (map.collision_triangles, 0..) |triangle, i| {
            const material = if (map.collision_materials.len == 0) format.none else map.collision_materials[i];
            // Invisible walls and the sky.
            if (material != format.none and map.materials[material].substance.sound.blocks_sound == 0) continue;
            try blockers.triangles.append(allocator, triangle);
            try blockers.covers.append(allocator, if (material == format.none) 1 else covers[material]);
        }
        for (map.movers) |mover| {
            if (mover.kind == .door or mover.kind == .elevator) continue;
            const first: u32 = @intCast(blockers.vertices.items.len);
            for (map.mover_collision_vertices[mover.first_collision_vertex..][0..mover.collision_vertex_count]) |vertex| {
                try blockers.vertices.append(allocator, mover.start.position.add(mover.start.rotation.rotate(vertex)));
            }
            for (map.mover_collision_triangles[mover.first_collision_triangle..][0..mover.collision_triangle_count]) |triangle| {
                try blockers.triangles.append(allocator, .{ first + triangle[0], first + triangle[1], first + triangle[2] });
                try blockers.covers.append(allocator, 1);
            }
        }
        if (blockers.triangles.items.len > 0) blockers.bvh = try .init(allocator, blockers.vertices.items, blockers.triangles.items);
        return blockers;
    }

    fn deinit(blockers: *Blockers, allocator: std.mem.Allocator) void {
        if (blockers.bvh) |*bvh| bvh.deinit(allocator);
        blockers.covers.deinit(allocator);
        blockers.triangles.deinit(allocator);
        blockers.vertices.deinit(allocator);
    }

    /// The caller owns the result.
    fn coversOfMaterials(allocator: std.mem.Allocator, rays: *const RayScene) std.mem.Allocator.Error![]f32 {
        const covers = try allocator.alloc(f32, rays.map.materials.len);
        @memset(covers, 1);
        for (rays.map.surfaces) |surface| if (surface.material != format.none and surface.index_count > 0 and rays.map.materials[surface.material].alpha_mode == .mask) {
            covers[surface.material] = rays.covers[surface.first_index / 3];
        };
        return covers;
    }

    fn stops(blockers: *const Blockers, origin: Vec3, direction: Vec3, random: std.Random) bool {
        const bvh = blockers.bvh orelse return false;
        var start: f32 = 0;
        while (bvh.intersect(origin.add(direction.scale(start)), direction, RayScene.far)) |hit| {
            start += hit.t + past;
            if (start < hull_slack and blockers.normalOf(hit.triangle).dot(direction) > 0) continue;
            const cover = blockers.covers.items[hit.triangle];
            if (cover == 1 or random.float(f32) < cover) return true;
        }
        return false;
    }

    fn normalOf(blockers: *const Blockers, number: u32) Vec3 {
        const triangle = blockers.triangles.items[number];
        const vertices = blockers.vertices.items;
        const a = vertices[triangle[0]];
        return vertices[triangle[1]].sub(a).cross(vertices[triangle[2]].sub(a));
    }
};

/// Every texel, split across threads.
const Job = struct {
    rays: *const RayScene,
    blockers: *const Blockers,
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
            if (job.rays.trace(origin, direction, RayScene.far, random)) |hit| if (hit.from_inside) {
                back_faces += 1;
                continue;
            };
            if (job.blockers.stops(origin, direction, random)) continue;
            open |= @as(u32, 1) << @intCast(side);
        }
        const is_buried = sample.face_normal.y > 0.5 and job.rays.solid.bvh.occluded(origin, .{ .x = 0, .y = 1, .z = 0 }, buried_clearance);
        inside.* = is_buried or back_faces > inside_share_max * looked;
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
    // The roof is solid; the floors need not be.
    const roof = [_]Vec3{ .{ .x = 97, .y = 1, .z = -3 }, .{ .x = 103, .y = 1, .z = -3 }, .{ .x = 103, .y = 1, .z = 3 }, .{ .x = 97, .y = 1, .z = 3 } };
    var map: format.Map = .{ .vertices = charted.vertices, .indices = charted.indices, .surfaces = &surfaces, .collision_vertices = &roof, .collision_triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } } };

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

    // What can be walked through lets all in, though it is there to see.
    map.collision_triangles = &.{};
    var past_net = try bakeTest(allocator, &map, charted.atlas);
    defer past_net.deinit(allocator);
    var open_past: u32 = std.math.maxInt(u32);
    for (past_net.open, past_net.surfaces) |open, surface| if (surface == 1 and open & 1 == 1) {
        open_past &= open;
    };
    try testing.expectEqual(std.math.maxInt(u32), open_past);
}

fn bakeTest(allocator: std.mem.Allocator, map: *const format.Map, atlas: lightmap_uv.Atlas) !openness_format.Openness {
    var rays: RayScene = try .init(allocator, map, &.{}, @splat(0));
    defer rays.deinit(allocator);
    const bytes = (try bake(allocator, &rays, atlas)).?;
    defer allocator.free(bytes);
    return openness_format.decode(allocator, bytes);
}

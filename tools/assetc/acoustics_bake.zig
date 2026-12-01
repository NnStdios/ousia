//! The map pipeline's sound stage: gives a converted map the baked reverb and
//! paths the game loads from `<map>/acoustics.ouac`. A map may skip it, and
//! another tool may write the same file.

const std = @import("std");
const core = @import("core");
const probes = @import("steam_audio_probes");
const Bvh = @import("Bvh.zig");
const sampling = @import("sampling.zig");

const format = core.acoustics_format;
const AcousticGeometry = core.AcousticGeometry;
const Map = core.map_format.Map;
const Vec3 = core.math.Vec3;

/// Whether a map gets baked sound.
pub const Mode = enum {
    bake,
    /// None, so it plays with occlusion alone.
    none,
};

/// A map's sound choices, from its scene's custom properties (see `doc/MAPS.md`).
pub const Settings = struct {
    mode: Mode = .bake,
    params: probes.Params = .{},
};

pub const Error = probes.Error || error{ TooManyTriangles, WriteFailed };

/// The file for `map`, whose collision and acoustic materials must be in place,
/// or null if it gets none. Slow. The caller owns the result.
pub fn bake(allocator: std.mem.Allocator, map: Map, settings: Settings, diagnostics: *std.Io.Writer) Error!?[]u8 {
    if (settings.mode == .none or map.collision_triangles.len == 0) return null;
    const geometry: *AcousticGeometry = try .create(allocator, map);
    defer geometry.destroy();
    var solids: Solids = try .init(allocator, map);
    defer solids.deinit(allocator);
    const context = try probes.createContext();
    defer probes.releaseContext(context);
    var params = settings.params;
    params.thread_count = @intCast(std.Thread.getCpuCount() catch 1);
    const filter: probes.ProbeFilter = .{ .ctx = &solids, .keep = Solids.isOpen };
    const data = try probes.bake(allocator, context, geometry, params, filter) orelse {
        try diagnostics.print("sound bake: no probe found a floor, so the map plays with occlusion alone\n", .{});
        return null;
    };
    defer allocator.free(data);
    return try format.encode(allocator, .{ .world_hash = geometry.worldHash() }, data);
}

/// Tells open air from the inside of walls, which Steam Audio's probe placement
/// cannot: below a thick floor it stands probes in the floor's own underside.
const Solids = struct {
    const ray_count = 32;
    /// Past this share of rays hitting back faces, a probe is inside something.
    const inside_share_max = 0.1;
    const ray_length = 1e4;

    bvh: Bvh,
    normals: []Vec3,
    directions: [ray_count]Vec3,

    fn init(allocator: std.mem.Allocator, map: Map) (std.mem.Allocator.Error || error{TooManyTriangles})!Solids {
        const normals = try allocator.alloc(Vec3, map.collision_triangles.len);
        errdefer allocator.free(normals);
        for (normals, map.collision_triangles) |*normal, triangle| {
            const a = map.collision_vertices[triangle[0]];
            const b = map.collision_vertices[triangle[1]];
            const c = map.collision_vertices[triangle[2]];
            normal.* = b.sub(a).cross(c.sub(a));
        }
        var solids: Solids = .{ .bvh = try .init(allocator, map.collision_vertices, map.collision_triangles), .normals = normals, .directions = undefined };
        var prng: std.Random.DefaultPrng = .init(1);
        for (&solids.directions) |*direction| direction.* = sampling.sphereDirection(prng.random());
        return solids;
    }

    fn deinit(solids: *Solids, allocator: std.mem.Allocator) void {
        solids.bvh.deinit(allocator);
        allocator.free(solids.normals);
    }

    fn isOpen(ctx: *const anyopaque, position: Vec3) bool {
        const solids: *const Solids = @ptrCast(@alignCast(ctx));
        var back_faces: u32 = 0;
        for (solids.directions) |direction| {
            const hit = solids.bvh.intersect(position, direction, ray_length) orelse continue;
            if (direction.dot(solids.normals[hit.triangle]) > 0) back_faces += 1;
        }
        return @as(f32, @floatFromInt(back_faces)) <= inside_share_max * ray_count;
    }
};

const testing = std.testing;

const box_vertices = [_]Vec3{
    .{ .x = -2, .y = 0, .z = -2 }, .{ .x = 2, .y = 0, .z = -2 }, .{ .x = 2, .y = 0, .z = 2 }, .{ .x = -2, .y = 0, .z = 2 },
    .{ .x = -2, .y = 3, .z = -2 }, .{ .x = 2, .y = 3, .z = -2 }, .{ .x = 2, .y = 3, .z = 2 }, .{ .x = -2, .y = 3, .z = 2 },
};

/// The faces of `box_vertices`, wound as `Solids` reads a normal, pointing out
/// of a solid box, or into it to make a room.
fn boxTriangles(comptime inward: bool) [12][3]u32 {
    const faces = [_][4]u32{ .{ 0, 1, 2, 3 }, .{ 7, 6, 5, 4 }, .{ 4, 5, 1, 0 }, .{ 6, 7, 3, 2 }, .{ 5, 6, 2, 1 }, .{ 7, 4, 0, 3 } };
    var triangles: [12][3]u32 = undefined;
    for (faces, 0..) |face, i| {
        const first: [3]u32 = .{ face[0], face[1], face[2] };
        const second: [3]u32 = .{ face[0], face[2], face[3] };
        triangles[i * 2] = if (inward) .{ first[0], first[2], first[1] } else first;
        triangles[i * 2 + 1] = if (inward) .{ second[0], second[2], second[1] } else second;
    }
    return triangles;
}

test "a point inside a solid is not open, and one outside it is" {
    const triangles = comptime boxTriangles(false);
    const map: Map = .{ .collision_vertices = &box_vertices, .collision_triangles = &triangles };
    var solids: Solids = try .init(testing.allocator, map);
    defer solids.deinit(testing.allocator);
    try testing.expect(!Solids.isOpen(&solids, .{ .x = 0, .y = 1.5, .z = 0 }));
    try testing.expect(Solids.isOpen(&solids, .{ .x = 0, .y = 5, .z = 0 }));
}

test "a room bakes into a file the game can read, unless the map says none" {
    const triangles = comptime boxTriangles(true);
    const map: Map = .{ .collision_vertices = &box_vertices, .collision_triangles = &triangles };
    var fast: Settings = .{};
    fast.params.probe_spacing = 1.5;
    fast.params.rays = 256;
    fast.params.diffuse_samples = 32;
    fast.params.bounces = 4;
    fast.params.simulated_seconds = 0.5;
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();

    const bytes = (try bake(testing.allocator, map, fast, &diagnostics.writer)).?;
    defer testing.allocator.free(bytes);
    var acoustics = try format.decode(testing.allocator, bytes);
    defer acoustics.deinit(testing.allocator);
    try testing.expect(acoustics.data.len > 0);
    const geometry: *AcousticGeometry = try .create(testing.allocator, map);
    defer geometry.destroy();
    try testing.expectEqual(geometry.worldHash(), acoustics.header[0].world_hash);

    fast.mode = .none;
    try testing.expectEqual(null, try bake(testing.allocator, map, fast, &diagnostics.writer));
}

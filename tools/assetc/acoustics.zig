//! The map's acoustic stage: finds each material's definition by the name its
//! `acoustic` property gives, and measures how thick every wall is. See
//! `doc/MAPS.md`. Another tool can write the same data into a map.

const std = @import("std");
const core = @import("core");
const Bvh = @import("Bvh.zig");
const gltf = @import("gltf.zig");
const format = core.map_format;
const Acoustic = core.material_format.Acoustic;
const Vec3 = core.math.Vec3;

pub const Error = gltf.Error || error{TooManyTriangles};

/// Bumped when a definition's fields change meaning; others are refused.
const definition_version = 1;
const definition_bytes_max = 64 * 1024;
/// Where a map's own definitions sit, relative to its folder.
const folder_name = "materials";
const default_name = "generic";
/// Back from a triangle before tracing into its solid, so a ray cannot miss
/// the far side of a thin wall, or hit the triangle it started on, m.
const ray_offset = 1e-3;
/// Farther than this is no wall, m.
const thickness_max = 64;

/// What a definition file holds. Left-out fields keep `Acoustic`'s defaults.
const Definition = struct {
    version: u32,
    absorption: [3]f32 = (Acoustic{}).absorption,
    scattering: f32 = (Acoustic{}).scattering,
    transmission: [3]f32 = (Acoustic{}).transmission,
    reference_thickness_m: f32 = (Acoustic{}).reference_thickness,
    blocks_sound: bool = true,
};

/// Shipped with the tool, in the format anyone can write. A map's own file of
/// the same name replaces one.
const built_in = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "generic", .text = @embedFile("materials/generic.json") },
    .{ .name = "brick", .text = @embedFile("materials/brick.json") },
    .{ .name = "concrete", .text = @embedFile("materials/concrete.json") },
    .{ .name = "ceramic", .text = @embedFile("materials/ceramic.json") },
    .{ .name = "gravel", .text = @embedFile("materials/gravel.json") },
    .{ .name = "carpet", .text = @embedFile("materials/carpet.json") },
    .{ .name = "glass", .text = @embedFile("materials/glass.json") },
    .{ .name = "plaster", .text = @embedFile("materials/plaster.json") },
    .{ .name = "wood", .text = @embedFile("materials/wood.json") },
    .{ .name = "metal", .text = @embedFile("materials/metal.json") },
    .{ .name = "rock", .text = @embedFile("materials/rock.json") },
    .{ .name = "none", .text = @embedFile("materials/none.json") },
};

/// Fills in `map`'s acoustic materials and wall thicknesses. Returns the files
/// read, relative to `map_folder`. Everything new lives in `allocator`, an arena.
pub fn apply(allocator: std.mem.Allocator, io: std.Io, map: *format.Map, map_folder: []const u8, diagnostics: *std.Io.Writer) Error![]const []const u8 {
    var inputs: std.ArrayList([]const u8) = .empty;
    const materials = try allocator.dupe(format.Material, map.materials);
    for (materials) |*material| {
        const name_str = material.acoustic.name;
        const name = map.string(name_str);
        const chosen = if (name.len == 0) default_name else name;
        const found = try findDefinition(allocator, io, map_folder, chosen, diagnostics);
        if (found.path) |path| try inputs.append(allocator, path);
        material.acoustic = try parse(allocator, chosen, found.text, diagnostics);
        material.acoustic.name = name_str;
    }
    map.materials = materials;
    map.collision_thickness = try thicknesses(allocator, map.collision_vertices, map.collision_triangles);
    const mover_thickness = try allocator.alloc(f32, map.mover_collision_triangles.len);
    for (map.movers) |mover| {
        const vertices = map.mover_collision_vertices[mover.first_collision_vertex..][0..mover.collision_vertex_count];
        const triangles = map.mover_collision_triangles[mover.first_collision_triangle..][0..mover.collision_triangle_count];
        @memcpy(mover_thickness[mover.first_collision_triangle..][0..triangles.len], try thicknesses(allocator, vertices, triangles));
    }
    map.mover_collision_thickness = mover_thickness;
    return inputs.items;
}

const Found = struct {
    text: []const u8,
    /// Relative to the map's folder; null for a built-in.
    path: ?[]const u8,
};

fn findDefinition(allocator: std.mem.Allocator, io: std.Io, map_folder: []const u8, name: []const u8, diagnostics: *std.Io.Writer) Error!Found {
    if (!validName(name)) return gltf.fail(diagnostics, "acoustic material '{s}': names use only letters, digits, '_', and '-'", .{name});
    const relative = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ folder_name, name });
    const path = try std.fs.path.join(allocator, &.{ map_folder, relative });
    if (std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(definition_bytes_max))) |text| {
        return .{ .text = text, .path = relative };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {},
        else => return gltf.fail(diagnostics, "acoustic material '{s}': cannot read {s}: {t}", .{ name, path, err }),
    }
    for (built_in) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return .{ .text = entry.text, .path = null };
    }
    return gltf.fail(diagnostics, "acoustic material '{s}': neither {s} nor a built-in one exists", .{ name, path });
}

fn validName(name: []const u8) bool {
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

/// `text` as an `Acoustic`, with no name yet.
fn parse(allocator: std.mem.Allocator, name: []const u8, text: []const u8, diagnostics: *std.Io.Writer) Error!Acoustic {
    const parsed = std.json.parseFromSlice(Definition, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return gltf.fail(diagnostics, "acoustic material '{s}': {t}", .{ name, err }),
    };
    defer parsed.deinit();
    const definition = parsed.value;
    if (definition.version != definition_version) return gltf.fail(diagnostics, "acoustic material '{s}': version {d} is not {d}", .{ name, definition.version, definition_version });
    for (definition.absorption ++ definition.transmission ++ [_]f32{definition.scattering}) |value| {
        if (!(value >= 0 and value <= 1)) return gltf.fail(diagnostics, "acoustic material '{s}': fractions must be 0 to 1", .{name});
    }
    if (!(definition.reference_thickness_m > 0)) return gltf.fail(diagnostics, "acoustic material '{s}': reference_thickness_m must be above 0", .{name});
    return .{
        .absorption = definition.absorption,
        .scattering = definition.scattering,
        .transmission = definition.transmission,
        .reference_thickness = definition.reference_thickness_m,
        .blocks_sound = @intFromBool(definition.blocks_sound),
    };
}

/// Per triangle, how far it is through the solid behind it, m, or 0 when
/// nothing lies behind it: an open mesh. Measured from each triangle's centre.
fn thicknesses(allocator: std.mem.Allocator, vertices: []const Vec3, triangles: []const [3]u32) Error![]f32 {
    const result = try allocator.alloc(f32, triangles.len);
    if (triangles.len == 0) return result;
    var bvh: Bvh = try .init(allocator, vertices, triangles);
    defer bvh.deinit(allocator);
    for (result, triangles) |*thickness, triangle| {
        const a = vertices[triangle[0]];
        const b = vertices[triangle[1]];
        const c = vertices[triangle[2]];
        const inwards = c.sub(a).cross(b.sub(a)).normalized();
        thickness.* = 0;
        if (inwards.lengthSq() == 0) continue;
        const centre = a.add(b).add(c).scale(1.0 / 3.0);
        const hit = bvh.intersect(centre.add(inwards.scale(ray_offset)), inwards, thickness_max) orelse continue;
        thickness.* = hit.t + ray_offset;
    }
    return result;
}

const testing = std.testing;

fn parseTest(text: []const u8, diagnostics: *std.Io.Writer.Allocating) !Acoustic {
    return parse(testing.allocator, "test", text, &diagnostics.writer);
}

test "every built-in definition parses" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    for (built_in) |entry| _ = try parseTest(entry.text, &diagnostics);
}

test "a definition may leave out what it does not care about" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    const acoustic = try parseTest("{\"version\":1,\"transmission\":[0.5,0.25,0.125]}", &diagnostics);
    try testing.expectEqual(0.25, acoustic.transmission[1]);
    try testing.expectEqual((Acoustic{}).absorption, acoustic.absorption);
    try testing.expectEqual(1, acoustic.blocks_sound);
}

test "bad definitions are refused" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    for ([_][]const u8{
        "not json",
        "{}",
        "{\"version\":2}",
        "{\"version\":1,\"misspelt\":1}",
        "{\"version\":1,\"scattering\":1.5}",
        "{\"version\":1,\"transmission\":[0,0,-1]}",
        "{\"version\":1,\"reference_thickness_m\":0}",
    }) |text| try testing.expectError(error.InvalidGltf, parseTest(text, &diagnostics));
}

test "a name that could leave the folder is refused" {
    try testing.expect(validName("oak_2-old"));
    try testing.expect(!validName("../secret"));
    try testing.expect(!validName("a/b"));
}

test "a map's own definition wins over a built-in, and the file is reported as read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, folder_name);
    try tmp.dir.writeFile(io, .{ .sub_path = folder_name ++ "/wood.json", .data = "{\"version\":1,\"scattering\":0.5}" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    const folder = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var map: format.Map = .{
        .strings = "woodmetal",
        .materials = &.{ .{ .acoustic = .{ .name = .{ .offset = 0, .len = 4 } } }, .{ .acoustic = .{ .name = .{ .offset = 4, .len = 5 } } }, .{} },
    };
    const inputs = try apply(arena.allocator(), io, &map, folder, &diagnostics.writer);
    try testing.expectEqual(1, inputs.len);
    try testing.expectEqualStrings("materials/wood.json", inputs[0]);
    try testing.expectEqual(0.5, map.materials[0].acoustic.scattering);
    try testing.expectEqualStrings("wood", map.string(map.materials[0].acoustic.name));
    try testing.expectEqual(0.2, map.materials[1].acoustic.absorption[0]);
    try testing.expectEqual((Acoustic{}).transmission, map.materials[2].acoustic.transmission);
}

test "an unknown material names itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map: format.Map = .{ .strings = "concret", .materials = &.{.{ .acoustic = .{ .name = .{ .offset = 0, .len = 7 } } }} };
    try testing.expectError(error.InvalidGltf, apply(arena.allocator(), testing.io, &map, ".", &diagnostics.writer));
    try testing.expect(std.mem.indexOf(u8, diagnostics.written(), "concret") != null);
}

/// A box of `depth` along X, wound to face out in our left-handed world.
const box_vertices = [_]Vec3{
    .{ .x = 0, .y = 0, .z = 0 }, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 1, .y = 1, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 },
    .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 1 }, .{ .x = 1, .y = 1, .z = 1 }, .{ .x = 0, .y = 1, .z = 1 },
};

test "a triangle's thickness is the distance to the far side of its solid" {
    const depth = 0.25;
    var vertices = box_vertices;
    for (vertices[4..]) |*vertex| vertex.z = depth;
    const triangles = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 }, .{ 4, 5, 6 }, .{ 4, 6, 7 } };
    const thickness = try thicknesses(testing.allocator, &vertices, &triangles);
    defer testing.allocator.free(thickness);
    for (thickness) |value| try testing.expectApproxEqAbs(depth, value, 1e-4);
}

test "an open mesh has no thickness" {
    const triangles = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 } };
    const thickness = try thicknesses(testing.allocator, &box_vertices, &triangles);
    defer testing.allocator.free(thickness);
    for (thickness) |value| try testing.expectEqual(0, value);
}

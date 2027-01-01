//! The packed map format the game loads: a render mesh, a separate
//! collision mesh, entities, lights, lightmap references, light probes
//! for what moves through the map, reflection probes, movers, and how its
//! sky lights it, already in
//! our left-handed world frame. The layout is `packed_sections`'s, one
//! section per `Map` field; references between sections are indices, so
//! the data is pointer-free, and `decode` checks every one.

const std = @import("std");
const math = @import("math.zig");
const material_format = @import("material_format.zig");
const packed_sections = @import("packed_sections.zig");
const Vec2 = math.Vec2;
const Vec3 = math.Vec3;
const Quat = math.Quat;
const Pose = math.Pose;

/// The first four bytes of every packed map.
pub const magic = "OUMP".*;

/// Bumped whenever the layout changes; `decode` refuses any other version.
pub const version: u16 = 20;

/// File extension of packed maps.
pub const extension = ".oumap";

/// Marks an optional index (material, lightmap) as absent.
pub const none = packed_sections.none;

/// A byte range of `Map.strings`.
pub const Str = packed_sections.Str;

pub const Vertex = extern struct {
    position: Vec3,
    /// Unit length, pointing out of the surface.
    normal: Vec3,
    uv: Vec2,
    /// Where the vertex falls on its surface's lightmap, 0 to 1.
    lightmap_uv: Vec2 = .{ .x = 0, .y = 0 },
    /// xyz is unit length along the surface, toward +U; the bitangent is
    /// `cross(normal, xyz) * w`, up the image.
    tangent: [4]f32 = .{ 1, 0, 0, 1 },
    /// sRGB-encoded RGBA bytes, multiplied with the material's colour.
    color: [4]u8 = @splat(255),
};

/// Triangles drawn with one material and lightmap: `Map.indices[first_index..][0..index_count]`,
/// each an index into `Map.vertices`. Front faces wind with `(b - a) x (c - a)` facing out.
pub const Surface = extern struct {
    first_index: u32,
    index_count: u32,
    material: u32 = none,
    lightmap: u32 = none,
};

pub const Material = material_format.Material;

/// A baked lightmap image, by path, with how its texels answer the sky
/// when the sky is not `SkyLight.baked`.
pub const Lightmap = extern struct {
    /// The light from the map's own lights (and unless the sky is
    /// `SkyLight.live`, from the sky): linear RGB, as a white surface gives it off.
    texture: Str,
    /// Per texel, the share of the sky it sees (linear RGB, bounces
    /// included); empty when the sky is only baked into `texture`.
    sky_color: Str = .empty,
    /// Per texel, its mean direction to the sky it sees, stored linear as
    /// 0.5 + 0.5 * xyz; empty when `sky_color` is.
    sky_direction: Str = .empty,
    /// Per texel, what of the light in `texture` is from lamps and not a sun's or the sky's, likewise: all of it that
    /// clouds leave. Empty when `sky_color` is.
    lamps: Str = .empty,
};

/// Something placed in the map; what it does is up to its class.
pub const Entity = extern struct {
    /// What kind of thing it is, e.g. "player_spawn".
    class: Str,
    position: Vec3,
    rotation: Quat = .{ .x = 0, .y = 0, .z = 0, .w = 1 },
    /// Its custom properties as a JSON object, empty when it has none.
    properties: Str = .empty,
};

/// What sets a mover going.
pub const MoverKind = enum(u32) {
    /// A player's use goes there, and it comes back after `wait_seconds`.
    door,
    /// A player's use takes it to its other end, where it stays.
    elevator,
    /// Goes back and forth from the start, waiting `wait_seconds` at each end.
    platform,
    /// Stays put until broken.
    breakable,
};

/// What a mover does when a player stops it moving.
pub const MoverBlocked = enum(u32) { reverse, stop };

/// A piece of the map that moves. Its mesh is in its own space, whose origin
/// is at `start` when at rest: `Map.mover_vertices` and `mover_indices` to
/// draw, `mover_collision_vertices` and `mover_collision_triangles` to hit.
/// Each mover's indices count from its own first vertex.
pub const Mover = extern struct {
    kind: MoverKind,
    blocked: MoverBlocked = .reverse,
    /// Its object's name in the map, for scripts.
    name: Str = .empty,
    /// Its custom properties as a JSON object, empty when it has none.
    properties: Str = .empty,
    start: Pose = .{},
    end: Pose = .{},
    /// Farthest any part of its collision mesh is from its origin, m.
    reach: f32 = 0,
    /// Time from one end to the other, s. Positive.
    travel_seconds: f32 = 1,
    /// Time waited at the far end, s; negative stays there.
    wait_seconds: f32 = 0,
    first_vertex: u32 = 0,
    vertex_count: u32 = 0,
    first_index: u32 = 0,
    index_count: u32 = 0,
    /// Its materials: `Map.mover_surfaces`, whose `first_index` counts from this mover's own.
    first_surface: u32 = 0,
    surface_count: u32 = 0,
    first_collision_vertex: u32 = 0,
    collision_vertex_count: u32 = 0,
    first_collision_triangle: u32 = 0,
    collision_triangle_count: u32 = 0,
};

pub const LightKind = enum(u32) { point, spot, directional };

/// When a light's light is worked out.
pub const LightMode = enum(u32) {
    /// Into the lightmap, with shadows and bounces, when the map is converted.
    baked,
    /// Live each frame by the game, without shadows; point and spot lights only.
    dynamic,
};

pub const Light = extern struct {
    kind: LightKind,
    mode: LightMode = .baked,
    position: Vec3 = .{ .x = 0, .y = 0, .z = 0 },
    /// Unit length, the way a spot or directional light shines.
    direction: Vec3 = .{ .x = 0, .y = -1, .z = 0 },
    /// Linear RGB.
    color: [3]f32 = @splat(1),
    /// Multiplier on `color`: for point and spot lights, radiant intensity
    /// in W/sr; for directional lights, irradiance in W/m^2 (as Cycles lights).
    intensity: f32 = 1,
    /// Distance at which a point or spot light fades out, m; 0 for never.
    range: f32 = 0,
    /// Half-angles of a spot light's full-brightness and outer cones, radians.
    cone_inner: f32 = 0,
    cone_outer: f32 = 0.7854,
};

/// A regular grid of light probes over the map, lighting what moves
/// through it (players, models). Probe `(x, y, z)` sits at
/// `origin + (x, y, z) * spacing` and is `Map.probes[(z * counts[1] + y) * counts[0] + x]`.
pub const ProbeGrid = extern struct {
    origin: Vec3,
    /// Distance between neighbouring probes along each axis, m.
    spacing: f32,
    counts: [3]u32,

    /// How many probes the grid holds.
    pub fn count(grid: ProbeGrid) u64 {
        return @as(u64, grid.counts[0]) * grid.counts[1] * grid.counts[2];
    }
};

/// Where a probe ended up.
pub const ProbePlace = enum(u16) {
    open,
    /// Inside geometry, so it saw no real light; its light is copied from
    /// open neighbours, and models use it only when no open probe is near.
    inside_geometry,
};

/// The light around one point of the `ProbeGrid`, as an ambient cube.
pub const Probe = extern struct {
    /// Per direction (+X, -X, +Y, -Y, +Z, -Z), the light a white surface
    /// facing that way there would give off: linear RGB, like the lightmap.
    light: [6][3]f16,
    /// Per direction, how a white surface facing that way answers a live
    /// sky (see `Lightmap.sky_color`): the share of the sky it sees, and
    /// its mean direction to it, unit length or shorter. Zero for a baked sky.
    sky_color: [6][3]f16 = @splat(@splat(0)),
    sky_direction: [6][3]f16 = @splat(@splat(0)),
    /// The share of `light` that is from lamps and not a sun's or the sky's.
    lamps: [6]f16 = @splat(1),
    place: ProbePlace = .open,
};

/// How the sky lights a map.
pub const SkyLight = enum(u32) {
    /// Baked into the lightmap and probes as a constant colour: the
    /// cheapest, but the map does not follow a changing sky.
    baked,
    /// The lightmap and probes store how each spot answers the sky, so the
    /// map follows the sky live as the game changes it.
    live,
    /// Baked into the lightmap and probes along with the sun's, as other
    /// tools' lightmaps have it, but how each spot answers the sky is stored
    /// too: clouds that hide the sky it was baked under can take its place.
    replaceable,
};

/// The map's sky as its author set it, for the game to start from; the
/// sun is the map's directional light, if it has one.
pub const Sky = extern struct {
    light: SkyLight = .live,
    /// Multiplies the atmosphere's haze: 1 is a clear day, more is hazier.
    haze: f32 = 1,
    /// Linear RGB of the ground below the horizon.
    ground_albedo: [3]f32 = @splat(0.3),
};

/// A point whose surroundings are captured into a cubemap, which surfaces
/// inside `box_min..box_max` reflect. The box is the room around it, so
/// reflections are projected onto its walls; `position` lies inside it.
pub const ReflectionProbe = extern struct {
    position: Vec3,
    box_min: Vec3,
    box_max: Vec3,
    /// How far inside the box its reflection fades in, m; neighbouring
    /// probes blend across it.
    blend_distance: f32,
};

/// A whole map. Slices are owned by whoever built it; a decoded one by
/// the allocator passed to `decode`, freed with `deinit`.
pub const Map = struct {
    strings: []const u8 = &.{},
    vertices: []const Vertex = &.{},
    indices: []const u32 = &.{},
    surfaces: []const Surface = &.{},
    materials: []const Material = &.{},
    /// What its materials are made of; see `material_format.Set`.
    textures: []const material_format.Texture = &.{},
    transmissions: []const material_format.Transmission = &.{},
    subsurfaces: []const material_format.Subsurface = &.{},
    fuzzes: []const material_format.Fuzz = &.{},
    coats: []const material_format.Coat = &.{},
    thin_films: []const material_format.ThinFilm = &.{},
    lightmaps: []const Lightmap = &.{},
    collision_vertices: []const Vec3 = &.{},
    /// Each an index into `collision_vertices`, wound like `Surface` triangles.
    collision_triangles: []const [3]u32 = &.{},
    /// What each of `collision_triangles` is made of, as an index into
    /// `materials` or `none`; empty when none of them say.
    collision_materials: []const u32 = &.{},
    /// How far each of `collision_triangles` is through its solid, m, with 0
    /// when it has no far side; empty when unmeasured.
    collision_thickness: []const f32 = &.{},
    /// What stops only players, apart from `collision_vertices`.
    player_collision_vertices: []const Vec3 = &.{},
    /// Like `collision_triangles`, into `player_collision_vertices`.
    player_collision_triangles: []const [3]u32 = &.{},
    entities: []const Entity = &.{},
    lights: []const Light = &.{},
    /// None, or one grid for `probes`.
    probe_grids: []const ProbeGrid = &.{},
    probes: []const Probe = &.{},
    reflection_probes: []const ReflectionProbe = &.{},
    /// None, or the map's one sky.
    skies: []const Sky = &.{},
    movers: []const Mover = &.{},
    mover_vertices: []const Vertex = &.{},
    mover_indices: []const u32 = &.{},
    mover_surfaces: []const Surface = &.{},
    mover_collision_vertices: []const Vec3 = &.{},
    mover_collision_triangles: []const [3]u32 = &.{},
    /// Like `collision_thickness`, for `mover_collision_triangles`.
    mover_collision_thickness: []const f32 = &.{},

    /// Frees every slice; only for maps whose slices all came from `allocator`.
    pub fn deinit(map: *Map, allocator: std.mem.Allocator) void {
        Packed.free(allocator, map);
    }

    /// The bytes of `str`; `str` must be in range (true of decoded maps).
    pub fn string(map: Map, str: Str) []const u8 {
        return map.strings[str.offset..][0..str.len];
    }
};

pub const DecodeError = packed_sections.DecodeError;

const Packed = packed_sections.Format(Map, magic, version);
const inRange = packed_sections.inRange;
const optionalInRange = packed_sections.optionalInRange;

/// Serialises `map`, which must pass `validate`. The caller owns the result.
pub fn encode(allocator: std.mem.Allocator, map: Map) error{OutOfMemory}![]u8 {
    std.debug.assert(validate(map));
    return Packed.encode(allocator, map);
}

/// Parses and checks a packed map. Every slice of the result is
/// allocated with `allocator`; free them with `Map.deinit`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Map {
    var map = try Packed.decode(allocator, bytes);
    errdefer map.deinit(allocator);
    if (!validate(map)) return error.InvalidData;
    return map;
}

/// Whether every index and range in `map` stays inside its section.
pub fn validate(map: Map) bool {
    for (map.indices) |index| if (index >= map.vertices.len) return false;
    for (map.surfaces) |surface| {
        if (!inRange(surface.first_index, surface.index_count, map.indices.len)) return false;
        if (surface.index_count % 3 != 0) return false;
        if (!optionalInRange(surface.material, map.materials.len)) return false;
        if (!optionalInRange(surface.lightmap, map.lightmaps.len)) return false;
    }
    if (!material_format.Set.of(map).valid()) return false;
    for (map.lightmaps) |lightmap| {
        if (!strInRange(map, lightmap.texture) or !strInRange(map, lightmap.sky_color) or !strInRange(map, lightmap.sky_direction) or !strInRange(map, lightmap.lamps)) return false;
        if ((lightmap.sky_color.len == 0) != (lightmap.sky_direction.len == 0) or (lightmap.sky_color.len == 0) != (lightmap.lamps.len == 0)) return false;
    }
    if (map.skies.len > 1) return false;
    for (map.skies) |sky| if (std.enums.tagName(SkyLight, sky.light) == null or !(sky.haze >= 0)) return false;
    for (map.collision_triangles) |triangle| {
        for (triangle) |index| if (index >= map.collision_vertices.len) return false;
    }
    for (map.player_collision_triangles) |triangle| {
        for (triangle) |index| if (index >= map.player_collision_vertices.len) return false;
    }
    if (map.collision_materials.len != 0 and map.collision_materials.len != map.collision_triangles.len) return false;
    for (map.collision_materials) |material| if (!optionalInRange(material, map.materials.len)) return false;
    if (map.collision_thickness.len != 0 and map.collision_thickness.len != map.collision_triangles.len) return false;
    if (map.mover_collision_thickness.len != 0 and map.mover_collision_thickness.len != map.mover_collision_triangles.len) return false;
    for (map.entities) |entity| {
        if (!strInRange(map, entity.class) or !strInRange(map, entity.properties)) return false;
    }
    for (map.lights) |light| if (light.mode == .dynamic and light.kind == .directional) return false;
    if (map.movers.len > std.math.maxInt(u16)) return false;
    for (map.movers) |mover| if (!validMover(map, mover)) return false;
    for (map.reflection_probes) |probe| if (!validReflectionProbe(probe)) return false;
    return validProbes(map);
}

fn validReflectionProbe(probe: ReflectionProbe) bool {
    if (!(probe.blend_distance >= 0) or !std.math.isFinite(probe.blend_distance)) return false;
    for ([_]f32{ probe.position.x, probe.position.y, probe.position.z }, [_]f32{ probe.box_min.x, probe.box_min.y, probe.box_min.z }, [_]f32{ probe.box_max.x, probe.box_max.y, probe.box_max.z }) |p, low, high| {
        if (!std.math.isFinite(low) or !std.math.isFinite(high)) return false;
        if (!(low <= p and p <= high)) return false;
    }
    return true;
}

fn validMover(map: Map, mover: Mover) bool {
    if (!strInRange(map, mover.name) or !strInRange(map, mover.properties) or !(mover.travel_seconds > 0)) return false;
    if (std.enums.tagName(MoverKind, mover.kind) == null or std.enums.tagName(MoverBlocked, mover.blocked) == null) return false;
    if (!inRange(mover.first_vertex, mover.vertex_count, map.mover_vertices.len)) return false;
    if (!inRange(mover.first_index, mover.index_count, map.mover_indices.len)) return false;
    if (!inRange(mover.first_surface, mover.surface_count, map.mover_surfaces.len)) return false;
    for (map.mover_surfaces[mover.first_surface..][0..mover.surface_count]) |surface| {
        if (surface.index_count % 3 != 0 or surface.lightmap != none) return false;
        if (!inRange(surface.first_index, surface.index_count, mover.index_count)) return false;
        if (!optionalInRange(surface.material, map.materials.len)) return false;
    }
    if (!inRange(mover.first_collision_vertex, mover.collision_vertex_count, map.mover_collision_vertices.len)) return false;
    if (!inRange(mover.first_collision_triangle, mover.collision_triangle_count, map.mover_collision_triangles.len)) return false;
    for (map.mover_indices[mover.first_index..][0..mover.index_count]) |index| {
        if (index >= mover.vertex_count) return false;
    }
    for (map.mover_collision_triangles[mover.first_collision_triangle..][0..mover.collision_triangle_count]) |triangle| {
        for (triangle) |index| if (index >= mover.collision_vertex_count) return false;
    }
    return true;
}

fn validProbes(map: Map) bool {
    if (map.probe_grids.len == 0) return map.probes.len == 0;
    if (map.probe_grids.len > 1) return false;
    const grid = map.probe_grids[0];
    if (!(grid.spacing > 0) or !std.math.isFinite(grid.spacing)) return false;
    return grid.count() == map.probes.len;
}

fn strInRange(map: Map, str: Str) bool {
    return inRange(str.offset, str.len, map.strings.len);
}

const testing = std.testing;

/// A lit, textured floor quad with a lightmap, a box-shaped collision
/// floor, a spawn with properties, and a spot light: something in every section.
const sample: Map = .{
    .strings = "floorfloor.pngfloor_lm.pngplayer_spawn{\"team\":\"red\"}",
    .vertices = &.{
        .{ .position = .{ .x = -1, .y = 0, .z = -1 }, .normal = .{ .x = 0, .y = 1, .z = 0 }, .uv = .{ .x = 0, .y = 0 } },
        .{ .position = .{ .x = 1, .y = 0, .z = -1 }, .normal = .{ .x = 0, .y = 1, .z = 0 }, .uv = .{ .x = 1, .y = 0 }, .lightmap_uv = .{ .x = 1, .y = 0 } },
        .{ .position = .{ .x = 1, .y = 0, .z = 1 }, .normal = .{ .x = 0, .y = 1, .z = 0 }, .uv = .{ .x = 1, .y = 1 }, .lightmap_uv = .{ .x = 1, .y = 1 } },
        .{ .position = .{ .x = -1, .y = 0, .z = 1 }, .normal = .{ .x = 0, .y = 1, .z = 0 }, .uv = .{ .x = 0, .y = 1 }, .color = .{ 200, 100, 50, 255 } },
    },
    .indices = &.{ 0, 2, 1, 0, 3, 2 },
    .surfaces = &.{.{ .first_index = 0, .index_count = 6, .material = 0, .lightmap = 0 }},
    .materials = &.{.{ .name = .{ .offset = 0, .len = 5 }, .base_color = .{ .value = .{ 1, 0.5, 0.25 }, .texture = 0 }, .transmission = 0, .subsurface = 0, .fuzz = 0, .coat = 0, .thin_film = 0 }},
    .textures = &.{.{ .path = .{ .offset = 5, .len = 9 }, .wrap_u = .clamp, .wrap_v = .mirror }},
    .transmissions = &.{.{ .weight = .of(1) }},
    .subsurfaces = &.{.{ .weight = .of(1) }},
    .fuzzes = &.{.{ .weight = .of(1) }},
    .coats = &.{.{ .weight = .of(1), .normal = .{ .texture = 0 } }},
    .thin_films = &.{.{ .weight = .of(1) }},
    .lightmaps = &.{.{ .texture = .{ .offset = 14, .len = 12 } }},
    .collision_vertices = &.{
        .{ .x = -1, .y = 0, .z = -1 }, .{ .x = 1, .y = 0, .z = -1 },
        .{ .x = 1, .y = 0, .z = 1 },   .{ .x = -1, .y = 0, .z = 1 },
    },
    .collision_triangles = &.{ .{ 0, 2, 1 }, .{ 0, 3, 2 } },
    .collision_materials = &.{ 0, none },
    .collision_thickness = &.{ 1, 0 },
    .player_collision_vertices = &.{ .zero, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
    .player_collision_triangles = &.{.{ 0, 2, 1 }},
    .entities = &.{.{
        .class = .{ .offset = 26, .len = 12 },
        .position = .{ .x = 0, .y = 0, .z = 0.5 },
        .rotation = .{ .x = 0, .y = 0.7071, .z = 0, .w = 0.7071 },
        .properties = .{ .offset = 38, .len = 14 },
    }},
    .lights = &.{.{ .kind = .spot, .mode = .dynamic, .position = .{ .x = 0, .y = 3, .z = 0 }, .color = .{ 1, 0.9, 0.8 }, .intensity = 2, .range = 8, .cone_inner = 0.3, .cone_outer = 0.5 }},
    .probe_grids = &.{.{ .origin = .{ .x = -1, .y = 0.5, .z = -1 }, .spacing = 2, .counts = .{ 2, 1, 1 } }},
    .probes = &.{
        .{ .light = .{ .{ 0.5, 0.25, 1 }, .{ 0, 0, 0 }, .{ 2, 2, 2 }, .{ 0.1, 0.1, 0.1 }, .{ 0, 1, 0 }, .{ 1, 0, 0 } } },
        .{ .light = @splat(@splat(0)), .place = .inside_geometry },
    },
    .reflection_probes = &.{.{ .position = .{ .x = 0, .y = 1.5, .z = 0 }, .box_min = .{ .x = -1, .y = 0, .z = -1 }, .box_max = .{ .x = 1, .y = 3, .z = 1 }, .blend_distance = 0.5 }},
};

fn expectMapsEqual(expected: Map, actual: Map) !void {
    inline for (Packed.section_names) |name| {
        const Elem = @typeInfo(@FieldType(Map, name)).pointer.child;
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(@as([]const Elem, @field(expected, name))), std.mem.sliceAsBytes(@as([]const Elem, @field(actual, name))));
    }
}

test "a map survives encode and decode unchanged" {
    const bytes = try encode(testing.allocator, sample);
    defer testing.allocator.free(bytes);
    var decoded = try decode(testing.allocator, bytes);
    defer decoded.deinit(testing.allocator);
    try expectMapsEqual(sample, decoded);
    try testing.expectEqualStrings("player_spawn", decoded.string(decoded.entities[0].class));
    try testing.expectEqualStrings("{\"team\":\"red\"}", decoded.string(decoded.entities[0].properties));
}

test "an empty map round-trips" {
    const bytes = try encode(testing.allocator, .{});
    defer testing.allocator.free(bytes);
    var decoded = try decode(testing.allocator, bytes);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(0, decoded.surfaces.len);
}

test "every truncation of a map is refused without leaking" {
    const bytes = try encode(testing.allocator, sample);
    defer testing.allocator.free(bytes);
    for (0..bytes.len) |len| {
        try testing.expectError(error.Truncated, decode(testing.allocator, bytes[0..len]));
    }
}

test "trailing bytes after a map are refused" {
    const bytes = try encode(testing.allocator, sample);
    defer testing.allocator.free(bytes);
    const longer = try std.mem.concat(testing.allocator, u8, &.{ bytes, "x" });
    defer testing.allocator.free(longer);
    try testing.expectError(error.Truncated, decode(testing.allocator, longer));
}

test "a mover survives the round trip, and one reaching out of its mesh is refused" {
    const mover: Mover = .{
        .kind = .elevator,
        .blocked = .stop,
        .end = .{ .position = .{ .x = 0, .y = 4, .z = 0 } },
        .travel_seconds = 2,
        .wait_seconds = -1,
        .vertex_count = 3,
        .index_count = 3,
        .surface_count = 1,
        .collision_vertex_count = 3,
        .collision_triangle_count = 1,
    };
    const corners = [_]Vec3{ .{ .x = 0, .y = 0, .z = 0 }, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } };
    const vertex: Vertex = .{ .position = corners[0], .normal = .{ .x = 0, .y = 1, .z = 0 }, .uv = .{ .x = 0, .y = 0 } };
    var map: Map = .{
        .movers = &.{mover},
        .mover_vertices = &.{ vertex, vertex, vertex },
        .mover_indices = &.{ 0, 1, 2 },
        .mover_surfaces = &.{.{ .first_index = 0, .index_count = 3 }},
        .mover_collision_vertices = &corners,
        .mover_collision_triangles = &.{.{ 0, 2, 1 }},
    };
    const bytes = try encode(testing.allocator, map);
    defer testing.allocator.free(bytes);
    var decoded = try decode(testing.allocator, bytes);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqual(mover, decoded.movers[0]);
    try testing.expectEqualSlices(Surface, map.mover_surfaces, decoded.mover_surfaces);
    try testing.expectEqualSlices([3]u32, map.mover_collision_triangles, decoded.mover_collision_triangles);

    map.mover_surfaces = &.{.{ .first_index = 3, .index_count = 3 }};
    try testing.expect(!validate(map));
    map.mover_surfaces = &.{.{ .first_index = 0, .index_count = 3 }};
    map.mover_indices = &.{ 0, 1, 3 };
    try testing.expect(!validate(map));
    map.mover_indices = &.{ 0, 1, 2 };
    map.mover_collision_triangles = &.{.{ 0, 2, 3 }};
    try testing.expect(!validate(map));
}

test "a reflection probe outside its box or with a broken box is refused" {
    var probe = sample.reflection_probes[0];
    var map: Map = .{ .reflection_probes = (&probe)[0..1] };
    try testing.expect(validate(map));
    probe.position.y = 4;
    try testing.expect(!validate(map));
    probe.position.y = 1;
    probe.box_max.x = std.math.nan(f32);
    try testing.expect(!validate(map));
    probe.box_max.x = 1;
    probe.blend_distance = -1;
    try testing.expect(!validate(map));
    map.reflection_probes = &.{};
    try testing.expect(validate(map));
}

test "a map with the wrong magic or version is refused" {
    const bytes = try encode(testing.allocator, sample);
    defer testing.allocator.free(bytes);
    bytes[0] = 'X';
    try testing.expectError(error.BadMagic, decode(testing.allocator, bytes));
    bytes[0] = magic[0];
    std.mem.writeInt(u16, bytes[magic.len..][0..2], version + 1, .little);
    try testing.expectError(error.UnsupportedVersion, decode(testing.allocator, bytes));
    std.mem.writeInt(u16, bytes[magic.len..][0..2], version - 1, .little);
    try testing.expectError(error.UnsupportedVersion, decode(testing.allocator, bytes));
}

test "an unknown probe place is refused" {
    const bytes = try encode(testing.allocator, sample);
    defer testing.allocator.free(bytes);
    std.mem.writeInt(u16, bytes[bytes.len - packed_sections.packedSize(ReflectionProbe) - 2 ..][0..2], 5, .little);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bytes));
}

comptime {
    // No padding, so encoded maps compare equal byte for byte.
    std.debug.assert(@sizeOf(Probe) == packed_sections.packedSize(Probe));
}

test "a model file is not a map" {
    const model_format = @import("model_format.zig");
    const bytes = try model_format.encode(testing.allocator, .{});
    defer testing.allocator.free(bytes);
    try testing.expectError(error.BadMagic, decode(testing.allocator, bytes));
}

test "a huge section count in a map is refused before allocating" {
    var bytes: [Packed.header_size + Packed.section_names.len * @sizeOf(u32)]u8 = @splat(0);
    @memcpy(bytes[0..magic.len], &magic);
    std.mem.writeInt(u16, bytes[magic.len..][0..2], version, .little);
    std.mem.writeInt(u32, bytes[Packed.header_size + 4 ..][0..4], std.math.maxInt(u32), .little);
    try testing.expectError(error.Truncated, decode(testing.failing_allocator, &bytes));
}

fn expectInvalid(map: Map) !void {
    try testing.expect(!validate(map));
}

test "out-of-range map references are invalid" {
    try testing.expect(validate(sample));
    var map = sample;

    map.indices = &.{ 0, 2, 1, 0, 3, 4 };
    try expectInvalid(map);
    map = sample;
    map.surfaces = &.{.{ .first_index = 3, .index_count = 6 }};
    try expectInvalid(map);
    map = sample;
    map.surfaces = &.{.{ .first_index = 0, .index_count = 5 }};
    try expectInvalid(map);
    map = sample;
    map.surfaces = &.{.{ .first_index = 0, .index_count = 6, .material = 1 }};
    try expectInvalid(map);
    map = sample;
    map.surfaces = &.{.{ .first_index = 0, .index_count = 6, .lightmap = 1 }};
    try expectInvalid(map);
    map = sample;
    map.lightmaps = &.{.{ .texture = .{ .offset = 50, .len = 3 } }};
    try expectInvalid(map);
    map = sample;
    map.collision_triangles = &.{.{ 0, 4, 1 }};
    map.collision_materials = &.{};
    map.collision_thickness = &.{};
    try expectInvalid(map);
    map = sample;
    map.collision_materials = &.{0};
    try expectInvalid(map);
    map = sample;
    map.collision_materials = &.{ 0, 1 };
    try expectInvalid(map);
    map = sample;
    map.collision_thickness = &.{1};
    try expectInvalid(map);
    map = sample;
    map.entities = &.{.{ .class = .{ .offset = std.math.maxInt(u32), .len = 1 }, .position = .{ .x = 0, .y = 0, .z = 0 } }};
    try expectInvalid(map);
    map = sample;
    map.lights = &.{.{ .kind = .directional, .mode = .dynamic }};
    try expectInvalid(map);
}

test "probes must match their grid" {
    var map = sample;
    map.probes = sample.probes[0..1];
    try expectInvalid(map);
    map = sample;
    map.probe_grids = &.{};
    try expectInvalid(map);
    map = sample;
    map.probe_grids = &.{ sample.probe_grids[0], sample.probe_grids[0] };
    try expectInvalid(map);
    map = sample;
    map.probe_grids = &.{.{ .origin = .zero, .spacing = 0, .counts = .{ 2, 1, 1 } }};
    try expectInvalid(map);
    map = sample;
    map.probe_grids = &.{.{ .origin = .zero, .spacing = 1, .counts = .{ 1 << 31, 1 << 31, 2 } }};
    try expectInvalid(map);
    map.probe_grids = &.{};
    map.probes = &.{};
    try testing.expect(validate(map));
}

/// Where the last light starts in an encoded `sample`.
fn lastLightOffset(bytes: []const u8) usize {
    return bytes.len - packed_sections.packedSize(Light) - packed_sections.packedSize(ProbeGrid) - 2 * packed_sections.packedSize(Probe) - packed_sections.packedSize(ReflectionProbe);
}

test "an unknown light kind is refused" {
    const bytes = try encode(testing.allocator, sample);
    defer testing.allocator.free(bytes);
    const kind_offset = lastLightOffset(bytes);
    std.mem.writeInt(u32, bytes[kind_offset..][0..4], 7, .little);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bytes));
}

test "an unknown light mode is refused" {
    const bytes = try encode(testing.allocator, sample);
    defer testing.allocator.free(bytes);
    const mode_offset = lastLightOffset(bytes) + @sizeOf(LightKind);
    std.mem.writeInt(u32, bytes[mode_offset..][0..4], 9, .little);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bytes));
}

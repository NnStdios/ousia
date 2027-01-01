//! The map pipeline's lighting stage: gives a converted map its lightmap
//! and light probes. Which lightmap it gets is the map's choice (see
//! `Mode`): baked here, baked by another tool, or none. Each source is its
//! own file with the same shape (a float RGBA image for the atlas the map's
//! lightmap UVs span), so another baker plugs in as one more `Mode`. The
//! probes are traced here against whichever lightmap the map got, and
//! reflection probes are placed where the map has none by hand. With a live
//! sky (`format.SkyLight.live`, the built-in bake only), the lightmap and
//! probes leave the sky out and store how they answer it, in two more images.

const std = @import("std");
const core = @import("core");
const zstbi = @import("zstbi");
const basis = @import("basis.zig");
const RayScene = @import("RayScene.zig");
const lightmap_bake = @import("lightmap_bake.zig");
const lightmap_uv = @import("lightmap_uv.zig");
const openness_bake = @import("openness_bake.zig");
const probe_bake = @import("probe_bake.zig");
const reflection_probe_place = @import("reflection_probe_place.zig");
const light_sources = @import("light_sources.zig");
const seams = @import("seams.zig");
const srgbToLinear = @import("mipmaps.zig").srgbToLinear;
const format = core.map_format;
const Map = format.Map;
const Rgb = [3]f32;

/// Where a map's lightmap comes from.
pub const Mode = enum {
    /// Baked by `assetc` from the map's lights and sky.
    bake,
    /// Baked by another tool: the image `Settings.lightmap_image`, on the
    /// lightmap UVs the meshes carry (their second UV map).
    external,
    /// No lightmap, light probes, or reflection probes; the game lights the map with its fixed fallback light.
    none,
};

/// A map's lighting choices, from its scene's custom properties (see `doc/MAPS.md`).
pub const Settings = struct {
    mode: Mode = .bake,
    /// For `.external`: the image, relative to the glTF's folder.
    lightmap_image: ?[]const u8 = null,
    /// Linear light from the sky, baked in when the sky is not live; black indoors.
    sky_color: Rgb = @splat(0),
    /// The map's sky; a live one needs `mode` `.bake`, and is baked in otherwise.
    sky: format.Sky = .{},
    /// World size of one lightmap texel, m.
    texel_size: f32 = 0.25,
    /// Wider or taller atlases are retried at twice the texel size.
    atlas_size_max: u32 = 4096,
    /// Texels kept free around each chart.
    padding: u32 = 2,
    bake: lightmap_bake.Params = .{},
    probes: probe_bake.Params = .{},
    reflection_probes: reflection_probe_place.Params = .{},
};

/// What the stage read besides the map, and its output.
pub const Result = struct {
    /// The lightmap as a KTX2 file (`core.plain_ktx2`), or null for `.none`.
    ktx2: ?[]u8 = null,
    /// With a live sky, how texels answer it: `lightmap_bake.SkyImage`'s
    /// colour and direction (as 0.5 + 0.5 * xyz), linear KTX2 files (XUBC7),
    /// and the light of its lamps, as `ktx2` is; written at `skyPaths`.
    sky_color_ktx2: ?[]u8 = null,
    sky_direction_ktx2: ?[]u8 = null,
    lamps_ktx2: ?[]u8 = null,
    /// A `core.openness_format` file.
    openness: ?[]u8 = null,
    /// Files outside the glTF that were read, relative to its folder; the
    /// slice is allocated, its paths borrowed from the settings.
    inputs: []const []const u8 = &.{},
};

pub const Error = error{
    OutOfMemory,
    /// The settings cannot be met (stated in the diagnostics).
    InvalidLighting,
    ChartingFailed,
    EncodeFailed,
    TooManyTriangles,
    WriteFailed,
} || std.Thread.SpawnError;

/// Gives `map` its lightmap as `settings` choose, and probes traced against
/// it, replacing its vertices with lightmap-UV'd ones and pointing every surface at `lightmap_path`
/// (relative to the map file's folder), with a live sky's images beside it
/// (`skyPaths`), and its sky. `has_lightmap_uvs` says every
/// render vertex carries authored lightmap UVs; `looks` holds
/// each material's linear colour for bounced light. Slices of `map` must
/// come from `allocator`; so does the result.
pub fn apply(
    allocator: std.mem.Allocator,
    map: *Map,
    settings: Settings,
    has_lightmap_uvs: bool,
    looks: []const RayScene.Look,
    input_folder: []const u8,
    lightmap_path: []const u8,
    diagnostics: *std.Io.Writer,
) Error!Result {
    var sky = settings.sky;
    if (settings.mode == .none) sky.light = .baked;
    if (settings.mode == .external) sky.light = .replaceable;
    if (settings.mode == .none or map.indices.len == 0) {
        try setSky(allocator, map, sky);
        return .{};
    }
    const has_sky_answers = sky.light != .baked;
    const inputs: []const []const u8 = if (settings.mode == .external and settings.lightmap_image != null)
        try allocator.dupe([]const u8, &.{settings.lightmap_image.?})
    else
        &.{};
    errdefer allocator.free(inputs);
    const atlas: ?lightmap_uv.Atlas = switch (settings.mode) {
        .none => unreachable,
        .bake => try chart(allocator, map, settings, has_lightmap_uvs, diagnostics),
        .external => atlas: {
            if (!has_lightmap_uvs) {
                try diagnostics.print("lighting is external, but not every mesh has a second UV map for the lightmap\n", .{});
                return error.InvalidLighting;
            }
            if (settings.lightmap_image == null) {
                try diagnostics.print("lighting is external, but the scene has no lightmap_image property\n", .{});
                return error.InvalidLighting;
            }
            break :atlas null;
        },
    };
    var rays: RayScene = try .init(allocator, map, looks, if (sky.light == .live) @splat(0) else settings.sky_color);
    defer rays.deinit(allocator);
    var glow_strengths: [lightmap_bake.lamp_kinds][3]f32 = @splat(@splat(1));
    var baked: lightmap_bake.Result = if (atlas) |a|
        try lightmap_bake.bake(allocator, .{ .rays = &rays, .atlas = a, .live_sky = has_sky_answers }, settings.bake)
    else baked: {
        const full_path = try std.fs.path.joinZ(allocator, &.{ input_folder, settings.lightmap_image.? });
        defer allocator.free(full_path);
        var light = try loadImage(allocator, full_path, diagnostics);
        errdefer light.deinit(allocator);
        var traced = try lightmap_bake.bake(allocator, .{ .rays = &rays, .atlas = .{ .width = light.width, .height = light.height }, .live_sky = true }, tracedAs(settings.bake));
        traced.light.deinit(allocator);
        glow_strengths = try light_sources.weigh(allocator, light, &traced.sky.?, traced.sources);
        for (glow_strengths[0..rays.kind_count], rays.kinds[0..rays.kind_count]) |strength, glow| {
            try diagnostics.print("lightmap: what glows as {d:.3} {d:.3} {d:.3} is {d:.2} {d:.2} {d:.2} times as bright in it\n", .{ glow[0], glow[1], glow[2], strength[0], strength[1], strength[2] });
        }
        break :baked .{ .light = light, .sky = traced.sky, .sources = traced.sources };
    };
    defer baked.deinit(allocator);
    if (settings.mode == .external) {
        const sky_image = &baked.sky.?;
        try seams.close(allocator, map, .{ baked.light.width, baked.light.height }, &.{
            .{ .texels = baked.light.texels },
            .{ .texels = sky_image.color },
            .{ .texels = sky_image.direction, .least = -1 },
            .{ .texels = sky_image.lamps },
        });
    }
    const image = baked.light;
    const probes = try probe_bake.bake(allocator, .{ .rays = &rays, .lightmap = image, .live_sky = has_sky_answers, .sky_lightmap = baked.sky, .glow_strengths = glow_strengths }, settings.probes, diagnostics);
    const ktx2 = try encodeLight(allocator, image);
    errdefer allocator.free(ktx2);
    var result: Result = .{ .ktx2 = ktx2, .inputs = inputs };
    errdefer if (result.sky_color_ktx2) |bytes| allocator.free(bytes);
    errdefer if (result.sky_direction_ktx2) |bytes| allocator.free(bytes);
    errdefer if (result.lamps_ktx2) |bytes| allocator.free(bytes);
    var sky_paths: ?SkyPaths = null;
    defer if (sky_paths) |paths| {
        allocator.free(paths.color);
        allocator.free(paths.direction);
        allocator.free(paths.lamps);
    };
    if (baked.sky) |sky_image| {
        result.sky_color_ktx2 = try encodeSkyImage(allocator, sky_image.color, sky_image.width, sky_image.height, .color);
        result.sky_direction_ktx2 = try encodeSkyImage(allocator, sky_image.direction, sky_image.width, sky_image.height, .direction);
        result.lamps_ktx2 = try encodeLight(allocator, .{ .width = sky_image.width, .height = sky_image.height, .texels = sky_image.lamps });
        sky_paths = try skyPaths(allocator, lightmap_path);
    }
    errdefer if (result.openness) |bytes| allocator.free(bytes);
    result.openness = try openness_bake.bake(allocator, &rays, atlas orelse .{ .width = image.width, .height = image.height });
    if (probes) |p| try storeProbes(allocator, map, p);
    try placeReflectionProbes(allocator, map, &rays, settings.reflection_probes);
    try pointSurfacesAt(allocator, map, lightmap_path, sky_paths);
    try setSky(allocator, map, sky);
    return result;
}

/// Where a live sky's images go, beside the lightmap at `lightmap_path`.
pub const SkyPaths = struct {
    color: []const u8,
    direction: []const u8,
    lamps: []const u8,
};

/// The paths of a live sky's images beside `lightmap_path`, allocated with `allocator`.
pub fn skyPaths(allocator: std.mem.Allocator, lightmap_path: []const u8) error{OutOfMemory}!SkyPaths {
    const folder = std.fs.path.dirname(lightmap_path) orelse "";
    const separator = if (folder.len == 0) "" else "/";
    return .{
        .color = try std.fmt.allocPrint(allocator, "{s}{s}sky_color.ktx2", .{ folder, separator }),
        .direction = try std.fmt.allocPrint(allocator, "{s}{s}sky_direction.ktx2", .{ folder, separator }),
        .lamps = try std.fmt.allocPrint(allocator, "{s}{s}lamps.ktx2", .{ folder, separator }),
    };
}

/// Gives `map` the one sky `sky`.
fn setSky(allocator: std.mem.Allocator, map: *Map, sky: format.Sky) error{OutOfMemory}!void {
    const skies = try allocator.dupe(format.Sky, &.{sky});
    allocator.free(map.skies);
    map.skies = skies;
}

/// `image` as a file, uncompressed: a texel is so large in the world that blocks of colours a little off are seen.
fn encodeLight(allocator: std.mem.Allocator, image: lightmap_bake.Image) error{OutOfMemory}![]u8 {
    const texels = try allocator.alloc(u32, image.texels.len);
    defer allocator.free(texels);
    for (texels, image.texels) |*to, *texel| to.* = core.shared_exponent.pack(texel[0..3].*);
    return core.plain_ktx2.write(allocator, texels, image.width, image.height);
}

/// Encodes a sky image's texels, 0 to 1 (`.color`) or -1 to 1
/// (`.direction`, stored as 0.5 + 0.5 * xyz, w as it is), as a linear KTX2 file.
fn encodeSkyImage(allocator: std.mem.Allocator, texels: []const [4]f32, width: u32, height: u32, kind: enum { color, direction }) Error![]u8 {
    const bytes = try allocator.alloc(u8, texels.len * 4);
    defer allocator.free(bytes);
    for (texels, 0..) |texel, i| {
        for (0..3) |c| {
            const value = switch (kind) {
                .color => texel[c],
                .direction => 0.5 + 0.5 * texel[c],
            };
            bytes[i * 4 + c] = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
        }
        bytes[i * 4 + 3] = @intFromFloat(@round(std.math.clamp(texel[3], 0, 1) * 255));
    }
    return basis.encode(allocator, &.{bytes}, width, height, .{ .srgb = false, .quality = 100, .bc7_level = 4 });
}

/// Charts `map`'s render mesh into a lightmap atlas, replacing its
/// vertices and indices with the charted ones.
fn chart(allocator: std.mem.Allocator, map: *Map, settings: Settings, has_lightmap_uvs: bool, diagnostics: *std.Io.Writer) Error!lightmap_uv.Atlas {
    var texel_size = settings.texel_size;
    const charted = while (true) {
        var attempt = try lightmap_uv.generate(allocator, map.*, .{
            .texel_size = texel_size,
            .padding = settings.padding,
            .use_authored_uvs = has_lightmap_uvs,
        });
        if (attempt.atlas.width <= settings.atlas_size_max and attempt.atlas.height <= settings.atlas_size_max) break attempt;
        try diagnostics.print("lightmap: {d}x{d} texels at {d} m per texel is over {d}; trying {d} m\n", .{ attempt.atlas.width, attempt.atlas.height, texel_size, settings.atlas_size_max, texel_size * 2 });
        attempt.deinit(allocator);
        texel_size *= 2;
    };
    allocator.free(map.vertices);
    allocator.free(map.indices);
    map.vertices = charted.vertices;
    map.indices = charted.indices;
    return charted.atlas;
}

/// Puts `probes` into `map`, taking ownership of its slice.
fn storeProbes(allocator: std.mem.Allocator, map: *Map, probes: probe_bake.Result) error{OutOfMemory}!void {
    errdefer allocator.free(probes.probes);
    const grids = try allocator.dupe(format.ProbeGrid, &.{probes.grid});
    allocator.free(map.probe_grids);
    allocator.free(map.probes);
    map.probe_grids = grids;
    map.probes = probes.probes;
}

/// How a map with a lightmap from elsewhere is traced. More rays go to its lamps: how much of the light is theirs shows
/// on smooth light, where noise is seen at once.
fn tracedAs(params: lightmap_bake.Params) lightmap_bake.Params {
    var traced = params;
    traced.aimed_ray_divisor = 1;
    return traced;
}

/// Adds automatically placed reflection probes after `map`'s hand-placed ones.
fn placeReflectionProbes(allocator: std.mem.Allocator, map: *Map, rays: *const RayScene, params: reflection_probe_place.Params) error{OutOfMemory}!void {
    const positions = try allocator.alloc(core.math.Vec3, map.vertices.len);
    defer allocator.free(positions);
    for (positions, map.vertices) |*p, v| p.* = v.position;
    const placed = try reflection_probe_place.place(allocator, .{
        .positions = positions,
        .triangles = rays.solid.triangles,
        .bvh = &rays.solid.bvh,
        .placed = map.reflection_probes,
    }, params);
    defer allocator.free(placed);
    const all = try std.mem.concat(allocator, format.ReflectionProbe, &.{ map.reflection_probes, placed });
    allocator.free(map.reflection_probes);
    map.reflection_probes = all;
}

/// A lightmap image from another baker: Radiance HDR (`.hdr`) as stored,
/// or an 8- or 16-bit PNG or JPEG read as sRGB.
fn loadImage(allocator: std.mem.Allocator, path: [:0]const u8, diagnostics: *std.Io.Writer) Error!lightmap_bake.Image {
    zstbi.init(allocator) catch unreachable; // paired with deinit below, so never still in use
    defer zstbi.deinit();
    var decoded = zstbi.Image.loadFromFile(path, 4) catch {
        try diagnostics.print("{s}: not an image zstbi can decode (HDR, PNG, or JPEG)\n", .{path});
        return error.InvalidLighting;
    };
    defer decoded.deinit();
    const texels = try allocator.alloc([4]f32, @as(usize, decoded.width) * decoded.height);
    for (texels, 0..) |*texel, i| {
        for (0..3) |c| {
            const component = i * 4 + c;
            texel[c] = if (decoded.is_hdr)
                @floatCast(std.mem.bytesAsSlice(f16, decoded.data)[component])
            else if (decoded.bytes_per_component == 2)
                srgbToLinear(@as(f32, @floatFromInt(std.mem.bytesAsSlice(u16, decoded.data)[component])) / 65535)
            else
                srgbToLinear(@as(f32, @floatFromInt(decoded.data[component])) / 255);
        }
        texel[3] = 1;
    }
    return .{ .width = decoded.width, .height = decoded.height, .texels = texels };
}

/// Adds the lightmap at `path`, and a live sky's images at `sky_paths`,
/// to `map` and draws every surface with them.
fn pointSurfacesAt(allocator: std.mem.Allocator, map: *Map, path: []const u8, sky_paths: ?SkyPaths) error{OutOfMemory}!void {
    var offset: u32 = @intCast(map.strings.len);
    const sky = sky_paths orelse SkyPaths{ .color = "", .direction = "", .lamps = "" };
    const strings = try std.mem.concat(allocator, u8, &.{ map.strings, path, sky.color, sky.direction, sky.lamps });
    errdefer allocator.free(strings);
    const lightmaps = try allocator.alloc(format.Lightmap, 1);
    errdefer allocator.free(lightmaps);
    lightmaps[0] = .{ .texture = .empty };
    for ([_]*format.Str{ &lightmaps[0].texture, &lightmaps[0].sky_color, &lightmaps[0].sky_direction, &lightmaps[0].lamps }, [_][]const u8{ path, sky.color, sky.direction, sky.lamps }) |string, text| {
        if (text.len > 0) string.* = .{ .offset = offset, .len = @intCast(text.len) };
        offset += @intCast(text.len);
    }
    const surfaces = try allocator.dupe(format.Surface, map.surfaces);
    for (surfaces) |*surface| surface.lightmap = 0;
    allocator.free(map.strings);
    allocator.free(map.lightmaps);
    allocator.free(map.surfaces);
    map.strings = strings;
    map.lightmaps = lightmaps;
    map.surfaces = surfaces;
}

const testing = std.testing;

test "an external Radiance HDR lightmap is read as stored" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Two RGBE pixels: mantissas over 128 with exponent 129 give (1, 0.5, 0.25), then black.
    const file = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n" ++ [_]u8{ 128, 64, 32, 129, 0, 0, 0, 0 };
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "baked.hdr", .data = file });
    const path = try std.fmt.allocPrintSentinel(testing.allocator, ".zig-cache/tmp/{s}/baked.hdr", .{tmp.sub_path}, 0);
    defer testing.allocator.free(path);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var image = try loadImage(testing.allocator, path, &diagnostics.writer);
    defer image.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), image.width);
    try testing.expectEqual(@as(u32, 1), image.height);
    try testing.expectEqual([4]f32{ 1, 0.5, 0.25, 1 }, image.texels[0]);
    try testing.expectEqual([4]f32{ 0, 0, 0, 1 }, image.texels[1]);
}

test "external lighting needs lightmap UVs and an image" {
    var map: Map = .{ .indices = try testing.allocator.dupe(u32, &.{ 0, 1, 2 }) };
    defer testing.allocator.free(map.indices);
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    try testing.expectError(error.InvalidLighting, apply(testing.allocator, &map, .{ .mode = .external, .lightmap_image = "a.hdr" }, false, &.{}, ".", "m/lightmap.ktx2", &diagnostics.writer));
    try testing.expectError(error.InvalidLighting, apply(testing.allocator, &map, .{ .mode = .external }, true, &.{}, ".", "m/lightmap.ktx2", &diagnostics.writer));
}

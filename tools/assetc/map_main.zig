//! Converts a glTF map to the packed map the game loads.

const std = @import("std");
const core = @import("core");
const acoustics_bake = @import("acoustics_bake.zig");
const lighting = @import("lighting.zig");
const RayScene = @import("RayScene.zig");
const map_import = @import("map_import.zig");
const model_output = @import("model_output.zig");
const program = @import("program.zig");
const substances = @import("substances.zig");
const wall_thickness = @import("wall_thickness.zig");

const usage =
    \\usage: assetc_map <input.gltf|input.glb> <output folder> [<output.d>]
    \\
    \\  Writes <name>.oumap and its textures and lightmap in <name>/, both named after
    \\  the input; <output.d> lists the files beside the input it read (Make syntax).
    \\
;

pub fn main(init: std.process.Init) !u8 {
    return program.run(init, usage, convert);
}

fn convert(arena: std.mem.Allocator, io: std.Io, args: []const [:0]const u8, diagnostics: *std.Io.Writer) !void {
    if (args.len > 3) return error.BadArguments;
    try writeMap(arena, io, args[0], args[1], if (args.len == 3) args[2] else null, diagnostics);
}

/// Converts the map at `input` into `output_folder`: `<name>.oumap`, each
/// texture its materials use at the paths they hold, and its lightmap.
/// With `dep_file`, also lists there the files beside `input` it read.
fn writeMap(arena: std.mem.Allocator, io: std.Io, input: [:0]const u8, output_folder: []const u8, dep_file: ?[]const u8, diagnostics: *std.Io.Writer) !void {
    const name = std.fs.path.stem(input);
    var inputs: std.ArrayList([]const u8) = .empty;
    var imported = try map_import.importFile(arena, input, try model_output.readMaterialX(arena, io, input, &inputs), diagnostics);
    var folder = try std.Io.Dir.cwd().createDirPathOpen(io, output_folder, .{});
    defer folder.close(io);
    const input_folder = std.fs.path.dirname(input) orelse ".";
    const textures = try model_output.writeTextures(arena, io, folder, name, input, .of(imported.map), imported.images, &inputs, diagnostics);
    model_output.replaceMaterials(&imported.map, textures.set);
    try inputs.appendSlice(arena, try substances.apply(arena, io, &imported.map, input_folder, diagnostics));
    try wall_thickness.apply(arena, &imported.map);

    const lightmap_path = try std.fmt.allocPrint(arena, "{s}/lightmap.ktx2", .{name});
    const lit = try lighting.apply(arena, &imported.map, imported.lighting, imported.has_lightmap_uvs, try materialLooks(arena, textures), input_folder, lightmap_path, diagnostics);
    try inputs.appendSlice(arena, lit.inputs);
    if (lit.ktx2) |ktx2| try folder.writeFile(io, .{ .sub_path = lightmap_path, .data = ktx2 });
    if (lit.sky_color_ktx2) |color| {
        const sky_paths = try lighting.skyPaths(arena, lightmap_path);
        try folder.writeFile(io, .{ .sub_path = sky_paths.color, .data = color });
        try folder.writeFile(io, .{ .sub_path = sky_paths.direction, .data = lit.sky_direction_ktx2.? });
        try folder.writeFile(io, .{ .sub_path = sky_paths.lamps, .data = lit.lamps_ktx2.? });
    }

    if (lit.openness) |openness| {
        const openness_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ name, core.openness_format.file_name });
        try folder.writeFile(io, .{ .sub_path = openness_path, .data = openness });
    }

    if (try acoustics_bake.bake(arena, imported.map, imported.acoustics_bake, diagnostics)) |baked| {
        const acoustics_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ name, core.acoustics_format.file_name });
        try folder.writeFile(io, .{ .sub_path = acoustics_path, .data = baked });
    }

    const map_file = try std.fmt.allocPrint(arena, "{s}{s}", .{ name, core.map_format.extension });
    try folder.writeFile(io, .{ .sub_path = map_file, .data = try core.map_format.encode(arena, imported.map) });
    if (dep_file) |path| try model_output.writeDepFile(arena, io, path, output_folder, map_file, input, inputs.items);
}

/// Per material, how the bakers' rays see it: its base colour and what it gives off, times their
/// textures' averages, and how much of it is there.
fn materialLooks(arena: std.mem.Allocator, textures: model_output.Textures) ![]const RayScene.Look {
    const looks = try arena.alloc(RayScene.Look, textures.set.materials.len);
    for (looks, textures.set.materials) |*look, material| {
        look.* = .{ .color = material.base_color.value, .cover = coverOf(material, textures), .double_sided = material.double_sided != 0 };
        for (&look.color) |*channel| channel.* *= material.base_weight.value;
        for (&look.glow, material.emission_color.value) |*channel, color| channel.* = color * material.emission_luminance.value;
        if (material.emission_color.texture != core.material_format.none) {
            for (&look.glow, textures.colors[material.emission_color.texture]) |*channel, a| channel.* *= a;
        }
        if (material.base_color.texture == core.material_format.none) continue;
        for (&look.color, textures.colors[material.base_color.texture]) |*channel, a| channel.* *= a;
    }
    return looks;
}

/// The share of `material` that is drawn, or how opaque it is on average.
fn coverOf(material: core.material_format.Material, textures: model_output.Textures) f32 {
    if (material.alpha_mode == .@"opaque") return 1;
    const opacity = material.geometry_opacity;
    // Opacity in a channel other than alpha is taken for none.
    const textured = opacity.texture != core.material_format.none and opacity.channel == .a;
    var cover: f32 = 0;
    for (0..256) |byte| {
        const share: f32 = if (textured) textures.alphas[opacity.texture][byte] else @floatFromInt(@intFromBool(byte == 255));
        const alpha = opacity.value * @as(f32, @floatFromInt(byte)) / 255;
        cover += share * if (material.alpha_mode == .mask) @as(f32, @floatFromInt(@intFromBool(alpha >= material.alpha_cutoff))) else alpha;
    }
    return std.math.clamp(cover, 0, 1);
}

test {
    _ = &substances;
    _ = @import("openness_bake.zig");
    _ = &wall_thickness;
    _ = &lighting;
    _ = &map_import;
    _ = @import("Bvh.zig");
    _ = @import("lightmap_bake.zig");
    _ = @import("lightmap_uv.zig");
    _ = @import("light_sources.zig");
    _ = @import("seams.zig");
    _ = @import("reflection_probe_place.zig");
}

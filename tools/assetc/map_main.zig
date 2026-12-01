//! Converts a glTF map to the packed map the game loads.

const std = @import("std");
const core = @import("core");
const acoustics = @import("acoustics.zig");
const acoustics_bake = @import("acoustics_bake.zig");
const lighting = @import("lighting.zig");
const map_import = @import("map_import.zig");
const model_output = @import("model_output.zig");
const program = @import("program.zig");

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
    var imported = try map_import.importFile(arena, input, name, diagnostics);
    var folder = try std.Io.Dir.cwd().createDirPathOpen(io, output_folder, .{});
    defer folder.close(io);
    const input_folder = std.fs.path.dirname(input) orelse ".";
    var inputs: std.ArrayList([]const u8) = .empty;
    const texture_colors = try model_output.writeTextures(arena, io, folder, name, input, imported.textures, &inputs, diagnostics);
    try inputs.appendSlice(arena, try acoustics.apply(arena, io, &imported.map, input_folder, diagnostics));

    const lightmap_path = try std.fmt.allocPrint(arena, "{s}/lightmap.ktx2", .{name});
    const lit = try lighting.apply(arena, &imported.map, imported.lighting, imported.has_lightmap_uvs, try materialColors(arena, imported, texture_colors), input_folder, lightmap_path, diagnostics);
    try inputs.appendSlice(arena, lit.inputs);
    if (lit.ktx2) |ktx2| try folder.writeFile(io, .{ .sub_path = lightmap_path, .data = ktx2 });

    if (try acoustics_bake.bake(arena, imported.map, imported.acoustics_bake, diagnostics)) |baked| {
        const acoustics_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ name, core.acoustics_format.file_name });
        try folder.writeFile(io, .{ .sub_path = acoustics_path, .data = baked });
    }

    const map_file = try std.fmt.allocPrint(arena, "{s}{s}", .{ name, core.map_format.extension });
    try folder.writeFile(io, .{ .sub_path = map_file, .data = try core.map_format.encode(arena, imported.map) });
    if (dep_file) |path| try model_output.writeDepFile(arena, io, path, output_folder, map_file, input, inputs.items);
}

/// Per material, its linear colour: its base colour times its texture's average.
fn materialColors(arena: std.mem.Allocator, imported: map_import.Imported, texture_colors: []const [3]f32) ![]const [3]f32 {
    const map = imported.map;
    const colors = try arena.alloc([3]f32, map.materials.len);
    for (colors, map.materials) |*rgb, material| {
        rgb.* = material.base_color[0..3].*;
        const path = map.string(material.base_color_texture);
        for (imported.textures, texture_colors) |texture, average| {
            if (!std.mem.eql(u8, texture.path, path)) continue;
            for (rgb, average) |*channel, a| channel.* *= a;
        }
    }
    return colors;
}

test {
    _ = &acoustics;
    _ = &lighting;
    _ = &map_import;
    _ = @import("Bvh.zig");
    _ = @import("lightmap_bake.zig");
    _ = @import("lightmap_uv.zig");
}

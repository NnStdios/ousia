//! Converts a glTF model to the packed model the game loads.

const std = @import("std");
const core = @import("core");
const gltf_import = @import("gltf_import.zig");
const model_output = @import("model_output.zig");
const program = @import("program.zig");
const tangents = @import("tangents.zig");

const usage =
    \\usage: assetc_model <input.gltf|input.glb> <output folder> [<output.d>]
    \\
    \\  Writes <name>.oum and its textures in <name>/, both named after
    \\  the input; <output.d> lists the files beside the input it read (Make syntax).
    \\
;

pub fn main(init: std.process.Init) !u8 {
    return program.run(init, usage, convert);
}

fn convert(arena: std.mem.Allocator, io: std.Io, args: []const [:0]const u8, diagnostics: *std.Io.Writer) !void {
    if (args.len > 3) return error.BadArguments;
    try writeModel(arena, io, args[0], args[1], if (args.len == 3) args[2] else null, diagnostics);
}

/// Converts the model at `input` into `output_folder`: `<name>.oum` and
/// each texture its materials use at the paths they hold. With `dep_file`,
/// also lists there the files beside `input` it read.
fn writeModel(arena: std.mem.Allocator, io: std.Io, input: [:0]const u8, output_folder: []const u8, dep_file: ?[]const u8, diagnostics: *std.Io.Writer) !void {
    const name = std.fs.path.stem(input);
    var inputs: std.ArrayList([]const u8) = .empty;
    var imported = try gltf_import.importFile(arena, input, try model_output.readMaterialX(arena, io, input, &inputs), diagnostics);
    var folder = try std.Io.Dir.cwd().createDirPathOpen(io, output_folder, .{});
    defer folder.close(io);
    const textures = try model_output.writeTextures(arena, io, folder, name, input, .of(imported.model), imported.images, &inputs, diagnostics);
    model_output.replaceMaterials(&imported.model, textures.set);
    const model_file = try std.fmt.allocPrint(arena, "{s}{s}", .{ name, core.model_format.extension });
    try folder.writeFile(io, .{ .sub_path = model_file, .data = try core.model_format.encode(arena, imported.model) });
    if (dep_file) |path| try model_output.writeDepFile(arena, io, path, output_folder, model_file, input, inputs.items);
}

test {
    _ = &gltf_import;
    _ = &model_output;
    _ = &tangents;
    _ = @import("MaterialList.zig");
    _ = @import("UvTransform.zig");
    _ = @import("gltf_material.zig");
    _ = @import("glass_detail.zig");
    _ = @import("material_source.zig");
    _ = @import("material_textures.zig");
    _ = @import("materialx.zig");
    _ = @import("relief.zig");
    _ = @import("texture_packing.zig");
    _ = @import("xml.zig");
}

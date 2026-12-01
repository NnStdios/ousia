//! Offline asset compiler: converts source art into the packed formats
//! the game loads, which never parse glTF or decode source images.
//!
//! Usage: assetc model <input.gltf|input.glb> <output folder> [<output.d>]
//!        assetc map <input.gltf|input.glb> <output folder> [<output.d>]
//!        assetc texture <input.png|input.jpg> <output.ktx2> [--linear] [--quality <1-100>]
//!        assetc sound <input.flac|input.wav> <output.opus> [--bitrate <kbit/s>]

const std = @import("std");
const core = @import("core");
const gltf_import = @import("gltf_import.zig");
const lighting = @import("lighting.zig");
const map_import = @import("map_import.zig");
const material_textures = @import("material_textures.zig");
const acoustics = @import("acoustics.zig");
const acoustics_bake = @import("acoustics_bake.zig");
const opus_encode = @import("opus_encode.zig");
const sound_import = @import("sound_import.zig");
const tangents = @import("tangents.zig");
const texture_import = @import("texture_import.zig");

const usage =
    \\usage: assetc model <input.gltf|input.glb> <output folder> [<output.d>]
    \\       assetc map <input.gltf|input.glb> <output folder> [<output.d>]
    \\       assetc texture <input.png|input.jpg> <output.ktx2> [--linear] [--quality <1-100>]
    \\       assetc sound <input.flac|input.wav> <output.opus> [--bitrate <kbit/s>]
    \\
    \\  model, map        write <name>.oum or <name>.oumap and its textures (and a
    \\                    map's lightmap) in <name>/, both named after the input;
    \\                    <output.d> lists the files beside the input it read
    \\                    (Make syntax)
    \\  --linear          a data image (mask, normal map): no sRGB, no alpha weighting
    \\  --quality <n>     below 100, trade quality for a smaller file (default 100: lossless over BC7)
    \\  --bitrate <n>     target bitrate of the sound, 6 to 510 (default 96)
    \\
;

const Kind = enum { model, map, texture, sound };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const kind = if (args.len >= 4) std.meta.stringToEnum(Kind, args[1]) else null;
    const takes_flags = kind == .texture or kind == .sound;
    const arguments_fit = takes_flags or args.len == 4 or args.len == 5;
    const texture_options = if (kind == .texture) parseTextureOptions(args[4..]) else @as(?texture_import.Options, .{});
    const sound_options = if (kind == .sound) parseSoundOptions(args[4..]) else @as(?sound_import.Options, .{});
    if (kind == null or !arguments_fit or texture_options == null or sound_options == null) {
        std.debug.print(usage, .{});
        return 2;
    }
    const input = try arena.dupeSentinel(u8, args[2], 0);
    const output = args[3];

    var diagnostics: std.Io.Writer.Allocating = .init(arena);
    const result = switch (kind.?) {
        .model => writeModel(arena, init.io, input, output, depPath(args), &diagnostics.writer),
        .map => writeMap(arena, init.io, input, output, depPath(args), &diagnostics.writer),
        .texture => writeFile(init.io, output, texture_import.importFile(arena, input, texture_options.?, &diagnostics.writer)),
        .sound => writeFile(init.io, output, sound_import.importFile(arena, init.io, input, sound_options.?, &diagnostics.writer)),
    };
    if (diagnostics.written().len != 0) std.debug.print("{s}", .{diagnostics.written()});
    result catch |err| {
        std.debug.print("{s}: import failed: {t}\n", .{ input, err });
        return 1;
    };
    return 0;
}

fn depPath(args: []const []const u8) ?[]const u8 {
    return if (args.len == 5) args[4] else null;
}

/// Converts the model at `input` into `output_folder`: `<name>.oum` and
/// each texture its materials use at the paths they hold. With `dep_file`,
/// also lists there the files beside `input` it read.
fn writeModel(arena: std.mem.Allocator, io: std.Io, input: [:0]const u8, output_folder: []const u8, dep_file: ?[]const u8, diagnostics: *std.Io.Writer) !void {
    const name = std.fs.path.stem(input);
    const imported = try gltf_import.importFile(arena, input, name, diagnostics);
    var folder = try std.Io.Dir.cwd().createDirPathOpen(io, output_folder, .{});
    defer folder.close(io);
    var inputs: std.ArrayList([]const u8) = .empty;
    _ = try writeTextures(arena, io, folder, name, input, imported.textures, &inputs, diagnostics);
    const model_file = try std.fmt.allocPrint(arena, "{s}{s}", .{ name, core.model_format.extension });
    try folder.writeFile(io, .{ .sub_path = model_file, .data = try core.model_format.encode(arena, imported.model) });
    if (dep_file) |path| try writeDepFile(arena, io, path, output_folder, model_file, input, inputs.items);
}

/// Converts `textures` into `folder`, each to its path under `<name>/`, and
/// returns each one's average colour. Files read go in `inputs`.
fn writeTextures(
    arena: std.mem.Allocator,
    io: std.Io,
    folder: std.Io.Dir,
    name: []const u8,
    input: []const u8,
    textures: []const material_textures.Texture,
    inputs: *std.ArrayList([]const u8),
    diagnostics: *std.Io.Writer,
) ![]const [3]f32 {
    try folder.createDirPath(io, name);
    const input_folder = std.fs.path.dirname(input) orelse ".";
    const texture_colors = try arena.alloc([3]f32, textures.len);
    for (textures, texture_colors) |texture, *average| {
        var pixels = switch (texture.source) {
            .embedded => |bytes| try texture_import.decodeBytes(arena, bytes, texture.path, diagnostics),
            .file => |file| pixels: {
                try inputs.append(arena, file);
                break :pixels try texture_import.decodeFile(arena, try std.fs.path.joinZ(arena, &.{ input_folder, file }), diagnostics);
            },
        };
        average.* = pixels.averageColor();
        try folder.writeFile(io, .{ .sub_path = texture.path, .data = try texture_import.convert(arena, pixels.rgba, pixels.width, pixels.height, .{ .color_space = texture.color_space }) });
    }
    return texture_colors;
}

fn writeDepFile(arena: std.mem.Allocator, io: std.Io, path: []const u8, output_folder: []const u8, packed_file: []const u8, input: []const u8, inputs: []const []const u8) !void {
    const input_folder = std.fs.path.dirname(input) orelse ".";
    const paths = try arena.alloc([]const u8, inputs.len);
    for (paths, inputs) |*full, relative| full.* = try std.fs.path.join(arena, &.{ input_folder, relative });
    const target = try std.fs.path.join(arena, &.{ output_folder, packed_file });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try depFile(arena, target, paths) });
}
fn writeFile(io: std.Io, path: []const u8, bytes: anyerror![]const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try bytes });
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
    const texture_colors = try writeTextures(arena, io, folder, name, input, imported.textures, &inputs, diagnostics);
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
    if (dep_file) |path| try writeDepFile(arena, io, path, output_folder, map_file, input, inputs.items);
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

/// A Make rule saying `target` depends on `sources`, spaces escaped.
fn depFile(arena: std.mem.Allocator, target: []const u8, sources: []const []const u8) ![]const u8 {
    var rule: std.Io.Writer.Allocating = .init(arena);
    try writeEscaped(&rule.writer, target);
    try rule.writer.writeByte(':');
    for (sources) |source| {
        try rule.writer.writeByte(' ');
        try writeEscaped(&rule.writer, source);
    }
    try rule.writer.writeByte('\n');
    return rule.written();
}

fn writeEscaped(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |c| {
        if (c == ' ') try writer.writeByte('\\');
        try writer.writeByte(c);
    }
}

/// The flags after a texture's paths, or null when they do not parse.
fn parseTextureOptions(flags: []const []const u8) ?texture_import.Options {
    var options: texture_import.Options = .{};
    var i: usize = 0;
    while (i < flags.len) : (i += 1) {
        if (std.mem.eql(u8, flags[i], "--linear")) {
            options.color_space = .linear;
        } else if (std.mem.eql(u8, flags[i], "--quality") and i + 1 < flags.len) {
            i += 1;
            options.quality = std.fmt.parseInt(u7, flags[i], 10) catch return null;
            if (options.quality < 1 or options.quality > 100) return null;
        } else return null;
    }
    return options;
}

/// The flags after a sound's paths, or null when they do not parse.
fn parseSoundOptions(flags: []const []const u8) ?sound_import.Options {
    if (flags.len == 0) return .{};
    if (flags.len != 2 or !std.mem.eql(u8, flags[0], "--bitrate")) return null;
    const bitrate_kbps = std.fmt.parseInt(u32, flags[1], 10) catch return null;
    if (bitrate_kbps < opus_encode.bitrate_kbps_min or bitrate_kbps > opus_encode.bitrate_kbps_max) return null;
    return .{ .bitrate_kbps = bitrate_kbps };
}

test "depFile escapes spaces and lists every source" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rule = try depFile(arena.allocator(), "out/test level.oumap", &.{ "maps/a.png", "maps/my images/b.hdr" });
    try std.testing.expectEqualStrings("out/test\\ level.oumap: maps/a.png maps/my\\ images/b.hdr\n", rule);
}

test {
    _ = &acoustics;
    _ = &gltf_import;
    _ = &lighting;
    _ = @import("Bvh.zig");
    _ = @import("lightmap_bake.zig");
    _ = @import("lightmap_uv.zig");
    _ = &map_import;
    _ = &material_textures;
    _ = &opus_encode;
    _ = &sound_import;
    _ = &tangents;
    _ = &texture_import;
    _ = @import("mipmaps.zig");
}

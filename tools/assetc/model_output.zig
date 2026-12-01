//! What a model's and a map's converters write beside the packed file: the
//! textures, and the list of files read.

const std = @import("std");
const material_textures = @import("material_textures.zig");
const texture_import = @import("texture_import.zig");

/// Converts `textures` into `folder`, each to its path under `<name>/`, and
/// returns each one's average colour. Files read go in `inputs`.
pub fn writeTextures(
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

/// Writes a Make rule to `path` saying `packed_file` in `output_folder` was
/// made from `inputs`, paths beside `input`.
pub fn writeDepFile(arena: std.mem.Allocator, io: std.Io, path: []const u8, output_folder: []const u8, packed_file: []const u8, input: []const u8, inputs: []const []const u8) !void {
    const input_folder = std.fs.path.dirname(input) orelse ".";
    const paths = try arena.alloc([]const u8, inputs.len);
    for (paths, inputs) |*full, relative| full.* = try std.fs.path.join(arena, &.{ input_folder, relative });
    const target = try std.fs.path.join(arena, &.{ output_folder, packed_file });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try depFile(arena, target, paths) });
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

test "depFile escapes spaces and lists every source" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rule = try depFile(arena.allocator(), "out/test level.oumap", &.{ "maps/a.png", "maps/my images/b.hdr" });
    try std.testing.expectEqualStrings("out/test\\ level.oumap: maps/a.png maps/my\\ images/b.hdr\n", rule);
}

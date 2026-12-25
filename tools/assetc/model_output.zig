//! What a model's and a map's converters write beside the packed file: the
//! textures, and the list of files read.

const std = @import("std");
const core = @import("core");
const material_source = @import("material_source.zig");
const material_textures = @import("material_textures.zig");
const texture_import = @import("texture_import.zig");
const texture_packing = @import("texture_packing.zig");
const format = core.material_format;

/// The text of the MaterialX document beside `input`, listed in `inputs`, or
/// null when there is none.
pub fn readMaterialX(arena: std.mem.Allocator, io: std.Io, input: []const u8, inputs: *std.ArrayList([]const u8)) !?[]const u8 {
    const file = try std.fmt.allocPrint(arena, "{s}" ++ material_source.document_extension, .{std.fs.path.stem(input)});
    const path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(input) orelse ".", file });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(document_size_max)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    try inputs.append(arena, file);
    return text;
}

const document_size_max = 64 << 20;

/// Packs the textures of `set`, whose texture indices are `images.uses`, into
/// `<name>/` in `folder`. Image files read go in `inputs`.
pub fn writeTextures(
    arena: std.mem.Allocator,
    io: std.Io,
    folder: std.Io.Dir,
    name: []const u8,
    input: []const u8,
    set: format.Set,
    images: material_textures.Images,
    inputs: *std.ArrayList([]const u8),
    diagnostics: *std.Io.Writer,
) !Textures {
    try folder.createDirPath(io, name);
    const input_folder = std.fs.path.dirname(input) orelse ".";
    // Pixels are large, so each image's and texture's are freed before the next.
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const stats = try arena.alloc(texture_packing.Stats, images.images.len);
    for (images.images, stats) |image, *stat| {
        if (image.source == .file) try inputs.append(arena, image.source.file);
        stat.* = .of(try decode(scratch, image, input_folder, diagnostics));
        _ = scratch_state.reset(.retain_capacity);
    }
    const plan = try texture_packing.plan(arena, set, images, stats, name);
    for (set.materials, plan.set.materials) |asked, material| {
        if (asked.horizons_even.texture == format.none or material.horizons_even.texture != format.none) continue;
        try diagnostics.print("material '{s}': it has no relief to shadow itself, as its normal map is flat\n", .{set.string(asked.name)});
    }
    const colors = try arena.alloc([3]f32, plan.recipes.len);
    const alphas = try arena.alloc([256]f32, plan.recipes.len);
    for (plan.recipes, plan.set.textures, colors, alphas) |recipe, texture, *average, *shares| {
        const decoded = try scratch.alloc(?texture_import.Pixels, images.images.len);
        @memset(decoded, null);
        var buffer: [4]u32 = undefined;
        for (recipe.images(&buffer)) |image| decoded[image] = try decode(scratch, images.images[image], input_folder, diagnostics);
        const pixels = try recipe.make(scratch, decoded);
        average.* = pixels.averageColor();
        shares.* = pixels.alphaShares();
        const data = try texture_import.convert(scratch, pixels.rgba, pixels.width, pixels.height, .{ .color_space = recipe.color_space });
        try folder.writeFile(io, .{ .sub_path = plan.set.string(texture.path), .data = data });
        _ = scratch_state.reset(.retain_capacity);
    }
    return .{ .set = plan.set, .colors = colors, .alphas = alphas };
}

/// A file's materials and the textures written for them.
pub const Textures = struct {
    set: format.Set,
    /// Per texture, its average colour.
    colors: []const [3]f32,
    /// Per texture, the share of its pixels with each alpha.
    alphas: []const [256]f32,
};

/// Replaces the sections of `file`, a `Model` or `Map`, with `set`'s.
pub fn replaceMaterials(file: anytype, set: format.Set) void {
    inline for (@typeInfo(format.Set).@"struct".field_names) |section| @field(file, section) = @field(set, section);
}

fn decode(allocator: std.mem.Allocator, image: material_textures.Image, input_folder: []const u8, diagnostics: *std.Io.Writer) !texture_import.Pixels {
    return switch (image.source) {
        .embedded => |bytes| texture_import.decodeBytes(allocator, bytes, image.stem, diagnostics),
        .file => |file| texture_import.decodeFile(allocator, try std.fs.path.joinZ(allocator, &.{ input_folder, file }), diagnostics),
    };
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

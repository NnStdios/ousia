//! The images a model's or map's materials use, as they are found: where
//! their source bytes are, and how materials read them. `texture_packing`
//! decides what textures they become.

const std = @import("std");
const gltf = @import("gltf.zig");
const cgltf = gltf.cgltf;
const core = @import("core");
const mipmaps = @import("mipmaps.zig");
const Error = gltf.Error;
const Wrap = core.material_format.Wrap;

pub const Source = union(enum) {
    /// The encoded image (PNG or JPEG).
    embedded: []const u8,
    /// The image file, relative to the glTF's folder.
    file: []const u8,
};

pub const Image = struct {
    /// Its name, or its file's without folder and extension; may be empty.
    stem: []const u8,
    source: Source,
};

/// One way of reading an image. What an imported material's texture indices
/// index, until `texture_packing` replaces them.
pub const Use = struct {
    /// Index into `Images.images`.
    image: u32,
    /// How its RGB is encoded; alpha is always linear.
    color_space: mipmaps.ColorSpace,
    wrap_u: Wrap,
    wrap_v: Wrap,
};

/// What an import's materials use; free with `deinit`.
pub const Images = struct {
    images: []const Image = &.{},
    /// One per texture of the imported file, which has no paths yet.
    uses: []const Use = &.{},

    pub fn deinit(images: *Images, allocator: std.mem.Allocator) void {
        freeEach(allocator, images.images);
        allocator.free(images.images);
        allocator.free(images.uses);
    }
};

fn freeEach(allocator: std.mem.Allocator, images: []const Image) void {
    for (images) |image| {
        allocator.free(image.stem);
        switch (image.source) {
            inline else => |bytes| allocator.free(bytes),
        }
    }
}

/// Gathers each image and use once; free with `deinit`.
pub const Collector = struct {
    allocator: std.mem.Allocator,
    data: *const cgltf.Data,
    diagnostics: *std.Io.Writer,
    images: std.ArrayList(Image) = .empty,
    uses: std.ArrayList(Use) = .empty,
    /// Per glTF image, its entry in `images` once collected.
    collected: []?u32,

    pub fn init(allocator: std.mem.Allocator, data: *const cgltf.Data, diagnostics: *std.Io.Writer) error{OutOfMemory}!Collector {
        const collected = try allocator.alloc(?u32, data.images_count);
        @memset(collected, null);
        return .{ .allocator = allocator, .data = data, .diagnostics = diagnostics, .collected = collected };
    }

    pub fn deinit(collector: *Collector) void {
        freeEach(collector.allocator, collector.images.items);
        collector.images.deinit(collector.allocator);
        collector.uses.deinit(collector.allocator);
        collector.allocator.free(collector.collected);
    }

    /// The entry of the glTF's image `index`, which must be in range.
    pub fn gltfImage(collector: *Collector, index: usize) Error!u32 {
        if (collector.collected[index]) |entry| return entry;
        const image = &collector.data.images.?[index];
        const entry = if (image.buffer_view) |view| entry: {
            const bytes = (view.getData() orelse return gltf.fail(collector.diagnostics, "image {d}: its data is missing", .{index}))[0..view.size];
            break :entry try collector.addImage(if (image.name) |name| std.mem.span(name) else "", .embedded, bytes);
        } else entry: {
            const uri = std.mem.span(image.uri orelse return gltf.fail(collector.diagnostics, "image {d}: it has neither data nor a file", .{index}));
            if (std.mem.startsWith(u8, uri, "data:")) {
                return gltf.unsupported(collector.diagnostics, "image {d}: data: URIs are not supported; export as GLB or with separate files", .{index});
            }
            const path = try percentDecode(collector.allocator, uri);
            defer collector.allocator.free(path);
            break :entry try collector.fileImage(path);
        };
        collector.collected[index] = entry;
        return entry;
    }

    /// The entry of the image at `path`, relative to the glTF's folder.
    pub fn fileImage(collector: *Collector, path: []const u8) error{OutOfMemory}!u32 {
        for (collector.images.items, 0..) |image, i| switch (image.source) {
            .file => |file| if (std.mem.eql(u8, file, path)) return @intCast(i),
            .embedded => {},
        };
        return collector.addImage(std.fs.path.stem(path), .file, path);
    }

    /// The entry in `uses` of image entry `image` read this way.
    pub fn use(collector: *Collector, image: u32, color_space: mipmaps.ColorSpace, wrap_u: Wrap, wrap_v: Wrap) error{OutOfMemory}!u32 {
        const wanted: Use = .{ .image = image, .color_space = color_space, .wrap_u = wrap_u, .wrap_v = wrap_v };
        for (collector.uses.items, 0..) |existing, i| if (std.meta.eql(existing, wanted)) return @intCast(i);
        try collector.uses.append(collector.allocator, wanted);
        return @intCast(collector.uses.items.len - 1);
    }

    /// Hands over everything collected so far; free with `Images.deinit`.
    pub fn finish(collector: *Collector) error{OutOfMemory}!Images {
        @memset(collector.collected, null);
        const uses = try collector.uses.toOwnedSlice(collector.allocator);
        errdefer collector.allocator.free(uses);
        return .{ .images = try collector.images.toOwnedSlice(collector.allocator), .uses = uses };
    }

    fn addImage(collector: *Collector, stem: []const u8, comptime source: std.meta.Tag(Source), bytes: []const u8) error{OutOfMemory}!u32 {
        const allocator = collector.allocator;
        const owned_stem = try allocator.dupe(u8, stem);
        errdefer allocator.free(owned_stem);
        const owned_bytes = try allocator.dupe(u8, bytes);
        errdefer allocator.free(owned_bytes);
        try collector.images.append(allocator, .{ .stem = owned_stem, .source = @unionInit(Source, @tagName(source), owned_bytes) });
        return @intCast(collector.images.items.len - 1);
    }
};

/// `uri` with each `%XX` escape decoded; malformed escapes stay as they are.
/// (zmesh does not expose `cgltf_decode_uri`; see UPSTREAM.md.)
fn percentDecode(allocator: std.mem.Allocator, uri: []const u8) error{OutOfMemory}![]u8 {
    const decoded = try allocator.alloc(u8, uri.len);
    var length: usize = 0;
    var i: usize = 0;
    while (i < uri.len) : (length += 1) {
        if (escapedByte(uri, i)) |byte| {
            decoded[length] = byte;
            i += 3;
        } else {
            decoded[length] = uri[i];
            i += 1;
        }
    }
    return allocator.realloc(decoded, length);
}

/// The byte `%XX` at `uri[i..]` stands for, or null when there is no such escape.
fn escapedByte(uri: []const u8, i: usize) ?u8 {
    if (uri[i] != '%' or i + 2 >= uri.len) return null;
    const high = std.fmt.charToDigit(uri[i + 1], 16) catch return null;
    const low = std.fmt.charToDigit(uri[i + 2], 16) catch return null;
    return high * 16 + low;
}

const testing = std.testing;

test "images and uses are collected once, whichever way they are reached" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    const data = try gltf.parseBytes("{\"asset\":{\"version\":\"2.0\"},\"images\":[{\"uri\":\"tex/My%20Wall.png\"}]}", &diagnostics.writer);
    defer cgltf.free(data);
    var collector: Collector = try .init(testing.allocator, data, &diagnostics.writer);
    defer collector.deinit();
    const image = try collector.gltfImage(0);
    try testing.expectEqual(image, try collector.fileImage("tex/My Wall.png"));
    try testing.expectEqualStrings("My Wall", collector.images.items[0].stem);
    const color = try collector.use(image, .srgb, .repeat, .repeat);
    try testing.expectEqual(color, try collector.use(image, .srgb, .repeat, .repeat));
    try testing.expect(color != try collector.use(image, .linear, .repeat, .repeat));
    try testing.expect(color != try collector.use(image, .srgb, .repeat, .clamp));
    var images = try collector.finish();
    defer images.deinit(testing.allocator);
    try testing.expectEqual(3, images.uses.len);
}

test "percent escapes in image URIs are decoded, malformed ones kept" {
    for ([_][2][]const u8{
        .{ "tex/My%20Wall.png", "tex/My Wall.png" },
        .{ "a%2", "a%2" },
        .{ "%zz%41%+1", "%zzA%+1" },
        .{ "plain.png", "plain.png" },
        .{ "", "" },
    }) |case| {
        const decoded = try percentDecode(testing.allocator, case[0]);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(case[1], decoded);
    }
}

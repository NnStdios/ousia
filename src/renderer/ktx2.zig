//! KTX2 textures as `assetc` writes them (Basis Universal XUBC7 or another
//! 2D LDR Basis codec, transcoded to BC7; UASTC HDR, transcoded to BC6H; light as
//! `core.plain_ktx2` has it),
//! ready for `Renderer.createTexture`. Pure CPU work, safe on any thread, so loaders
//! run it off the main thread. Another codec replaces `basis_shim.cpp`.

const std = @import("std");
const core = @import("core");
const Texture = @import("Texture.zig");

pub const Error = error{
    /// Not a 2D Basis KTX2 file, or a level failed to transcode.
    InvalidTexture,
    /// Wider or taller than `max_dimension`.
    TooLarge,
    OutOfMemory,
};

/// Larger textures are refused before anything is allocated for them.
pub const max_dimension = 16384;

/// A transcoded texture; free with `deinit`.
pub const Image = struct {
    format: Texture.Format,
    width: u32,
    height: u32,
    /// Full size first, each `format.byteLength` of its size. Owned by the image.
    levels: [][]u8,

    pub fn deinit(image: *Image, allocator: std.mem.Allocator) void {
        for (image.levels) |level| allocator.free(level);
        allocator.free(image.levels);
        image.* = undefined;
    }

    /// The image as a texture to create; `name` is for the log. Valid while the image is.
    pub fn desc(image: *const Image, name: []const u8) Texture.Desc {
        return .{ .width = image.width, .height = image.height, .format = image.format, .levels = image.levels, .name = name };
    }
};

const Info = extern struct {
    width: u32,
    height: u32,
    level_count: u32,
    srgb: bool,
    hdr: bool,
};

extern fn ousia_ktx2_open(bytes: [*]const u8, len: u32, info: *Info) ?*anyopaque;
extern fn ousia_ktx2_transcode(handle: *anyopaque, level: u32, blocks: [*]u8, block_count: u32) bool;
extern fn ousia_ktx2_close(handle: *anyopaque) void;

/// Transcodes every level of the KTX2 file `bytes` to BC7, or BC6H when it
/// holds an HDR image; what `core.plain_ktx2` wrote stays as it is. The result is
/// allocated with `allocator`; free it with `Image.deinit`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Image {
    if (core.plain_ktx2.read(bytes)) |plain| {
        if (@max(plain.width, plain.height) > max_dimension) return error.TooLarge;
        const levels = try allocator.alloc([]u8, 1);
        errdefer allocator.free(levels);
        levels[0] = try allocator.dupe(u8, plain.texels);
        return .{ .format = .rgb9e5_float, .width = plain.width, .height = plain.height, .levels = levels };
    }
    var info: Info = undefined;
    const length = std.math.cast(u32, bytes.len) orelse return error.InvalidTexture;
    const handle = ousia_ktx2_open(bytes.ptr, length, &info) orelse return error.InvalidTexture;
    defer ousia_ktx2_close(handle);
    if (info.width == 0 or info.height == 0) return error.InvalidTexture;
    if (info.width > max_dimension or info.height > max_dimension) return error.TooLarge;
    if (info.level_count > std.math.log2_int(u32, @max(info.width, info.height)) + 1) return error.InvalidTexture;

    const format: Texture.Format = if (info.hdr) .bc6h_ufloat else if (info.srgb) .bc7_srgb else .bc7_unorm;
    const levels = try allocator.alloc([]u8, info.level_count);
    var done: usize = 0;
    errdefer {
        for (levels[0..done]) |level| allocator.free(level);
        allocator.free(levels);
    }
    for (levels, 0..) |*level, index| {
        const width = Texture.levelSize(info.width, @intCast(index));
        const height = Texture.levelSize(info.height, @intCast(index));
        level.* = try allocator.alloc(u8, format.byteLength(width, height));
        done += 1;
        const block_count: u32 = @intCast(level.len / format.blockSize());
        if (!ousia_ktx2_transcode(handle, @intCast(index), level.*.ptr, block_count)) return error.InvalidTexture;
    }
    return .{ .format = format, .width = info.width, .height = info.height, .levels = levels };
}

test "garbage and truncated files are refused" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidTexture, decode(allocator, ""));
    try std.testing.expectError(error.InvalidTexture, decode(allocator, "not a texture at all, just some bytes"));
    const identifier = [_]u8{ 0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, '\r', '\n', 0x1A, '\n' };
    var header: [80]u8 = @splat(0);
    @memcpy(header[0..identifier.len], &identifier);
    try std.testing.expectError(error.InvalidTexture, decode(allocator, &header));
}

test "light that was stored as it is comes back so" {
    const allocator = std.testing.allocator;
    const file = try core.plain_ktx2.write(allocator, &.{ core.shared_exponent.pack(.{ 1, 0.5, 0.25 }), 0 }, 2, 1);
    defer allocator.free(file);
    var image = try decode(allocator, file);
    defer image.deinit(allocator);
    try std.testing.expectEqual(.rgb9e5_float, image.format);
    try std.testing.expectEqual(image.format.byteLength(2, 1), image.levels[0].len);
    try std.testing.expectEqual([3]f32{ 1, 0.5, 0.25 }, core.shared_exponent.unpack(std.mem.readInt(u32, image.levels[0][0..4], .little)));
}

test "a texture from assetc decodes to a full BC7 chain" {
    var image = try decode(std.testing.allocator, @import("test_texture").data);
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqual(Texture.Format.bc7_srgb, image.format);
    try std.testing.expectEqual(@as(u32, 64), image.width);
    try std.testing.expectEqual(@as(u32, 64), image.height);
    try std.testing.expectEqual(@as(usize, 7), image.levels.len);
    for (image.levels, 0..) |level, index| {
        const size = Texture.levelSize(64, @intCast(index));
        try std.testing.expectEqual(image.format.byteLength(size, size), level.len);
    }
}

//! A handle to a texture the renderer owns: an index plus a generation, so
//! a handle kept after `Renderer.destroyTexture` is detected instead of
//! drawing whatever reused its slot. Plain data; copy it freely.

const std = @import("std");
const zpool = @import("zpool");

/// Create with `Renderer.createTexture`, free with `Renderer.destroyTexture`.
pub const Texture = @This();

/// Index bits plus generation bits; 4096 live textures at most.
pub const Handle = zpool.Handle(index_bits, generation_bits, Texture);

/// Bits of `Handle` that pick the slot; the backend sizes its pool with these.
pub const index_bits = 12;
/// Bits of `Handle` that tell reuses of one slot apart.
pub const generation_bits = 32 - index_bits;

/// How many textures can be alive at once.
pub const max_count: u32 = Handle.max_count;

/// Pixel layouts the renderer uploads.
pub const Format = enum {
    /// Colour images, four bytes R first: sRGB-encoded, sampled as linear.
    rgba8_srgb,
    /// Data images (masks, normal maps), four bytes R first: sampled as stored.
    rgba8_unorm,
    /// One byte of coverage (glyphs, masks): sampled as white with that
    /// alpha, so a quad's colour tints it.
    r8_coverage,
    /// Colour images as BC7 blocks: sRGB-encoded, sampled as linear.
    bc7_srgb,
    /// Data images as BC7 blocks: sampled as stored.
    bc7_unorm,
    /// Linear HDR colour (lightmaps) as BC6H blocks, unsigned: RGB, no alpha.
    bc6h_ufloat,

    /// Pixels along each side of one block: 4 for block-compressed formats, else 1.
    pub fn blockDimension(format: Format) u32 {
        return switch (format) {
            .rgba8_srgb, .rgba8_unorm, .r8_coverage => 1,
            .bc7_srgb, .bc7_unorm, .bc6h_ufloat => 4,
        };
    }

    /// Bytes per block (per pixel for formats that are not block-compressed).
    pub fn blockSize(format: Format) u32 {
        return switch (format) {
            .rgba8_srgb, .rgba8_unorm => 4,
            .r8_coverage => 1,
            .bc7_srgb, .bc7_unorm, .bc6h_ufloat => 16,
        };
    }

    /// Bytes of a `width` x `height` image; partial blocks at the edges count whole.
    pub fn byteLength(format: Format, width: u32, height: u32) usize {
        const dimension = format.blockDimension();
        const blocks_x = (width + dimension - 1) / dimension;
        const blocks_y = (height + dimension - 1) / dimension;
        return @as(usize, blocks_x) * blocks_y * format.blockSize();
    }
};

/// A rectangle of one mip level to replace, in that level's pixels, origin top-left.
pub const Region = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
    level: u32 = 0,
};

/// What to create: the full-size image first, then each smaller mip level
/// (half the size of the one before, rounded down, at least 1).
/// Block-compressed formats store whole blocks, rows of blocks top first.
pub const Desc = struct {
    width: u32,
    height: u32,
    format: Format,
    /// Tightly packed rows, top row first; at least one level, each
    /// `Format.byteLength` of its size.
    levels: []const []const u8,
    /// For the log.
    name: []const u8,
};

handle: Handle,

/// The width or height of mip `level` for a base size of `size` pixels.
pub fn levelSize(size: u32, level: u32) u32 {
    return @max(1, size >> @intCast(level));
}

test "byteLength counts partial edge blocks whole" {
    try std.testing.expectEqual(@as(usize, 5 * 3 * 4), Format.rgba8_srgb.byteLength(5, 3));
    try std.testing.expectEqual(@as(usize, 2 * 1 * 16), Format.bc7_srgb.byteLength(5, 3));
    try std.testing.expectEqual(@as(usize, 16), Format.bc7_unorm.byteLength(1, 1));
    try std.testing.expectEqual(@as(usize, 64 * 64 * 16), Format.bc7_unorm.byteLength(256, 256));
}

test "levelSize halves per level and stops at one" {
    try std.testing.expectEqual(@as(u32, 256), levelSize(256, 0));
    try std.testing.expectEqual(@as(u32, 128), levelSize(256, 1));
    try std.testing.expectEqual(@as(u32, 2), levelSize(5, 1));
    try std.testing.expectEqual(@as(u32, 1), levelSize(5, 3));
    try std.testing.expectEqual(@as(u32, 1), levelSize(256, 31));
}

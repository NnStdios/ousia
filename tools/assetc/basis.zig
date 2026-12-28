//! Basis Universal encoding behind `basis_shim.cpp`, written as KTX2 files:
//! XUBC7 for colour and data images (BC7 blocks, supercompressed per
//! level). Replacing the codec means replacing the shim; callers only see
//! the file's bytes.

const std = @import("std");

pub const Options = struct {
    /// Colour images: perceptual error weights and the sRGB transfer function.
    srgb: bool,
    /// 100 keeps every BC7 block exactly (XUBC7's lossless mode); lower
    /// values give up quality for a smaller file.
    quality: u7,
    /// Effort of the bc7e encoder that makes the BC7 blocks, 0 to 6.
    bc7_level: u3,
};

pub const Error = error{ EncodeFailed, OutOfMemory };

extern fn ousia_basis_encode_xubc7(levels: [*]const [*]const u8, level_count: u32, width: u32, height: u32, srgb: bool, quality: c_int, bc7_level: c_int, out: *?[*]u8, out_len: *usize) bool;
extern fn ousia_basis_free(bytes: ?[*]u8) void;
extern fn ousia_basis_unpack_rgba(ktx2: [*]const u8, len: u32, level: u32, rgba: [*]u8, pixel_count: u32) bool;

/// Encodes the mip chain `levels` (full size first, each four bytes per
/// pixel, rows top first, sides halving down to at least 1) into a KTX2
/// file. The caller owns the result.
pub fn encode(allocator: std.mem.Allocator, levels: []const []const u8, width: u32, height: u32, options: Options) Error![]u8 {
    std.debug.assert(levels.len > 0 and levels[0].len == @as(usize, width) * height * 4);
    std.debug.assert(options.quality >= 1 and options.quality <= 100 and options.bc7_level <= 6);
    const pointers = try allocator.alloc([*]const u8, levels.len);
    defer allocator.free(pointers);
    for (pointers, levels) |*pointer, level| pointer.* = level.ptr;

    var out: ?[*]u8 = null;
    var out_len: usize = 0;
    defer ousia_basis_free(out);
    if (!ousia_basis_encode_xubc7(pointers.ptr, @intCast(levels.len), width, height, options.srgb, options.quality, options.bc7_level, &out, &out_len)) {
        return error.EncodeFailed;
    }
    return allocator.dupe(u8, out.?[0..out_len]);
}

/// Unpacks mip `level` of a KTX2 file to `rgba` (four bytes per pixel of
/// that level); false when the file or level is invalid. For tests.
pub fn unpackRgba(ktx2: []const u8, level: u32, rgba: []u8) bool {
    return ousia_basis_unpack_rgba(ktx2.ptr, @intCast(ktx2.len), level, rgba.ptr, @intCast(rgba.len / 4));
}

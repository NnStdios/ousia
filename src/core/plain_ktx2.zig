//! KTX2 files that hold one image as it is, in `shared_exponent` colours: for
//! light, whose few texels cover much each, so that what block compression
//! does to their colours would be seen all over.

const std = @import("std");

const identifier = [_]u8{ 0xAB, 'K', 'T', 'X', ' ', '2', '0', 0xBB, '\r', '\n', 0x1A, '\n' };
/// `VK_FORMAT_E5B9G9R9_UFLOAT_PACK32`.
const vulkan_format = 123;
const texel_size = 4;
/// Larger ones are refused, texels.
const side_most = 1 << 16;

/// Little-endian, as the file has it.
const Header = extern struct {
    identifier: [12]u8 = identifier,
    vulkan_format: u32 = vulkan_format,
    type_size: u32 = texel_size,
    width: u32,
    height: u32,
    depth: u32 = 0,
    layers: u32 = 0,
    faces: u32 = 1,
    levels: u32 = 1,
    supercompression: u32 = 0,
    descriptor_offset: u32 = @sizeOf(Header),
    descriptor_length: u32 = @sizeOf(Descriptor),
    key_values_offset: u32 = 0,
    key_values_length: u32 = 0,
    global_offset: [2]u32 = @splat(0),
    global_length: [2]u32 = @splat(0),
    level_offset: [2]u32 = .{ image_start, 0 },
    level_length: [2]u32,
    level_length_unpacked: [2]u32,
};

/// Khronos' basic data format descriptor for the format.
const Descriptor = extern struct {
    total_size: u32 = @sizeOf(Descriptor),
    vendor_and_type: u32 = 0,
    version_and_size: u32 = 2 | (@sizeOf(Descriptor) - 4) << 16,
    /// RGB, BT.709, linear.
    color: u32 = 1 | 1 << 8 | 1 << 16,
    texel_block: u32 = 0,
    bytes_of_planes: [2]u32 = .{ texel_size, 0 },
    samples: [6][4]u32 = .{
        mantissa(0), exponent(0),
        mantissa(1), exponent(1),
        mantissa(2), exponent(2),
    },

    fn mantissa(channel: u32) [4]u32 {
        return .{ channel * 9 | 8 << 16 | channel << 24, 0, 0, 8448 };
    }

    fn exponent(channel: u32) [4]u32 {
        return .{ 27 | 4 << 16 | (channel | 0x20) << 24, 0, 15, 31 };
    }
};

const image_start = @sizeOf(Header) + @sizeOf(Descriptor);

/// A file with the image `texels`, rows top first. The caller owns it.
pub fn write(allocator: std.mem.Allocator, texels: []const u32, width: u32, height: u32) error{OutOfMemory}![]u8 {
    std.debug.assert(texels.len == @as(usize, width) * height);
    const length: u32 = @intCast(texels.len * texel_size);
    const header: Header = .{ .width = width, .height = height, .level_length = .{ length, 0 }, .level_length_unpacked = .{ length, 0 } };
    return std.mem.concat(allocator, u8, &.{ std.mem.asBytes(&header), std.mem.asBytes(&Descriptor{}), std.mem.sliceAsBytes(texels) });
}

/// What a file holds; `texels` is a part of its bytes, `shared_exponent` colours, rows top first.
pub const Image = struct { width: u32, height: u32, texels: []const u8 };

/// Null when `file` is not one of these, or is cut short.
pub fn read(file: []const u8) ?Image {
    if (file.len < image_start) return null;
    const header = std.mem.bytesToValue(Header, file[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &header.identifier, &identifier) or header.vulkan_format != vulkan_format) return null;
    if (header.supercompression != 0 or header.levels != 1 or header.faces != 1 or header.layers > 1 or header.depth > 1) return null;
    if (header.width == 0 or header.height == 0 or @max(header.width, header.height) > side_most or header.level_offset[1] != 0) return null;
    const start = header.level_offset[0];
    const length = @as(u64, header.width) * header.height * texel_size;
    if (start > file.len or length > file.len - start) return null;
    return .{ .width = header.width, .height = header.height, .texels = file[start..][0..@intCast(length)] };
}

const testing = std.testing;

test "an image comes back as it was, and one that is cut short does not" {
    const texels = [_]u32{ 1, 2, 3, 4, 5, 0xffffffff };
    const file = try write(testing.allocator, &texels, 3, 2);
    defer testing.allocator.free(file);
    const image = read(file).?;
    try testing.expectEqual(3, image.width);
    try testing.expectEqual(2, image.height);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&texels), image.texels);
    for (0..file.len) |length| try testing.expectEqual(null, read(file[0..length]));
}

test "sizes that would run past the file or a number's end are refused" {
    const file = try write(testing.allocator, &.{7}, 1, 1);
    defer testing.allocator.free(file);
    std.mem.writeInt(u32, file[@offsetOf(Header, "width")..][0..4], std.math.maxInt(u32), .little);
    std.mem.writeInt(u32, file[@offsetOf(Header, "height")..][0..4], std.math.maxInt(u32), .little);
    try testing.expectEqual(null, read(file));
}

comptime {
    std.debug.assert(@sizeOf(Header) == 104 and @sizeOf(Descriptor) == 124);
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

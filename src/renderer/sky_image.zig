//! Equirectangular sky images on the CPU, for `Sky.Image`: reading Radiance
//! HDR (`.hdr`) files, building the mip chain the sky's light is measured
//! from, and finding (and optionally taking out) the sun an image holds.
//! Images are +Y up with their middle column facing +Z, as `Sky.Image` draws
//! them. Any thread.

const std = @import("std");
const core = @import("core");
const Texture = @import("Texture.zig");

const Vec3 = core.math.Vec3;

/// Linear RGB pixels, rows top first. Free with `deinit`.
pub const Image = struct {
    width: u32,
    height: u32,
    pixels: [][3]f32,

    pub fn deinit(image: *Image, allocator: std.mem.Allocator) void {
        allocator.free(image.pixels);
        image.* = undefined;
    }

    /// The unit direction the middle of pixel (`x`, `y`) looks along.
    pub fn direction(image: Image, x: u32, y: u32) Vec3 {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(image.width));
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(image.height));
        return directionAt(u, v);
    }

    /// Solid angle of one pixel in row `y`, steradians.
    fn pixelSolidAngle(image: Image, y: u32) f32 {
        const height: f32 = @floatFromInt(image.height);
        const theta = (@as(f32, @floatFromInt(y)) + 0.5) / height * std.math.pi;
        return 2 * std.math.pi / @as(f32, @floatFromInt(image.width)) * std.math.pi / height * @sin(theta);
    }
};

pub const DecodeError = error{ InvalidImage, UnsupportedImage, ImageTooLarge } || std.mem.Allocator.Error;

/// The largest width or height `decodeRadiance` accepts.
pub const dimension_max = 16384;

/// The unit direction at (`u`, `v`) of an equirectangular image, both 0 to 1
/// from its top-left corner.
pub fn directionAt(u: f32, v: f32) Vec3 {
    const phi = (u - 0.5) * 2 * std.math.pi;
    const theta = v * std.math.pi;
    return .{ .x = @sin(theta) * @sin(phi), .y = @cos(theta), .z = @sin(theta) * @cos(phi) };
}

/// Reads a Radiance HDR file (RGBE, flat or run-length encoded, rows top
/// first as `-Y height +X width`). The result is allocated with `allocator`.
pub fn decodeRadiance(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Image {
    var reader: Reader = .{ .bytes = bytes };
    const magic = reader.line() orelse return error.InvalidImage;
    if (!std.mem.startsWith(u8, magic, "#?")) return error.InvalidImage;
    while (true) {
        const header = reader.line() orelse return error.InvalidImage;
        if (header.len == 0) break;
        if (std.mem.startsWith(u8, header, "FORMAT=") and !std.mem.eql(u8, header, "FORMAT=32-bit_rle_rgbe")) return error.UnsupportedImage;
    }
    const size = try parseSize(reader.line() orelse return error.InvalidImage);
    const pixels = try allocator.alloc([3]f32, @as(usize, size.width) * size.height);
    errdefer allocator.free(pixels);
    const row = try allocator.alloc([4]u8, size.width);
    defer allocator.free(row);
    for (0..size.height) |y| {
        try reader.scanline(row);
        for (row, pixels[y * size.width ..][0..size.width]) |rgbe, *pixel| pixel.* = fromRgbe(rgbe);
    }
    return .{ .width = size.width, .height = size.height, .pixels = pixels };
}

const Size = struct { width: u32, height: u32 };

fn parseSize(text: []const u8) DecodeError!Size {
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    const y_axis = words.next() orelse return error.InvalidImage;
    const height = std.fmt.parseInt(u32, words.next() orelse return error.InvalidImage, 10) catch return error.InvalidImage;
    const x_axis = words.next() orelse return error.InvalidImage;
    const width = std.fmt.parseInt(u32, words.next() orelse return error.InvalidImage, 10) catch return error.InvalidImage;
    if (!std.mem.eql(u8, y_axis, "-Y") or !std.mem.eql(u8, x_axis, "+X")) return error.UnsupportedImage;
    if (width == 0 or height == 0) return error.InvalidImage;
    if (width > dimension_max or height > dimension_max) return error.ImageTooLarge;
    return .{ .width = width, .height = height };
}

/// As stb_image reads it: the mantissa bytes times 2^(exponent - 136).
fn fromRgbe(rgbe: [4]u8) [3]f32 {
    if (rgbe[3] == 0) return @splat(0);
    const scale = std.math.ldexp(@as(f32, 1), @as(i32, rgbe[3]) - 136);
    return .{ @as(f32, @floatFromInt(rgbe[0])) * scale, @as(f32, @floatFromInt(rgbe[1])) * scale, @as(f32, @floatFromInt(rgbe[2])) * scale };
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn line(reader: *Reader) ?[]const u8 {
        const rest = reader.bytes[reader.at..];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
        reader.at += end + 1;
        return rest[0..end];
    }

    fn byte(reader: *Reader) DecodeError!u8 {
        if (reader.at >= reader.bytes.len) return error.InvalidImage;
        defer reader.at += 1;
        return reader.bytes[reader.at];
    }

    /// One row of `row.len` pixels: run-length encoded per channel when it
    /// starts with 2, 2 and its width, else flat.
    fn scanline(reader: *Reader, row: [][4]u8) DecodeError!void {
        const rest = reader.bytes[reader.at..];
        const encoded = row.len >= 8 and row.len < 0x8000 and rest.len >= 4 and rest[0] == 2 and rest[1] == 2 and rest[2] & 0x80 == 0;
        if (!encoded) {
            for (row) |*pixel| {
                for (pixel) |*channel| channel.* = try reader.byte();
            }
            return;
        }
        if ((@as(usize, rest[2]) << 8 | rest[3]) != row.len) return error.InvalidImage;
        reader.at += 4;
        for (0..4) |channel| {
            var x: usize = 0;
            while (x < row.len) {
                const count = try reader.byte();
                if (count > 128) {
                    const run = count - 128;
                    if (x + run > row.len) return error.InvalidImage;
                    const value = try reader.byte();
                    for (row[x..][0..run]) |*pixel| pixel[channel] = value;
                    x += run;
                } else {
                    if (count == 0 or x + count > row.len) return error.InvalidImage;
                    for (row[x..][0..count]) |*pixel| pixel[channel] = try reader.byte();
                    x += count;
                }
            }
        }
    }
};

/// The image and every smaller mip level down to 1x1, as
/// `Texture.Format.rgba16_float` bytes for `Texture.Desc.levels`. Each
/// level is the area average of the one before, made from full-precision
/// values, so light too bright for a half float at the top level still
/// counts in the smaller ones. Free with `freeLevels`.
pub fn mipChain(allocator: std.mem.Allocator, image: Image) std.mem.Allocator.Error![][]u8 {
    const count = Texture.levelsOf(@max(image.width, image.height));
    const levels = try allocator.alloc([]u8, count);
    var made: usize = 0;
    errdefer freeLevels(allocator, levels[0..made]);
    var current = image;
    var owned: ?[][3]f32 = null;
    defer if (owned) |pixels| allocator.free(pixels);
    for (levels, 0..) |*level, i| {
        if (i > 0) {
            const smaller = try halve(allocator, current);
            if (owned) |pixels| allocator.free(pixels);
            owned = smaller.pixels;
            current = smaller;
        }
        level.* = try toHalfFloats(allocator, current);
        made += 1;
    }
    return levels;
}

/// Frees what `mipChain` returned.
pub fn freeLevels(allocator: std.mem.Allocator, levels: []const []u8) void {
    for (levels) |level| allocator.free(level);
    allocator.free(levels);
}

fn halve(allocator: std.mem.Allocator, image: Image) std.mem.Allocator.Error!Image {
    const width = Texture.levelSize(image.width, 1);
    const height = Texture.levelSize(image.height, 1);
    const pixels = try allocator.alloc([3]f32, @as(usize, width) * height);
    for (0..height) |y| {
        const y0 = y * image.height / height;
        const y1 = @max(y0 + 1, (y + 1) * image.height / height);
        for (0..width) |x| {
            const x0 = x * image.width / width;
            const x1 = @max(x0 + 1, (x + 1) * image.width / width);
            var sum: @Vector(3, f32) = @splat(0);
            for (y0..y1) |source_y| {
                for (x0..x1) |source_x| sum += image.pixels[source_y * image.width + source_x];
            }
            const area: f32 = @floatFromInt((y1 - y0) * (x1 - x0));
            pixels[y * width + x] = sum / @as(@Vector(3, f32), @splat(area));
        }
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

/// The largest value a half float holds.
const half_float_max = 65504;

fn toHalfFloats(allocator: std.mem.Allocator, image: Image) std.mem.Allocator.Error![]u8 {
    const bytes = try allocator.alloc(u8, image.pixels.len * 8);
    const halves = std.mem.bytesAsSlice(f16, bytes);
    for (image.pixels, 0..) |pixel, i| {
        for (0..3) |c| halves[i * 4 + c] = @floatCast(std.math.clamp(pixel[c], 0, half_float_max));
        halves[i * 4 + 3] = 1;
    }
    return bytes;
}

/// A sun found in an image, in the image's own directions (turn it with
/// `Sky.Image.rotation` to place it in the world).
pub const Sun = struct {
    /// Unit length, toward the sun's centre of light.
    direction: Vec3,
    /// Linear RGB light the sun adds above `edge`, as `Sky.Sun.illuminance`.
    illuminance: [3]f32,
    /// The disc's size, degrees: where it is over half its peak brightness,
    /// and at least a real sun's.
    angular_diameter_degrees: f32,
    /// The image's colour at the sun's edge: `removeSun` clips the sun to it,
    /// so what is left blends into the glow around.
    edge: [3]f32,
    /// Pixels brighter than `edge` within `reach_cos` of `direction` are the sun.
    threshold: f32,
    reach_cos: f32,
};

/// How much brighter than the sky around it a spot must peak to count as a sun.
const sun_contrast_min = 50;
/// The least share of the light the whole sky gives a surface facing the
/// spot that the spot must give, so a lone hot pixel or a lamp is no sun.
const sun_share_min = 0.1;
/// The ring the sky around the spot is measured over, for the contrast
/// test, degrees from the brightest pixel.
const surroundings_inner_degrees = 6;
const surroundings_outer_degrees = 12;
/// The sun reaches this many disc radii from its centre, and at least
/// `sun_reach_degrees_min`; its edge colour is the glow from there out to twice as far.
const sun_reach_radii = 2;
const sun_reach_degrees_min = 1;
const real_sun_diameter_degrees = 0.53;

/// The image's sun: its brightest spot, if that is a compact light far
/// brighter than the sky around it that gives a fair share of the sky's
/// light; null for overcast, indoor, and night images without one.
pub fn findSun(image: Image) ?Sun {
    var peak_index: usize = 0;
    var peak: f32 = 0;
    var sky_light: f32 = 0;
    for (0..image.height) |y| {
        const solid_angle = image.pixelSolidAngle(@intCast(y));
        for (image.pixels[y * image.width ..][0..image.width], y * image.width..) |pixel, i| {
            const brightness = luminance(pixel);
            sky_light += brightness * solid_angle;
            if (brightness > peak) {
                peak = brightness;
                peak_index = i;
            }
        }
    }
    if (peak <= 0) return null;
    const width: u32 = image.width;
    const peak_direction = image.direction(@intCast(peak_index % width), @intCast(peak_index / width));
    const surroundings = meanBetween(image, peak_direction, surroundings_inner_degrees, surroundings_outer_degrees) orelse return null;
    if (peak < sun_contrast_min * @max(luminance(surroundings), 1e-6)) return null;

    // The disc is where the spot is over half its peak.
    var disc_area: f32 = 0;
    var it = Around.init(image, peak_direction, @cos(std.math.degreesToRadians(@as(f32, surroundings_inner_degrees))));
    while (it.next()) |p| {
        if (luminance(image.pixels[p.index]) > peak / 2) disc_area += p.solid_angle;
    }
    const diameter = angularDiameter(disc_area);
    const reach_degrees = @max(sun_reach_radii * diameter / 2, sun_reach_degrees_min);
    const edge = meanBetween(image, peak_direction, reach_degrees, 2 * reach_degrees) orelse surroundings;
    const threshold = luminance(edge);
    const reach_cos = @cos(std.math.degreesToRadians(reach_degrees));

    var light: @Vector(3, f32) = @splat(0);
    var centre: Vec3 = .zero;
    it = Around.init(image, peak_direction, reach_cos);
    while (it.next()) |p| {
        const pixel = image.pixels[p.index];
        if (luminance(pixel) <= threshold) continue;
        const excess = @max(@as(@Vector(3, f32), pixel) - @as(@Vector(3, f32), edge), @as(@Vector(3, f32), @splat(0)));
        light += excess * @as(@Vector(3, f32), @splat(p.solid_angle));
        centre = centre.add(p.direction.scale(luminance(excess) * p.solid_angle));
    }
    // A sky of even brightness L sums to 4 pi L over the sphere and gives a surface pi L.
    if (luminance(light) < sun_share_min * sky_light / 4) return null;
    return .{
        .direction = if (centre.length() > 0) centre.normalized() else peak_direction,
        .illuminance = light,
        .angular_diameter_degrees = @max(diameter, real_sun_diameter_degrees),
        .edge = edge,
        .threshold = threshold,
        .reach_cos = reach_cos,
    };
}

/// Clips `sun` (from `findSun` on `image`) to its edge's colour, taking
/// out the light `Sun.illuminance` counts, so it is not counted twice when
/// a `Sky.Sun` follows it.
/// The mean colour of `image` between `inner` and `outer` degrees from
/// `direction`, or null when no pixel lies there.
fn meanBetween(image: Image, direction: Vec3, inner: f32, outer: f32) ?[3]f32 {
    const inner_cos = @cos(std.math.degreesToRadians(inner));
    var sum: @Vector(3, f32) = @splat(0);
    var weight: f32 = 0;
    var it = Around.init(image, direction, @cos(std.math.degreesToRadians(outer)));
    while (it.next()) |p| {
        if (p.cos >= inner_cos) continue;
        sum += @as(@Vector(3, f32), image.pixels[p.index]) * @as(@Vector(3, f32), @splat(p.solid_angle));
        weight += p.solid_angle;
    }
    if (weight <= 0) return null;
    return sum / @as(@Vector(3, f32), @splat(weight));
}

/// The angle across a round patch of `solid_angle` steradians, degrees.
fn angularDiameter(solid_angle: f32) f32 {
    return 2 * std.math.radiansToDegrees(std.math.acos(std.math.clamp(1 - solid_angle / (2 * std.math.pi), -1, 1)));
}

pub fn removeSun(image: Image, sun: Sun) void {
    var it = Around.init(image, sun.direction, sun.reach_cos);
    while (it.next()) |p| {
        const pixel = &image.pixels[p.index];
        if (luminance(pixel.*) > sun.threshold) pixel.* = @min(@as(@Vector(3, f32), pixel.*), @as(@Vector(3, f32), sun.edge));
    }
}

fn luminance(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

/// The pixels within an angle of a direction, visiting only the rows that can hold them.
const Around = struct {
    image: Image,
    centre: Vec3,
    min_cos: f32,
    y: u32,
    y_end: u32,
    x: u32 = 0,

    const Pixel = struct { index: usize, direction: Vec3, cos: f32, solid_angle: f32 };

    fn init(image: Image, centre: Vec3, min_cos: f32) Around {
        const height: f32 = @floatFromInt(image.height);
        const theta = std.math.acos(std.math.clamp(centre.y, -1, 1));
        const reach = std.math.acos(min_cos);
        const top = @max(0, @floor((theta - reach) / std.math.pi * height));
        const bottom = @min(height, @ceil((theta + reach) / std.math.pi * height) + 1);
        return .{ .image = image, .centre = centre, .min_cos = min_cos, .y = @intFromFloat(top), .y_end = @intFromFloat(bottom) };
    }

    fn next(it: *Around) ?Pixel {
        while (it.y < it.y_end) {
            while (it.x < it.image.width) {
                const x = it.x;
                it.x += 1;
                const direction = it.image.direction(x, it.y);
                const cos = direction.dot(it.centre);
                if (cos >= it.min_cos) return .{ .index = @as(usize, it.y) * it.image.width + x, .direction = direction, .cos = cos, .solid_angle = it.image.pixelSolidAngle(it.y) };
            }
            it.x = 0;
            it.y += 1;
        }
        return null;
    }
};

const testing = std.testing;

test "a Radiance file reads flat and run-length encoded rows alike" {
    // Two flat pixels: mantissas over 128 with exponent 129 give (1, 0.5, 0.25), then black.
    const flat = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 1 +X 2\n" ++ [_]u8{ 128, 64, 32, 129, 0, 0, 0, 0 };
    var image = try decodeRadiance(testing.allocator, flat);
    defer image.deinit(testing.allocator);
    try testing.expectEqual([3]f32{ 1, 0.5, 0.25 }, image.pixels[0]);
    try testing.expectEqual([3]f32{ 0, 0, 0 }, image.pixels[1]);

    // Eight pixels per channel: a run of 8 for red, then literal runs and mixes.
    const header = "#?RADIANCE\n\n-Y 1 +X 8\n";
    const row = [_]u8{ 2, 2, 0, 8 } ++
        [_]u8{ 128 + 8, 128 } ++
        [_]u8{ 8, 0, 1, 2, 3, 4, 5, 6, 7 } ++
        [_]u8{ 128 + 4, 32, 4, 32, 32, 32, 32 } ++
        [_]u8{ 128 + 8, 129 };
    var encoded = try decodeRadiance(testing.allocator, header ++ row);
    defer encoded.deinit(testing.allocator);
    try testing.expectEqual([3]f32{ 1, 0, 0.25 }, encoded.pixels[0]);
    try testing.expectEqual([3]f32{ 1, 7.0 / 128.0, 0.25 }, encoded.pixels[7]);
}

test "a truncated, overlong, or sideways Radiance file is refused" {
    try testing.expectError(error.InvalidImage, decodeRadiance(testing.allocator, "#?RADIANCE\n\n-Y 1 +X 2\n" ++ [_]u8{ 128, 64, 32 }));
    const overlong = "#?RADIANCE\n\n-Y 1 +X 8\n" ++ [_]u8{ 2, 2, 0, 8, 128 + 9, 1 };
    try testing.expectError(error.InvalidImage, decodeRadiance(testing.allocator, overlong));
    try testing.expectError(error.UnsupportedImage, decodeRadiance(testing.allocator, "#?RADIANCE\n\n+Y 1 +X 1\n" ++ [_]u8{ 1, 1, 1, 128 }));
    try testing.expectError(error.UnsupportedImage, decodeRadiance(testing.allocator, "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n" ++ [_]u8{ 1, 1, 1, 128 }));
    try testing.expectError(error.InvalidImage, decodeRadiance(testing.allocator, "P6\n1 1\n255\n"));
}

test "an image's middle column faces +Z and its top row looks up" {
    const middle = directionAt(0.5, 0.5);
    try testing.expectApproxEqAbs(1, middle.z, 1e-6);
    try testing.expectApproxEqAbs(1, directionAt(0.25, 0.5).x * -1, 1e-6);
    try testing.expectApproxEqAbs(1, directionAt(0.3, 0).y, 1e-6);
}

fn testSky(allocator: std.mem.Allocator, width: u32, height: u32, sky: [3]f32) !Image {
    const pixels = try allocator.alloc([3]f32, @as(usize, width) * height);
    @memset(pixels, sky);
    return .{ .width = width, .height = height, .pixels = pixels };
}

test "mip levels keep a sun brighter than a half float holds" {
    var image = try testSky(testing.allocator, 4, 2, @splat(0));
    defer image.deinit(testing.allocator);
    image.pixels[0] = @splat(200000);
    const levels = try mipChain(testing.allocator, image);
    defer freeLevels(testing.allocator, levels);
    try testing.expectEqual(3, levels.len);
    try testing.expectEqual(4 * 2 * 8, levels[0].len);
    try testing.expectEqual(half_float_max, std.mem.bytesAsSlice(f16, levels[0])[0]);
    const smallest = std.mem.bytesAsSlice(f16, levels[2]);
    try testing.expectApproxEqRel(200000.0 / 8.0, @as(f32, smallest[0]), 1e-3);
    try testing.expectEqual(1, smallest[3]);
}

test "a bright spot is found as the sun, with its light and direction" {
    var image = try testSky(testing.allocator, 512, 256, .{ 0.2, 0.3, 0.5 });
    defer image.deinit(testing.allocator);
    const x = 128;
    const y = 64;
    image.pixels[y * 512 + x] = .{ 5000, 4000, 3000 };
    const sun = findSun(image).?;
    const want = image.direction(x, y);
    try testing.expect(sun.direction.dot(want) > 0.9999);
    const solid_angle = image.pixelSolidAngle(y);
    try testing.expectApproxEqRel((5000 - 0.2) * solid_angle, sun.illuminance[0], 1e-3);
    try testing.expectApproxEqAbs(0.2, sun.edge[0], 1e-4);
    try testing.expect(sun.angular_diameter_degrees >= real_sun_diameter_degrees and sun.angular_diameter_degrees < 1);
    removeSun(image, sun);
    try testing.expectEqual(sun.edge, image.pixels[y * 512 + x]);
    try testing.expectEqual(null, findSun(image));
}

test "a hot pixel too faint to light anything is no sun" {
    var image = try testSky(testing.allocator, 512, 256, @splat(1));
    defer image.deinit(testing.allocator);
    image.pixels[64 * 512 + 128] = @splat(100);
    try testing.expectEqual(null, findSun(image));
}

test "an overcast sky has no sun" {
    var image = try testSky(testing.allocator, 256, 128, .{ 0.5, 0.5, 0.5 });
    defer image.deinit(testing.allocator);
    for (image.pixels[0 .. 256 * 32]) |*pixel| pixel.* = @splat(3);
    try testing.expectEqual(null, findSun(image));
}

test "a sun on the wrap-around is found whole" {
    var image = try testSky(testing.allocator, 512, 256, @splat(0.1));
    defer image.deinit(testing.allocator);
    image.pixels[100 * 512 + 0] = @splat(1000);
    image.pixels[100 * 512 + 511] = @splat(1000);
    const sun = findSun(image).?;
    const between = directionAt(0, (100.0 + 0.5) / 256.0);
    try testing.expect(sun.direction.dot(between) > 0.9999);
}

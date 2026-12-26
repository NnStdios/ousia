//! From which sides each spot of a map can be reached from the open air,
//! straight and unblocked: what `assetc` writes as `<map>/openness.ouop`
//! beside the map's `.oumap`, and what any other tool may write instead. For
//! what comes in with the wind, such as snow, dust, or rain. The spots are the
//! texels of the map's lightmap (`Vertex.lightmap_uv`). What is solid and
//! never opens is in the way; doors, lifts, and what can be walked through
//! are not. A map without a lightmap has no such file.

const std = @import("std");
const packed_sections = @import("packed_sections.zig");
const math = @import("math.zig");

const Vec3 = math.Vec3;

pub const magic = "OUOP".*;

/// Bumped whenever the layout or the sides change; `decode` refuses any other version.
pub const version: u16 = 1;

/// Name of the file in the map's folder.
pub const file_name = "openness.ouop";

/// How many sides a spot is looked at from.
pub const side_count = 32;

/// A ring of sides round straight up, each side as wide as the others in it.
const Ring = struct {
    sides: u32,
    /// Where it begins and ends, degrees from straight up.
    from: f32,
    to: f32,
};

/// From straight up to nearly level.
const rings = [_]Ring{
    .{ .sides = 1, .from = 0, .to = 14 },
    .{ .sides = 6, .from = 14, .to = 42 },
    .{ .sides = 10, .from = 42, .to = 65 },
    .{ .sides = 15, .from = 65, .to = 88 },
};

/// The middle of side `index`, unit length, toward the open air.
pub fn sideDirection(index: usize) Vec3 {
    return directionWithin(index, 0.5, 0.5);
}

/// A direction within side `index`: `u` and `v`, 0 to 1, spread evenly over it.
pub fn directionWithin(index: usize, u: f32, v: f32) Vec3 {
    const place = placeOf(index);
    const near = @cos(std.math.degreesToRadians(place.ring.from));
    const far = @cos(std.math.degreesToRadians(place.ring.to));
    const up = std.math.lerp(near, far, u);
    const level = @sqrt(@max(0, 1 - up * up));
    const angle = 2 * std.math.pi * (@as(f32, @floatFromInt(place.number)) + v) / @as(f32, @floatFromInt(place.ring.sides));
    return .{ .x = level * @cos(angle), .y = up, .z = level * @sin(angle) };
}

/// How much of all there is side `index` covers, steradians.
pub fn sideSize(index: usize) f32 {
    const place = placeOf(index);
    const height = @cos(std.math.degreesToRadians(place.ring.from)) - @cos(std.math.degreesToRadians(place.ring.to));
    return 2 * std.math.pi * height / @as(f32, @floatFromInt(place.ring.sides));
}

fn placeOf(index: usize) struct { ring: Ring, number: usize } {
    var first: usize = 0;
    for (rings) |ring| {
        if (index < first + ring.sides) return .{ .ring = ring, .number = index - first };
        first += ring.sides;
    }
    unreachable; // callers stay below `side_count`
}

comptime {
    var count = 0;
    for (rings) |ring| count += ring.sides;
    std.debug.assert(count == side_count);
}

pub const Header = struct {
    /// Texels, as the lightmap's.
    width: u32 = 0,
    height: u32 = 0,
};

/// `Openness.surfaces` of a texel no surface has.
pub const no_surface: u16 = std.math.maxInt(u16);

/// Sections of the file; `header` always holds exactly one.
pub const Openness = struct {
    header: []const Header = &.{},
    /// Per texel, top row first: bit `i` is set where side `i` is open.
    open: []const u32 = &.{},
    /// Per texel, the one of the map's `surfaces` it is part of, a few texels
    /// past its edges too, or `no_surface`.
    surfaces: []const u16 = &.{},

    /// Only for one from `decode`.
    pub fn deinit(openness: *Openness, allocator: std.mem.Allocator) void {
        Packed.free(allocator, openness);
    }
};

pub const DecodeError = packed_sections.DecodeError;

const Packed = packed_sections.Format(Openness, magic, version);

/// Serialises one file. The caller owns the result.
pub fn encode(allocator: std.mem.Allocator, openness: Openness) error{OutOfMemory}![]u8 {
    return Packed.encode(allocator, openness);
}

/// Parses a packed file. Free the result with `Openness.deinit`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Openness {
    var openness = try Packed.decode(allocator, bytes);
    errdefer openness.deinit(allocator);
    if (openness.header.len != 1) return error.InvalidData;
    const texels = @as(u64, openness.header[0].width) * openness.header[0].height;
    if (texels == 0 or openness.open.len != texels or openness.surfaces.len != texels) return error.InvalidData;
    return openness;
}

const testing = std.testing;

test "the sides cover everything from straight up to nearly level once" {
    var size: f32 = 0;
    for (0..side_count) |i| {
        size += sideSize(i);
        const middle = sideDirection(i);
        try testing.expectApproxEqAbs(1, middle.length(), 1e-5);
        // The middle of a side is nearer its own corners than another's middle is.
        for (0..side_count) |other| if (other != i) try testing.expect(middle.dot(sideDirection(other)) < 0.95);
        try testing.expect(directionWithin(i, 0.9, 0.1).y > 0);
    }
    try testing.expectApproxEqAbs(2 * std.math.pi * (1 - @cos(std.math.degreesToRadians(88.0))), size, 1e-4);
}

test "a file keeps every texel, and one whose texels do not fit its size is refused" {
    const good: Openness = .{ .header = &.{.{ .width = 2, .height = 1 }}, .open = &.{ 1, 0xffff_ffff }, .surfaces = &.{ 0, no_surface } };
    const bytes = try encode(testing.allocator, good);
    defer testing.allocator.free(bytes);
    var decoded = try decode(testing.allocator, bytes);
    defer decoded.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, good.open, decoded.open);
    try testing.expectEqualSlices(u16, good.surfaces, decoded.surfaces);

    var bad = good;
    bad.surfaces = &.{0};
    const bad_bytes = try encode(testing.allocator, bad);
    defer testing.allocator.free(bad_bytes);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bad_bytes));
}

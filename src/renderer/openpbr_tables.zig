//! The tables of Adobe's OpenPBR reference (`openpbr_bsdf` in
//! `build.zig.zon`) that the coat and fuzz read (`LayerTables` in
//! `shaders/openpbr_layers.slang`), parsed from its sources, which are
//! embedded at build time.

const std = @import("std");
const data = @import("openpbr_data");

/// Entries along each axis of every table.
pub const size = 32;

/// 1 - the light an opaque rough dielectric reflects in one bounce, by IOR,
/// roughness, and cosine, the last varying fastest.
pub const Coat = [size * size * size]f32;

/// The fuzz's LTC by roughness (rows) and cosine: a over 1, b over 1, and
/// reflectance, and an unused 0.
pub const Fuzz = [size * size][4]f32;

pub const Error = error{InvalidTable};

/// Parses the coat table into `coat`.
pub fn parseCoat(coat: *Coat) Error!void {
    var numbers: Numbers = .{ .source = data.coat };
    for (coat) |*value| value.* = try numbers.next() / std.math.maxInt(u16);
    try numbers.expectEnd();
}

/// Parses the fuzz table into `fuzz`.
pub fn parseFuzz(fuzz: *Fuzz) Error!void {
    var numbers: Numbers = .{ .source = data.fuzz };
    for (fuzz) |*entry| entry.* = .{ try numbers.next(), try numbers.next(), try numbers.next(), 0 };
    try numbers.expectEnd();
}

/// The numbers of a C array's initialiser, skipping `//` comments and
/// names such as `vec3`.
const Numbers = struct {
    source: []const u8,
    index: usize = 0,

    fn next(numbers: *Numbers) Error!f32 {
        while (numbers.nextToken()) |token| {
            if (!std.ascii.isDigit(token[0]) and token[0] != '-' and token[0] != '.') continue;
            return std.fmt.parseFloat(f32, token) catch error.InvalidTable;
        }
        return error.InvalidTable;
    }

    fn expectEnd(numbers: *Numbers) Error!void {
        while (numbers.nextToken()) |token| {
            if (std.ascii.isDigit(token[0])) return error.InvalidTable;
        }
    }

    fn nextToken(numbers: *Numbers) ?[]const u8 {
        const source = numbers.source;
        while (numbers.index < source.len) {
            if (std.mem.startsWith(u8, source[numbers.index..], "//")) {
                numbers.index = std.mem.indexOfScalarPos(u8, source, numbers.index, '\n') orelse source.len;
            } else if (isTokenByte(source[numbers.index])) {
                const start = numbers.index;
                while (numbers.index < source.len and isTokenByte(source[numbers.index])) numbers.index += 1;
                return source[start..numbers.index];
            } else numbers.index += 1;
        }
        return null;
    }

    fn isTokenByte(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '-' or byte == '+' or byte == '_';
    }
};

test "the reference's tables parse whole, with values where the reference has them" {
    const coat = try std.testing.allocator.create(Coat);
    defer std.testing.allocator.destroy(coat);
    try parseCoat(coat);
    try std.testing.expectApproxEqAbs(@as(f32, 50582.0 / 65535.0), coat[29], 1e-6);
    for (coat) |value| try std.testing.expect(value >= 0 and value <= 1);

    var fuzz: Fuzz = undefined;
    try parseFuzz(&fuzz);
    try std.testing.expectEqualSlices(f32, &.{ 0.01415, 0.0006, 0.00001, 0 }, &fuzz[0]);
}

test "numbers skip comments and names, and a short table is refused" {
    var numbers: Numbers = .{ .source = "// 7 vec3\nvec3(1.5, -2), 3e1 // 9\n" };
    try std.testing.expectEqual(1.5, try numbers.next());
    try std.testing.expectEqual(-2, try numbers.next());
    try std.testing.expectEqual(30, try numbers.next());
    try std.testing.expectError(error.InvalidTable, numbers.next());
}

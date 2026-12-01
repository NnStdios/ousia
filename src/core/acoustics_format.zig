//! The baked sound of a map: what `assetc` writes as `<map>/acoustics.ouac`
//! beside the map's `.oumap`, and what any other tool may write instead. A map
//! with no such file, or one baked from other geometry, plays with occlusion alone.

const std = @import("std");
const packed_sections = @import("packed_sections.zig");

pub const magic = "OUAC".*;

/// Bumped whenever the layout changes; `decode` refuses any other version.
pub const version: u16 = 1;

/// Name of the file in the map's folder.
pub const file_name = "acoustics.ouac";

/// Who can read `Acoustics.data`, so a spatializer can tell its own.
pub const Kind = enum(u32) {
    /// A serialized Steam Audio probe batch, written by `iplProbeBatchSave`
    /// with a reverb layer.
    steam_audio,
};

pub const Header = struct {
    kind: Kind = .steam_audio,
    /// `Geometry.worldHash` of what was baked; another value means a stale file.
    world_hash: u64 = 0,
};

/// Sections of the file; `header` always holds exactly one.
pub const Acoustics = struct {
    header: []const Header = &.{},
    data: []const u8 = &.{},

    /// Only for an `Acoustics` from `decode`.
    pub fn deinit(acoustics: *Acoustics, allocator: std.mem.Allocator) void {
        Packed.free(allocator, acoustics);
    }
};

pub const DecodeError = packed_sections.DecodeError;

const Packed = packed_sections.Format(Acoustics, magic, version);

/// Serialises one file. The caller owns the result.
pub fn encode(allocator: std.mem.Allocator, header: Header, data: []const u8) error{OutOfMemory}![]u8 {
    return Packed.encode(allocator, .{ .header = &.{header}, .data = data });
}

/// Parses a packed file. Free the result with `Acoustics.deinit`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Acoustics {
    var acoustics = try Packed.decode(allocator, bytes);
    errdefer acoustics.deinit(allocator);
    if (acoustics.header.len != 1) return error.InvalidData;
    return acoustics;
}

const testing = std.testing;

test "a bake survives the trip through its file" {
    const bytes = try encode(testing.allocator, .{ .world_hash = 0x1234_5678_9abc_def0 }, "probes");
    defer testing.allocator.free(bytes);
    var acoustics = try decode(testing.allocator, bytes);
    defer acoustics.deinit(testing.allocator);
    try testing.expectEqual(Kind.steam_audio, acoustics.header[0].kind);
    try testing.expectEqual(0x1234_5678_9abc_def0, acoustics.header[0].world_hash);
    try testing.expectEqualStrings("probes", acoustics.data);
}

test "a file of another version, cut short, or with no header is refused" {
    const bytes = try encode(testing.allocator, .{}, "probes");
    defer testing.allocator.free(bytes);
    try testing.expectError(error.Truncated, decode(testing.allocator, bytes[0 .. bytes.len - 1]));

    const other = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(other);
    std.mem.writeInt(u16, other[magic.len..][0..2], version + 1, .little);
    try testing.expectError(error.UnsupportedVersion, decode(testing.allocator, other));

    const empty = try Packed.encode(testing.allocator, .{});
    defer testing.allocator.free(empty);
    try testing.expectError(error.InvalidData, decode(testing.allocator, empty));
}

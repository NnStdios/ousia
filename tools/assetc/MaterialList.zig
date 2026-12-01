//! The material sections of a packed file, built up one material at a time.

const std = @import("std");
const core = @import("core");
const format = core.material_format;
const UvTransform = @import("UvTransform.zig");

/// Owned; free with `deinit`, or hand over with `moveTo`.
pub const MaterialList = @This();

materials: std.ArrayList(format.Material) = .empty,
textures: std.ArrayList(format.Texture) = .empty,
transmissions: std.ArrayList(format.Transmission) = .empty,
subsurfaces: std.ArrayList(format.Subsurface) = .empty,
fuzzes: std.ArrayList(format.Fuzz) = .empty,
coats: std.ArrayList(format.Coat) = .empty,
thin_films: std.ArrayList(format.ThinFilm) = .empty,
/// Per material, what to apply to the UVs of meshes wearing it.
uvs: std.ArrayList(UvTransform) = .empty,

/// One material with every part in full, whether used or not.
pub const Description = struct {
    /// Its part indices are set by `append`.
    material: format.Material = .{},
    transmission: format.Transmission = .{},
    subsurface: format.Subsurface = .{},
    fuzz: format.Fuzz = .{},
    coat: format.Coat = .{},
    thin_film: format.ThinFilm = .{},
    uv: UvTransform = .identity,

    /// Material `index` of `set`.
    pub fn of(set: format.Set, index: usize) Description {
        var description: Description = .{ .material = set.materials[index] };
        inline for (format.optional_parts) |part| {
            const at = @field(description.material, part.index);
            if (at != format.none) @field(description, part.index) = @field(set, part.section)[at];
        }
        return description;
    }
};

pub fn deinit(list: *MaterialList, allocator: std.mem.Allocator) void {
    inline for (@typeInfo(MaterialList).@"struct".field_names) |name| @field(list, name).deinit(allocator);
}

/// Adds `description`'s material, with the parts whose weight is not 0.
pub fn append(list: *MaterialList, allocator: std.mem.Allocator, description: Description) error{OutOfMemory}!void {
    var material = description.material;
    inline for (format.optional_parts) |part| {
        const element = @field(description, part.index);
        const section = &@field(list, part.section);
        @field(material, part.index) = format.none;
        if (element.weight.used()) {
            @field(material, part.index) = @intCast(section.items.len);
            try section.append(allocator, element);
        }
    }
    try list.materials.append(allocator, material);
    try list.uvs.append(allocator, description.uv);
}

/// Moves every section into the same-named fields of `file`, a `Model`, `Map`,
/// or `Set`, as `allocator`'s.
pub fn moveTo(list: *MaterialList, allocator: std.mem.Allocator, file: anytype) error{OutOfMemory}!void {
    inline for (comptime section_names) |name| @field(file, name) = try @field(list, name).toOwnedSlice(allocator);
}

/// `uvs` of `material`, an index or null for a mesh wearing none.
pub fn uvOf(list: *const MaterialList, material: ?usize) UvTransform {
    return list.uvs.items[material orelse return .identity];
}

const section_names = [_][]const u8{ "materials", "textures", "transmissions", "subsurfaces", "fuzzes", "coats", "thin_films" };

const testing = std.testing;

test "a material only has the parts it uses, and they survive being described again" {
    var list: MaterialList = .{};
    defer list.deinit(testing.allocator);
    try list.append(testing.allocator, .{ .fuzz = .{ .weight = .of(0.5) } });
    try list.append(testing.allocator, .{ .coat = .{ .weight = .of(1), .ior = .of(1.3) }, .fuzz = .{ .weight = .of(0.25) } });
    const set: format.Set = .{ .materials = list.materials.items, .fuzzes = list.fuzzes.items, .coats = list.coats.items };
    try testing.expect(set.valid());
    try testing.expectEqual(format.none, set.materials[0].coat);
    try testing.expectEqual(0, set.materials[1].coat);
    try testing.expectEqual(1, set.materials[1].fuzz);
    const described: Description = .of(set, 1);
    try testing.expectEqual(1.3, described.coat.ior.value);
    try testing.expectEqual(0.25, described.fuzz.weight.value);
    try testing.expectEqual(0, described.transmission.weight.value);
}

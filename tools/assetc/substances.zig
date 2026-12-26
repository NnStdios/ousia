//! Finds what each of a map's materials is made of by the name its
//! `substance` property gives. See `doc/MAPS.md`. Another tool can write the
//! same data into a map.

const std = @import("std");
const core = @import("core");
const gltf = @import("gltf.zig");
const format = core.map_format;
const Acoustic = core.material_format.Acoustic;
const Heat = core.material_format.Heat;
const Substance = core.material_format.Substance;

pub const Error = gltf.Error;

/// Bumped when a definition's fields change meaning; others are refused.
const definition_version = 2;
const definition_bytes_max = 64 * 1024;
/// Where a map's own definitions sit, relative to its folder.
const folder_name = "substances";
const default_name = "generic";

/// What a definition file holds. Left-out fields are a generic solid's.
const Definition = struct {
    version: u32,
    sound: Sound = .{},
    heat: Heat = .{},

    const Sound = struct {
        absorption: [3]f32 = (Acoustic{}).absorption,
        scattering: f32 = (Acoustic{}).scattering,
        transmission: [3]f32 = (Acoustic{}).transmission,
        reference_thickness_m: f32 = (Acoustic{}).reference_thickness,
        blocks_sound: bool = true,
    };
};

/// Shipped with the tool, in the format anyone can write. A map's own file of
/// the same name replaces one.
const built_in = [_]struct { name: []const u8, text: []const u8 }{
    .{ .name = "generic", .text = @embedFile("substances/generic.json") },
    .{ .name = "brick", .text = @embedFile("substances/brick.json") },
    .{ .name = "concrete", .text = @embedFile("substances/concrete.json") },
    .{ .name = "ceramic", .text = @embedFile("substances/ceramic.json") },
    .{ .name = "gravel", .text = @embedFile("substances/gravel.json") },
    .{ .name = "carpet", .text = @embedFile("substances/carpet.json") },
    .{ .name = "glass", .text = @embedFile("substances/glass.json") },
    .{ .name = "plaster", .text = @embedFile("substances/plaster.json") },
    .{ .name = "wood", .text = @embedFile("substances/wood.json") },
    .{ .name = "metal", .text = @embedFile("substances/metal.json") },
    .{ .name = "rock", .text = @embedFile("substances/rock.json") },
    .{ .name = "none", .text = @embedFile("substances/none.json") },
};

/// Fills in what `map`'s materials are made of. Returns the files read,
/// relative to `map_folder`. Everything new lives in `allocator`, an arena.
pub fn apply(allocator: std.mem.Allocator, io: std.Io, map: *format.Map, map_folder: []const u8, diagnostics: *std.Io.Writer) Error![]const []const u8 {
    var inputs: std.ArrayList([]const u8) = .empty;
    const materials = try allocator.dupe(format.Material, map.materials);
    for (materials) |*material| {
        const own = material.substance;
        const name = map.string(own.name);
        const chosen = if (name.len == 0) default_name else name;
        const found = try findDefinition(allocator, io, map_folder, chosen, diagnostics);
        if (found.path) |path| try inputs.append(allocator, path);
        material.substance = try parse(allocator, chosen, found.text, diagnostics);
        material.substance.name = own.name;
        material.substance.heat.warmth += own.heat.warmth;
    }
    map.materials = materials;
    return inputs.items;
}

const Found = struct {
    text: []const u8,
    /// Relative to the map's folder; null for a built-in.
    path: ?[]const u8,
};

fn findDefinition(allocator: std.mem.Allocator, io: std.Io, map_folder: []const u8, name: []const u8, diagnostics: *std.Io.Writer) Error!Found {
    if (!validName(name)) return gltf.fail(diagnostics, "substance '{s}': names use only letters, digits, '_', and '-'", .{name});
    const relative = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ folder_name, name });
    const path = try std.fs.path.join(allocator, &.{ map_folder, relative });
    if (std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(definition_bytes_max))) |text| {
        return .{ .text = text, .path = relative };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {},
        else => return gltf.fail(diagnostics, "substance '{s}': cannot read {s}: {t}", .{ name, path, err }),
    }
    for (built_in) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return .{ .text = entry.text, .path = null };
    }
    return gltf.fail(diagnostics, "substance '{s}': neither {s} nor a built-in one exists", .{ name, path });
}

fn validName(name: []const u8) bool {
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

/// `text` as a `Substance`, with no name yet.
fn parse(allocator: std.mem.Allocator, name: []const u8, text: []const u8, diagnostics: *std.Io.Writer) Error!Substance {
    const parsed = std.json.parseFromSlice(Definition, allocator, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return gltf.fail(diagnostics, "substance '{s}': {t}", .{ name, err }),
    };
    defer parsed.deinit();
    const definition = parsed.value;
    if (definition.version != definition_version) return gltf.fail(diagnostics, "substance '{s}': version {d} is not {d}", .{ name, definition.version, definition_version });
    const sound = definition.sound;
    for (sound.absorption ++ sound.transmission ++ [_]f32{sound.scattering}) |value| {
        if (!(value >= 0 and value <= 1)) return gltf.fail(diagnostics, "substance '{s}': fractions must be 0 to 1", .{name});
    }
    if (!(sound.reference_thickness_m > 0)) return gltf.fail(diagnostics, "substance '{s}': reference_thickness_m must be above 0", .{name});
    if (!(definition.heat.inertia > 0)) return gltf.fail(diagnostics, "substance '{s}': inertia must be above 0", .{name});
    return .{
        .sound = .{
            .absorption = sound.absorption,
            .scattering = sound.scattering,
            .transmission = sound.transmission,
            .reference_thickness = sound.reference_thickness_m,
            .blocks_sound = @intFromBool(sound.blocks_sound),
        },
        .heat = definition.heat,
    };
}

const testing = std.testing;

fn parseTest(text: []const u8, diagnostics: *std.Io.Writer.Allocating) !Substance {
    return parse(testing.allocator, "test", text, &diagnostics.writer);
}

test "every built-in definition parses" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    for (built_in) |entry| _ = try parseTest(entry.text, &diagnostics);
}

test "a definition may leave out what it does not care about" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    const substance = try parseTest("{\"version\":2,\"sound\":{\"transmission\":[0.5,0.25,0.125]}}", &diagnostics);
    try testing.expectEqual(0.25, substance.sound.transmission[1]);
    try testing.expectEqual((Acoustic{}).absorption, substance.sound.absorption);
    try testing.expectEqual(1, substance.sound.blocks_sound);
    try testing.expectEqual(Heat{}, substance.heat);
}

test "bad definitions are refused" {
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    for ([_][]const u8{
        "not json",
        "{}",
        "{\"version\":1}",
        "{\"version\":2,\"misspelt\":1}",
        "{\"version\":2,\"sound\":{\"scattering\":1.5}}",
        "{\"version\":2,\"sound\":{\"transmission\":[0,0,-1]}}",
        "{\"version\":2,\"sound\":{\"reference_thickness_m\":0}}",
        "{\"version\":2,\"heat\":{\"inertia\":0}}",
    }) |text| try testing.expectError(error.InvalidGltf, parseTest(text, &diagnostics));
}

test "a name that could leave the folder is refused" {
    try testing.expect(validName("oak_2-old"));
    try testing.expect(!validName("../secret"));
    try testing.expect(!validName("a/b"));
}

test "a map's own definition wins over a built-in, its file is reported as read, and a material's warmth is added" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, folder_name);
    try tmp.dir.writeFile(io, .{ .sub_path = folder_name ++ "/wood.json", .data = "{\"version\":2,\"sound\":{\"scattering\":0.5},\"heat\":{\"warmth\":5}}" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    const folder = try std.fmt.allocPrint(arena.allocator(), ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var map: format.Map = .{
        .strings = "woodmetal",
        .materials = &.{ .{ .substance = .{ .name = .{ .offset = 0, .len = 4 }, .heat = .{ .warmth = 20 } } }, .{ .substance = .{ .name = .{ .offset = 4, .len = 5 } } }, .{} },
    };
    const inputs = try apply(arena.allocator(), io, &map, folder, &diagnostics.writer);
    try testing.expectEqual(1, inputs.len);
    try testing.expectEqualStrings("substances/wood.json", inputs[0]);
    try testing.expectEqual(0.5, map.materials[0].substance.sound.scattering);
    try testing.expectEqual(25, map.materials[0].substance.heat.warmth);
    try testing.expectEqualStrings("wood", map.string(map.materials[0].substance.name));
    try testing.expectEqual(0.2, map.materials[1].substance.sound.absorption[0]);
    try testing.expectEqual((Acoustic{}).transmission, map.materials[2].substance.sound.transmission);
}

test "an unknown material names itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
    defer diagnostics.deinit();
    var map: format.Map = .{ .strings = "concret", .materials = &.{.{ .substance = .{ .name = .{ .offset = 0, .len = 7 } } }} };
    try testing.expectError(error.InvalidGltf, apply(arena.allocator(), testing.io, &map, ".", &diagnostics.writer));
    try testing.expect(std.mem.indexOf(u8, diagnostics.written(), "concret") != null);
}

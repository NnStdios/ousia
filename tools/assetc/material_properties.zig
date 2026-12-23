//! A material's custom properties, which a glTF carries as JSON.

const std = @import("std");
const gltf = @import("gltf.zig");
const Error = gltf.Error;

/// The properties in `extras` (possibly empty) of material `name`, allocated with `arena`.
pub fn parse(arena: std.mem.Allocator, name: []const u8, extras: []const u8, diagnostics: *std.Io.Writer) Error!std.json.ObjectMap {
    if (extras.len == 0) return .empty;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, extras, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return gltf.fail(diagnostics, "material '{s}': its custom properties are not valid JSON", .{name}),
    };
    return switch (value) {
        .object => |object| object,
        else => gltf.fail(diagnostics, "material '{s}': its custom properties are not a JSON object", .{name}),
    };
}

/// Whether `properties`, of material `name`, turn `key` on; they do not without
/// it. Blender makes new properties as the number 1.0, so a non-zero number does too.
pub fn flag(properties: std.json.ObjectMap, name: []const u8, key: []const u8, diagnostics: *std.Io.Writer) Error!bool {
    return switch (properties.get(key) orelse return false) {
        .bool => |on| on,
        .integer => |number| number != 0,
        .float => |number| number != 0,
        else => gltf.fail(diagnostics, "material '{s}': '{s}' must be a checkbox (a Boolean property)", .{ name, key }),
    };
}

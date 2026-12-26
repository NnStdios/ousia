//! A glass material's own level of detail, from its custom properties
//! (`doc/MODELS.md`, "Glass far away"): how its costliest parts are given up
//! with distance, over what the renderer asks of all glass.

const std = @import("std");
const core = @import("core");
const gltf = @import("gltf.zig");
const material_properties = @import("material_properties.zig");
const Error = gltf.Error;

const format = core.material_format;

/// Multiplies every distance of the material's.
const multiplier_property = "glass_detail_distance_multiplier";

/// What a step's `_drop` property may say, as the `render_glass_*_drop` cvars' choices do.
const drop_names = [_]struct { name: []const u8, drop: format.Drop }{
    .{ .name = "never", .drop = .never },
    .{ .name = "at once", .drop = .at_once },
    .{ .name = "fading", .drop = .fading },
};

/// The detail the custom `properties` of material `name` set; the renderer's own for each step they leave alone.
/// A step with any property set replaces the renderer's: it fades unless its
/// `_drop` says otherwise, from 0 m unless its distances say otherwise.
pub fn read(name: []const u8, properties: std.json.ObjectMap, diagnostics: *std.Io.Writer) Error!format.GlassDetail {
    var detail: format.GlassDetail = .{};
    if (properties.get(multiplier_property)) |value| detail.distance_multiplier = try distance(name, multiplier_property, value, diagnostics);
    inline for (format.GlassDetail.steps) |step_name| {
        const prefix = "glass_" ++ step_name ++ "_drop";
        const step = &@field(detail, step_name);
        const drop = properties.get(prefix);
        const at = properties.get(prefix ++ "_distance");
        const fade = properties.get(prefix ++ "_fade_distance");
        if (drop != null or at != null or fade != null) {
            step.drop = if (drop) |value| try dropOf(name, prefix, value, diagnostics) else .fading;
            if (at) |value| step.distance = try distance(name, prefix ++ "_distance", value, diagnostics);
            if (fade) |value| step.fade_distance = try distance(name, prefix ++ "_fade_distance", value, diagnostics);
        }
    }
    return detail;
}

/// A drop by its name, or by its number as the cvars take it.
fn dropOf(name: []const u8, key: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error!format.Drop {
    switch (value) {
        .string => |text| for (drop_names) |known| {
            if (std.mem.eql(u8, text, known.name)) return known.drop;
        },
        .integer => |n| if (n >= 0 and n < drop_names.len) return drop_names[@intCast(n)].drop,
        else => {},
    }
    return gltf.fail(diagnostics, "material '{s}': '{s}' must be 'never', 'at once', or 'fading' (or 0, 1, 2)", .{ name, key });
}

fn distance(name: []const u8, key: []const u8, value: std.json.Value, diagnostics: *std.Io.Writer) Error!f32 {
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => return gltf.fail(diagnostics, "material '{s}': '{s}' must be a number", .{ name, key }),
    };
    if (!(number >= 0) or !std.math.isFinite(number)) return gltf.fail(diagnostics, "material '{s}': '{s}' must be 0 or more", .{ name, key });
    return @floatCast(number);
}

const testing = std.testing;

fn readTest(extras: []const u8) Error!format.GlassDetail {
    var discarded: std.Io.Writer.Discarding = .init(&.{});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const properties = try material_properties.parse(arena.allocator(), "pane", extras, &discarded.writer);
    return read("pane", properties, &discarded.writer);
}

test "a material's glass detail replaces only the steps it sets" {
    const detail = try readTest(
        \\{"glass_detail_distance_multiplier": 0.5, "glass_trace_drop": "never",
        \\ "glass_refraction_drop_distance": 12, "glass_layers_drop": 1, "glass_layers_drop_distance": 3.5}
    );
    try testing.expectEqual(0.5, detail.distance_multiplier);
    try testing.expectEqual(format.Drop.renderers, detail.dispersion.drop);
    try testing.expectEqual(format.Drop.never, detail.trace.drop);
    try testing.expectEqual(format.DetailStep{ .drop = .at_once, .distance = 3.5 }, detail.layers);
    try testing.expectEqual(format.DetailStep{ .drop = .fading, .distance = 12 }, detail.refraction);
}

test "a material without glass detail keeps the renderer's" {
    try testing.expectEqual(format.GlassDetail{}, try readTest(""));
    try testing.expectEqual(format.GlassDetail{}, try readTest("{\"substance\": \"glass\"}"));
}

test "bad glass detail properties are refused" {
    try testing.expectError(error.InvalidGltf, readTest("{\"glass_trace_drop\": \"sometimes\"}"));
    try testing.expectError(error.InvalidGltf, readTest("{\"glass_trace_drop\": 3}"));
    try testing.expectError(error.InvalidGltf, readTest("{\"glass_layers_drop_distance\": -1}"));
    try testing.expectError(error.InvalidGltf, readTest("{\"glass_detail_distance_multiplier\": \"far\"}"));
}

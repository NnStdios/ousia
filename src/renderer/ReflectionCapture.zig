//! Captures one reflection probe into a cubemap as passes added to a frame:
//! the draw list's world, with its baked light and, after the first bounce,
//! the reflections of the last one (see `Frame.SceneLight`), drawn from the probe
//! into six faces; level 0 kept as it is, each later level blurred for a
//! rougher surface (`shaders/reflection_filter.slang`). It uses only
//! `Frame` and `Renderer`, so a game can copy and change it.

const std = @import("std");
const core = @import("core");
const DrawList = @import("DrawList.zig");
const Frame = @import("Frame.zig");
const Renderer = @import("Renderer.zig");
const Texture = @import("Texture.zig");

const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

/// Owns the cubemap it blurs from; free with `deinit`. Main thread only.
pub const ReflectionCapture = @This();

/// Blurred levels down to a face of this many pixels at the smallest; fewer
/// pixels than that blur the roughest surfaces no better.
pub const smallest_level_size = 4;

/// GGX samples per pixel of a blurred level.
const filter_samples = 64;

/// Must match `Params` in `shaders/reflection_filter.slang`.
const FilterParams = extern struct {
    source: u32,
    face: u32,
    roughness: f32,
    source_size: f32,
    sample_count: u32,
};

/// Each face's camera: forward, then up, as Vulkan's cube faces are laid
/// out for a left-handed view (right is up x forward).
const face_axes = [6][2]Vec3{
    .{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
    .{ .{ .x = -1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
    .{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = -1 } },
    .{ .{ .x = 0, .y = -1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } },
    .{ .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 } },
    .{ .{ .x = 0, .y = 0, .z = -1 }, .{ .x = 0, .y = 1, .z = 0 } },
};

/// Pixels along a face at level 0.
size: u32,
/// The surroundings with every smaller level halved, which the blur reads.
source: Texture,

/// `size` is a face's pixels at level 0, at least `smallest_level_size`.
pub fn init(gfx: *Renderer, size: u32) Renderer.TextureError!ReflectionCapture {
    const source = try gfx.createCubemap(.{ .size = size, .level_count = Texture.levelsOf(size), .name = "reflection capture" });
    return .{ .size = size, .source = source };
}

pub fn deinit(capture: *ReflectionCapture, gfx: *Renderer) void {
    gfx.destroyTexture(capture.source);
}

/// The levels a probe's cubemap needs: from `size` down to `smallest_level_size`.
pub fn levelCount(size: u32) u32 {
    return Texture.levelsOf(size) - (Texture.levelsOf(smallest_level_size) - 1);
}

/// Creates a cubemap to capture a probe into at this capture's size.
pub fn createCubemap(capture: *const ReflectionCapture, gfx: *Renderer) Renderer.TextureError!Texture {
    return gfx.createCubemap(.{ .size = capture.size, .level_count = levelCount(capture.size), .name = "reflection probe" });
}

/// Frame passes one `record` adds.
pub fn passCount(capture: *const ReflectionCapture) u32 {
    const blurred = levelCount(capture.size) - 1;
    return 6 * (3 + 2 * blurred);
}

/// Frame targets one `record` makes, depths included.
pub fn targetCount(capture: *const ReflectionCapture) u32 {
    const blurred = levelCount(capture.size) - 1;
    return 6 * (2 + blurred);
}

/// Adds passes drawing `list`'s world from `position` into `cubemap`, made
/// by `createCubemap`, lit by `light`, which must not be `.all`. `list` must
/// stay alive until the frame is drawn, and must not reflect `cubemap`.
pub fn record(capture: *const ReflectionCapture, frame: *Frame, gfx: *const Renderer, list: *const DrawList, light: Frame.SceneLight, position: Vec3, cubemap: Texture) Frame.Error!void {
    std.debug.assert(light != .all);
    const face_size: Frame.Size = .{ .pixels = .{ .width = capture.size, .height = capture.size } };
    for (face_axes, 0..) |axes, i| {
        const face: Texture.Face = @fromBackingInt(@intCast(i));
        const color = try frame.target(.{ .format = .hdr, .size = face_size, .clear = list.clear_color });
        try frame.scene(.{
            .list = list,
            .color = color,
            .camera = .{ .view = .lookTo(position, axes[0], axes[1]), .fov_y = std.math.pi / 2.0 },
            .parts = .{ .world = true, .transparent = true },
            .light = light,
            .dim = false,
            .label = "reflection capture",
        });
        try frame.keep(.{ .from = color, .into = capture.source, .face = face, .fill_smaller_levels = true, .label = "reflection capture" });
        try frame.keep(.{ .from = color, .into = cubemap, .face = face, .label = "reflection capture" });
    }
    const last_level = levelCount(capture.size) - 1;
    for (1..last_level + 1) |level_index| {
        const level: u32 = @intCast(level_index);
        const pixels = Texture.levelSize(capture.size, level);
        for (0..6) |i| {
            const face: Texture.Face = @fromBackingInt(@intCast(i));
            const blurred = try frame.target(.{ .format = .hdr, .size = .{ .pixels = .{ .width = pixels, .height = pixels } } });
            const params: FilterParams = .{
                .source = capture.source.handle.index(),
                .face = @intCast(i),
                .roughness = @as(f32, @floatFromInt(level)) / @as(f32, @floatFromInt(last_level)),
                .source_size = @floatFromInt(capture.size),
                .sample_count = filter_samples,
            };
            try frame.fullscreen(.{ .shader = gfx.shaders.reflection_filter, .into = blurred, .params = std.mem.asBytes(&params), .label = "reflection blur" });
            try frame.keep(.{ .from = blurred, .into = cubemap, .face = face, .level = level, .label = "reflection blur" });
        }
    }
}

const testing = std.testing;

test "a probe's levels stop at the smallest blurred size" {
    try testing.expectEqual(6, levelCount(128));
    try testing.expectEqual(7, levelCount(256));
    try testing.expectEqual(1, levelCount(4));
}

test "each face camera's right is a cube face's +u direction" {
    // Vulkan's cube layout: +u of each face, in face order.
    const right = [6]Vec3{
        .{ .x = 0, .y = 0, .z = -1 }, .{ .x = 0, .y = 0, .z = 1 },
        .{ .x = 1, .y = 0, .z = 0 },  .{ .x = 1, .y = 0, .z = 0 },
        .{ .x = 1, .y = 0, .z = 0 },  .{ .x = -1, .y = 0, .z = 0 },
    };
    for (face_axes, right) |axes, expected| {
        const view: Mat4 = .lookTo(.zero, axes[0], axes[1]);
        // A point to the camera's right lands at view-space +X.
        const seen = view.transformPoint(expected);
        try testing.expect(seen.x > 0.99);
        try testing.expectApproxEqAbs(0, seen.y, 1e-6);
        try testing.expectApproxEqAbs(0, seen.z, 1e-6);
    }
}

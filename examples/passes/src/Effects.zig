//! How a frame is put together. Read `add` from the top: passes run in that
//! order, and one left out costs nothing.

const std = @import("std");
const renderer = @import("renderer");
const shaders = @import("shaders");
const Scene = @import("Scene.zig");
const DrawList = renderer.DrawList;
const Frame = renderer.Frame;
const Shader = renderer.Shader;

/// Owns the shaders; free with `deinit`.
pub const Effects = @This();

/// Which effects are drawn.
pub const Switches = struct {
    fog: bool = true,
    glow: bool = true,
    outline: bool = true,
    lens: bool = true,
    map: bool = true,
    vignette: bool = true,
};

/// The colour of fog and of what nothing covers.
const sky: DrawList.Color = .{ 0.10, 0.14, 0.22, 1 };
const outline_color: DrawList.Color = .{ 1, 0.55, 0.1, 1 };
const map_pixels: renderer.scaling.Size = .{ .width = 256, .height = 256 };

gfx: *renderer.Renderer,
switches: Switches = .{},
show: Shader,
fog: Shader,
bright: Shader,
blur: Shader,
outline: Shader,
lens: Shader,
vignette: Shader,

pub fn init(gfx: *renderer.Renderer) !Effects {
    return .{
        .gfx = gfx,
        .show = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shaders.show, .name = "show", .outputs = &.{.{ .format = .screen }} }),
        .fog = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shaders.fog, .name = "fog", .outputs = &.{.{ .format = .hdr, .blend = .over }} }),
        .bright = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shaders.bright, .name = "bright", .outputs = &.{.{ .format = .hdr }} }),
        .blur = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shaders.blur, .name = "blur", .outputs = &.{ .{ .format = .hdr }, .{ .format = .hdr, .blend = .add } } }),
        .outline = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shaders.outline, .name = "outline", .outputs = &.{.{ .format = .hdr, .blend = .over }} }),
        .lens = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shaders.lens, .name = "lens", .outputs = &.{.{ .format = .hdr, .blend = .over }} }),
        .vignette = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shaders.vignette, .name = "vignette", .outputs = &.{.{ .format = .screen }} }),
    };
}

pub fn deinit(effects: *Effects) void {
    inline for (.{ "show", "fog", "bright", "blur", "outline", "lens", "vignette" }) |name| {
        effects.gfx.destroyShader(@field(effects, name));
    }
}

/// Adds every pass of a frame showing `scene`, which was drawn into `list`,
/// with `list`'s 2D over it.
pub fn add(effects: *const Effects, frame: *Frame, list: *const DrawList, scene: *const Scene, seconds: f32) !void {
    const on = effects.switches;
    const color = try frame.target(.{ .format = .hdr, .clear = sky });
    const depth = try frame.target(.{ .format = .depth });
    try frame.scene(.{ .list = list, .color = color, .depth = depth, .parts = .solid });

    // What the lens shows: the scene before anything below.
    const clear_view = try frame.copy(color);

    if (on.fog) {
        const params: extern struct { color: [4]f32, distance: f32 } = .{ .color = sky, .distance = 14 };
        try frame.fullscreen(.{ .shader = effects.fog, .read = &.{depth}, .into = color, .blend = .over, .params = std.mem.asBytes(&params), .label = "fog" });
    }
    try frame.scene(.{ .list = list, .color = color, .depth = depth, .parts = .only_sprites, .label = "sprites" });
    if (on.outline) try effects.addOutline(frame, &scene.chosen, color, depth);
    if (on.glow) try effects.addGlow(frame, color);
    if (on.lens) {
        const params: extern struct { center: [2]f32, radius: f32, zoom: f32 } = .{
            .center = .{ 0.5 + 0.25 * @cos(seconds * 0.5), 0.5 + 0.2 * @sin(seconds * 0.7) },
            .radius = 0.18,
            .zoom = 1.6,
        };
        try frame.fullscreen(.{ .shader = effects.lens, .read = &.{clear_view}, .into = color, .blend = .over, .params = std.mem.asBytes(&params), .label = "lens" });
    }
    try frame.fullscreen(.{ .shader = if (on.vignette) effects.vignette else effects.show, .read = &.{color}, .into = .screen, .label = "to screen" });
    if (on.map) try effects.addMap(frame, list);
    try frame.quads(.{ .list = list, .into = .screen });
}

/// Outlines `chosen`'s meshes, where `depth` does not hide them.
fn addOutline(effects: *const Effects, frame: *Frame, chosen: *const DrawList, color: Frame.Target, depth: Frame.Target) !void {
    const mask = try frame.target(.{ .format = .mask });
    try frame.scene(.{ .list = chosen, .color = mask, .depth = depth, .label = "chosen" });
    try frame.fullscreen(.{ .shader = effects.outline, .read = &.{mask}, .into = color, .blend = .over, .params = std.mem.asBytes(&outline_color), .label = "outline" });
}

/// Adds the blurred light over 1 in `color` to it, worked out at half its size.
fn addGlow(effects: *const Effects, frame: *Frame, color: Frame.Target) !void {
    const half: Frame.TargetDesc = .{ .format = .hdr, .size = .{ .scale = 0.5 } };
    const bright = try frame.target(half);
    try frame.fullscreen(.{ .shader = effects.bright, .read = &.{color}, .into = bright, .label = "glow" });
    var blurred = bright;
    for (0..2) |_| {
        const across = try frame.target(half);
        try effects.addBlur(frame, blurred, across, .{ 1, 0 });
        blurred = try frame.target(half);
        try effects.addBlur(frame, across, blurred, .{ 0, 1 });
    }
    try frame.fullscreen(.{ .shader = effects.show, .read = &.{blurred}, .into = color, .blend = .add, .label = "glow" });
}

fn addBlur(effects: *const Effects, frame: *Frame, from: Frame.Target, into: Frame.Target, direction: [2]f32) !void {
    try frame.fullscreen(.{ .shader = effects.blur, .read = &.{from}, .into = into, .params = std.mem.asBytes(&direction), .label = "glow" });
}

/// The same scene from above, in the bottom right corner.
fn addMap(effects: *const Effects, frame: *Frame, list: *const DrawList) !void {
    const map = try frame.target(.{ .format = .color, .size = .{ .pixels = map_pixels }, .clear = .{ 0, 0, 0, 1 } });
    try frame.scene(.{ .list = list, .color = map, .camera = Scene.from_above, .label = "map" });
    try frame.fullscreen(.{ .shader = effects.show, .read = &.{map}, .into = .screen, .area = .{ .x = 0.80, .y = 0.65, .width = 0.18, .height = 0.32 }, .label = "map" });
}

//! Passes built from nothing but `Frame`'s own, so a game can copy any of
//! them and change it. `standard` shows how they go together.

const std = @import("std");
const core = @import("core");
const shader_code = @import("shaders");
const DrawList = @import("DrawList.zig");
const Frame = @import("Frame.zig");
const Renderer = @import("Renderer.zig");
const Shader = @import("Shader.zig");
const scaling = @import("scaling.zig");

const Vec3 = core.math.Vec3;

/// What `Look.bloom_strength` is unless set.
pub const bloom_strength_default = 0.5;

/// How `standard` shows a 3D scene. All off costs nothing.
pub const Look = struct {
    /// Eases light over 0.8 to white in place of cutting it off at 1.
    tone_mapping: bool = true,
    /// Light over 1 glows.
    bloom: bool = false,
    bloom_strength: f32 = bloom_strength_default,

    /// Whether there is any glow to draw.
    pub fn glows(look: Look) bool {
        return look.bloom and look.bloom_strength > 0;
    }
};

/// The shaders these passes draw with; `Renderer.shaders` holds them.
pub const Shaders = struct {
    tone_map: Shader,
    bloom_down: Shader,
    bloom_up: Shader,
    reflection_filter: Shader,
    panel: Shader,
    cover: Shader,
    tunnel: Shader,

    /// They are freed with `gfx`.
    pub fn create(gfx: *Renderer) Renderer.ShaderError!Shaders {
        return .{
            .tone_map = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.tone_map, .name = "tone_map" }),
            .bloom_down = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.bloom_down, .name = "bloom_down" }),
            .bloom_up = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.bloom_up, .name = "bloom_up" }),
            .reflection_filter = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.reflection_filter, .name = "reflection_filter" }),
            .panel = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.panel, .name = "panel" }),
            .cover = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.cover, .name = "cover" }),
            .tunnel = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.tunnel, .name = "tunnel" }),
        };
    }
};

/// What a frame is when the game adds no passes of its own: `list`'s 3D
/// scene, if it has a camera, shown as `Renderer.setLook` says, and its 2D
/// over it, which no effect touches.
pub fn standard(frame: *Frame, gfx: *const Renderer, list: *const DrawList) Frame.Error!void {
    const look = gfx.look;
    frame.clear_color = list.dimmedClearColor();
    if (list.camera != null) {
        const depth: ?Frame.Target = if (hasPanels(list)) try frame.target(.{ .format = .depth }) else null;
        if (look.tone_mapping or look.glows()) {
            const color = try frame.target(.{ .format = .hdr, .clear = list.clear_color });
            try frame.scene(.{ .list = list, .color = color, .depth = depth, .dim = false });
            try toneMap(frame, gfx, .{
                .from = color,
                .into = .screen,
                .glow = if (look.glows()) try bloom(frame, gfx, color) else null,
                .glow_strength = look.bloom_strength,
                .curve = look.tone_mapping,
                .brightness = list.sceneBrightness(),
            });
        } else {
            try frame.scene(.{ .list = list, .color = .screen, .depth = depth });
        }
        if (depth) |scene_depth| try panels(frame, gfx, .{ .list = list, .depth = scene_depth, .into = .screen, .brightness = list.sceneBrightness() });
    }
    try frame.quads(.{ .list = list, .into = .screen });
}

/// Puts an `hdr` target on one that only holds 0 to 1.
pub const ToneMapPass = struct {
    from: Frame.Target,
    into: Frame.Target,
    /// Added first, from `bloom` or any other.
    glow: ?Frame.Target = null,
    /// Multiplies `glow`.
    glow_strength: f32 = bloom_strength_default,
    /// Eases light over 0.8 to white; otherwise it is cut off at 1.
    curve: bool = true,
    /// Multiplies the result, so white dims to grey however bright it was.
    brightness: f32 = 1,
};

/// Must match `Params` in `shaders/tone_map.slang`.
const ToneMapParams = extern struct {
    brightness: f32,
    glow_strength: f32,
    curve: u32,
};

/// Adds a pass showing `pass.from`. Colours under 0.8 come out as they are.
pub fn toneMap(frame: *Frame, gfx: *const Renderer, pass: ToneMapPass) Frame.Error!void {
    const params: ToneMapParams = .{
        .brightness = pass.brightness,
        .glow_strength = if (pass.glow == null) 0 else pass.glow_strength,
        .curve = @intFromBool(pass.curve),
    };
    const reads = [_]Frame.Target{ pass.from, pass.glow orelse .screen };
    try frame.fullscreen(.{
        .shader = gfx.shaders.tone_map,
        .read = reads[0..if (pass.glow == null) 1 else 2],
        .into = pass.into,
        .params = std.mem.asBytes(&params),
        .label = "tone_mapping",
    });
}

/// Shows a finished picture on a target of any shape.
pub const CoverPass = struct {
    from: Frame.Target,
    from_size: scaling.Size,
    into: Frame.Target,
    into_size: scaling.Size,
    /// Over 1 shows less of the picture, larger.
    zoom: f32 = 1,
    /// For the profile; must outlive the renderer, so use a literal.
    label: []const u8 = "cover",

    /// The share of the picture's width and height that is seen, around its middle.
    pub fn seen(pass: CoverPass) [2]f32 {
        const whole = seenOf(pass.from_size, pass.into_size);
        return .{ whole[0] / pass.zoom, whole[1] / pass.zoom };
    }
};

/// Must match `Params` in `shaders/cover.slang`.
const CoverParams = extern struct {
    seen: [2]f32,
};

/// Adds a pass filling `pass.into` with the middle of `pass.from`, as much as fits.
pub fn cover(frame: *Frame, gfx: *const Renderer, pass: CoverPass) Frame.Error!void {
    const params: CoverParams = .{ .seen = pass.seen() };
    try frame.fullscreen(.{ .shader = gfx.shaders.cover, .read = &.{pass.from}, .into = pass.into, .params = std.mem.asBytes(&params), .label = pass.label });
}

/// Darkens a finished picture away from one direction, as eases motion sickness in a headset.
pub const TunnelPass = struct {
    into: Frame.Target,
    /// The middle of what stays clear, in the space of the camera the picture
    /// was drawn with, of length one.
    middle: Vec3 = .{ .x = 0, .y = 0, .z = 1 },
    /// What the camera sees to each side and up, as tangents.
    tangents: [2]f32,
    /// Degrees from the middle to where it starts to darken.
    clear_degrees: f32,
    /// Degrees from there to black; over 0.
    edge_degrees: f32 = 12,
    /// For the profile; must outlive the renderer, so use a literal.
    label: []const u8 = "tunnel",
};

/// Must match `Params` in `shaders/tunnel.slang`.
const TunnelParams = extern struct {
    middle: [3]f32,
    clear: f32,
    tangents: [2]f32,
    edge: f32,
};

/// Adds a pass that leaves only what is around `pass.middle` to be seen.
pub fn tunnel(frame: *Frame, gfx: *const Renderer, pass: TunnelPass) Frame.Error!void {
    const params: TunnelParams = .{
        .middle = .{ pass.middle.x, pass.middle.y, pass.middle.z },
        .clear = std.math.degreesToRadians(pass.clear_degrees),
        .tangents = pass.tangents,
        .edge = std.math.degreesToRadians(pass.edge_degrees),
    };
    try frame.fullscreen(.{ .shader = gfx.shaders.tunnel, .into = pass.into, .params = std.mem.asBytes(&params), .blend = .over, .label = pass.label });
}

/// The share of a picture's width and height left when it covers `into`.
fn seenOf(from: scaling.Size, into: scaling.Size) [2]f32 {
    const wider = aspectOf(into) / aspectOf(from);
    return if (wider > 1) .{ 1, 1 / wider } else .{ wider, 1 };
}

fn aspectOf(size: scaling.Size) f32 {
    return @as(f32, @floatFromInt(@max(size.width, 1))) / @as(f32, @floatFromInt(@max(size.height, 1)));
}

/// Must match `Params` in `shaders/bloom_down.slang`.
const BloomDownParams = extern struct {
    bright_only: u32,
    scale: f32,
};

/// The most times `bloom` halves its target, the last of which no screen reaches.
const bloom_levels_max = 8;
/// `bloom` halves its target until it is about this high, so that the glow is
/// as wide on the screen at any resolution.
const bloom_height_min = 16;

/// Adds passes making a half-size target of the light over 1 in `from`, an
/// `hdr` target of scale 1, spread over what is around it. For
/// `ToneMapPass.glow`, or to add to a target with a pass of the game's own.
pub fn bloom(frame: *Frame, gfx: *const Renderer, from: Frame.Target) Frame.Error!Frame.Target {
    return bloomSized(frame, gfx, from, null);
}

/// `bloom` for a `from` of `from_size` pixels, not the window's when given.
pub fn bloomSized(frame: *Frame, gfx: *const Renderer, from: Frame.Target, from_size: ?scaling.Size) Frame.Error!Frame.Target {
    const label = "bloom";
    const levels = bloomLevels((from_size orelse gfx.targetSize()).height);
    var targets: [bloom_levels_max]Frame.Target = undefined;
    var source = from;
    for (targets[0..levels], 0..) |*level, i| {
        const halvings: u5 = @intCast(i + 1);
        level.* = try frame.target(.{ .format = .hdr, .size = if (from_size) |size|
            .{ .pixels = .{ .width = @max(1, size.width >> halvings), .height = @max(1, size.height >> halvings) } }
        else
            .{ .scale = std.math.ldexp(@as(f32, 1), -@as(i32, halvings)) } });
        // Every level is added up, so each has its share of the light.
        const params: BloomDownParams = .{
            .bright_only = @intFromBool(i == 0),
            .scale = if (i == 0) 1 / @as(f32, @floatFromInt(levels)) else 1,
        };
        try frame.fullscreen(.{ .shader = gfx.shaders.bloom_down, .read = &.{source}, .into = level.*, .params = std.mem.asBytes(&params), .label = label });
        source = level.*;
    }
    var i = levels - 1;
    while (i > 0) : (i -= 1) {
        try frame.fullscreen(.{ .shader = gfx.shaders.bloom_up, .read = &.{targets[i]}, .into = targets[i - 1], .blend = .add, .label = label });
    }
    return targets[0];
}

fn bloomLevels(height: u32) usize {
    const halvings = @log2(@as(f32, @floatFromInt(@max(height, 1))) / bloom_height_min);
    return @intFromFloat(std.math.clamp(@round(halvings), 1, bloom_levels_max));
}

/// Puts a draw list's panels over its scene.
pub const PanelsPass = struct {
    /// Whose `panels`, `panel_picture`, and camera to use. Nothing is drawn without all three.
    list: *const DrawList,
    /// The scene's, of the same size as `into`.
    depth: Frame.Target,
    into: Frame.Target,
    /// Multiplies the panels' colours.
    brightness: f32 = 1,
    /// Null is the list's own.
    camera: ?DrawList.Camera = null,
    /// The shape of `into`; null is that of the content.
    size: ?scaling.Size = null,
};

/// Must match `Params` in `shaders/panel.slang`.
const PanelParams = extern struct {
    center: [4]f32,
    right: [4]f32,
    up: [4]f32,
    area: [4]f32,
    part: [4]f32,
    slope: [2]f32,
    brightness: f32,
    opacity: f32,
};

fn hasPanels(list: *const DrawList) bool {
    return list.panels.items.len > 0 and list.panel_picture != null;
}

/// Adds passes drawing `pass.list`'s panel picture and then every panel in view, in order.
pub fn panels(frame: *Frame, gfx: *const Renderer, pass: PanelsPass) Frame.Error!void {
    const list = pass.list;
    const camera = pass.camera orelse list.camera orelse return;
    const picture = list.panel_picture orelse return;
    if (list.panels.items.len == 0) return;
    const label = "panels";
    const color = try frame.target(.{ .format = .color, .size = .{ .pixels = picture.size } });
    try frame.quads(.{ .list = picture.list, .into = color, .label = label });

    const slope = viewSlope(camera.fov_y, pass.size orelse gfx.contentSize());
    for (list.panels.items) |panel| {
        const params = panelParams(panel, camera, slope, picture.size, pass.brightness) orelse continue;
        try frame.fullscreen(.{
            .shader = gfx.shaders.panel,
            .read = &.{ color, pass.depth },
            .into = pass.into,
            .params = std.mem.asBytes(&params),
            .blend = .over,
            .area = .{ .x = params.area[0], .y = params.area[1], .width = params.area[2], .height = params.area[3] },
            .label = label,
        });
    }
}

/// How far right and up a view of `size` pixels reaches 1 m ahead.
fn viewSlope(fov_y: f32, size: scaling.Size) [2]f32 {
    const up = @tan(fov_y / 2);
    return .{ up * @as(f32, @floatFromInt(size.width)) / @as(f32, @floatFromInt(@max(size.height, 1))), up };
}

/// Null when `panel` is out of view or seen from behind.
fn panelParams(panel: DrawList.Panel, camera: DrawList.Camera, slope: [2]f32, picture: scaling.Size, brightness: f32) ?PanelParams {
    const center = camera.view.transformPoint(panel.center);
    const right = camera.view.transformDir(panel.right);
    const up = camera.view.transformDir(panel.up);
    if (right.cross(up).dot(center) <= 0) return null;
    const area = panelArea(center, right, up, camera.near, slope) orelse return null;
    const width: f32 = @floatFromInt(picture.width);
    const height: f32 = @floatFromInt(picture.height);
    return .{
        .center = .{ center.x, center.y, center.z, 0 },
        .right = .{ right.x, right.y, right.z, 0 },
        .up = .{ up.x, up.y, up.z, 0 },
        .area = .{ area.x, area.y, area.width, area.height },
        .part = .{ panel.part.x / width, panel.part.y / height, panel.part.width / width, panel.part.height / height },
        .slope = slope,
        .brightness = brightness,
        .opacity = panel.opacity,
    };
}

/// The part of the screen around a panel given in view space, all of it when
/// the panel reaches behind the near plane; null when none of it is in view.
fn panelArea(center: Vec3, right: Vec3, up: Vec3, near: f32, slope: [2]f32) ?Frame.Area {
    var low: [2]f32 = @splat(std.math.inf(f32));
    var high: [2]f32 = @splat(-std.math.inf(f32));
    var behind: u32 = 0;
    for ([_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } }) |side| {
        const corner = center.add(right.scale(side[0])).add(up.scale(side[1]));
        if (corner.z <= near) {
            behind += 1;
            continue;
        }
        const at: [2]f32 = .{ 0.5 + 0.5 * corner.x / (corner.z * slope[0]), 0.5 - 0.5 * corner.y / (corner.z * slope[1]) };
        for (&low, &high, at) |*least, *most, value| {
            least.* = @min(least.*, value);
            most.* = @max(most.*, value);
        }
    }
    if (behind == 4) return null;
    if (behind > 0) return .{};
    for (&low, &high) |*least, *most| {
        least.* = std.math.clamp(least.* - panel_area_margin, 0, 1);
        most.* = std.math.clamp(most.* + panel_area_margin, 0, 1);
        if (most.* - least.* <= panel_area_margin) return null;
    }
    return .{ .x = low[0], .y = low[1], .width = high[0] - low[0], .height = high[1] - low[1] };
}

/// Room for a panel's smoothed edges, in shares of the screen.
const panel_area_margin = 0.002;

const testing = std.testing;

test "a glow spreads to about the same part of the screen at any resolution" {
    try testing.expectEqual(1, bloomLevels(0));
    try testing.expectEqual(1, bloomLevels(16));
    try testing.expectEqual(5, bloomLevels(720));
    try testing.expectEqual(6, bloomLevels(1080));
    try testing.expectEqual(6, bloomLevels(1440));
    try testing.expectEqual(7, bloomLevels(2160));
    try testing.expectEqual(bloom_levels_max, bloomLevels(65536));
}

test "a panel ahead covers its part of the screen, and one behind or out of view none" {
    const slope: [2]f32 = .{ 2, 1 };
    const right: Vec3 = .{ .x = 1, .y = 0, .z = 0 };
    const up: Vec3 = .{ .x = 0, .y = 0.5, .z = 0 };
    const ahead = panelArea(.{ .x = 0, .y = 0, .z = 2 }, right, up, 0.05, slope).?;
    try testing.expectApproxEqAbs(0.375, ahead.x, 0.01);
    try testing.expectApproxEqAbs(0.25, ahead.width, 0.01);
    try testing.expectApproxEqAbs(0.375, ahead.y, 0.01);
    try testing.expectApproxEqAbs(0.25, ahead.height, 0.01);
    try testing.expectEqual(null, panelArea(.{ .x = 0, .y = 0, .z = -2 }, right, up, 0.05, slope));
    try testing.expectEqual(null, panelArea(.{ .x = 9, .y = 0, .z = 2 }, right, up, 0.05, slope));
    const cut = panelArea(.{ .x = 0, .y = 0, .z = 0.5 }, .{ .x = 0, .y = 0, .z = 1 }, up, 0.05, slope).?;
    try testing.expectEqual(Frame.Area{}, cut);
}

test "a panel shows from its front only" {
    const camera: DrawList.Camera = .{ .view = .identity, .fov_y = 1 };
    var panel: DrawList.Panel = .{
        .part = .{ .x = 0, .y = 0, .width = 50, .height = 25 },
        .center = .{ .x = 0, .y = 0, .z = 2 },
        .right = .{ .x = 1, .y = 0, .z = 0 },
        .up = .{ .x = 0, .y = 0.5, .z = 0 },
    };
    const picture: scaling.Size = .{ .width = 100, .height = 100 };
    try testing.expectEqual([4]f32{ 0, 0, 0.5, 0.25 }, panelParams(panel, camera, .{ 1, 1 }, picture, 1).?.part);
    panel.right = panel.right.scale(-1);
    try testing.expectEqual(null, panelParams(panel, camera, .{ 1, 1 }, picture, 1));
}

test "a picture covers a wider target with its full width, and a taller one with its full height" {
    try std.testing.expectEqual([2]f32{ 1, 0.5 }, seenOf(.{ .width = 100, .height = 100 }, .{ .width = 200, .height = 100 }));
    try std.testing.expectEqual([2]f32{ 0.5, 1 }, seenOf(.{ .width = 200, .height = 100 }, .{ .width = 100, .height = 100 }));
    try std.testing.expectEqual([2]f32{ 1, 1 }, seenOf(.{ .width = 300, .height = 200 }, .{ .width = 600, .height = 400 }));
}

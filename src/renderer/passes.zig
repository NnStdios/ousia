//! Passes built from nothing but `Frame`'s own, so a game can copy any of
//! them and change it. `standard` shows how they go together.

const std = @import("std");
const shader_code = @import("shaders");
const DrawList = @import("DrawList.zig");
const Frame = @import("Frame.zig");
const Renderer = @import("Renderer.zig");
const Shader = @import("Shader.zig");

/// What `Look.bloom_strength` is unless set.
pub const bloom_strength_default = 0.5;

/// How `standard` shows a 3D scene. All off costs nothing.
pub const Look = struct {
    /// Eases light over 0.8 to white in place of cutting it off at 1.
    tone_mapping: bool = true,
    /// Light over 1 glows.
    bloom: bool = false,
    bloom_strength: f32 = bloom_strength_default,

    fn glows(look: Look) bool {
        return look.bloom and look.bloom_strength > 0;
    }
};

/// The shaders these passes draw with; `Renderer.shaders` holds them.
pub const Shaders = struct {
    tone_map: Shader,
    bloom_down: Shader,
    bloom_up: Shader,
    reflection_filter: Shader,

    /// They are freed with `gfx`.
    pub fn create(gfx: *Renderer) Renderer.ShaderError!Shaders {
        return .{
            .tone_map = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.tone_map, .name = "tone_map" }),
            .bloom_down = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.bloom_down, .name = "bloom_down" }),
            .bloom_up = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.bloom_up, .name = "bloom_up" }),
            .reflection_filter = try gfx.createShader(.{ .kind = .fullscreen, .spirv = &shader_code.reflection_filter, .name = "reflection_filter" }),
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
        if (look.tone_mapping or look.glows()) {
            const color = try frame.target(.{ .format = .hdr, .clear = list.clear_color });
            try frame.scene(.{ .list = list, .color = color, .dim = false });
            try toneMap(frame, gfx, .{
                .from = color,
                .into = .screen,
                .glow = if (look.glows()) try bloom(frame, gfx, color) else null,
                .glow_strength = look.bloom_strength,
                .curve = look.tone_mapping,
                .brightness = list.sceneBrightness(),
            });
        } else {
            try frame.scene(.{ .list = list, .color = .screen });
        }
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
    const label = "bloom";
    const levels = bloomLevels(gfx.targetSize().height);
    var targets: [bloom_levels_max]Frame.Target = undefined;
    var source = from;
    for (targets[0..levels], 0..) |*level, i| {
        level.* = try frame.target(.{ .format = .hdr, .size = .{ .scale = std.math.ldexp(@as(f32, 0.5), -@as(i32, @intCast(i))) } });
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

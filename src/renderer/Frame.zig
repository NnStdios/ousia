//! One frame as a list of passes, filled in plain code and run in that
//! order by `Renderer.drawFrame`. A pass draws into a target: the screen, or
//! an image made here with `target` that lives for this frame and that later
//! passes can read, depth included. Nothing else decides what happens when:
//! to leave the UI out of an effect, draw it after the effect; to run a pass
//! twice, add it twice; to turn one off, do not add it.
//!
//! The renderer works out the rest. A pass nothing reads is skipped, targets
//! that are not needed at the same time share an image, and neighbouring
//! passes into one target are drawn as one.

const std = @import("std");
const core = @import("core");
const DrawList = @import("DrawList.zig");
const CoarseShading = @import("CoarseShading.zig");
const HostImage = @import("HostImage.zig");
const Shader = @import("Shader.zig");
const Texture = @import("Texture.zig");
const scaling = @import("scaling.zig");

const log = core.log;

/// Owns its storage; free with `deinit`. Reuse one across frames with
/// `reset`, so steady frames allocate nothing. One thread at a time.
pub const Frame = @This();

/// A target that does not fit the pass, or out of memory; the reason is
/// logged before returning.
pub const Error = error{InvalidPass} || std.mem.Allocator.Error;

/// The most targets one pass reads.
pub const reads_max = 8;
/// The most passes in a frame.
pub const passes_max = 256;
/// The most targets in a frame, with the depth `scene` adds when not given one.
pub const targets_max = 128;

/// An image passes draw into and read, valid until the frame is reset.
pub const Target = packed struct(u32) {
    /// Index into `targets`.
    index: u16,
    /// Tells a target kept from an earlier frame apart.
    serial: u16,

    /// What the player sees.
    pub const screen: Target = .{ .index = 0, .serial = 0 };
};

/// What a target holds.
pub const Format = enum {
    /// Linear colour that may go over 1, in half floats with alpha.
    hdr,
    /// Colour from 0 to 1 with alpha, 8 bits each, sRGB-encoded in memory and linear to shaders.
    color,
    /// The screen's own colour format, as `color` but without a dependable alpha.
    screen,
    /// One value from 0 to 1 in 8 bits, red to shaders. A scene drawn into it
    /// unlit writes 1 wherever it is, and 2D writes its red.
    mask,
    /// Distance from a scene's camera; see `readDepth` in `shaders/ousia_fullscreen.slang`.
    depth,
};

/// How large a target is.
pub const Size = union(enum) {
    /// A fraction of the pixels the content covers on the screen. Scenes and
    /// 2D in it are laid out as on the screen.
    scale: f32,
    /// Exactly this, whatever the window. Scenes and 2D in it are laid out in its own pixels.
    pixels: scaling.Size,
};

/// What to make.
pub const TargetDesc = struct {
    format: Format = .hdr,
    size: Size = .{ .scale = 1 },
    /// What it holds before anything is drawn into it; depth starts at the farthest instead.
    clear: DrawList.Color = .{ 0, 0, 0, 0 },
};

/// Which of a draw list's 3D scene a pass draws.
pub const Parts = struct {
    world: bool = false,
    /// Meshes and skinned meshes in the `scene` layer.
    meshes: bool = false,
    /// Meshes and skinned meshes in the `held` layer.
    held: bool = false,
    sprites: bool = false,
    /// Of the world, meshes, and held meshes above, those whose material is
    /// transparent (`Material.isTransparent`), drawn with the sprites far to near.
    transparent: bool = false,

    pub const all: Parts = .{ .world = true, .meshes = true, .held = true, .sprites = true, .transparent = true };
    /// Everything that hides what is behind it.
    pub const solid: Parts = .{ .world = true, .meshes = true, .held = true };
    pub const only_sprites: Parts = .{ .sprites = true };
    pub const only_held: Parts = .{ .held = true };

    /// Whether meshes in `layer` are among them.
    pub fn hasLayer(parts: Parts, layer: DrawList.Layer) bool {
        return switch (layer) {
            .scene => parts.meshes,
            .held => parts.held,
        };
    }
};

/// Which light a scene pass draws.
pub const SceneLight = enum {
    all,
    /// Only baked light: no dynamic lights or reflection probes, as a
    /// reflection probe's first capture sees the map.
    baked,
    /// Baked light and reflection probes, no dynamic lights, as a reflection
    /// probe's later captures see the map: shiny surfaces show each other.
    baked_and_reflections,
};

/// Draws a draw list's 3D scene.
pub const ScenePass = struct {
    /// Read when the frame is drawn, so it must stay alive until then.
    list: *const DrawList,
    color: Target,
    /// The same size as `color`. Null uses one this pass keeps to itself.
    /// Passes given the same depth hide behind each other's surfaces.
    depth: ?Target = null,
    /// Null is the list's own.
    camera: ?DrawList.Camera = null,
    parts: Parts = .all,
    light: SceneLight = .all,
    /// Darkens it as the list's dims say; see `DrawList.Backdrop`. Turn off
    /// when a later pass darkens the whole target.
    dim: bool = true,
    /// Parts of the target nobody will see, in its pixels: nothing is drawn
    /// there, which leaves the clear colour. Read when the frame is drawn.
    unseen: []const scaling.Rect = &.{},
    /// Where fewer, larger fragments will do. Scenes drawn right after one another
    /// into the same target go by the first that says so. What comes after ground
    /// fog, skin, or glass is shaded for every pixel all the same.
    coarse: ?CoarseShading = null,
    /// For the profile; must outlive the renderer, so use a literal.
    label: []const u8 = "scene",
};

/// Draws a draw list's 2D quads.
pub const QuadsPass = struct {
    /// Read when the frame is drawn, so it must stay alive until then.
    list: *const DrawList,
    into: Target,
    /// For the profile; must outlive the renderer, so use a literal.
    label: []const u8 = "2D",
};

/// How a full-screen pass combines with what its target holds.
pub const Blend = enum {
    /// Replaces it, alpha included.
    replace,
    /// Over it, the shader's colour already multiplied by its alpha.
    over,
    /// Adds to it, scaled by the shader's alpha, leaving its alpha.
    add,
};

/// A part of a target, in fractions of its width and height from the top left.
pub const Area = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 1,
    height: f32 = 1,
};

/// Runs a shader over every pixel of a target.
pub const FullscreenPass = struct {
    /// Made with `Shader.Kind.fullscreen`.
    shader: Shader,
    /// `readTarget(0, uv)` in the shader is the first, and so on.
    read: []const Target = &.{},
    into: Target,
    /// What `readParams` gives the shader: the bytes of an `extern struct`,
    /// copied, whose vectors of four and matrices start at multiples of 16.
    params: []const u8 = &.{},
    blend: Blend = .replace,
    /// Only this part of the target, which `uv` then spans; null is all of it.
    area: ?Area = null,
    /// For the profile; must outlive the renderer, so use a literal.
    label: []const u8 = "effect",
};

/// Copies a target into one face and level of a cubemap
/// (`Renderer.createCubemap`), where it stays across frames.
pub const KeepPass = struct {
    /// An `hdr` target exactly the size of that level; when it is not, the
    /// pass is logged and skipped.
    from: Target,
    into: Texture,
    face: Texture.Face,
    level: u32 = 0,
    /// Also fills the face's smaller levels, each a filtered half of the one before.
    fill_smaller_levels: bool = false,
    /// For the profile; must outlive the renderer, so use a literal.
    label: []const u8 = "keep",
};

/// Copies a target into an image outside the renderer, such as one a headset shows from.
pub const ShowPass = struct {
    /// A `color` target exactly the size of the image; when it is not, the
    /// pass is logged and skipped.
    from: Target,
    into: HostImage,
    /// For the profile; must outlive the renderer, so use a literal.
    label: []const u8 = "show",
};

/// A recorded pass. For the renderer.
pub const Pass = struct {
    label: []const u8,
    /// What it draws into.
    output: Target,
    depth: ?Target = null,
    reads: [reads_max]Target = undefined,
    read_count: u8 = 0,
    work: Work,

    pub const Work = union(enum) {
        scene: struct { list: *const DrawList, camera: ?DrawList.Camera, parts: Parts, light: SceneLight, dim: bool, unseen: []const scaling.Rect, coarse: ?CoarseShading },
        quads: *const DrawList,
        fullscreen: Fullscreen,
        /// Copies the one read target.
        copy,
        /// Copies the one read target, which is also the output, into a cubemap.
        keep: Keep,
        /// Copies the one read target, which is also the output, into an image of someone else's.
        show: HostImage,
    };

    pub const Keep = struct {
        into: Texture,
        face: Texture.Face,
        level: u32,
        fill_smaller_levels: bool,
    };

    pub const Fullscreen = struct {
        shader: Shader,
        /// Where its parameters are in `Frame.params`.
        params_start: u32,
        params_len: u32,
        blend: Blend,
        area: ?Area,
    };

    pub fn readTargets(pass: *const Pass) []const Target {
        return pass.reads[0..pass.read_count];
    }

    /// Whether every pixel of its output is replaced.
    pub fn overwrites(pass: *const Pass) bool {
        return switch (pass.work) {
            .scene, .quads => false,
            .fullscreen => |work| work.blend == .replace and work.area == null,
            .copy => true,
            .keep, .show => false,
        };
    }

    /// Whether it changes something outside the frame, so it is drawn whatever reads its output.
    pub fn keeps(pass: *const Pass) bool {
        return pass.work == .keep or pass.work == .show;
    }
};

/// A target's description and state. For the renderer.
pub const TargetInfo = struct {
    desc: TargetDesc,
    written: bool = false,
    /// Set for the depth `scene` adds: the colour it goes with.
    private_to: ?Target = null,
};

/// Parameter blocks start at a multiple of this.
const params_alignment = 16;

gpa: std.mem.Allocator,
/// What the screen holds before anything is drawn on it.
clear_color: DrawList.Color = .{ 0, 0, 0, 1 },
passes: std.ArrayList(Pass) = .empty,
/// Index 0 is the screen.
targets: std.ArrayList(TargetInfo) = .empty,
params: std.ArrayList(u8) = .empty,
/// Never 0, which is the screen's.
serial: u16 = 1,

/// An empty frame cleared to black.
pub fn init(gpa: std.mem.Allocator) Frame {
    return .{ .gpa = gpa };
}

/// Frees the passes and targets.
pub fn deinit(frame: *Frame) void {
    frame.passes.deinit(frame.gpa);
    frame.targets.deinit(frame.gpa);
    frame.params.deinit(frame.gpa);
}

/// Empties it for a new frame cleared to `clear_color`, keeping its memory.
pub fn reset(frame: *Frame, clear_color: DrawList.Color) void {
    frame.clear_color = clear_color;
    frame.passes.clearRetainingCapacity();
    frame.targets.clearRetainingCapacity();
    frame.params.clearRetainingCapacity();
    frame.serial = if (frame.serial == std.math.maxInt(u16)) 1 else frame.serial + 1;
}

/// Whether nothing was added since `reset`.
pub fn isEmpty(frame: *const Frame) bool {
    return frame.passes.items.len == 0;
}

/// Makes a target for this frame. Costs nothing unless a pass uses it.
pub fn target(frame: *Frame, desc: TargetDesc) Error!Target {
    switch (desc.size) {
        .scale => |scale| if (!(scale > 0 and scale <= 4)) return invalid("a target's scale is {d}, not over 0 and at most 4", .{scale}),
        .pixels => |size| if (size.width == 0 or size.height == 0) return invalid("a target is {d}x{d} pixels", .{ size.width, size.height }),
    }
    return frame.addTarget(.{ .desc = desc });
}

/// Draws a 3D scene; nothing but clearing its targets when it has no camera.
pub fn scene(frame: *Frame, pass: ScenePass) Error!void {
    const color = try frame.colorInfo(pass.label, pass.color);
    const depth = pass.depth orelse try frame.addTarget(.{
        .desc = .{ .format = .depth, .size = color.desc.size },
        .private_to = pass.color,
    });
    const depth_info = try frame.info(pass.label, depth);
    if (depth_info.desc.format != .depth) return invalid("{s}: the depth target is {t}", .{ pass.label, depth_info.desc.format });
    if (!std.meta.eql(depth_info.desc.size, color.desc.size)) return invalid("{s}: the colour and depth targets differ in size", .{pass.label});
    try frame.add(.{
        .label = pass.label,
        .output = pass.color,
        .depth = depth,
        .work = .{ .scene = .{ .list = pass.list, .camera = pass.camera, .parts = pass.parts, .light = pass.light, .dim = pass.dim, .unseen = pass.unseen, .coarse = pass.coarse } },
    });
}

/// Draws 2D quads over what is in the target.
pub fn quads(frame: *Frame, pass: QuadsPass) Error!void {
    _ = try frame.colorInfo(pass.label, pass.into);
    try frame.add(.{ .label = pass.label, .output = pass.into, .work = .{ .quads = pass.list } });
}

/// Runs a shader over a target.
pub fn fullscreen(frame: *Frame, pass: FullscreenPass) Error!void {
    _ = try frame.colorInfo(pass.label, pass.into);
    if (pass.read.len > reads_max) return invalid("{s}: reads {d} targets, over {d}", .{ pass.label, pass.read.len, reads_max });
    if (pass.area) |area| {
        const inside = area.x >= 0 and area.y >= 0 and area.width > 0 and area.height > 0 and area.x + area.width <= 1 and area.y + area.height <= 1;
        if (!inside) return invalid("{s}: the area {d},{d} {d}x{d} is not inside the target", .{ pass.label, area.x, area.y, area.width, area.height });
    }
    var added: Pass = .{ .label = pass.label, .output = pass.into, .work = undefined };
    for (pass.read) |read| {
        if (read == pass.into) return invalid("{s}: reads the target it draws into; read a Frame.copy of it", .{pass.label});
        try frame.addRead(&added, read);
    }
    const start = std.mem.alignForward(usize, frame.params.items.len, params_alignment);
    try frame.params.resize(frame.gpa, start);
    try frame.params.appendSlice(frame.gpa, pass.params);
    added.work = .{ .fullscreen = .{
        .shader = pass.shader,
        .params_start = @intCast(start),
        .params_len = @intCast(pass.params.len),
        .blend = pass.blend,
        .area = pass.area,
    } };
    try frame.add(added);
}

/// A new target holding what `source` holds now, whatever is drawn into
/// `source` later.
pub fn copy(frame: *Frame, source: Target) Error!Target {
    const label = "copy";
    var added: Pass = .{ .label = label, .output = undefined, .work = .copy };
    try frame.addRead(&added, source);
    added.output = try frame.addTarget(.{ .desc = (try frame.info(label, source)).desc });
    try frame.add(added);
    return added.output;
}

/// Copies a target into a cubemap; see `KeepPass`. Always drawn, though
/// nothing in the frame reads it.
pub fn keep(frame: *Frame, pass: KeepPass) Error!void {
    const from = try frame.info(pass.label, pass.from);
    if (from.desc.format != .hdr) return invalid("{s}: keeps a {t} target; only hdr ones go into cubemaps", .{ pass.label, from.desc.format });
    if (from.desc.size != .pixels) return invalid("{s}: keeps a target sized by scale; give it a size in pixels", .{pass.label});
    var added: Pass = .{
        .label = pass.label,
        .output = pass.from,
        .work = .{ .keep = .{ .into = pass.into, .face = pass.face, .level = pass.level, .fill_smaller_levels = pass.fill_smaller_levels } },
    };
    try frame.addRead(&added, pass.from);
    try frame.add(added);
}

/// Copies a target into an image outside the renderer; see `ShowPass`. A frame
/// with one is drawn even while the window has nowhere to show it.
pub fn show(frame: *Frame, pass: ShowPass) Error!void {
    const from = try frame.info(pass.label, pass.from);
    if (from.desc.format != .color) return invalid("{s}: shows a {t} target; only color ones can be", .{ pass.label, from.desc.format });
    if (from.desc.size != .pixels) return invalid("{s}: shows a target sized by scale; give it a size in pixels", .{pass.label});
    var added: Pass = .{ .label = pass.label, .output = pass.from, .work = .{ .show = pass.into } };
    try frame.addRead(&added, pass.from);
    try frame.add(added);
}

/// Whether it is shown anywhere but in the window.
pub fn showsElsewhere(frame: *const Frame) bool {
    for (frame.passes.items) |*pass| if (pass.work == .show) return true;
    return false;
}

/// The info of a live target. For the renderer.
pub fn targetInfo(frame: *const Frame, wanted: Target) *const TargetInfo {
    return &frame.targets.items[wanted.index];
}

fn add(frame: *Frame, pass: Pass) Error!void {
    if (frame.passes.items.len == passes_max) return invalid("{s}: over {d} passes in a frame", .{ pass.label, passes_max });
    try frame.ensureScreen();
    try frame.passes.append(frame.gpa, pass);
    frame.targets.items[pass.output.index].written = true;
    if (pass.depth) |depth| frame.targets.items[depth.index].written = true;
}

fn addRead(frame: *Frame, pass: *Pass, read: Target) Error!void {
    const read_info = try frame.info(pass.label, read);
    if (!read_info.written) return invalid("{s}: reads a target nothing has drawn into", .{pass.label});
    pass.reads[pass.read_count] = read;
    pass.read_count += 1;
}

fn addTarget(frame: *Frame, added: TargetInfo) Error!Target {
    try frame.ensureScreen();
    if (frame.targets.items.len == targets_max) return invalid("over {d} targets in a frame", .{targets_max});
    try frame.targets.append(frame.gpa, added);
    return .{ .index = @intCast(frame.targets.items.len - 1), .serial = frame.serial };
}

fn ensureScreen(frame: *Frame) Error!void {
    if (frame.targets.items.len == 0) try frame.targets.append(frame.gpa, .{ .desc = .{ .format = .screen } });
}

fn colorInfo(frame: *Frame, label: []const u8, wanted: Target) Error!TargetInfo {
    const found = try frame.info(label, wanted);
    if (found.desc.format == .depth) return invalid("{s}: draws colour into a depth target", .{label});
    return found;
}

fn info(frame: *Frame, label: []const u8, wanted: Target) Error!TargetInfo {
    try frame.ensureScreen();
    const live = wanted == Target.screen or (wanted.serial == frame.serial and wanted.index > 0 and wanted.index < frame.targets.items.len);
    if (!live) return invalid("{s}: uses a target from another frame", .{label});
    return frame.targets.items[wanted.index];
}

fn invalid(comptime fmt: []const u8, args: anytype) error{InvalidPass} {
    log.warn(.render, "frame pass: " ++ fmt, args);
    return error.InvalidPass;
}

const testing = std.testing;
const test_shader: Shader = .{ .handle = .{ .id = 1 } };

test "a target kept from an earlier frame is refused" {
    var frame = Frame.init(testing.allocator);
    defer frame.deinit();
    const list: DrawList = .init(testing.allocator);
    const old = try frame.target(.{});
    try frame.quads(.{ .list = &list, .into = old });
    frame.reset(.{ 0, 0, 0, 1 });
    _ = try frame.target(.{});
    try testing.expectError(error.InvalidPass, frame.quads(.{ .list = &list, .into = old }));
}

test "reading what is being drawn into, or was never drawn into, is refused" {
    var frame = Frame.init(testing.allocator);
    defer frame.deinit();
    const list: DrawList = .init(testing.allocator);
    const a = try frame.target(.{});
    try testing.expectError(error.InvalidPass, frame.fullscreen(.{ .shader = test_shader, .read = &.{a}, .into = .screen }));
    try testing.expectError(error.InvalidPass, frame.copy(a));
    try frame.quads(.{ .list = &list, .into = a });
    try testing.expectError(error.InvalidPass, frame.fullscreen(.{ .shader = test_shader, .read = &.{a}, .into = a }));
    try frame.fullscreen(.{ .shader = test_shader, .read = &.{a}, .into = .screen });
    try testing.expectEqual(2, frame.passes.items.len);
}

test "a scene needs colour and depth targets of one size, in their own formats" {
    var frame = Frame.init(testing.allocator);
    defer frame.deinit();
    const list: DrawList = .init(testing.allocator);
    const color = try frame.target(.{});
    const depth = try frame.target(.{ .format = .depth });
    const half_depth = try frame.target(.{ .format = .depth, .size = .{ .scale = 0.5 } });
    try testing.expectError(error.InvalidPass, frame.scene(.{ .list = &list, .color = color, .depth = half_depth }));
    try testing.expectError(error.InvalidPass, frame.scene(.{ .list = &list, .color = color, .depth = color }));
    try testing.expectError(error.InvalidPass, frame.scene(.{ .list = &list, .color = depth }));
    try frame.scene(.{ .list = &list, .color = color, .depth = depth });
    try frame.scene(.{ .list = &list, .color = .screen });
}

test "parameters are copied, each block aligned" {
    var frame = Frame.init(testing.allocator);
    defer frame.deinit();
    for ([_]u8{ 1, 2 }) |value| {
        const bytes: [5]u8 = @splat(value);
        try frame.fullscreen(.{ .shader = test_shader, .into = .screen, .params = &bytes });
    }
    for (frame.passes.items, 1..) |pass, value| {
        const work = pass.work.fullscreen;
        try testing.expectEqual(0, work.params_start % params_alignment);
        const bytes = frame.params.items[work.params_start..][0..work.params_len];
        for (bytes) |byte| try testing.expectEqual(value, byte);
        try testing.expectEqual(5, bytes.len);
    }
}

test "only hdr targets sized in pixels can be kept in a cubemap" {
    var frame: Frame = .init(testing.allocator);
    defer frame.deinit();
    var list: DrawList = .init(testing.allocator);
    defer list.deinit();
    const cube: Texture = .{ .handle = .{ .id = 5 } };
    const scaled = try frame.target(.{});
    const color = try frame.target(.{ .format = .color, .size = .{ .pixels = .{ .width = 8, .height = 8 } } });
    const face = try frame.target(.{ .size = .{ .pixels = .{ .width = 8, .height = 8 } } });
    try testing.expectError(error.InvalidPass, frame.keep(.{ .from = face, .into = cube, .face = .positive_x }));
    try frame.quads(.{ .list = &list, .into = scaled });
    try frame.quads(.{ .list = &list, .into = color });
    try frame.quads(.{ .list = &list, .into = face });
    try testing.expectError(error.InvalidPass, frame.keep(.{ .from = scaled, .into = cube, .face = .positive_x }));
    try testing.expectError(error.InvalidPass, frame.keep(.{ .from = color, .into = cube, .face = .positive_x }));
    try frame.keep(.{ .from = face, .into = cube, .face = .positive_x, .level = 2 });
}

test "an area outside the target is refused" {
    var frame = Frame.init(testing.allocator);
    defer frame.deinit();
    try testing.expectError(error.InvalidPass, frame.fullscreen(.{ .shader = test_shader, .into = .screen, .area = .{ .x = 0.6, .width = 0.5 } }));
    try frame.fullscreen(.{ .shader = test_shader, .into = .screen, .area = .{ .x = 0.5, .width = 0.5 } });
}

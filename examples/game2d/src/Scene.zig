//! What the game looks like: the textures and shader, and one frame's sprites.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const scene2d = @import("scene2d");
const shaders = @import("shaders");
const Game = @import("Game.zig");

const Vec2 = core.math.Vec2;
const Color = renderer.DrawList.Color;
const Sprite = scene2d.Sprite;

/// Owns the textures and shader; free with `deinit` before the renderer.
pub const Scene = @This();

const cell_size = 16;
const cell_columns = 8;
const moth_flying: scene2d.SpriteAnimation = .{ .first_cell = 1 * cell_columns, .frame_count = 4, .frames_per_second = 14 };
const ember_burning: scene2d.SpriteAnimation = .{ .first_cell = 2 * cell_columns, .frame_count = 4, .frames_per_second = 8 };
const drop_wobbling: scene2d.SpriteAnimation = .{ .first_cell = 3 * cell_columns, .frame_count = 4, .frames_per_second = 6 };

/// World units the window shows from top to bottom, at least.
const view_height = 200;
/// The garden's tint with no embers gathered, and with all of them.
const night: Color = .{ 0.16, 0.2, 0.42, 1 };
const day: Color = .{ 1, 1, 1, 1 };
const ember_glow: Color = .{ 1, 0.45, 0.12, 0.55 };
/// How fast the camera follows the moth and the light changes, per second.
const camera_speed = 6;
const light_speed = 2;

gfx: *renderer.Renderer,
atlas: scene2d.Atlas,
glow: renderer.Texture,
water: renderer.Shader,
camera: scene2d.Camera2d,
/// 0 at night, 1 by day.
light: f32 = 0,

/// Loads what drawing needs from `vfs`. `gfx` must outlive the scene.
pub fn init(gpa: std.mem.Allocator, vfs: *core.Vfs, gfx: *renderer.Renderer, start: Vec2) !Scene {
    const garden = try loadTexture(gpa, vfs, gfx, "/assets/garden.ktx2");
    errdefer gfx.destroyTexture(garden.texture);
    const glow = try loadTexture(gpa, vfs, gfx, "/assets/glow.ktx2");
    errdefer gfx.destroyTexture(glow.texture);
    return .{
        .gfx = gfx,
        .atlas = .{
            .texture = garden.texture,
            .width = garden.width,
            .height = garden.height,
            .cell_width = cell_size,
            .cell_height = cell_size,
            .filter = .nearest,
        },
        .glow = glow.texture,
        .water = try gfx.createShader(.{ .spirv = &shaders.water, .name = "water" }),
        .camera = .{ .position = start },
    };
}

pub fn deinit(scene: *Scene) void {
    scene.gfx.destroyShader(scene.water);
    scene.gfx.destroyTexture(scene.glow);
    scene.gfx.destroyTexture(scene.atlas.texture);
}

/// Adds `game` to `list`, `alpha` of the way from its last tick to the next,
/// `dt` seconds after the last frame.
pub fn draw(scene: *Scene, list: *renderer.DrawList, game: *const Game, alpha: f32, dt: f32) !void {
    const size = scene.gfx.contentSize();
    const seconds = (@as(f64, @floatFromInt(game.ticks)) + alpha) / Game.tick_rate_hz;
    const moth = game.moth.blended(alpha);
    // Whole zooms keep every pixel of the art the same size.
    scene.camera.zoom = @max(1, @floor(@as(f32, @floatFromInt(size.height)) / view_height));
    scene.camera.position = approach(scene.camera.position, moth, camera_speed * dt);
    const gathered = @as(f32, @floatFromInt(game.collectedCount())) / @as(f32, @floatFromInt(@max(game.ember_count, 1)));
    scene.light += (gathered - scene.light) * share(light_speed * dt);
    const tint = mix(night, day, scene.light);
    const view = scene.camera.view(size);

    // The pond is under the whole garden and shows where the map has no tile.
    const garden_size = game.map.size();
    try (Sprite{
        .position = garden_size.scale(0.5),
        .size = garden_size,
        .color = tint,
        .shader = scene.water,
        .params = .{ @floatCast(seconds), garden_size.x, garden_size.y, 0 },
    }).draw(list, view);
    try scene2d.drawTilemap(list, view, &game.map, scene.atlas, tint);

    for (game.embers[0..game.ember_count], 0..) |ember, i| {
        if (ember.collected) continue;
        const own_seconds = seconds + @as(f64, @floatFromInt(i)) * 0.37;
        const pulse: f32 = @floatCast(@sin(own_seconds * 3) * 6);
        try scene.drawGlow(list, view, ember.position, 70 + pulse, ember_glow);
        try scene.drawCell(list, view, ember_burning.cellAt(own_seconds), ember.position, 0, day);
    }
    for (game.drops[0..game.drop_count]) |drop| {
        try scene.drawCell(list, view, drop_wobbling.cellAt(seconds), drop.blended(alpha), 0, mix(night, day, 0.6));
    }
    try scene.drawGlow(list, view, moth, 90 + 90 * gathered, .{ 1, 0.8, 0.5, 0.18 });
    const blink = game.isDazed() and @mod(seconds, 0.2) < 0.1;
    if (!blink) try scene.drawCell(list, view, moth_flying.cellAt(seconds), moth, game.heading, mix(night, day, 0.8));
}

fn drawCell(scene: *const Scene, list: *renderer.DrawList, view: scene2d.Camera2d.View, cell: u32, position: Vec2, rotation: f32, color: Color) !void {
    try (Sprite{
        .position = position,
        .size = .{ .x = cell_size, .y = cell_size },
        .rotation = rotation,
        .image = scene.atlas.image(cell),
        .color = color,
    }).draw(list, view);
}

fn drawGlow(scene: *const Scene, list: *renderer.DrawList, view: scene2d.Camera2d.View, position: Vec2, size: f32, color: Color) !void {
    try (Sprite{
        .position = position,
        .size = .{ .x = size, .y = size },
        .image = .{ .texture = scene.glow },
        .color = color,
        .blend = .additive,
    }).draw(list, view);
}

fn approach(from: Vec2, to: Vec2, amount: f32) Vec2 {
    return from.add(to.sub(from).scale(share(amount)));
}

/// How much of the way to go in a frame, the same over time at any frame rate.
fn share(amount: f32) f32 {
    return 1 - @exp(-amount);
}

fn mix(a: Color, b: Color, amount: f32) Color {
    var out: Color = undefined;
    for (&out, a, b) |*channel, from, to| channel.* = from + (to - from) * amount;
    return out;
}

const LoadedTexture = struct { texture: renderer.Texture, width: u32, height: u32 };

fn loadTexture(gpa: std.mem.Allocator, vfs: *core.Vfs, gfx: *renderer.Renderer, path: []const u8) !LoadedTexture {
    const bytes = vfs.read(path, gpa) orelse return error.TextureNotFound;
    defer gpa.free(bytes);
    var image = try renderer.ktx2.decode(gpa, bytes);
    defer image.deinit(gpa);
    return .{ .texture = try gfx.createTexture(image.desc(path)), .width = image.width, .height = image.height };
}

//! A room with glass in it: a clear pane and a frosted one behind it, with
//! smoke and sparks between them, a solid glass block that bends what is
//! behind it, and a blended pane, so each can be seen through the rest.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const DrawList = renderer.DrawList;
const Mesh = renderer.Mesh;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;
const Aabb = core.math.Aabb;

/// Owns its meshes; free with `deinit`.
pub const Scene = @This();

/// How each thing looks; must stay alive until the list is drawn.
pub const Looks = struct {
    floor: DrawList.Material = .{ .base_color = .gray(0.5), .specular_roughness = .of(0.8), .grid = true },
    wall: DrawList.Material = .{ .base_color = .gray(0.6), .grid = true },
    box: DrawList.Material = .{ .base_color = .{ .value = .{ 0.7, 0.08, 0.05 } } },
    near_pane: DrawList.Material = .{
        .specular_roughness = .of(0),
        .transmission = .{ .color = .{ .value = .{ 0.8, 0.9, 1 } }, .depth = .of(0.2) },
    },
    far_pane: DrawList.Material = .{
        .specular_roughness = .of(0.35),
        .transmission = .{ .color = .{ .value = .{ 0.5, 1, 0.5 } }, .depth = .of(0.1) },
    },
    block: DrawList.Material = .{
        .specular_roughness = .of(0),
        .transmission = .{ .color = .{ .value = .{ 0.85, 0.95, 1 } }, .depth = .of(1) },
    },
    tinted_pane: DrawList.Material = .{
        .base_color = .{ .value = .{ 0.3, 0.6, 1 } },
        .geometry_opacity = .of(0.35),
        .specular_roughness = .of(0.05),
        .blend = true,
    },
};

const floor_indices = 6;
const box_indices = 36;

gfx: *renderer.Renderer,
room: Mesh,
box: Mesh,
surfaces: [2]DrawList.World.Surface = undefined,
box_part: [1]DrawList.Part = undefined,
near_pane_part: [1]DrawList.Part = undefined,
far_pane_part: [1]DrawList.Part = undefined,
block_part: [1]DrawList.Part = undefined,
tinted_pane_part: [1]DrawList.Part = undefined,

pub fn init(gfx: *renderer.Renderer) !Scene {
    const room = try createRoom(gfx);
    errdefer gfx.destroyMesh(room);
    return .{ .gfx = gfx, .room = room, .box = try createBox(gfx) };
}

pub fn deinit(scene: *Scene) void {
    scene.gfx.destroyMesh(scene.box);
    scene.gfx.destroyMesh(scene.room);
}

/// Draws the scene into `list` as it is after `seconds`.
pub fn draw(scene: *Scene, list: *DrawList, looks: *const Looks, seconds: f32) !void {
    const eye: Vec3 = .{ .x = 2.5 * @sin(seconds * 0.25), .y = 1.6, .z = -5 };
    const target: Vec3 = .{ .x = 0, .y = 1.1, .z = 1 };
    list.camera = .{ .view = .lookTo(eye, target.sub(eye).normalized(), .{ .x = 0, .y = 1, .z = 0 }), .fov_y = 1 };
    try list.addLight(.{ .position = .{ .x = 0, .y = 3, .z = -1 }, .intensity = 8, .range = 9 });

    const everywhere: Aabb = .{ .min = .{ .x = -6, .y = 0, .z = -6 }, .max = .{ .x = 6, .y = 4, .z = 6 } };
    scene.surfaces = .{
        .{ .first_index = 0, .index_count = floor_indices, .bounds = everywhere, .material = &looks.floor },
        .{ .first_index = floor_indices, .index_count = 6, .bounds = everywhere, .material = &looks.wall },
    };
    list.world = .{ .mesh = scene.room, .surfaces = &scene.surfaces };

    const unit_box: Aabb = .{ .min = .{ .x = -0.5, .y = -0.5, .z = -0.5 }, .max = .{ .x = 0.5, .y = 0.5, .z = 0.5 } };
    scene.box_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &looks.box, .bounds = unit_box }};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(.{ .x = 0.8, .y = 0.8, .z = 0.8 }, .{ .x = 0.3, .y = 0.4, .z = 2.2 }), .parts = &scene.box_part });

    scene.far_pane_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &looks.far_pane, .bounds = unit_box }};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(pane_size, .{ .x = 0, .y = 1.1, .z = 1.2 }), .parts = &scene.far_pane_part });
    scene.near_pane_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &looks.near_pane, .bounds = unit_box }};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(pane_size, .{ .x = -0.4, .y = 1.1, .z = -0.2 }), .parts = &scene.near_pane_part });

    scene.block_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &looks.block, .bounds = unit_box }};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(.{ .x = 0.7, .y = 0.7, .z = 0.7 }, .{ .x = 1.3, .y = 0.35, .z = 0.4 }), .parts = &scene.block_part });
    scene.tinted_pane_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &looks.tinted_pane, .bounds = unit_box }};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(.{ .x = 0.9, .y = 1.2, .z = 0.04 }, .{ .x = -1.8, .y = 0.6, .z = 0.6 }), .parts = &scene.tinted_pane_part });

    try drawSmoke(list, seconds);
}

const pane_size: Vec3 = .{ .x = 1.8, .y = 1.8, .z = 0.04 };

/// A slow puff between the panes, and sparks in front of and behind the far one.
fn drawSmoke(list: *DrawList, seconds: f32) !void {
    for (0..5) |i| {
        const phase = @as(f32, @floatFromInt(i)) * 1.3;
        try list.drawSprite(.{
            .position = .{ .x = 0.6 * @sin(seconds * 0.4 + phase), .y = 0.7 + 0.15 * @as(f32, @floatFromInt(i)), .z = 0.5 },
            .size = .{ 0.9, 0.9 },
            .rotation = seconds * 0.2 + phase,
            .color = .{ 0.55, 0.55, 0.55, 0.45 },
        });
    }
    for ([_]f32{ 0.9, 1.6 }, 0..) |z, i| {
        const flicker = 0.5 + 0.5 * @sin(seconds * 7 + @as(f32, @floatFromInt(i)));
        try list.drawSprite(.{
            .position = .{ .x = 0.5, .y = 1.6, .z = z },
            .size = .{ 0.25, 0.25 },
            .color = .{ 4 * flicker, 2 * flicker, 0.4 * flicker, 1 },
            .blend = .additive,
        });
    }
}

fn scaled(size: Vec3, position: Vec3) Mat4 {
    return Mat4.fromScale(size).mul(.fromTranslation(position));
}

fn createRoom(gfx: *renderer.Renderer) !Mesh {
    const floor_up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    const wall_out: Vec3 = .{ .x = 0, .y = 0, .z = -1 };
    const vertices = [_]Mesh.Vertex{
        corner(-6, 0, -6, floor_up), corner(-6, 0, 4, floor_up), corner(6, 0, 4, floor_up), corner(6, 0, -6, floor_up),
        corner(-6, 0, 4, wall_out),  corner(-6, 4, 4, wall_out), corner(6, 4, 4, wall_out), corner(6, 0, 4, wall_out),
    };
    const indices = [_]u32{ 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7 };
    return gfx.createMesh(.{ .vertices = &vertices, .indices = &indices, .name = "room" });
}

fn corner(x: f32, y: f32, z: f32, normal: Vec3) Mesh.Vertex {
    return .{ .position = .{ .x = x, .y = y, .z = z }, .color = Mesh.rgb(0xffffff), .normal = normal, .uv = .{ .x = x, .y = -y - z } };
}

/// A unit cube around the origin, each face with its own vertices.
fn createBox(gfx: *renderer.Renderer) !Mesh {
    var vertices: [24]Mesh.Vertex = undefined;
    var indices: [box_indices]u32 = undefined;
    const axes = [_]Vec3{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } };
    for (0..6) |face| {
        const normal = if (face % 2 == 0) axes[face / 2] else axes[face / 2].neg();
        const u = axes[(face / 2 + 1) % 3];
        const v = normal.cross(u);
        for (0..4) |c| {
            const su: f32 = if (c == 1 or c == 2) 0.5 else -0.5;
            const sv: f32 = if (c >= 2) 0.5 else -0.5;
            const p = normal.scale(0.5).add(u.scale(su)).add(v.scale(sv));
            vertices[face * 4 + c] = .{ .position = p, .color = Mesh.rgb(0xffffff), .normal = normal, .uv = .{ .x = su + 0.5, .y = sv + 0.5 } };
        }
        const base: u32 = @intCast(face * 4);
        // A face whose (b - a) x (c - a) points at the camera winds clockwise on screen.
        for ([_]u32{ 0, 1, 2, 0, 2, 3 }, 0..) |offset, k| indices[face * 6 + k] = base + offset;
    }
    return gfx.createMesh(.{ .vertices = &vertices, .indices = &indices, .name = "box" });
}

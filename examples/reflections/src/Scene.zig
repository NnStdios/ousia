//! A closed room with a polished block in the viewer's hands and a red
//! figure behind them, seen only in what mirrors it.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const DrawList = renderer.DrawList;
const Mesh = renderer.Mesh;
const Mat4 = core.math.Mat4;
const Quat = core.math.Quat;
const Vec3 = core.math.Vec3;
const Aabb = core.math.Aabb;

/// Owns its meshes; must not move while a list drawn with it lives. Free with `deinit`.
pub const Scene = @This();

pub const Options = struct {
    /// Puts a wall between the figure and what mirrors it.
    wall: bool = false,
    /// Puts a red pane of the map there, half across.
    glass: bool = false,
    /// Puts a green pane there that slides to and fro.
    moving_glass: bool = false,
    /// Lights the figures from the front.
    lamp: bool = false,
    /// Polishes the wall ahead, which then fills the view.
    mirror: bool = false,
    /// How rough what is polished is.
    roughness: f32 = 0.05,
    figures: u32 = 1,
    /// Puts the figures behind the wall ahead, near what mirrors but never in it.
    hidden: bool = false,
    /// Lets the figures wave their left arms, moved by joints.
    skinned: bool = false,
};

const half_width = 5;
const height = 4;
/// From the floor to the ceiling, across the room, between the viewer and the figure.
const wall_at: Aabb = .{ .min = .{ .x = -half_width, .y = 0, .z = -2.4 }, .max = .{ .x = half_width, .y = height, .z = -2.2 } };
/// Hides half of a lone figure.
const pane_at: Aabb = .{ .min = .{ .x = -half_width, .y = 0, .z = -2.75 }, .max = .{ .x = 0.7, .y = height, .z = -2.7 } };
const eye_height = 1.6;
const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };

const face_indices = 6;
const box_indices = 6 * face_indices;
/// The faces of a room, in the order `Boxes` adds them.
const room_colors = [6]u24{ 0xd0a060, 0x60a0d0, 0xd0d0d0, 0x909090, 0x80b080, 0x9080b0 };
const figure_height = 1.8;

gfx: *renderer.Renderer,
options: Options,
room: Mesh,
/// The room and its wall, if there is one, which hide what is behind them.
blocker: Mesh,
box: Mesh,
figure: Mesh,
matte: DrawList.Material = .{ .specular_roughness = .of(0.9), .grid = true },
polished: DrawList.Material,
red_glass: DrawList.Material = .{ .specular_roughness = .of(0.02), .transmission = .{ .color = .{ .value = .{ 1, 0.1, 0.05 } } } },
green_glass: DrawList.Material = .{ .specular_roughness = .of(0.02), .transmission = .{ .color = .{ .value = .{ 0.1, 1, 0.1 } } } },
clothes: DrawList.Material = .{ .base_color = .gray(1), .specular_roughness = .of(0.7) },
surfaces: [8]DrawList.World.Surface = undefined,
pane_part: [1]DrawList.Part = undefined,
box_part: [1]DrawList.Part = undefined,
figure_part: [1]DrawList.Part = undefined,

pub fn init(gfx: *renderer.Renderer, options: Options) !Scene {
    var room: Boxes(3) = .{};
    room.addBox(room_box, room_colors, true);
    room.addBox(wall_at, @splat(0xc0c0c0), false);
    room.addBox(pane_at, @splat(0xffffff), false);
    const room_mesh = try gfx.createMesh(.{ .vertices = &room.vertices, .indices = &room.indices, .name = "room" });
    errdefer gfx.destroyMesh(room_mesh);
    const blocker = try gfx.createMesh(.{ .vertices = &room.vertices, .indices = room.indices[0..if (options.wall) 2 * box_indices else box_indices], .name = "blocker" });
    errdefer gfx.destroyMesh(blocker);
    var box: Boxes(1) = .{};
    box.addBox(.fromCenterHalf(.zero, .{ .x = 0.5, .y = 0.5, .z = 0.5 }), @splat(0xffffff), false);
    const box_mesh = try gfx.createMesh(.{ .vertices = &box.vertices, .indices = &box.indices, .name = "box" });
    errdefer gfx.destroyMesh(box_mesh);
    return .{
        .gfx = gfx,
        .options = options,
        .room = room_mesh,
        .blocker = blocker,
        .box = box_mesh,
        .figure = try createFigure(gfx, options.skinned),
        .polished = .{ .base_color = .gray(0.9), .base_metalness = .of(1), .specular_roughness = .of(options.roughness) },
    };
}

pub fn deinit(scene: *Scene) void {
    scene.gfx.destroyMesh(scene.figure);
    scene.gfx.destroyMesh(scene.box);
    scene.gfx.destroyMesh(scene.blocker);
    scene.gfx.destroyMesh(scene.room);
}

pub const room_box: Aabb = .{ .min = .{ .x = -half_width, .y = 0, .z = -half_width }, .max = .{ .x = half_width, .y = height, .z = half_width } };

/// How far the probe's box reaches past the room, so that the walls are in it, m.
const probe_margin = 0.01;

/// Where the room's reflection probe is.
pub fn probe() renderer.ReflectionProbes.Placement {
    const margin: Vec3 = .{ .x = probe_margin, .y = probe_margin, .z = probe_margin };
    return .{
        .position = .{ .x = 0, .y = eye_height, .z = 0 },
        .box_min = room_box.min.sub(margin),
        .box_max = room_box.max.add(margin),
        .blend_distance = 0,
        .ambient = @splat(@splat(0.5)),
    };
}

/// Draws the scene into `list` as it is after `seconds`.
pub fn draw(scene: *Scene, list: *DrawList, seconds: f32) !void {
    const eye: Vec3 = if (scene.options.mirror) .{ .x = 0, .y = eye_height, .z = half_width - 1.2 } else .{ .x = 0, .y = eye_height, .z = -1 };
    list.camera = .{ .view = .lookTo(eye, .{ .x = 0, .y = 0, .z = 1 }, up), .fov_y = 1 };

    for (scene.surfaces[0..6], 0..) |*surface, face| {
        const is_ahead = face == 4;
        surface.* = .{ .first_index = @intCast(face * face_indices), .index_count = face_indices, .bounds = room_box, .material = if (is_ahead and scene.options.mirror) &scene.polished else &scene.matte };
    }
    var count: usize = 6;
    if (scene.options.wall) {
        scene.surfaces[count] = .{ .first_index = box_indices, .index_count = box_indices, .bounds = wall_at, .material = &scene.matte };
        count += 1;
    }
    if (scene.options.glass) {
        scene.surfaces[count] = .{ .first_index = 2 * box_indices, .index_count = box_indices, .bounds = pane_at, .material = &scene.red_glass, .front_layers = 1 };
        count += 1;
    }
    list.world = .{ .mesh = scene.room, .surfaces = scene.surfaces[0..count], .blocker = scene.blocker };
    if (scene.options.lamp) try list.lights.append(list.gpa, .{ .position = .{ .x = 0.7, .y = 2, .z = -1.8 }, .color = .{ 1, 0.8, 0.4 }, .intensity = 12, .range = 4 });
    if (scene.options.moving_glass) {
        scene.pane_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &scene.green_glass, .front_layers = 1 }};
        const at: Vec3 = .{ .x = 0.6 + 0.6 * @sin(seconds), .y = 1.3, .z = -2.9 };
        try list.drawMesh(.{ .mesh = scene.box, .transform = Mat4.fromScale(.{ .x = 0.6, .y = 0.8, .z = 0.04 }).mul(.fromTranslation(at)), .parts = &scene.pane_part });
    }

    scene.figure_part = .{.{ .first_index = 0, .index_count = figure_boxes * box_indices, .material = &scene.clothes }};
    for (0..scene.options.figures) |i| {
        const column: f32 = @floatFromInt(i % 5);
        const row: f32 = @floatFromInt(i / 5);
        const sway = 0.4 * @sin(seconds * 0.7 + column);
        const position: Vec3 = if (scene.options.hidden)
            .{ .x = 1.5 * (column - 2) + sway, .y = 0, .z = half_width + 1 + row }
        else
            .{ .x = 0.7 + 0.8 * column * (if (i % 2 == 0) @as(f32, 1) else -1) + sway, .y = 0, .z = -3.5 - 0.3 * row };
        const figure: DrawList.MeshDraw = .{ .mesh = scene.figure, .transform = .fromTranslation(position), .parts = &scene.figure_part };
        if (scene.options.skinned) try list.drawSkinned(figure, &.{ .identity, waving(seconds * 3 + column) }) else try list.drawMesh(figure);
    }
    if (scene.options.mirror) return;
    scene.box_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &scene.polished }};
    const turned = Mat4.fromScale(.{ .x = 0.5, .y = 0.3, .z = 0.08 }).mul(.fromQuat(Quat.fromAxisAngle(up, 0.12)));
    const held_at = eye.add(.{ .x = 0.05, .y = -0.02, .z = 0.6 });
    try list.drawMesh(.{ .mesh = scene.box, .transform = turned.mul(.fromTranslation(held_at)), .parts = &scene.box_part, .layer = .held });
}

const figure_boxes = 5;
/// The box of the arm that waves.
const arm_box = 3;
const shoulder: Vec3 = .{ .x = -0.32, .y = 1.45, .z = 0 };

/// How the arm is moved at `phase`: up and to the side, and to and fro.
fn waving(phase: f32) Mat4 {
    const raised: Quat = .fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, -2.4 + 0.4 * @sin(phase));
    return Mat4.fromTranslation(shoulder.neg()).mul(.fromQuat(raised)).mul(.fromTranslation(shoulder));
}

/// Red, with a blue left arm to tell its sides by, facing +Z.
fn createFigure(gfx: *renderer.Renderer, skinned: bool) !Mesh {
    var figure: Boxes(figure_boxes) = .{};
    const red: [6]u24 = @splat(0xe02010);
    figure.addBox(.fromCenterHalf(.{ .x = 0, .y = 1.2, .z = 0 }, .{ .x = 0.22, .y = 0.32, .z = 0.12 }), red, false);
    figure.addBox(.fromCenterHalf(.{ .x = 0, .y = 1.67, .z = 0 }, .{ .x = 0.11, .y = figure_height - 1.67, .z = 0.12 }), @splat(0xf0c090), false);
    figure.addBox(.fromCenterHalf(.{ .x = 0, .y = 0.44, .z = 0 }, .{ .x = 0.18, .y = 0.44, .z = 0.1 }), @splat(0x401008), false);
    figure.addBox(.fromCenterHalf(.{ .x = -0.32, .y = 1.2, .z = 0 }, .{ .x = 0.08, .y = 0.32, .z = 0.08 }), @splat(0x1030e0), false);
    figure.addBox(.fromCenterHalf(.{ .x = 0.32, .y = 1.2, .z = 0 }, .{ .x = 0.08, .y = 0.32, .z = 0.08 }), red, false);
    var skin: [figure.vertices.len]Mesh.SkinWeights = undefined;
    for (&skin, 0..) |*weights, i| weights.* = .{ .joints = .{ if (i / 24 == arm_box) 1 else 0, 0, 0, 0 }, .weights = .{ 65535, 0, 0, 0 } };
    return gfx.createMesh(.{ .vertices = &figure.vertices, .indices = &figure.indices, .skin = if (skinned) &skin else &.{}, .name = "figure" });
}

/// Boxes, each face with its own vertices and colour, in the order +X, -X,
/// +Y, -Y, +Z, -Z.
fn Boxes(comptime count: usize) type {
    return struct {
        vertices: [count * 24]Mesh.Vertex = undefined,
        indices: [count * box_indices]u32 = undefined,
        added: usize = 0,

        /// Adds `box`, facing out, or in when `inward`.
        fn addBox(boxes: *@This(), box: Aabb, colors: [6]u24, inward: bool) void {
            const axes = [_]Vec3{ .{ .x = 1, .y = 0, .z = 0 }, up, .{ .x = 0, .y = 0, .z = 1 } };
            const half = box.max.sub(box.min).scale(0.5);
            const center = box.min.add(half);
            for (colors, 0..) |color, face| {
                const out = if (face % 2 == 0) axes[face / 2] else axes[face / 2].neg();
                const u = axes[(face / 2 + 1) % 3];
                const v = out.cross(u);
                const base = boxes.added * 24 + face * 4;
                for (0..4) |c| {
                    const side = out.add(u.scale(if (c == 1 or c == 2) 1 else -1)).add(v.scale(if (c >= 2) 1 else -1));
                    boxes.vertices[base + c] = .{
                        .position = center.add(.{ .x = side.x * half.x, .y = side.y * half.y, .z = side.z * half.z }),
                        .color = Mesh.rgb(color),
                        .normal = if (inward) out.neg() else out,
                    };
                }
                // A face's front is where its (b - a) x (c - a) points.
                const order: [face_indices]u32 = if (inward) .{ 0, 2, 1, 0, 3, 2 } else .{ 0, 1, 2, 0, 2, 3 };
                for (order, 0..) |offset, k| boxes.indices[boxes.added * box_indices + face * face_indices + k] = @intCast(base + offset);
            }
            boxes.added += 1;
        }
    };
}

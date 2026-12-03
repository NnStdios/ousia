//! A room with glass in it: a clear pane and a frosted one behind it, with
//! smoke and sparks between them, a solid glass block that bends what is
//! behind it, a blended pane, two panes crossing each other with smoke
//! through them, a hollow glass box, a dispersive block splitting white into
//! colours, and a murky one, so each can be seen through the rest.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const DrawList = renderer.DrawList;
const Mesh = renderer.Mesh;
const Mat4 = core.math.Mat4;
const Quat = core.math.Quat;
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
    crossing_panes: [2]DrawList.Material = .{
        .{ .specular_roughness = .of(0.05), .transmission = .{ .color = .{ .value = .{ 1, 0.6, 0.2 } }, .depth = .of(0.03) } },
        .{ .specular_roughness = .of(0.05), .transmission = .{ .color = .{ .value = .{ 0.2, 0.8, 1 } }, .depth = .of(0.03) } },
    },
    hollow: DrawList.Material = .{
        .specular_roughness = .of(0),
        .transmission = .{ .color = .{ .value = .{ 0.75, 0.85, 1 } }, .depth = .of(0.3) },
    },
    dispersive: DrawList.Material = .{
        .specular_roughness = .of(0),
        .specular_ior = .of(1.7),
        .transmission = .{ .depth = .of(0), .dispersion_scale = .of(1), .dispersion_abbe_number = .of(12) },
    },
    murky: DrawList.Material = .{
        .specular_roughness = .of(0),
        .transmission = .{ .color = .{ .value = .{ 0.9, 0.75, 0.5 } }, .depth = .of(0.3), .scatter = .{ .value = .{ 0.5, 0.5, 0.5 } }, .scatter_anisotropy = .of(0.4) },
    },
};

const floor_indices = 6;
const box_indices = 36;
const box_vertices = 24;

gfx: *renderer.Renderer,
room: Mesh,
box: Mesh,
/// A box with a box of air inside: concave, so its layers are peeled.
hollow: Mesh,
box_front_layers: u8,
hollow_front_layers: u8,
surfaces: [2]DrawList.World.Surface = undefined,
box_part: [1]DrawList.Part = undefined,
near_pane_part: [1]DrawList.Part = undefined,
far_pane_part: [1]DrawList.Part = undefined,
block_part: [1]DrawList.Part = undefined,
tinted_pane_part: [1]DrawList.Part = undefined,
crossing_parts: [2][1]DrawList.Part = undefined,
hollow_part: [1]DrawList.Part = undefined,
dispersive_part: [1]DrawList.Part = undefined,
murky_part: [1]DrawList.Part = undefined,

pub fn init(gfx: *renderer.Renderer) !Scene {
    const room = try createRoom(gfx);
    errdefer gfx.destroyMesh(room);
    var box: Shape(1) = .{};
    box.addBox(1, false);
    const box_mesh = try gfx.createMesh(.{ .vertices = &box.vertices, .indices = &box.indices, .name = "box" });
    errdefer gfx.destroyMesh(box_mesh);
    var hollow: Shape(2) = .{};
    hollow.addBox(1, false);
    hollow.addBox(0.7, true);
    return .{
        .gfx = gfx,
        .room = room,
        .box = box_mesh,
        .hollow = try gfx.createMesh(.{ .vertices = &hollow.vertices, .indices = &hollow.indices, .name = "hollow box" }),
        .box_front_layers = Mesh.indexedFrontLayers(&box.vertices, &box.indices),
        .hollow_front_layers = Mesh.indexedFrontLayers(&hollow.vertices, &hollow.indices),
    };
}

pub fn deinit(scene: *Scene) void {
    scene.gfx.destroyMesh(scene.hollow);
    scene.gfx.destroyMesh(scene.box);
    scene.gfx.destroyMesh(scene.room);
}

/// Draws the scene into `list` as it is after `seconds`, seen from `back`
/// metres farther away than the camera's path.
pub fn draw(scene: *Scene, list: *DrawList, looks: *const Looks, seconds: f32, back: f32) !void {
    const path: Vec3 = .{ .x = 2.5 * @sin(seconds * 0.25), .y = 1.6, .z = -5 };
    const target: Vec3 = .{ .x = 0, .y = 1.1, .z = 1 };
    const forward = target.sub(path).normalized();
    const eye = path.sub(forward.scale(back));
    list.camera = .{ .view = .lookTo(eye, forward, .{ .x = 0, .y = 1, .z = 0 }), .fov_y = 1 };
    try list.addLight(.{ .position = .{ .x = 0, .y = 3, .z = -1 }, .intensity = 8, .range = 9 });

    const everywhere: Aabb = .{ .min = .{ .x = -6, .y = 0, .z = -6 }, .max = .{ .x = 6, .y = 4, .z = 6 } };
    scene.surfaces = .{
        .{ .first_index = 0, .index_count = floor_indices, .bounds = everywhere, .material = &looks.floor },
        .{ .first_index = floor_indices, .index_count = 6, .bounds = everywhere, .material = &looks.wall },
    };
    list.world = .{ .mesh = scene.room, .surfaces = &scene.surfaces };

    scene.box_part = .{.{ .first_index = 0, .index_count = box_indices, .material = &looks.box, .bounds = unit_box }};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(.{ .x = 0.8, .y = 0.8, .z = 0.8 }, .{ .x = 0.3, .y = 0.4, .z = 2.2 }), .parts = &scene.box_part });

    scene.far_pane_part = .{scene.boxPart(&looks.far_pane)};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(pane_size, .{ .x = 0, .y = 1.1, .z = 1.2 }), .parts = &scene.far_pane_part });
    scene.near_pane_part = .{scene.boxPart(&looks.near_pane)};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(pane_size, .{ .x = -0.4, .y = 1.1, .z = -0.2 }), .parts = &scene.near_pane_part });

    scene.block_part = .{scene.boxPart(&looks.block)};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(.{ .x = 0.7, .y = 0.7, .z = 0.7 }, .{ .x = 1.3, .y = 0.35, .z = 0.4 }), .parts = &scene.block_part });
    scene.tinted_pane_part = .{scene.boxPart(&looks.tinted_pane)};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(.{ .x = 0.9, .y = 1.2, .z = 0.04 }, .{ .x = -1.8, .y = 0.6, .z = 0.6 }), .parts = &scene.tinted_pane_part });

    for (&scene.crossing_parts, &looks.crossing_panes, [_]f32{ 0.6, -0.6 }) |*part, *material, angle| {
        part.* = .{scene.boxPart(material)};
        const turned = Mat4.fromScale(.{ .x = 1.1, .y = 1.0, .z = 0.03 }).mul(.fromQuat(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, angle)));
        try list.drawMesh(.{ .mesh = scene.box, .transform = turned.mul(.fromTranslation(.{ .x = 2.2, .y = 1.4, .z = -0.8 })), .parts = part });
    }
    scene.hollow_part = .{.{ .first_index = 0, .index_count = 2 * box_indices, .material = &looks.hollow, .bounds = unit_box, .front_layers = scene.hollow_front_layers }};
    try list.drawMesh(.{ .mesh = scene.hollow, .transform = scaled(.{ .x = 0.8, .y = 0.6, .z = 0.8 }, .{ .x = -1.0, .y = 0.3, .z = -1.3 }), .parts = &scene.hollow_part });

    scene.dispersive_part = .{scene.boxPart(&looks.dispersive)};
    const tilted = Mat4.fromScale(.{ .x = 0.7, .y = 0.7, .z = 0.7 }).mul(.fromQuat(.fromAxisAngle(Vec3.normalized(.{ .x = 1, .y = 1, .z = 0 }), 0.8)));
    try list.drawMesh(.{ .mesh = scene.box, .transform = tilted.mul(.fromTranslation(.{ .x = -1.6, .y = 1.9, .z = 1.5 })), .parts = &scene.dispersive_part });
    scene.murky_part = .{scene.boxPart(&looks.murky)};
    try list.drawMesh(.{ .mesh = scene.box, .transform = scaled(.{ .x = 0.6, .y = 0.6, .z = 0.6 }, .{ .x = 0.9, .y = 0.3, .z = -1.6 }), .parts = &scene.murky_part });

    try drawSmoke(list, seconds);
}

const pane_size: Vec3 = .{ .x = 1.8, .y = 1.8, .z = 0.04 };
const unit_box: Aabb = .{ .min = .{ .x = -0.5, .y = -0.5, .z = -0.5 }, .max = .{ .x = 0.5, .y = 0.5, .z = 0.5 } };

fn boxPart(scene: *const Scene, material: *const DrawList.Material) DrawList.Part {
    return .{ .first_index = 0, .index_count = box_indices, .material = material, .bounds = unit_box, .front_layers = scene.box_front_layers };
}

/// A slow puff between the panes, one through the crossing panes, and
/// sparks in front of and behind the far one.
fn drawSmoke(list: *DrawList, seconds: f32) !void {
    try list.drawSprite(.{
        .position = .{ .x = 2.2, .y = 1.3, .z = -0.8 },
        .size = .{ 0.9, 0.9 },
        .rotation = seconds * 0.2,
        .color = .{ 0.9, 0.9, 0.9, 0.8 },
    });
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

/// Unit cubes around the origin, each face with its own vertices.
fn Shape(comptime boxes: usize) type {
    return struct {
        vertices: [boxes * box_vertices]Mesh.Vertex = undefined,
        indices: [boxes * box_indices]u32 = undefined,
        added: usize = 0,

        /// Adds a cube `size` across, facing out, or in when `inward`.
        fn addBox(shape: *@This(), size: f32, inward: bool) void {
            const axes = [_]Vec3{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } };
            const first_vertex = shape.added * box_vertices;
            const first_index = shape.added * box_indices;
            for (0..6) |face| {
                const out = if (face % 2 == 0) axes[face / 2] else axes[face / 2].neg();
                const u = axes[(face / 2 + 1) % 3];
                const v = out.cross(u);
                for (0..4) |c| {
                    const su: f32 = if (c == 1 or c == 2) 0.5 else -0.5;
                    const sv: f32 = if (c >= 2) 0.5 else -0.5;
                    const p = out.scale(0.5).add(u.scale(su)).add(v.scale(sv)).scale(size);
                    const normal = if (inward) out.neg() else out;
                    shape.vertices[first_vertex + face * 4 + c] = .{ .position = p, .color = Mesh.rgb(0xffffff), .normal = normal, .uv = .{ .x = su + 0.5, .y = sv + 0.5 } };
                }
                const base: u32 = @intCast(first_vertex + face * 4);
                // A face's front is where its (b - a) x (c - a) points.
                const order: [6]u32 = if (inward) .{ 0, 2, 1, 0, 3, 2 } else .{ 0, 1, 2, 0, 2, 3 };
                for (order, 0..) |offset, k| shape.indices[first_index + face * 6 + k] = base + offset;
            }
            shape.added += 1;
        }
    };
}

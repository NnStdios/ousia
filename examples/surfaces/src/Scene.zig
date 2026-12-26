//! A room of one world mesh, a box, and a swaying skinned column.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const DrawList = renderer.DrawList;
const Mesh = renderer.Mesh;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;

/// Owns its meshes; free with `deinit`.
pub const Scene = @This();

/// How each thing looks; must stay alive until the list is drawn.
pub const Looks = struct {
    floor: renderer.DrawList.Material = .{ .base_color = .gray(0.12), .specular_roughness = .of(0.8), .grid = true },
    wall: renderer.DrawList.Material = .{ .base_color = .gray(0.15) },
    box: renderer.DrawList.Material = .{ .base_color = .gray(0.35) },
    column: renderer.DrawList.Material = .{ .base_color = .gray(0.35) },
};

const column_sides = 24;
const column_rings = 16;
const column_height = 2.4;
const column_radius = 0.5;

const floor_indices = 6;

gfx: *renderer.Renderer,
room: Mesh,
box: Mesh,
column: Mesh,
surfaces: [2]DrawList.World.Surface = undefined,
box_part: [1]DrawList.Part = undefined,
column_part: [1]DrawList.Part = undefined,

pub fn init(gfx: *renderer.Renderer) !Scene {
    const room = try createRoom(gfx);
    errdefer gfx.destroyMesh(room);
    const box = try createBox(gfx);
    errdefer gfx.destroyMesh(box);
    return .{ .gfx = gfx, .room = room, .box = box, .column = try createColumn(gfx) };
}

pub fn deinit(scene: *Scene) void {
    scene.gfx.destroyMesh(scene.column);
    scene.gfx.destroyMesh(scene.box);
    scene.gfx.destroyMesh(scene.room);
}

/// Draws the scene into `list` as it is after `seconds`, with `overlays` on everything.
pub fn draw(scene: *Scene, list: *DrawList, looks: *const Looks, overlays: renderer.Overlay.Set, seconds: f32) !void {
    const eye: Vec3 = .{ .x = 3 * @sin(seconds * 0.3), .y = 2.2, .z = -6 };
    const target: Vec3 = .{ .x = 0, .y = 1.2, .z = 1 };
    list.camera = .{ .view = .lookTo(eye, target.sub(eye).normalized(), .{ .x = 0, .y = 1, .z = 0 }), .fov_y = 1 };
    try list.addLight(.{ .position = .{ .x = 0, .y = 3, .z = -1 }, .intensity = 8, .range = 8 });

    const everywhere: core.math.Aabb = .{ .min = .{ .x = -6, .y = 0, .z = -6 }, .max = .{ .x = 6, .y = 4, .z = 6 } };
    scene.surfaces = .{
        .{ .first_index = 0, .index_count = floor_indices, .bounds = everywhere, .material = &looks.floor, .overlays = overlays },
        .{ .first_index = floor_indices, .index_count = 6, .bounds = everywhere, .material = &looks.wall, .overlays = overlays },
    };
    list.world = .{ .mesh = scene.room, .surfaces = &scene.surfaces };

    scene.box_part = .{.{ .first_index = 0, .index_count = 36, .material = &looks.box }};
    const turn = Mat4.fromQuat(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, seconds * 0.5));
    try list.drawMesh(.{ .mesh = scene.box, .transform = turn.mul(.fromTranslation(.{ .x = -1.6, .y = 1, .z = 0.5 })), .parts = &scene.box_part, .overlays = overlays });

    scene.column_part = .{.{ .first_index = 0, .index_count = column_sides * column_rings * 6, .material = &looks.column }};
    const sway = Mat4.fromQuat(.fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, 0.4 * @sin(seconds * 1.5)));
    try list.drawSkinned(
        .{ .mesh = scene.column, .transform = .fromTranslation(.{ .x = 1.6, .y = 0, .z = 0.5 }), .parts = &scene.column_part, .overlays = overlays },
        &.{ .identity, sway },
    );
}

fn createRoom(gfx: *renderer.Renderer) !Mesh {
    const floor_up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    const wall_out: Vec3 = .{ .x = 0, .y = 0, .z = -1 };
    const vertices = [_]Mesh.Vertex{
        corner(-6, 0, -6, floor_up), corner(-6, 0, 3, floor_up), corner(6, 0, 3, floor_up), corner(6, 0, -6, floor_up),
        corner(-6, 0, 3, wall_out),  corner(-6, 4, 3, wall_out), corner(6, 4, 3, wall_out), corner(6, 0, 3, wall_out),
    };
    const indices = [_]u32{ 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7 };
    return gfx.createMesh(.{ .vertices = &vertices, .indices = &indices, .name = "room" });
}

fn corner(x: f32, y: f32, z: f32, normal: Vec3) Mesh.Vertex {
    return .{ .position = .{ .x = x, .y = y, .z = z }, .color = Mesh.rgb(0xffffff), .normal = normal, .uv = .{ .x = x, .y = -y - z } };
}

fn createBox(gfx: *renderer.Renderer) !Mesh {
    const axes = [3][3]Vec3{
        .{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } },
        .{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 0 } },
        .{ .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
    };
    var vertices: [24]Mesh.Vertex = undefined;
    var indices: [36]u32 = undefined;
    var face: u32 = 0;
    for (axes) |axis| {
        for ([_]f32{ 1, -1 }) |side| {
            const normal = axis[0].scale(side);
            const u = axis[1].scale(side);
            for ([_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }, vertices[face * 4 ..][0..4]) |at, *vertex| {
                const p = normal.add(u.scale(at[0])).add(axis[2].scale(at[1])).scale(0.8);
                vertex.* = .{ .position = p, .color = Mesh.rgb(0xffffff), .normal = normal, .uv = .{ .x = at[0], .y = at[1] } };
            }
            for ([_]u32{ 0, 1, 2, 0, 2, 3 }, indices[face * 6 ..][0..6]) |index, *out| out.* = face * 4 + index;
            face += 1;
        }
    }
    return gfx.createMesh(.{ .vertices = &vertices, .indices = &indices, .name = "box" });
}

/// Follows joint 0 at its foot and joint 1 at its top.
fn createColumn(gfx: *renderer.Renderer) !Mesh {
    const row = column_sides + 1;
    var vertices: [row * (column_rings + 1)]Mesh.Vertex = undefined;
    var skin: [vertices.len]Mesh.SkinWeights = undefined;
    for (0..column_rings + 1) |ring| {
        const up = @as(f32, @floatFromInt(ring)) / column_rings;
        const top: u16 = @round(up * 65535);
        for (0..row) |side| {
            const around = @as(f32, @floatFromInt(side)) / column_sides;
            const normal: Vec3 = .{ .x = @cos(around * 2 * std.math.pi), .y = 0, .z = @sin(around * 2 * std.math.pi) };
            const at = ring * row + side;
            vertices[at] = .{
                .position = .{ .x = normal.x * column_radius, .y = up * column_height, .z = normal.z * column_radius },
                .color = Mesh.rgb(0xffffff),
                .normal = normal,
                .uv = .{ .x = around * 3, .y = up * 2 },
            };
            skin[at] = .{ .joints = .{ 0, 1, 0, 0 }, .weights = .{ 65535 - top, top, 0, 0 } };
        }
    }
    var indices: [column_sides * column_rings * 6]u32 = undefined;
    for (0..column_rings) |ring| {
        for (0..column_sides) |side| {
            const a: u32 = @intCast(ring * row + side);
            indices[(ring * column_sides + side) * 6 ..][0..6].* = .{ a, a + row, a + row + 1, a, a + row + 1, a + 1 };
        }
    }
    return gfx.createMesh(.{ .vertices = &vertices, .indices = &indices, .skin = &skin, .name = "column" });
}

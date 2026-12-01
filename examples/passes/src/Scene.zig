//! Boxes turning on a floor, some of them glowing, two of them chosen.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const DrawList = renderer.DrawList;
const Mesh = renderer.Mesh;
const Mat4 = core.math.Mat4;
const Quat = core.math.Quat;
const Vec3 = core.math.Vec3;

/// Owns its meshes and list; free with `deinit`.
pub const Scene = @This();

/// Looks straight down on the boxes.
pub const from_above: DrawList.Camera = .{
    .view = .lookTo(.{ .x = 0, .y = 16, .z = 0 }, .{ .x = 0, .y = -1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }),
    .fov_y = 1,
};

const box_count = 10;
const ring_radius = 5;
const fov_y = 1.1;

gfx: *renderer.Renderer,
box: Mesh,
floor: Mesh,
/// Every third box, also drawn in the main list.
chosen: DrawList,

pub fn init(gpa: std.mem.Allocator, gfx: *renderer.Renderer) !Scene {
    const box = try createBox(gfx, "box", .{ .x = 0.6, .y = 0.6, .z = 0.6 }, 0x4f8fd0);
    errdefer gfx.destroyMesh(box);
    return .{
        .gfx = gfx,
        .box = box,
        .floor = try createBox(gfx, "floor", .{ .x = 9, .y = 0.1, .z = 9 }, 0x8a8a80),
        .chosen = .init(gpa),
    };
}

pub fn deinit(scene: *Scene) void {
    scene.chosen.deinit();
    scene.gfx.destroyMesh(scene.floor);
    scene.gfx.destroyMesh(scene.box);
}

/// Draws the scene into `list` as it is after `seconds`, and the chosen boxes into `chosen`.
pub fn draw(scene: *Scene, list: *DrawList, seconds: f32) !void {
    const eye: Vec3 = .{ .x = 10 * @cos(seconds * 0.2), .y = 4.5, .z = 10 * @sin(seconds * 0.2) };
    list.camera = .{ .view = .lookTo(eye, eye.scale(-1).normalized(), .{ .x = 0, .y = 1, .z = 0 }), .fov_y = fov_y };
    scene.chosen.reset(.{ 0, 0, 0, 0 });
    scene.chosen.camera = list.camera;

    try list.drawMesh(.{ .mesh = scene.floor, .transform = .fromTranslation(.{ .x = 0, .y = -0.8, .z = 0 }) });
    for (0..box_count) |i| {
        const angle = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / box_count;
        const at: Vec3 = .{ .x = ring_radius * @cos(angle), .y = 0.5, .z = ring_radius * @sin(angle) };
        const turn = Mat4.fromQuat(.fromAxisAngle(.{ .x = 0.3, .y = 1, .z = 0 }, seconds + angle));
        const box: DrawList.MeshDraw = .{ .mesh = scene.box, .transform = turn.mul(.fromTranslation(at)) };
        try list.drawMesh(box);
        if (i % 3 == 0) try scene.chosen.drawMesh(box);
    }
    for (0..3) |i| {
        const angle = seconds * 0.8 + 2.1 * @as(f32, @floatFromInt(i));
        try list.drawSprite(.{
            .position = .{ .x = 2.5 * @cos(angle), .y = 1.2, .z = 2.5 * @sin(angle) },
            .size = .{ 0.5, 0.5 },
            .rotation = seconds,
            .color = .{ 6, 3.2, 0.9, 1 },
        });
    }
}

fn createBox(gfx: *renderer.Renderer, name: []const u8, half: Vec3, color: u24) !Mesh {
    const axes = [3][3]Vec3{
        .{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } },
        .{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 0 } },
        .{ .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } },
    };
    var vertices: std.ArrayList(Mesh.Vertex) = .empty;
    var vertex_buffer: [24]Mesh.Vertex = undefined;
    vertices = .initBuffer(&vertex_buffer);
    var indices: [36]u32 = undefined;
    var face: u32 = 0;
    for (axes) |axis| {
        for ([_]f32{ 1, -1 }) |side| {
            const normal = axis[0].scale(side);
            const u = axis[1].scale(side);
            for ([_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |corner| {
                const p = normal.add(u.scale(corner[0])).add(axis[2].scale(corner[1]));
                vertices.appendAssumeCapacity(.{
                    .position = .{ .x = p.x * half.x, .y = p.y * half.y, .z = p.z * half.z },
                    .color = Mesh.rgb(color),
                    .normal = normal,
                });
            }
            for ([_]u32{ 0, 1, 2, 0, 2, 3 }, indices[face * 6 ..][0..6]) |corner, *index| index.* = face * 4 + corner;
            face += 1;
        }
    }
    return gfx.createMesh(.{ .vertices = vertices.items, .indices = &indices, .name = name });
}

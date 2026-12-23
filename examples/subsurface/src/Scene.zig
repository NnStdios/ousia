//! A dim room with a head on a stand, a block of wax, and a leaf in it, and
//! a lamp circling them. The skin of the head is thick but at its ears.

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
    room: DrawList.Material = .{ .base_color = .gray(0.4), .specular_roughness = .of(0.8) },
    stand: DrawList.Material = .{ .base_color = .gray(0.08), .specular_roughness = .of(0.5) },
    skin: DrawList.Material = .{
        .specular_roughness = .of(0.4),
        // Red goes farthest, by the scale's default, as in skin.
        .subsurface = .{ .color = .{ .value = .{ 0.8, 0.5, 0.4 } }, .radius = .of(0.003) },
    },
    wax: DrawList.Material = .{
        .specular_roughness = .of(0.3),
        .subsurface = .{ .color = .{ .value = .{ 0.9, 0.8, 0.6 } }, .radius = .of(0.015) },
    },
    // Too thin to have an inside: its other side's light comes straight through.
    leaf: DrawList.Material = .{
        .specular_roughness = .of(0.5),
        .thin_walled = true,
        .double_sided = true,
        .subsurface = .{ .color = .{ .value = .{ 0.25, 0.6, 0.1 } } },
    },
};

/// The light around everything, too little to hide what the lamp does.
const dim: DrawList.AmbientCube = @splat(.{ 0.04, 0.045, 0.055 });

gpa: std.mem.Allocator,
gfx: *renderer.Renderer,
room: Thing,
stand: Thing,
head: Thing,
wax: Thing,
leaf: Thing,

pub fn init(gpa: std.mem.Allocator, gfx: *renderer.Renderer) !Scene {
    var shape: Shape = .{ .gpa = gpa };
    defer shape.deinit();

    try shape.addBox(.{ .x = 0, .y = -0.05, .z = 0 }, .{ .x = 3, .y = 0.05, .z = 3 });
    try shape.addBox(.{ .x = 0, .y = 1, .z = 1.5 }, .{ .x = 3, .y = 1, .z = 0.05 });
    const room = try shape.finish(gfx, "room");
    errdefer gfx.destroyMesh(room.mesh);
    try shape.addBox(.{ .x = 0, .y = 0.45, .z = 0 }, .{ .x = 0.5, .y = 0.45, .z = 0.15 });
    const stand = try shape.finish(gfx, "stand");
    errdefer gfx.destroyMesh(stand.mesh);

    try shape.addBall(.{ .x = 0, .y = 1.16, .z = 0 }, .{ .x = 0.078, .y = 0.115, .z = 0.098 }, .identity, .whole);
    try shape.addBall(.{ .x = 0, .y = 1.0, .z = 0.015 }, .{ .x = 0.05, .y = 0.14, .z = 0.055 }, .identity, .whole);
    // Its far half, inside the head, would end it there, thin enough to glow.
    try shape.addBall(.{ .x = 0, .y = 1.145, .z = -0.09 }, .{ .x = 0.014, .y = 0.026, .z = 0.028 }, .identity, .near_half);
    for ([_]f32{ -1, 1 }) |side| {
        const outward: Quat = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, side * ear_turn);
        try shape.addBall(.{ .x = side * 0.088, .y = 1.16, .z = 0.018 }, .{ .x = 0.02, .y = 0.033, .z = 0.004 }, outward, .whole);
    }
    const head = try shape.finish(gfx, "head");
    errdefer gfx.destroyMesh(head.mesh);

    try shape.addBox(.{ .x = -0.28, .y = 1.0, .z = 0 }, .{ .x = 0.09, .y = 0.1, .z = 0.05 });
    const wax = try shape.finish(gfx, "wax");
    errdefer gfx.destroyMesh(wax.mesh);
    try shape.addBox(.{ .x = 0.27, .y = 1.04, .z = 0 }, .{ .x = 0.06, .y = 0.1, .z = 0.0005 });
    return .{ .gpa = gpa, .gfx = gfx, .room = room, .stand = stand, .head = head, .wax = wax, .leaf = try shape.finish(gfx, "leaf") };
}

/// How far back the ears' outer edges are turned, radians.
const ear_turn = 0.6;

pub fn deinit(scene: *Scene) void {
    for ([_]Thing{ scene.room, scene.stand, scene.head, scene.wax, scene.leaf }) |thing| scene.gfx.destroyMesh(thing.mesh);
}

/// Draws the scene into `list` as it is after `seconds`, seen from `back`
/// metres farther away than usual.
pub fn draw(scene: *Scene, list: *DrawList, looks: *const Looks, seconds: f32, back: f32) !void {
    const eye: Vec3 = .{ .x = 0, .y = 1.15, .z = -0.75 - back };
    list.camera = .{ .view = .lookTo(eye, .{ .x = 0, .y = -0.06, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 }), .fov_y = 0.6 };
    try scene.room.draw(list, &looks.room);
    try scene.stand.draw(list, &looks.stand);
    try scene.head.draw(list, &looks.skin);
    try scene.wax.draw(list, &looks.wax);
    try scene.leaf.draw(list, &looks.leaf);

    const angle = seconds * (2 * std.math.pi / lamp_period);
    const lamp: Vec3 = .{ .x = 0.45 * @sin(angle), .y = 1.25, .z = -0.45 * @cos(angle) };
    try list.addLight(.{ .position = lamp, .color = .{ 1, 0.85, 0.7 }, .intensity = 0.5, .range = 3 });
    try list.drawSprite(.{ .position = lamp, .size = .{ 0.02, 0.02 }, .color = .{ 4, 3.4, 2.8, 1 }, .blend = .additive });
    try list.addLight(.{
        .position = .{ .x = -0.5, .y = 1.5, .z = -0.7 },
        .intensity = 0.5,
        .range = 3,
        .spot = .{ .direction = Vec3.normalized(.{ .x = 0.16, .y = -0.48, .z = 0.65 }), .cone_inner = 0.1, .cone_outer = 0.101 },
    });
}

/// Seconds the lamp takes to go round.
const lamp_period = 8.0;

/// A mesh of one material.
const Thing = struct {
    mesh: Mesh,
    /// What it is drawn as, its material filled in by `draw`.
    part: [1]DrawList.Part,

    fn draw(thing: *Thing, list: *DrawList, material: *const DrawList.Material) !void {
        thing.part[0].material = material;
        try list.drawMesh(.{ .mesh = thing.mesh, .transform = .identity, .parts = &thing.part, .ambient = dim });
    }
};

/// Boxes and balls being put together into a mesh.
const Shape = struct {
    gpa: std.mem.Allocator,
    vertices: std.ArrayList(Mesh.Vertex) = .empty,
    indices: std.ArrayList(u32) = .empty,

    const rings = 32;
    const segments = 64;

    fn deinit(shape: *Shape) void {
        shape.vertices.deinit(shape.gpa);
        shape.indices.deinit(shape.gpa);
    }

    /// The mesh of what was added, leaving nothing.
    fn finish(shape: *Shape, gfx: *renderer.Renderer, name: []const u8) !Thing {
        const mesh = try gfx.createMesh(.{ .vertices = shape.vertices.items, .indices = shape.indices.items, .name = name });
        var bounds: Aabb = .{ .min = shape.vertices.items[0].position, .max = shape.vertices.items[0].position };
        for (shape.vertices.items) |vertex| bounds = bounds.merged(.{ .min = vertex.position, .max = vertex.position });
        const part: DrawList.Part = .{ .first_index = 0, .index_count = @intCast(shape.indices.items.len), .bounds = bounds };
        shape.vertices.clearRetainingCapacity();
        shape.indices.clearRetainingCapacity();
        return .{ .mesh = mesh, .part = .{part} };
    }

    /// A box reaching `half` from `center` along each axis.
    fn addBox(shape: *Shape, center: Vec3, half: Vec3) !void {
        const axes = [_]Vec3{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } };
        for (0..6) |face| {
            const out = if (face % 2 == 0) axes[face / 2] else axes[face / 2].neg();
            const u = axes[(face / 2 + 1) % 3];
            const v = out.cross(u);
            const first: u32 = @intCast(shape.vertices.items.len);
            for ([_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } }) |corner| {
                const offset = out.add(u.scale(corner[0])).add(v.scale(corner[1]));
                try shape.addVertex(center.add(stretched(offset, half)), out);
            }
            for ([_]u32{ 0, 1, 2, 0, 2, 3 }) |i| try shape.indices.append(shape.gpa, first + i);
        }
    }

    /// A ball stretched to reach `half` from `center` along each axis, then
    /// turned by `turn`, or its half toward -Z, open behind.
    fn addBall(shape: *Shape, center: Vec3, half: Vec3, turn: Quat, extent: enum { whole, near_half }) !void {
        const first: u32 = @intCast(shape.vertices.items.len);
        for (0..rings + 1) |ring| for (0..segments + 1) |segment| {
            const down = @as(f32, @floatFromInt(ring)) / rings * std.math.pi;
            const part = @as(f32, @floatFromInt(segment)) / segments;
            const around: f32 = switch (extent) {
                .whole => part * 2 * std.math.pi,
                .near_half => (1 + part) * std.math.pi,
            };
            const on_ball: Vec3 = .{ .x = @sin(down) * @cos(around), .y = @cos(down), .z = @sin(down) * @sin(around) };
            // Stretched, a surface turns the other way than its points move.
            const normal: Vec3 = .{ .x = on_ball.x / half.x, .y = on_ball.y / half.y, .z = on_ball.z / half.z };
            try shape.addVertex(center.add(turn.rotate(stretched(on_ball, half))), turn.rotate(normal.normalized()));
        };
        for (0..rings) |ring| for (0..segments) |segment| {
            const a: u32 = first + @as(u32, @intCast(ring * (segments + 1) + segment));
            const below = a + segments + 1;
            // A face's front is where its (b - a) x (c - a) points.
            for ([_]u32{ a, a + 1, below, a + 1, below + 1, below }) |i| try shape.indices.append(shape.gpa, i);
        };
    }

    fn addVertex(shape: *Shape, position: Vec3, normal: Vec3) !void {
        try shape.vertices.append(shape.gpa, .{ .position = position, .color = Mesh.rgb(0xffffff), .normal = normal, .uv = .{ .x = 0, .y = 0 } });
    }
};

fn stretched(point: Vec3, by: Vec3) Vec3 {
    return .{ .x = point.x * by.x, .y = point.y * by.y, .z = point.z * by.z };
}

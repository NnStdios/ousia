//! A yard with fog over its floor: a wall across half of it, crates, a thin
//! post, a fence, and a ball rolling round in a circle, in and out of sight
//! behind them.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const DrawList = renderer.DrawList;
const GroundFog = renderer.GroundFog;
const Mesh = renderer.Mesh;
const Mat4 = core.math.Mat4;
const Vec3 = core.math.Vec3;
const Aabb = core.math.Aabb;

/// Owns its meshes; free with `deinit`.
pub const Scene = @This();

/// How the yard is looked at.
pub const View = struct {
    turn_degrees: f32,
    down_degrees: f32,
    /// m.
    eye_height: f32,
    fog: bool,
    among: Among,

    /// Where the row of things that blend is, if there is one.
    pub const Among = union(enum) {
        none,
        /// Through the fog and back.
        sliding,
        /// This far behind the middle of the yard, m.
        held: f32,

        fn place(among: Among, seconds: f32) ?f32 {
            return switch (among) {
                .none => null,
                .sliding => 8 * @cos(seconds * (2 * std.math.pi / slide_seconds)),
                .held => |away| away,
            };
        }
    };
};

/// How long the things that blend take there and back.
const slide_seconds = 16.0;

/// An evening sun that casts shadows.
pub const sky: renderer.Sky = made: {
    var made: renderer.Sky = .{};
    made.layers[1].sun.direction = .{ .x = 0.6, .y = 0.48, .z = 0.64 };
    made.layers[1].sun.use = .shadowed;
    break :made made;
};

/// The ball's circle and how long it takes round it, m and s.
const circle = 3.0;
const circle_seconds = 5.0;
const ball_radius = 0.4;

/// What the fog flows round, as boxes: their middles and how far they reach.
const standing = [_][2]Vec3{
    // The wall.
    .{ .{ .x = 5, .y = 1.5, .z = 0 }, .{ .x = 3.5, .y = 1.5, .z = 0.15 } },
    // Crates.
    .{ .{ .x = -5, .y = 0.5, .z = 2 }, .{ .x = 0.5, .y = 0.5, .z = 0.5 } },
    .{ .{ .x = -5.6, .y = 0.25, .z = 0.6 }, .{ .x = 0.25, .y = 0.25, .z = 0.25 } },
};

gpa: std.mem.Allocator,
gfx: *renderer.Renderer,
yard: Thing,
things: Thing,
ball: Thing,
pane: Thing,
glass: Thing,
ground: DrawList.Material = .{ .base_color = .gray(0.03), .specular_roughness = .of(0.9) },
painted: DrawList.Material = .{ .base_color = .{ .value = .{ 0.2, 0.12, 0.07 } }, .specular_roughness = .of(0.7) },
red: DrawList.Material = .{ .base_color = .{ .value = .{ 0.6, 0.05, 0.03 } }, .specular_roughness = .of(0.4) },
red_glass: DrawList.Material = .{ .base_color = .gray(0.8), .specular_roughness = .of(0.05), .transmission = .{ .weight = .of(1), .color = .{ .value = .{ 0.9, 0.25, 0.2 } } }, .thin_walled = true },
half_there: DrawList.Material = .{ .base_color = .{ .value = .{ 0.1, 0.3, 0.6 } }, .geometry_opacity = .of(0.5), .blend = true },

/// Fog `width` metres wide each way.
pub fn init(gpa: std.mem.Allocator, gfx: *renderer.Renderer, width: f32) !Scene {
    var shape: Shape = .{ .gpa = gpa };
    defer shape.deinit();

    try shape.addBox(.{ .x = 0, .y = -0.05, .z = 0 }, .{ .x = 40, .y = 0.05, .z = 40 });
    const yard = try shape.finish(gfx, "yard");
    errdefer gfx.destroyMesh(yard.mesh);
    for (standing) |box| try shape.addBox(box[0], box[1]);
    try shape.addBox(.{ .x = -1.2, .y = 1, .z = -5 }, .{ .x = 0.02, .y = 1, .z = 0.02 });
    for (0..24) |i| try shape.addBox(.{ .x = -4.6 + 0.12 * @as(f32, @floatFromInt(i)), .y = 0.5, .z = -3.5 }, .{ .x = 0.015, .y = 0.5, .z = 0.015 });
    for ([_]f32{ 0.2, 0.9 }) |height| try shape.addBox(.{ .x = -3.2, .y = height, .z = -3.5 }, .{ .x = 1.4, .y = 0.02, .z = 0.01 });
    const things = try shape.finish(gfx, "things");
    errdefer gfx.destroyMesh(things.mesh);
    try shape.addBall(ball_radius);
    const ball = try shape.finish(gfx, "ball");
    errdefer gfx.destroyMesh(ball.mesh);
    try shape.addBox(.{ .x = 0, .y = 0.6, .z = 0 }, .{ .x = 0.5, .y = 0.6, .z = 0.02 });
    const pane = try shape.finish(gfx, "pane");
    errdefer gfx.destroyMesh(pane.mesh);

    const fog: GroundFog = .{ .position = .zero, .size = .{ .x = width, .y = 0.6, .z = width } };
    const grid = fog.grid();
    const blocked = try gpa.alloc(bool, grid.count());
    defer gpa.free(blocked);
    for (blocked, 0..) |*cell, i| cell.* = isBlocked(grid.cellMiddle(i % grid.width, i / grid.width));
    try gfx.setGroundFogs(&.{.{ .fog = fog, .blocked = blocked }});
    return .{ .gpa = gpa, .gfx = gfx, .yard = yard, .things = things, .ball = ball, .pane = pane, .glass = pane };
}

fn isBlocked(place: [2]f32) bool {
    for (standing) |box| {
        if (@abs(place[0] - box[0].x) <= box[1].x and @abs(place[1] - box[0].z) <= box[1].z) return true;
    }
    return false;
}

pub fn deinit(scene: *Scene) void {
    for ([_]Thing{ scene.yard, scene.things, scene.ball, scene.pane }) |thing| scene.gfx.destroyMesh(thing.mesh);
}

/// What the ball does to the fog after `seconds`.
pub fn ballAt(seconds: f32) GroundFog.Stirrer {
    const turned = seconds * (2 * std.math.pi / circle_seconds);
    const speed = circle * 2 * std.math.pi / circle_seconds;
    return .{
        .position = .{ .x = circle * @sin(turned) - 1, .y = 0, .z = circle * @cos(turned) - 1.5 },
        .velocity = .{ .x = speed * @cos(turned), .y = 0, .z = -speed * @sin(turned) },
        .radius = ball_radius,
        .height = 2 * ball_radius,
    };
}

/// Draws the yard into `list` as it is after `seconds`.
pub fn draw(scene: *Scene, list: *DrawList, seconds: f32, view: View) !void {
    const turn = view.turn_degrees * (std.math.pi / 180.0);
    const down = view.down_degrees * (std.math.pi / 180.0);
    const ahead: Vec3 = .{ .x = @sin(turn) * @cos(down), .y = -@sin(down), .z = @cos(turn) * @cos(down) };
    list.camera = .{ .view = .lookTo(.{ .x = 0, .y = view.eye_height, .z = -9 }, ahead, .{ .x = 0, .y = 1, .z = 0 }), .fov_y = 1.0 };
    list.ground_fog = view.fog;
    try scene.yard.draw(list, &scene.ground, .zero);
    try scene.things.draw(list, &scene.painted, .zero);
    const ball = ballAt(seconds).position;
    try scene.ball.draw(list, &scene.red, ball.add(.{ .x = 0, .y = ball_radius, .z = 0 }));
    if (view.among.place(seconds)) |place| try scene.drawAmong(list, place);
    try list.addLight(.{ .position = .{ .x = 3, .y = 1, .z = -1.2 }, .color = .{ 1, 0.55, 0.2 }, .intensity = 6, .range = 6 });
}

/// Draws what blends in a row across the yard, `place` metres behind its middle.
fn drawAmong(scene: *Scene, list: *DrawList, place: f32) !void {
    try scene.glass.draw(list, &scene.red_glass, .{ .x = -2.4, .y = 0, .z = place });
    try scene.pane.draw(list, &scene.half_there, .{ .x = -1.2, .y = 0, .z = place });
    try list.drawSprite(.{ .position = .{ .x = 0, .y = 0.5, .z = place }, .size = .{ 0.9, 0.9 }, .color = .{ 0.15, 0.15, 0.15, 0.6 } });
    try list.drawSprite(.{ .position = .{ .x = 1.2, .y = 0.5, .z = place }, .size = .{ 0.9, 0.9 }, .color = .{ 0.8, 0.4, 0.1, 0.5 }, .blend = .additive });
    // The same puff anew each frame, as particles once played cannot be moved.
    scene.gfx.clearParticles();
    try scene.gfx.playParticles(.{
        .emitter = .{
            .count = 40,
            .texture = null,
            .blend = .alpha,
            .lifetime_seconds = .exactly(1),
            .start_radius = .{ .min = 0, .max = 0.5 },
            .size_start = .exactly(0.12),
            .size_end = .exactly(0.12),
            .color_start = .{ 0.1, 0.5, 0.1, 0.8 },
            .color_end = .{ 0.1, 0.5, 0.1, 0.8 },
        },
        .origin = .{ .x = 2.4, .y = 0.5, .z = place },
        .seed = 7,
    });
    list.particles = true;
}

/// A mesh of one material.
const Thing = struct {
    mesh: Mesh,
    /// What it is drawn as, its material filled in by `draw`.
    part: [1]DrawList.Part,

    fn draw(thing: *Thing, list: *DrawList, material: *const DrawList.Material, position: Vec3) !void {
        thing.part[0].material = material;
        try list.drawMesh(.{ .mesh = thing.mesh, .transform = .fromTranslation(position), .parts = &thing.part });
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

    /// A ball of `radius` around the origin.
    fn addBall(shape: *Shape, radius: f32) !void {
        const first: u32 = @intCast(shape.vertices.items.len);
        for (0..rings + 1) |ring| for (0..segments + 1) |segment| {
            const down = @as(f32, @floatFromInt(ring)) / rings * std.math.pi;
            const around = @as(f32, @floatFromInt(segment)) / segments * 2 * std.math.pi;
            const on_ball: Vec3 = .{ .x = @sin(down) * @cos(around), .y = @cos(down), .z = @sin(down) * @sin(around) };
            try shape.addVertex(on_ball.scale(radius), on_ball);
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

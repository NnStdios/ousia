//! A room with a few boxes of known size, which look right only when the
//! headset's scale, height, and tracking are.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const vr = @import("vr");
const AppVr = @import("app_vr").AppVr;
const DrawList = renderer.DrawList;
const Mesh = renderer.Mesh;
const Aabb = core.math.Aabb;
const Mat4 = core.math.Mat4;
const Pose = core.math.Pose;
const Vec3 = core.math.Vec3;

/// Owns its meshes; must not move while a list drawn with it lives. Free with `deinit`.
pub const Scene = @This();

/// What the window shows without a headset.
pub const flat_camera: DrawList.Camera = .{ .view = .lookTo(.{ .x = 0, .y = 1.6, .z = 0 }, .{ .x = 0, .y = -0.1, .z = 1 }, .{ .x = 0, .y = 1, .z = 0 }), .fov_y = 1.2 };

const Box = struct {
    at: Pose,
    /// Edges, m.
    size: Vec3,
    color: u24,
    held_by: ?vr.Controllers.Hand = null,
    /// Where it is for the hand holding it.
    in_hand: Pose = .{},
};

const room: Aabb = .{ .min = .{ .x = -4, .y = 0, .z = -4 }, .max = .{ .x = 4, .y = 3, .z = 4 } };
const face_indices = 6;
const box_indices = 6 * face_indices;
/// Of the room: right, left, up, down, ahead, and behind of where the player starts.
const room_colors = [6]u24{ 0xb06060, 0x6070b0, 0xc8c8c8, 0x707070, 0x70a070, 0xa09050 };
const hand_colors = [vr.Controllers.hand_count]u24{ 0x3070ff, 0xff5030 };
const joint_color = 0xe8b890;
const pointer_length: f32 = 3;

gfx: *renderer.Renderer,
room_mesh: Mesh,
/// One metre along every edge, and white.
box_mesh: Mesh,
wall: DrawList.Material = .{ .specular_roughness = .of(0.9), .grid = true },
surfaces: [1]DrawList.World.Surface = undefined,
boxes: [4]Box = .{
    // A metre stick, a table's height, and something for each hand.
    .{ .at = .{ .position = .{ .x = -1.5, .y = 0.5, .z = 2 } }, .size = .{ .x = 0.05, .y = 1, .z = 0.05 }, .color = 0xffffff },
    .{ .at = .{ .position = .{ .x = 0, .y = 0.375, .z = 1.6 } }, .size = .{ .x = 1.2, .y = 0.75, .z = 0.6 }, .color = 0x8a5a30 },
    .{ .at = .{ .position = .{ .x = -0.3, .y = 0.85, .z = 1.5 } }, .size = .{ .x = 0.2, .y = 0.2, .z = 0.2 }, .color = 0x30b0e0 },
    .{ .at = .{ .position = .{ .x = 0.3, .y = 0.85, .z = 1.5 } }, .size = .{ .x = 0.2, .y = 0.2, .z = 0.2 }, .color = 0xe0a020 },
},
/// Materials of the boxes, the pointers, and the joints, by colour.
paints: [paint_colors.len]DrawList.Material = undefined,
parts: [paint_colors.len][1]DrawList.Part = undefined,

const paint_colors = [_]u24{ 0xffffff, 0x8a5a30, 0x30b0e0, 0xe0a020, hand_colors[0], hand_colors[1], joint_color };

pub fn init(gfx: *renderer.Renderer) !Scene {
    const inside = boxMesh(room, room_colors, true);
    const room_mesh = try gfx.createMesh(.{ .vertices = &inside.vertices, .indices = &inside.indices, .name = "room" });
    errdefer gfx.destroyMesh(room_mesh);
    const box = boxMesh(.fromCenterHalf(.zero, .{ .x = 0.5, .y = 0.5, .z = 0.5 }), @splat(0xffffff), false);
    var scene: Scene = .{
        .gfx = gfx,
        .room_mesh = room_mesh,
        .box_mesh = try gfx.createMesh(.{ .vertices = &box.vertices, .indices = &box.indices, .name = "box" }),
    };
    for (&scene.paints, paint_colors) |*paint, color| {
        paint.* = .{ .base_color = .{ .value = linear(color) }, .specular_roughness = .of(0.6) };
    }
    return scene;
}

pub fn deinit(scene: *Scene) void {
    scene.gfx.destroyMesh(scene.box_mesh);
    scene.gfx.destroyMesh(scene.room_mesh);
}

/// Draws the room and its boxes into `list`.
pub fn draw(scene: *Scene, list: *DrawList) !void {
    scene.surfaces[0] = .{ .first_index = 0, .index_count = box_indices, .bounds = room, .material = &scene.wall };
    list.world = .{ .mesh = scene.room_mesh, .surfaces = &scene.surfaces };
    try list.lights.append(list.gpa, .{ .position = .{ .x = 0, .y = 2.7, .z = 1 }, .color = .{ 1, 0.95, 0.85 }, .intensity = 14, .range = 9 });
    for (scene.boxes) |box| try scene.drawBox(list, box.at, box.size, box.color);
}

/// Draws the controllers and hands into `list`, for play space at `origin`.
pub fn drawHands(scene: *Scene, list: *DrawList, app_vr: *const AppVr, origin: Pose) !void {
    for (std.enums.values(vr.Controllers.Hand), hand_colors) |hand, color| {
        const state = app_vr.controllers.get(hand);
        if (state.grip) |grip| try scene.drawBox(list, within(origin, grip), .{ .x = 0.04, .y = 0.04, .z = 0.12 }, color);
        if (state.aim) |aim| {
            const middle: Pose = .{ .position = aim.apply(.{ .x = 0, .y = 0, .z = pointer_length / 2 }), .rotation = aim.rotation };
            const thickness: f32 = if (state.buttons.trigger) 0.006 else 0.003;
            try scene.drawBox(list, within(origin, middle), .{ .x = thickness, .y = thickness, .z = pointer_length }, color);
        }
        const hands = if (app_vr.hands) |*hands| hands else continue;
        const joints = hands.get(hand) orelse continue;
        for (joints.poses, joints.radii) |pose, radius| {
            try scene.drawBox(list, within(origin, pose), .{ .x = radius * 1.4, .y = radius * 1.4, .z = radius * 1.8 }, joint_color);
        }
    }
}

/// Lets the player pick up what they point at and hold the trigger on, and put it down.
pub fn carry(scene: *Scene, app_vr: *const AppVr, origin: Pose) void {
    for (std.enums.values(vr.Controllers.Hand)) |hand| {
        const state = app_vr.controllers.get(hand);
        const aim = within(origin, state.aim orelse continue);
        if (state.pressed.trigger) if (scene.pointedAt(aim)) |box| {
            box.held_by = hand;
            box.in_hand = .{ .position = aim.unapply(box.at.position), .rotation = box.at.rotation.mul(aim.rotation.conjugate()) };
            app_vr.controllers.vibrate(hand, 0.5, 0.05);
        };
        for (&scene.boxes) |*box| {
            if (box.held_by != hand) continue;
            if (state.buttons.trigger) box.at = within(aim, box.in_hand) else box.held_by = null;
        }
    }
}

/// The nearest box small enough to carry that `aim` points at.
fn pointedAt(scene: *Scene, aim: Pose) ?*Box {
    var nearest: ?*Box = null;
    var nearest_at: f32 = pointer_length;
    for (scene.boxes[2..]) |*box| {
        const from = box.at.unapply(aim.position);
        const along = box.at.rotation.conjugate().rotate(aim.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 }));
        const at = enters(from, along, box.size.scale(0.5)) orelse continue;
        if (at >= nearest_at) continue;
        nearest = box;
        nearest_at = at;
    }
    return nearest;
}

/// How far along a ray enters the box reaching `half` from the middle each way.
fn enters(from: Vec3, along: Vec3, half: Vec3) ?f32 {
    var first: f32 = 0;
    var last: f32 = std.math.inf(f32);
    for ([_]f32{ from.x, from.y, from.z }, [_]f32{ along.x, along.y, along.z }, [_]f32{ half.x, half.y, half.z }) |start, step, reach| {
        if (@abs(step) < 1e-6) {
            if (@abs(start) > reach) return null;
            continue;
        }
        const a = (-reach - start) / step;
        const b = (reach - start) / step;
        first = @max(first, @min(a, b));
        last = @min(last, @max(a, b));
    }
    return if (first <= last) first else null;
}

/// `inner`, given in the space of `outer`, in the world.
fn within(outer: Pose, inner: Pose) Pose {
    return .{ .position = outer.apply(inner.position), .rotation = inner.rotation.mul(outer.rotation).normalized() };
}

fn drawBox(scene: *Scene, list: *DrawList, at: Pose, size: Vec3, color: u24) !void {
    const paint = std.mem.indexOfScalar(u24, &paint_colors, color).?;
    scene.parts[paint] = .{.{ .first_index = 0, .index_count = box_indices, .material = &scene.paints[paint] }};
    try list.drawMesh(.{ .mesh = scene.box_mesh, .transform = Mat4.fromScale(size).mul(.fromQuat(at.rotation)).mul(.fromTranslation(at.position)), .parts = &scene.parts[paint] });
}

fn linear(color: u24) [3]f32 {
    var result: [3]f32 = undefined;
    for (&result, [_]u5{ 16, 8, 0 }) |*channel, shift| {
        const value = @as(f32, @floatFromInt(color >> shift & 0xff)) / 255;
        channel.* = std.math.pow(f32, value, 2.2);
    }
    return result;
}

const BoxMesh = struct {
    vertices: [24]Mesh.Vertex,
    indices: [box_indices]u32,
};

/// `box`, a colour per face in the order +X, -X, +Y, -Y, +Z, -Z, facing out, or in when `inward`.
fn boxMesh(box: Aabb, colors: [6]u24, inward: bool) BoxMesh {
    const axes = [_]Vec3{ .{ .x = 1, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 0, .z = 1 } };
    const half = box.max.sub(box.min).scale(0.5);
    const center = box.min.add(half);
    var mesh: BoxMesh = undefined;
    for (colors, 0..) |color, face| {
        const out = if (face % 2 == 0) axes[face / 2] else axes[face / 2].neg();
        const u = axes[(face / 2 + 1) % 3];
        const v = out.cross(u);
        const base = face * 4;
        for (0..4) |c| {
            const side = out.add(u.scale(if (c == 1 or c == 2) 1 else -1)).add(v.scale(if (c >= 2) 1 else -1));
            mesh.vertices[base + c] = .{
                .position = center.add(.{ .x = side.x * half.x, .y = side.y * half.y, .z = side.z * half.z }),
                .color = Mesh.rgb(color),
                .normal = if (inward) out.neg() else out,
            };
        }
        // A face's front is where its (b - a) x (c - a) points.
        const order: [face_indices]u32 = if (inward) .{ 0, 2, 1, 0, 3, 2 } else .{ 0, 1, 2, 0, 2, 3 };
        for (order, 0..) |offset, k| mesh.indices[face * face_indices + k] = @intCast(base + offset);
    }
    return mesh;
}

//! Which dynamic lights cast shadows, and which place of the shadow maps each
//! keeps: the nearest for their range, a light that stays still keeping the
//! map of the world drawn for it. Lights fade out before they lose their
//! place, so none ever shines through a wall. Only decides;
//! `vulkan/LightShadowPass.zig` draws.

const std = @import("std");
const core = @import("core");
const DrawList = @import("DrawList.zig");
const DynamicLights = @import("DynamicLights.zig");
const LightShadows = @import("LightShadows.zig");

const Vec3 = core.math.Vec3;
const Cast = DynamicLights.Cast;

/// Owns its lists; free with `deinit`. Main thread only.
pub const LightShadowPlan = @This();

/// Over how much of the way to the nearest light without a place lights fade.
const fade_share = 0.2;

/// A light's place in the shadow maps.
pub const Slot = struct {
    /// What it was last drawn for; null before.
    light: ?DrawList.Light = null,
    fingerprint: u64 = 0,
    /// Whether its map of the world is still to be drawn; whoever draws it clears this.
    is_due: bool = false,
    /// The last `updates` it was given to a light in.
    used_at: u64 = 0,

    /// Whether what was drawn for it shows all that shades `light`.
    fn holds(slot: *const Slot, light: *const DrawList.Light, fingerprint: u64) bool {
        const drawn = slot.light orelse return false;
        if (slot.fingerprint != fingerprint or drawn.range < light.range or !std.meta.eql(drawn.position, light.position)) return false;
        const was = drawn.spot orelse return light.spot == null;
        const is = light.spot orelse return false;
        return was.cone_outer == is.cone_outer and std.meta.eql(was.direction, is.direction);
    }
};

const Ranked = struct {
    light: u32,
    /// How far the camera is from it, in its ranges.
    distance: f32,

    fn nearerFirst(_: void, a: Ranked, b: Ranked) bool {
        return if (a.distance == b.distance) a.light < b.light else a.distance < b.distance;
    }
};

gpa: std.mem.Allocator,
slots: [LightShadows.count_max]Slot = @splat(.{}),
updates: u64 = 0,
/// For each light of the last `update`, how it shines.
casts: std.ArrayList(Cast) = .empty,
ranked: std.ArrayList(Ranked) = .empty,

pub fn init(gpa: std.mem.Allocator) LightShadowPlan {
    return .{ .gpa = gpa };
}

pub fn deinit(plan: *LightShadowPlan) void {
    plan.casts.deinit(plan.gpa);
    plan.ranked.deinit(plan.gpa);
}

/// Forgets what was drawn, as when the maps are made anew.
pub fn reset(plan: *LightShadowPlan) void {
    plan.slots = @splat(.{});
}

/// Gives `lights`, seen from `camera`, their places among the first `count`
/// slots. `fingerprint` changes when the shadow of the world does.
pub fn update(plan: *LightShadowPlan, lights: []const DrawList.Light, camera: Vec3, fingerprint: u64, count: u32) std.mem.Allocator.Error!void {
    plan.updates += 1;
    try plan.casts.resize(plan.gpa, lights.len);
    @memset(plan.casts.items, .{ .share = 0 });
    try plan.ranked.resize(plan.gpa, lights.len);
    for (plan.ranked.items, lights, 0..) |*ranked, light, i| {
        ranked.* = .{ .light = @intCast(i), .distance = light.position.sub(camera).length() / light.range };
    }
    std.sort.pdq(Ranked, plan.ranked.items, {}, Ranked.nearerFirst);

    const slots = plan.slots[0..count];
    const kept = plan.ranked.items[0..@min(count, lights.len)];
    const faded_at = if (kept.len < lights.len) plan.ranked.items[kept.len].distance else std.math.inf(f32);
    // Those whose maps still hold first, so no other takes their slot.
    for (kept) |ranked| {
        const light = &lights[ranked.light];
        const slot = for (slots, 0..) |*slot, i| {
            if (slot.used_at != plan.updates and slot.holds(light, fingerprint)) break i;
        } else continue;
        plan.give(slot, ranked, faded_at);
    }
    for (kept) |ranked| {
        if (plan.casts.items[ranked.light].shadow != 0) continue;
        var oldest: usize = 0;
        for (slots, 0..) |slot, i| if (slot.used_at < slots[oldest].used_at) {
            oldest = i;
        };
        slots[oldest] = .{ .light = lights[ranked.light], .fingerprint = fingerprint, .is_due = true };
        plan.give(oldest, ranked, faded_at);
    }
}

fn give(plan: *LightShadowPlan, slot: usize, ranked: Ranked, faded_at: f32) void {
    plan.slots[slot].used_at = plan.updates;
    plan.casts.items[ranked.light] = .{ .shadow = @intCast(slot + 1), .share = shareOf(ranked.distance, faded_at) };
}

/// How much of a light `distance` away shines, when the first without a place is `faded_at` away.
fn shareOf(distance: f32, faded_at: f32) f32 {
    if (std.math.isInf(faded_at)) return 1;
    return std.math.clamp((faded_at - distance) / @max(fade_share * faded_at, 1e-6), 0, 1);
}

/// Whether slot `index` is some light's since the last `update`.
pub fn isUsed(plan: *const LightShadowPlan, index: usize) bool {
    return plan.slots[index].light != null and plan.slots[index].used_at == plan.updates;
}

const testing = std.testing;

fn lampAt(x: f32) DrawList.Light {
    return .{ .position = .{ .x = x, .y = 0, .z = 0 }, .intensity = 1, .range = 5 };
}

fn dueCount(plan: *const LightShadowPlan) usize {
    var count: usize = 0;
    for (plan.slots, 0..) |slot, i| count += @intFromBool(plan.isUsed(i) and slot.is_due);
    return count;
}

fn draw(plan: *LightShadowPlan) void {
    for (&plan.slots) |*slot| slot.is_due = false;
}

test "a still light keeps its map, and a moved one is drawn anew" {
    var plan: LightShadowPlan = .init(testing.allocator);
    defer plan.deinit();
    var lights = [_]DrawList.Light{ lampAt(0), lampAt(4) };
    try plan.update(&lights, .zero, 1, 4);
    try testing.expectEqual(2, dueCount(&plan));
    draw(&plan);
    lights[0].intensity = 7;
    lights[0].range = 3;
    try plan.update(&lights, .{ .x = 1, .y = 0, .z = 0 }, 1, 4);
    try testing.expectEqual(0, dueCount(&plan));
    lights[1].position.x = 4.1;
    try plan.update(&lights, .zero, 1, 4);
    try testing.expectEqual(1, dueCount(&plan));
    try testing.expect(plan.slots[plan.casts.items[1].shadow - 1].is_due);
    draw(&plan);
    try plan.update(&lights, .zero, 2, 4);
    try testing.expectEqual(2, dueCount(&plan));
}

test "a map not drawn yet stays due" {
    var plan: LightShadowPlan = .init(testing.allocator);
    defer plan.deinit();
    const lights = [_]DrawList.Light{lampAt(0)};
    try plan.update(&lights, .zero, 1, 2);
    try plan.update(&lights, .zero, 1, 2);
    try testing.expectEqual(1, dueCount(&plan));
}

test "a light coming back finds its map while no other needed the place" {
    var plan: LightShadowPlan = .init(testing.allocator);
    defer plan.deinit();
    const lights = [_]DrawList.Light{ lampAt(0), lampAt(4) };
    try plan.update(&lights, .zero, 1, 3);
    draw(&plan);
    try plan.update(lights[0..1], .zero, 1, 3);
    try plan.update(&.{ lights[0], lampAt(9) }, .zero, 1, 3);
    draw(&plan);
    try plan.update(&lights, .zero, 1, 3);
    try testing.expectEqual(0, dueCount(&plan));
}

test "past the count the farthest lights are dark, and those near it fade" {
    var plan: LightShadowPlan = .init(testing.allocator);
    defer plan.deinit();
    const lights = [_]DrawList.Light{ lampAt(30), lampAt(1), lampAt(20), lampAt(19.9) };
    try plan.update(&lights, .zero, 1, 2);
    const casts = plan.casts.items;
    try testing.expectEqual(0, casts[0].share);
    try testing.expectEqual(1, casts[1].share);
    try testing.expectEqual(0, casts[2].share);
    try testing.expect(casts[3].share > 0 and casts[3].share < 0.1);
    try testing.expect(casts[1].shadow != 0 and casts[3].shadow != 0 and casts[1].shadow != casts[3].shadow);
    try plan.update(&lights, .zero, 1, 4);
    for (plan.casts.items) |cast| try testing.expectEqual(1, cast.share);
}

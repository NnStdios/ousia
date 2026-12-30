//! How much what lies on each sheet of a `LooseGround` bends, such as where it is piled up at a wall: a mesh that leaves
//! out samples there is off by that, and shows a step beside one that has them. Worked out anew as that changes, a few
//! sheets at a time. No Vulkan.

const std = @import("std");
const LooseGround = @import("LooseGround.zig");
const LooseGroundOutline = @import("LooseGroundOutline.zig");

/// Free with `deinit`. Main thread only.
pub const LooseGroundPiles = @This();

/// As `LooseGroundOutline.errors`, in units of a sheet's shares.
pub const Bends = [@typeInfo(@FieldType(LooseGroundOutline, "errors")).array.len]u8;

/// How many sheets are looked at in one `step`, for no frame to take long.
const sheets_per_step = 128;
const all = LooseGround.sheet_quads + 1;

/// By sheet; 0 until it was looked at.
bends: std.ArrayList(Bends) = .empty,
/// Those that changed since.
changed: std.DynamicBitSetUnmanaged = .{},

pub fn deinit(piles: *LooseGroundPiles, gpa: std.mem.Allocator) void {
    piles.bends.deinit(gpa);
    piles.changed.deinit(gpa);
}

/// Has room for `sheet_count` sheets, on which nothing lies.
pub fn init(gpa: std.mem.Allocator, sheet_count: usize) std.mem.Allocator.Error!LooseGroundPiles {
    var piles: LooseGroundPiles = .{};
    errdefer piles.deinit(gpa);
    try piles.bends.appendNTimes(gpa, @splat(0), sheet_count);
    piles.changed = try .initEmpty(gpa, sheet_count);
    return piles;
}

/// Notes what is another in `after` than in `before`, both as `Renderer.setLooseGroundShares` takes them.
pub fn note(piles: *LooseGroundPiles, before: []const u8, after: []const u8) void {
    for (0..piles.bends.items.len) |sheet| {
        const from = sheet * LooseGround.samples_per_sheet;
        if (!std.mem.eql(u8, before[from..][0..LooseGround.samples_per_sheet], after[from..][0..LooseGround.samples_per_sheet])) piles.changed.set(sheet);
    }
}

/// Looks at some of those that changed.
pub fn step(piles: *LooseGroundPiles, shares: []const u8) void {
    for (0..sheets_per_step) |_| {
        const sheet = piles.changed.findFirstSet() orelse return;
        piles.changed.unset(sheet);
        piles.bends.items[sheet] = bendsOf(shares[sheet * LooseGround.samples_per_sheet ..][0..LooseGround.samples_per_sheet]);
    }
}

/// How far off a mesh of `sheet` is for what lies there, `depth` being how much that is in the open, m; as `LooseGroundOutline.errors`.
pub fn errorsOf(piles: *const LooseGroundPiles, sheet: usize, depth: f32) @FieldType(LooseGroundOutline, "errors") {
    var errors: @FieldType(LooseGroundOutline, "errors") = @splat(0);
    if (sheet >= piles.bends.items.len) return errors;
    for (&errors, piles.bends.items[sheet]) |*err, bend| err.* = @as(f32, @floatFromInt(bend)) / 255 * LooseGround.share_most * depth;
    return errors;
}

fn bendsOf(shares: *const [LooseGround.samples_per_sheet]u8) Bends {
    var bends: Bends = undefined;
    var most: u8 = 0;
    for (&bends, 1..) |*bend, power| {
        most = @max(most, bendOf(shares, @as(usize, 1) << @intCast(power)));
        // A coarser one is never better, whatever it happens to hit.
        bend.* = most;
    }
    return bends;
}

/// How far off the most of `shares` is from what lies between every `apart`th of them.
fn bendOf(shares: *const [LooseGround.samples_per_sheet]u8, apart: usize) u8 {
    const whole: f32 = @floatFromInt(apart);
    var most: f32 = 0;
    for (0..all) |z| for (0..all) |x| {
        const from = [2]usize{ @min(x / apart * apart, LooseGround.sheet_quads - apart), @min(z / apart * apart, LooseGround.sheet_quads - apart) };
        const u = @as(f32, @floatFromInt(x - from[0])) / whole;
        const v = @as(f32, @floatFromInt(z - from[1])) / whole;
        const near = shareAt(shares, from[0], from[1]) * (1 - u) + shareAt(shares, from[0] + apart, from[1]) * u;
        const next = shareAt(shares, from[0], from[1] + apart) * (1 - u) + shareAt(shares, from[0] + apart, from[1] + apart) * u;
        most = @max(most, @abs(shareAt(shares, x, z) - (near * (1 - v) + next * v)));
    };
    return @intFromFloat(@min(@round(most), 255));
}

fn shareAt(shares: *const [LooseGround.samples_per_sheet]u8, x: usize, z: usize) f32 {
    return @floatFromInt(shares[LooseGround.sampleIndex(@intCast(x), @intCast(z))]);
}

const testing = std.testing;

test "what is piled up at a wall bends, a slope and an even layer do not" {
    const gpa = testing.allocator;
    var piles: LooseGroundPiles = try .init(gpa, 3);
    defer piles.deinit(gpa);
    const before: [3 * LooseGround.samples_per_sheet]u8 = @splat(0);
    var after: [3 * LooseGround.samples_per_sheet]u8 = @splat(100);
    for (0..all) |z| for (0..all) |x| {
        const place = LooseGround.sampleIndex(@intCast(x), @intCast(z));
        after[LooseGround.samples_per_sheet + place] = @intCast(40 + 5 * x);
        after[2 * LooseGround.samples_per_sheet + place] = if (x < 8) @intCast(180 - 10 * x) else 100;
    };
    piles.note(&before, &after);
    try testing.expectEqual(3, piles.changed.count());
    piles.step(&after);
    try testing.expectEqual(0, piles.changed.count());
    try testing.expectEqual(@as(Bends, @splat(0)), piles.bends.items[0]);
    try testing.expectEqual(@as(Bends, @splat(0)), piles.bends.items[1]);
    // Its bend is at a corner of all but the coarsest mesh, which goes straight from 180 to 100.
    try testing.expectEqual(Bends{ 0, 0, 0, 40 }, piles.bends.items[2]);
    try testing.expectApproxEqAbs(40.0 / 255.0 * LooseGround.share_most * 0.5, piles.errorsOf(2, 0.5)[3], 1e-5);
}

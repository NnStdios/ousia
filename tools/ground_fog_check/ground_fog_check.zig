//! Checks how `shaders/ground_fog.slang` adds fog up along rays, compiled
//! from Slang to C++: against closed forms, against many small steps, and
//! that rays through no fog find none.

const std = @import("std");
const testing = std.testing;

/// Must match `Case` in `ground_fog_check.slang`.
const Case = extern struct {
    low: [3]f32 = .{ -8, 0, -8 },
    density: f32 = 3,
    high: [3]f32 = .{ 8, 0.6, 8 },
    pattern: Pattern = .even,
    origin: [3]f32,
    end: f32 = 1000,
    direction: [3]f32,
    steps: u32 = 12,
    start: f32 = 0,
    passed: f32 = undefined,
    light: f32 = undefined,
    padding: f32 = 0,

    const Pattern = enum(u32) { even, smooth };

    /// A ray from `origin` toward `target`.
    fn toward(origin: [3]f32, target: [3]f32) Case {
        var direction: [3]f32 = undefined;
        var length: f32 = 0;
        for (&direction, origin, target) |*d, from, to| {
            d.* = to - from;
            length += d.* * d.*;
        }
        for (&direction) |*d| d.* /= @sqrt(length);
        return .{ .origin = origin, .direction = direction };
    }

    fn run(case: Case) Case {
        var ran = [_]Case{case};
        ground_fog_check_run(&ran, 1);
        return ran[0];
    }

    fn with(case: Case, pattern: Pattern, steps: u32) Case {
        var changed = case;
        changed.pattern = pattern;
        changed.steps = steps;
        return changed;
    }
};

extern fn ground_fog_check_run(cases: [*]Case, count: u32) void;

/// The share of light getting through even fog from height `from` to height
/// `to` of its box, 0 to 1, over `length` metres.
fn throughEven(from: f32, to: f32, length: f32) f32 {
    const a = 1 - from;
    const b = 1 - to;
    // The mean of (1 - h)^2 between them.
    const mean = (a * a + a * b + b * b) / 3;
    return @exp(-3 * mean * length);
}

fn expectNone(case: Case) !void {
    const seen = case.run();
    try testing.expectEqual(1, seen.passed);
    try testing.expectEqual(0, seen.light);
}

test "even fog loses what the closed form says at any angle, in few steps or many" {
    const eye = [3]f32{ 0, 1.65, 0 };
    for ([_]f32{ 0.01, 0.3, 2, 5, 7.9 }) |away| {
        const case: Case = .toward(eye, .{ away, 0, 0 });
        const inside = @sqrt(away * away + eye[1] * eye[1]) * 0.6 / eye[1];
        for ([_]u32{ 1, 4, 12, 32 }) |steps| {
            const seen = case.with(.even, steps).run();
            try testing.expectApproxEqAbs(throughEven(1, 0, inside), seen.passed, 1e-4);
            // Lit evenly, what is hidden is as bright as the light.
            try testing.expectApproxEqAbs(1 - seen.passed, seen.light, 1e-4);
        }
    }
}

test "level rays through fog lose what its height there says" {
    for ([_]f32{ 0, 0.15, 0.3, 0.59 }) |height| {
        const seen = Case.toward(.{ -20, height, 1 }, .{ 0, height, 1 }).run();
        try testing.expectApproxEqAbs(throughEven(height / 0.6, height / 0.6, 16), seen.passed, 1e-4);
    }
}

test "rays that miss the fog, end before it, or start past it see none" {
    try expectNone(.toward(.{ 0, 1.65, 0 }, .{ 0, 2, 5 }));
    try expectNone(.toward(.{ 0, 1.65, 0 }, .{ 30, 1.65, 0 }));
    try expectNone(.toward(.{ 20, 0.3, 0 }, .{ 30, 0.3, 0 }));
    var short: Case = .toward(.{ 0, 1.65, 0 }, .{ 0, 0, 5 });
    short.end = 1;
    try expectNone(short);
    // Under the floor.
    try expectNone(.toward(.{ 0, -1, 0 }, .{ 5, -1, 5 }));
}

test "rays from inside and straight down see what is in front of them" {
    const down = Case.toward(.{ 1, 1.65, 1 }, .{ 1, 0, 1 }).run();
    try testing.expectApproxEqAbs(throughEven(1, 0, 0.6), down.passed, 1e-4);
    const inside = Case.toward(.{ 0, 0.3, 0 }, .{ 1, 0.3, 0 }).run();
    try testing.expectApproxEqAbs(throughEven(0.5, 0.5, 8), inside.passed, 1e-4);
}

test "twelve steps through a smooth pattern come close to two thousand" {
    var prng: std.Random.DefaultPrng = .init(12);
    const random = prng.random();
    var sum: f32 = 0;
    const rays = 2000;
    for (0..rays) |_| {
        const eye = [3]f32{ random.float(f32) * 30 - 15, 0.3 + random.float(f32) * 2, random.float(f32) * 30 - 15 };
        const target = [3]f32{ random.float(f32) * 16 - 8, random.float(f32) * 0.3, random.float(f32) * 16 - 8 };
        const case: Case = .toward(eye, target);
        const few = case.with(.smooth, 12).run();
        const many = case.with(.smooth, 2000).run();
        try testing.expectApproxEqAbs(many.passed, few.passed, 0.06);
        try testing.expectApproxEqAbs(many.light, few.light, 0.1);
        sum += @abs(many.passed - few.passed);
    }
    try testing.expect(sum / rays < 0.004);
}

test "two parts of a ray make the whole" {
    const whole = Case.toward(.{ -9, 1.2, -7 }, .{ 6, 0, 5 }).with(.smooth, 400);
    for ([_]f32{ 6, 12, 18 }) |cut| {
        var front = whole;
        front.end = cut;
        var behind = whole;
        behind.start = cut;
        const seen = whole.run();
        const near = front.run();
        const far = behind.run();
        try testing.expectApproxEqAbs(seen.passed, near.passed * far.passed, 1e-3);
        try testing.expectApproxEqAbs(seen.light, near.light + near.passed * far.light, 1e-3);
    }
}

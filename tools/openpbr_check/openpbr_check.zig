//! Checks `shaders/openpbr.slang` against Adobe's OpenPBR reference
//! (`openpbr_bsdf` in `build.zig.zon`), both compiled from Slang to C++ and
//! evaluated for the same material, view, and light.

const std = @import("std");
const openpbr_tables = @import("openpbr_tables");

/// Must match `Case` in openpbr_check.slang.
const Case = extern struct {
    view: [3]f32 = undefined,
    light: [3]f32 = undefined,
    base_color: [3]f32 = .{ 0.8, 0.8, 0.8 },
    metalness: f32 = 0,
    roughness: f32 = 0.3,
    specular_ior: f32 = 1.5,
    coat_weight: f32 = 0,
    coat_color: [3]f32 = .{ 1, 1, 1 },
    coat_roughness: f32 = 0,
    coat_ior: f32 = 1.6,
    coat_darkening: f32 = 1,
    fuzz_weight: f32 = 0,
    fuzz_color: [3]f32 = .{ 1, 1, 1 },
    fuzz_roughness: f32 = 0.5,
    thin_film_weight: f32 = 0,
    thin_film_thickness: f32 = 0.5,
    thin_film_ior: f32 = 1.4,
    ours: [3]f32 = @splat(0),
    reference: [3]f32 = @splat(0),
};

extern fn openpbr_check_run(cases: [*]Case, count: u32, coat_table: *const openpbr_tables.Coat, fuzz_table: *const openpbr_tables.Fuzz) void;

/// Views and lights spread over the hemisphere, away from grazing, where
/// both models are least alike and matter least, as polar angle and
/// azimuth. Each view is also lit from its mirror direction, where smooth
/// surfaces show what they reflect.
const directions = [_][2]f32{ .{ 0.1, 0 }, .{ 0.5, 0.4 }, .{ 0.9, 2.1 }, .{ 1.2, 4.0 } };
const lights_per_view = directions.len + 1;

/// Light per light received below which differences are not seen.
const floor = 0.01;

fn direction(polar_azimuth: [2]f32) [3]f32 {
    const polar, const azimuth = polar_azimuth;
    return .{ @sin(polar) * @cos(azimuth), @sin(polar) * @sin(azimuth), @cos(polar) };
}

const Tables = struct {
    coat: openpbr_tables.Coat,
    fuzz: openpbr_tables.Fuzz,
};

var tables: ?*Tables = null;

fn loadedTables() !*Tables {
    if (tables) |loaded| return loaded;
    // Kept for every test, freed when the test runner exits.
    const loaded = try std.heap.page_allocator.create(Tables);
    try openpbr_tables.parseCoat(&loaded.coat);
    try openpbr_tables.parseFuzz(&loaded.fuzz);
    tables = loaded;
    return loaded;
}

/// `material` evaluated by both models for every view and light.
fn evaluate(material: Case) ![directions.len * lights_per_view]Case {
    const loaded = try loadedTables();
    var cases: [directions.len * lights_per_view]Case = undefined;
    for (&cases, 0..) |*case, i| {
        const view = directions[i / lights_per_view];
        const light = i % lights_per_view;
        case.* = material;
        case.view = direction(view);
        case.light = direction(if (light == directions.len) .{ view[0], view[1] + std.math.pi } else directions[light]);
    }
    openpbr_check_run(&cases, cases.len, &loaded.coat, &loaded.fuzz);
    return cases;
}

/// How far ours is from the reference over every view and light, as the
/// largest difference over the reference's brightest channel plus a floor,
/// so near-black pairs do not count as large errors.
fn worstError(material: Case) !f32 {
    var worst: f32 = 0;
    for (try evaluate(material)) |case| {
        const scale = @max(@max(case.reference[0], case.reference[1]), case.reference[2]) + floor;
        for (case.ours, case.reference) |ours, reference| worst = @max(worst, @abs(ours - reference) / scale);
    }
    return worst;
}

/// Fails if `material` with each of `values` set in `field` is further than `limit` from the reference.
fn expectClose(name: []const u8, material: Case, comptime field: []const u8, values: []const f32, limit: f32) !void {
    var failed = false;
    for (values) |value| {
        var case = material;
        @field(case, field) = value;
        const worst = try worstError(case);
        if (worst <= limit) continue;
        std.debug.print("{s} {s} {d}: {d:.3}, over {d}\n", .{ name, field, value, worst, limit });
        failed = true;
    }
    if (failed) return error.TestExpectedApproxEq;
}

const red: Case = .{ .base_color = .{ 0.6, 0.06, 0.04 }, .roughness = 0.6 };
const metal: Case = .{ .base_color = .{ 0.95, 0.64, 0.54 }, .metalness = 1, .roughness = 0.2 };

// The base's limits are how far it is now, so it gets no further; doc/MODELS.md says where it differs.
test "dielectric base stays as close to the reference" {
    try expectClose("dielectric", red, "roughness", &.{ 0.1, 0.4, 0.8 }, 0.23);
}

test "metal stays as close to the reference" {
    try expectClose("metal", metal, "roughness", &.{ 0.1, 0.4, 0.8 }, 0.51);
}

const coated: Case = .{ .base_color = red.base_color, .roughness = 0.6, .coat_weight = 1, .coat_roughness = 0.2 };

test "coat is close to the reference" {
    var partial = coated;
    try expectClose("coat", partial, "coat_weight", &.{ 0.25, 0.5, 1 }, coat_limit);
    try expectClose("coat", coated, "coat_roughness", &.{ 0.1, 0.3, 0.6 }, coat_limit);
    try expectClose("coat", coated, "coat_ior", &.{ 1.3, 1.6, 2.2 }, coat_limit);
    partial.coat_weight = 0.5;
    partial.coat_roughness = 0.4;
    try expectCloseAsBase("half coat", partial, &.{ 0.2, 0.8 });
}

test "coat colour and darkening are close to the reference" {
    var tinted = coated;
    tinted.base_color = .{ 0.9, 0.9, 0.9 };
    tinted.coat_color = .{ 1, 0.6, 0.3 };
    try expectClose("tinted coat", tinted, "coat_darkening", &.{ 0, 0.5, 1 }, coat_limit);
}

test "coat over metal differs from the reference only as the metal does" {
    var over_metal = metal;
    over_metal.coat_weight = 1;
    over_metal.coat_roughness = 0.3;
    try expectCloseAsBase("coated metal", over_metal, &.{ 0.1, 0.2, 0.4 });
}

/// Fails if `material` with each base roughness of `values` differs from
/// the reference, for any view and light, by more light than its base alone,
/// roughened as the coat roughens it, plus the coat's own limit.
fn expectCloseAsBase(name: []const u8, material: Case, values: []const f32) !void {
    var failed = false;
    for (values) |value| {
        var case = material;
        case.roughness = value;
        var base = case;
        base.coat_weight = 0;
        base.roughness = roughenedByCoat(case);
        var worst: f32 = 0;
        for (try evaluate(case), try evaluate(base)) |layered, alone| {
            const scale = @max(@max(layered.reference[0], layered.reference[1]), layered.reference[2]) + floor;
            for (0..3) |channel| {
                const added = @abs(layered.ours[channel] - layered.reference[channel]) - @abs(alone.ours[channel] - alone.reference[channel]);
                worst = @max(worst, added / scale);
            }
        }
        if (worst <= coat_limit) continue;
        std.debug.print("{s} roughness {d}: {d:.3} beyond the base alone, over {d}\n", .{ name, value, worst, coat_limit });
        failed = true;
    }
    if (failed) return error.TestExpectedApproxEq;
}

/// The base roughness under `case`'s coat, as the reference roughens it.
fn roughenedByCoat(case: Case) f32 {
    const eta = if (case.coat_ior >= 1) 1 / case.coat_ior else case.coat_ior;
    const roughened = std.math.pow(f32, std.math.pow(f32, case.roughness, 4) + (1 - eta) * std.math.pow(f32, case.coat_roughness, 4), 0.25);
    return std.math.lerp(case.roughness, roughened, case.coat_weight);
}

/// How far the coat itself may be from the reference.
const coat_limit = 0.03;

test "fuzz is close to the reference" {
    const cloth: Case = .{ .base_color = .{ 0.05, 0.05, 0.2 }, .roughness = 0.8, .fuzz_color = .{ 0.6, 0.6, 1 }, .fuzz_weight = 1 };
    try expectClose("fuzz", cloth, "fuzz_weight", &.{ 0.25, 0.5, 1 }, 0.05);
    try expectClose("fuzz", cloth, "fuzz_roughness", &.{ 0.1, 0.5, 0.9 }, 0.05);
}

test "thin film is close to the reference, integrated over the spectrum" {
    const film_metal: Case = .{ .base_color = .{ 0.9, 0.9, 0.9 }, .metalness = 1, .roughness = 0.1, .thin_film_weight = 1 };
    try expectClose("film over metal", film_metal, "thin_film_thickness", &.{ 0.1, 0.3, 0.5, 0.9 }, 0.02);
    const film_dielectric: Case = .{ .base_color = .{ 0.05, 0.05, 0.05 }, .roughness = 0.3, .thin_film_weight = 1, .thin_film_ior = 1.8 };
    try expectClose("film over dielectric", film_dielectric, "thin_film_thickness", &.{ 0.1, 0.3, 0.5, 0.9 }, 0.1);
}

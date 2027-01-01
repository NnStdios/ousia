//! The built-in lightmap baker: for every texel of a map's lightmap atlas,
//! the light reaching that spot of the world, traced on the CPU. Direct
//! light from the map's lights casts soft shadows; then light from the sky
//! and light bounced off other surfaces (tinted by their colour) are
//! gathered with rays. Texel values are the light a white surface there
//! would give off, so a surface shows as its colour times the lightmap.
//! With a live sky, the sky is left out of that light, and the same rays
//! find how each texel answers the sky instead (`SkyImage`), so the game can
//! light it by whatever sky it draws. Results are the same on every run,
//! whatever the thread count.

const std = @import("std");
const core = @import("core");
const BrightSpots = @import("BrightSpots.zig");
const RayScene = @import("RayScene.zig");
const lightmap_uv = @import("lightmap_uv.zig");
const sampling = @import("sampling.zig");
const format = core.map_format;
const Map = format.Map;
const Vec3 = core.math.Vec3;
const Vec2 = core.math.Vec2;
const Rgb = [3]f32;

/// What the bake reads.
pub const Input = struct {
    /// The map's vertices' `lightmap_uv`s must cover `atlas` (see `lightmap_uv`).
    rays: *const RayScene,
    atlas: lightmap_uv.Atlas,
    /// Bakes how each texel answers the sky too (`Result.sky`); `rays`
    /// should then have no sky colour of its own.
    live_sky: bool = false,
};

/// How the baker trades time for quality. Defaults suit a CS-sized map.
pub const Params = struct {
    /// Times light bounces off surfaces; 0 is direct light and sky only.
    bounces: u8 = 2,
    /// Rays per texel per bounce gathering sky and bounced light; fewer is
    /// noisier.
    gather_rays: u16 = 256,
    /// Of the gathering rays, as many again for each this many aim at the
    /// brightest spots, which the others rarely find.
    aimed_ray_divisor: u16 = 4,
    /// Shadow rays per texel per light, spread over the texel; 1 gives hard shadows.
    shadow_rays: u16 = 32,
    /// Radius of point and spot lights for soft shadows, m.
    light_radius: f32 = 0.1,
    /// Angular diameter of directional lights for soft shadows, degrees
    /// (the real sun is about 0.5).
    sun_angle_degrees: f32 = 1,
    /// How far rays start off their surface, so they do not hit it, m.
    surface_offset: f32 = 0.005,
    /// A texel whose gather rays hit more than this share of back faces is
    /// inside geometry; its value comes from its neighbours instead.
    inside_share_max: f32 = 0.1,
    /// Times neighbours are spread into texels no triangle covers, so
    /// filtering at chart edges never reads black.
    dilation_steps: u8 = 4,

    pub fn shadows(params: Params) RayScene.Shadows {
        return .{ .rays = params.shadow_rays, .light_radius = params.light_radius, .sun_angle_degrees = params.sun_angle_degrees };
    }
};

/// A baked lightmap: linear RGB per texel, alpha 1, rows top first.
pub const Image = struct {
    width: u32,
    height: u32,
    /// Owned by the image; free with `deinit`.
    texels: [][4]f32,

    pub fn deinit(image: *Image, allocator: std.mem.Allocator) void {
        allocator.free(image.texels);
        image.* = undefined;
    }
};

/// How each texel answers the sky: it gets `color` times the sky's light
/// from along `direction` (see `DrawList.SkyResponse` in the renderer).
/// Rows top first, as `Image`.
pub const SkyImage = struct {
    width: u32,
    height: u32,
    /// Linear RGB share of the sky each texel sees, bounces included; alpha 1.
    color: [][4]f32,
    /// Each texel's mean direction to the sky it sees, unit length or shorter; w is 1.
    direction: [][4]f32,
    /// What of each texel's light is from lamps, and not a sun's or the sky's, which clouds do not dim; alpha 1.
    lamps: [][4]f32,

    pub fn deinit(image: *SkyImage, allocator: std.mem.Allocator) void {
        allocator.free(image.color);
        allocator.free(image.direction);
        allocator.free(image.lamps);
        image.* = undefined;
    }

    /// The bilinearly filtered answer at `uv` (0 to 1 across it), as its
    /// colour and the direction weighted by the colour's luminance, which
    /// add up linearly (`SkyMoment`).
    pub fn sample(image: SkyImage, uv: Vec2) SkyMoment {
        const color = sampleTexels(image.color, image.width, image.height, uv);
        const direction = sampleTexels(image.direction, image.width, image.height, uv);
        const weight = luminance(.{ color[0], color[1], color[2] });
        return .{ color[0], color[1], color[2], direction[0] * weight, direction[1] * weight, direction[2] * weight };
    }

    /// The light from lamps at `uv`.
    pub fn lampsAt(image: SkyImage, uv: Vec2) Rgb {
        return sampleTexels(image.lamps, image.width, image.height, uv)[0..3].*;
    }
};

/// Kinds of lamps that are told apart, as another baker may have given each a light of its own; see `RayScene.kindOf`.
pub const lamp_kinds = 4;
/// The light from lamps, by kind, and last how bright that from suns and the sky is, bounces included.
pub const Sources = [3 * lamp_kinds + 1]f32;
/// Where the last is.
pub const by_day = 3 * lamp_kinds;

/// Adds light of `color` from a lamp of `kind` to `sources`.
pub fn addLamp(sources: *Sources, kind: usize, color: Rgb) void {
    for (sources[3 * kind ..][0..3], color) |*sum, c| sum.* += c;
}

/// The light from all lamps, those of each kind `strengths` times as bright as `sources` have them.
pub fn lampsOf(sources: Sources, strengths: [lamp_kinds]Rgb) Rgb {
    var light: Rgb = @splat(0);
    for (strengths, 0..) |strength, kind| for (&light, strength, sources[3 * kind ..][0..3]) |*sum, s, from| {
        sum.* += s * from;
    };
    return light;
}

/// How a spot answers the sky in a form that adds up: the colour, then the
/// mean direction to the sky times the colour's luminance.
pub const SkyMoment = [6]f32;

/// A bake's lightmap, and with a live sky, how its texels answer the sky.
pub const Result = struct {
    light: Image,
    sky: ?SkyImage = null,
    /// And what of the light of each is from where; empty without.
    sources: []Sources = &.{},

    pub fn deinit(result: *Result, allocator: std.mem.Allocator) void {
        result.light.deinit(allocator);
        if (result.sky) |*sky| sky.deinit(allocator);
        allocator.free(result.sources);
        result.* = undefined;
    }
};

pub const Error = error{OutOfMemory} || std.Thread.SpawnError;

/// Bakes the lightmap of `input`. The result is allocated with `allocator`.
pub fn bake(allocator: std.mem.Allocator, input: Input, params: Params) Error!Result {
    var scene: Scene = try .init(allocator, input);
    defer scene.deinit(allocator);
    const texel_count = @as(usize, input.atlas.width) * input.atlas.height;

    var direct = try Layer.init(allocator, texel_count);
    defer direct.deinit(allocator);
    var total = try Layer.init(allocator, texel_count);
    defer total.deinit(allocator);
    var previous = try Layer.init(allocator, texel_count);
    defer previous.deinit(allocator);
    const sky_count = if (input.live_sky) texel_count else 0;
    var sky_total = try SkyLayer.init(allocator, sky_count);
    defer sky_total.deinit(allocator);
    var sky_previous = try SkyLayer.init(allocator, sky_count);
    defer sky_previous.deinit(allocator);

    var sources_direct = try SourceLayer.init(allocator, sky_count);
    defer sources_direct.deinit(allocator);
    var sources_total = try SourceLayer.init(allocator, sky_count);
    defer sources_total.deinit(allocator);
    var sources_previous = try SourceLayer.init(allocator, sky_count);
    defer sources_previous.deinit(allocator);

    const inside = try allocator.alloc(bool, scene.samples.len);
    defer allocator.free(inside);
    @memset(inside, false);

    var job: Job = .{
        .scene = &scene,
        .params = params,
        .direct = &direct,
        .previous = &previous,
        .total = &total,
        .sky_previous = &sky_previous,
        .sky_total = &sky_total,
        .sources_direct = &sources_direct,
        .sources_previous = &sources_previous,
        .sources_total = &sources_total,
        .inside = inside,
    };
    try job.run(allocator, .unbury);
    try job.run(allocator, .direct);
    try dilate(3, allocator, &direct, scene.covered, input.atlas, params.dilation_steps);
    @memcpy(previous.texels, direct.texels);
    if (input.live_sky) {
        @memcpy(sources_previous.texels, sources_direct.texels);
        try dilate(source_channels, allocator, &sources_previous, scene.covered, input.atlas, params.dilation_steps);
    }
    for (0..@max(params.bounces, 1)) |bounce| {
        job.bounce = @intCast(bounce);
        try job.run(allocator, .gather);
        if (bounce == 0) {
            for (scene.samples, inside) |sample, is_inside| if (is_inside) scene.covered.unset(sample.texel);
        }
        try dilate(3, allocator, &total, scene.covered, input.atlas, params.dilation_steps);
        try fillInside(3, allocator, &total, scene, inside);
        @memcpy(previous.texels, total.texels);
        if (input.live_sky) {
            try dilate(6, allocator, &sky_total, scene.covered, input.atlas, params.dilation_steps);
            try fillInside(6, allocator, &sky_total, scene, inside);
            @memcpy(sky_previous.texels, sky_total.texels);
            try dilate(source_channels, allocator, &sources_total, scene.covered, input.atlas, params.dilation_steps);
            try fillInside(source_channels, allocator, &sources_total, scene, inside);
            @memcpy(sources_previous.texels, sources_total.texels);
        }
    }

    const texels = try allocator.alloc([4]f32, texel_count);
    errdefer allocator.free(texels);
    for (texels, total.texels) |*out, value| out.* = .{ value[0], value[1], value[2], 1 };
    const light: Image = .{ .width = input.atlas.width, .height = input.atlas.height, .texels = texels };
    if (!input.live_sky) return .{ .light = light };
    const sources = try allocator.dupe(Sources, sources_total.texels);
    errdefer allocator.free(sources);
    return .{ .light = light, .sky = try skyImage(allocator, sky_total, sources_total, input.atlas), .sources = sources };
}

/// `layer`'s moments as colours and directions, and the light from lamps.
fn skyImage(allocator: std.mem.Allocator, layer: SkyLayer, sources: SourceLayer, atlas: lightmap_uv.Atlas) error{OutOfMemory}!SkyImage {
    const color = try allocator.alloc([4]f32, layer.texels.len);
    errdefer allocator.free(color);
    const direction = try allocator.alloc([4]f32, layer.texels.len);
    errdefer allocator.free(direction);
    const lamps = try allocator.alloc([4]f32, layer.texels.len);
    for (color, direction, lamps, layer.texels, sources.texels) |*c, *d, *lamp, moment, source| {
        const answer = skyAnswer(moment);
        c.* = .{ answer.color[0], answer.color[1], answer.color[2], 1 };
        d.* = .{ answer.direction[0], answer.direction[1], answer.direction[2], 1 };
        lamp.* = lampsOf(source, @splat(@splat(1))) ++ .{1};
    }
    return .{ .width = atlas.width, .height = atlas.height, .color = color, .direction = direction, .lamps = lamps };
}

/// A moment as the colour and the direction it stands for, the direction
/// no longer than unit length.
pub fn skyAnswer(moment: SkyMoment) struct { color: Rgb, direction: [3]f32 } {
    const color: Rgb = .{ moment[0], moment[1], moment[2] };
    const weight = luminance(color);
    if (!(weight > 1e-8)) return .{ .color = color, .direction = @splat(0) };
    var direction: [3]f32 = .{ moment[3] / weight, moment[4] / weight, moment[5] / weight };
    const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2]);
    if (length > 1) {
        for (&direction) |*d| d.* /= length;
    }
    return .{ .color = color, .direction = direction };
}

/// Rec. 709 luminance, as the renderer weighs a sky answer's direction.
pub fn luminance(rgb: Rgb) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

/// The moment of light from `color` bounced off a surface of colour
/// `albedo` whose own answer is `moment`: tinted, its direction kept.
pub fn bouncedSkyMoment(albedo: Rgb, moment: SkyMoment) SkyMoment {
    const tinted: Rgb = .{ albedo[0] * moment[0], albedo[1] * moment[1], albedo[2] * moment[2] };
    const before = luminance(.{ moment[0], moment[1], moment[2] });
    const scale = if (before > 1e-8) luminance(tinted) / before else 0;
    return .{ tinted[0], tinted[1], tinted[2], moment[3] * scale, moment[4] * scale, moment[5] * scale };
}

/// Bilinearly filtered value of `texels` (`width` by `height`, rows top
/// first) at `uv`, 0 to 1 across it.
pub fn sampleTexels(texels: []const [4]f32, width: u32, height: u32, uv: Vec2) [4]f32 {
    const x = std.math.clamp(uv.x * @as(f32, @floatFromInt(width)) - 0.5, 0, @as(f32, @floatFromInt(width - 1)));
    const y = std.math.clamp(uv.y * @as(f32, @floatFromInt(height)) - 0.5, 0, @as(f32, @floatFromInt(height - 1)));
    const x0: u32 = @intFromFloat(x);
    const y0: u32 = @intFromFloat(y);
    const x1 = @min(x0 + 1, width - 1);
    const y1 = @min(y0 + 1, height - 1);
    const fx = x - @as(f32, @floatFromInt(x0));
    const fy = y - @as(f32, @floatFromInt(y0));
    const corners = [4]struct { u32, u32, f32 }{
        .{ x0, y0, (1 - fx) * (1 - fy) }, .{ x1, y0, fx * (1 - fy) },
        .{ x0, y1, (1 - fx) * fy },       .{ x1, y1, fx * fy },
    };
    var result: [4]f32 = @splat(0);
    for (corners) |corner| {
        const texel = texels[@as(usize, corner[1]) * width + corner[0]];
        for (&result, texel) |*r, v| r.* += v * corner[2];
    }
    return result;
}

/// One spot on the world a texel's centre falls on.
pub const Sample = struct {
    texel: u32,
    triangle: u32,
    position: Vec3,
    /// Interpolated from the vertices, unit length.
    normal: Vec3,
    /// The triangle's own normal, unit length; rays start off this side.
    face_normal: Vec3,
    /// How far the next texel is along the lightmap's u and v, m.
    across: [2]Vec3,
};

/// Where each texel lies on the map, and the rays to trace from there.
const Scene = struct {
    input: Input,
    samples: []Sample,
    /// Per texel, whether a triangle covers its centre.
    covered: std.bit_set.Dynamic,

    fn init(allocator: std.mem.Allocator, input: Input) Error!Scene {
        const rays = input.rays;
        var covered: std.bit_set.Dynamic = try .initEmpty(allocator, @as(usize, input.atlas.width) * input.atlas.height);
        errdefer covered.deinit(allocator);
        const samples = try rasterize(allocator, rays.map, rays.triangles, rays.face_normals, input.atlas, &covered);
        return .{ .input = input, .samples = samples, .covered = covered };
    }

    fn deinit(scene: *Scene, allocator: std.mem.Allocator) void {
        allocator.free(scene.samples);
        scene.covered.deinit(allocator);
    }
};

/// One RGB value per texel.
const Layer = LayerOf(3);
/// One `SkyMoment` per texel.
const SkyLayer = LayerOf(6);
const source_channels = @typeInfo(Sources).array.len;
/// One `Sources` per texel.
const SourceLayer = LayerOf(source_channels);

/// `channels` floats per texel.
fn LayerOf(comptime channels: usize) type {
    return struct {
        texels: []Texel,

        const Texel = [channels]f32;

        fn init(allocator: std.mem.Allocator, count: usize) error{OutOfMemory}!@This() {
            const texels = try allocator.alloc(Texel, count);
            @memset(texels, @splat(0));
            return .{ .texels = texels };
        }

        fn deinit(layer: *@This(), allocator: std.mem.Allocator) void {
            allocator.free(layer.texels);
        }

        /// Bilinearly filtered value at `uv` (0 to 1 across the atlas).
        fn sample(layer: @This(), atlas: lightmap_uv.Atlas, uv: Vec2) Texel {
            const x = std.math.clamp(uv.x * @as(f32, @floatFromInt(atlas.width)) - 0.5, 0, @as(f32, @floatFromInt(atlas.width - 1)));
            const y = std.math.clamp(uv.y * @as(f32, @floatFromInt(atlas.height)) - 0.5, 0, @as(f32, @floatFromInt(atlas.height - 1)));
            const x0: u32 = @intFromFloat(x);
            const y0: u32 = @intFromFloat(y);
            const x1 = @min(x0 + 1, atlas.width - 1);
            const y1 = @min(y0 + 1, atlas.height - 1);
            const fx = x - @as(f32, @floatFromInt(x0));
            const fy = y - @as(f32, @floatFromInt(y0));
            var result: Texel = @splat(0);
            const corners = [4]struct { u32, u32, f32 }{
                .{ x0, y0, (1 - fx) * (1 - fy) }, .{ x1, y0, fx * (1 - fy) },
                .{ x0, y1, (1 - fx) * fy },       .{ x1, y1, fx * fy },
            };
            for (corners) |corner| {
                const value = layer.texels[@as(usize, corner[1]) * atlas.width + corner[0]];
                for (&result, value) |*r, v| r.* += v * corner[2];
            }
            return result;
        }
    };
}

/// One pass over every sample, split across threads.
const Job = struct {
    scene: *Scene,
    params: Params,
    direct: *Layer,
    /// The light after the previous bounce, which gather rays pick up.
    previous: *Layer,
    total: *Layer,
    /// As `previous` and `total`, for the answer to the sky; empty without a live sky.
    sky_previous: *SkyLayer,
    sky_total: *SkyLayer,
    /// As `direct`, `previous`, and `total`, for what of the light is from where; empty without a live sky.
    sources_direct: *SourceLayer,
    sources_previous: *SourceLayer,
    sources_total: *SourceLayer,
    /// Per sample, whether the first gather found it inside geometry; such
    /// samples are left to dilation from then on.
    inside: []bool,
    bounce: u8 = 0,
    next: std.atomic.Value(usize) = .init(0),
    pass: Pass = .direct,

    const Pass = enum { unbury, direct, gather };
    /// Samples a thread takes at a time.
    const chunk = 256;

    fn run(job: *Job, allocator: std.mem.Allocator, pass: Pass) Error!void {
        job.pass = pass;
        job.next.store(0, .monotonic);
        const thread_count = std.Thread.getCpuCount() catch 1;
        var threads: [256]std.Thread = undefined;
        const spawned = @min(thread_count, threads.len) - 1;
        var bright: BrightSpots = if (pass == .gather) try .init(allocator, job.scene.input.rays, if (job.params.bounces == 0) &.{} else job.scene.samples, job.previous.texels) else .{};
        defer bright.deinit(allocator);
        const aims = try allocator.alloc(BrightSpots.Aim, spawned + 1);
        defer allocator.free(aims);
        var readied: usize = 0;
        defer for (aims[0..readied]) |*aim| aim.deinit(allocator);
        while (readied < aims.len) : (readied += 1) aims[readied] = try .init(allocator, &bright);
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        while (started < spawned) : (started += 1) {
            threads[started] = try std.Thread.spawn(.{}, work, .{ job, &aims[started] });
        }
        work(job, &aims[spawned]);
    }

    fn work(job: *Job, aim: *BrightSpots.Aim) void {
        const samples = job.scene.samples;
        while (true) {
            const first = job.next.fetchAdd(chunk, .monotonic);
            if (first >= samples.len) return;
            for (samples[first..@min(first + chunk, samples.len)], first..) |*place, i| {
                const sample = place.*;
                var prng: std.Random.DefaultPrng = .init(seed(i, job.pass, job.bounce));
                const random = prng.random();
                switch (job.pass) {
                    .unbury => place.position = openSpot(job.scene, job.params, sample, random),
                    .direct => {
                        var sources: Sources = @splat(0);
                        job.direct.texels[sample.texel] = directLight(job.scene, job.params, sample, &sources, random);
                        if (job.scene.input.live_sky) job.sources_direct.texels[sample.texel] = sources;
                    },
                    .gather => job.gatherSample(aim, i, sample, random),
                }
            }
        }
    }

    fn gatherSample(job: *Job, aim: *BrightSpots.Aim, index: usize, sample: Sample, random: std.Random) void {
        if (job.inside[index]) return;
        const gathered = gather(job.scene, job.params, job.previous.*, job.sky_previous.*, job.sources_previous.*, aim, sample, job.bounce, random);
        const direct = job.direct.texels[sample.texel];
        if (gathered.inside) {
            job.inside[index] = true;
            return;
        }
        for (&job.total.texels[sample.texel], direct, gathered.light) |*out, d, g| out.* = d + g;
        if (!job.scene.input.live_sky) return;
        job.sky_total.texels[sample.texel] = gathered.sky;
        for (&job.sources_total.texels[sample.texel], job.sources_direct.texels[sample.texel], gathered.sources) |*out, d, g| out.* = d + g;
    }
};

fn seed(sample: usize, pass: Job.Pass, bounce: u8) u64 {
    return std.hash.Wyhash.hash(@backingInt(pass) + @as(u64, bounce) * 2, std.mem.asBytes(&@as(u64, sample)));
}

/// Light from the map's baked lights reaching `sample`, divided by pi, so
/// a white surface there gives off this much; adds what is from where to `sources`.
fn directLight(scene: *const Scene, params: Params, sample: Sample, sources: *Sources, random: std.Random) Rgb {
    var light: Rgb = @splat(0);
    var shadows = params.shadows();
    shadows.rays = 1;
    var origins: Origins = .init(scene, params, sample, random);
    for (scene.input.rays.map.lights) |l| {
        if (l.mode != .baked) continue;
        var irradiance: f32 = 0;
        var reached: usize = 0;
        var traced: usize = 0;
        while (traced < origins.count) {
            const arrival = scene.input.rays.lightArrival(shadows, l, origins.at(traced), sample.normal, random);
            traced += 1;
            if (arrival) |a| if (a.irradiance > 0) {
                irradiance += a.irradiance * sample.normal.dot(a.direction);
                reached += 1;
            };
            // Most texels are wholly in the light or out of it.
            if (traced == agreeing_rays and (reached == 0 or reached == traced)) break;
        }
        const arrived = irradiance / (std.math.pi * @as(f32, @floatFromInt(traced)));
        var color = l.color;
        for (&light, &color) |*out, *c| {
            c.* *= arrived;
            out.* += c.*;
        }
        if (isLamp(l)) addLamp(sources, lamp_kinds - 1, color) else sources[by_day] += luminance(color);
    }
    return light;
}

/// Whether `light` is a lamp, and no sun.
pub fn isLamp(light: core.map_format.Light) bool {
    return light.kind != .directional;
}

/// Once this many shadow rays from a texel agree, no more are traced.
const agreeing_rays = 8;

/// Where a texel's shadow rays start, spread evenly over it, each worked out
/// when first asked for.
const Origins = struct {
    scene: *const Scene,
    sample: Sample,
    middle: Vec3,
    turn: Vec2,
    random: std.Random,
    /// Shadow rays per light.
    count: usize,
    known: usize = 0,
    points: [points_max]Vec3 = undefined,

    /// With more rays than this, they start over from the first.
    const points_max = 64;

    fn init(scene: *const Scene, params: Params, sample: Sample, random: std.Random) Origins {
        return .{
            .scene = scene,
            .sample = sample,
            .middle = sample.position.add(sample.face_normal.scale(params.surface_offset)),
            .turn = .{ .x = random.float(f32), .y = random.float(f32) },
            .random = random,
            .count = @max(params.shadow_rays, 1),
        };
    }

    fn at(origins: *Origins, index: usize) Vec3 {
        if (origins.count == 1) return origins.middle;
        const i = index % points_max;
        while (origins.known <= i) : (origins.known += 1) {
            const point = evenPoint(@intCast(origins.known), origins.turn);
            origins.points[origins.known] = spotInTexel(origins.scene, origins.sample, origins.middle, point, origins.random);
        }
        return origins.points[i];
    }
};

/// The spot at `at`, 0 to 1 each way, of the texel around `middle`, or
/// `middle` where the texel reaches into a wall there.
fn spotInTexel(scene: *const Scene, sample: Sample, middle: Vec3, at: Vec2, random: std.Random) Vec3 {
    const offset = sample.across[0].scale(at.x - 0.5).add(sample.across[1].scale(at.y - 0.5));
    const distance = offset.length();
    if (distance < 1e-5) return middle;
    if (scene.input.rays.blocked(middle, offset.scale(1 / distance), distance, random)) return middle;
    return middle.add(offset);
}

/// Where in its texel `sample` is to be: where it is, or the nearest spot of the same surface that is not inside geometry,
/// such as beside a rug its middle is under.
fn openSpot(scene: *const Scene, params: Params, sample: Sample, random: std.Random) Vec3 {
    if (!isInside(scene, params, sample, sample.position, random)) return sample.position;
    for (buried_moves) |move| {
        const position = sample.position.add(sample.across[0].scale(move[0])).add(sample.across[1].scale(move[1]));
        const over = position.add(sample.face_normal.scale(params.surface_offset));
        // Not past the edge of what it is on.
        if (!scene.input.rays.blocked(over, sample.face_normal.neg(), 2 * params.surface_offset, random)) continue;
        if (!isInside(scene, params, sample, position, random)) return position;
    }
    return sample.position;
}

/// In texels, the nearest first.
const buried_moves = [_][2]f32{ .{ 0.25, 0 }, .{ -0.25, 0 }, .{ 0, 0.25 }, .{ 0, -0.25 }, .{ 0.48, 0 }, .{ -0.48, 0 }, .{ 0, 0.48 }, .{ 0, -0.48 }, .{ 0.48, 0.48 }, .{ -0.48, 0.48 }, .{ 0.48, -0.48 }, .{ -0.48, -0.48 } };
/// Rays that look for it; far fewer than light takes, as most samples are in the open.
const inside_rays = 48;

fn isInside(scene: *const Scene, params: Params, sample: Sample, position: Vec3, random: std.Random) bool {
    const origin = position.add(sample.face_normal.scale(params.surface_offset));
    const turn: Vec2 = .{ .x = random.float(f32), .y = random.float(f32) };
    var back_faces: f32 = 0;
    for (0..inside_rays) |i| {
        const at = evenPoint(@intCast(i), turn);
        const direction = sampling.cosineDirection(at.x, at.y, sample.normal);
        if (direction.dot(sample.face_normal) <= 0) continue;
        const hit = scene.input.rays.trace(origin, direction, RayScene.far, random) orelse continue;
        if (hit.from_inside) back_faces += 1;
    }
    return back_faces > params.inside_share_max * inside_rays;
}

/// Light from the sky and from `previous` on the surfaces rays hit, as it
/// reaches `sample` (divided by pi like `directLight`), with a live sky its
/// answer to the sky from rays that leave the map and from `sky_previous`
/// on surfaces, and whether the sample lies inside geometry.
fn gather(scene: *const Scene, params: Params, previous: Layer, sky_previous: SkyLayer, sources_previous: SourceLayer, aim: *BrightSpots.Aim, sample: Sample, bounce: u8, random: std.Random) struct { light: Rgb, sky: SkyMoment, sources: Sources, inside: bool } {
    const scene_rays = scene.input.rays;
    const live_sky = scene.input.live_sky;
    const origin = sample.position.add(sample.face_normal.scale(params.surface_offset));
    const rays = @max(params.gather_rays, 1);
    var sum: Rgb = @splat(0);
    var sky: SkyMoment = @splat(0);
    var sources: Sources = @splat(0);
    var back_faces: u32 = 0;
    aim.turnTo(origin, sample.normal, rays, rays / @max(params.aimed_ray_divisor, 1));
    const turn: Vec2 = .{ .x = random.float(f32), .y = random.float(f32) };
    for (0..rays) |i| {
        const at = evenPoint(@intCast(i), turn);
        const direction = sampling.cosineDirection(at.x, at.y, sample.normal);
        if (direction.dot(sample.face_normal) <= 0) continue;
        const hit = scene_rays.trace(origin, direction, RayScene.far, random) orelse {
            for (&sum, scene_rays.sky_color) |*s, sky_color| s.* += sky_color;
            sources[by_day] += luminance(scene_rays.sky_color);
            if (live_sky) addSkyMoment(&sky, .{ 1, 1, 1, direction.x, direction.y, direction.z });
            continue;
        };
        if (hit.from_inside) {
            back_faces += 1;
            continue;
        }
        if (scene_rays.triangle_glows.len > 0) {
            var glow = scene_rays.glowOf(hit.triangle);
            const kept = aim.keptOfGlow(hit.triangle, direction, hit.distance);
            const kind = scene_rays.kindOf(glow);
            for (&sum, &glow) |*s, *g| {
                g.* *= kept;
                s.* += g.*;
            }
            addLamp(&sources, kind, glow);
        }
        if (params.bounces == 0) continue;
        const point = origin.add(direction.scale(hit.distance));
        const surface = scene_rays.surfaceAt(hit.triangle, point);
        // Unfiltered, as `BrightSpots` takes a texel to be one light all over.
        const texel = texelAt(scene.input.atlas, surface.uv);
        const kept = aim.kept(texel, direction, hit.distance);
        for (&sum, surface.color, previous.texels[texel]) |*s, c, l| s.* += c * l * kept;
        if (!live_sky) continue;
        addSkyMoment(&sky, bouncedSkyMoment(surface.color, sky_previous.sample(scene.input.atlas, surface.uv)));
        for (&sources, sources_previous.texels[texel], tintsOf(surface.color)) |*s, from, tint| s.* += from * tint * kept;
    }
    const count: f32 = @floatFromInt(rays);
    const inside = bounce == 0 and @as(f32, @floatFromInt(back_faces)) > params.inside_share_max * count;
    for (&sky) |*m| m.* /= count;
    // Cosine-weighted rays: the average is already the irradiance over pi.
    const aimed = aim.gather(scene_rays, sample.face_normal, if (live_sky) sources_previous.texels else &.{}, random);
    for (&sources, aimed.sources) |*s, more| s.* = s.* / count + more;
    var light = aimed.light;
    for (&light, sum) |*out, s| out.* = @max(0, out.* + s / count);
    return .{ .light = light, .sky = sky, .sources = sources, .inside = inside };
}

/// What a surface of colour `albedo` leaves of each of `Sources`.
pub fn tintsOf(albedo: Rgb) Sources {
    var tints: Sources = undefined;
    for (tints[0..by_day], 0..) |*tint, i| tint.* = albedo[i % 3];
    tints[by_day] = luminance(albedo);
    return tints;
}

fn texelAt(atlas: lightmap_uv.Atlas, uv: Vec2) u32 {
    const x = texelIndex(uv.x * @as(f32, @floatFromInt(atlas.width)), atlas.width);
    const y = texelIndex(uv.y * @as(f32, @floatFromInt(atlas.height)), atlas.height);
    return @intCast(y * atlas.width + x);
}

/// Point `index` of a sequence that covers the unit square evenly however
/// many are taken, which is far less noisy than random points; `turn` shifts
/// it, so that no two texels share theirs.
fn evenPoint(index: u32, turn: Vec2) Vec2 {
    // The R2 sequence: steps of the inverse plastic number and its square, as
    // fractions of 2^32, where wrapping keeps every step exact.
    const x: f32 = @floatFromInt((index *% 3242174889) >> 8);
    const y: f32 = @floatFromInt((index *% 2447445414) >> 8);
    const scale = 1.0 / @as(f32, 1 << 24);
    return .{ .x = @mod(x * scale + turn.x, 1), .y = @mod(y * scale + turn.y, 1) };
}

fn addSkyMoment(sum: *SkyMoment, moment: SkyMoment) void {
    for (sum, moment) |*s, m| s.* += m;
}

/// Every texel whose centre a triangle covers, in texel order, marked in `covered`. A triangle too narrow to cover any
/// centre has those it touches, at its spots nearest to their centres, or it would be left with no light at all.
pub fn rasterize(allocator: std.mem.Allocator, map: *const Map, triangles: []const [3]u32, face_normals: []const Vec3, atlas: lightmap_uv.Atlas, covered: *std.bit_set.Dynamic) error{OutOfMemory}![]Sample {
    var samples: std.ArrayList(Sample) = .empty;
    errdefer samples.deinit(allocator);
    const size: Vec2 = .{ .x = @floatFromInt(atlas.width), .y = @floatFromInt(atlas.height) };
    const is_narrow = try allocator.alloc(bool, triangles.len);
    defer allocator.free(is_narrow);
    @memset(is_narrow, true);
    for ([_]bool{ false, true }) |by_touch| for (triangles, face_normals, is_narrow, 0..) |triangle, face_normal, *narrow, number| {
        if (by_touch and !narrow.*) continue;
        var corners: [3]Vec2 = undefined;
        for (&corners, triangle) |*c, index| {
            const uv = map.vertices[index].lightmap_uv;
            c.* = .{ .x = uv.x * size.x, .y = uv.y * size.y };
        }
        const across = texelSteps(map, triangle, corners);
        const min_x = texelIndex(@min(corners[0].x, corners[1].x, corners[2].x), atlas.width);
        const max_x = texelIndex(@max(corners[0].x, corners[1].x, corners[2].x), atlas.width);
        const min_y = texelIndex(@min(corners[0].y, corners[1].y, corners[2].y), atlas.height);
        const max_y = texelIndex(@max(corners[0].y, corners[1].y, corners[2].y), atlas.height);
        for (min_y..max_y + 1) |y| {
            for (min_x..max_x + 1) |x| {
                const texel = y * atlas.width + x;
                const centre: Vec2 = .{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 };
                const w = (if (by_touch) touchedAt(corners, centre) else offEdge(corners, barycentric2d(corners, centre))) orelse continue;
                if (!by_touch) narrow.* = false;
                if (covered.isSet(texel)) continue;
                covered.set(texel);
                var position: Vec3 = .zero;
                var normal: Vec3 = .zero;
                for (triangle, w) |index, weight| {
                    position = position.add(map.vertices[index].position.scale(weight));
                    normal = normal.add(map.vertices[index].normal.scale(weight));
                }
                const shading = if (normal.lengthSq() > 1e-12) normal.normalized() else face_normal;
                try samples.append(allocator, .{ .texel = @intCast(texel), .triangle = @intCast(number), .position = position, .normal = shading, .face_normal = face_normal, .across = across });
            }
        }
    };
    std.mem.sortUnstable(Sample, samples.items, {}, struct {
        fn lessThan(_: void, a: Sample, b: Sample) bool {
            return a.texel < b.texel;
        }
    }.lessThan);
    return samples.toOwnedSlice(allocator);
}

/// Corner weights of the spot of the triangle `corners` nearest to a texel's `centre`, which is not in it; null where that is not in the texel.
fn touchedAt(corners: [3]Vec2, centre: Vec2) ?[3]f32 {
    var least: f32 = std.math.inf(f32);
    var nearest: [3]f32 = undefined;
    var spot: Vec2 = undefined;
    for (0..3) |i| {
        const next = (i + 1) % 3;
        const edge = corners[next].sub(corners[i]);
        const to = centre.sub(corners[i]);
        const along = std.math.clamp((to.x * edge.x + to.y * edge.y) / @max(edge.x * edge.x + edge.y * edge.y, 1e-12), 0, 1);
        const at = corners[i].add(edge.scale(along));
        const off = centre.sub(at);
        const distance = off.x * off.x + off.y * off.y;
        if (distance >= least) continue;
        least = distance;
        spot = at;
        nearest = @splat(0);
        nearest[i] = 1 - along;
        nearest[next] = along;
    }
    if (@abs(spot.x - centre.x) > 0.5 or @abs(spot.y - centre.y) > 0.5) return null;
    return offEdge(corners, nearest);
}

/// `weights` in `corners`, in texels, a little off the edge if they are on one, as rays from there could start in a wall that stands on it.
fn offEdge(corners: [3]Vec2, weights: ?[3]f32) ?[3]f32 {
    const wide = @max(corners[0].x, corners[1].x, corners[2].x) - @min(corners[0].x, corners[1].x, corners[2].x);
    const high = @max(corners[0].y, corners[1].y, corners[2].y) - @min(corners[0].y, corners[1].y, corners[2].y);
    const inward = @min(0.02, 0.1 / @max(wide, high));
    var moved = weights orelse return null;
    if (@min(moved[0], moved[1], moved[2]) > 1e-3) return moved;
    for (&moved) |*weight| weight.* = std.math.lerp(weight.*, 1.0 / 3.0, inward);
    return moved;
}

/// How far on the map one texel along u and along v is, on a triangle with
/// its corners at these texels.
fn texelSteps(map: *const Map, triangle: [3]u32, corners: [3]Vec2) [2]Vec3 {
    const b = corners[1].sub(corners[0]);
    const c = corners[2].sub(corners[0]);
    const area = b.x * c.y - c.x * b.y;
    if (@abs(area) < 1e-12) return @splat(.zero);
    const origin = map.vertices[triangle[0]].position;
    const to_b = map.vertices[triangle[1]].position.sub(origin);
    const to_c = map.vertices[triangle[2]].position.sub(origin);
    return .{
        to_b.scale(c.y / area).sub(to_c.scale(b.y / area)),
        to_c.scale(b.x / area).sub(to_b.scale(c.x / area)),
    };
}

fn texelIndex(coordinate: f32, size: u32) usize {
    return @intFromFloat(std.math.clamp(@floor(coordinate), 0, @as(f32, @floatFromInt(size - 1))));
}

/// Fills texels no triangle covers from the average of their filled
/// neighbours, `steps` rings outward; texels with no filled neighbour by
/// then stay as they are.
fn dilate(comptime channels: usize, allocator: std.mem.Allocator, layer: *LayerOf(channels), covered: std.bit_set.Dynamic, atlas: lightmap_uv.Atlas, steps: u8) error{OutOfMemory}!void {
    var filled = try covered.clone(allocator);
    defer filled.deinit(allocator);
    var next = try filled.clone(allocator);
    defer next.deinit(allocator);
    const width: i64 = atlas.width;
    const height: i64 = atlas.height;
    for (0..steps) |_| {
        for (0..atlas.height) |yu| {
            for (0..atlas.width) |xu| {
                const texel = yu * atlas.width + xu;
                if (filled.isSet(texel)) continue;
                var sum: [channels]f32 = @splat(0);
                var count: f32 = 0;
                const x: i64 = @intCast(xu);
                const y: i64 = @intCast(yu);
                var dy: i64 = -1;
                while (dy <= 1) : (dy += 1) {
                    var dx: i64 = -1;
                    while (dx <= 1) : (dx += 1) {
                        const nx = x + dx;
                        const ny = y + dy;
                        if (nx < 0 or ny < 0 or nx >= width or ny >= height) continue;
                        const neighbour: usize = @intCast(ny * width + nx);
                        if (!filled.isSet(neighbour)) continue;
                        for (&sum, layer.texels[neighbour]) |*s, v| s.* += v;
                        count += 1;
                    }
                }
                if (count == 0) continue;
                for (&sum) |*v| v.* /= count;
                layer.texels[texel] = sum;
                next.set(texel);
            }
        }
        filled.setUnion(next);
    }
}

/// Fills the samples inside geometry that `dilate` did not reach, from their
/// neighbours inward, so that none is left black where it shows after all.
fn fillInside(comptime channels: usize, allocator: std.mem.Allocator, layer: *LayerOf(channels), scene: Scene, inside: []const bool) error{OutOfMemory}!void {
    var known = try scene.covered.clone(allocator);
    defer known.deinit(allocator);
    var left: std.ArrayList(u32) = .empty;
    defer left.deinit(allocator);
    for (scene.samples, inside) |sample, is_inside| {
        if (is_inside) try left.append(allocator, sample.texel);
    }
    const width: usize = scene.input.atlas.width;
    while (left.items.len > 0) {
        var kept: usize = 0;
        for (left.items) |texel| {
            const x = texel % width;
            var sum: [channels]f32 = @splat(0);
            var count: f32 = 0;
            const neighbours = [4]?usize{
                if (x > 0) texel - 1 else null,
                if (x + 1 < width) texel + 1 else null,
                if (texel >= width) texel - width else null,
                if (texel + width < layer.texels.len) texel + width else null,
            };
            for (neighbours) |neighbour| {
                const at = neighbour orelse continue;
                if (!known.isSet(at)) continue;
                for (&sum, layer.texels[at]) |*s, v| s.* += v;
                count += 1;
            }
            if (count == 0) {
                left.items[kept] = texel;
                kept += 1;
                continue;
            }
            for (&sum) |*v| v.* /= count;
            layer.texels[texel] = sum;
            known.set(texel);
        }
        if (kept == left.items.len) return;
        left.shrinkRetainingCapacity(kept);
    }
}

/// Corner weights of `p` in the 2D triangle `corners`, or null when `p`
/// lies outside it (edges count as inside).
fn barycentric2d(corners: [3]Vec2, p: Vec2) ?[3]f32 {
    const a = corners[0];
    const b = corners[1];
    const c = corners[2];
    const area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y);
    if (@abs(area) < 1e-12) return null;
    const w0 = ((b.x - p.x) * (c.y - p.y) - (c.x - p.x) * (b.y - p.y)) / area;
    const w1 = ((c.x - p.x) * (a.y - p.y) - (a.x - p.x) * (c.y - p.y)) / area;
    const w2 = 1 - w0 - w1;
    const tolerance = -1e-6;
    if (w0 < tolerance or w1 < tolerance or w2 < tolerance) return null;
    return .{ w0, w1, w2 };
}

const testing = std.testing;

/// Square quads at `heights`, `size` m wide, centred on the origin, charted
/// onto an atlas: the one at height 0 faces up (+Y), the others down at it.
fn testScene(allocator: std.mem.Allocator, size: f32, heights: []const f32) !lightmap_uv.Charted {
    var vertices: std.ArrayList(format.Vertex) = .empty;
    defer vertices.deinit(allocator);
    var indices: std.ArrayList(u32) = .empty;
    defer indices.deinit(allocator);
    const h = size / 2;
    for (heights) |y| {
        const first: u32 = @intCast(vertices.items.len);
        const facing: f32 = if (y == 0) 1 else -1;
        for ([_][2]f32{ .{ -h, -h }, .{ -h, h }, .{ h, h }, .{ h, -h } }) |c| {
            try vertices.append(allocator, .{ .position = .{ .x = c[0], .y = y, .z = c[1] }, .normal = .{ .x = 0, .y = facing, .z = 0 }, .uv = .zero });
        }
        if (y == 0) {
            try indices.appendSlice(allocator, &.{ first, first + 1, first + 2, first, first + 2, first + 3 });
        } else {
            try indices.appendSlice(allocator, &.{ first, first + 2, first + 1, first, first + 3, first + 2 });
        }
    }
    return lightmap_uv.generate(allocator, .{ .vertices = vertices.items, .indices = indices.items }, .{ .texel_size = size / 8, .padding = 2 });
}

/// The brightest and dimmest red values of texels a triangle covers.
fn coveredRange(allocator: std.mem.Allocator, charted: lightmap_uv.Charted, image: Image, triangles: []const [3]u32) ![2]f32 {
    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, image.texels.len);
    defer covered.deinit(allocator);
    const normals = try allocator.alloc(Vec3, triangles.len);
    defer allocator.free(normals);
    @memset(normals, .{ .x = 0, .y = 1, .z = 0 });
    const samples = try rasterize(allocator, &.{ .vertices = charted.vertices, .indices = charted.indices }, triangles, normals, charted.atlas, &covered);
    defer allocator.free(samples);
    try testing.expect(samples.len > 0);
    var range: [2]f32 = .{ 0, std.math.inf(f32) };
    for (samples) |sample| {
        const red = image.texels[sample.texel][0];
        range = .{ @max(range[0], red), @min(range[1], red) };
    }
    return range;
}

fn triangleSlice(charted: lightmap_uv.Charted) []const [3]u32 {
    return std.mem.bytesAsSlice([3]u32, std.mem.sliceAsBytes(charted.indices));
}

fn testBake(allocator: std.mem.Allocator, map: *const Map, atlas: lightmap_uv.Atlas, looks: []const RayScene.Look, sky_color: Rgb, params: Params) !Image {
    var rays: RayScene = try .init(allocator, map, looks, sky_color);
    defer rays.deinit(allocator);
    const result = try bake(allocator, .{ .rays = &rays, .atlas = atlas }, params);
    return result.light;
}

fn testSkyBake(allocator: std.mem.Allocator, map: *const Map, atlas: lightmap_uv.Atlas, looks: []const RayScene.Look, params: Params) !Result {
    var rays: RayScene = try .init(allocator, map, looks, @splat(0));
    defer rays.deinit(allocator);
    return bake(allocator, .{ .rays = &rays, .atlas = atlas, .live_sky = true }, params);
}

test "an open floor answers all of the sky, from straight above on average" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 1, &.{0});
    defer charted.deinit(allocator);
    const map: Map = .{ .vertices = charted.vertices, .indices = charted.indices };
    var result = try testSkyBake(allocator, &map, charted.atlas, &.{}, .{ .bounces = 0, .shadow_rays = 1, .gather_rays = 4096 });
    defer result.deinit(allocator);
    const sky = result.sky.?;
    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, sky.color.len);
    defer covered.deinit(allocator);
    const normals = [_]Vec3{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } };
    const samples = try rasterize(allocator, &map, triangleSlice(charted), &normals, charted.atlas, &covered);
    defer allocator.free(samples);
    for (samples) |sample| {
        try testing.expectApproxEqAbs(@as(f32, 1), sky.color[sample.texel][0], 1e-5);
        try testing.expectApproxEqAbs(@as(f32, 0), result.light.texels[sample.texel][0], 1e-6);
        // A cosine-weighted hemisphere's mean direction is 2/3 of its normal.
        try testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), sky.direction[sample.texel][1], 0.02);
        try testing.expectApproxEqAbs(@as(f32, 0), sky.direction[sample.texel][0], 0.03);
    }
}

test "a strip between two rows of texel centres has light, and one that covers centres is as it was" {
    const strip = [3]Vec2{ .{ .x = 1.2, .y = 2.6 }, .{ .x = 6.8, .y = 2.6 }, .{ .x = 6.8, .y = 3.4 } };
    for (0..8) |x| for (2..4) |y| try testing.expectEqual(null, barycentric2d(strip, .{ .x = @as(f32, @floatFromInt(x)) + 0.5, .y = @as(f32, @floatFromInt(y)) + 0.5 }));
    const weights = touchedAt(strip, .{ .x = 4.5, .y = 2.5 }).?;
    try testing.expectApproxEqAbs(1, weights[0] + weights[1] + weights[2], 1e-5);
    for (weights) |weight| try testing.expect(weight > 0);
    try testing.expect(touchedAt(strip, .{ .x = 6.5, .y = 3.5 }) != null);
    try testing.expectEqual(null, touchedAt(strip, .{ .x = 4.5, .y = 5.5 }));
    try testing.expectEqual(null, touchedAt(strip, .{ .x = 0.5, .y = 2.5 }));
}

test "a floor under a red ceiling sees less sky, tinted red by the bounce" {
    const allocator = testing.allocator;
    // A floor with a ceiling 0.25 m above, wider than itself, so most rays bounce.
    var charted = try testScene(allocator, 2, &.{ 0, 0.25 });
    defer charted.deinit(allocator);
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .surfaces = &.{ .{ .first_index = 0, .index_count = 6, .material = 0 }, .{ .first_index = 6, .index_count = 6, .material = 1 } },
    };
    const looks = [_]RayScene.Look{ .{}, .{ .color = .{ 1, 0, 0 } } };
    var result = try testSkyBake(allocator, &map, charted.atlas, &looks, .{ .bounces = 2, .shadow_rays = 1 });
    defer result.deinit(allocator);
    const sky = result.sky.?;
    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, sky.color.len);
    defer covered.deinit(allocator);
    const normals = [_]Vec3{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } };
    const samples = try rasterize(allocator, &map, triangleSlice(charted)[0..2], &normals, charted.atlas, &covered);
    defer allocator.free(samples);
    var middle = samples[0];
    for (samples) |sample| {
        if (sample.position.length() < middle.position.length()) middle = sample;
    }
    const color = sky.color[middle.texel];
    try testing.expect(color[0] < 0.6);
    try testing.expect(color[0] > color[1] * 1.05);
}

test "a bounced sky moment keeps its direction and takes the surface's colour" {
    const moment = bouncedSkyMoment(.{ 0.5, 0.5, 0.5 }, .{ 1, 1, 1, 0, 0.5, 0 });
    const answer = skyAnswer(moment);
    try testing.expectApproxEqAbs(@as(f32, 0.5), answer.color[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), answer.direction[1], 1e-6);
}

const hard_light: Params = .{ .bounces = 0, .shadow_rays = 1, .light_radius = 0, .gather_rays = 16 };

test "the light from lamps is told apart from the sun's, and has its own colour" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 0.5, &.{0});
    defer charted.deinit(allocator);
    const lamp: core.map_format.Light = .{ .kind = .point, .position = .{ .x = 0, .y = 10, .z = 0 }, .intensity = 100, .color = .{ 1, 0.5, 0 } };
    // As bright on the floor as the lamp.
    const sun: core.map_format.Light = .{ .kind = .directional, .position = .zero, .direction = .{ .x = 0, .y = -1, .z = 0 }, .intensity = 1 };
    for ([_][]const core.map_format.Light{ &.{lamp}, &.{ lamp, sun }, &.{sun} }, [_]f32{ 1, 1, 0 }) |lights, expected| {
        const map: Map = .{ .vertices = charted.vertices, .indices = charted.indices, .lights = lights };
        var result = try testSkyBake(allocator, &map, charted.atlas, &.{}, hard_light);
        defer result.deinit(allocator);
        const from_lamps = result.sky.?.lamps[charted.atlas.width * (charted.atlas.height / 2) + charted.atlas.width / 2];
        for (from_lamps[0..3], [_]f32{ 1, 0.5, 0 }) |found, color| try testing.expectApproxEqAbs(expected * color / std.math.pi, found, 0.01);
    }
}

test "a point light falls off with the square of distance" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 0.5, &.{0});
    defer charted.deinit(allocator);
    const intensity: f32 = 10;
    const height: f32 = 10;
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .lights = &.{.{ .kind = .point, .position = .{ .x = 0, .y = height, .z = 0 }, .intensity = intensity }},
    };
    var image = try testBake(allocator, &map, charted.atlas, &.{}, @splat(0), hard_light);
    defer image.deinit(allocator);
    const range = try coveredRange(allocator, charted, image, triangleSlice(charted));
    const expected = intensity / (height * height) / std.math.pi;
    try testing.expectApproxEqRel(expected, range[0], 0.01);
    try testing.expectApproxEqRel(expected, range[1], 0.01);
}

test "a quad between a light and the floor shadows it" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 0.5, &.{ 0, 5 });
    defer charted.deinit(allocator);
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .lights = &.{.{ .kind = .point, .position = .{ .x = 0, .y = 10, .z = 0 }, .intensity = 10 }},
    };
    var image = try testBake(allocator, &map, charted.atlas, &.{}, @splat(0), hard_light);
    defer image.deinit(allocator);
    const floor = triangleSlice(charted)[0..2];
    const range = try coveredRange(allocator, charted, image, floor);
    try testing.expectEqual(@as(f32, 0), range[0]);
}

test "an open floor sees the whole sky" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 1, &.{0});
    defer charted.deinit(allocator);
    const map: Map = .{ .vertices = charted.vertices, .indices = charted.indices };
    var image = try testBake(allocator, &map, charted.atlas, &.{}, .{ 0.5, 0.25, 1 }, hard_light);
    defer image.deinit(allocator);
    const range = try coveredRange(allocator, charted, image, triangleSlice(charted));
    try testing.expectApproxEqAbs(@as(f32, 0.5), range[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), range[1], 1e-5);
}

test "bounced light takes the colour of the surface it bounces off" {
    const allocator = testing.allocator;
    // A floor under a lit, red-tinted ceiling facing down at it.
    var charted = try testScene(allocator, 2, &.{ 0, 1 });
    defer charted.deinit(allocator);
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .surfaces = &.{ .{ .first_index = 0, .index_count = 6, .material = 0 }, .{ .first_index = 6, .index_count = 6, .material = 1 } },
        .lights = &.{.{ .kind = .point, .position = .{ .x = 0, .y = 0.5, .z = 0 }, .intensity = 1 }},
    };
    const looks = [_]RayScene.Look{ .{}, .{ .color = .{ 1, 0, 0 } } };
    var image = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), .{ .bounces = 1, .shadow_rays = 1, .light_radius = 0 });
    defer image.deinit(allocator);
    var direct_only = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), .{ .bounces = 0, .shadow_rays = 1, .light_radius = 0 });
    defer direct_only.deinit(allocator);
    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, image.texels.len);
    defer covered.deinit(allocator);
    const normals = [_]Vec3{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } };
    const samples = try rasterize(allocator, &map, triangleSlice(charted)[0..2], &normals, charted.atlas, &covered);
    defer allocator.free(samples);
    for (samples) |sample| {
        const lit = image.texels[sample.texel];
        const direct = direct_only.texels[sample.texel];
        try testing.expect(lit[0] > direct[0] * 1.05);
        try testing.expectApproxEqAbs(direct[1], lit[1], 1e-6);
    }
}

test "a few gather rays come close to what very many give" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 2, &.{ 0, 1 });
    defer charted.deinit(allocator);
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .surfaces = &.{.{ .first_index = 0, .index_count = 12, .material = 0 }},
        .lights = &.{.{ .kind = .point, .position = .{ .x = 0.4, .y = 0.5, .z = 0 }, .intensity = 1 }},
    };
    const looks = [_]RayScene.Look{.{ .color = .{ 0.8, 0.8, 0.8 } }};
    var params: Params = .{ .bounces = 1, .shadow_rays = 1, .light_radius = 0, .gather_rays = 32768 };
    var exact = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), params);
    defer exact.deinit(allocator);
    params.bounces = 0;
    var direct = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), params);
    defer direct.deinit(allocator);
    params.bounces = 1;
    params.gather_rays = 64;
    var image = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), params);
    defer image.deinit(allocator);

    var error_squares: f32 = 0;
    var bounced_squares: f32 = 0;
    for (image.texels, exact.texels, direct.texels) |got, want, unbounced| {
        error_squares += (got[0] - want[0]) * (got[0] - want[0]);
        bounced_squares += (want[0] - unbounced[0]) * (want[0] - unbounced[0]);
    }
    const share = @sqrt(error_squares / bounced_squares);
    try testing.expect(share < 0.1);
}

test "a lamp's bright spot on a ceiling leaves no dots on the floor" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 4, &.{ 0, 2 });
    defer charted.deinit(allocator);
    // Close under the ceiling, so nearly all of its light is on a texel or two.
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .surfaces = &.{.{ .first_index = 0, .index_count = 12, .material = 0 }},
        .lights = &.{.{ .kind = .point, .position = .{ .x = 0.3, .y = 1.95, .z = 0.2 }, .intensity = 1 }},
    };
    const looks = [_]RayScene.Look{.{ .color = .{ 0.8, 0.8, 0.8 } }};
    var params: Params = .{ .bounces = 1, .shadow_rays = 1, .light_radius = 0, .gather_rays = 32768, .aimed_ray_divisor = std.math.maxInt(u16) };
    var exact = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), params);
    defer exact.deinit(allocator);
    params.gather_rays = 256;
    var unaimed = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), params);
    defer unaimed.deinit(allocator);
    params.aimed_ray_divisor = 4;
    var aimed = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), params);
    defer aimed.deinit(allocator);

    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, exact.texels.len);
    defer covered.deinit(allocator);
    const normals = [_]Vec3{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } };
    const floor = try rasterize(allocator, &map, triangleSlice(charted)[0..2], &normals, charted.atlas, &covered);
    defer allocator.free(floor);
    var sums: [3]f32 = @splat(0);
    var worst: [2]f32 = @splat(0);
    for (floor) |sample| {
        const want = exact.texels[sample.texel][0];
        for (&worst, [_]Image{ unaimed, aimed }) |*w, image| w.* = @max(w.*, @abs(image.texels[sample.texel][0] - want) / want);
        for (&sums, [_]Image{ exact, unaimed, aimed }) |*sum, image| sum.* += image.texels[sample.texel][0];
    }
    try testing.expectApproxEqRel(sums[0], sums[2], 0.01);
    try testing.expect(worst[1] < 0.1);
    try testing.expect(worst[1] < worst[0] / 3);
}

test "what glows lights what is around it, as lamps do, and its own lightmap leaves that out" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 1, &.{ 0, 0.02 });
    defer charted.deinit(allocator);
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .surfaces = &.{ .{ .first_index = 0, .index_count = 6, .material = 0 }, .{ .first_index = 6, .index_count = 6, .material = 1 } },
    };
    // Black but for its glow, close above the floor.
    const looks = [_]RayScene.Look{ .{ .color = @splat(0) }, .{ .color = @splat(0), .glow = .{ 0.5, 0.25, 0 } } };
    var result = try testSkyBake(allocator, &map, charted.atlas, &looks, .{ .bounces = 1, .gather_rays = 2048 });
    defer result.deinit(allocator);
    const triangles = triangleSlice(charted);
    const lit = try coveredRange(allocator, charted, result.light, triangles[0..2]);
    try testing.expectApproxEqAbs(0.5, lit[0], 0.02);
    const own = try coveredRange(allocator, charted, result.light, triangles[2..4]);
    try testing.expect(own[0] < 0.02);
    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, result.light.texels.len);
    defer covered.deinit(allocator);
    const normals = [_]Vec3{ .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 } };
    const floor = try rasterize(allocator, &map, triangles[0..2], &normals, charted.atlas, &covered);
    defer allocator.free(floor);
    for (floor) |sample| {
        try testing.expectApproxEqAbs(1, result.sky.?.direction[sample.texel][3], 1e-3);
        // All that rays aimed at it brought is from there, too.
        for (result.light.texels[sample.texel][0..3], lampsOf(result.sources[sample.texel], @splat(@splat(1)))) |all, lamps| try testing.expectApproxEqAbs(all, lamps, 1e-4);
    }
}

test "a floor under a sheet with holes gets the light the holes let through" {
    const allocator = testing.allocator;
    // The sheet faces down at the floor, so the light above meets its back.
    var charted = try testScene(allocator, 1, &.{ 0, 0.1 });
    defer charted.deinit(allocator);
    const map: Map = .{
        .vertices = charted.vertices,
        .indices = charted.indices,
        .surfaces = &.{ .{ .first_index = 0, .index_count = 6, .material = 0 }, .{ .first_index = 6, .index_count = 6, .material = 1 } },
        .lights = &.{.{ .kind = .directional, .direction = .{ .x = 0, .y = -1, .z = 0 }, .intensity = std.math.pi }},
    };
    const looks = [_]RayScene.Look{ .{}, .{ .color = @splat(0), .cover = 0.25 } };
    var image = try testBake(allocator, &map, charted.atlas, &looks, @splat(0), .{ .bounces = 1, .shadow_rays = 4096 });
    defer image.deinit(allocator);
    // The dimmest, as the texels at the edge reach out past the sheet.
    const range = try coveredRange(allocator, charted, image, triangleSlice(charted)[0..2]);
    try testing.expectApproxEqAbs(0.75, range[1], 0.03);
}

test "samples inside geometry are filled from those outside it, however many" {
    const allocator = testing.allocator;
    var charted = try testScene(allocator, 4, &.{0});
    defer charted.deinit(allocator);
    const map: Map = .{ .vertices = charted.vertices, .indices = charted.indices };
    var rays: RayScene = try .init(allocator, &map, &.{}, @splat(0));
    defer rays.deinit(allocator);
    var scene: Scene = try .init(allocator, .{ .rays = &rays, .atlas = charted.atlas });
    defer scene.deinit(allocator);
    var layer: Layer = try .init(allocator, @as(usize, charted.atlas.width) * charted.atlas.height);
    defer layer.deinit(allocator);
    const inside = try allocator.alloc(bool, scene.samples.len);
    defer allocator.free(inside);
    for (inside, scene.samples, 0..) |*is_inside, sample, i| {
        is_inside.* = i != 0;
        if (is_inside.*) scene.covered.unset(sample.texel) else layer.texels[sample.texel] = @splat(2);
    }
    try fillInside(3, allocator, &layer, scene, inside);
    for (scene.samples) |sample| try testing.expectApproxEqAbs(2, layer.texels[sample.texel][0], 1e-5);
}

test "a texel whose middle is under a rug has its light from beside it, and one that is all under it stays" {
    const allocator = testing.allocator;
    // A floor 1 m wide, and the top of a rug just over it up to x = 0.03, as maps leave out what is under one.
    var vertices: [8]format.Vertex = undefined;
    for (&vertices, [_][3]f32{ .{ -0.5, 0, -0.5 }, .{ -0.5, 0, 0.5 }, .{ 0.5, 0, 0.5 }, .{ 0.5, 0, -0.5 }, .{ -0.5, 0.02, -0.5 }, .{ -0.5, 0.02, 0.5 }, .{ 0.03, 0.02, 0.5 }, .{ 0.03, 0.02, -0.5 } }) |*vertex, at| {
        vertex.* = .{ .position = .{ .x = at[0], .y = at[1], .z = at[2] }, .normal = .{ .x = 0, .y = 1, .z = 0 }, .uv = .zero };
    }
    const indices = [_]u32{ 0, 1, 2, 0, 2, 3, 4, 5, 6, 4, 6, 7 };
    const map: Map = .{ .vertices = &vertices, .indices = &indices };
    var rays: RayScene = try .init(allocator, &map, &.{}, @splat(1));
    defer rays.deinit(allocator);
    var covered: std.bit_set.Dynamic = try .initEmpty(allocator, 64);
    defer covered.deinit(allocator);
    const scene: Scene = .{ .input = .{ .rays = &rays, .atlas = .{ .width = 8, .height = 8 } }, .samples = &.{}, .covered = covered };
    var prng: std.Random.DefaultPrng = .init(1);
    const up: Vec3 = .{ .x = 0, .y = 1, .z = 0 };
    for ([_]f32{ 0, -0.3, 0.3 }, [_][2]f32{ .{ 0.031, 0.07 }, .{ -0.3, -0.3 }, .{ 0.3, 0.3 } }) |x, expected| {
        const sample: Sample = .{ .texel = 0, .triangle = 0, .position = .{ .x = x, .y = 0, .z = 0 }, .normal = up, .face_normal = up, .across = .{ .{ .x = 0.125, .y = 0, .z = 0 }, .{ .x = 0, .y = 0, .z = 0.125 } } };
        const spot = openSpot(&scene, .{}, sample, prng.random());
        try testing.expect(spot.x >= expected[0] and spot.x <= expected[1]);
    }
}

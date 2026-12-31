//! Moves ground fog by `shaders/ground_fog_sim.slang`, which holds how: each
//! fog on its own grid of cells, in steps all as long, whatever the frame rate.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const shaders = @import("shaders");
const barrier = @import("barrier.zig");
const BufferUploads = @import("BufferUploads.zig");
const ComputePipeline = @import("ComputePipeline.zig");
const ComputePrograms = @import("ComputePrograms.zig").ComputePrograms;
const Context = @import("Context.zig");
const FrameArena = @import("FrameArena.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const GpuBuffer = @import("GpuBuffer.zig");
const GpuTimers = @import("GpuTimers.zig");
const GroundFogImages = @import("GroundFogImages.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const Retired = @import("Retired.zig").Retired;
const LightShadowPass = @import("LightShadowPass.zig");
const SunShadowPass = @import("SunShadowPass.zig");
const Textures = @import("Textures.zig");
const DrawList = @import("../DrawList.zig");
const DynamicLights = @import("../DynamicLights.zig");
const GroundFog = @import("../GroundFog.zig");
const GroundFogSteps = @import("../GroundFogSteps.zig");

const Aabb = core.math.Aabb;
const log = core.log;

/// Owns the fogs and all they need; free with `deinit` once the GPU is done
/// with it. Main thread only.
pub const GroundFogSim = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = GroundFogImages.Error || GpuBuffer.Error || ComputePipeline.Error || FrameArena.Error || Textures.Error;
/// Failures of `set`; the reason is logged before returning.
pub const SetError = GroundFog.Error || GpuBuffer.Error || std.mem.Allocator.Error;

/// Over how much the fog fades out inside its box's sides, m, or a quarter of a narrow box.
const side_fade: f32 = 1;
/// How the air drifts, m/s along x and z. Must match `drift` in `shaders/ground_fog_sim.slang`.
const drift = [2]f32{ 0.1, 0.06 };
/// A thing moving slower than this opens the fog less, m/s.
const opening_speed: f32 = 1.5;
/// A thing moving faster than this, m/s, about a run, opens the fog that much
/// more, up to `opening_max`: it is over a place for less time, and would
/// hardly leave a trail.
const trail_speed: f32 = 6;
const opening_max: f32 = 4;
/// Things narrower than this many cells stir as if they were as wide, or they would fall between them.
const stirrer_radius_cells: f32 = 2;
/// The most dynamic lights that light a fog.
const lights_max = 32;
/// How many frames without fog keep its images, so that a short pause does not close every wake.
const unshown_frames_max = 120;
/// How often the pressure is evened out there and back; must be a whole number of pairs.
const relax_pairs = 5;

/// The entry points of the shader, in the order they run.
const Entry = enum { settle, carry, diverge, relaxThere, relaxBack, project, shrink, gatherLight };

/// Must match `GroundFogStirrer` in `shaders/ground_fog_sim.slang`.
const Stirring = extern struct {
    from: [2]f32,
    to: [2]f32,
    velocity: [2]f32,
    radius: f32,
    share: f32,
    opening: f32,
    padding: f32 = 0,
};

/// `GroundFog.Light`; must match `GroundFogBakedLight` in `shaders/ground_fog_sim.slang`.
const BakedLight = extern struct {
    ambient: [3]f32,
    padding0: f32 = 0,
    sky_color: [3]f32,
    padding1: f32 = 0,
    sky_direction: [3]f32,
    lamps: f32,
};

/// Must match `GroundFogStep` in `shaders/ground_fog_sim.slang`.
const Step = extern struct {
    corner: [2]f32,
    low: [2]f32,
    high: [2]f32,
    drifted: [2]f32,
    cell_size: f32,
    seconds: f32,
    middle: f32,
    side_fade: f32,
    cells: [2]i32,
    flow: u32,
    stirrer_count: u32,
    light_count: u32,
    has_walls: u32,
    has_baked_light: u32,
    has_sky: u32,
    has_suns: u32,
    sun_filter: u32,
    stirrers: vk.DeviceAddress,
    walls: vk.DeviceAddress,
    baked_light: vk.DeviceAddress,
    lights: vk.DeviceAddress,
    sky: vk.DeviceAddress,
    suns: vk.DeviceAddress,
    /// See `LightShadowPass.ForScene`.
    light_shadows: vk.DeviceAddress,
    light_shadow_filter: u32,
    padding: u32 = 0,
};

const Constants = extern struct { step: vk.DeviceAddress };

const Programs = ComputePrograms(Entry, Constants);

/// What a wall does to a cell; must match `wall_` in `shaders/ground_fog_sim.slang`.
const Walls = packed struct(u8) {
    here: bool = false,
    low_x: bool = false,
    high_x: bool = false,
    low_z: bool = false,
    high_z: bool = false,
    padding: u3 = 0,
};

const Fog = struct {
    fog: GroundFog,
    grid: GroundFog.Grid,
    /// The walls, then the baked light; null without either.
    around: ?GpuBuffer,
    /// In `around`; 0 without.
    walls: vk.DeviceAddress,
    baked_light: vk.DeviceAddress,
    /// Made once a scene shows the fog.
    images: ?GroundFogImages = null,
    /// Whether the images hold anything yet.
    settled: bool = false,
    /// Of the steps the frame about to be recorded takes, or one that only settles and lights it.
    steps: [GroundFogSteps.steps_max]Constants = undefined,
};

/// What fog a frame shows moves by and is lit by.
pub const Around = struct {
    list: *const DrawList,
    /// `SkyPass.lightAddress`; 0 without a sky.
    sky: vk.DeviceAddress,
    suns: SunShadowPass.ForScene,
    light_shadows: LightShadowPass.ForScene,
    /// See `Renderer.setDynamicLightsMax`.
    dynamic_lights_max: u32,
};

gpa: std.mem.Allocator,
fogs: std.ArrayList(Fog) = .empty,
steps: GroundFogSteps = .{},
/// How far the resting patterns have drifted, m.
drifted: [2]f32 = .{ 0, 0 },
/// Made with the first fog shown.
layout: ?GroundFogImages.Layout = null,
/// The bindless set's and `layout`, where `programs` can keep naming them.
set_layouts: ?*[2]vk.DescriptorSetLayout = null,
programs: Programs = .{ .spirv = &shaders.ground_fog_sim, .name = "ground fog" },
/// How many steps the frame about to be recorded takes; null when it shows no fog.
prepared: ?u32 = null,
/// Frames in a row that showed none.
frames_unshown: u32 = 0,
retired_images: Retired(GroundFogImages) = .{},
retired_buffers: Retired(GpuBuffer) = .{},
warned_many: bool = false,

pub fn init(gpa: std.mem.Allocator) GroundFogSim {
    return .{ .gpa = gpa };
}

pub fn deinit(sim: *GroundFogSim, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    sim.retired_images.deinit(sim.gpa, context, allocator);
    sim.retired_buffers.deinit(sim.gpa, context, allocator);
    for (sim.fogs.items) |*fog| {
        if (fog.images) |*images| images.deinit(context, allocator);
        if (fog.around) |*around| around.deinit(context, allocator);
    }
    sim.fogs.deinit(sim.gpa);
    sim.programs.deinit(&context.device);
    if (sim.set_layouts) |layouts| sim.gpa.destroy(layouts);
    if (sim.layout) |layout| layout.deinit(vkd);
}

/// Puts `descs` in place of every fog, copied to go with the next of
/// `uploads`; frames up to the `submitted`-th may still use the old ones.
/// Those past `GroundFog.fogs_max` are left out.
pub fn set(sim: *GroundFogSim, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, descs: []const GroundFog.Desc, submitted: u64) SetError!void {
    const gpa = sim.gpa;
    if (descs.len > GroundFog.fogs_max and !sim.warned_many) {
        log.warn(.render, "only {d} of {d} ground fogs are drawn (logged once)", .{ GroundFog.fogs_max, descs.len });
        sim.warned_many = true;
    }
    const wanted = descs[0..@min(descs.len, GroundFog.fogs_max)];
    for (wanted) |*desc| try GroundFog.validate(desc);
    try sim.retired_images.reserve(gpa, sim.fogs.items.len);
    try sim.retired_buffers.reserve(gpa, sim.fogs.items.len);
    try sim.fogs.ensureTotalCapacity(gpa, wanted.len);

    var made: [GroundFog.fogs_max]Fog = undefined;
    var count: usize = 0;
    errdefer for (made[0..count]) |*fog| if (fog.around) |*around| {
        uploads.cancel(around.handle);
        around.deinit(context, allocator);
    };
    for (wanted) |*desc| {
        made[count] = try makeFog(gpa, context, allocator, uploads, desc);
        count += 1;
    }

    for (sim.fogs.items) |fog| {
        if (fog.images) |images| sim.retired_images.add(images, submitted);
        if (fog.around) |around| {
            uploads.cancel(around.handle);
            sim.retired_buffers.add(around, submitted);
        }
    }
    sim.fogs.clearRetainingCapacity();
    sim.fogs.appendSliceAssumeCapacity(made[0..count]);
}

fn makeFog(gpa: std.mem.Allocator, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, desc: *const GroundFog.Desc) SetError!Fog {
    var fog: Fog = .{ .fog = desc.fog, .grid = desc.fog.grid(), .around = null, .walls = 0, .baked_light = 0 };
    const light_size = desc.light.len * @sizeOf(BakedLight);
    if (desc.blocked.len + light_size == 0) return fog;
    var buffer: GpuBuffer = try .init(context, allocator, desc.blocked.len + light_size, .device_local, "ground fog");
    errdefer {
        uploads.cancel(buffer.handle);
        buffer.deinit(context, allocator);
    }
    if (desc.blocked.len > 0) {
        const walls = try gpa.alloc(Walls, desc.blocked.len);
        defer gpa.free(walls);
        findWalls(walls, desc.blocked, fog.grid.width);
        try uploads.write(buffer.handle, 0, std.mem.sliceAsBytes(walls));
        fog.walls = buffer.address;
    }
    if (desc.light.len > 0) {
        const light = try gpa.alloc(BakedLight, desc.light.len);
        defer gpa.free(light);
        for (light, desc.light) |*out, in| out.* = .{ .ambient = in.ambient, .sky_color = in.sky_color, .sky_direction = in.sky_direction, .lamps = in.lamps };
        // The cells are whole tiles of 16 by 16, so this stays aligned.
        try uploads.write(buffer.handle, desc.blocked.len, std.mem.sliceAsBytes(light));
        fog.baked_light = buffer.address + desc.blocked.len;
    }
    fog.around = buffer;
    return fog;
}

/// Notes in each cell whether it and those beside it are `blocked`; past the grid none are.
fn findWalls(walls: []Walls, blocked: []const bool, width: usize) void {
    for (walls, blocked, 0..) |*wall, here, i| {
        const x = i % width;
        wall.* = .{
            .here = here,
            .low_x = x > 0 and blocked[i - 1],
            .high_x = x + 1 < width and blocked[i + 1],
            .low_z = i >= width and blocked[i - width],
            .high_z = i + width < blocked.len and blocked[i + width],
        };
    }
}

/// Lets `seconds` pass and `stirrers` stir; see `Renderer.stepGroundFog`.
pub fn step(sim: *GroundFogSim, seconds: f32, stirrers: []const GroundFog.Stirrer) void {
    if (sim.fogs.items.len == 0) return;
    var fogs: [GroundFog.fogs_max]GroundFog = undefined;
    for (sim.fogs.items, fogs[0..sim.fogs.items.len]) |fog, *out| out.* = fog.fog;
    sim.steps.add(seconds, stirrers, fogs[0..sim.fogs.items.len]);
}

/// Frees what no frame in flight uses any more, `submitted` frames in, and
/// the images of fogs not shown for a while, which then start at rest again.
pub fn collect(sim: *GroundFogSim, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    if (sim.frames_unshown > unshown_frames_max) for (sim.fogs.items) |*fog| {
        const images = fog.images orelse continue;
        sim.retired_images.add(images, submitted);
        fog.images = null;
        fog.settled = false;
    };
    sim.retired_images.collect(context, allocator, submitted);
    sim.retired_buffers.collect(context, allocator, submitted);
}

/// Readies what the frame about to be recorded does to the fogs, `around`
/// being what it shows them with; null when it shows none. The first time it
/// does, what that needs is compiled in the background, and the fogs wait for it.
pub fn prepare(sim: *GroundFogSim, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, textures: *Textures, arena: *FrameArena, around: ?Around) Error!void {
    sim.prepared = null;
    sim.frames_unshown = if (around == null) sim.frames_unshown +| 1 else 0;
    const shown = around orelse return;
    if (sim.fogs.items.len == 0) return;
    if (!try sim.readyPrograms(context, allocator, builder, textures)) return;
    for (sim.fogs.items) |*fog| {
        if (fog.images != null) continue;
        // Ones just replaced still hold the slots; a frame or two later they do not.
        const slots = sim.freeSlots() orelse return;
        try sim.retired_images.reserve(sim.gpa, sim.fogs.items.len);
        fog.images = try .init(context, allocator, textures, sim.layout.?, fog.grid, slots);
    }
    const due = sim.steps.due();
    for (sim.fogs.items) |*fog| {
        const lights = try writeLights(arena, fog, shown);
        for (fog.steps[0..@max(due, 1)], 0..) |*constants, i| {
            const later: f32 = @floatFromInt(@max(due, 1) - 1 - i);
            constants.* = .{ .step = try sim.writeStep(arena, fog, shown, lights, later, @floatFromInt(i + 1)) };
        }
    }
    sim.prepared = due;
}

/// Whether what moves the fogs is there; the first call has it made for a later frame.
fn readyPrograms(sim: *GroundFogSim, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, textures: *Textures) Error!bool {
    if (sim.layout == null) sim.layout = try .init(context.device.api());
    if (sim.set_layouts == null) {
        const layouts = try sim.gpa.create([2]vk.DescriptorSetLayout);
        layouts.* = .{ builder.set_layout, sim.layout.?.handle };
        sim.set_layouts = layouts;
        sim.programs.set_layouts = layouts;
    }
    if (textures.noise == null) {
        // Filled with the next frame.
        try textures.createNoise(sim.gpa, context, allocator);
        _ = try sim.programs.readyLater(builder);
        return false;
    }
    return sim.programs.readyLater(builder);
}

/// Free descriptor slots for one fog's images, or null when there are not enough.
fn freeSlots(sim: *const GroundFogSim) ?[GroundFogImages.sampled_count]u32 {
    var used: std.StaticBitSet(Textures.ground_fog_images_max) = .empty;
    for (sim.fogs.items) |*fog| if (fog.images) |*images| images.markSlots(&used);
    for (sim.retired_images.list.items) |*entry| entry.resource.markSlots(&used);
    var free: [GroundFogImages.sampled_count]u32 = undefined;
    for (&free) |*slot| {
        const found = used.complement().findFirstSet() orelse return null;
        used.set(found);
        slot.* = @intCast(found);
    }
    return free;
}

/// Writes the step `later` steps before the frame's last and `number` steps after the last one recorded.
fn writeStep(sim: *const GroundFogSim, arena: *FrameArena, fog: *const Fog, around: Around, lights: Lights, later: f32, number: f32) Error!vk.DeviceAddress {
    const seconds = GroundFogSteps.step_seconds;
    var stirring: [GroundFogSteps.stirrers_max]Stirring = undefined;
    const stirrers = stirringOf(&stirring, sim.steps.stirring(), fog, later);
    const box = fog.fog.bounds();
    const drifted = number * seconds;
    const written: Step = .{
        .corner = fog.grid.corner,
        .low = .{ box.min.x, box.min.z },
        .high = .{ box.max.x, box.max.z },
        .drifted = .{ sim.drifted[0] + drift[0] * drifted, sim.drifted[1] + drift[1] * drifted },
        .cell_size = fog.grid.cell_size,
        .seconds = seconds,
        .middle = (box.min.y + box.max.y) / 2,
        .side_fade = @min(side_fade, @min(fog.fog.size.x, fog.fog.size.z) / 4),
        .cells = .{ @intCast(fog.grid.width), @intCast(fog.grid.depth) },
        .flow = fog.images.?.descriptor(.flow),
        .stirrer_count = @intCast(stirrers.len),
        .light_count = lights.count,
        .has_walls = @intFromBool(fog.walls != 0),
        .has_baked_light = @intFromBool(fog.baked_light != 0),
        .has_sky = @intFromBool(around.sky != 0),
        .has_suns = @intFromBool(around.sky != 0 and around.suns.address != 0),
        .sun_filter = around.suns.filter,
        .stirrers = (try arena.write(std.mem.sliceAsBytes(stirrers))).address,
        .walls = fog.walls,
        .baked_light = fog.baked_light,
        .lights = lights.address,
        .sky = around.sky,
        .suns = around.suns.address,
        .light_shadows = around.light_shadows.address,
        .light_shadow_filter = around.light_shadows.filter,
    };
    return (try arena.write(std.mem.asBytes(&written))).address;
}

/// Writes those of `stirrers` that reach `fog` into `out`, over the step
/// `later` steps before where they are.
fn stirringOf(out: *[GroundFogSteps.stirrers_max]Stirring, stirrers: []const GroundFog.Stirrer, fog: *const Fog, later: f32) []const Stirring {
    const seconds = GroundFogSteps.step_seconds;
    const box = fog.fog.bounds();
    var count: usize = 0;
    for (stirrers) |stirrer| {
        const radius = @max(stirrer.radius, stirrer_radius_cells * fog.grid.cell_size);
        const to = stirrer.position.sub(stirrer.velocity.scale(seconds * later));
        const from = to.sub(stirrer.velocity.scale(seconds));
        const low = @min(from.y, to.y);
        const high = @max(from.y, to.y) + stirrer.height;
        const share = fogUnder((high - box.min.y) / fog.fog.size.y) - fogUnder((low - box.min.y) / fog.fog.size.y);
        if (share <= 0) continue;
        const reach = 2 * radius;
        if (@max(from.x, to.x) + reach < box.min.x or @min(from.x, to.x) - reach > box.max.x) continue;
        if (@max(from.z, to.z) + reach < box.min.z or @min(from.z, to.z) - reach > box.max.z) continue;
        out[count] = .{
            .from = .{ from.x, from.z },
            .to = .{ to.x, to.z },
            .velocity = .{ stirrer.velocity.x, stirrer.velocity.z },
            .radius = radius,
            .share = share,
            .opening = openingAt(stirrer.velocity.length()),
        };
        count += 1;
    }
    return out[0..count];
}

/// How much a thing opens the fog at `speed`, m/s.
fn openingAt(speed: f32) f32 {
    return @min(speed / opening_speed, @max(speed / trail_speed, 1), opening_max);
}

/// The share of the fog lying below `height`, from 0 at the floor to 1 at its
/// top, its density falling as in `shaders/ground_fog.slang`.
fn fogUnder(height: f32) f32 {
    const above = 1 - std.math.clamp(height, 0, 1);
    return 1 - above * above * above;
}

const Lights = struct { address: vk.DeviceAddress, count: u32 };

/// Writes the dynamic lights that reach `fog`, the nearest `lights_max` of them.
fn writeLights(arena: *FrameArena, fog: *const Fog, around: Around) Error!Lights {
    var nearest: [lights_max]DynamicLights.GpuLight = undefined;
    const lights = if (around.dynamic_lights_max == 0) &.{} else around.list.lights.items;
    const found = nearestLights(&nearest, lights, around.light_shadows.casts, fog.fog.bounds());
    return .{ .address = (try arena.write(std.mem.sliceAsBytes(found))).address, .count = @intCast(found.len) };
}

fn nearestLights(out: *[lights_max]DynamicLights.GpuLight, lights: []const DrawList.Light, casts: []const DynamicLights.Cast, box: Aabb) []const DynamicLights.GpuLight {
    var distances: [lights_max]f32 = undefined;
    var count: usize = 0;
    for (lights, 0..) |light, i| {
        const cast: DynamicLights.Cast = .of(casts, i);
        // Fog reads only the maps.
        if (cast.share <= 0) continue;
        const away = GroundFogSteps.distance(.{ .min = light.position, .max = light.position }, box);
        if (!(away < light.range)) continue;
        var index = count;
        if (count == lights_max) {
            index = std.mem.findMax(f32, &distances);
            if (away >= distances[index]) continue;
        } else count += 1;
        distances[index] = away;
        out[index] = DynamicLights.gpuLight(light, cast);
    }
    return out[0..count];
}

/// Records what `prepare` readied, after the sky's light and the suns'
/// shadow maps, and before anything reads the fogs.
pub fn record(sim: *GroundFogSim, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, timers: *GpuTimers) void {
    const due = sim.prepared orelse return;
    var settles = false;
    for (sim.fogs.items) |*fog| {
        if (fog.settled) continue;
        fog.images.?.readyLayouts(vkd, command_buffer);
        settles = true;
    }
    if (due == 0 and !settles) {
        sim.steps.recorded();
        return;
    }
    const r: Recording = .{ .sim = sim, .vkd = vkd, .command_buffer = command_buffer, .textures = textures };
    // The last frame, on the same queue, is done reading them.
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = readers.merge(.{ .compute_shader = true }),
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true, .shader_sampled_read = true },
    });
    if (settles) r.run(.settle, 0, .unsettled);
    for (0..due) |i| {
        for ([_]Entry{ .carry, .diverge }) |entry| r.run(entry, i, .all);
        for (0..relax_pairs) |_| {
            r.run(.relaxThere, i, .all);
            r.run(.relaxBack, i, .all);
        }
        r.run(.project, i, .all);
    }
    const last = @max(due, 1) - 1;
    r.dispatch(.gatherLight, last, .all);
    r.dispatch(.shrink, last, .all);
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = readers,
        .dst_access_mask = .{ .shader_sampled_read = true },
    });
    for (sim.fogs.items) |*fog| fog.settled = true;
    const seconds = @as(f32, @floatFromInt(due)) * GroundFogSteps.step_seconds;
    for (&sim.drifted, drift) |*along, speed| along.* += speed * seconds;
    sim.steps.recorded();
    timers.mark(vkd, command_buffer, "ground fog", "simulate");
}

/// What reads the drawn fogs and their light.
const readers: vk.PipelineStageFlags2 = .{ .fragment_shader = true };

const Recording = struct {
    sim: *const GroundFogSim,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,

    const Which = enum { all, unsettled };

    /// Runs `entry` of step `i` over every cell, and waits for it.
    fn run(r: Recording, entry: Entry, i: usize, which: Which) void {
        r.dispatch(entry, i, which);
        barrier.memory(r.vkd, r.command_buffer, .{
            .src_stage_mask = .{ .compute_shader = true },
            .src_access_mask = .{ .shader_storage_write = true },
            .dst_stage_mask = .{ .compute_shader = true },
            .dst_access_mask = .{ .shader_storage_read = true, .shader_storage_write = true, .shader_sampled_read = true },
        });
    }

    fn dispatch(r: Recording, entry: Entry, i: usize, which: Which) void {
        for (r.sim.fogs.items) |*fog| {
            if (which == .unsettled and fog.settled) continue;
            const side = groupCells(entry);
            r.sim.programs.dispatchOver(r.vkd, r.command_buffer, entry, &.{ r.textures.set, fog.images.?.set }, &fog.steps[i], .{ groups(fog.grid.width, side), groups(fog.grid.depth, side) });
        }
    }
};

/// How many cells one group of `entry` covers each way.
fn groupCells(entry: Entry) u32 {
    return switch (entry) {
        .settle, .carry, .diverge, .relaxThere, .relaxBack, .project => 8,
        .shrink => 16,
        .gatherLight => 8 * GroundFog.light_cells,
    };
}

fn groups(cells: u32, group_cells: u32) u32 {
    return std.math.divCeil(u32, cells, group_cells) catch unreachable; // not by zero
}

comptime {
    std.debug.assert(@sizeOf(Stirring) == 40 and @sizeOf(BakedLight) == 48);
    std.debug.assert(@offsetOf(Step, "cells") == 48 and @offsetOf(Step, "stirrers") == 88 and @sizeOf(Step) == 152);
}

const testing = std.testing;

test "each cell knows the walls beside it, and none past the grid" {
    const blocked = [_]bool{
        false, true,  false,
        false, false, false,
        true,  false, false,
    };
    var walls: [blocked.len]Walls = undefined;
    findWalls(&walls, &blocked, 3);
    try testing.expectEqual(Walls{ .high_x = true }, walls[0]);
    try testing.expectEqual(Walls{ .here = true }, walls[1]);
    try testing.expectEqual(Walls{ .low_x = true }, walls[2]);
    // Not the wall at the end of the row before.
    try testing.expectEqual(Walls{ .high_z = true }, walls[3]);
    try testing.expectEqual(Walls{ .low_z = true }, walls[4]);
    try testing.expectEqual(Walls{}, walls[5]);
    try testing.expectEqual(Walls{ .low_x = true }, walls[7]);
}

fn testFog() Fog {
    const fog: GroundFog = .{ .position = .zero, .size = .{ .x = 16, .y = 0.5, .z = 16 } };
    return .{ .fog = fog, .grid = fog.grid(), .around = null, .walls = 0, .baked_light = 0 };
}

test "the steps of a frame sweep a fast thing's path without gaps" {
    const fog = testFog();
    const grenade: GroundFog.Stirrer = .{ .position = .{ .x = 1, .y = 0.2, .z = 0 }, .velocity = .{ .x = 20, .y = 0, .z = 0 }, .radius = 0.05, .height = 0.1 };
    var out: [2][GroundFogSteps.stirrers_max]Stirring = undefined;
    const first = stirringOf(&out[0], &.{grenade}, &fog, 1)[0];
    const second = stirringOf(&out[1], &.{grenade}, &fog, 0)[0];
    try testing.expectApproxEqAbs(first.to[0], second.from[0], 1e-5);
    try testing.expectEqual(1, second.to[0]);
    try testing.expectApproxEqAbs(20.0 / 60.0, second.to[0] - second.from[0], 1e-5);
    // Wide enough to meet cells, and through the share of the fog between two and three fifths of its height.
    try testing.expectEqual(0.25, second.radius);
    try testing.expectApproxEqAbs(0.6 * 0.6 * 0.6 - 0.4 * 0.4 * 0.4, second.share, 1e-5);
}

test "things open the fog more the faster they are, evenly from a walk to a run" {
    try testing.expectEqual(0, openingAt(0));
    try testing.expectApproxEqAbs(0.5, openingAt(opening_speed / 2), 1e-6);
    try testing.expectEqual(1, openingAt(opening_speed));
    try testing.expectEqual(1, openingAt(trail_speed));
    try testing.expectApproxEqAbs(2, openingAt(2 * trail_speed), 1e-6);
    try testing.expectEqual(opening_max, openingAt(1000));
}

test "things over the fog or far to its side do not stir it" {
    const fog = testFog();
    var over: GroundFog.Stirrer = .{ .position = .{ .x = 0, .y = 0.6, .z = 0 }, .velocity = .{ .x = 5, .y = 0, .z = 0 }, .radius = 0.4, .height = 1.8 };
    var out: [GroundFogSteps.stirrers_max]Stirring = undefined;
    try testing.expectEqual(0, stirringOf(&out, &.{over}, &fog, 0).len);
    over.position = .{ .x = 0, .y = 0, .z = 20 };
    try testing.expectEqual(0, stirringOf(&out, &.{over}, &fog, 0).len);
    over.position.z = 8.2;
    try testing.expectEqual(1, stirringOf(&out, &.{over}, &fog, 0).len);
}

test "of many lights the nearest to the fog are kept, and none that do not reach it" {
    var lights: [lights_max + 5]DrawList.Light = undefined;
    for (&lights, 0..) |*light, i| light.* = .{
        .position = .{ .x = 0, .y = 0.5 + @as(f32, @floatFromInt(lights.len - i)) * 0.1, .z = 0 },
        .range = 100,
        .color = @splat(1),
        .intensity = 1,
    };
    lights[lights.len - 1].range = 0.01;
    var out: [lights_max]DynamicLights.GpuLight = undefined;
    const found = nearestLights(&out, &lights, &.{}, testFog().fog.bounds());
    try testing.expectEqual(lights_max, found.len);
    for (found) |light| {
        try testing.expectEqual(100, light.range);
        try testing.expect(light.position[1] < 0.5 + 0.1 * (lights_max + 1.5));
    }
}

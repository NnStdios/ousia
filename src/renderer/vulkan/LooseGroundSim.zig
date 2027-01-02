//! Keeps loose ground on the GPU by `shaders/loose_ground_sim.slang`: its
//! floors, and what was pressed into it in tiles of cells, working only on
//! those where something happened, in steps all as long.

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
const LooseGroundImages = @import("LooseGroundImages.zig");
const PassImage = @import("PassImage.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const Retired = @import("Retired.zig").Retired;
const Textures = @import("Textures.zig");
const LooseGround = @import("../LooseGround.zig");
const Texture = @import("../Texture.zig");
const LooseGroundPieces = @import("../LooseGroundPieces.zig");
const LooseGroundTunnels = @import("../LooseGroundTunnels.zig");
const LooseGroundTiles = @import("../LooseGroundTiles.zig");
const LooseGroundSkin = @import("../LooseGroundSkin.zig");
const LooseGroundSkinBuffers = @import("LooseGroundSkinBuffers.zig");
const WorldPass = @import("WorldPass.zig");

const Vec3 = core.math.Vec3;
const Shape = LooseGround.Shape;
const log = core.log;

/// Owns the ground and all it needs; free with `deinit` once the GPU is done
/// with it. Main thread only.
pub const LooseGroundSim = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = LooseGroundImages.Error || ComputePipeline.Error || FrameArena.Error || Textures.Error;

const step_seconds: f32 = 1.0 / 60.0;
/// After a long frame the rest is left out.
const steps_max = 4;
/// The share of the way to its edge at which the fine level starts to fade out.
const fine_fades_from = 0.3;
/// How long what is shown takes for about two thirds of the way to what the cells hold, s: as fast as snow gives way.
const ease_seconds: f32 = 0.02;
/// The entry points of the shader.
const Entry = enum { lay, stamp, slide, keep, ease, mark, publish, shadow, markShaded };

/// Must match `Press` in `shaders/loose_ground_sim.slang`.
const GpuPress = extern struct {
    at: [3]f32,
    half_width: f32,
    along: [2]f32,
    half_length: f32,
    share: f32,
    depth: f32,
    rim: f32,
    laid: f32,
    shape: u32,
    ball: u32,
    /// 1 more than `LooseGround.Press.Spread.place`, or 0.
    spread: u32,
    spread_cell: f32,
    over: [2]f32,
    packs: f32,
    climbs: f32,
    leans: f32,
    ragged: f32,
    leaves: f32,

    fn of(one: *const LooseGround.Press) GpuPress {
        return .{
            .at = .{ one.at.x, one.at.y, one.at.z },
            .half_width = one.half_width,
            .along = .{ @sin(one.turn), @cos(one.turn) },
            .half_length = one.half_length,
            .share = one.share,
            .depth = one.depth,
            .rim = one.rim,
            .laid = LooseGroundTiles.laidInCells(one.laid),
            .shape = one.shape,
            .ball = @intFromBool(one.ball),
            .spread = if (one.spread) |spread| spread.place + 1 else 0,
            .spread_cell = if (one.spread) |spread| spread.cell_size else 1,
            .over = one.over,
            .packs = one.packs,
            .climbs = one.climbs,
            .leans = one.leans,
            .ragged = one.ragged,
            .leaves = one.leaves,
        };
    }
};

/// Must match `LooseSheet` in `shaders/loose_ground.slang`.
const GpuSheet = extern struct { corner: [2]f32, base: f32, padding: u32 = 0, beside: [4]u32 };

/// Must match `LooseBed` in `shaders/loose_ground.slang`.
const GpuBed = extern struct {
    sheets: vk.DeviceAddress,
    depth: f32,
    unevenness: f32,
    spacing: f32,
    floors: u32,
    shares: u32,
    texel_y: f32,
    bare_share: f32,
    bare_depth: f32,
    bare_seed: f32,
    cliffs: u32,
    overhang: f32,
    padding: u32 = 0,
    waviness: [2]f32,
};

/// Must match `Step` in `shaders/loose_ground_sim.slang`.
const Step = extern struct {
    bed: GpuBed,
    laid: f32,
    slide: f32,
    packed_slide: f32,
    light: u32,
    sky_color: u32,
    sky_direction: u32,
    /// Slot of the image of `LooseGround.SpreadImage`; 0 without.
    spreads: u32,
    /// How much of the way to what the cells hold is gone this frame, 0 to 1.
    eased: f32,
    samples: vk.DeviceAddress,
    sample_shares: vk.DeviceAddress,
    cells: vk.DeviceAddress,
    next_cells: vk.DeviceAddress,
    shown: vk.DeviceAddress,
    presses: vk.DeviceAddress,
    press_indices: vk.DeviceAddress,
    shapes: vk.DeviceAddress,
    touched: vk.DeviceAddress,
    laid_by_tile: vk.DeviceAddress,
    /// `LooseGroundImages.shade_cells`.
    shade_cells: u32,
    padding: u32 = 0,
};

const Constants = extern struct { step: vk.DeviceAddress, jobs: vk.DeviceAddress };

const Programs = ComputePrograms(Entry, Constants);

/// Must match `LooseGround` in `shaders/loose_ground.slang`.
pub const GpuGround = extern struct {
    bed: GpuBed,
    tunnels: vk.DeviceAddress = 0,
    tunnel_pieces: vk.DeviceAddress = 0,
    tunnel_starts: vk.DeviceAddress = 0,
    tunnels_near: vk.DeviceAddress = 0,
    slots: vk.DeviceAddress = 0,
    touched: vk.DeviceAddress,
    laid_by_tile: vk.DeviceAddress = 0,
    slots_by_sheet: vk.DeviceAddress = 0,
    skin_vertices: vk.DeviceAddress = 0,
    skin_rings: vk.DeviceAddress = 0,
    skin_runs: vk.DeviceAddress = 0,
    fine_from: f32,
    fine_to: f32,
    parts: u32,
    part_size: f32,
    size: f32,
    shades: u32,
    light: u32,
    sky_color: u32,
    sky_direction: u32,
    drawn: u32,
    even: u32,
    odd: u32,
    laid: f32,
    /// As in `Step`.
    shade_cells: u32,
};

/// A list of tiles as the GPU has it this frame.
const Jobs = struct { address: vk.DeviceAddress = 0, count: u32 = 0 };

/// What a ground takes on the GPU, made once it is shown.
const Made = struct {
    images: LooseGroundImages,
    /// Of `GpuSheet`s, `LooseGround.Sample`s, and their shares.
    sheets: GpuBuffer,
    samples: GpuBuffer,
    shares: GpuBuffer,
    /// Whether the images were ever used.
    ready: bool = false,

    /// For `Retired`.
    pub fn deinit(made: *Made, context: *const Context, allocator: *GpuAllocator) void {
        made.images.deinit(context, allocator);
        made.sheets.deinit(context, allocator);
        made.samples.deinit(context, allocator);
        made.shares.deinit(context, allocator);
    }
};

/// What is known of a ground without the GPU.
const Plan = struct {
    tiles: LooseGroundTiles,
    pieces: LooseGroundPieces,
    tunnels: LooseGroundTunnels,

    fn deinit(plan: *Plan) void {
        plan.tunnels.deinit();
        plan.tiles.deinit();
        plan.pieces.deinit();
    }
};

const slots_per_ground = LooseGroundImages.image_count;

gpa: std.mem.Allocator,
ground: ?LooseGround = null,
state: LooseGround.State = .{},
/// By place, `LooseGround.places_max` of them once there is any, and which of them hold one.
presses: []LooseGround.Press = &.{},
held: std.StaticBitSet(LooseGround.places_max) = .empty,
/// The places of those not in the cells yet, as they came, each once; the passing ones are the last places.
fresh: std.ArrayList(u32) = .empty,
is_fresh: std.StaticBitSet(LooseGround.places_max) = .empty,
passing_count: u32 = 0,
/// By place, where a press is among those written this frame, or `LooseGroundTiles.none`.
written_at: []u32 = &.{},
/// What `LooseGround.Press.spread` is in.
spreads: ?Texture = null,
seconds: f32 = 0,
/// Since the last frame that was drawn.
frame_seconds: f32 = 0,
plan: ?Plan = null,
/// Per sample, how much of the ground it gets, 255 for `LooseGround.share_most`.
shares: std.ArrayList(u8) = .empty,
/// Whether the sheets' images are to be made again, of the baked light in `lightmaps`.
unlaid: bool = true,
shares_changed: bool = false,
lightmaps: WorldPass.LightmapSlots = .{},
made: ?Made = null,
retired: Retired(Made) = .{},
/// The meshes of its sheets; null without any.
skin: ?LooseGroundSkinBuffers = null,
retired_skins: Retired(LooseGroundSkinBuffers) = .{},
/// `shapes_max` of them, one after the other; made with the first.
shapes: ?GpuBuffer = null,
layout: ?vk.DescriptorSetLayout = null,
/// On the heap, as `programs` keeps a slice of it.
set_layouts: ?*[2]vk.DescriptorSetLayout = null,
programs: Programs = .{ .spirv = &shaders.loose_ground_sim, .name = "loose ground" },
/// What `record` does this frame; null for nothing.
prepared: ?Prepared = null,

const Prepared = struct {
    /// Steps of sliding.
    due: u32,
    step: vk.DeviceAddress,
    /// By slot, the tiles' `LooseGroundTiles.Laid`.
    laid_by_tile: vk.DeviceAddress,
    stamped: Jobs,
    sliding: Jobs,
    changed: Jobs,
    shaded: Jobs,
};

pub fn init(gpa: std.mem.Allocator) LooseGroundSim {
    return .{ .gpa = gpa };
}

pub fn deinit(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    if (sim.plan) |*plan| plan.deinit();
    sim.shares.deinit(sim.gpa);
    if (sim.made) |*made| made.deinit(context, allocator);
    sim.retired.deinit(sim.gpa, context, allocator);
    if (sim.skin) |*skin| skin.deinit(context, allocator);
    sim.retired_skins.deinit(sim.gpa, context, allocator);
    if (sim.shapes) |*shapes| shapes.deinit(context, allocator);
    sim.programs.deinit(&context.device);
    if (sim.layout) |layout| vkd.destroyDescriptorSetLayout(layout, null);
    if (sim.set_layouts) |layouts| sim.gpa.destroy(layouts);
    sim.gpa.free(sim.presses);
    sim.gpa.free(sim.written_at);
    sim.fresh.deinit(sim.gpa);
}

/// See `Renderer.setLooseGround`.
pub fn set(sim: *LooseGroundSim, ground: ?LooseGround, submitted: u64) (LooseGround.Error || std.mem.Allocator.Error)!void {
    if (ground) |*wanted| try wanted.validate();
    try sim.retired.reserve(sim.gpa, 1);
    try sim.retired_skins.reserve(sim.gpa, 1);
    const plan: ?Plan = if (ground) |*wanted| new: {
        try sim.shares.resize(sim.gpa, wanted.samples.len);
        var tiles: LooseGroundTiles = try .init(sim.gpa, wanted.*);
        errdefer tiles.deinit();
        var tunnels: LooseGroundTunnels = .init(sim.gpa);
        errdefer tunnels.deinit();
        try tunnels.setGround(wanted);
        break :new .{ .tiles = tiles, .pieces = .{ .gpa = sim.gpa }, .tunnels = tunnels };
    } else null;
    // None lies anywhere until it is said how much.
    @memset(sim.shares.items, 0);
    if (sim.plan) |*old| old.deinit();
    sim.plan = plan;
    if (sim.made) |made| sim.retired.add(made, submitted);
    sim.made = null;
    sim.dropSkin(submitted);
    sim.ground = ground;
    sim.unlaid = true;
    sim.forgetPresses();
}

/// See `Renderer.setLooseGroundSkin`.
pub fn setSkin(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, skin: ?*const LooseGroundSkin, submitted: u64) (LooseGroundSkin.Error || GpuBuffer.Error || std.mem.Allocator.Error)!void {
    try sim.retired_skins.reserve(sim.gpa, 1);
    const made: ?LooseGroundSkinBuffers = if (skin) |wanted| new: {
        const sheet_count = if (sim.ground) |*ground| ground.sheets.len else 0;
        try wanted.validate(sheet_count);
        if (wanted.pieces.len == 0) break :new null;
        break :new try .init(sim.gpa, context, allocator, uploads, wanted);
    } else null;
    sim.dropSkin(submitted);
    sim.skin = made;
}

/// Has room for it, by its callers.
fn dropSkin(sim: *LooseGroundSim, submitted: u64) void {
    if (sim.skin) |skin| sim.retired_skins.add(skin, submitted);
    sim.skin = null;
}

/// See `Renderer.setLooseGroundShares`.
pub fn setShares(sim: *LooseGroundSim, shares: []const u8) void {
    if (sim.ground == null or shares.len != sim.shares.items.len) return;
    if (std.mem.eql(u8, sim.shares.items, shares)) return;
    @memcpy(sim.shares.items, shares);
    sim.shares_changed = true;
}

/// See `Renderer.setLooseGroundFineness`.
pub fn setFineness(sim: *LooseGroundSim, parts: u32) void {
    const ground = if (sim.ground) |*ground| ground else return;
    if (ground.fine_parts == parts or !std.math.isPowerOfTwo(parts) or parts > LooseGround.fine_parts_max) return;
    ground.fine_parts = parts;
    const tiles = &sim.plan.?.tiles;
    tiles.setFineParts(parts);
    // All that was pressed in is taken anew.
    sim.fresh.clearRetainingCapacity();
    var held = sim.held.iterator(.{});
    while (held.next()) |place| sim.fresh.appendAssumeCapacity(@intCast(place));
    std.mem.sortUnstable(u32, sim.fresh.items, tiles.sequences, isOlder);
    sim.is_fresh = sim.held;
}

/// See `Renderer.setLooseGroundShapes`.
pub fn setShapes(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, shapes: []const Shape) (GpuBuffer.Error || std.mem.Allocator.Error)!void {
    const size = @sizeOf(@typeInfo(@FieldType(Shape, "texels")).pointer.child);
    if (sim.shapes == null) sim.shapes = try .init(context, allocator, size * LooseGround.shapes_max, .device_local, "loose ground shapes");
    for (shapes[0..@min(shapes.len, LooseGround.shapes_max)], 0..) |shape, i| {
        try uploads.write(sim.shapes.?.handle, i * size, std.mem.sliceAsBytes(shape.texels));
    }
}

fn isOlder(sequences: []u32, a: u32, b: u32) bool {
    return sequences[a] < sequences[b];
}

/// See `Renderer.pressLooseGround`.
pub fn press(sim: *LooseGroundSim, place: u32, one: LooseGround.Press) std.mem.Allocator.Error!void {
    if (sim.ground == null or place >= LooseGround.presses_max or !one.isValid()) return;
    try sim.put(place, one);
}

/// See `Renderer.pressLooseGroundNow`.
pub fn pressNow(sim: *LooseGroundSim, one: LooseGround.Press) std.mem.Allocator.Error!void {
    if (sim.ground == null or sim.passing_count == LooseGround.passing_max or !one.isValid()) return;
    try sim.put(LooseGround.presses_max + sim.passing_count, one);
    sim.passing_count += 1;
}

fn put(sim: *LooseGroundSim, place: u32, one: LooseGround.Press) std.mem.Allocator.Error!void {
    if (sim.presses.len == 0) {
        try sim.fresh.ensureTotalCapacity(sim.gpa, LooseGround.places_max);
        sim.written_at = try sim.gpa.alloc(u32, LooseGround.places_max);
        errdefer {
            sim.gpa.free(sim.written_at);
            sim.written_at = &.{};
        }
        sim.presses = try sim.gpa.alloc(LooseGround.Press, LooseGround.places_max);
        @memset(sim.written_at, LooseGroundTiles.none);
    }
    // One that is still fresh is in no tile yet.
    if (sim.held.isSet(place) and !sim.is_fresh.isSet(place)) sim.plan.?.tiles.leave(&sim.presses[place], place, &one);
    sim.presses[place] = one;
    sim.held.set(place);
    if (!sim.is_fresh.isSet(place)) sim.fresh.appendAssumeCapacity(place);
    sim.is_fresh.set(place);
}

/// Those that are fresh are in the cells now, and the passing ones gone.
fn settlePresses(sim: *LooseGroundSim) void {
    for (sim.fresh.items) |place| {
        sim.is_fresh.unset(place);
        if (place >= LooseGround.presses_max) sim.held.unset(place);
    }
    sim.fresh.clearRetainingCapacity();
    sim.passing_count = 0;
}

fn forgetPresses(sim: *LooseGroundSim) void {
    sim.settlePresses();
    sim.held = .empty;
}

/// See `Renderer.smoothLooseGround`.
pub fn smooth(sim: *LooseGroundSim) void {
    sim.forgetPresses();
    if (sim.plan) |*plan| plan.tiles.smooth();
}

/// See `Renderer.stepLooseGround`; `submitted` frames in.
pub fn step(sim: *LooseGroundSim, seconds: f32, state: LooseGround.State, submitted: u64) void {
    if (seconds > 0) {
        sim.seconds += seconds;
        sim.frame_seconds += seconds;
    }
    const old = sim.state;
    sim.state = state.clamped();
    const now = &sim.state;
    const same = old.slide_degrees == now.slide_degrees and old.packed_slide_degrees == now.packed_slide_degrees and
        old.settles == now.settles and old.shades == now.shades;
    if (!same) if (sim.plan) |*plan| plan.tiles.restart();
    if (sim.made) |made| if (made.images.shade_cells != sim.shadeCells()) {
        // Without the memory for it, all stays as it is until the next frame.
        sim.retired.reserve(sim.gpa, 1) catch return;
        sim.retired.add(made, submitted);
        sim.made = null;
        sim.unlaid = true;
        sim.plan.?.tiles.restart();
    };
}

fn shadeCells(sim: *const LooseGroundSim) u32 {
    return if (sim.state.shades_finely) 1 else 2;
}

/// Frees what no frame in flight uses any more, `submitted` frames in.
pub fn collect(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    sim.retired.collect(context, allocator, submitted);
    sim.retired_skins.collect(context, allocator, submitted);
}

/// Readies what the frame about to be recorded does to the ground, seen from
/// `eye` and shown as `draw` says; null when it shows none. What that needs is
/// compiled in the background as soon as a frame shows one, even with none
/// lying yet, and the ground waits for it.
pub fn prepare(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, uploads: *BufferUploads, textures: *Textures, arena: *FrameArena, eye: ?Vec3, draw: ?*const LooseGround.Draw) Error!void {
    sim.prepared = null;
    const from = eye orelse return;
    const ground = if (sim.ground) |*ground| ground else return;
    if (!try sim.readyPrograms(context, allocator, builder, textures)) return;
    if (sim.state.depth <= 0 or sim.shapes == null or ground.sheets.len == 0) return;
    if (sim.made == null) sim.made = try sim.make(context, allocator, uploads, textures, ground) orelse return;
    const made = &sim.made.?;
    if (sim.shares_changed) try uploads.write(made.shares.handle, 0, sim.shares.items);
    const lightmaps: WorldPass.LightmapSlots = .ofImages(draw.?.lightmap, draw.?.sky_lightmap, textures);
    if (sim.shares_changed or !std.meta.eql(lightmaps, sim.lightmaps)) sim.unlaid = true;
    sim.shares_changed = false;
    sim.lightmaps = lightmaps;
    const due: u32 = @intFromFloat(@min(sim.seconds / step_seconds + 1e-3, steps_max));
    const tiles = &sim.plan.?.tiles;
    const laid = LooseGroundTiles.laidInCells(sim.state.laid);
    // What was planned and not written would be lost.
    errdefer tiles.restart();
    try tiles.plan(sim.presses, sim.fresh.items, .{
        .eye = from,
        .steps = if (sim.state.settles) due else 0,
        .seconds = sim.frame_seconds,
        .fine = sim.state.fine,
        .laid = laid,
        .depth = sim.state.depth,
        .shaded_max = if (sim.state.shades) sim.state.shaded_tiles_max else 0,
    });
    sim.settlePresses();
    const by_tile = try arena.alloc(tiles.tiles.len * @sizeOf(LooseGroundTiles.Laid));
    tiles.writeLaid(@alignCast(std.mem.bytesAsSlice(LooseGroundTiles.Laid, by_tile.bytes)));
    const written: Step = .{
        .bed = sim.gpuBed(),
        .laid = laid,
        .slide = @tan(std.math.degreesToRadians(sim.state.slide_degrees)),
        .packed_slide = @tan(std.math.degreesToRadians(sim.state.packed_slide_degrees)),
        .light = lightmaps.lightmap,
        .sky_color = lightmaps.sky_lightmaps & 0xffff,
        .sky_direction = lightmaps.sky_lightmaps >> 16,
        .spreads = textures.descriptorIndex(sim.spreads) orelse 0,
        .eased = 1 - @exp(-sim.frame_seconds / ease_seconds),
        .samples = made.samples.address,
        .sample_shares = made.shares.address,
        .cells = made.images.cells.address,
        .next_cells = made.images.next_cells.address,
        .shown = made.images.shown.address,
        .presses = if (tiles.press_indices.items.len == 0) 0 else try sim.writePresses(arena),
        .press_indices = if (tiles.press_indices.items.len == 0) 0 else (try arena.write(std.mem.sliceAsBytes(tiles.press_indices.items))).address,
        .shapes = sim.shapes.?.address,
        .touched = made.images.touched.address,
        .laid_by_tile = by_tile.address,
        .shade_cells = made.images.shade_cells,
    };
    sim.prepared = .{
        .due = due,
        .step = (try arena.write(std.mem.asBytes(&written))).address,
        .laid_by_tile = by_tile.address,
        .stamped = try writeJobs(arena, tiles.stamped.items),
        .sliding = try writeJobs(arena, tiles.sliding.items),
        .changed = try writeJobs(arena, tiles.changed.items),
        .shaded = try writeJobs(arena, tiles.shaded.items),
    };
}

fn gpuBed(sim: *const LooseGroundSim) GpuBed {
    const made = &sim.made.?;
    return .{
        .sheets = made.sheets.address,
        .depth = sim.state.depth,
        .unevenness = sim.state.unevenness,
        .overhang = sim.state.overhang,
        .waviness = sim.state.waviness,
        .spacing = sim.ground.?.spacing,
        .floors = made.images.descriptor(.floors),
        .shares = made.images.descriptor(.shares),
        .texel_y = 1 / @as(f32, @floatFromInt(made.images.sheetRows() * LooseGround.sheet_side)),
        .bare_share = sim.state.bare_share,
        .bare_depth = sim.state.bare_depth,
        .bare_seed = sim.state.bare_seed,
        .cliffs = made.images.descriptor(.cliffs),
    };
}

/// What scenes read, but for what is by tile; null when nothing is to be seen.
pub fn gpuGround(sim: *const LooseGroundSim) ?GpuGround {
    const prepared = sim.prepared orelse return null;
    const images = &sim.made.?.images;
    const ground = &sim.ground.?;
    const size = ground.sheetSize();
    const has_sky = sim.lightmaps.sky_lightmaps != 0;
    return .{
        .bed = sim.gpuBed(),
        .touched = images.touched.address,
        .laid_by_tile = prepared.laid_by_tile,
        .skin_vertices = if (sim.skin) |*skin| skin.vertices.address else 0,
        .skin_rings = if (sim.skin) |*skin| skin.rings.address else 0,
        .skin_runs = if (sim.skin) |*skin| skin.runs.address else 0,
        .fine_from = if (sim.state.fine) sim.plan.?.tiles.reach * fine_fades_from else 0,
        .fine_to = if (sim.state.fine) sim.plan.?.tiles.reach else 0,
        .parts = ground.fine_parts,
        .part_size = size / @as(f32, @floatFromInt(ground.fine_parts)),
        .size = size,
        .shades = @intFromBool(sim.state.shades),
        .light = if (sim.lightmaps.lightmap != 0) images.descriptor(.light) | (if (has_sky) images.descriptor(.lamps) << 16 else 0) else 0,
        .sky_color = if (has_sky) images.descriptor(.sky_color) else 0,
        .sky_direction = if (has_sky) images.descriptor(.sky_direction) else 0,
        .drawn = images.descriptor(.drawn),
        .even = images.descriptor(.even),
        .odd = images.descriptor(.odd),
        .laid = sim.state.laid,
        .shade_cells = images.shade_cells,
    };
}

fn readyPrograms(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, textures: *Textures) Error!bool {
    if (sim.layout == null) sim.layout = try LooseGroundImages.createLayout(context.device.api());
    if (sim.set_layouts == null) {
        const layouts = try sim.gpa.create([2]vk.DescriptorSetLayout);
        layouts.* = .{ builder.set_layout, sim.layout.? };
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

/// Null while the last grounds still hold too many slots, for a frame or two.
fn make(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, textures: *const Textures, ground: *const LooseGround) Error!?Made {
    const slots = sim.freeSlots() orelse return null;
    var images: LooseGroundImages = try .init(context, allocator, textures, sim.layout.?, ground.sheets.len, sim.shadeCells(), slots);
    errdefer images.deinit(context, allocator);
    var sheets: GpuBuffer = try .init(context, allocator, ground.sheets.len * @sizeOf(GpuSheet), .device_local, "loose ground sheets");
    errdefer sheets.deinit(context, allocator);
    var samples: GpuBuffer = try .init(context, allocator, ground.samples.len * @sizeOf(LooseGround.Sample), .device_local, "loose ground samples");
    errdefer samples.deinit(context, allocator);
    // Read four at a time.
    var shares: GpuBuffer = try .init(context, allocator, std.mem.alignForward(usize, ground.samples.len, 4), .device_local, "loose ground shares");
    errdefer shares.deinit(context, allocator);
    const placed = try sim.gpa.alloc(GpuSheet, ground.sheets.len);
    defer sim.gpa.free(placed);
    for (placed, ground.sheets) |*to, *sheet| {
        to.* = .{ .corner = ground.cornerOf(sheet), .base = sheet.base, .beside = undefined };
        inline for (&to.beside, [_][2]i32{ .{ -1, 0 }, .{ 1, 0 }, .{ 0, -1 }, .{ 0, 1 } }) |*beside, to_there| beside.* = sheet.links[LooseGround.Sheet.neighborAt(to_there)];
    }
    try uploads.write(sheets.handle, 0, std.mem.sliceAsBytes(placed));
    try uploads.write(samples.handle, 0, std.mem.sliceAsBytes(ground.samples));
    sim.shares_changed = true;
    return .{ .images = images, .sheets = sheets, .samples = samples, .shares = shares };
}

fn freeSlots(sim: *const LooseGroundSim) ?[slots_per_ground]u32 {
    var used: std.StaticBitSet(Textures.loose_ground_images_max) = .empty;
    for (sim.retired.list.items) |*entry| for (&entry.resource.images.images.values) |*image| used.set(image.slot);
    var free: [slots_per_ground]u32 = undefined;
    for (&free) |*slot| {
        const found = used.complement().findFirstSet() orelse return null;
        used.set(found);
        slot.* = @intCast(found);
    }
    return free;
}

/// Those that a tile takes this frame, and has `press_indices` say where they are among them.
fn writePresses(sim: *const LooseGroundSim, arena: *FrameArena) Error!vk.DeviceAddress {
    const indices = sim.plan.?.tiles.press_indices.items;
    var count: u32 = 0;
    for (indices) |place| if (sim.written_at[place] == LooseGroundTiles.none) {
        sim.written_at[place] = count;
        count += 1;
    };
    defer @memset(sim.written_at, LooseGroundTiles.none);
    const piece = try arena.alloc(count * @sizeOf(GpuPress));
    const written: []GpuPress = @alignCast(std.mem.bytesAsSlice(GpuPress, piece.bytes));
    for (indices) |*index| {
        const at = sim.written_at[index.*];
        written[at] = .of(&sim.presses[index.*]);
        index.* = at;
    }
    return piece.address;
}

fn writeJobs(arena: *FrameArena, jobs: []const LooseGroundTiles.Job) Error!Jobs {
    if (jobs.len == 0) return .{};
    return .{ .address = (try arena.write(std.mem.sliceAsBytes(jobs))).address, .count = @intCast(jobs.len) };
}

/// Records what `prepare` readied, before anything reads the ground.
pub fn record(sim: *LooseGroundSim, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, timers: *GpuTimers) void {
    const prepared = sim.prepared orelse return;
    sim.seconds = if (sim.seconds >= steps_max * step_seconds) 0 else @max(sim.seconds - @as(f32, @floatFromInt(prepared.due)) * step_seconds, 0);
    sim.frame_seconds = 0;
    const made = &sim.made.?;
    if (!made.ready) made.images.readyLayouts(vkd, command_buffer);
    made.ready = true;
    if (prepared.changed.count == 0 and prepared.shaded.count == 0 and !sim.unlaid) return;
    // The last frame, on the same queue, is done reading them.
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = readers.merge(.{ .compute_shader = true }),
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = both,
    });
    const r: Recording = .{ .sim = sim, .vkd = vkd, .command_buffer = command_buffer, .textures = textures, .step = prepared.step };
    if (sim.unlaid) r.run(.lay, .{ .count = @intCast(sim.ground.?.sheets.len) }, groups_per_sheet * groups_per_sheet);
    sim.unlaid = false;
    timers.mark(vkd, command_buffer, "loose_ground", "lay");
    r.run(.stamp, prepared.stamped, groups_per_tile);
    timers.mark(vkd, command_buffer, "loose_ground", "press");
    if (prepared.sliding.count > 0) for (0..prepared.due) |_| {
        r.run(.slide, prepared.sliding, groups_per_tile);
        r.run(.keep, prepared.sliding, groups_per_tile);
    };
    timers.mark(vkd, command_buffer, "loose_ground", "slide");
    r.run(.ease, prepared.changed, groups_per_tile);
    r.run(.mark, prepared.changed, groups_per_tile);
    r.run(.publish, prepared.changed, groups_per_slot * groups_per_slot);
    timers.mark(vkd, command_buffer, "loose_ground", "publish");
    if (sim.state.shades) {
        const groups = groupsOver(LooseGroundImages.slotSide(made.images.shade_cells));
        r.run(.shadow, prepared.shaded, groups * groups);
        r.run(.markShaded, prepared.changed, groups_per_tile);
        r.run(.markShaded, prepared.shaded, groups_per_tile);
    }
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = readers,
        .dst_access_mask = .{ .shader_sampled_read = true, .shader_storage_read = true },
    });
    timers.mark(vkd, command_buffer, "loose_ground", "shadow");
}

/// What draws the ground.
const readers: vk.PipelineStageFlags2 = .{ .vertex_shader = true, .fragment_shader = true };
const both: vk.AccessFlags2 = .{ .shader_storage_read = true, .shader_storage_write = true, .shader_sampled_read = true };

/// Groups of threads, a block of cells each, per tile, and along each side of
/// a tile's place and of a sheet's; as in the shader.
const groups_per_tile = blocks_per_side * blocks_per_side;
const blocks_per_side = LooseGroundTiles.tile_cells / LooseGroundImages.block_cells;
const groups_per_slot = groupsOver(LooseGroundImages.slotSide(1));
const groups_per_sheet = 3;

fn groupsOver(side: u32) u32 {
    return std.math.divCeil(u32, side, LooseGroundImages.block_cells) catch unreachable; // not 0
}

const Recording = struct {
    sim: *const LooseGroundSim,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,
    step: vk.DeviceAddress,

    /// Runs `entry` over `jobs`, `groups` for each, and waits for it.
    fn run(r: Recording, entry: Entry, jobs: Jobs, groups: u32) void {
        if (jobs.count == 0) return;
        r.sim.programs.dispatchOver(r.vkd, r.command_buffer, entry, &.{ r.textures.set, r.sim.made.?.images.set }, &.{ .step = r.step, .jobs = jobs.address }, .{ jobs.count, groups });
        barrier.memory(r.vkd, r.command_buffer, .{
            .src_stage_mask = .{ .compute_shader = true },
            .src_access_mask = .{ .shader_storage_write = true },
            .dst_stage_mask = .{ .compute_shader = true },
            .dst_access_mask = both,
        });
    }
};

comptime {
    std.debug.assert(@sizeOf(GpuPress) == 88 and @sizeOf(LooseGroundTiles.Job) == 80 and @sizeOf(LooseGround.Sample) == 24);
    std.debug.assert(@sizeOf(GpuBed) == 64 and @offsetOf(Step, "samples") == 96 and @sizeOf(Step) == 184);
    std.debug.assert(@offsetOf(GpuGround, "fine_from") == 152 and @offsetOf(GpuGround, "laid") == 200 and @sizeOf(GpuSheet) == 32);
}

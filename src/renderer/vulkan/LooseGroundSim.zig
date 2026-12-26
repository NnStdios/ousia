//! Keeps loose ground on the GPU by `shaders/loose_ground_sim.slang`: what
//! was pressed into it, in a coarse level of cells for all of it and a fine
//! one that follows the camera, each working only on the tiles where
//! something happened, in steps all as long.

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
const LooseGroundTiles = @import("../LooseGroundTiles.zig");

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
/// Cells of the coarse level along a side of the bed's texels.
const bed_cells = 2;
/// The share of the way to its edge at which the fine level starts to fade out.
const fine_fades_from = 0.7;
/// How much deeper or shallower it has to lie before what was pressed is pressed in anew: a share of it, and m.
const depth_step_share = 0.02;
const depth_step: f32 = 0.002;
/// The same of what was laid on top, m.
const laid_step: f32 = 0.004;

/// The entry points of the shader.
const Entry = enum { lay, stamp, slide, keep, publish, shadow };

/// Must match `Press` in `shaders/loose_ground_sim.slang`.
const GpuPress = extern struct {
    at: [2]f32,
    along: [2]f32,
    half_width: f32,
    half_length: f32,
    share: f32,
    rim: f32,
    laid: f32,
    shape: u32,
    padding: [2]f32 = @splat(0),

    fn of(one: *const LooseGround.Press, corner: Vec3) GpuPress {
        return .{
            .at = .{ one.at[0] - corner.x, one.at[1] - corner.z },
            .along = .{ @sin(one.turn), @cos(one.turn) },
            .half_width = one.half_width,
            .half_length = one.half_length,
            .share = one.share,
            .rim = one.rim,
            .laid = one.laid,
            .shape = one.shape,
        };
    }
};

/// Must match `Step` in `shaders/loose_ground_sim.slang`.
const Step = extern struct {
    tiles: [2]i32,
    cell_size: f32,
    depth: f32,
    size: [2]f32,
    laid: f32,
    unevenness: f32,
    slide: f32,
    packed_slide: f32,
    bed: u32,
    padding: u32 = 0,
    cells: vk.DeviceAddress,
    next_cells: vk.DeviceAddress,
    presses: vk.DeviceAddress,
    press_indices: vk.DeviceAddress,
    shapes: vk.DeviceAddress,
    touched: vk.DeviceAddress,
};

const Constants = extern struct { step: vk.DeviceAddress, jobs: vk.DeviceAddress };

const Programs = ComputePrograms(Entry, Constants);

/// Must match `LooseLevel` in `shaders/loose_ground.slang`.
const GpuLevel = extern struct {
    per_meter: [2]f32,
    cell_size: f32,
    drawn: u32,
    even: u32,
    odd: u32,
    blocks: [2]u32,
    touched: vk.DeviceAddress,
};

/// Must match `LooseGround` in `shaders/loose_ground.slang`.
pub const GpuGround = extern struct {
    corner: [2]f32,
    size: [2]f32,
    floor: f32,
    depth: f32,
    fine_from: f32,
    fine_to: f32,
    coarse: GpuLevel,
    fine: GpuLevel,
    bed: u32,
    shades: u32,
    padding: [2]u32 = @splat(0),
    lightmap_u: [4]f32,
    lightmap_v: [4]f32,
    patches: vk.DeviceAddress,
};

/// A list of tiles as the GPU has it this frame.
const Jobs = struct { address: vk.DeviceAddress = 0, count: u32 = 0 };

const Level = struct {
    cell_size: f32,
    tiles: LooseGroundTiles,
    images: LooseGroundImages,
    /// Whether its images were ever used.
    ready: bool = false,
    /// What `record` does this frame.
    step: vk.DeviceAddress = 0,
    stamped: Jobs = .{},
    sliding: Jobs = .{},
    changed: Jobs = .{},

    fn deinit(level: *Level, context: *const Context, allocator: *GpuAllocator) void {
        level.tiles.deinit();
        level.images.deinit(context, allocator);
    }

    fn gpu(level: *const Level) GpuLevel {
        const side = level.tiles.tile_size;
        return .{
            .per_meter = .{ 1 / (side * @as(f32, @floatFromInt(level.tiles.count[0]))), 1 / (side * @as(f32, @floatFromInt(level.tiles.count[1]))) },
            .cell_size = level.cell_size,
            .drawn = level.images.descriptor(.drawn),
            .even = level.images.descriptor(.even),
            .odd = level.images.descriptor(.odd),
            .blocks = .{ level.tiles.count[0] * blocks_per_side, level.tiles.count[1] * blocks_per_side },
            .touched = level.images.touched.address,
        };
    }
};

/// What a ground takes on the GPU, made once it is shown.
const Made = struct {
    bed: PassImage,
    /// Whether the bed was laid, with the unevenness there is.
    laid: bool = false,
    bed_ready: bool = false,
    coarse: Level,
    fine: Level,

    /// For `Retired`.
    pub fn deinit(made: *Made, context: *const Context, allocator: *GpuAllocator) void {
        made.coarse.deinit(context, allocator);
        made.fine.deinit(context, allocator);
        made.bed.deinit(context, allocator);
    }

    fn markSlots(made: *const Made, used: *std.StaticBitSet(Textures.loose_ground_images_max)) void {
        used.set(made.bed.slot);
        for ([_]*const Level{ &made.coarse, &made.fine }) |level| for (&level.images.images) |*image| used.set(image.slot);
    }
};

const slots_per_ground = 1 + 2 * @typeInfo(LooseGroundImages.Slots).array.len;

gpa: std.mem.Allocator,
ground: ?LooseGround = null,
state: LooseGround.State = .{},
/// What the tiles were pressed into with.
stamped_depth: f32 = 0,
stamped_laid: f32 = 0,
presses: std.ArrayList(LooseGround.Press) = .empty,
/// Of `presses`, how many are in the cells.
pressed_count: usize = 0,
seconds: f32 = 0,
made: ?Made = null,
retired: Retired(Made) = .{},
/// `shapes_max` of them, one after the other; made with the first.
shapes: ?GpuBuffer = null,
layout: ?vk.DescriptorSetLayout = null,
/// On the heap, as `programs` keeps a slice of it.
set_layouts: ?*[2]vk.DescriptorSetLayout = null,
programs: Programs = .{ .spirv = &shaders.loose_ground_sim, .name = "loose ground" },
/// Whether `record` has anything to do this frame.
prepared: ?u32 = null,

pub fn init(gpa: std.mem.Allocator) LooseGroundSim {
    return .{ .gpa = gpa };
}

pub fn deinit(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    if (sim.made) |*made| made.deinit(context, allocator);
    sim.retired.deinit(sim.gpa, context, allocator);
    if (sim.shapes) |*shapes| shapes.deinit(context, allocator);
    sim.programs.deinit(&context.device);
    if (sim.layout) |layout| vkd.destroyDescriptorSetLayout(layout, null);
    if (sim.set_layouts) |layouts| sim.gpa.destroy(layouts);
    sim.presses.deinit(sim.gpa);
}

/// See `Renderer.setLooseGround`.
pub fn set(sim: *LooseGroundSim, ground: ?LooseGround, submitted: u64) (LooseGround.Error || std.mem.Allocator.Error)!void {
    if (ground) |*wanted| try wanted.validate();
    try sim.retired.reserve(sim.gpa, 1);
    if (sim.made) |made| sim.retired.add(made, submitted);
    sim.made = null;
    sim.ground = ground;
    sim.presses.clearRetainingCapacity();
    sim.pressed_count = 0;
}

/// See `Renderer.setLooseGroundShapes`.
pub fn setShapes(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, uploads: *BufferUploads, shapes: []const Shape) (GpuBuffer.Error || std.mem.Allocator.Error)!void {
    const size = @sizeOf(@typeInfo(@FieldType(Shape, "texels")).pointer.child);
    if (sim.shapes == null) sim.shapes = try .init(context, allocator, size * LooseGround.shapes_max, .device_local, "loose ground shapes");
    for (shapes[0..@min(shapes.len, LooseGround.shapes_max)], 0..) |shape, i| {
        try uploads.write(sim.shapes.?.handle, i * size, std.mem.sliceAsBytes(shape.texels));
    }
}

/// See `Renderer.pressLooseGround`.
pub fn press(sim: *LooseGroundSim, one: LooseGround.Press) std.mem.Allocator.Error!void {
    if (sim.ground == null or !one.isValid()) return;
    if (sim.presses.items.len == LooseGround.presses_max) {
        // What they left stays in the cells until those are made anew.
        const dropped = LooseGround.presses_max / 8;
        sim.presses.replaceRangeAssumeCapacity(0, dropped, &.{});
        sim.pressed_count -|= dropped;
    }
    try sim.presses.append(sim.gpa, one);
}

/// See `Renderer.smoothLooseGround`.
pub fn smooth(sim: *LooseGroundSim) void {
    sim.presses.clearRetainingCapacity();
    sim.pressed_count = 0;
    sim.restart();
}

/// See `Renderer.stepLooseGround`.
pub fn step(sim: *LooseGroundSim, seconds: f32, state: LooseGround.State) void {
    if (seconds > 0) sim.seconds += seconds;
    const old = sim.state;
    sim.state = state.clamped();
    const now = &sim.state;
    if (old.unevenness != now.unevenness) if (sim.made) |*made| {
        made.laid = false;
    };
    const same = old.unevenness == now.unevenness and old.slide_degrees == now.slide_degrees and old.packed_slide_degrees == now.packed_slide_degrees and
        old.settles == now.settles and old.fine == now.fine and old.shades == now.shades;
    if (!same) return sim.restart();
    const deeper = @abs(now.depth - sim.stamped_depth) > depth_step + depth_step_share * now.depth;
    if (!deeper and @abs(now.laid - sim.stamped_laid) <= laid_step) return;
    sim.stamped_depth = now.depth;
    sim.stamped_laid = now.laid;
    if (sim.made) |*made| for ([_]*Level{ &made.coarse, &made.fine }) |level| level.tiles.refresh();
}

fn restart(sim: *LooseGroundSim) void {
    sim.stamped_depth = sim.state.depth;
    sim.stamped_laid = sim.state.laid;
    if (sim.made) |*made| for ([_]*Level{ &made.coarse, &made.fine }) |level| level.tiles.restart();
}

/// Frees what no frame in flight uses any more, `submitted` frames in.
pub fn collect(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    sim.retired.collect(context, allocator, submitted);
}

/// Readies what the frame about to be recorded does to the ground, seen from
/// `eye`; null when it shows none. The first time it does, what that needs is
/// compiled in the background, and the ground waits for it.
pub fn prepare(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, builder: PipelineVariants.Builder, textures: *Textures, arena: *FrameArena, eye: ?Vec3) Error!void {
    sim.prepared = null;
    const from = eye orelse return;
    const ground = if (sim.ground) |*ground| ground else return;
    if (sim.state.depth <= 0 or sim.shapes == null) return;
    if (!try sim.readyPrograms(context, allocator, builder, textures)) return;
    if (sim.made == null) sim.made = try sim.make(context, allocator, textures, ground) orelse return;
    const made = &sim.made.?;
    const due: u32 = @intFromFloat(@min(sim.seconds / step_seconds + 1e-3, steps_max));
    const presses = try sim.writePresses(arena, ground);
    if (sim.state.fine) made.fine.tiles.moveTo(.{ from.x - ground.corner.x, from.z - ground.corner.z });
    // What was planned and not written would be lost.
    errdefer sim.restart();
    try sim.plan(arena, &made.coarse, ground, presses, due);
    if (sim.state.fine) try sim.plan(arena, &made.fine, ground, presses, due) else {
        made.fine.stamped = .{};
        made.fine.sliding = .{};
        made.fine.changed = .{};
    }
    sim.pressed_count = sim.presses.items.len;
    sim.prepared = due;
}

/// What scenes read, but for what `Draw` says; null when nothing is to be seen.
pub fn gpuGround(sim: *const LooseGroundSim) ?GpuGround {
    if (sim.prepared == null) return null;
    const made = &sim.made.?;
    const ground = &sim.ground.?;
    const edge = made.fine.tiles.tile_size * @as(f32, @floatFromInt(made.fine.tiles.count[0] / 2)) - ground.fine_cell_size;
    return .{
        .corner = .{ ground.corner.x, ground.corner.z },
        .size = ground.size,
        .floor = ground.corner.y,
        .depth = sim.state.depth,
        .fine_from = if (sim.state.fine) edge * fine_fades_from else 0,
        .fine_to = if (sim.state.fine) edge else 0,
        .coarse = made.coarse.gpu(),
        .fine = made.fine.gpu(),
        .bed = Textures.looseGroundDescriptor(made.bed.slot),
        .shades = @intFromBool(sim.state.shades),
        .lightmap_u = @splat(0),
        .lightmap_v = @splat(0),
        .patches = 0,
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
fn make(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, ground: *const LooseGround) Error!?Made {
    const slots = sim.freeSlots() orelse return null;
    const coarse_tile = ground.cell_size * LooseGroundTiles.tile_cells;
    var coarse_count: [2]u32 = undefined;
    for (&coarse_count, ground.size) |*count, size| count.* = @intFromFloat(@ceil(size / coarse_tile));
    const fine_half: u32 = @intFromFloat(@ceil(ground.fine_reach / (ground.fine_cell_size * LooseGroundTiles.tile_cells)));
    const fine_count: [2]u32 = @splat(2 * fine_half + 1);
    const bed_count = [2]u32{ coarse_count[0] * LooseGroundTiles.tile_cells / bed_cells, coarse_count[1] * LooseGroundTiles.tile_cells / bed_cells };
    var bed = try LooseGroundImages.createBed(context, allocator, textures, bed_count, slots[0]);
    errdefer bed.deinit(context, allocator);
    var coarse = try sim.makeLevel(context, allocator, textures, ground.cell_size, coarse_count, &bed, slots[1..4].*);
    errdefer coarse.deinit(context, allocator);
    const fine = try sim.makeLevel(context, allocator, textures, ground.fine_cell_size, fine_count, &bed, slots[4..7].*);
    return .{ .bed = bed, .coarse = coarse, .fine = fine };
}

fn makeLevel(sim: *LooseGroundSim, context: *const Context, allocator: *GpuAllocator, textures: *const Textures, cell_size: f32, count: [2]u32, bed: *const PassImage, slots: LooseGroundImages.Slots) Error!Level {
    var tiles: LooseGroundTiles = try .init(sim.gpa, cell_size, count);
    errdefer tiles.deinit();
    const cells = [2]u32{ count[0] * LooseGroundTiles.tile_cells, count[1] * LooseGroundTiles.tile_cells };
    return .{ .cell_size = cell_size, .tiles = tiles, .images = try .init(context, allocator, textures, sim.layout.?, cells, bed, slots) };
}

fn freeSlots(sim: *const LooseGroundSim) ?[slots_per_ground]u32 {
    var used: std.StaticBitSet(Textures.loose_ground_images_max) = .empty;
    for (sim.retired.list.items) |*entry| entry.resource.markSlots(&used);
    var free: [slots_per_ground]u32 = undefined;
    for (&free) |*slot| {
        const found = used.complement().findFirstSet() orelse return null;
        used.set(found);
        slot.* = @intCast(found);
    }
    return free;
}

/// All of them, as any may be pressed in anew; 0 while no tile needs one.
fn writePresses(sim: *const LooseGroundSim, arena: *FrameArena, ground: *const LooseGround) Error!vk.DeviceAddress {
    const count = sim.presses.items.len;
    if (count == 0) return 0;
    const piece = try arena.alloc(count * @sizeOf(GpuPress));
    const written: []GpuPress = @alignCast(std.mem.bytesAsSlice(GpuPress, piece.bytes));
    for (written, sim.presses.items) |*to, *one| to.* = .of(one, ground.corner);
    return piece.address;
}

fn plan(sim: *const LooseGroundSim, arena: *FrameArena, level: *Level, ground: *const LooseGround, presses: vk.DeviceAddress, due: u32) Error!void {
    const tiles = &level.tiles;
    try tiles.plan(sim.presses.items, sim.pressed_count, .{ ground.corner.x, ground.corner.z }, if (sim.state.settles) due else 0);
    level.stamped = try writeJobs(arena, tiles.stamped.items);
    level.sliding = try writeJobs(arena, tiles.sliding.items);
    level.changed = try writeJobs(arena, tiles.changed.items);
    const written: Step = .{
        .tiles = .{ @intCast(tiles.count[0]), @intCast(tiles.count[1]) },
        .cell_size = level.cell_size,
        .depth = sim.state.depth,
        .size = ground.size,
        .laid = sim.state.laid,
        .unevenness = sim.state.unevenness,
        .slide = @tan(std.math.degreesToRadians(sim.state.slide_degrees)),
        .packed_slide = @tan(std.math.degreesToRadians(sim.state.packed_slide_degrees)),
        .bed = Textures.looseGroundDescriptor(sim.made.?.bed.slot),
        .cells = level.images.cells.address,
        .next_cells = level.images.next_cells.address,
        .presses = presses,
        .press_indices = if (tiles.press_indices.items.len == 0) 0 else (try arena.write(std.mem.sliceAsBytes(tiles.press_indices.items))).address,
        .shapes = sim.shapes.?.address,
        .touched = level.images.touched.address,
    };
    level.step = (try arena.write(std.mem.asBytes(&written))).address;
}

fn writeJobs(arena: *FrameArena, jobs: []const LooseGroundTiles.Job) Error!Jobs {
    if (jobs.len == 0) return .{};
    return .{ .address = (try arena.write(std.mem.sliceAsBytes(jobs))).address, .count = @intCast(jobs.len) };
}

/// Records what `prepare` readied, before anything reads the ground.
pub fn record(sim: *LooseGroundSim, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, textures: *const Textures, timers: *GpuTimers) void {
    const due = sim.prepared orelse return;
    sim.seconds = if (sim.seconds >= steps_max * step_seconds) 0 else @max(sim.seconds - @as(f32, @floatFromInt(due)) * step_seconds, 0);
    const made = &sim.made.?;
    const levels = [_]*Level{ &made.coarse, &made.fine };
    var changes: u32 = 0;
    for (levels) |level| {
        changes += level.changed.count;
        if (level.ready) continue;
        level.ready = true;
        for (&level.images.images) |*image| LooseGroundImages.readyLayout(vkd, command_buffer, image);
    }
    if (!made.bed_ready) LooseGroundImages.readyLayout(vkd, command_buffer, &made.bed);
    made.bed_ready = true;
    if (changes == 0 and made.laid) return;
    // The last frame, on the same queue, is done reading them.
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = readers.merge(.{ .compute_shader = true }),
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = .{ .compute_shader = true },
        .dst_access_mask = both,
    });
    const r: Recording = .{ .sim = sim, .vkd = vkd, .command_buffer = command_buffer, .textures = textures };
    if (!made.laid) {
        r.lay(made);
        made.laid = true;
    }
    r.runAll(.stamp, &levels, .stamped);
    timers.mark(vkd, command_buffer, "loose_ground", "press");
    if (made.coarse.sliding.count + made.fine.sliding.count > 0) for (0..due) |_| {
        r.runAll(.slide, &levels, .sliding);
        r.runAll(.keep, &levels, .sliding);
    };
    timers.mark(vkd, command_buffer, "loose_ground", "slide");
    r.runAll(.publish, &levels, .changed);
    timers.mark(vkd, command_buffer, "loose_ground", "publish");
    if (sim.state.shades) r.runAll(.shadow, &levels, .changed);
    barrier.memory(vkd, command_buffer, .{
        .src_stage_mask = .{ .compute_shader = true },
        .src_access_mask = .{ .shader_storage_write = true },
        .dst_stage_mask = readers,
        .dst_access_mask = .{ .shader_sampled_read = true },
    });
    timers.mark(vkd, command_buffer, "loose_ground", "shadow");
}

/// What draws the ground.
const readers: vk.PipelineStageFlags2 = .{ .vertex_shader = true, .fragment_shader = true };
const both: vk.AccessFlags2 = .{ .shader_storage_read = true, .shader_storage_write = true, .shader_sampled_read = true };

/// Groups of threads per tile, a block of cells each; see `cellOfThread` in the shader.
const groups_per_tile = blocks_per_side * blocks_per_side;
const blocks_per_side = LooseGroundTiles.tile_cells / LooseGroundImages.block_cells;

const Recording = struct {
    sim: *const LooseGroundSim,
    vkd: vk.DeviceProxy,
    command_buffer: vk.CommandBuffer,
    textures: *const Textures,

    const List = enum { stamped, sliding, changed };

    /// Runs `entry` over that list of every level, and waits for it.
    fn runAll(r: Recording, entry: Entry, levels: []const *Level, list: List) void {
        for (levels) |level| {
            const jobs = switch (list) {
                .stamped => level.stamped,
                .sliding => level.sliding,
                .changed => level.changed,
            };
            if (jobs.count == 0) continue;
            r.sim.programs.dispatchOver(r.vkd, r.command_buffer, entry, &.{ r.textures.set, level.images.set }, &.{ .step = level.step, .jobs = jobs.address }, .{ jobs.count, groups_per_tile });
        }
        r.wait();
    }

    fn lay(r: Recording, made: *const Made) void {
        const count = made.coarse.tiles.count;
        const groups = LooseGroundTiles.tile_cells / bed_cells / 8;
        r.sim.programs.dispatchOver(r.vkd, r.command_buffer, .lay, &.{ r.textures.set, made.coarse.images.set }, &.{ .step = made.coarse.step, .jobs = 0 }, .{ count[0] * groups, count[1] * groups });
        r.wait();
    }

    fn wait(r: Recording) void {
        barrier.memory(r.vkd, r.command_buffer, .{
            .src_stage_mask = .{ .compute_shader = true },
            .src_access_mask = .{ .shader_storage_write = true },
            .dst_stage_mask = .{ .compute_shader = true },
            .dst_access_mask = both,
        });
    }
};

comptime {
    std.debug.assert(@sizeOf(GpuPress) == 48 and @sizeOf(LooseGroundTiles.Job) == 32);
    std.debug.assert(@offsetOf(Step, "cells") == 48 and @sizeOf(Step) == 96);
    std.debug.assert(@sizeOf(GpuLevel) == 40 and @offsetOf(GpuGround, "coarse") == 32 and @offsetOf(GpuGround, "bed") == 112);
    std.debug.assert(@offsetOf(GpuGround, "lightmap_u") == 128 and @offsetOf(GpuGround, "patches") == 160);
}

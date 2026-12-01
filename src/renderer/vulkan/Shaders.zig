//! The games' own shaders and the pipelines made of them.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const zpool = @import("zpool");
const FrameSync = @import("FrameSync.zig");
const FullscreenPass = @import("FullscreenPass.zig");
const Pipeline = @import("Pipeline.zig");
const PipelineVariants = @import("PipelineVariants.zig");
const PipelineWarmUp = @import("PipelineWarmUp.zig");
const QuadPass = @import("QuadPass.zig");
const Shader = @import("../Shader.zig");

const log = core.log;

/// Owns every shader; free with `deinit` once the GPU is idle. Main thread only.
pub const Shaders = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{TooManyShaders};

const Slot = struct {
    desc: Shader.Desc,
    pipelines: PipelineVariants = .{},
    /// Frames submitted when it was destroyed; set while it waits to be freed.
    destroyed_at: ?u64 = null,
};

/// Handles from this pool are exactly `Shader.Handle`.
const Slots = zpool.Pool(Shader.index_bits, Shader.generation_bits, Shader, Slot);

slots: Slots,
warned_unusable: bool = false,

pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Shaders {
    return .{ .slots = Slots.initMaxCapacity(gpa) catch return error.OutOfMemory };
}

/// Frees every shader, dying ones included.
pub fn deinit(shaders: *Shaders, builder: PipelineVariants.Builder) void {
    var live = shaders.slots.liveHandles();
    while (live.next()) |handle| shaders.slots.getColumnPtrAssumeLive(handle, .pipelines).free(builder);
    shaders.slots.deinit();
}

/// Creates a shader; see `Renderer.createShader`.
pub fn create(shaders: *Shaders, desc: Shader.Desc) Error!Shader {
    const handle = shaders.slots.add(.{ .desc = desc }) catch {
        log.err(.render, "cannot create shader {s}: all {d} shader slots are in use", .{ desc.name, Shader.max_count });
        return error.TooManyShaders;
    };
    return .{ .handle = handle };
}

/// Frees a shader; see `Renderer.destroyShader`.
pub fn destroy(shaders: *Shaders, shader: Shader, submitted: u64, warm_up: *PipelineWarmUp) void {
    if (shaders.liveKind(shader) == null) {
        log.warn(.render, "destroying shader {f}, which was already destroyed", .{shader.handle});
        return;
    }
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    log.debug(.render, "destroying shader {s}", .{desc.name});
    warm_up.forget(desc.spirv);
    shaders.slots.getColumnPtrAssumeLive(shader.handle, .destroyed_at).* = submitted;
}

/// Frees destroyed shaders no frame can still draw with. Call after waiting
/// for the fence of the frame about to record, `submitted` frames in.
pub fn collect(shaders: *Shaders, builder: PipelineVariants.Builder, submitted: u64) void {
    var live = shaders.slots.liveHandles();
    while (live.next()) |handle| {
        const destroyed_at = shaders.slots.getColumnAssumeLive(handle, .destroyed_at) orelse continue;
        if (!FrameSync.isRetired(destroyed_at, submitted)) continue;
        shaders.slots.getColumnPtrAssumeLive(handle, .pipelines).free(builder);
        shaders.slots.removeAssumeLive(handle);
    }
}

/// Adds every quad shader's pipeline for targets like `key` to `warm_up`.
pub fn warmUpQuads(shaders: *Shaders, builder: PipelineVariants.Builder, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    var live = shaders.slots.liveHandles();
    while (live.next()) |handle| try shaders.warmUp(builder, .{ .handle = handle }, .quad, key, warm_up);
}

/// Adds what `pipeline` would build to `warm_up`; nothing for a shader
/// destroyed or of another kind.
pub fn warmUp(shaders: *Shaders, builder: PipelineVariants.Builder, shader: Shader, kind: Shader.Kind, key: PipelineVariants.Key, warm_up: *PipelineWarmUp) std.mem.Allocator.Error!void {
    if (shaders.liveKind(shader) != kind) return;
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    try shaders.slots.getColumnPtrAssumeLive(shader.handle, .pipelines).warmUp(builder, key, pipelineDesc(desc), warm_up);
}

/// The pipeline drawing with `shader` into targets like `key`, built if it is
/// the first. Null (logged once) for one destroyed or of another kind.
pub fn pipeline(shaders: *Shaders, builder: PipelineVariants.Builder, shader: Shader, kind: Shader.Kind, key: PipelineVariants.Key) PipelineVariants.Error!?Pipeline {
    if (shaders.liveKind(shader) != kind) {
        if (!shaders.warned_unusable) log.warn(.render, "a {t} pass used shader {f}, which was destroyed or is of another kind; drawing without it (logged once)", .{ kind, shader.handle });
        shaders.warned_unusable = true;
        return null;
    }
    const desc = shaders.slots.getColumnAssumeLive(shader.handle, .desc);
    return try shaders.slots.getColumnPtrAssumeLive(shader.handle, .pipelines).get(builder, key, pipelineDesc(desc));
}

fn liveKind(shaders: *const Shaders, shader: Shader) ?Shader.Kind {
    const slot = shaders.slots.getColumnsIfLive(shader.handle) orelse return null;
    return if (slot.destroyed_at == null) slot.desc.kind else null;
}

fn pipelineDesc(desc: Shader.Desc) Pipeline.Desc {
    return switch (desc.kind) {
        .quad => QuadPass.pipelineDesc(desc),
        .fullscreen => FullscreenPass.pipelineDesc(desc),
    };
}

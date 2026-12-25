//! Every mesh on the GPU. A mesh is one device-local buffer holding its
//! vertices, which shaders read through the buffer's device address, then
//! its 32-bit indices, then any skin weights. Uploads are recorded into the next frame (`record`),
//! and a destroyed mesh is freed once no frame in flight can still draw it
//! (`collect`), so nothing here waits for the GPU.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const zpool = @import("zpool");
const slot_pool = @import("slot_pool.zig");
const Context = @import("Context.zig");
const GpuAllocator = @import("GpuAllocator.zig");
const FrameSync = @import("FrameSync.zig");
const BufferUploads = @import("BufferUploads.zig");
const Mesh = @import("../Mesh.zig");
const MeshBounds = @import("../MeshBounds.zig");

const log = core.log;

/// Owns every mesh and its upload queue; free with `deinit` once the GPU
/// is idle. Main thread only.
pub const Meshes = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{ MeshCreateFailed, TooManyMeshes } || BufferUploads.Error;

/// What a draw needs from a live mesh.
pub const Drawable = struct {
    buffer: vk.Buffer,
    /// Device address of the first vertex.
    vertices: vk.DeviceAddress,
    /// Device address of the skin weights, 0 for a mesh without them.
    skin: vk.DeviceAddress = 0,
    /// Byte offset of the first index in `buffer`.
    index_offset: u64,
    index_count: u32,
    vertex_count: u32,
};

/// Shaders read skin weights as whole vectors, so they start on a boundary of that size.
const skin_alignment = 16;

const Slot = struct {
    drawable: Drawable,
    bounds: MeshBounds,
    allocation: GpuAllocator.Allocation,
    /// Frames submitted when it was destroyed; set while it waits to be freed.
    destroyed_at: ?u64 = null,
};

/// Handles from this pool are exactly `Mesh.Handle`.
const Slots = zpool.Pool(Mesh.index_bits, Mesh.generation_bits, Mesh, Slot);

gpa: std.mem.Allocator,
slots: Slots,
uploads: BufferUploads,
/// Destroyed meshes not freed yet, so `collect` skips its scan when none are.
dying_count: u32 = 0,

/// An empty store; `gpa` owns the slots and the meshes' bounds.
pub fn init(gpa: std.mem.Allocator) Error!Meshes {
    const slots = slot_pool.init(Slots, gpa) catch return failed("reserving mesh slots", error.OutOfMemory);
    return .{ .gpa = gpa, .slots = slots, .uploads = .init(gpa) };
}

/// Destroys every mesh, dying ones included, and the upload queue. The GPU must be idle.
pub fn deinit(meshes: *Meshes, context: *const Context, allocator: *GpuAllocator) void {
    const vkd = context.device.api();
    var live = meshes.slots.liveHandles();
    while (live.next()) |handle| meshes.destroySlot(vkd, allocator, meshes.slots.getColumnsAssumeLive(handle));
    meshes.slots.deinit();
    meshes.uploads.deinit(context, allocator);
}

/// Creates a mesh from `desc` and queues its data for the next frame,
/// which may already draw it. Safe while frames are in flight.
pub fn create(meshes: *Meshes, context: *const Context, allocator: *GpuAllocator, desc: Mesh.Desc) Error!Mesh {
    try checkDesc(desc);
    const vertex_bytes = std.mem.sliceAsBytes(desc.vertices);
    const index_bytes = std.mem.sliceAsBytes(desc.indices);
    const skin_bytes = std.mem.sliceAsBytes(desc.skin);
    const skin_offset = std.mem.alignForward(u64, vertex_bytes.len + index_bytes.len, skin_alignment);
    const vkd = context.device.api();
    const buffer = vkd.createBuffer(&.{
        .size = skin_offset + skin_bytes.len,
        .usage = .{
            .storage_buffer = true,
            .index_buffer = true,
            .transfer_dst = true,
            .shader_device_address = true,
            .acceleration_structure_build_input_read_only_khr = context.gpu.ray_queries,
        },
        .sharing_mode = .exclusive,
    }, null) catch |err| return failed("creating a mesh buffer", err);
    errdefer vkd.destroyBuffer(buffer, null);
    const allocation = try allocator.alloc(vkd.getBufferMemoryRequirements(buffer), .device_local);
    errdefer allocator.free(allocation);
    vkd.bindBufferMemory(buffer, allocation.memory, allocation.offset) catch |err| return failed("binding mesh memory", err);

    try meshes.uploads.write(buffer, 0, vertex_bytes);
    errdefer meshes.uploads.cancel(buffer);
    try meshes.uploads.write(buffer, vertex_bytes.len, index_bytes);
    if (skin_bytes.len != 0) try meshes.uploads.write(buffer, skin_offset, skin_bytes);
    const address = vkd.getBufferDeviceAddress(&.{ .buffer = buffer });
    const bounds: MeshBounds = try .init(meshes.gpa, desc.vertices, desc.skin);
    errdefer bounds.free(meshes.gpa);
    const handle = meshes.slots.add(.{
        .drawable = .{
            .buffer = buffer,
            .vertices = address,
            .skin = if (skin_bytes.len != 0) address + skin_offset else 0,
            .index_offset = vertex_bytes.len,
            .index_count = @intCast(desc.indices.len),
            .vertex_count = @intCast(desc.vertices.len),
        },
        .bounds = bounds,
        .allocation = allocation,
    }) catch {
        log.err(.render, "cannot create mesh {s}: all {d} mesh slots are in use", .{ desc.name, Mesh.Handle.max_count });
        return error.TooManyMeshes;
    };
    log.debug(.render, "mesh {s}: {d} vertices, {d} triangles, slot {d}", .{ desc.name, desc.vertices.len, desc.indices.len / 3, handle.index() });
    return .{ .handle = handle };
}

/// Stops `mesh` being drawn at once and frees it once frames submitted so
/// far (`submitted`) are done with it. A stale handle is logged and ignored.
pub fn destroy(meshes: *Meshes, mesh: Mesh, submitted: u64) void {
    const slot = meshes.get(mesh) orelse {
        log.warn(.render, "destroying mesh {f}, which was already destroyed", .{mesh.handle});
        return;
    };
    meshes.uploads.cancel(slot.buffer);
    meshes.slots.getColumnPtrAssumeLive(mesh.handle, .destroyed_at).* = submitted;
    meshes.dying_count += 1;
}

/// Frees destroyed meshes no frame can still draw. Call after waiting for
/// the fence of the frame about to record, `submitted` frames in.
pub fn collect(meshes: *Meshes, context: *const Context, allocator: *GpuAllocator, submitted: u64) void {
    if (meshes.dying_count == 0) return;
    const vkd = context.device.api();
    var live = meshes.slots.liveHandles();
    while (live.next()) |handle| {
        const slot = meshes.slots.getColumnsAssumeLive(handle);
        const destroyed_at = slot.destroyed_at orelse continue;
        if (!FrameSync.isRetired(destroyed_at, submitted)) continue;
        meshes.destroySlot(vkd, allocator, slot);
        meshes.slots.removeAssumeLive(handle);
        meshes.dying_count -= 1;
    }
}

/// Records every queued upload into `command_buffer`, staged through frame
/// `frame_index`'s buffer; see `BufferUploads.record`.
pub fn record(meshes: *Meshes, context: *const Context, allocator: *GpuAllocator, command_buffer: vk.CommandBuffer, frame_index: usize) BufferUploads.Error!void {
    return meshes.uploads.record(context, allocator, command_buffer, frame_index);
}

/// What drawing `mesh` needs, or null for a handle that is destroyed.
pub fn get(meshes: *const Meshes, mesh: Mesh) ?Drawable {
    return liveDrawable(&meshes.slots, mesh);
}

/// What `mesh` takes up, valid until it is destroyed, or null for a handle that is.
pub fn boundsOf(meshes: *const Meshes, mesh: Mesh) ?MeshBounds {
    const slot = meshes.slots.getColumnsIfLive(mesh.handle) orelse return null;
    return if (slot.destroyed_at == null) slot.bounds else null;
}

fn liveDrawable(slots: *const Slots, mesh: Mesh) ?Drawable {
    const slot = slots.getColumnsIfLive(mesh.handle) orelse return null;
    return if (slot.destroyed_at == null) slot.drawable else null;
}

fn destroySlot(meshes: *const Meshes, vkd: vk.DeviceProxy, allocator: *GpuAllocator, slot: Slot) void {
    slot.bounds.free(meshes.gpa);
    vkd.destroyBuffer(slot.drawable.buffer, null);
    allocator.free(slot.allocation);
}

/// Checks that `desc` holds whole triangles whose indices name its
/// vertices, with skin weights for all of them or none.
fn checkDesc(desc: Mesh.Desc) Error!void {
    if (desc.vertices.len == 0 or desc.indices.len == 0 or desc.indices.len % 3 != 0 or desc.indices.len > std.math.maxInt(u32)) {
        log.err(.render, "mesh {s}: {d} vertices and {d} indices are not whole triangles", .{ desc.name, desc.vertices.len, desc.indices.len });
        return error.MeshCreateFailed;
    }
    if (desc.skin.len != 0 and desc.skin.len != desc.vertices.len) {
        log.err(.render, "mesh {s}: {d} skin weights for {d} vertices", .{ desc.name, desc.skin.len, desc.vertices.len });
        return error.MeshCreateFailed;
    }
    for (desc.indices) |index| {
        if (index >= desc.vertices.len) {
            log.err(.render, "mesh {s}: index {d} is past its {d} vertices", .{ desc.name, index, desc.vertices.len });
            return error.MeshCreateFailed;
        }
    }
}

fn failed(what: []const u8, err: anyerror) Error {
    log.err(.render, "{s} failed: {t}", .{ what, err });
    return if (err == error.OutOfMemory) error.OutOfMemory else error.MeshCreateFailed;
}

const testing = std.testing;

const test_slot: Slot = .{
    .drawable = .{ .buffer = .null, .vertices = 0, .index_offset = 0, .index_count = 3, .vertex_count = 3 },
    .bounds = .{ .box = .{ .min = .zero, .max = .zero } },
    .allocation = .{ .memory = .null, .offset = 0, .size = 0, .mapped = null, .block = null },
};

test "a mesh handle is rejected once destroyed and after its slot is reused" {
    var slots = try Slots.initCapacity(testing.allocator, 1);
    defer slots.deinit();
    const first: Mesh = .{ .handle = try slots.add(test_slot) };
    try testing.expect(liveDrawable(&slots, first) != null);

    slots.getColumnPtrAssumeLive(first.handle, .destroyed_at).* = 0;
    try testing.expectEqual(null, liveDrawable(&slots, first));
    slots.removeAssumeLive(first.handle);

    const second: Mesh = .{ .handle = try slots.add(test_slot) };
    try testing.expectEqual(first.handle.index(), second.handle.index());
    try testing.expectEqual(null, liveDrawable(&slots, first));
    try testing.expect(liveDrawable(&slots, second) != null);
}

test "checkDesc accepts whole triangles and rejects bad counts and indices" {
    const vertex: Mesh.Vertex = .{ .position = .zero, .color = Mesh.rgb(0), .normal = .{ .x = 0, .y = 1, .z = 0 } };
    const vertices = [_]Mesh.Vertex{ vertex, vertex, vertex };
    try checkDesc(.{ .vertices = &vertices, .indices = &.{ 0, 1, 2 }, .name = "ok" });
    try testing.expectError(error.MeshCreateFailed, checkDesc(.{ .vertices = &vertices, .indices = &.{ 0, 1 }, .name = "partial" }));
    try testing.expectError(error.MeshCreateFailed, checkDesc(.{ .vertices = &vertices, .indices = &.{}, .name = "empty" }));
    try testing.expectError(error.MeshCreateFailed, checkDesc(.{ .vertices = &vertices, .indices = &.{ 0, 1, 3 }, .name = "past" }));

    const weights: Mesh.SkinWeights = .{ .joints = @splat(0), .weights = .{ 65535, 0, 0, 0 } };
    try checkDesc(.{ .vertices = &vertices, .indices = &.{ 0, 1, 2 }, .skin = &.{ weights, weights, weights }, .name = "skinned" });
    try testing.expectError(error.MeshCreateFailed, checkDesc(.{ .vertices = &vertices, .indices = &.{ 0, 1, 2 }, .skin = &.{weights}, .name = "short skin" }));
}

//! How structures of triangles are sized and built, or refitted to vertices
//! that moved, for `BottomLevels` and `DeformedMeshes`.

const std = @import("std");
const vk = @import("vulkan");
const Context = @import("Context.zig");
const Mesh = @import("../Mesh.zig");

/// Owns the lists one build is described in, reused by the next; free with
/// `deinit`. Main thread only.
pub const TriangleBuilds = @This();

/// Indices of a mesh, which become a geometry of their own, so that a hit
/// says which it met.
pub const Range = struct {
    first_index: u32,
    index_count: u32,
    kind: Surface = .solid,

    pub const Surface = enum {
        /// Ends a ray.
        solid,
        /// Ends a ray but where its material cuts holes, which the ray's shader looks up.
        cut_out,
        /// Tints a ray, which goes on.
        glass,
    };

    pub fn eql(a: []const Range, b: []const Range) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

/// What a structure holds: whole triangles.
pub const Triangles = struct {
    /// Of `Mesh.Vertex`.
    vertices: vk.DeviceAddress,
    indices: vk.DeviceAddress,
    vertex_count: u32,
    ranges: []const Range,
};

/// What a structure is made for, the same for its size and every build.
pub const Kind = enum {
    /// Built once.
    still,
    /// Refitted whenever its vertices move.
    deforming,

    fn flags(kind: Kind) vk.BuildAccelerationStructureFlagsKHR {
        return .{ .prefer_fast_trace_khr = true, .allow_update_khr = kind == .deforming };
    }
};

pub const Mode = enum { build, refit };

gpa: std.mem.Allocator,
geometries: std.ArrayList(vk.AccelerationStructureGeometryKHR) = .empty,
spans: std.ArrayList(vk.AccelerationStructureBuildRangeInfoKHR) = .empty,
counts: std.ArrayList(u32) = .empty,

pub fn init(gpa: std.mem.Allocator) TriangleBuilds {
    return .{ .gpa = gpa };
}

pub fn deinit(builds: *TriangleBuilds) void {
    builds.geometries.deinit(builds.gpa);
    builds.spans.deinit(builds.gpa);
    builds.counts.deinit(builds.gpa);
}

/// The memory a structure of `triangles` takes, and that building and refitting it need.
pub fn sizes(builds: *TriangleBuilds, context: *const Context, triangles: Triangles, kind: Kind) std.mem.Allocator.Error!vk.AccelerationStructureBuildSizesInfoKHR {
    try builds.describe(triangles);
    var result: vk.AccelerationStructureBuildSizesInfoKHR = .{ .acceleration_structure_size = 0, .update_scratch_size = 0, .build_scratch_size = 0 };
    context.device.api().getAccelerationStructureBuildSizesKHR(.device_khr, &builds.info(kind, .build, .null, 0), builds.counts.items.ptr, &result);
    return result;
}

/// Records building `structure`, made for `kind`, from `triangles`, or
/// refitting it to them where they moved since, with the scratch memory at `scratch`.
pub fn record(builds: *TriangleBuilds, vkd: vk.DeviceProxy, command_buffer: vk.CommandBuffer, triangles: Triangles, kind: Kind, mode: Mode, structure: vk.AccelerationStructureKHR, scratch: vk.DeviceAddress) std.mem.Allocator.Error!void {
    try builds.describe(triangles);
    vkd.cmdBuildAccelerationStructuresKHR(command_buffer, &.{builds.info(kind, mode, structure, scratch)}, &.{builds.spans.items.ptr});
}

fn describe(builds: *TriangleBuilds, triangles: Triangles) std.mem.Allocator.Error!void {
    builds.geometries.clearRetainingCapacity();
    builds.spans.clearRetainingCapacity();
    builds.counts.clearRetainingCapacity();
    for (triangles.ranges) |range| {
        try builds.geometries.append(builds.gpa, .{
            .geometry_type = .triangles_khr,
            .geometry = .{ .triangles = .{
                .vertex_format = .r32g32b32_sfloat,
                .vertex_data = .{ .device_address = triangles.vertices },
                .vertex_stride = @sizeOf(Mesh.Vertex),
                .max_vertex = triangles.vertex_count - 1,
                .index_type = .uint32,
                .index_data = .{ .device_address = triangles.indices },
                .transform_data = .{ .device_address = 0 },
            } },
            .flags = switch (range.kind) {
                .solid => .{ .opaque_khr = true },
                .cut_out => .{},
                // Or a pane may tint a ray twice.
                .glass => .{ .no_duplicate_any_hit_invocation_khr = true },
            },
        });
        try builds.spans.append(builds.gpa, .{
            .primitive_count = range.index_count / 3,
            .primitive_offset = range.first_index * @sizeOf(u32),
            .first_vertex = 0,
            .transform_offset = 0,
        });
        try builds.counts.append(builds.gpa, range.index_count / 3);
    }
}

/// Of what `describe` was given last.
fn info(builds: *const TriangleBuilds, kind: Kind, mode: Mode, structure: vk.AccelerationStructureKHR, scratch: vk.DeviceAddress) vk.AccelerationStructureBuildGeometryInfoKHR {
    return .{
        .type = .bottom_level_khr,
        .flags = kind.flags(),
        .mode = switch (mode) {
            .build => .build_khr,
            .refit => .update_khr,
        },
        .src_acceleration_structure = switch (mode) {
            .build => .null,
            .refit => structure,
        },
        .dst_acceleration_structure = structure,
        .geometry_count = @intCast(builds.geometries.items.len),
        .p_geometries = builds.geometries.items.ptr,
        .scratch_data = .{ .device_address = scratch },
    };
}

comptime {
    std.debug.assert(@offsetOf(Mesh.Vertex, "position") == 0);
}

test "ranges are the same only in the same order" {
    const ranges = [_]Range{ .{ .first_index = 0, .index_count = 6 }, .{ .first_index = 6, .index_count = 3 } };
    try std.testing.expect(Range.eql(&ranges, &ranges));
    try std.testing.expect(!Range.eql(&ranges, ranges[0..1]));
    try std.testing.expect(!Range.eql(&ranges, &.{ ranges[1], ranges[0] }));
    try std.testing.expect(!Range.eql(ranges[0..1], &.{.{ .first_index = 0, .index_count = 6, .kind = .glass }}));
}

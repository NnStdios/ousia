//! The reflection probes one view draws: those whose cubemap is written and
//! whose box it can see, smallest box first, so a pixel takes the most
//! specific probe it is in and fills what is left from larger ones. A few
//! dozen at most are in view, so each pixel loops over all of them.

const std = @import("std");
const core = @import("core");
const DrawList = @import("../DrawList.zig");
const Frustum = @import("../Frustum.zig");
const Textures = @import("Textures.zig");

const Vec3 = core.math.Vec3;

/// Owns its array; free with `deinit`. Main thread only.
pub const ReflectionProbeList = @This();

/// The most probes one view draws; the smallest boxes are kept.
pub const probes_max = 32;

/// Must match `ReflectionProbe` in `shaders/scene.slang`.
pub const GpuProbe = extern struct {
    position: [3]f32,
    blend_distance: f32,
    box_min: [3]f32,
    /// Its slot in the cube array.
    cube: u32,
    box_max: [3]f32,
    /// Its last mip level, which the roughest surfaces read.
    last_level: f32,
    /// The luminance of the light at `position`, per direction as `DrawList.AmbientCube`.
    ambient: [6]f32,
    /// Moving things a reflection in its box could show; see `traced_things`.
    moving_count: u32 = 0,
    padding: u32 = 0,
    /// `DrawList.SkyResponse.lamps`.
    lamps: [6]f32 = @splat(1),
    padding2: [2]u32 = @splat(0),
    /// How each face answers the sky: `DrawList.SkyResponse.direction` in
    /// xyz, the luminance of its colour in w.
    sky: [6][4]f32 = @splat(@splat(0)),
};

gpa: std.mem.Allocator,
probes: std.ArrayList(GpuProbe) = .empty,
volumes: std.ArrayList(f32) = .empty,

pub fn init(gpa: std.mem.Allocator) ReflectionProbeList {
    return .{ .gpa = gpa };
}

pub fn deinit(list: *ReflectionProbeList) void {
    list.probes.deinit(list.gpa);
    list.volumes.deinit(list.gpa);
}

/// Replaces the list with the probes of `probes` that `frustum` sees and
/// that have a written cubemap in `textures`.
pub fn build(list: *ReflectionProbeList, probes: []const DrawList.ReflectionProbe, textures: *const Textures, frustum: Frustum) std.mem.Allocator.Error!void {
    list.probes.clearRetainingCapacity();
    list.volumes.clearRetainingCapacity();
    for (probes) |probe| {
        const cube = textures.cubeIndex(probe.cubemap) orelse continue;
        const levels = textures.levelCount(probe.cubemap) orelse continue;
        if (!frustum.intersects(.{ .min = probe.box_min, .max = probe.box_max })) continue;
        try list.add(gpuProbe(probe, cube, levels));
    }
}

/// Inserts `probe` in order of box size, dropping the largest past `probes_max`.
fn add(list: *ReflectionProbeList, probe: GpuProbe) std.mem.Allocator.Error!void {
    const size = volume(probe);
    var at: usize = list.volumes.items.len;
    while (at > 0 and list.volumes.items[at - 1] > size) at -= 1;
    if (at == probes_max) return;
    try list.probes.insert(list.gpa, at, probe);
    try list.volumes.insert(list.gpa, at, size);
    if (list.probes.items.len > probes_max) {
        _ = list.probes.pop();
        _ = list.volumes.pop();
    }
}

fn volume(probe: GpuProbe) f32 {
    return (probe.box_max[0] - probe.box_min[0]) * (probe.box_max[1] - probe.box_min[1]) * (probe.box_max[2] - probe.box_min[2]);
}

fn gpuProbe(probe: DrawList.ReflectionProbe, cube: u32, levels: u32) GpuProbe {
    var ambient: [6]f32 = undefined;
    for (&ambient, probe.ambient) |*a, rgb| a.* = luminance(rgb);
    var lamps: [6]f32 = undefined;
    for (&lamps, probe.sky) |*share, face| share.* = face.lamps;
    var sky: [6][4]f32 = undefined;
    for (&sky, probe.sky) |*s, face| s.* = .{ face.direction[0], face.direction[1], face.direction[2], luminance(face.color) };
    return .{
        .position = array(probe.position),
        .blend_distance = probe.blend_distance,
        .box_min = array(probe.box_min),
        .cube = cube,
        .box_max = array(probe.box_max),
        .last_level = @floatFromInt(levels - 1),
        .ambient = ambient,
        .lamps = lamps,
        .sky = sky,
    };
}

/// Rec. 709 luminance; must match `luminance` in `shaders/scene.slang`.
fn luminance(rgb: [3]f32) f32 {
    return 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
}

fn array(v: Vec3) [3]f32 {
    return .{ v.x, v.y, v.z };
}

comptime {
    std.debug.assert(@offsetOf(GpuProbe, "lamps") == 80 and @offsetOf(GpuProbe, "sky") == 112 and @sizeOf(GpuProbe) == 208);
}

const testing = std.testing;

fn testProbe(low: f32, high: f32) GpuProbe {
    return .{ .position = @splat(low), .blend_distance = 0, .box_min = @splat(low), .cube = 0, .box_max = @splat(high), .last_level = 0, .ambient = @splat(0) };
}

test "probes are kept smallest box first, and the largest dropped past the cap" {
    var list: ReflectionProbeList = .init(testing.allocator);
    defer list.deinit();
    try list.add(testProbe(0, 4));
    try list.add(testProbe(0, 1));
    try list.add(testProbe(0, 9));
    try list.add(testProbe(0, 2));
    try testing.expectEqual(4, list.probes.items.len);
    for ([_]f32{ 1, 2, 4, 9 }, list.probes.items) |high, probe| try testing.expectEqual(high, probe.box_max[0]);

    for (0..probes_max) |_| try list.add(testProbe(0, 3));
    try testing.expectEqual(probes_max, list.probes.items.len);
    try testing.expectEqual(3, list.probes.items[probes_max - 1].box_max[0]);
    try testing.expectEqual(1, list.probes.items[0].box_max[0]);
    try list.add(testProbe(0, 100));
    try testing.expectEqual(3, list.probes.items[probes_max - 1].box_max[0]);
}

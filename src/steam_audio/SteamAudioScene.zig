//! An `AcousticGeometry` as Steam Audio sees it: a static mesh for the world and an
//! instanced one per body. Our world is left-handed and its is right-handed,
//! so Z flips here and nowhere else, keeping normals right for reflections.

const std = @import("std");
const core = @import("core");
const phonon = @import("phonon");

const AcousticGeometry = core.AcousticGeometry;
const Vec3 = core.math.Vec3;
const Pose = core.math.Pose;

/// Must not move after `init`. `setBodyPose` and `commit` must not run during a simulation.
const SteamAudioScene = @This();

pub const Error = std.mem.Allocator.Error || error{SteamAudioFailed};

const Body = struct {
    scene: phonon.IPLScene = null,
    mesh: phonon.IPLStaticMesh = null,
    instance: phonon.IPLInstancedMesh = null,
    in_scene: bool = false,
};

gpa: std.mem.Allocator,
scene: phonon.IPLScene = null,
world: phonon.IPLStaticMesh = null,
bodies: []Body = &.{},

/// Builds and commits the scene; slow for a big map, so run it off the frame loop.
pub fn init(scene: *SteamAudioScene, gpa: std.mem.Allocator, context: phonon.IPLContext, geometry: *const AcousticGeometry) Error!void {
    scene.* = .{ .gpa = gpa };
    errdefer scene.deinit();
    var settings: phonon.IPLSceneSettings = .{ .type = phonon.IPL_SCENETYPE_DEFAULT };
    try check(phonon.iplSceneCreate(context, &settings, &scene.scene));
    if (geometry.world.triangles.len > 0) {
        scene.world = try createMesh(gpa, scene.scene, geometry.world, geometry);
        phonon.iplStaticMeshAdd(scene.world, scene.scene);
    }
    scene.bodies = try gpa.alloc(Body, geometry.bodies.len);
    @memset(scene.bodies, .{});
    for (scene.bodies, geometry.bodies, geometry.body_poses) |*body, mesh, pose| {
        if (mesh.triangles.len == 0) continue;
        try check(phonon.iplSceneCreate(context, &settings, &body.scene));
        body.mesh = try createMesh(gpa, body.scene, mesh, geometry);
        phonon.iplStaticMeshAdd(body.mesh, body.scene);
        phonon.iplSceneCommit(body.scene);
        var instance_settings: phonon.IPLInstancedMeshSettings = .{ .subScene = body.scene, .transform = transform(pose) };
        try check(phonon.iplInstancedMeshCreate(scene.scene, &instance_settings, &body.instance));
        phonon.iplInstancedMeshAdd(body.instance, scene.scene);
        body.in_scene = true;
    }
    phonon.iplSceneCommit(scene.scene);
}

pub fn deinit(scene: *SteamAudioScene) void {
    for (scene.bodies) |*body| {
        if (body.instance != null) phonon.iplInstancedMeshRelease(&body.instance);
        if (body.mesh != null) phonon.iplStaticMeshRelease(&body.mesh);
        if (body.scene != null) phonon.iplSceneRelease(&body.scene);
    }
    scene.gpa.free(scene.bodies);
    if (scene.world != null) phonon.iplStaticMeshRelease(&scene.world);
    if (scene.scene != null) phonon.iplSceneRelease(&scene.scene);
}

/// Moves body `index`, or takes it out of the world if `pose` is null. Takes
/// effect at `commit`; out-of-range indices are ignored.
pub fn setBodyPose(scene: *SteamAudioScene, index: usize, pose: ?Pose) void {
    if (index >= scene.bodies.len) return;
    const body = &scene.bodies[index];
    if (body.instance == null) return;
    if (pose) |placed| {
        phonon.iplInstancedMeshUpdateTransform(body.instance, scene.scene, transform(placed));
        if (!body.in_scene) phonon.iplInstancedMeshAdd(body.instance, scene.scene);
    } else if (body.in_scene) {
        phonon.iplInstancedMeshRemove(body.instance, scene.scene);
    }
    body.in_scene = pose != null;
}

pub fn commit(scene: *SteamAudioScene) void {
    phonon.iplSceneCommit(scene.scene);
}

/// A world position in Steam Audio's frame.
pub fn point(position: Vec3) phonon.IPLVector3 {
    return .{ .x = position.x, .y = position.y, .z = -position.z };
}

/// A position in Steam Audio's frame, in the world.
pub fn worldPoint(position: phonon.IPLVector3) Vec3 {
    return .{ .x = position.x, .y = position.y, .z = -position.z };
}

fn transform(pose: Pose) phonon.IPLMatrix4x4 {
    const right = point(pose.rotation.rotate(.{ .x = 1, .y = 0, .z = 0 }));
    const up = point(pose.rotation.rotate(.{ .x = 0, .y = 1, .z = 0 }));
    const back = point(pose.rotation.rotate(.{ .x = 0, .y = 0, .z = -1 }));
    const origin = point(pose.position);
    return .{ .elements = .{
        .{ right.x, up.x, back.x, origin.x },
        .{ right.y, up.y, back.y, origin.y },
        .{ right.z, up.z, back.z, origin.z },
        .{ 0, 0, 0, 1 },
    } };
}

fn createMesh(gpa: std.mem.Allocator, scene: phonon.IPLScene, mesh: AcousticGeometry.Mesh, geometry: *const AcousticGeometry) Error!phonon.IPLStaticMesh {
    const vertices = try gpa.alloc(phonon.IPLVector3, mesh.vertices.len);
    defer gpa.free(vertices);
    for (vertices, mesh.vertices) |*vertex, position| vertex.* = point(position);
    const triangles = try gpa.alloc(phonon.IPLTriangle, mesh.triangles.len);
    defer gpa.free(triangles);
    // Flipping Z mirrors, so swap two corners to keep faces facing out.
    for (triangles, mesh.triangles) |*triangle, corners| {
        triangle.* = .{ .indices = .{ @intCast(corners[0]), @intCast(corners[2]), @intCast(corners[1]) } };
    }
    const material_indices = try gpa.alloc(phonon.IPLint32, mesh.surfaces.len);
    defer gpa.free(material_indices);
    for (material_indices, mesh.surfaces) |*index, surface| index.* = @intCast(surface);
    const materials = try gpa.alloc(phonon.IPLMaterial, geometry.surfaces.len);
    defer gpa.free(materials);
    for (materials, geometry.surfaces) |*material, surface| material.* = phononMaterial(surface);
    var settings: phonon.IPLStaticMeshSettings = .{
        .numVertices = @intCast(vertices.len),
        .numTriangles = @intCast(triangles.len),
        .numMaterials = @intCast(materials.len),
        .vertices = vertices.ptr,
        .triangles = triangles.ptr,
        .materialIndices = material_indices.ptr,
        .materials = materials.ptr,
    };
    var static_mesh: phonon.IPLStaticMesh = null;
    try check(phonon.iplStaticMeshCreate(scene, &settings, &static_mesh));
    return static_mesh;
}

/// A ray through a closed wall counts three of its sides and takes the square
/// root, so `t` comes out as `t ^ 1.5`; undo that so a wall's value is what passes.
fn phononMaterial(surface: AcousticGeometry.Surface) phonon.IPLMaterial {
    var transmission = surface.acoustic.transmission;
    if (surface.closed) {
        for (&transmission) |*band| band.* = std.math.pow(f32, band.*, 2.0 / 3.0);
    }
    return .{ .absorption = surface.acoustic.absorption, .scattering = surface.acoustic.scattering, .transmission = transmission };
}

fn check(status: phonon.IPLerror) Error!void {
    if (status != phonon.IPL_STATUS_SUCCESS) return error.SteamAudioFailed;
}

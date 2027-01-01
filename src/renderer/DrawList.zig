//! Everything the game wants drawn in one frame, as plain data the renderer
//! reads during `Renderer.draw`: the 3D scene seen from `camera`, then 2D
//! quads over it. Reuse one list across frames with `reset`, so steady
//! frames allocate nothing.

const Haze = @import("Haze.zig");
const std = @import("std");
const math = @import("core").math;
const Aabb = math.Aabb;
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;
const LooseGround = @import("LooseGround.zig");
const Mesh = @import("Mesh.zig");
const Shader = @import("Shader.zig");
const Texture = @import("Texture.zig");
const scaling = @import("scaling.zig");

/// Owns its quad and mesh storage; free with `deinit`. One thread at a time.
pub const DrawList = @This();

/// An RGBA colour in linear space, each channel 0..1. Alpha blends straight
/// (not premultiplied) over what is already drawn.
pub const Color = [4]f32;

/// An axis-aligned rectangle, origin top-left, +Y down.
pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    /// The whole texture, in texture coordinates.
    pub const full_uv: Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
};

/// How far each corner is rounded, in content pixels. Radii larger than
/// half the rectangle's shorter side are reduced to it.
pub const CornerRadius = struct {
    top_left: f32 = 0,
    top_right: f32 = 0,
    bottom_right: f32 = 0,
    bottom_left: f32 = 0,
    /// The corners' curve: 2 is a circular arc, higher is squarer (about
    /// 4 is a squircle), lower bends inward toward a straight bevel at 1.
    /// Clamped to `power_min`..`power_max`.
    power: f32 = 2,

    pub const power_min = 1;
    pub const power_max = 10;

    /// Square corners.
    pub const square: CornerRadius = .{};

    /// Every corner rounded by `radius`.
    pub fn all(radius: f32) CornerRadius {
        return .{ .top_left = radius, .top_right = radius, .bottom_right = radius, .bottom_left = radius };
    }
};

/// The width of each side of an outline, in content pixels, measured
/// inward from the rectangle's edge.
pub const BorderWidth = struct {
    left: f32 = 0,
    right: f32 = 0,
    top: f32 = 0,
    bottom: f32 = 0,
};

/// A rectangle filled with part of a texture, tinted by `color`, with
/// optionally rounded corners, or only its outline.
pub const Quad = struct {
    /// In content pixels (`Renderer.contentSize`).
    rect: Rect,
    color: Color,
    /// Null draws solid `color`.
    texture: ?Texture = null,
    /// The part of `texture` to show, 0..1 from its top-left.
    uv: Rect = Rect.full_uv,
    /// Only pixels inside this content-pixel rectangle are drawn; null draws anywhere.
    clip: ?Rect = null,
    corner_radius: CornerRadius = .square,
    /// Null fills the whole shape; otherwise only this outline is drawn,
    /// following the rounded corners.
    border: ?BorderWidth = null,
    /// Turned about its centre, radians, from +X towards +Y (clockwise on screen).
    rotation: f32 = 0,
    blend: Blend = .alpha,
    filter: Filter = .linear,
    /// Draws with this instead of showing `texture` tinted by `color`.
    shader: ?Shader = null,
    /// For `shader`, with whatever meaning it gives them.
    params: [4]f32 = @splat(0),

    /// How a quad combines with what is under it.
    pub const Blend = enum {
        /// Over it by alpha.
        alpha,
        /// Adds light to it, scaled by alpha, for glows and flashes.
        additive,
    };

    /// How `texture` looks when drawn larger than it is.
    pub const Filter = enum {
        /// Smooth.
        linear,
        /// Sharp squares, for pixel art.
        nearest,
    };
};

/// An effect over the whole content and everything drawn before it, such
/// as the dim behind a menu. It is a step of its own in the 2D order, not a
/// quad, because covering the window with blended pixels is what costs
/// most: a dim is applied as what is under it is drawn, and an effect that
/// must read the finished frame has its place in the order to do that.
pub const Backdrop = struct {
    /// What the backdrop does; new kinds of effect are added here.
    pub const Effect = union(enum) {
        /// Takes away this fraction of the brightness, 0..1.
        dim: f32,
    };

    effect: Effect,
    /// Runs before this many of `quads`, after the ones ahead of it.
    first_quad: u32,
};

/// Where the 3D scene is seen from. The renderer adds the projection, with
/// the content's aspect ratio.
pub const Camera = struct {
    /// World to view space (+X right, +Y up, +Z forward); see `Mat4.lookTo`.
    view: Mat4,
    /// The full vertical field of view, in radians, between 0 and pi.
    fov_y: f32,
    /// Distance to the near plane, m; nothing closer is drawn. There is no far plane.
    near: f32 = 0.05,
};

/// The light around a point, as an ambient cube: per direction (+X, -X,
/// +Y, -Y, +Z, -Z), the light a white surface facing that way gives off,
/// linear RGB like a lightmap. A surface blends the three faces it faces.
pub const AmbientCube = [6][3]f32;

/// How a spot answers the sky, as a bake finds it: it gets `color` times
/// the sky's light from along `direction` (see `Renderer.setSky`), so it
/// follows the sky as it changes. Zero gets nothing from the sky.
pub const SkyResponse = struct {
    /// Linear RGB share of the sky the spot sees, bounces off coloured
    /// surfaces included: 1 for all of it.
    color: [3]f32 = @splat(0),
    /// The spot's mean direction to the sky it sees, weighted as its light
    /// is: unit length or shorter (shorter is more spread out).
    direction: [3]f32 = @splat(0),
    /// The share of the spot's baked light that is from lamps, which clouds in front of what else is in it do not dim.
    lamps: f32 = 1,
};

/// A `SkyResponse` per ambient cube direction, in `AmbientCube`'s order.
pub const SkyCube = [6]SkyResponse;

/// How a surface looks.
pub const Material = @import("Material.zig");
const Overlay = @import("Overlay.zig");

/// A box turned any way, as `Mesh.indexedOrientedBounds` fits one.
pub const OrientedBox = struct {
    center: Vec3,
    /// From `center` to the middle of a face, along each of its axes; zero along an axis it is flat on.
    half_axes: [3]Vec3,

    /// `box` as one, turned with the axes.
    pub fn ofAabb(box: Aabb) OrientedBox {
        const half = box.max.sub(box.min).scale(0.5);
        return .{
            .center = box.min.add(half),
            .half_axes = .{ .{ .x = half.x, .y = 0, .z = 0 }, .{ .x = 0, .y = half.y, .z = 0 }, .{ .x = 0, .y = 0, .z = half.z } },
        };
    }
};

/// A flat side of a closed convex piece, as `Mesh.indexedFlatSides` finds
/// them: its unit normal outward in x, y, z, and how far along it the side is.
pub const FlatSide = [4]f32;

/// Triangles of a mesh drawn with one material.
pub const Part = struct {
    /// The mesh's indices `first_index..first_index + index_count`, a whole
    /// number of triangles inside the mesh.
    first_index: u32,
    index_count: u32,
    /// Read when the list is drawn, so it must stay alive until then.
    material: *const Material = &.default,
    /// Mesh-space box holding the part's triangles, which transparent parts
    /// are sorted by; null sorts it by the mesh's origin.
    bounds: ?Aabb = null,
    /// The most of the part's front faces one line of sight crosses
    /// (`Mesh.indexedFrontLayers`): a transparent part is peeled into that
    /// many layers, 1 needing none, so it is drawn in order. 0 when not known
    /// peels as many as allowed, which is always right and costs more.
    front_layers: u8 = 0,
    /// The part's tightest box, turned with it, in the space of `bounds`:
    /// glass that only tints what is behind it measures how far a view
    /// crosses it with this, or with `bounds` when null.
    oriented_bounds: ?OrientedBox = null,
    /// Every side of the part when it is closed, convex, and has few
    /// (`Mesh.indexedFlatSides`), so that glass follows light inside it
    /// exactly; none has it go by what the screen shows. Read when the list is drawn.
    flat_sides: []const FlatSide = &.{},
};

/// Where a mesh sits in the 3D scene's depth.
pub const Layer = enum {
    /// Among everything else: hidden by whatever is nearer.
    scene,
    /// In the viewer's hands: in front of everything in `scene`, sprites
    /// included, so it never sinks into a wall. Held meshes hide each other
    /// by depth as usual.
    held,
};

/// One mesh to draw in the 3D scene.
pub const MeshDraw = struct {
    mesh: Mesh,
    /// Mesh space to world space: rotation, uniform scale, and translation.
    transform: Mat4 = .identity,
    /// The light where the mesh is (from the map's light probes); null
    /// lights it with the open sky, or a fixed sun and sky without one.
    ambient: ?AmbientCube = null,
    /// How the light where the mesh is answers the sky, added to `ambient`.
    sky: SkyCube = @splat(.{}),
    /// Must stay alive until the list is drawn; null draws the whole mesh
    /// with `Material.default`.
    parts: ?[]const Part = null,
    layer: Layer = .scene,
    /// Which of the list's `overlays` reach it.
    overlays: Overlay.Set = .empty,
    /// What its shaders and overlays read as `SurfaceInput.values`, such as how much snow is on
    /// it: it has no baked light, by whose place they could look that up as for the world.
    values: [4]f32 = @splat(0),
};

/// One skinned mesh to draw in the 3D scene.
pub const SkinnedDraw = struct {
    /// `draw.mesh` must have skin weights.
    draw: MeshDraw,
    /// Its joint matrices: `joints[first_joint..][0..joint_count]`.
    first_joint: u32,
    joint_count: u32,
};

/// A flat image in the 3D scene that always faces the camera, unlit. It
/// hides behind nearer geometry and never hides what is behind it.
pub const Sprite = struct {
    /// Its centre, world metres.
    position: Vec3,
    /// Width and height, m.
    size: [2]f32,
    /// Turned about the view direction, radians, counter-clockwise on screen.
    rotation: f32 = 0,
    /// Multiplies the texture; RGB may go over 1 for bright flashes.
    color: Color = .{ 1, 1, 1, 1 },
    /// Null draws solid `color`.
    texture: ?Texture = null,
    /// The part of `texture` to show, 0..1 from its top-left.
    uv: Rect = Rect.full_uv,
    blend: Blend = .alpha,

    /// How a sprite combines with what is behind it.
    pub const Blend = enum {
        /// Over it by alpha, for smoke.
        alpha,
        /// Adds light to it, for fire and flashes.
        additive,
    };
};

/// The static world: one mesh in world space, drawn in surfaces, each
/// with its own material, and skipped when outside the view.
pub const World = struct {
    mesh: Mesh,
    /// Must stay alive until the list is drawn.
    surfaces: []const Surface,
    /// A mesh in world space hiding moving things from surfaces that mirror
    /// them (`Renderer.setTracedReflections`) but not the map, such as the
    /// map's collision; null hides nothing, so they show through walls.
    blocker: ?Mesh = null,

    /// Triangles of `mesh` drawn with one material.
    pub const Surface = struct {
        /// The mesh's indices `first_index..first_index + index_count`, a
        /// whole number of triangles inside the mesh.
        first_index: u32,
        index_count: u32,
        /// World-space box holding every triangle; used for culling.
        bounds: Aabb,
        /// Read when the list is drawn, so it must stay alive until then.
        material: *const Material = &.default,
        /// As `Part.front_layers`.
        front_layers: u8 = 0,
        /// As `Part.oriented_bounds`.
        oriented_bounds: ?OrientedBox = null,
        /// As `Part.flat_sides`.
        flat_sides: []const FlatSide = &.{},
        /// The light reaching the surface (linear, HDR), sampled with the
        /// mesh's `lightmap_uv`; null lights it with the open sky, or a
        /// fixed sun and sky without one.
        lightmap: ?Texture = null,
        /// How the surface answers the sky, added to `lightmap`; null
        /// gets nothing from it.
        sky_lightmap: ?SkyLightmap = null,
        /// Which of the list's `overlays` reach it.
        overlays: Overlay.Set = .empty,
    };

    /// How each texel of a lightmap answers the sky, on the same lightmap UVs.
    pub const SkyLightmap = struct {
        /// `SkyResponse.color`, linear RGB.
        color: Texture,
        /// `SkyResponse.direction`, stored as 0.5 + 0.5 * xyz, linear.
        direction: Texture,
        /// What of the light in `Surface.lightmap` is from lamps, which clouds do not dim, likewise.
        lamps: Texture,
    };
};

/// A cubemap of the surroundings of `position`, which surfaces inside its
/// box reflect, projected onto the box's walls. Where boxes overlap, the
/// smaller one's reflection is in front; outside every box, surfaces reflect
/// their baked light as before.
pub const ReflectionProbe = struct {
    /// From `Renderer.createCubemap`, its level 0 the sharp surroundings and
    /// each later level blurred for rougher surfaces; skipped until a frame
    /// has kept its faces. Must stay alive until the list is drawn.
    cubemap: Texture,
    position: Vec3,
    /// World-space; `position` lies inside it.
    box_min: Vec3,
    box_max: Vec3,
    /// How far inside the box its reflection fades in, m.
    blend_distance: f32,
    /// The light at `position` as `MeshDraw.ambient` holds it, the light the
    /// cubemap was captured in. Reflections are scaled by a surface's own
    /// light over this, so a probe in a bright spot does not light dark corners.
    ambient: AmbientCube,
    /// How the light at `position` answers the sky, added to `ambient`.
    sky: SkyCube = @splat(.{}),
};

/// A light drawn live each frame, added to the baked light of everything
/// within `range`. Casts shadows as `Renderer.setLightShadows` says.
pub const Light = struct {
    position: Vec3,
    /// Linear RGB.
    color: [3]f32 = @splat(1),
    /// Radiant intensity, W/sr, as map lights: a white surface facing it
    /// 1 m away shows `color * intensity / pi`.
    intensity: f32,
    /// Distance at which it has faded to nothing, m; must be over 0.
    range: f32,
    /// How large what shines is, m, such as a ball of fire: its light fades out over the horizon of what
    /// it grazes. 0 is a point, which lights every bump that turns toward it.
    radius: f32 = 0,
    /// Null shines every way.
    spot: ?Spot = null,

    pub const Spot = struct {
        /// Unit length, the way it shines.
        direction: Vec3,
        /// Half-angles of the full-brightness and outer cones, radians.
        cone_inner: f32,
        cone_outer: f32,
    };
};

/// Part of a picture on a flat rectangle standing in the 3D scene, as a sign or a
/// screen; seen from its front only. It glows by itself, and on a surface up to
/// 5 cm behind it, the light on that surface is added. See `panels`.
pub const Panel = struct {
    /// What it shows of `PanelPicture`, in its pixels.
    part: Rect,
    /// Its middle, m.
    center: Vec3,
    /// From its middle to its right edge, as seen from its front.
    right: Vec3,
    /// From its middle to its top edge.
    up: Vec3,
    /// 1 hides what is behind it.
    opacity: f32 = 1,
};

/// The 2D `panels` show parts of.
pub const PanelPicture = struct {
    /// Its quads alone are drawn. Must stay alive until the panels' list is drawn.
    list: *const DrawList,
    /// Pixels its quads are laid out in; at most 16384 each way.
    size: scaling.Size,
};

gpa: std.mem.Allocator,
/// What games' shaders on 3D surfaces take the time from, seconds; they lose
/// precision after some hours. `reset` leaves it, and `App` moves on its own
/// list's; set any other's.
time_seconds: f64 = 0,
/// Null draws no 3D scene, and `world`, `meshes`, `skinned`, `sprites`, `particles`, and `lights` are ignored.
camera: ?Camera = null,
/// Drawn in the 3D scene with `meshes`; nothing when null.
world: ?World = null,
/// The 3D scene, depth-tested, so their order does not matter.
meshes: std.ArrayList(MeshDraw) = .empty,
/// The 3D scene's skinned meshes, depth-tested with `meshes`.
skinned: std.ArrayList(SkinnedDraw) = .empty,
/// The joint matrices of every entry of `skinned`.
joints: std.ArrayList(Mat4) = .empty,
/// The 3D scene's sprites, depth-tested after everything solid and drawn
/// far to near with transparent surfaces; the renderer orders them, so
/// their order here does not matter.
sprites: std.ArrayList(Sprite) = .empty,
/// Whether the 3D scene shows the particles played with
/// `Renderer.playParticles`, wherever they are.
particles: bool = false,
/// Whether the 3D scene shows the fogs of `Renderer.setGroundFogs`, where it
/// is drawn with its world and all its light.
ground_fog: bool = false,
/// Between the camera and what it sees in the 3D scene, where that is drawn with its world and all its light.
haze: ?Haze = null,
/// Shows the ground of `Renderer.setLooseGround`, where the 3D scene is drawn
/// with its world and all its light. Casts no shadows and shows in no reflection.
loose_ground: ?LooseGround.Draw = null,
/// Reflected by the world and meshes inside their boxes; see
/// `ReflectionProbe`. Must stay alive until the list is drawn; `reset` leaves it.
reflection_probes: []const ReflectionProbe = &.{},
/// What each of the game's overlays reads, in the order of
/// `ContentTools.addOverlays`; see `Renderer.setOverlays`. Must stay alive
/// until the list is drawn; `reset` leaves it.
overlays: []const Overlay = &.{},
/// Light the world and meshes; the renderer draws at most its cap of
/// them (see `Renderer.setDynamicLightsMax`), nearest the camera first.
lights: std.ArrayList(Light) = .empty,
/// Drawn in the 3D scene by `passes.standard`, later ones over earlier ones, hidden behind what is nearer.
/// They keep their picture's colours: no light, tone mapping, or glow. Glass and
/// other transparent things in front do not show over them.
panels: std.ArrayList(Panel) = .empty,
/// Null draws no `panels`.
panel_picture: ?PanelPicture = null,
/// The colour the window is cleared to before anything is drawn.
clear_color: Color = .{ 0, 0, 0, 1 },
/// Drawn in order over the 3D scene, later quads over earlier ones.
quads: std.ArrayList(Quad) = .empty,
/// In drawing order, each placed among `quads` by its `first_quad`; see `backdrop`.
backdrops: std.ArrayList(Backdrop) = .empty,
/// Given to every quad added from now on; see `setClip`.
clip: ?Rect = null,

/// An empty list cleared to black.
pub fn init(gpa: std.mem.Allocator) DrawList {
    return .{ .gpa = gpa };
}

/// Frees the quad, mesh, joint, sprite, light, and panel storage.
pub fn deinit(list: *DrawList) void {
    list.quads.deinit(list.gpa);
    list.backdrops.deinit(list.gpa);
    list.meshes.deinit(list.gpa);
    list.skinned.deinit(list.gpa);
    list.joints.deinit(list.gpa);
    list.sprites.deinit(list.gpa);
    list.lights.deinit(list.gpa);
    list.panels.deinit(list.gpa);
}

/// Empties the list for a new frame cleared to `clear_color`, with no
/// camera, world, particles, lights, or panels, keeping its memory.
pub fn reset(list: *DrawList, clear_color: Color) void {
    list.clear_color = clear_color;
    list.camera = null;
    list.world = null;
    list.clip = null;
    list.particles = false;
    list.ground_fog = false;
    list.haze = null;
    list.loose_ground = null;
    list.quads.clearRetainingCapacity();
    list.backdrops.clearRetainingCapacity();
    list.meshes.clearRetainingCapacity();
    list.skinned.clearRetainingCapacity();
    list.joints.clearRetainingCapacity();
    list.sprites.clearRetainingCapacity();
    list.lights.clearRetainingCapacity();
    list.panels.clearRetainingCapacity();
    list.panel_picture = null;
}

/// Adds `draw` to the 3D scene. Its mesh must stay alive until the list is
/// drawn; nothing shows without a `camera`.
pub fn drawMesh(list: *DrawList, draw: MeshDraw) std.mem.Allocator.Error!void {
    try list.meshes.append(list.gpa, draw);
}

/// Adds the skinned mesh of `draw` to the 3D scene like `drawMesh`, its
/// bind pose moved by `joints` (mesh space to posed mesh space, copied),
/// which must cover every joint its weights name.
pub fn drawSkinned(list: *DrawList, draw: MeshDraw, joints: []const Mat4) std.mem.Allocator.Error!void {
    const first_joint: u32 = @intCast(list.joints.items.len);
    try list.joints.appendSlice(list.gpa, joints);
    try list.skinned.append(list.gpa, .{
        .draw = draw,
        .first_joint = first_joint,
        .joint_count = @intCast(joints.len),
    });
}

/// Adds `sprite` to the 3D scene. Its texture must stay alive until the
/// list is drawn; nothing shows without a `camera`.
pub fn drawSprite(list: *DrawList, sprite: Sprite) std.mem.Allocator.Error!void {
    try list.sprites.append(list.gpa, sprite);
}

/// Adds `light` to the 3D scene; `light.range` must be over 0.
pub fn addLight(list: *DrawList, light: Light) std.mem.Allocator.Error!void {
    std.debug.assert(light.range > 0);
    try list.lights.append(list.gpa, light);
}

/// Clips every quad added after this call to `clip` (content pixels), or
/// stops clipping when null. Quads added before keep their own clip.
pub fn setClip(list: *DrawList, clip: ?Rect) void {
    list.clip = clip;
}

/// Applies `effect` over everything added so far, 3D scene included, and
/// under every quad added after.
pub fn backdrop(list: *DrawList, effect: Backdrop.Effect) std.mem.Allocator.Error!void {
    try list.backdrops.append(list.gpa, .{ .effect = effect, .first_quad = @intCast(list.quads.items.len) });
}

/// What the list's backdrops leave of the 3D scene's and the clear colour's
/// brightness, 0..1.
pub fn sceneBrightness(list: *const DrawList) f32 {
    var brightness: f32 = 1;
    for (list.backdrops.items) |item| switch (item.effect) {
        .dim => |strength| brightness *= 1 - strength,
    };
    return brightness;
}

/// `clear_color` under the list's backdrops.
pub fn dimmedClearColor(list: *const DrawList) Color {
    const brightness = list.sceneBrightness();
    const color = list.clear_color;
    return .{ color[0] * brightness, color[1] * brightness, color[2] * brightness, color[3] };
}

/// Adds `item` on top of everything added so far, clipped as `setClip` says
/// unless it has a clip of its own. Its texture and shader must stay alive
/// until the list is drawn.
pub fn addQuad(list: *DrawList, item: Quad) std.mem.Allocator.Error!void {
    var added = item;
    added.clip = item.clip orelse list.clip;
    try list.quads.append(list.gpa, added);
}

/// Adds a solid quad on top of everything added so far.
pub fn quad(list: *DrawList, rect: Rect, color: Color) std.mem.Allocator.Error!void {
    try list.quads.append(list.gpa, .{ .rect = rect, .color = color, .clip = list.clip });
}

/// Adds the `uv` part of `texture`, tinted by `color` (white shows it
/// as is), on top of everything added so far. `texture` must stay alive
/// until the list is drawn.
pub fn texturedQuad(list: *DrawList, rect: Rect, texture: Texture, uv: Rect, color: Color) std.mem.Allocator.Error!void {
    try list.quads.append(list.gpa, .{ .rect = rect, .color = color, .texture = texture, .uv = uv, .clip = list.clip });
}

/// Adds a solid quad with rounded corners, edges antialiased.
pub fn roundedQuad(list: *DrawList, rect: Rect, color: Color, radius: CornerRadius) std.mem.Allocator.Error!void {
    try list.quads.append(list.gpa, .{ .rect = rect, .color = color, .clip = list.clip, .corner_radius = radius });
}

/// Like `texturedQuad`, with the image's corners rounded.
pub fn roundedTexturedQuad(list: *DrawList, rect: Rect, texture: Texture, uv: Rect, color: Color, radius: CornerRadius) std.mem.Allocator.Error!void {
    try list.quads.append(list.gpa, .{ .rect = rect, .color = color, .texture = texture, .uv = uv, .clip = list.clip, .corner_radius = radius });
}

/// Adds the outline of `rect`, `width` thick on each side inside it,
/// following corners rounded by `radius`.
pub fn border(list: *DrawList, rect: Rect, color: Color, radius: CornerRadius, width: BorderWidth) std.mem.Allocator.Error!void {
    if (width.left <= 0 and width.right <= 0 and width.top <= 0 and width.bottom <= 0) return;
    try list.quads.append(list.gpa, .{ .rect = rect, .color = color, .clip = list.clip, .corner_radius = radius, .border = width });
}

//! Shows an app in a headset: its scene drawn once per eye, its UI on a panel
//! in front of the player, and one eye's view in the window.
//!
//! The headset comes first and the session last, so a game goes
//! `Headset.init`, `App.init` with `host`, `registerCvars`, `AppVr.init`,
//! `App.start`. Each
//! frame it calls `beginFrame` before `App.beginFrame`, `draw` before
//! `App.endFrame`, and `endFrame` after it. While `beginFrame` gives null the
//! game is played in its window as any other.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const vr = @import("vr");
const App = @import("app").App;

const log = core.log;
const DrawList = renderer.DrawList;
const EyeView = vr.EyeView;
const LensMask = vr.LensMask;
const Pictures = vr.Pictures;
const Pose = core.math.Pose;
const Session = vr.Session;
const Vec3 = core.math.Vec3;

/// Must not move after `init`. Main thread only.
pub const AppVr = @This();

pub const InitError = Session.Error || renderer.Renderer.DrawError;

/// What can end the game; a headset that stops is no error, only logged.
pub const DrawError = renderer.Frame.Error || renderer.Renderer.DrawError;

/// What to show this frame.
pub const View = struct {
    /// Where play space is in the world: its floor, and which way the player faced at the start.
    origin: Pose = .{},
    /// Nothing nearer is drawn, m.
    near: f32 = 0.05,
};

app: *App,
/// Null once the headset has stopped.
session: ?Session,
controllers: vr.Controllers,
/// Null when the headset cannot see hands.
hands: ?vr.Hands,
/// The GPU stopped, for which the headset's software waits for ever, also in
/// being let go: end the program without freeing anything more of it.
gpu_lost: bool = false,
/// The frame begun and not yet ended.
frame: ?Session.Frame = null,
/// An eye per layer; made for the first frame seen.
eye_pictures: ?Pictures = null,
/// The size the headset was wanted to show at when they were made.
eyes_made_for: EyeView.Size = .{ .width = 0, .height = 0 },
/// The cameras the last pictures of the eyes were drawn with.
cameras: [Session.eye_count]EyeView.Camera = undefined,
/// What the lenses never show of `eye_pictures`.
hidden: [Session.eye_count][]renderer.scaling.Rect = @splat(&.{}),
/// What `hidden` was worked out for.
hidden_for: ?struct { size: EyeView.Size, fovs: [Session.eye_count]EyeView.Fov, masks_changed: u32 } = null,
/// What the lenses show, but for changes too small to see, so that what is
/// worked out from it need not be again every frame.
fovs: ?[Session.eye_count]EyeView.Fov = null,
ui_pictures: ?Pictures = null,
/// Where the UI's panel stands in play space.
ui_pose: ?Pose = null,
/// The UI stays before the player's eyes wherever they look, as a HUD should,
/// in place of standing still where it was first shown, as a menu should.
ui_follows: bool = false,
/// For this much longer, s, it does so in any case, as who puts a headset on looks round at first.
ui_settles_seconds: f32 = ui_settle_seconds,
/// How much of the edges of sight is dark: 0 none, 1 all but the middle. More
/// while the player moves and their body does not makes fewer people sick, so
/// ease it in and out over a few frames. The UI stays whole.
narrowed: f32 = 0,
refresh_rate: i64 = 0,

/// Lets `headset` make what the renderer draws with, as it must to show it;
/// give this to `App.Config.vulkan_host`. It must not move while the app lives.
pub fn host(headset: *vr.Headset) renderer.VulkanHost {
    return .{ .ctx = headset, .createInstance = createInstance, .chooseGpu = chooseGpu, .createDevice = createDevice };
}

fn createInstance(ctx: *anyopaque, get_instance_proc_addr: *const anyopaque, create_info: *const anyopaque, instance: *usize) i32 {
    const headset: *vr.Headset = @ptrCast(@alignCast(ctx));
    return headset.createVulkanInstance(get_instance_proc_addr, create_info, instance);
}

fn chooseGpu(ctx: *anyopaque, instance: usize) ?usize {
    const headset: *vr.Headset = @ptrCast(@alignCast(ctx));
    return headset.vulkanGpu(instance) catch null; // logged
}

fn createDevice(ctx: *anyopaque, gpu: usize, create_info: *const anyopaque, device: *usize) i32 {
    const headset: *vr.Headset = @ptrCast(@alignCast(ctx));
    return headset.createVulkanDevice(gpu, create_info, device);
}

/// Starts showing `app`, made with `host(headset)` and with `registerCvars`
/// done. Call between `App.init` and `App.start`.
pub fn init(shown: *AppVr, app: *App, headset: *const vr.Headset) InitError!void {
    const handles = app.gfx.vulkanHandles();
    shown.* = .{
        .app = app,
        .session = try .init(headset, .{ .instance = handles.instance, .gpu = handles.gpu, .device = handles.device, .queue_family = handles.queue_family }),
        .controllers = undefined,
        .hands = null,
    };
    const session = &shown.session.?;
    errdefer session.deinit();
    shown.controllers = try .init(session);
    errdefer shown.controllers.deinit();
    shown.hands = try .init(session);
    app.content_size = ui_size;
}

/// Stops showing it. Call before `App.deinit`.
pub fn deinit(shown: *AppVr) void {
    shown.close();
}

/// Registers the VR cvars, which a game may do without a headset too, so that
/// their settings are kept.
pub fn registerCvars(cvars: *core.CvarRegistry) core.CvarRegistry.Error!void {
    _ = try cvars.register(.{
        .name = "vr_resolution_scale",
        .description = "Pixels drawn for the headset, across and down, as a share of what it asks for",
        .default = .{ .floating = 1 },
        .min = 0.3,
        .max = 2,
    });
    _ = try cvars.register(.{
        .name = "vr_lens_mask",
        .description = "Draw nothing where the headset's lenses never show it, which is faster",
        .default = .{ .boolean = true },
    });
    _ = try cvars.register(.{
        .name = "vr_coarse_shading",
        .description = "How much of what the headset shows is shaded in blocks of pixels, from the edges inward, which is much faster: 0 none, 1 where its lenses blur, 3 all but the middle",
        .default = .{ .integer = 1 },
        .min = 0,
        .max = coarse_levels.len,
    });
    _ = try cvars.register(.{
        .name = "vr_refresh_rate",
        .description = "Frames per second the headset should show; 0 leaves it to the headset",
        .default = .{ .integer = 0 },
        .min = 0,
        .max = 500,
    });
    _ = try cvars.register(.{
        .name = "vr_ui_distance",
        .description = "How far in front of the player the UI stands",
        .default = .{ .floating = 2 },
        .min = 0.5,
        .max = 10,
    });
    _ = try cvars.register(.{
        .name = "vr_ui_width",
        .description = "How wide the UI is",
        .default = .{ .floating = 2.4 },
        .min = 0.2,
        .max = 10,
    });
}

/// Waits until the headset wants the next frame, and reads where the head and
/// hands will be when it is seen. Null while it shows nothing, as when it is
/// not worn, and once it has stopped.
pub fn beginFrame(shown: *AppVr) renderer.Renderer.DrawError!?Session.Frame {
    const session = if (shown.session) |*session| session else return null;
    shown.begin(session) catch {
        log.warn(.vr, "the headset stopped working; playing on in the window", .{});
        shown.close();
        return null;
    };
    if (session.ended) {
        log.info(.vr, "the headset is done; playing on in the window", .{});
        shown.close();
        return null;
    }
    return shown.frame;
}

fn begin(shown: *AppVr, session: *Session) !void {
    shown.frame = try session.beginFrame();
    const frame = shown.frame orelse return;
    try shown.controllers.update(frame);
    if (shown.hands) |*hands| try hands.update(frame);
    shown.placeUi(frame);
    const wanted_rate = shown.app.cvars.integer("vr_refresh_rate");
    if (wanted_rate != shown.refresh_rate) {
        shown.refresh_rate = wanted_rate;
        session.requestRefreshRate(@floatFromInt(wanted_rate));
    }
}

fn placeUi(shown: *AppVr, frame: Session.Frame) void {
    if (!frame.visible) shown.ui_settles_seconds = ui_settle_seconds;
    if (frame.recentered) shown.recenterUi();
    const distance = shown.floating("vr_ui_distance");
    const before = shown.ui_pose orelse {
        shown.ui_pose = standInFront(frame.head, distance);
        return;
    };
    const settles = shown.ui_settles_seconds > 0;
    if (shown.ui_follows or settles) {
        const wanted = if (shown.ui_follows) facing(frame.head) else standInFront(frame.head, distance).rotation;
        shown.ui_pose = inFront(frame.head, wanted.slerp(before.rotation, @exp(-frame.period_seconds / ui_follow_seconds)), distance);
    } else shown.ui_pose = broughtAlong(before, frame.head.position, distance);
    if (frame.visible) shown.ui_settles_seconds -= frame.period_seconds;
}

/// The camera of the head in the world, for sound, the UI, and choosing what to draw.
pub fn headCamera(shown: *const AppVr, frame: Session.Frame, view: View) DrawList.Camera {
    _ = shown;
    const seen: EyeView = .init(frame.head, frame.eyes[0].fov);
    return cameraAt(frame.head, 2 * std.math.atan(seen.tan_half_height), view);
}

/// Adds the passes that show the app's draw list in the headset to its frame,
/// in place of `passes.standard`. Call between `App.beginUi` and
/// `App.endFrame`, with `frame` from `beginFrame`; the list's camera is left
/// alone, and each eye sees through its own.
pub fn draw(shown: *AppVr, frame: Session.Frame, view: View) DrawError!void {
    const app = shown.app;
    if (!frame.visible or shown.session == null) return renderer.passes.standard(&app.passes, &app.gfx, &app.draw_list);
    shown.addPasses(&shown.session.?, frame, view) catch |err| switch (err) {
        error.OpenXrFailed, error.Unsupported => {
            log.warn(.vr, "nothing can be drawn for the headset; playing on in the window", .{});
            app.passes.reset(app.config.clear_color);
            shown.close();
            return renderer.passes.standard(&app.passes, &app.gfx, &app.draw_list);
        },
        else => |fatal| return fatal,
    };
}

/// Shows what was drawn. Call after `App.endFrame`, whether there was a frame or not.
pub fn endFrame(shown: *AppVr) void {
    const frame = shown.frame orelse return;
    const session = if (shown.session) |*session| session else return;
    shown.frame = null;
    shown.end(session, frame) catch {
        log.warn(.vr, "the headset stopped working; playing on in the window", .{});
        shown.close();
    };
}

fn end(shown: *AppVr, session: *Session, frame: Session.Frame) !void {
    if (shown.eye_pictures) |*pictures| try pictures.giveBack();
    if (shown.ui_pictures) |*pictures| try pictures.giveBack();
    try session.endFrame(frame, .{
        .scene = if (shown.eye_pictures) |*pictures| .{ .pictures = pictures, .cameras = shown.cameras } else null,
        .panel = if (shown.ui_pictures) |*pictures| shown.uiPanel(pictures) else null,
    });
}

fn uiPanel(shown: *const AppVr, pictures: *const Pictures) Session.Panel {
    const width = shown.floating("vr_ui_width");
    const height = width * @as(f32, @floatFromInt(pictures.size.height)) / @as(f32, @floatFromInt(pictures.size.width));
    return .{ .pictures = pictures, .pose = shown.ui_pose orelse .{}, .width = width, .height = height };
}

fn close(shown: *AppVr) void {
    const session = if (shown.session) |*session| session else return;
    // Freeing anything of the headset would hang now, and the game ends at its next frame.
    shown.app.gfx.waitIdle() catch {
        shown.gpu_lost = true;
        shown.session = null;
        shown.frame = null;
        return;
    };
    if (shown.eye_pictures) |*pictures| pictures.deinit();
    if (shown.ui_pictures) |*pictures| pictures.deinit();
    shown.forgetHidden();
    if (shown.hands) |*hands| hands.deinit();
    shown.controllers.deinit();
    session.deinit();
    shown.eye_pictures = null;
    shown.ui_pictures = null;
    shown.hands = null;
    shown.session = null;
    shown.frame = null;
    shown.app.content_size = null;
}

fn addPasses(shown: *AppVr, session: *Session, frame: Session.Frame, view: View) (DrawError || Session.Error)!void {
    const app = shown.app;
    const gfx = &app.gfx;
    const passes = &app.passes;
    const list = &app.draw_list;

    const size = shown.eyeSize(session, frame);
    const pictures = try shown.readyPictures(session, &shown.eye_pictures, size, Session.eye_count);
    const image = try pictures.borrow();
    const pixels: renderer.scaling.Size = .{ .width = size.width, .height = size.height };
    const brightness = list.sceneBrightness();
    const masked = app.cvars.boolean("vr_lens_mask");
    const fovs = shown.steadyFovs(frame);
    if (masked) try shown.findHidden(session, fovs, size);
    var seen_in_window: renderer.Frame.Target = undefined;
    for (frame.eyes, &shown.cameras, 0..) |eye, *eye_camera, layer| {
        eye_camera.* = EyeView.init(eye.pose, eye.fov).cameraFor(size);
        const camera = cameraAt(eye_camera.pose, eye_camera.fovY(), view);
        const light = try passes.target(.{ .format = .hdr, .size = .{ .pixels = pixels }, .clear = list.clear_color });
        const depth = try passes.target(.{ .format = .depth, .size = .{ .pixels = pixels } });
        const picture = try passes.target(.{ .format = .color, .size = .{ .pixels = pixels } });
        const label = if (layer == 0) "left_eye" else "right_eye";
        try passes.scene(.{ .list = list, .color = light, .depth = depth, .camera = camera, .dim = false, .unseen = if (masked) shown.hidden[layer] else &.{}, .coarse = shown.coarseShading(fovs[layer], size), .label = label });
        try renderer.passes.toneMap(passes, gfx, .{
            .from = light,
            .into = picture,
            .glow = if (gfx.look.glows()) try renderer.passes.bloomSized(passes, gfx, light, pixels) else null,
            .glow_strength = gfx.look.bloom_strength,
            .curve = gfx.look.tone_mapping,
            .brightness = brightness,
        });
        try renderer.passes.panels(passes, gfx, .{ .list = list, .depth = depth, .into = picture, .brightness = brightness, .camera = camera, .size = pixels });
        if (shown.narrowed > 0) try renderer.passes.tunnel(passes, gfx, .{
            .into = picture,
            // Straight ahead of the head, so that both eyes darken at the same places.
            .middle = eye_camera.pose.rotation.conjugate().rotate(frame.head.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 })),
            .tangents = .{ eye_camera.tan_half_width, eye_camera.tan_half_height },
            .clear_degrees = std.math.lerp(clear_degrees_max, clear_degrees_min, @min(shown.narrowed, 1)),
        });
        try passes.show(.{ .from = picture, .into = .{ .handle = image, .layer = @intCast(layer), .size = pixels }, .label = "headset" });
        if (layer == 0) seen_in_window = picture;
    }
    try shown.addUi(session);

    const content = gfx.contentSize();
    var window: renderer.passes.CoverPass = .{ .from = seen_in_window, .from_size = pixels, .into = .screen, .into_size = content, .label = "window" };
    if (masked) window.zoom = zoomPast(shown.hidden[0], window);
    try renderer.passes.cover(passes, gfx, window);
    try passes.quads(.{ .list = list, .into = .screen });
}

fn steadyFovs(shown: *AppVr, frame: Session.Frame) [Session.eye_count]EyeView.Fov {
    const now = [_]EyeView.Fov{ frame.eyes[0].fov, frame.eyes[1].fov };
    if (shown.fovs) |known| {
        for (known, now) |was, is| {
            const change = @max(@abs(was.left - is.left), @abs(was.right - is.right), @abs(was.up - is.up), @abs(was.down - is.down));
            if (change > fov_slack) break;
        } else return known;
    }
    shown.fovs = now;
    return now;
}

/// Where a picture of `size` for a lens showing `fov` need not be shaded pixel by pixel.
fn coarseShading(shown: *const AppVr, fov: EyeView.Fov, size: EyeView.Size) ?renderer.CoarseShading {
    const level = shown.app.cvars.integer("vr_coarse_shading");
    if (level == 0) return null;
    const degrees = coarse_levels[@intCast(level - 1)];
    const camera = EyeView.init(.{}, fov).cameraFor(size);
    return .{
        // A lens is clearest straight ahead of its eye.
        .middle = camera.pose.rotation.conjugate().rotate(.{ .x = 0, .y = 0, .z = 1 }),
        .tangents = .{ camera.tan_half_width, camera.tan_half_height },
        .half_degrees = degrees[0],
        .quarter_degrees = degrees[1],
    };
}

/// Works out what the lenses hide of pictures of `size`, unless that is known already.
fn findHidden(shown: *AppVr, session: *const Session, fovs: [Session.eye_count]EyeView.Fov, size: EyeView.Size) (std.mem.Allocator.Error || Session.Error)!void {
    const gpa = shown.app.gpa;
    if (shown.hidden_for) |known| {
        if (std.meta.eql(known.size, size) and std.meta.eql(known.fovs, fovs) and known.masks_changed == session.masks_changed) return;
    }
    shown.forgetHidden();
    for (&shown.hidden, fovs, 0..) |*hidden, fov, i| {
        var mask = LensMask.init(gpa, session, @intCast(i)) catch |err| switch (err) {
            error.OpenXrFailed => continue, // logged, and only costs speed
            else => |fatal| return fatal,
        };
        defer mask.deinit();
        const rects = try mask.hiddenRects(gpa, .identity, fov, EyeView.init(.{}, fov).cameraFor(size), size);
        defer gpa.free(rects);
        hidden.* = try gpa.alloc(renderer.scaling.Rect, rects.len);
        for (hidden.*, rects) |*to, rect| to.* = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height };
    }
    shown.hidden_for = .{ .size = size, .fovs = fovs, .masks_changed = session.masks_changed };
}

/// How much closer the window has to look to show nothing of `hidden`.
fn zoomPast(hidden: []const renderer.scaling.Rect, window: renderer.passes.CoverPass) f32 {
    var closer = window;
    while (closer.zoom < window_zoom_max) : (closer.zoom += 0.02) {
        const seen = closer.seen();
        const half_width = seen[0] / 2 * @as(f32, @floatFromInt(window.from_size.width));
        const half_height = seen[1] / 2 * @as(f32, @floatFromInt(window.from_size.height));
        const x = @as(f32, @floatFromInt(window.from_size.width)) / 2;
        const y = @as(f32, @floatFromInt(window.from_size.height)) / 2;
        for (hidden) |rect| {
            const left: f32 = @floatFromInt(rect.x);
            const top: f32 = @floatFromInt(rect.y);
            const right = left + @as(f32, @floatFromInt(rect.width));
            const bottom = top + @as(f32, @floatFromInt(rect.height));
            if (right > x - half_width and left < x + half_width and bottom > y - half_height and top < y + half_height) break;
        } else break;
    }
    return closer.zoom;
}

const window_zoom_max = 1.6;
/// The least change of a lens's view that shows, radians: about a pixel.
const fov_slack = 0.001;
/// By level of `vr_coarse_shading`: how far from the middle blocks of 2x2 and
/// of 4x4 pixels begin. A Quest 2's lenses blur from about 30 degrees on.
const coarse_levels = [_][2]f32{ .{ 35, 50 }, .{ 28, 42 }, .{ 20, 32 } };
/// How far from the middle stays clear with `narrowed` just over 0, about
/// what a headset shows, and at 1.
const clear_degrees_max = 50;
const clear_degrees_min = 20;

fn forgetHidden(shown: *AppVr) void {
    for (&shown.hidden) |*hidden| {
        shown.app.gpa.free(hidden.*);
        hidden.* = &.{};
    }
    shown.hidden_for = null;
}

/// The app's 2D, on a panel that stays where it was first shown.
fn addUi(shown: *AppVr, session: *Session) (DrawError || Session.Error)!void {
    const passes = &shown.app.passes;
    const content = shown.app.gfx.contentSize();
    // A minimised window has no size, and the UI none either.
    if (content.width < ui_size_min or content.height < ui_size_min) return;
    const pictures = try shown.readyPictures(session, &shown.ui_pictures, .{ .width = content.width, .height = content.height }, 1);
    const picture = try passes.target(.{ .format = .color, .size = .{ .pixels = content } });
    try passes.quads(.{ .list = &shown.app.draw_list, .into = picture, .label = "headset_ui" });
    try passes.show(.{ .from = picture, .into = .{ .handle = try pictures.borrow(), .size = content }, .label = "headset_ui" });
}

/// Puts the UI's panel in front of the player anew at the next frame, as after they turned round.
pub fn recenterUi(shown: *AppVr) void {
    shown.ui_pose = null;
}

/// The content pixel of the UI's panel that `aim`, in play space, points at
/// along its +Z; null beside the panel and from behind it. For `UiInput.pointer`.
pub fn uiPointer(shown: *const AppVr, aim: Pose) ?[2]f32 {
    const pictures = if (shown.ui_pictures) |*pictures| pictures else return null;
    const panel = shown.uiPanel(pictures);
    const at = meets(panel, aim) orelse return null;
    return .{ at[0] * @as(f32, @floatFromInt(pictures.size.width)), at[1] * @as(f32, @floatFromInt(pictures.size.height)) };
}

/// Where `aim` meets `panel`, 0 to 1 from its left and top.
fn meets(panel: Session.Panel, aim: Pose) ?[2]f32 {
    const from = panel.pose.unapply(aim.position);
    const along = panel.pose.rotation.conjugate().rotate(aim.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 }));
    if (from.z >= 0 or along.z < 1e-4) return null;
    const point = from.add(along.scale(-from.z / along.z));
    const at: [2]f32 = .{ 0.5 + point.x / panel.width, 0.5 - point.y / panel.height };
    return if (@min(at[0], at[1]) >= 0 and @max(at[0], at[1]) <= 1) at else null;
}

/// Pixels of the UI, whatever the window: about as sharp as a Quest 2 shows at the default distance and width.
const ui_size: renderer.scaling.Size = .{ .width = 1280, .height = 960 };

/// How long the UI takes to come most of the way after the head.
const ui_follow_seconds = 0.12;

/// How long after the headset was put on the UI still comes along.
const ui_settle_seconds = 2;

/// How far the head may go from where it was in front of the UI before that comes along, m.
const ui_apart_max = 0.25;

/// Smaller windows show no UI in the headset, pixels.
const ui_size_min = 16;

/// `place` holding pictures of `size`, made anew when it held others.
fn readyPictures(shown: *AppVr, session: *Session, place: *?Pictures, size: EyeView.Size, layers: u32) (DrawError || Session.Error)!*Pictures {
    if (place.*) |*pictures| {
        if (std.meta.eql(pictures.size, size)) return pictures;
        // Rare, so waiting for the frames still using them costs nothing that matters.
        try shown.app.gfx.waitIdle();
        pictures.deinit();
        place.* = null;
    }
    place.* = try session.createPictures(size, layers);
    return &place.*.?;
}

/// As large as both eyes need, which share one set of images.
fn eyeSize(shown: *AppVr, session: *const Session, frame: Session.Frame) EyeView.Size {
    const scale = shown.floating("vr_resolution_scale");
    const wanted: EyeView.Size = .{ .width = scaled(session.wanted_size.width, scale), .height = scaled(session.wanted_size.height, scale) };
    // Tracking moves the lenses' views by less than this shows, and new images are costly.
    if (shown.eye_pictures) |*pictures| if (std.meta.eql(shown.eyes_made_for, wanted)) return pictures.size;
    var size: EyeView.Size = .{ .width = 0, .height = 0 };
    for (frame.eyes) |eye| {
        const own = EyeView.init(eye.pose, eye.fov).pictureSize(eye.fov, wanted, session.max_size);
        size = .{ .width = @max(size.width, own.width), .height = @max(size.height, own.height) };
    }
    shown.eyes_made_for = wanted;
    return size;
}

fn scaled(pixels: u32, scale: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(pixels)) * scale))));
}

fn floating(shown: *const AppVr, name: []const u8) f32 {
    return @floatCast(shown.app.cvars.get(name).?.value.floating);
}

/// The camera at `pose` in play space, seen from the world.
fn cameraAt(pose: Pose, fov_y: f32, view: View) DrawList.Camera {
    const turn = pose.rotation.mul(view.origin.rotation);
    return .{
        .view = .lookTo(view.origin.apply(pose.position), turn.rotate(.{ .x = 0, .y = 0, .z = 1 }), turn.rotate(.{ .x = 0, .y = 1, .z = 0 })),
        .fov_y = fov_y,
        .near = view.near,
    };
}

/// Upright, at the height of the eyes, `distance` ahead of where `head` looks, and turned away from it.
fn standInFront(head: Pose, distance: f32) Pose {
    const ahead = head.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 });
    // Looking straight up or down gives no way ahead, so any will do.
    const yaw = if (@abs(ahead.x) + @abs(ahead.z) < 1e-3) 0 else std.math.atan2(ahead.x, ahead.z);
    return inFront(head, .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, yaw), distance);
}

/// `panel`, which stood `distance` in front of a head, moved with `head` as far as that went too far away, but not turned.
fn broughtAlong(panel: Pose, head: Vec3, distance: f32) Pose {
    const stood = panel.position.sub(panel.rotation.rotate(.{ .x = 0, .y = 0, .z = distance }));
    const away = head.sub(stood);
    const apart = away.length();
    if (apart <= ui_apart_max) return panel;
    return .{ .position = panel.position.add(away.scale((apart - ui_apart_max) / apart)), .rotation = panel.rotation };
}

/// `distance` from `head` the way `facing_away` turns +Z.
fn inFront(head: Pose, facing_away: core.math.Quat, distance: f32) Pose {
    return .{ .position = head.position.add(facing_away.rotate(.{ .x = 0, .y = 0, .z = distance })), .rotation = facing_away };
}

/// Where `head` looks, without its tilt to a side.
fn facing(head: Pose) core.math.Quat {
    const ahead = head.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 });
    const yaw = std.math.atan2(ahead.x, ahead.z);
    const pitch = std.math.asin(std.math.clamp(ahead.y, -1, 1));
    return core.math.Quat.fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, -pitch).mul(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, yaw)).normalized();
}

const testing = std.testing;

fn expectNear(expected: Vec3, actual: Vec3) !void {
    try testing.expectApproxEqAbs(expected.x, actual.x, 1e-5);
    try testing.expectApproxEqAbs(expected.y, actual.y, 1e-5);
    try testing.expectApproxEqAbs(expected.z, actual.z, 1e-5);
}

test "the UI stands level before the player, whatever way they look" {
    const up_right = core.math.Quat.fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, -0.5).mul(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, std.math.pi / 2.0));
    const pose = standInFront(.{ .position = .{ .x = 1, .y = 1.7, .z = 0 }, .rotation = up_right }, 2);
    try expectNear(.{ .x = 3, .y = 1.7, .z = 0 }, pose.position);
    try expectNear(.{ .x = 1, .y = 0, .z = 0 }, pose.rotation.rotate(.{ .x = 0, .y = 0, .z = 1 }));
}

test "the UI comes along with who walks off, and stays while they only lean" {
    const head: Pose = .{ .position = .{ .x = 1, .y = 1.7, .z = 0 }, .rotation = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, std.math.pi / 2.0) };
    const panel = standInFront(head, 2);
    try testing.expectEqual(panel, broughtAlong(panel, .{ .x = 1.1, .y = 1.6, .z = 0.1 }, 2));
    const along = broughtAlong(panel, .{ .x = 1, .y = 1.7, .z = -1 }, 2);
    try expectNear(.{ .x = 3, .y = 1.7, .z = -1 + ui_apart_max }, along.position);
    try testing.expectEqual(panel.rotation, along.rotation);
}

test "a UI that follows is where the head looks, and not tilted with it" {
    const tilted = core.math.Quat.fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, 0.4).mul(.fromAxisAngle(.{ .x = 1, .y = 0, .z = 0 }, -0.5)).mul(.fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, 2));
    const turned = facing(.{ .rotation = tilted });
    try expectNear(tilted.rotate(.{ .x = 0, .y = 0, .z = 1 }), turned.rotate(.{ .x = 0, .y = 0, .z = 1 }));
    try testing.expectApproxEqAbs(0, turned.rotate(.{ .x = 1, .y = 0, .z = 0 }).y, 1e-5);
}

test "a controller points at the pixel of the UI it is held toward, and at none beside or behind it" {
    const panel: Session.Panel = .{
        .pictures = undefined, // not looked at
        .pose = standInFront(.{ .position = .{ .x = 0, .y = 1.5, .z = 0 }, .rotation = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, std.math.pi / 2.0) }, 2),
        .width = 2,
        .height = 1,
    };
    // Looking along +X the panel's right is at -Z, and 0.25 m up is a quarter of its height over its middle.
    const aim: Pose = .{ .position = .{ .x = 0.5, .y = 1.75, .z = -0.5 }, .rotation = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, std.math.pi / 2.0) };
    const at = meets(panel, aim).?;
    try testing.expectApproxEqAbs(0.75, at[0], 1e-5);
    try testing.expectApproxEqAbs(0.25, at[1], 1e-5);
    try testing.expectEqual(null, meets(panel, .{ .position = .{ .x = 0.5, .y = 1.5, .z = 1.2 }, .rotation = aim.rotation }));
    try testing.expectEqual(null, meets(panel, .{ .position = .{ .x = 3, .y = 1.5, .z = 0 }, .rotation = aim.rotation }));
    try testing.expectEqual(null, meets(panel, .{ .position = aim.position }));
}

test "each pixel of an eye's picture shows what the headset takes it to" {
    const size: EyeView.Size = .{ .width = 1800, .height = 1900 };
    const eye: Pose = .{ .position = .{ .x = 0.3, .y = 1.6, .z = -0.2 }, .rotation = core.math.Quat.fromAxisAngle(.{ .x = 0.4, .y = 1, .z = -0.2 }, 0.7).normalized() };
    const seen = EyeView.init(eye, .{ .left = -0.907, .right = 0.733, .up = 0.768, .down = -0.873 }).cameraFor(size);
    const camera = cameraAt(seen.pose, seen.fovY(), .{});
    const aspect = @as(f32, @floatFromInt(size.width)) / @as(f32, @floatFromInt(size.height));
    const projection: core.math.Mat4 = .perspective(camera.fov_y, aspect, camera.near);
    // The headset is told the pose and how far it sees; the renderer draws by its own matrices.
    for ([_][2]f32{ .{ -1, -1 }, .{ 0.25, 0.75 }, .{ 1, 0 } }) |at| {
        const ray = seen.pose.rotation.rotate(.{ .x = at[0] * seen.tan_half_width, .y = at[1] * seen.tan_half_height, .z = 1 });
        const drawn = camera.view.mul(projection).transformPoint4(eye.position.add(ray.scale(3)));
        try testing.expectApproxEqAbs(at[0], drawn[0] / drawn[3], 1e-4);
        try testing.expectApproxEqAbs(at[1], drawn[1] / drawn[3], 1e-4);
    }
}

test "the window looks past what the lens hides, no closer than it must" {
    const window: renderer.passes.CoverPass = .{ .from = .screen, .from_size = .{ .width = 1000, .height = 1000 }, .into = .screen, .into_size = .{ .width = 640, .height = 480 } };
    try testing.expectEqual(1, zoomPast(&.{}, window));
    // 640x480 shows the middle 750 rows, so a corner this small is not seen in it.
    try testing.expectEqual(1, zoomPast(&.{.{ .x = 0, .y = 0, .width = 100, .height = 100 }}, window));
    const zoom = zoomPast(&.{.{ .x = 0, .y = 0, .width = 100, .height = 1000 }}, window);
    try testing.expect(zoom >= 1.25 - 1e-4 and zoom < 1.28);
}

test "an eye is where play space was put in the world, turned with it" {
    const origin: Pose = .{ .position = .{ .x = 10, .y = 0, .z = 5 }, .rotation = .fromAxisAngle(.{ .x = 0, .y = 1, .z = 0 }, std.math.pi / 2.0) };
    const camera = cameraAt(.{ .position = .{ .x = 0, .y = 1.7, .z = 1 } }, 1, .{ .origin = origin });
    // A metre ahead in play space is a metre along +X, which is where it looks.
    try expectNear(.zero, camera.view.transformPoint(.{ .x = 11, .y = 1.7, .z = 5 }));
    try expectNear(.{ .x = 0, .y = 0, .z = 3 }, camera.view.transformPoint(.{ .x = 14, .y = 1.7, .z = 5 }));
}

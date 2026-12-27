//! Showing pictures in a headset: when each frame is due, where the eyes will
//! be then, and what is shown. The runtime decides when a game may show
//! something, such as only while the headset is worn.

const std = @import("std");
const core = @import("core");
const xr = @import("openxr.zig");
const EyeView = @import("EyeView.zig");
const Headset = @import("Headset.zig");
const Pictures = @import("Pictures.zig");

const c = xr.c;
const log = core.log;
const Pose = core.math.Pose;

/// Free with `deinit`, while the headset and the Vulkan device still live and
/// the GPU is idle. Must not move once a frame has begun. Main thread only.
pub const Session = @This();

pub const Error = Pictures.Error;

/// The renderer's Vulkan objects, which `Headset` made. The queue is used in
/// `init`, `beginFrame`, `endFrame`, and by `Pictures`, so nothing else may use it then.
pub const Vulkan = struct {
    instance: usize,
    gpu: usize,
    device: usize,
    queue_family: u32,
    queue_index: u32 = 0,
};

pub const eye_count = 2;

/// One eye when a frame is shown.
pub const Eye = struct {
    /// In play space.
    pose: Pose,
    fov: EyeView.Fov,
};

/// A frame to draw, from `beginFrame` until `endFrame`.
pub const Frame = struct {
    /// When it will be seen, on the runtime's clock in ns; where things are is asked for then.
    time: i64,
    /// From one frame to the next, s.
    period_seconds: f32,
    /// Whether anything of it will be seen; when not, skip drawing but still end it.
    visible: bool,
    /// The player had the headset take where they are as the middle of play space since the last
    /// frame, so whatever was placed there by where they were is to be placed anew.
    recentered: bool,
    /// Between the eyes, in play space.
    head: Pose,
    /// Left, then right.
    eyes: [eye_count]Eye,
};

/// A flat picture standing in play space, over the scene.
pub const Panel = struct {
    /// Transparent where its alpha, by which its colour is already multiplied, says so.
    pictures: *const Pictures,
    /// Its middle; it faces along -Z of this.
    pose: Pose,
    /// Metres.
    width: f32,
    height: f32,
};

/// What a frame shows. All of it empty shows black.
pub const Shown = struct {
    /// An eye per layer, and the cameras each was drawn with.
    scene: ?struct { pictures: *const Pictures, cameras: [eye_count]EyeView.Camera } = null,
    panel: ?Panel = null,
};

/// How high the eyes are taken to be when the runtime does not know the floor, m.
const eye_height_guess = 1.6;

headset: *const Headset,
handle: c.XrSession,
/// The game's play space: on the floor where the player started, facing +Z.
space: c.XrSpace,
space_kind: c.XrReferenceSpaceType,
/// From when on play space is where the player had it put; null while it stays.
recenters_at: ?i64 = null,
/// The runtime wants frames.
running: bool = false,
/// The player sees the game and it gets their input.
focused: bool = false,
/// The runtime or the player has ended it; there will be no more frames.
ended: bool = false,
/// The size and count of samples the runtime would like per eye, and the most it takes.
wanted_size: EyeView.Size,
max_size: EyeView.Size,
/// Where the eyes last were, for frames in which tracking is lost.
last_eyes: ?[eye_count]Eye = null,
/// Counts how often what the lenses hide has changed; `LensMask` is to be asked anew then.
masks_changed: u32 = 0,

/// Starts showing on `headset`, which must stay where it is, from pictures
/// made with `vulkan`. Nothing is seen until the runtime says so.
pub fn init(headset: *const Headset, vulkan: Vulkan) Error!Session {
    const instance = headset.instance;
    var binding: c.XrGraphicsBindingVulkan2KHR = .{
        .type = c.XR_TYPE_GRAPHICS_BINDING_VULKAN2_KHR,
        .instance = @ptrFromInt(vulkan.instance),
        .physicalDevice = @ptrFromInt(vulkan.gpu),
        .device = @ptrFromInt(vulkan.device),
        .queueFamilyIndex = vulkan.queue_family,
        .queueIndex = vulkan.queue_index,
    };
    var handle: c.XrSession = null;
    try xr.check(instance, "xrCreateSession", c.xrCreateSession(instance, &c.XrSessionCreateInfo{ .type = c.XR_TYPE_SESSION_CREATE_INFO, .next = &binding, .systemId = headset.system }, &handle));
    errdefer _ = c.xrDestroySession(handle);

    var views: [eye_count]c.XrViewConfigurationView = @splat(.{ .type = c.XR_TYPE_VIEW_CONFIGURATION_VIEW });
    var count: u32 = 0;
    try xr.check(instance, "asking how large the eyes' pictures are", c.xrEnumerateViewConfigurationViews(instance, headset.system, view_type, eye_count, &count, &views));
    const space_kind = try spaceKind(instance, handle);
    const session: Session = .{
        .headset = headset,
        .handle = handle,
        .space = try createSpace(instance, handle, space_kind),
        .space_kind = space_kind,
        .wanted_size = .{ .width = views[0].recommendedImageRectWidth, .height = views[0].recommendedImageRectHeight },
        .max_size = .{ .width = views[0].maxImageRectWidth, .height = views[0].maxImageRectHeight },
    };
    log.info(.vr, "headset session: {d}x{d} per eye", .{ session.wanted_size.width, session.wanted_size.height });
    return session;
}

/// Ends the session.
pub fn deinit(session: *Session) void {
    _ = c.xrDestroySpace(session.space);
    _ = c.xrDestroySession(session.handle);
}

/// Images for this session to show from; see `Pictures.init`.
pub fn createPictures(session: *const Session, size: EyeView.Size, layers: u32) Error!Pictures {
    return .init(session.headset.instance, session.handle, size, layers);
}

/// Waits until the next frame should be drawn, which paces the game by the
/// headset, and says what it will show. Null while the runtime wants none, as
/// when the headset is off; then nothing waits. Ask for input after this.
pub fn beginFrame(session: *Session) Error!?Frame {
    try session.pollEvents();
    if (!session.running) return null;
    const instance = session.headset.instance;
    var state: c.XrFrameState = .{ .type = c.XR_TYPE_FRAME_STATE };
    try xr.check(instance, "xrWaitFrame", c.xrWaitFrame(session.handle, null, &state));
    try xr.check(instance, "xrBeginFrame", c.xrBeginFrame(session.handle, null));
    if (try session.locateEyes(state.predictedDisplayTime)) |eyes| session.last_eyes = eyes;
    const eyes = session.last_eyes orelse unseen;
    const recentered = if (session.recenters_at) |time| state.predictedDisplayTime >= time else false;
    if (recentered) {
        session.recenters_at = null;
        log.info(.vr, "the headset was recentered", .{});
    }
    return .{
        .time = state.predictedDisplayTime,
        .period_seconds = @floatCast(@as(f64, @floatFromInt(state.predictedDisplayPeriod)) / std.time.ns_per_s),
        .visible = state.shouldRender == c.XR_TRUE and session.last_eyes != null,
        .recentered = recentered,
        .head = between(eyes[0].pose, eyes[1].pose),
        .eyes = eyes,
    };
}

/// Shows `shown` at the time `frame` is due. Every frame begun must be ended.
pub fn endFrame(session: *Session, frame: Frame, shown: Shown) Error!void {
    var layers: [2]*const c.XrCompositionLayerBaseHeader = undefined;
    var count: u32 = 0;
    var views: [eye_count]c.XrCompositionLayerProjectionView = undefined;
    var projection: c.XrCompositionLayerProjection = .{
        .type = c.XR_TYPE_COMPOSITION_LAYER_PROJECTION,
        .space = session.space,
        .viewCount = eye_count,
        .views = &views,
    };
    if (shown.scene) |scene| if (frame.visible and scene.pictures.has_picture) {
        for (&views, scene.cameras, 0..) |*view, camera, eye| {
            const across = std.math.atan(camera.tan_half_width);
            const up = std.math.atan(camera.tan_half_height);
            view.* = .{
                .type = c.XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW,
                .pose = xr.toPose(camera.pose),
                .fov = .{ .angleLeft = -across, .angleRight = across, .angleUp = up, .angleDown = -up },
                .subImage = scene.pictures.shown(@intCast(eye)),
            };
        }
        layers[count] = @ptrCast(&projection);
        count += 1;
    };
    var quad: c.XrCompositionLayerQuad = undefined;
    if (shown.panel) |panel| if (frame.visible and panel.pictures.has_picture) {
        quad = .{
            .type = c.XR_TYPE_COMPOSITION_LAYER_QUAD,
            .layerFlags = c.XR_COMPOSITION_LAYER_BLEND_TEXTURE_SOURCE_ALPHA_BIT,
            .space = session.space,
            .eyeVisibility = c.XR_EYE_VISIBILITY_BOTH,
            .subImage = panel.pictures.shown(0),
            // A quad faces along +Z of OpenXR's frame, which is -Z of ours.
            .pose = xr.toPose(panel.pose),
            .size = .{ .width = panel.width, .height = panel.height },
        };
        layers[count] = @ptrCast(&quad);
        count += 1;
    };
    try xr.check(session.headset.instance, "xrEndFrame", c.xrEndFrame(session.handle, &c.XrFrameEndInfo{
        .type = c.XR_TYPE_FRAME_END_INFO,
        .displayTime = frame.time,
        .environmentBlendMode = session.headset.blend_mode,
        .layerCount = count,
        .layers = @ptrCast(&layers),
    }));
}

/// The rates the headset can show at, in Hz, in `buffer`; empty where it cannot say.
pub fn refreshRates(session: *const Session, buffer: []f32) []f32 {
    const functions = session.headset.refresh_rates orelse return buffer[0..0];
    var count: u32 = 0;
    if (!xr.succeeded(functions.list.?(session.handle, @intCast(buffer.len), &count, buffer.ptr))) return buffer[0..0];
    return buffer[0..count];
}

/// Asks for a rate of `refreshRates`, or for the runtime's own choice with 0.
pub fn requestRefreshRate(session: *const Session, hertz: f32) void {
    const functions = session.headset.refresh_rates orelse return;
    const result = functions.request.?(session.handle, hertz);
    var name: [c.XR_MAX_RESULT_STRING_SIZE]u8 = undefined;
    if (!xr.succeeded(result)) log.warn(.vr, "the headset refused {d} Hz: {s}", .{ hertz, xr.resultName(session.headset.instance, result, &name) });
}

pub const view_type = c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO;

/// What a frame holds before the eyes were ever seen; it is not shown.
const unseen: [eye_count]Eye = @splat(.{
    .pose = .{ .position = .{ .x = 0, .y = eye_height_guess, .z = 0 } },
    .fov = .{ .left = -0.8, .right = 0.8, .up = 0.8, .down = -0.8 },
});

fn between(left: Pose, right: Pose) Pose {
    return .{ .position = left.position.add(right.position).scale(0.5), .rotation = left.rotation.slerp(right.rotation, 0.5) };
}

fn locateEyes(session: *const Session, time: i64) Error!?[eye_count]Eye {
    var views: [eye_count]c.XrView = @splat(.{ .type = c.XR_TYPE_VIEW });
    var state: c.XrViewState = .{ .type = c.XR_TYPE_VIEW_STATE };
    var count: u32 = 0;
    try xr.check(session.headset.instance, "xrLocateViews", c.xrLocateViews(session.handle, &c.XrViewLocateInfo{
        .type = c.XR_TYPE_VIEW_LOCATE_INFO,
        .viewConfigurationType = view_type,
        .displayTime = time,
        .space = session.space,
    }, &state, eye_count, &count, &views));
    const known = c.XR_VIEW_STATE_ORIENTATION_VALID_BIT | c.XR_VIEW_STATE_POSITION_VALID_BIT;
    if (count != eye_count or state.viewStateFlags & known != known) return null;
    var eyes: [eye_count]Eye = undefined;
    for (&eyes, views) |*eye, view| eye.* = .{
        .pose = xr.fromPose(view.pose),
        .fov = .{ .left = view.fov.angleLeft, .right = view.fov.angleRight, .up = view.fov.angleUp, .down = view.fov.angleDown },
    };
    return eyes;
}

fn pollEvents(session: *Session) Error!void {
    const instance = session.headset.instance;
    while (true) {
        var event: c.XrEventDataBuffer = .{ .type = c.XR_TYPE_EVENT_DATA_BUFFER };
        const result = c.xrPollEvent(instance, &event);
        if (result == c.XR_EVENT_UNAVAILABLE) return;
        try xr.check(instance, "xrPollEvent", result);
        switch (event.type) {
            c.XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED => {
                const change: *const c.XrEventDataSessionStateChanged = @ptrCast(&event);
                try session.changeState(change.state);
            },
            c.XR_TYPE_EVENT_DATA_INSTANCE_LOSS_PENDING => {
                log.warn(.vr, "the headset's software is stopping", .{});
                session.end();
            },
            c.XR_TYPE_EVENT_DATA_REFERENCE_SPACE_CHANGE_PENDING => {
                const change: *const c.XrEventDataReferenceSpaceChangePending = @ptrCast(&event);
                if (change.referenceSpaceType == session.space_kind) session.recenters_at = change.changeTime;
            },
            c.XR_TYPE_EVENT_DATA_VISIBILITY_MASK_CHANGED_KHR => session.masks_changed +%= 1,
            else => {},
        }
    }
}

fn changeState(session: *Session, state: c.XrSessionState) Error!void {
    const instance = session.headset.instance;
    session.focused = state == c.XR_SESSION_STATE_FOCUSED;
    switch (state) {
        c.XR_SESSION_STATE_READY => {
            try xr.check(instance, "xrBeginSession", c.xrBeginSession(session.handle, &c.XrSessionBeginInfo{ .type = c.XR_TYPE_SESSION_BEGIN_INFO, .primaryViewConfigurationType = view_type }));
            session.running = true;
            log.info(.vr, "the headset is showing the game", .{});
        },
        c.XR_SESSION_STATE_STOPPING => {
            session.running = false;
            try xr.check(instance, "xrEndSession", c.xrEndSession(session.handle));
            log.info(.vr, "the headset has stopped showing the game", .{});
        },
        c.XR_SESSION_STATE_EXITING, c.XR_SESSION_STATE_LOSS_PENDING => session.end(),
        else => {},
    }
}

fn end(session: *Session) void {
    session.running = false;
    session.focused = false;
    session.ended = true;
}

/// Of what the runtime has, what play space is best made of.
fn spaceKind(instance: c.XrInstance, session: c.XrSession) xr.Error!c.XrReferenceSpaceType {
    var kinds: [32]c.XrReferenceSpaceType = undefined;
    var count: u32 = 0;
    try xr.check(instance, "listing the headset's spaces", c.xrEnumerateReferenceSpaces(session, kinds.len, &count, &kinds));
    return for ([_]c.XrReferenceSpaceType{ c.XR_REFERENCE_SPACE_TYPE_LOCAL_FLOOR, c.XR_REFERENCE_SPACE_TYPE_STAGE }) |wanted| {
        if (std.mem.indexOfScalar(c.XrReferenceSpaceType, kinds[0..count], wanted) != null) break wanted;
    } else c.XR_REFERENCE_SPACE_TYPE_LOCAL;
}

/// Play space on the floor, as well as the runtime knows it.
fn createSpace(instance: c.XrInstance, session: c.XrSession, kind: c.XrReferenceSpaceType) xr.Error!c.XrSpace {
    var origin: Pose = .{};
    if (kind == c.XR_REFERENCE_SPACE_TYPE_LOCAL) {
        origin.position.y = -eye_height_guess;
        log.warn(.vr, "the headset does not know where the floor is; taking it to be {d} m below the eyes", .{eye_height_guess});
    }
    var space: c.XrSpace = null;
    try xr.check(instance, "xrCreateReferenceSpace", c.xrCreateReferenceSpace(session, &c.XrReferenceSpaceCreateInfo{
        .type = c.XR_TYPE_REFERENCE_SPACE_CREATE_INFO,
        .referenceSpaceType = kind,
        .poseInReferenceSpace = xr.toPose(origin),
    }, &space));
    return space;
}

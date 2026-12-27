//! A room to stand in with a headset on: controllers are pointers, and bare
//! hands are drawn joint by joint where the headset can see them. Point at a
//! box and hold the trigger to carry it, push a stick to walk, and press the
//! other to turn. B or Y puts the UI in front of you again. `--flat` leaves
//! the headset alone, and without one the room is shown in the window.
//! `--frames N` ends after so many, and `--profile` logs the time each took.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const vr = @import("vr");
const App = @import("app").App;
const AppVr = @import("app_vr").AppVr;
const Player = @import("Player.zig");
const Scene = @import("Scene.zig");

const title = "VR example";
const idle_ns = 10 * std.time.ns_per_ms;

pub fn main(init: std.process.Init) !void {
    const args = init.minimal.args;
    const profiled = flag(args, "--profile");
    const frames_max = try option(args, "--frames");

    var headset: ?vr.Headset = if (flag(args, "--flat")) null else try findHeadset(init.gpa);
    defer if (headset) |*found| found.deinit();
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "vr" },
        .window = .{ .title = title },
        .clear_color = .{ 0.02, 0.03, 0.05, 1 },
        .vulkan_host = if (headset) |*found| AppVr.host(found) else null,
    });
    defer app.deinit();
    try AppVr.registerCvars(&app.cvars);
    var shown: ?AppVr = null;
    defer if (shown) |*app_vr| app_vr.deinit();
    if (headset) |*found| {
        shown = @as(AppVr, undefined);
        shown.?.init(&app, found) catch |err| {
            shown = null;
            return err;
        };
    }
    var scene: Scene = try .init(&app.gfx);
    defer scene.deinit();
    var player: Player = .{};
    try app.start();
    app.profile.setEnabled(profiled);

    var frames: u64 = 0;
    var windows_logged: u64 = 0;
    while (true) : (frames += 1) {
        if (frames_max) |max| if (frames >= max) break;
        const frame = if (shown) |*app_vr| try app_vr.beginFrame() else null;
        const elapsed = try app.beginFrame() orelse break;
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);

        const list = &app.draw_list;
        if (frame) |seen| {
            const app_vr = &shown.?;
            if (player.update(app_vr, seen, elapsed.dt)) app_vr.recenterUi();
            const view: AppVr.View = .{ .origin = player.origin };
            list.camera = app_vr.headCamera(seen, view);
            scene.carry(app_vr, player.origin);
            try scene.drawHands(list, app_vr, player.origin);
            try scene.draw(list);
            try drawUi(&app, true);
            try app.beginUi();
            try app_vr.draw(seen, view);
        } else {
            list.camera = Scene.flat_camera;
            try scene.draw(list);
            try drawUi(&app, false);
            try app.beginUi();
        }
        try app.endFrame(idle_ns);
        if (shown) |*app_vr| app_vr.endFrame();
        if (app.profile.windows_finished != windows_logged) {
            windows_logged = app.profile.windows_finished;
            logProfile(&app.profile);
        }
    }
}

/// Null when there is none to play on, which is logged.
fn findHeadset(gpa: std.mem.Allocator) !?vr.Headset {
    return vr.Headset.init(gpa, title) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// A bar whose colour says whether the headset shows the game.
fn drawUi(app: *App, in_headset: bool) !void {
    const size = app.gfx.contentSize();
    const width: f32 = @floatFromInt(size.width);
    const color: renderer.DrawList.Color = if (in_headset) .{ 0.1, 0.6, 0.2, 0.8 } else .{ 0.6, 0.3, 0.1, 0.8 };
    try app.draw_list.roundedQuad(.{ .x = width * 0.35, .y = 24, .width = width * 0.3, .height = 40 }, color, .all(20));
}

fn logProfile(profile: *const core.FrameProfile) void {
    var line_buffer: [2048]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buffer);
    for (profile.gpuPasses()) |pass| {
        const separator = if (pass.part.len == 0) "" else "_";
        line.print(" {s}{s}{s}={d:.3}", .{ pass.label, separator, pass.part, pass.ms }) catch break;
    }
    core.log.info(.app, "frame profile, ms: frame={d:.3}{s}", .{ profile.frame_ms, line.buffered() });
}

/// Whether `name` was given.
fn flag(args: std.process.Args, name: []const u8) bool {
    var it = args.iterate();
    while (it.next()) |arg| if (std.mem.eql(u8, arg, name)) return true;
    return false;
}

/// The number after `name`, if it was given.
fn option(args: std.process.Args, name: []const u8) !?u64 {
    var it = args.iterate();
    while (it.next()) |arg| {
        if (!std.mem.eql(u8, arg, name)) continue;
        return try std.fmt.parseInt(u64, it.next() orelse return error.MissingOptionValue, 10);
    }
    return null;
}

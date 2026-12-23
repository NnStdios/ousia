//! Skin, wax, and a leaf, which light goes into and comes out of elsewhere: a
//! lamp circles a head, whose ears glow red as it passes behind them, and a
//! spot light's hard edge is softened by a block of wax. `--at SECONDS` stops
//! the clock there, for comparing pictures (0 has the lamp in front, 4 behind),
//! `--no-blur` leaves light where it enters, `--blur-samples N` spreads it
//! with N samples each way, and `--no-transmission` lets none through thin
//! parts. Each sets its cvar. `--back METRES` moves the camera that much
//! farther away. `--profile` logs the frame and each GPU pass's time twice a
//! second, without vsync.

const std = @import("std");
const core = @import("core");
const App = @import("app").App;
const Scene = @import("Scene.zig");

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "subsurface" },
        .window = .{ .title = "Subsurface example" },
    });
    defer app.deinit();
    var scene: Scene = try .init(init.gpa, &app.gfx);
    defer scene.deinit();
    const stopped_at = try option(init.minimal.args, "--at");
    const back = try option(init.minimal.args, "--back") orelse 0;
    try app.start();
    if (flag(init.minimal.args, "--no-blur")) try app.cvars.set("render_subsurface_blur", .{ .boolean = false });
    if (try option(init.minimal.args, "--blur-samples")) |count| try app.cvars.set("render_subsurface_blur_samples", .{ .integer = @intFromFloat(count) });
    if (flag(init.minimal.args, "--no-transmission")) try app.cvars.set("render_subsurface_transmission", .{ .boolean = false });

    const profiled = flag(init.minimal.args, "--profile");
    app.profile.setEnabled(profiled);
    if (profiled) try app.cvars.set("render_vsync", .{ .boolean = false });
    var windows_logged: u64 = 0;

    const looks: Scene.Looks = .{};
    while (try app.beginFrame()) |_| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        const seconds = stopped_at orelse @as(f32, @floatCast(app.draw_list.time_seconds));
        try scene.draw(&app.draw_list, &looks, seconds, back);
        try app.beginUi();
        try app.endFrame(0);
        if (app.profile.windows_finished != windows_logged) {
            windows_logged = app.profile.windows_finished;
            logProfile(&app.profile);
        }
    }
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
fn option(args: std.process.Args, name: []const u8) !?f32 {
    var it = args.iterate();
    while (it.next()) |arg| {
        if (!std.mem.eql(u8, arg, name)) continue;
        return try std.fmt.parseFloat(f32, it.next() orelse return error.MissingOptionValue);
    }
    return null;
}

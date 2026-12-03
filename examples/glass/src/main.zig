//! Glass and smoke drawn far to near: two tinted panes with smoke and
//! sparks between them, in front of a solid box, and glass that needs its
//! layers peeled. `--peel-layers N` peels at most N of them (0 for none),
//! `--spectrum-samples N` follows dispersive glass at N wavelengths,
//! `--no-refraction` only tints what is behind glass, `--no-detail` keeps
//! glass's every part at any distance, `--detail-multiplier X` multiplies
//! the distances it gives them up at (0 gives all up), and `--at SECONDS`
//! stops the clock there, for comparing pictures. Each sets its cvar.
//! `--back METRES` moves the camera that much farther away.
//! `--profile` logs the frame and each GPU pass's time twice a second, without vsync.

const std = @import("std");
const core = @import("core");
const App = @import("app").App;
const Scene = @import("Scene.zig");

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "glass" },
        .window = .{ .title = "Glass example" },
    });
    defer app.deinit();
    var scene: Scene = try .init(&app.gfx);
    defer scene.deinit();
    const stopped_at = try option(init.minimal.args, "--at");
    const back = try option(init.minimal.args, "--back") orelse 0;
    try app.start();
    if (try option(init.minimal.args, "--peel-layers")) |max| try app.cvars.set("render_transparent_layers_max", .{ .integer = @intFromFloat(max) });
    if (try option(init.minimal.args, "--spectrum-samples")) |count| try app.cvars.set("render_glass_spectrum_samples", .{ .integer = @intFromFloat(count) });
    if (flag(init.minimal.args, "--no-refraction")) try app.cvars.set("render_glass_refraction", .{ .boolean = false });
    if (flag(init.minimal.args, "--no-detail")) try app.cvars.set("render_glass_detail", .{ .boolean = false });
    if (try option(init.minimal.args, "--detail-multiplier")) |multiplier| try app.cvars.set("render_glass_detail_distance_multiplier", .{ .floating = multiplier });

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

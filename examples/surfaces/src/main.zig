//! Materials with the game's own shaders, on the world, a mesh, and a skinned
//! mesh: moving lava, a dissolve, and puddles on the floor, coming and going.
//! Keys 1 and 2 swap which has which, and 3 draws them plainly.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const shader_code = @import("shaders");
const ui = @import("ui");
const App = @import("app").App;
const Scene = @import("Scene.zig");

/// Must match `Params` in shaders/lava.slang.
const Lava = extern struct {
    glow: [3]f32 = .{ 1.1, 0.22, 0.02 },
    scale: f32 = 1.5,
    speed: f32 = 0.15,
};

/// Must match `Params` in shaders/burn.slang.
const Burn = extern struct {
    glow: [3]f32 = .{ 0.1, 0.5, 1.2 },
    amount: f32 = 0,
};

/// Must match `Params` in shaders/wet.slang.
const Wet = extern struct {
    /// 0 for dry, 1 for under water.
    wetness: f32 = 0,
    /// Puddles per metre.
    scale: f32 = 0.6,
};

/// Which things have which shader.
const Mode = enum { lava_on_world, lava_on_models, plain };

pub fn main(init: std.process.Init) !void {
    var app: App = undefined;
    try app.init(init.gpa, init.io, .{
        .user_data = .{ .organisation = "ousia_examples", .name = "surfaces" },
        .window = .{ .title = "Surfaces example" },
    });
    defer app.deinit();
    const lava = try app.gfx.createShader(.{ .kind = .surface, .spirv = &shader_code.lava, .name = "lava" });
    defer app.gfx.destroyShader(lava);
    const burn = try app.gfx.createShader(.{ .kind = .surface, .spirv = &shader_code.burn, .name = "burn" });
    defer app.gfx.destroyShader(burn);
    // Detailed, as only detailed shaders draw a coat, and traced, as water
    // mirrors the box and the column with `render_ray_traced_reflections` on.
    const wet = try app.gfx.createShader(.{ .kind = .surface, .spirv = &shader_code.wet, .traced_spirv = &shader_code.wet_traced, .detailed = true, .name = "wet" });
    defer app.gfx.destroyShader(wet);
    var scene: Scene = try .init(&app.gfx);
    defer scene.deinit();

    var mode: Mode = .lava_on_world;
    inline for (@typeInfo(Mode).@"enum".field_names, .{ .@"1", .@"2", .@"3" }) |name, key| {
        try app.commands.register(.{ .name = name, .handler = Choose(@field(Mode, name)).run, .ctx = &mode });
        try app.bindings.set(key, name);
    }
    try app.start();

    while (try app.beginFrame()) |_| {
        for (app.events.items) |event| if (!try app.takeEvent(event)) app.runBinds(event);
        const seconds: f32 = @floatCast(app.draw_list.time_seconds);
        const lava_params: Lava = .{};
        const burn_params: Burn = .{ .amount = 0.45 - 0.45 * @cos(seconds) };
        const on_lava: renderer.SurfaceShader = .{ .shader = lava, .params = std.mem.asBytes(&lava_params) };
        const on_burn: renderer.SurfaceShader = .{ .shader = burn, .params = std.mem.asBytes(&burn_params) };
        const wet_params: Wet = .{ .wetness = 0.5 - 0.5 * @cos(seconds * 0.5) };

        var looks: Scene.Looks = .{};
        if (mode != .plain) {
            looks.floor.shader = .{ .shader = wet, .params = std.mem.asBytes(&wet_params) };
            const world_lava = mode == .lava_on_world;
            for ([_]*renderer.DrawList.Material{ &looks.wall, &looks.box, &looks.column }) |material| {
                const has_lava = world_lava == (material == &looks.wall);
                material.shader = if (has_lava) on_lava else on_burn;
                // Only what has a cutoff can be cut away.
                material.alpha_cutoff = if (has_lava) 0 else 0.5;
            }
        }
        try scene.draw(&app.draw_list, &looks, seconds);

        try app.beginUi();
        ui.widgets.box(ui.widgets.panel(&app.layout.theme, .{}))({
            inline for (@typeInfo(Mode).@"enum".field_names, 1..) |name, key| {
                const style: ui.widgets.TextStyle = if (mode == @field(Mode, name)) .body else .dim;
                ui.widgets.label(&app.layout, std.fmt.comptimePrint("{d} {s}", .{ key, name }), style);
            }
        });
        try app.endFrame(0);
    }
}

/// A command that switches to `mode`.
fn Choose(comptime mode: Mode) type {
    return struct {
        fn run(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
            @as(*Mode, @ptrCast(@alignCast(ctx.?))).* = mode;
        }
    };
}

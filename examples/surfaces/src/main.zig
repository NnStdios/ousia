//! Materials with the game's own shaders, on the world, a mesh, and a skinned
//! mesh: moving lava and a dissolve. Keys 1 and 2 swap which has which, and 3
//! draws them plainly. Over all of them lie puddles, moss, and frost, coming
//! and going, which keys 4 to 6 switch.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const overlay_code = @import("overlays");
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

/// Must match `Params` in shaders/overlays/wet.slang.
const Wet = extern struct {
    /// 0 for dry, 1 for under water.
    amount: f32,
    /// Puddles per metre.
    scale: f32 = 0.6,
};

/// Must match `Params` in shaders/overlays/moss.slang.
const Moss = extern struct {
    color: [3]f32 = .{ 0.05, 0.12, 0.02 },
    amount: f32,
};

/// Must match `Params` in shaders/overlays/frost.slang.
const Frost = extern struct {
    amount: f32,
};

/// In the order of `overlays` in build.zig.
const Overlay = enum { wet, moss, frost };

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
    // Water is a coat, which only detailed overlays draw. Traced, as it
    // mirrors the box and the column with `render_ray_traced_reflections` on.
    try app.gfx.setOverlays(.{ .spirv = &overlay_code.material_surface, .traced_spirv = &overlay_code.material_surface_traced, .detailed = .{ .mask = 1 << @backingInt(Overlay.wet) } });
    var scene: Scene = try .init(&app.gfx);
    defer scene.deinit();

    var mode: Mode = .lava_on_world;
    inline for (@typeInfo(Mode).@"enum".field_names, .{ .@"1", .@"2", .@"3" }) |name, key| {
        try app.commands.register(.{ .name = name, .handler = Choose(@field(Mode, name)).run, .ctx = &mode });
        try app.bindings.set(key, name);
    }
    var shown: [std.enums.values(Overlay).len]bool = @splat(true);
    inline for (@typeInfo(Overlay).@"enum".field_names, &shown, .{ .@"4", .@"5", .@"6" }) |name, *on, key| {
        try app.commands.register(.{ .name = name, .handler = toggle, .ctx = on });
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

        const wet: Wet = .{ .amount = 0.5 - 0.5 * @cos(seconds * 0.5) };
        const moss: Moss = .{ .amount = 0.4 - 0.4 * @cos(seconds * 0.35) };
        const frost: Frost = .{ .amount = 0.5 - 0.5 * @cos(seconds * 0.22) };
        app.draw_list.overlays = &.{ .{ .params = std.mem.asBytes(&wet) }, .{ .params = std.mem.asBytes(&moss) }, .{ .params = std.mem.asBytes(&frost) } };
        // What would not show is left out, as each costs something where it is drawn.
        var over: renderer.Overlay.Set = .empty;
        for (shown, [_]f32{ wet.amount, moss.amount, frost.amount }, 0..) |on, amount, i| over.setValue(i, on and amount > 0.05);

        var looks: Scene.Looks = .{};
        if (mode != .plain) {
            const world_lava = mode == .lava_on_world;
            for ([_]*renderer.DrawList.Material{ &looks.wall, &looks.box, &looks.column }) |material| {
                const has_lava = world_lava == (material == &looks.wall);
                material.shader = if (has_lava) on_lava else on_burn;
                // Only what has a cutoff can be cut away.
                material.alpha_cutoff = if (has_lava) 0 else 0.5;
            }
        }
        try scene.draw(&app.draw_list, &looks, over, seconds);

        try app.beginUi();
        ui.widgets.box(ui.widgets.panel(&app.layout.theme, .{}))({
            inline for (@typeInfo(Mode).@"enum".field_names, 1..) |name, key| {
                const style: ui.widgets.TextStyle = if (mode == @field(Mode, name)) .body else .dim;
                ui.widgets.label(&app.layout, std.fmt.comptimePrint("{d} {s}", .{ key, name }), style);
            }
            inline for (@typeInfo(Overlay).@"enum".field_names, shown, 4..) |name, on, key| {
                ui.widgets.label(&app.layout, std.fmt.comptimePrint("{d} {s}", .{ key, name }), if (on) .body else .dim);
            }
        });
        try app.endFrame(0);
    }
}

/// A command that flips the bool at `ctx`.
fn toggle(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
    const on: *bool = @ptrCast(@alignCast(ctx.?));
    on.* = !on.*;
}

/// A command that switches to `mode`.
fn Choose(comptime mode: Mode) type {
    return struct {
        fn run(_: *core.CommandRegistry, ctx: ?*anyopaque, _: []const []const u8, _: *std.Io.Writer) core.CommandRegistry.RunError!void {
            @as(*Mode, @ptrCast(@alignCast(ctx.?))).* = mode;
        }
    };
}

//! A `Ui` on the bundled font, for widget tests: runs frames without drawing.

const std = @import("std");
const zclay = @import("zclay");
const Ui = @import("../Ui.zig");
const FontFace = @import("../font/FontFace.zig");
const FontSet = @import("../font/FontSet.zig");
const Shaper = @import("../font/Shaper.zig");

/// Must not move after `init`; free with `deinit`.
pub const TestUi = @This();

/// The size every test frame is laid out in.
pub const size: @import("renderer").scaling.Size = .{ .width = 1280, .height = 720 };

face: FontFace,
fonts: FontSet,
shaper: Shaper,
ui: Ui,

pub fn init(fixture: *TestUi) !void {
    const gpa = std.testing.allocator;
    fixture.face = try .init(@import("bundled_font").data, "bundled");
    errdefer fixture.face.deinit();
    fixture.fonts = .init(gpa);
    errdefer fixture.fonts.deinit();
    const face = try fixture.fonts.add(&fixture.face);
    fixture.shaper = try .init(gpa, &fixture.fonts);
    errdefer fixture.shaper.deinit();
    try fixture.ui.init(gpa, &fixture.shaper, face);
}

pub fn deinit(fixture: *TestUi) void {
    fixture.ui.deinit();
    fixture.shaper.deinit();
    fixture.fonts.deinit();
    fixture.face.deinit();
}

/// Runs one frame with `input`, declaring the scene with `declare(scene, ui)`.
pub fn frame(fixture: *TestUi, input: Ui.Input, scene: anytype, comptime declare: fn (@TypeOf(scene), *Ui) void) void {
    var timed = input;
    if (timed.dt == 0) timed.dt = 1.0 / 60.0;
    fixture.ui.begin(size, timed);
    declare(scene, &fixture.ui);
    _ = fixture.ui.endLayout();
}

/// Where the last frame laid out the widget `id`.
pub fn box(fixture: *const TestUi, id: Ui.Id) zclay.BoundingBox {
    _ = fixture;
    const data = zclay.getElementData(id.element());
    std.debug.assert(data.found);
    return data.bounding_box;
}

/// The centre of the last frame's element `element`.
pub fn centerOf(element: zclay.ElementId) [2]f32 {
    const data = zclay.getElementData(element);
    std.debug.assert(data.found);
    const b = data.bounding_box;
    return .{ b.x + b.width / 2, b.y + b.height / 2 };
}

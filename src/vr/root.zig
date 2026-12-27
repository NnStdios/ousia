//! Virtual reality on any OpenXR headset. Keeps OpenXR to itself: the
//! renderer's Vulkan handles cross as plain numbers, so any renderer will do.
//! `app_vr` wires it to an `app.App`.

const std = @import("std");

/// The headset and its software, found before the renderer starts.
pub const Headset = @import("Headset.zig");

/// Shows frames on it once the renderer has.
pub const Session = @import("Session.zig");

/// Images it shows from.
pub const Pictures = @import("Pictures.zig");

/// How to draw what an eye sees.
pub const EyeView = @import("EyeView.zig");

/// What an eye never sees of its picture.
pub const LensMask = @import("LensMask.zig");

/// The hand controllers.
pub const Controllers = @import("Controllers.zig");

/// Bare hands.
pub const Hands = @import("Hands.zig");

test {
    std.testing.refAllDecls(Headset);
    std.testing.refAllDecls(Session);
    std.testing.refAllDecls(Pictures);
    std.testing.refAllDecls(EyeView);
    std.testing.refAllDecls(LensMask);
    std.testing.refAllDecls(Controllers);
    std.testing.refAllDecls(Hands);
    _ = @import("openxr.zig");
}

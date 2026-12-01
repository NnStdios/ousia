//! What a Clay custom element stands for; `clay_render` draws it.

const renderer = @import("renderer");
const ClippedText = @import("ClippedText.zig");

/// Plain data. A pointer to one must stay valid until `Ui.end`.
pub const CustomElement = union(enum) {
    clipped_text: ClippedText,
    /// Applied over what is drawn before the element.
    backdrop: renderer.DrawList.Backdrop.Effect,
};

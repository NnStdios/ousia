//! Immediate-mode widgets, declared between `Ui.begin` and `Ui.end`. Each
//! takes an `Ui.Id` and the value it edits, and says whether it changed.
//! Strings given to widgets must stay valid until `Ui.end`.

const layout = @import("widgets/layout.zig");

/// How a box is sized along one axis.
pub const Size = layout.Size;
/// A container's direction, size, spacing, and look.
pub const Box = layout.Box;
/// Where a floating box is pinned on the screen.
pub const Floating = layout.Floating;
pub const TextStyle = layout.TextStyle;
/// Opens a container: `box(.{...})({ children })`.
pub const box = layout.box;
/// A `Box` styled as the theme's panel.
pub const panel = layout.panel;
/// A box filling its parent, with its children centred.
pub const centered = layout.centered;
/// A line of text in the theme's font.
pub const label = layout.label;
/// Text over as many lines as it needs.
pub const paragraph = layout.paragraph;
/// Text clipped to its room, sliding to show the rest while asked to.
pub const scrollingText = layout.scrollingText;
/// Room that grows to push its siblings apart.
pub const spacer = layout.spacer;

/// The values a slider runs over, and its step.
pub const SliderRange = @import("widgets/slider.zig").Range;
/// The numbers a number field accepts.
pub const NumberLimits = @import("widgets/number_field.zig").Limits;

/// True on the frame it is clicked.
pub const button = @import("widgets/button.zig").button;
/// An on/off switch for a bool.
pub const toggle = @import("widgets/toggle.zig").toggle;
/// A draggable slider for an `f64`, snapped to a step.
pub const slider = @import("widgets/slider.zig").slider;
/// A drop-down that picks one of several labels.
pub const choice = @import("widgets/choice.zig").choice;
/// A field for typing a number within limits.
pub const numberField = @import("widgets/number_field.zig").numberField;
/// A field for typing a line of text.
pub const textField = @import("widgets/text_field.zig").textField;
/// A row of tabs that picks one of several labels.
pub const tabs = @import("widgets/tabs.zig").tabs;
/// Text shown under a widget after the pointer rests on it.
pub const tooltip = @import("widgets/tooltip.zig").tooltip;
/// A box that scrolls its children with the wheel, eased.
pub const scrollArea = @import("widgets/scroll_area.zig").scrollArea;
pub const hiddenHeight = @import("widgets/scroll_area.zig").hiddenHeight;

test {
    _ = @import("widgets/layout.zig");
    _ = @import("widgets/slider.zig");
    _ = @import("widgets/choice.zig");
    _ = @import("widgets/number_field.zig");
    _ = @import("widgets/tabs.zig");
    _ = @import("widgets/scroll_area.zig");
    _ = @import("widgets/text_field.zig");
    _ = @import("widgets/toggle.zig");
    _ = @import("widgets/button.zig");
    _ = @import("widgets/tooltip.zig");
}

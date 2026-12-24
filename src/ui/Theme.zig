//! Every colour, size, and timing the widgets use. Plain data with
//! defaults, so a theme file can override any field and leave the rest.

const std = @import("std");
const renderer = @import("renderer");
const palette = @import("palette.zig");

const Color = renderer.DrawList.Color;

/// Plain data.
pub const Theme = @This();

/// How every corner curves: 2 circular, about 4 a squircle (like
/// Hyprland's `rounding_power`); see `renderer.DrawList.CornerRadius.power`.
corner_power: f32 = 2.5,

/// Body text, in pixels.
font_size: u16 = 16,
/// Headings, in pixels.
title_font_size: u16 = 22,
/// Values, defaults, and hints next to controls, in pixels.
small_font_size: u16 = 13,

text: Color = palette.white,
text_dim: Color = palette.mix(palette.white, palette.black, 0.35),
/// Text the widget refuses, such as a number out of range, and errors.
text_invalid: Color = palette.mix(palette.red, palette.white, 0.4),
/// Warnings.
text_warning: Color = palette.mix(palette.orange, palette.white, 0.3),
/// What someone typed, among other text.
text_typed: Color = palette.mix(palette.cyan, palette.white, 0.25),
/// Text on an `accent` background.
text_on_accent: Color = palette.mix(palette.black, palette.fromHex(0), 0.6),

/// Behind a screen's content. As see-through as text on it can still be read
/// over a white wall.
panel: Color = palette.withAlpha(palette.black, 0.94),
panel_border: Color = palette.blue,
/// Lines between parts of a panel.
separator: Color = palette.mix(palette.black, palette.cyan, 0.5),
/// A control at rest: button, field, track, drop-down.
control: Color = palette.mix(palette.black, palette.blue, 0.1),
control_hovered: Color = palette.mix(palette.black, palette.blue, 0.22),
control_pressed: Color = palette.mix(palette.black, palette.blue, 0.04),
/// What is on or chosen: a toggle that is on, a slider's fill, the open tab.
accent: Color = palette.blue,
accent_hovered: Color = palette.mix(palette.blue, palette.white, 0.25),
/// A slider's or toggle's knob.
knob: Color = palette.white,
/// The outline of a focused field.
focus: Color = palette.cyan,
caret: Color = palette.white,
/// Behind selected text.
selection: Color = palette.mix(palette.black, palette.blue, 0.3),
tooltip: Color = palette.withAlpha(palette.mix(palette.black, palette.fromHex(0), 0.4), 0.97),

/// Corner radius of controls, in pixels.
control_radius: f32 = 10,
/// Corner radius of panels, drop-down lists, and tooltips, in pixels.
panel_radius: f32 = 10,
/// Outline width of panels and focused fields, in pixels.
border_width: u16 = 2,
/// Inside a control, between its edge and its text, in pixels.
control_padding: u16 = 10,
/// Inside a panel, in pixels.
panel_padding: u16 = 20,
/// Between neighbouring controls, in pixels.
gap: u16 = 8,

/// Height of buttons, fields, drop-downs, sliders, and tabs, in pixels.
control_height: f32 = 30,
button_width_min: f32 = 80,
/// Width of number and text fields, in pixels.
field_width: f32 = 140,
/// Width of a closed drop-down, in pixels.
choice_width: f32 = 180,
slider_width: f32 = 220,
/// Thickness of a slider's track, in pixels.
slider_track: f32 = 6,
/// Diameter of a slider's knob, in pixels.
slider_knob: f32 = 18,
toggle_width: f32 = 44,
toggle_height: f32 = 24,
/// Gap between a toggle's edge and its knob, in pixels.
toggle_inset: f32 = 3,
caret_width: f32 = 2,

/// Seconds the pointer rests on an element before its tooltip shows.
tooltip_delay_seconds: f32 = 0.5,
/// Widest a tooltip grows before its text wraps, in pixels.
tooltip_width_max: f32 = 360,
/// Pixels one wheel notch scrolls a scroll area.
scroll_step: f32 = 60,
/// How fast text too long for its box slides while hovered, in pixels per second.
text_scroll_speed: f32 = 50,
/// Seconds overflowing text rests at each end before sliding back.
text_scroll_pause_seconds: f32 = 1,
/// Longest time between the presses of a double click.
double_click_seconds: f32 = 0.4,
/// Farthest apart the presses of a double click may be, in pixels.
double_click_distance: f32 = 4,
/// How fast text scrolls while a selection is dragged past its box's edge,
/// in pixels per second for each pixel past it.
drag_scroll_rate: f32 = 10,

test "text can be read on everything it is drawn on" {
    const theme: Theme = .{};
    const enough = 4.5;
    // What a translucent panel looks like over the brightest scene.
    const panel = palette.withAlpha(palette.mix(palette.fromHex(0xffffff), theme.panel, theme.panel[3]), 1);
    for ([_]Color{ theme.text, theme.text_dim, theme.text_invalid, theme.text_warning, theme.text_typed }) |text| {
        try std.testing.expect(palette.contrast(text, theme.panel) >= enough);
    }
    for ([_]Color{ panel, theme.control, theme.control_hovered, theme.control_pressed, theme.selection, theme.tooltip }) |behind| {
        try std.testing.expect(palette.contrast(theme.text, behind) >= enough);
    }
    try std.testing.expect(palette.contrast(theme.text_dim, theme.control) >= enough);
    try std.testing.expect(palette.contrast(theme.text_on_accent, theme.accent) >= enough);
    try std.testing.expect(palette.contrast(theme.text_on_accent, theme.accent_hovered) >= enough);
}

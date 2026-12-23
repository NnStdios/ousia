//! Every colour, size, and timing the widgets use. Plain data with
//! defaults, so a theme file can override any field and leave the rest.

const renderer = @import("renderer");

const Color = renderer.DrawList.Color;

/// Plain data.
pub const Theme = @This();

/// How every corner curves: 2 circular, about 4 a squircle (like
/// Hyprland's `rounding_power`); see `renderer.DrawList.CornerRadius.power`.
corner_power: f32 = 4,

/// Body text, in pixels.
font_size: u16 = 16,
/// Headings, in pixels.
title_font_size: u16 = 22,
/// Values, defaults, and hints next to controls, in pixels.
small_font_size: u16 = 13,

text: Color = .{ 0.9, 0.91, 0.93, 1 },
text_dim: Color = .{ 0.55, 0.58, 0.64, 1 },
/// Text the widget refuses, such as a number out of range.
text_invalid: Color = .{ 1.0, 0.45, 0.4, 1 },
/// Text on an `accent` background.
text_on_accent: Color = .{ 0.05, 0.05, 0.06, 1 },

/// Behind a screen's content.
panel: Color = .{ 0.06, 0.065, 0.08, 0.96 },
panel_border: Color = .{ 0.2, 0.23, 0.3, 1 },
/// A control at rest: button, field, track, drop-down.
control: Color = .{ 0.13, 0.14, 0.18, 1 },
control_hovered: Color = .{ 0.18, 0.2, 0.26, 1 },
control_pressed: Color = .{ 0.1, 0.11, 0.14, 1 },
/// What is on or chosen: a toggle that is on, a slider's fill, the open tab.
accent: Color = .{ 1.0, 0.6, 0.15, 1 },
accent_hovered: Color = .{ 1.0, 0.7, 0.35, 1 },
/// A slider's or toggle's knob.
knob: Color = .{ 0.95, 0.95, 0.97, 1 },
/// The outline of a focused field.
focus: Color = .{ 1.0, 0.6, 0.15, 1 },
caret: Color = .{ 1.0, 0.85, 0.5, 1 },
/// Behind selected text.
selection: Color = .{ 0.04, 0.12, 0.32, 1 },
tooltip: Color = .{ 0.02, 0.02, 0.03, 0.97 },

/// Corner radius of controls, in pixels.
control_radius: f32 = 20,
/// Corner radius of panels, drop-down lists, and tooltips, in pixels.
panel_radius: f32 = 20,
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

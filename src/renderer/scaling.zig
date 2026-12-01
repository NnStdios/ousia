//! Where the game's content goes in the window: the scaling settings, the
//! rectangles they produce, and the mapping of window points back to
//! content pixels. Pure arithmetic; the backend turns a `Placement` into a
//! viewport (sharp) or a blit (fixed).

const std = @import("std");
const DrawList = @import("DrawList.zig");

/// A size in pixels.
pub const Size = struct {
    width: u32,
    height: u32,
};

/// A rectangle in whole pixels, origin top-left, +Y down.
pub const Rect = struct {
    x: u32,
    y: u32,
    width: u32,
    height: u32,

    /// Covers all of `size`.
    pub fn full(size: Size) Rect {
        return .{ .x = 0, .y = 0, .width = size.width, .height = size.height };
    }
};

/// How the content is fitted into the window. Values are stable (cvars store them).
pub const Mode = enum(u8) {
    /// Fills the window; the aspect ratio is ignored.
    stretch = 0,
    /// As large as fits with the aspect kept; black bars fill the rest.
    fit = 1,
    /// One content pixel per window pixel, centred; black bars when smaller,
    /// the middle part shown when larger.
    center = 2,
    /// Like `fit`, but only whole-number scales, so every content pixel is
    /// the same size. Falls back to `fit` when the content is larger than the window.
    integer = 3,
};

/// How many pixels the content is drawn with. Values are stable (cvars store them).
pub const Resolution = enum(u8) {
    /// At the window's resolution inside the placed rectangle: the content
    /// size is only a coordinate space, and nothing is resampled.
    sharp = 0,
    /// At the content size, then scaled into the placed rectangle with `Filter`.
    fixed = 1,
};

/// How `fixed` content is resampled. Values are stable (cvars store them).
pub const Filter = enum(u8) {
    nearest = 0,
    linear = 1,
};

/// The scaling settings a game or player picks.
pub const Scaling = struct {
    /// Null follows the window, like any other application.
    content_size: ?Size = null,
    mode: Mode = .fit,
    resolution: Resolution = .sharp,
    filter: Filter = .linear,

    /// The content size for a window of `window` pixels.
    pub fn contentSize(scaling: Scaling, window: Size) Size {
        return scaling.content_size orelse window;
    }
};

/// The part of the content shown and where it lands in the window.
pub const Placement = struct {
    /// Content pixels shown.
    src: Rect,
    /// Window pixels covered; everything else is a black bar.
    dst: Rect,

    /// Whether `dst` leaves part of a `window`-sized window uncovered.
    pub fn hasBars(placement: Placement, window: Size) bool {
        return !std.meta.eql(placement.dst, Rect.full(window));
    }

    /// Whether showing `src` in `dst` changes its size, so `fixed` needs a scaling pass.
    pub fn resamples(placement: Placement) bool {
        return placement.src.width != placement.dst.width or placement.src.height != placement.dst.height;
    }

    /// The content point under window pixel `point`, or null over the bars
    /// or outside the window. Relative mouse motion should not go through this.
    pub fn toContent(placement: Placement, point: [2]f32) ?[2]f32 {
        const dst = placement.dst;
        const src = placement.src;
        const x = mapAxis(point[0], dst.x, dst.width, src.x, src.width) orelse return null;
        const y = mapAxis(point[1], dst.y, dst.height, src.y, src.height) orelse return null;
        return .{ x, y };
    }

    /// `clip` (content pixels; null is everything) in whole window pixels
    /// inside `dst`, rounded outwards. Empty when nothing of it is shown.
    pub fn scissor(placement: Placement, clip: ?DrawList.Rect) Rect {
        const rect = clip orelse return placement.dst;
        const src = placement.src;
        const dst = placement.dst;
        const scale_x = ratio(dst.width, src.width);
        const scale_y = ratio(dst.height, src.height);
        const x0 = toWindow(rect.x, src.x, dst.x, scale_x, .down);
        const y0 = toWindow(rect.y, src.y, dst.y, scale_y, .down);
        const x1 = toWindow(rect.x + rect.width, src.x, dst.x, scale_x, .up);
        const y1 = toWindow(rect.y + rect.height, src.y, dst.y, scale_y, .up);
        const left = std.math.clamp(x0, f(dst.x), f(dst.x + dst.width));
        const top = std.math.clamp(y0, f(dst.y), f(dst.y + dst.height));
        const right = std.math.clamp(x1, left, f(dst.x + dst.width));
        const bottom = std.math.clamp(y1, top, f(dst.y + dst.height));
        return .{
            .x = @intFromFloat(left),
            .y = @intFromFloat(top),
            .width = @intFromFloat(right - left),
            .height = @intFromFloat(bottom - top),
        };
    }
};

/// Places `content` in `window` by `mode`. Both sizes must be nonzero.
/// Leftover odd pixels go to the right and bottom bars.
pub fn place(content: Size, window: Size, mode: Mode) Placement {
    std.debug.assert(content.width > 0 and content.height > 0 and window.width > 0 and window.height > 0);
    return switch (mode) {
        .stretch => .{ .src = .full(content), .dst = .full(window) },
        .fit => .{ .src = .full(content), .dst = centered(fitSize(content, window), window) },
        .center => centerPlacement(content, window),
        .integer => {
            const scale = @min(window.width / content.width, window.height / content.height);
            if (scale == 0) return place(content, window, .fit);
            const size: Size = .{ .width = content.width * scale, .height = content.height * scale };
            return .{ .src = .full(content), .dst = centered(size, window) };
        },
    };
}

/// The largest size with `content`'s aspect inside `window`, rounded to whole pixels.
fn fitSize(content: Size, window: Size) Size {
    const cw: u64 = content.width;
    const ch: u64 = content.height;
    const ww: u64 = window.width;
    const wh: u64 = window.height;
    if (ww * ch <= wh * cw) {
        const height = (ch * ww + cw / 2) / cw;
        return .{ .width = window.width, .height = @intCast(@max(1, @min(height, wh))) };
    }
    const width = (cw * wh + ch / 2) / ch;
    return .{ .width = @intCast(@max(1, @min(width, ww))), .height = window.height };
}

fn centered(size: Size, window: Size) Rect {
    return .{
        .x = (window.width - size.width) / 2,
        .y = (window.height - size.height) / 2,
        .width = size.width,
        .height = size.height,
    };
}

fn centerPlacement(content: Size, window: Size) Placement {
    const width = @min(content.width, window.width);
    const height = @min(content.height, window.height);
    return .{
        .src = .{ .x = (content.width - width) / 2, .y = (content.height - height) / 2, .width = width, .height = height },
        .dst = .{ .x = (window.width - width) / 2, .y = (window.height - height) / 2, .width = width, .height = height },
    };
}

fn mapAxis(value: f32, dst_start: u32, dst_len: u32, src_start: u32, src_len: u32) ?f32 {
    const offset = value - f(dst_start);
    if (!(offset >= 0 and offset < f(dst_len))) return null;
    return f(src_start) + offset * f(src_len) / f(dst_len);
}

fn toWindow(value: f32, src_start: u32, dst_start: u32, scale: f32, comptime round: enum { down, up }) f32 {
    const mapped = f(dst_start) + (value - f(src_start)) * scale;
    return switch (round) {
        .down => @floor(mapped),
        .up => @ceil(mapped),
    };
}

fn ratio(numerator: u32, denominator: u32) f32 {
    return f(numerator) / f(denominator);
}

fn f(value: u32) f32 {
    return @floatFromInt(value);
}

const testing = std.testing;
const content_4_3: Size = .{ .width = 1024, .height = 768 };
const window_16_9: Size = .{ .width = 1920, .height = 1080 };

test "stretch covers the whole window with the whole content" {
    const p = place(content_4_3, window_16_9, .stretch);
    try testing.expectEqual(Rect.full(content_4_3), p.src);
    try testing.expectEqual(Rect.full(window_16_9), p.dst);
    try testing.expect(!p.hasBars(window_16_9));
}

test "fit pillarboxes 4:3 in 16:9 and letterboxes 16:9 in 4:3" {
    const pillar = place(content_4_3, window_16_9, .fit);
    try testing.expectEqual(Rect{ .x = 240, .y = 0, .width = 1440, .height = 1080 }, pillar.dst);
    try testing.expectEqual(Rect.full(content_4_3), pillar.src);
    try testing.expect(pillar.hasBars(window_16_9));

    const letter = place(.{ .width = 1600, .height = 900 }, .{ .width = 1024, .height = 768 }, .fit);
    try testing.expectEqual(Rect{ .x = 0, .y = 96, .width = 1024, .height = 576 }, letter.dst);
}

test "fit with odd sizes rounds and puts the spare pixel on the right" {
    const p = place(.{ .width = 4, .height = 3 }, .{ .width = 101, .height = 50 }, .fit);
    // 4:3 at height 50 is 66.67 wide, rounded to 67; 34 spare pixels split 17/17.
    try testing.expectEqual(Rect{ .x = 17, .y = 0, .width = 67, .height = 50 }, p.dst);
    const odd = place(.{ .width = 10, .height = 10 }, .{ .width = 25, .height = 10 }, .fit);
    try testing.expectEqual(Rect{ .x = 7, .y = 0, .width = 10, .height = 10 }, odd.dst);
}

test "fit shrinks content larger than the window" {
    const p = place(.{ .width = 3840, .height = 2160 }, .{ .width = 1280, .height = 1024 }, .fit);
    try testing.expectEqual(Rect{ .x = 0, .y = 152, .width = 1280, .height = 720 }, p.dst);
    try testing.expect(p.resamples());
}

test "center shows content 1:1 with bars when smaller" {
    const p = place(content_4_3, window_16_9, .center);
    try testing.expectEqual(Rect.full(content_4_3), p.src);
    try testing.expectEqual(Rect{ .x = 448, .y = 156, .width = 1024, .height = 768 }, p.dst);
    try testing.expect(!p.resamples());
}

test "center crops the middle of content larger than the window" {
    const p = place(.{ .width = 2000, .height = 500 }, .{ .width = 1001, .height = 800 }, .center);
    try testing.expectEqual(Rect{ .x = 499, .y = 0, .width = 1001, .height = 500 }, p.src);
    try testing.expectEqual(Rect{ .x = 0, .y = 150, .width = 1001, .height = 500 }, p.dst);
    try testing.expect(!p.resamples());
}

test "integer uses the largest whole scale and falls back to fit when too large" {
    const p = place(.{ .width = 640, .height = 360 }, .{ .width = 2560, .height = 1200 }, .integer);
    try testing.expectEqual(Rect{ .x = 320, .y = 60, .width = 1920, .height = 1080 }, p.dst);
    const exact = place(.{ .width = 640, .height = 360 }, .{ .width = 1280, .height = 720 }, .integer);
    try testing.expect(!exact.hasBars(.{ .width = 1280, .height = 720 }));
    const too_big = place(.{ .width = 2000, .height = 1000 }, .{ .width = 1000, .height = 1000 }, .integer);
    try testing.expectEqual(place(.{ .width = 2000, .height = 1000 }, .{ .width = 1000, .height = 1000 }, .fit), too_big);
}

test "content that matches the window places identically in every mode" {
    for ([_]Mode{ .stretch, .fit, .center, .integer }) |mode| {
        const p = place(window_16_9, window_16_9, mode);
        try testing.expectEqual(Rect.full(window_16_9), p.src);
        try testing.expectEqual(Rect.full(window_16_9), p.dst);
    }
}

test "toContent maps window pixels into content and rejects the bars" {
    const p = place(content_4_3, window_16_9, .fit);
    try testing.expectEqual(@as(?[2]f32, .{ 0, 0 }), p.toContent(.{ 240, 0 }));
    try testing.expectEqual(@as(?[2]f32, .{ 512, 384 }), p.toContent(.{ 960, 540 }));
    try testing.expect(p.toContent(.{ 239.9, 500 }) == null);
    try testing.expect(p.toContent(.{ 1680, 500 }) == null);
    try testing.expect(p.toContent(.{ 1000, 1080 }) == null);
    try testing.expect(p.toContent(.{ 1000, -1 }) == null);
    try testing.expect(p.toContent(.{ std.math.nan(f32), 10 }) == null);
    const last = p.toContent(.{ 1679.9, 1079.9 }).?;
    try testing.expect(last[0] < 1024 and last[1] < 768);
}

test "toContent adds the cropped offset in center mode" {
    const p = place(.{ .width = 2000, .height = 500 }, .{ .width = 1001, .height = 800 }, .center);
    try testing.expectEqual(@as(?[2]f32, .{ 499, 0 }), p.toContent(.{ 0, 150 }));
    try testing.expect(p.toContent(.{ 0, 149 }) == null);
}

test "scissor maps content clips into the placed rectangle and cuts them to it" {
    const p = place(content_4_3, window_16_9, .fit);
    try testing.expectEqual(p.dst, p.scissor(null));
    // Content is scaled by 1440/1024 = 1.40625 and shifted right by 240.
    try testing.expectEqual(Rect{ .x = 240, .y = 0, .width = 141, .height = 141 }, p.scissor(.{ .x = 0, .y = 0, .width = 100, .height = 100 }));
    try testing.expectEqual(Rect{ .x = 240, .y = 0, .width = 0, .height = 0 }, p.scissor(.{ .x = -50, .y = -50, .width = 10, .height = 10 }));
    try testing.expectEqual(Rect{ .x = 1539, .y = 0, .width = 141, .height = 1080 }, p.scissor(.{ .x = 924, .y = -100, .width = 500, .height = 2000 }));
}

test "scissor rounds partly covered pixels outwards and cuts to the target" {
    const p = place(.{ .width = 800, .height = 600 }, .{ .width = 800, .height = 600 }, .stretch);
    try testing.expectEqual(Rect{ .x = 10, .y = 20, .width = 31, .height = 41 }, p.scissor(.{ .x = 10.5, .y = 20, .width = 30, .height = 40.2 }));
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 50, .height = 600 }, p.scissor(.{ .x = -100, .y = -5, .width = 150, .height = 1000 }));
    try testing.expectEqual(Rect{ .x = 800, .y = 100, .width = 0, .height = 10 }, p.scissor(.{ .x = 900, .y = 100, .width = 50, .height = 10 }));
    try testing.expectEqual(Rect{ .x = 10, .y = 10, .width = 0, .height = 0 }, p.scissor(.{ .x = 10, .y = 10, .width = -5, .height = 0 }));
}

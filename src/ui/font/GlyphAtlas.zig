//! Glyphs rasterised on first use and cached in coverage textures (pages),
//! keyed by face, pixel size, and glyph index.
//!
//! Growth and eviction: a full page adds another, up to `max_pages`, so
//! nothing already cached moves. When every page is full, glyphs that do
//! not fit are skipped for the rest of that frame; the next `beginFrame`
//! forgets every glyph and refills the same pages from the top, so text
//! drawn from then on re-rasterises what it uses. Pages are never freed
//! before `deinit`.

const std = @import("std");
const core = @import("core");
const renderer = @import("renderer");
const FontFace = @import("FontFace.zig");
const FontSet = @import("FontSet.zig");
const ShelfPacker = @import("ShelfPacker.zig");

const log = core.log;
const Renderer = renderer.Renderer;
const Texture = renderer.Texture;
const Rect = renderer.DrawList.Rect;

/// Owns its pages, cache, and packers; it borrows the faces. Free
/// with `deinit`. Main thread only, like the renderer it uploads through.
pub const GlyphAtlas = @This();

/// The width and height of each page, in pixels: 1 MiB of coverage.
pub const page_size = 1024;
/// Pages created before the atlas starts evicting instead.
pub const max_pages = 4;
/// The largest glyph a page holds, in pixels each way.
pub const max_glyph_size = page_size - 2 * padding;
/// Empty pixels around every glyph, so linear filtering never blends neighbours.
const padding = 1;

/// Failures that stop text drawing; the reason is logged before returning.
pub const Error = std.mem.Allocator.Error || Renderer.TextureError || Renderer.TextureUpdateError;

/// One cached glyph at one size.
pub const Glyph = struct {
    /// The page holding it; null for glyphs with nothing to draw (spaces).
    texture: ?Texture,
    /// Its part of `texture`, 0..1 from the page's top-left.
    uv: Rect,
    width: u16,
    height: u16,
    /// From the pen position to the bitmap's left edge, +X right, in pixels.
    left: i16,
    /// From the baseline up to the bitmap's top edge, in pixels.
    top: i16,
};

const Key = struct {
    face: FontSet.FaceId,
    size: u16,
    glyph: u32,
};

/// Where `place` put a glyph.
const Placement = struct {
    page: u32,
    rect: ShelfPacker.Rect,
};

gpa: std.mem.Allocator,
fonts: *const FontSet,
packers: std.ArrayList(ShelfPacker) = .empty,
/// One per packer, created when the packer is first used.
pages: std.ArrayList(Texture) = .empty,
glyphs: std.AutoHashMapUnmanaged(Key, Glyph) = .empty,
/// Set when a glyph did not fit in any page; `beginFrame` then evicts.
full: bool = false,
/// One glyph's coverage with its rows packed tight, for the upload.
scratch: std.ArrayList(u8) = .empty,

/// An empty atlas for the faces in `fonts`, which must outlive it; pages
/// are created as glyphs need them.
pub fn init(gpa: std.mem.Allocator, fonts: *const FontSet) GlyphAtlas {
    return .{ .gpa = gpa, .fonts = fonts };
}

/// Destroys the pages through `gfx` and frees the cache.
pub fn deinit(atlas: *GlyphAtlas, gfx: *Renderer) void {
    for (atlas.pages.items) |page| gfx.destroyTexture(page);
    atlas.freeCpu();
}

fn freeCpu(atlas: *GlyphAtlas) void {
    for (atlas.packers.items) |*packer| packer.deinit();
    atlas.packers.deinit(atlas.gpa);
    atlas.pages.deinit(atlas.gpa);
    atlas.glyphs.deinit(atlas.gpa);
    atlas.scratch.deinit(atlas.gpa);
}

/// Call before drawing a frame's text: evicts every glyph if the last
/// frame ran out of room (see the file comment).
pub fn beginFrame(atlas: *GlyphAtlas) void {
    if (!atlas.full) return;
    log.info(.ui, "glyph atlas full ({d} pages), evicting every glyph", .{atlas.pages.items.len});
    atlas.evict();
}

/// The glyph `index` of `face_id` at `size` pixels, rasterised and queued
/// for upload on first use. Null when it cannot be drawn this frame (the
/// atlas is full); glyphs that fail to rasterise are cached as empty.
pub fn glyph(atlas: *GlyphAtlas, gfx: *Renderer, face_id: FontSet.FaceId, size: u16, index: u32) Error!?Glyph {
    const key: Key = .{ .face = face_id, .size = size, .glyph = index };
    if (atlas.glyphs.get(key)) |cached| return cached;
    if (atlas.full) return null;
    try atlas.glyphs.ensureUnusedCapacity(atlas.gpa, 1);

    const rendered = atlas.fonts.get(face_id).render(index, size) catch {
        atlas.glyphs.putAssumeCapacity(key, empty);
        return empty;
    };
    if (rendered.width == 0 or rendered.height == 0 or rendered.width > max_glyph_size or rendered.height > max_glyph_size) {
        if (rendered.width > max_glyph_size or rendered.height > max_glyph_size) {
            log.warn(.ui, "glyph {d} at {d} px is {d}x{d}, larger than an atlas page", .{ index, size, rendered.width, rendered.height });
        }
        atlas.glyphs.putAssumeCapacity(key, empty);
        return empty;
    }

    const placed = try atlas.place(rendered.width, rendered.height) orelse {
        atlas.full = true;
        return null;
    };
    const page = try atlas.readyPage(gfx, placed.page);
    try atlas.upload(gfx, page, placed.rect, rendered);
    const cached: Glyph = .{
        .texture = page,
        .uv = uvRect(placed.rect),
        .width = @intCast(rendered.width),
        .height = @intCast(rendered.height),
        .left = std.math.lossyCast(i16, rendered.left),
        .top = std.math.lossyCast(i16, rendered.top),
    };
    atlas.glyphs.putAssumeCapacity(key, cached);
    return cached;
}

/// Finds room for a `width` x `height` glyph: the first page with space,
/// else a new page while fewer than `max_pages` exist, else null.
fn place(atlas: *GlyphAtlas, width: u32, height: u32) std.mem.Allocator.Error!?Placement {
    for (atlas.packers.items, 0..) |*packer, page| {
        if (try packer.pack(width, height)) |rect| return .{ .page = @intCast(page), .rect = rect };
    }
    if (atlas.packers.items.len == max_pages) return null;
    try atlas.packers.append(atlas.gpa, .init(atlas.gpa, page_size, page_size, padding));
    const page = atlas.packers.items.len - 1;
    const rect = try atlas.packers.items[page].pack(width, height) orelse unreachable; // an empty page fits any glyph up to max_glyph_size
    return .{ .page = @intCast(page), .rect = rect };
}

fn evict(atlas: *GlyphAtlas) void {
    atlas.glyphs.clearRetainingCapacity();
    for (atlas.packers.items) |*packer| packer.reset();
    atlas.full = false;
}

/// The texture for page `page`, created (cleared to no coverage) on first use.
fn readyPage(atlas: *GlyphAtlas, gfx: *Renderer, page: u32) Error!Texture {
    if (page < atlas.pages.items.len) return atlas.pages.items[page];
    errdefer {
        atlas.packers.items[page].deinit();
        atlas.packers.shrinkRetainingCapacity(page);
    }
    try atlas.pages.ensureUnusedCapacity(atlas.gpa, 1);
    const blank = try atlas.gpa.alloc(u8, page_size * page_size);
    defer atlas.gpa.free(blank);
    @memset(blank, 0);
    const texture = try gfx.createTexture(.{
        .width = page_size,
        .height = page_size,
        .format = .r8_coverage,
        .levels = &.{blank},
        .name = "glyph atlas page",
    });
    atlas.pages.appendAssumeCapacity(texture);
    return texture;
}

fn upload(atlas: *GlyphAtlas, gfx: *Renderer, page: Texture, rect: ShelfPacker.Rect, rendered: FontFace.Glyph) Error!void {
    atlas.scratch.clearRetainingCapacity();
    try atlas.scratch.ensureTotalCapacity(atlas.gpa, rendered.width * rendered.height);
    for (0..rendered.height) |row| {
        atlas.scratch.appendSliceAssumeCapacity(rendered.pixels[row * rendered.pitch ..][0..rendered.width]);
    }
    try gfx.updateTexture(page, .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height }, atlas.scratch.items);
}

const empty: Glyph = .{ .texture = null, .uv = .{ .x = 0, .y = 0, .width = 0, .height = 0 }, .width = 0, .height = 0, .left = 0, .top = 0 };

fn uvRect(rect: ShelfPacker.Rect) Rect {
    const size: f32 = page_size;
    return .{
        .x = @as(f32, @floatFromInt(rect.x)) / size,
        .y = @as(f32, @floatFromInt(rect.y)) / size,
        .width = @as(f32, @floatFromInt(rect.width)) / size,
        .height = @as(f32, @floatFromInt(rect.height)) / size,
    };
}

const testing = std.testing;
const no_fonts: FontSet = .init(testing.allocator);

test "the atlas grows a page at a time up to its limit, then refuses until evicted" {
    var atlas: GlyphAtlas = .init(testing.allocator, &no_fonts);
    defer atlas.freeCpu();
    const big = page_size / 2 - 12;
    const per_page = 4;
    for (0..max_pages * per_page) |i| {
        const placed = (try atlas.place(big, big)).?;
        try testing.expectEqual(@as(u32, @intCast(i / per_page)), placed.page);
    }
    try testing.expectEqual(@as(usize, max_pages), atlas.packers.items.len);
    try testing.expectEqual(@as(?Placement, null), try atlas.place(big, big));

    atlas.full = true;
    atlas.glyphs.putNoClobber(testing.allocator, .{ .face = @fromBackingInt(@intCast(0)), .size = 12, .glyph = 1 }, empty) catch unreachable;
    atlas.beginFrame();
    try testing.expect(!atlas.full);
    try testing.expectEqual(@as(u32, 0), atlas.glyphs.count());
    const again = (try atlas.place(big, big)).?;
    try testing.expectEqual(@as(u32, 0), again.page);
    try testing.expectEqual(@as(usize, max_pages), atlas.packers.items.len);
}

test "small glyphs fill gaps in earlier pages before later ones" {
    var atlas: GlyphAtlas = .init(testing.allocator, &no_fonts);
    defer atlas.freeCpu();
    _ = (try atlas.place(max_glyph_size, max_glyph_size - 40)).?;
    try testing.expectEqual(@as(u32, 1), (try atlas.place(max_glyph_size, 64)).?.page);
    try testing.expectEqual(@as(u32, 0), (try atlas.place(16, 16)).?.page);
}

test "uv rectangles map page pixels to 0..1" {
    const uv = uvRect(.{ .x = 512, .y = 256, .width = 64, .height = 1024 });
    try testing.expectEqual(@as(f32, 0.5), uv.x);
    try testing.expectEqual(@as(f32, 0.25), uv.y);
    try testing.expectEqual(@as(f32, 0.0625), uv.width);
    try testing.expectEqual(@as(f32, 1), uv.height);
}

//! Turns a `Frame`'s passes into what the GPU should do: which passes to
//! draw at all, which to draw together, what each target must keep, and how
//! few images the targets need. Pure, so it is tested without a GPU.

const std = @import("std");
const DrawList = @import("DrawList.zig");
const Frame = @import("Frame.zig");
const Texture = @import("Texture.zig");
const Shader = @import("Shader.zig");
const scaling = @import("scaling.zig");

const Target = Frame.Target;

/// Where a frame ends up.
pub const View = struct {
    /// The window's drawable pixels.
    window: scaling.Size,
    /// What draw lists are laid out in.
    content: scaling.Size,
    /// The part of the content shown, and where in the window.
    placement: scaling.Placement,
    /// Draws at the content's size and scales the result into the window.
    scaled: bool,
    /// Whether the window has an image to draw into; without one, only what
    /// leaves the frame another way is drawn (`Frame.keep` and `Frame.show`).
    has_window: bool = true,

    /// The pixels of a target of scale 1.
    pub fn baseSize(view: View) scaling.Size {
        return if (view.scaled) view.content else .{ .width = view.placement.dst.width, .height = view.placement.dst.height };
    }

    /// The pixels of a target described by `size`.
    pub fn extent(view: View, size: Frame.Size) scaling.Size {
        switch (size) {
            .pixels => |pixels| return pixels,
            .scale => |scale| {
                const base = view.baseSize();
                return .{ .width = scaled1(base.width, scale), .height = scaled1(base.height, scale) };
            },
        }
    }

    fn scaled1(pixels: u32, scale: f32) u32 {
        return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(pixels)) * scale))));
    }

    /// How content is laid out in an offscreen target described by `size`.
    pub fn layout(view: View, size: Frame.Size) Layout {
        const pixels = view.extent(size);
        return switch (size) {
            .pixels => .{ .content = pixels, .placement = .{ .src = .full(pixels), .dst = .full(pixels) } },
            .scale => .{
                .content = view.content,
                .placement = .{ .src = if (view.scaled) .full(view.content) else view.placement.src, .dst = .full(pixels) },
            },
        };
    }
};

/// The content drawn into a target, and the part of it that lands where.
pub const Layout = struct {
    content: scaling.Size,
    placement: scaling.Placement,
};

/// What a rendering does with what its target held.
pub const Load = enum { clear, load, dont_care };

/// Passes drawn together, between which nothing has to wait.
pub const Group = struct {
    /// Passes `first..first + count`, the dead ones among them not drawn.
    first: u32,
    count: u32,
    color: Target,
    depth: ?Target,
    color_load: Load,
    depth_load: Load,
    color_store: bool,
    depth_store: bool,
    /// Copies its pass's read target into `color`; the loads and stores mean nothing.
    copy: bool,
    /// Copies `color` out of the frame (`Frame.KeepPass`, `Frame.ShowPass`); the loads and stores mean nothing.
    keep: bool = false,
};

/// What an image must be like; targets with equal ones can share it.
pub const ImageDesc = struct {
    format: Frame.Format,
    size: scaling.Size,
    /// Only ever drawn into, so it need not be readable.
    private: bool,
};

/// No image: the target is unused, or is the window's own.
pub const no_image = std.math.maxInt(u32);

/// Owns its arrays; free with `deinit`. Reuse it across frames.
pub const Plan = struct {
    gpa: std.mem.Allocator,
    groups: std.ArrayList(Group) = .empty,
    /// Per pass, whether anything needs it.
    live: std.ArrayList(bool) = .empty,
    /// Per target, its image in `images`, or `no_image`.
    target_images: std.ArrayList(u32) = .empty,
    images: std.ArrayList(ImageDesc) = .empty,
    /// The screen is drawn into an image of its own, copied to the window at the end.
    own_screen: bool = false,
    /// Per target, while planning.
    uses: std.ArrayList(Use) = .empty,
    /// Per image, whether a target holds it, while planning.
    taken: std.ArrayList(bool) = .empty,

    /// The groups a target is used in.
    const Use = struct {
        needed: bool = false,
        first: u32 = no_image,
        last: u32 = 0,
        read: bool = false,
    };

    pub fn init(gpa: std.mem.Allocator) Plan {
        return .{ .gpa = gpa };
    }

    pub fn deinit(plan: *Plan) void {
        plan.groups.deinit(plan.gpa);
        plan.live.deinit(plan.gpa);
        plan.target_images.deinit(plan.gpa);
        plan.images.deinit(plan.gpa);
        plan.uses.deinit(plan.gpa);
        plan.taken.deinit(plan.gpa);
    }

    /// Replaces the plan with one for `frame`.
    pub fn build(plan: *Plan, frame: *const Frame, view: View) std.mem.Allocator.Error!void {
        plan.groups.clearRetainingCapacity();
        plan.images.clearRetainingCapacity();
        plan.taken.clearRetainingCapacity();
        try plan.uses.resize(plan.gpa, frame.targets.items.len);
        @memset(plan.uses.items, .{});
        try plan.target_images.resize(plan.gpa, frame.targets.items.len);
        @memset(plan.target_images.items, no_image);
        try plan.findLive(frame, view);
        plan.own_screen = view.scaled or plan.screenNeedsImage(frame, view);
        try plan.group(frame, view);
        plan.findUses(frame);
        plan.setStores();
        try plan.assignImages(frame, view);
    }

    /// Whether `pass` draws.
    pub fn isLive(plan: *const Plan, pass: usize) bool {
        return plan.live.items[pass];
    }

    /// The image of `wanted`, or null for the window's own.
    pub fn imageOf(plan: *const Plan, wanted: Target) ?u32 {
        const image = plan.target_images.items[wanted.index];
        return if (image == no_image) null else image;
    }

    /// Backwards from the screen: a pass is live if something after it needs its output.
    fn findLive(plan: *Plan, frame: *const Frame, view: View) std.mem.Allocator.Error!void {
        const uses = plan.uses.items;
        if (uses.len > 0) uses[Target.screen.index].needed = view.has_window;
        try plan.live.resize(plan.gpa, frame.passes.items.len);
        var i = frame.passes.items.len;
        while (i > 0) {
            i -= 1;
            const pass = &frame.passes.items[i];
            const depth_needed = if (pass.depth) |depth| uses[depth.index].needed else false;
            const is_live = pass.keeps() or uses[pass.output.index].needed or depth_needed;
            plan.live.items[i] = is_live;
            if (!is_live) continue;
            uses[pass.output.index].needed = !pass.overwrites();
            // What is in the depth already decides what this pass shows.
            if (pass.depth) |depth| uses[depth.index].needed = true;
            for (pass.readTargets()) |read| uses[read.index].needed = true;
        }
    }

    /// The window's image can be neither read nor drawn into with a depth
    /// of another size, which a given depth is when there are bars.
    fn screenNeedsImage(plan: *const Plan, frame: *const Frame, view: View) bool {
        const bars = view.placement.hasBars(view.window);
        for (frame.passes.items, plan.live.items) |*pass, is_live| {
            if (!is_live) continue;
            for (pass.readTargets()) |read| if (read == Target.screen) return true;
            const depth = pass.depth orelse continue;
            if (bars and pass.output == Target.screen and frame.targetInfo(depth).private_to == null) return true;
        }
        return false;
    }

    fn group(plan: *Plan, frame: *const Frame, view: View) std.mem.Allocator.Error!void {
        const bars = !plan.own_screen and view.placement.hasBars(view.window);
        for (frame.passes.items, 0..) |*pass, i| {
            if (!plan.live.items[i]) continue;
            if (plan.groups.items.len > 0) {
                const last = &plan.groups.items[plan.groups.items.len - 1];
                if (joins(last, pass, frame)) {
                    if (last.depth == null) if (pass.depth) |depth| {
                        last.depth = depth;
                        last.depth_load = plan.startDepth(depth);
                    };
                    last.count = @intCast(i + 1 - last.first);
                    continue;
                }
            }
            const overwrites = pass.overwrites() and !(bars and pass.output == Target.screen);
            const begun = plan.begin(pass.output);
            try plan.groups.append(plan.gpa, .{
                .first = @intCast(i),
                .count = 1,
                .color = pass.output,
                .depth = pass.depth,
                .color_load = if (overwrites) .dont_care else if (begun) .load else .clear,
                .depth_load = if (pass.depth) |depth| plan.startDepth(depth) else .dont_care,
                .color_store = true,
                .depth_store = true,
                .copy = pass.work == .copy,
                .keep = pass.keeps(),
            });
        }
    }

    /// Whether `pass` can be drawn in the same rendering as `last`.
    fn joins(last: *const Group, pass: *const Frame.Pass, frame: *const Frame) bool {
        if (last.copy or last.keep or pass.work == .copy or pass.keeps() or last.color != pass.output) return false;
        if (last.depth) |depth| {
            if (pass.depth) |other| if (other != depth) return false;
            // Kept out of renderings with depth, so a full-screen shader needs one pipeline less.
            if (pass.work == .fullscreen) return false;
            for (pass.readTargets()) |read| if (read == depth) return false;
        } else if (pass.depth) |depth| {
            for (frame.passes.items[last.first..][0..last.count]) |*earlier| {
                if (earlier.work == .fullscreen) return false;
                for (earlier.readTargets()) |read| if (read == depth) return false;
            }
        }
        return true;
    }

    fn startDepth(plan: *Plan, depth: Target) Load {
        return if (plan.begin(depth)) .load else .clear;
    }

    /// Whether `wanted` was already drawn into, from now on true.
    fn begin(plan: *Plan, wanted: Target) bool {
        const entry = &plan.uses.items[wanted.index];
        // The first use is only a mark until `findUses` fills it in.
        const begun = entry.first != no_image;
        entry.first = 0;
        return begun;
    }

    fn findUses(plan: *Plan, frame: *const Frame) void {
        @memset(plan.uses.items, .{});
        for (plan.groups.items, 0..) |group_, g| {
            const index: u32 = @intCast(g);
            plan.use(group_.color, index, false);
            if (group_.depth) |depth| plan.use(depth, index, false);
            for (frame.passes.items[group_.first..][0..group_.count], group_.first..) |*pass, i| {
                if (!plan.live.items[i]) continue;
                for (pass.readTargets()) |read| plan.use(read, index, true);
            }
        }
    }

    fn use(plan: *Plan, wanted: Target, index: u32, read: bool) void {
        const entry = &plan.uses.items[wanted.index];
        entry.first = @min(entry.first, index);
        entry.last = @max(entry.last, index);
        entry.read = entry.read or read;
    }

    fn setStores(plan: *Plan) void {
        for (plan.groups.items, 0..) |*group_, g| {
            group_.color_store = group_.color == Target.screen or plan.uses.items[group_.color.index].last > g;
            group_.depth_store = if (group_.depth) |depth| plan.uses.items[depth.index].last > g else false;
        }
    }

    fn assignImages(plan: *Plan, frame: *const Frame, view: View) std.mem.Allocator.Error!void {
        for (0..plan.groups.items.len) |g| {
            for (plan.uses.items, frame.targets.items, 0..) |entry, info, t| {
                if (entry.first != g) continue;
                if (t == Target.screen.index and !plan.own_screen) continue;
                plan.target_images.items[t] = try plan.takeImage(plan.imageDesc(info, entry, view));
            }
            for (plan.uses.items, plan.target_images.items) |entry, image| {
                if (image != no_image and entry.last == g) plan.taken.items[image] = false;
            }
        }
    }

    fn imageDesc(plan: *const Plan, info: Frame.TargetInfo, entry: Use, view: View) ImageDesc {
        const on_window = if (info.private_to) |color| color == Target.screen and !plan.own_screen else false;
        return .{
            .format = info.desc.format,
            .size = if (on_window) view.window else view.extent(info.desc.size),
            .private = info.private_to != null and !entry.read,
        };
    }

    fn takeImage(plan: *Plan, desc: ImageDesc) std.mem.Allocator.Error!u32 {
        for (plan.images.items, plan.taken.items, 0..) |image, *taken, i| {
            if (taken.* or !std.meta.eql(image, desc)) continue;
            taken.* = true;
            return @intCast(i);
        }
        try plan.images.append(plan.gpa, desc);
        try plan.taken.append(plan.gpa, true);
        return @intCast(plan.images.items.len - 1);
    }
};

const testing = std.testing;
const test_shader: Shader = .{ .handle = .{ .id = 1 } };
const test_size: scaling.Size = .{ .width = 1600, .height = 900 };
const plain_view: View = .{
    .window = test_size,
    .content = test_size,
    .placement = .{ .src = .full(test_size), .dst = .full(test_size) },
    .scaled = false,
};
const barred_view: View = .{
    .window = test_size,
    .content = .{ .width = 400, .height = 300 },
    .placement = .{ .src = .full(.{ .width = 400, .height = 300 }), .dst = .{ .x = 200, .y = 0, .width = 1200, .height = 900 } },
    .scaled = false,
};

/// A frame, a list to draw, and a plan, for tests.
const Fixture = struct {
    frame: Frame,
    list: DrawList,
    plan: Plan,

    fn init() Fixture {
        return .{ .frame = .init(testing.allocator), .list = .init(testing.allocator), .plan = .init(testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.frame.deinit();
        f.list.deinit();
        f.plan.deinit();
    }

    fn scene(f: *Fixture, color: Target, depth: ?Target) !void {
        try f.frame.scene(.{ .list = &f.list, .color = color, .depth = depth });
    }

    fn quads(f: *Fixture, into: Target) !void {
        try f.frame.quads(.{ .list = &f.list, .into = into });
    }

    fn effect(f: *Fixture, read: []const Target, into: Target) !void {
        try f.frame.fullscreen(.{ .shader = test_shader, .read = read, .into = into });
    }
};

test "the plain frame is one rendering straight into the window, its depth thrown away" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.scene(.screen, null);
    try f.quads(.screen);
    try f.plan.build(&f.frame, plain_view);

    try testing.expectEqual(1, f.plan.groups.items.len);
    const group = f.plan.groups.items[0];
    try testing.expectEqual(2, group.count);
    try testing.expectEqual(Load.clear, group.color_load);
    try testing.expectEqual(Load.clear, group.depth_load);
    try testing.expect(group.color_store and !group.depth_store);
    try testing.expectEqual(null, f.plan.imageOf(.screen));
    try testing.expectEqualSlices(ImageDesc, &.{.{ .format = .depth, .size = test_size, .private = true }}, f.plan.images.items);
}

test "a 2D frame needs no images" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.quads(.screen);
    try f.plan.build(&f.frame, plain_view);
    try testing.expectEqual(0, f.plan.images.items.len);
    try testing.expectEqual(null, f.plan.groups.items[0].depth);
}

test "passes nothing needs are skipped, and so is what only they read" {
    var f: Fixture = .init();
    defer f.deinit();
    const unused = try f.frame.target(.{});
    const replaced = try f.frame.target(.{});
    try f.scene(unused, null);
    try f.effect(&.{unused}, replaced);
    try f.quads(.screen);
    try f.effect(&.{}, replaced);
    try f.effect(&.{replaced}, .screen);
    try f.plan.build(&f.frame, plain_view);
    try testing.expectEqualSlices(bool, &.{ false, false, false, true, true }, f.plan.live.items);
    try testing.expectEqual(1, f.plan.images.items.len);
}

test "the effect and the UI share a rendering that keeps nothing of what was there" {
    var f: Fixture = .init();
    defer f.deinit();
    const color = try f.frame.target(.{});
    try f.scene(color, null);
    try f.effect(&.{color}, .screen);
    try f.quads(.screen);
    try f.plan.build(&f.frame, plain_view);
    try testing.expectEqual(2, f.plan.groups.items.len);
    try testing.expectEqual(Load.dont_care, f.plan.groups.items[1].color_load);
    try testing.expectEqual(2, f.plan.groups.items[1].count);
    try testing.expect(f.plan.groups.items[0].color_store and !f.plan.groups.items[0].depth_store);
}

test "depth is kept only when something later uses it" {
    var f: Fixture = .init();
    defer f.deinit();
    const color = try f.frame.target(.{});
    const depth = try f.frame.target(.{ .format = .depth });
    const result = try f.frame.target(.{});
    try f.scene(color, depth);
    try f.effect(&.{ color, depth }, result);
    try f.scene(result, depth);
    try f.effect(&.{result}, .screen);
    try f.plan.build(&f.frame, plain_view);
    const groups = f.plan.groups.items;
    try testing.expectEqual(4, groups.len);
    try testing.expect(groups[0].depth_store);
    try testing.expectEqual(Load.load, groups[2].depth_load);
    try testing.expectEqual(Load.load, groups[2].color_load);
    try testing.expect(!groups[2].depth_store);
}

test "a scene drawn into nothing that is read stays live for its depth" {
    var f: Fixture = .init();
    defer f.deinit();
    const color = try f.frame.target(.{});
    const depth = try f.frame.target(.{ .format = .depth });
    try f.scene(color, depth);
    try f.effect(&.{depth}, .screen);
    try f.plan.build(&f.frame, plain_view);
    try testing.expect(f.plan.isLive(0));
    try testing.expect(!f.plan.groups.items[0].color_store and f.plan.groups.items[0].depth_store);
}

test "targets that are not needed at once share an image, and others never do" {
    var f: Fixture = .init();
    defer f.deinit();
    const a = try f.frame.target(.{});
    const b = try f.frame.target(.{});
    const c = try f.frame.target(.{});
    const half = try f.frame.target(.{ .size = .{ .scale = 0.5 } });
    try f.effect(&.{}, a);
    try f.effect(&.{a}, b);
    try f.effect(&.{b}, half);
    try f.effect(&.{half}, c);
    try f.effect(&.{c}, .screen);
    try f.plan.build(&f.frame, plain_view);
    try testing.expect(f.plan.imageOf(a).? != f.plan.imageOf(b).?);
    try testing.expectEqual(f.plan.imageOf(a), f.plan.imageOf(c));
    try testing.expectEqual(3, f.plan.images.items.len);
    try testing.expectEqual(scaling.Size{ .width = 800, .height = 450 }, f.plan.images.items[f.plan.imageOf(half).?].size);
}

test "a pass kept in a cubemap is drawn though nothing in the frame reads it" {
    var f: Fixture = .init();
    defer f.deinit();
    const face = try f.frame.target(.{ .size = .{ .pixels = .{ .width = 64, .height = 64 } } });
    const unused = try f.frame.target(.{});
    const cube: Texture = .{ .handle = .{ .id = 5 } };
    try f.scene(face, null);
    try f.frame.keep(.{ .from = face, .into = cube, .face = .negative_z });
    try f.scene(unused, null);
    try f.quads(.screen);
    try f.plan.build(&f.frame, plain_view);
    try testing.expectEqualSlices(bool, &.{ true, true, false, true }, f.plan.live.items);
    try testing.expectEqual(3, f.plan.groups.items.len);
    try testing.expect(f.plan.groups.items[1].keep and !f.plan.groups.items[1].copy);
    try testing.expectEqual(face, f.plan.groups.items[1].color);
}

test "without a window only what is shown elsewhere is drawn" {
    var f: Fixture = .init();
    defer f.deinit();
    const eye_size: scaling.Size = .{ .width = 64, .height = 64 };
    const eye = try f.frame.target(.{ .format = .color, .size = .{ .pixels = eye_size } });
    try f.frame.scene(.{ .list = &f.list, .color = eye });
    try f.frame.show(.{ .from = eye, .into = .{ .handle = 1, .size = eye_size } });
    try f.frame.quads(.{ .list = &f.list, .into = .screen });
    try testing.expect(f.frame.showsElsewhere());
    var view = plain_view;
    try f.plan.build(&f.frame, view);
    try testing.expectEqual(@as(usize, 3), f.plan.groups.items.len);
    try testing.expect(f.plan.groups.items[1].keep);
    view.has_window = false;
    try f.plan.build(&f.frame, view);
    try testing.expectEqual(@as(usize, 2), f.plan.groups.items.len);
    try testing.expect(!f.plan.isLive(2));
}

test "reading a target between two draws into it splits them" {
    var f: Fixture = .init();
    defer f.deinit();
    const color = try f.frame.target(.{});
    try f.quads(color);
    const before = try f.frame.copy(color);
    try f.quads(color);
    try f.effect(&.{ color, before }, .screen);
    try f.plan.build(&f.frame, plain_view);
    const groups = f.plan.groups.items;
    try testing.expectEqual(4, groups.len);
    try testing.expect(groups[1].copy and groups[0].color_store);
    try testing.expectEqual(Load.load, groups[2].color_load);
    try testing.expect(f.plan.imageOf(before).? != f.plan.imageOf(color).?);
}

test "scenes keeping depth to themselves do not join, and scenes sharing it do" {
    var f: Fixture = .init();
    defer f.deinit();
    const depth = try f.frame.target(.{ .format = .depth });
    try f.scene(.screen, depth);
    try f.scene(.screen, depth);
    try f.scene(.screen, null);
    try f.plan.build(&f.frame, plain_view);
    try testing.expectEqual(2, f.plan.groups.items.len);
    try testing.expectEqual(Load.clear, f.plan.groups.items[1].depth_load);
    try testing.expectEqual(Load.load, f.plan.groups.items[1].color_load);
}

test "2D before a scene joins it and leaves its depth clear" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.quads(.screen);
    try f.scene(.screen, null);
    try f.plan.build(&f.frame, plain_view);
    try testing.expectEqual(1, f.plan.groups.items.len);
    try testing.expect(f.plan.groups.items[0].depth != null);
    try testing.expectEqual(Load.clear, f.plan.groups.items[0].depth_load);
}

test "the screen gets an image of its own when it is read, or bars meet a given depth" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.quads(.screen);
    const below = try f.frame.copy(.screen);
    try f.effect(&.{below}, .screen);
    try f.plan.build(&f.frame, plain_view);
    try testing.expect(f.plan.own_screen and f.plan.imageOf(.screen) != null);

    f.frame.reset(.{ 0, 0, 0, 1 });
    const depth = try f.frame.target(.{ .format = .depth });
    try f.scene(.screen, depth);
    try f.plan.build(&f.frame, plain_view);
    try testing.expect(!f.plan.own_screen);
    try f.plan.build(&f.frame, barred_view);
    try testing.expect(f.plan.own_screen);
    try testing.expectEqual(scaling.Size{ .width = 1200, .height = 900 }, f.plan.images.items[f.plan.imageOf(depth).?].size);
}

test "over bars, a replacing effect still clears and a private depth covers the window" {
    var f: Fixture = .init();
    defer f.deinit();
    const color = try f.frame.target(.{});
    try f.scene(color, null);
    try f.effect(&.{color}, .screen);
    try f.scene(.screen, null);
    try f.plan.build(&f.frame, barred_view);
    const groups = f.plan.groups.items;
    try testing.expectEqual(Load.clear, groups[1].color_load);
    try testing.expectEqual(test_size, f.plan.images.items[f.plan.imageOf(groups[2].depth.?).?].size);
    try testing.expectEqual(scaling.Size{ .width = 1200, .height = 900 }, f.plan.images.items[f.plan.imageOf(color).?].size);
}

test "sizes follow the content, never reaching nothing" {
    try testing.expectEqual(scaling.Size{ .width = 1, .height = 1 }, plain_view.extent(.{ .scale = 0.0001 }));
    var scaled = barred_view;
    scaled.scaled = true;
    try testing.expectEqual(scaling.Size{ .width = 200, .height = 150 }, scaled.extent(.{ .scale = 0.5 }));
    const own = plain_view.layout(.{ .pixels = .{ .width = 64, .height = 32 } });
    try testing.expectEqual(scaling.Size{ .width = 64, .height = 32 }, own.content);
}

test "planning again replaces the plan" {
    var f: Fixture = .init();
    defer f.deinit();
    const color = try f.frame.target(.{});
    try f.scene(color, null);
    try f.effect(&.{color}, .screen);
    try f.plan.build(&f.frame, plain_view);
    f.frame.reset(.{ 0, 0, 0, 1 });
    try f.plan.build(&f.frame, plain_view);
    try testing.expectEqual(0, f.plan.groups.items.len);
    try testing.expectEqual(0, f.plan.images.items.len);
}

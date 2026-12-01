//! Turns a draw list into one instance array and the few draw calls that
//! cover it. Every texture is reachable from one shader (bindless), so a
//! new batch starts only where the clip rectangle or the shader changes. CPU only: the
//! backend copies `instances` to the GPU and records one draw per batch.

const std = @import("std");
const DrawList = @import("DrawList.zig");
const Shader = @import("Shader.zig");
const Texture = @import("Texture.zig");

/// Owns its instance and batch storage; free with `deinit`. Reuse it across
/// frames, so steady frames allocate nothing. One thread at a time.
pub const Batcher2d = @This();

/// One quad; must match `InstanceInput` in `shaders/quad.slang`.
pub const Instance = extern struct {
    /// Content pixels, origin top-left, +Y down.
    position: [2]f32,
    size: [2]f32,
    uv_position: [2]f32,
    uv_size: [2]f32,
    color: DrawList.Color,
    /// The texture's descriptor slot.
    texture: u32,
    /// `DrawList.CornerRadius.power`, clamped to its range.
    corner_power: f32,
    /// Top-left, top-right, bottom-right, bottom-left; each at most half
    /// the shorter side.
    corner_radius: [4]f32,
    /// Left, right, top, bottom outline widths; all zero fills the shape.
    border: [4]f32,
    rotation: f32,
    flags: Flags,
    params: [4]f32,
};

/// Must match the flags in `shaders/ousia_quad.slang`.
pub const Flags = packed struct(u32) {
    nearest: bool = false,
    additive: bool = false,
    _: u30 = 0,
};

/// Consecutive quads drawn with the same clip and shader.
pub const Batch = struct {
    first_instance: u32,
    instance_count: u32,
    /// Content pixels; null draws anywhere.
    clip: ?DrawList.Rect,
    shader: ?Shader = null,
};

/// Two triangles, no index buffer; the shader places each quad's corners.
pub const vertices_per_quad = 6;

gpa: std.mem.Allocator,
/// The last `build`'s quads, in draw-list order.
instances: std.ArrayList(Instance) = .empty,
/// The last `build`'s batches, in drawing order; together they cover `instances`.
batches: std.ArrayList(Batch) = .empty,

/// An empty batcher.
pub fn init(gpa: std.mem.Allocator) Batcher2d {
    return .{ .gpa = gpa };
}

/// Frees the instance and batch storage.
pub fn deinit(batcher: *Batcher2d) void {
    batcher.instances.deinit(batcher.gpa);
    batcher.batches.deinit(batcher.gpa);
}

/// Replaces `instances` and `batches` with `list`'s quads; see `append`.
pub fn build(batcher: *Batcher2d, list: *const DrawList, slots: anytype) std.mem.Allocator.Error!void {
    batcher.reset();
    _ = try batcher.append(list, slots);
}

/// Forgets every quad, keeping the memory.
pub fn reset(batcher: *Batcher2d) void {
    batcher.instances.clearRetainingCapacity();
    batcher.batches.clearRetainingCapacity();
}

/// The batches of one appended list: `batches[first..][0..count]`.
pub const Range = struct {
    first: u32,
    count: u32,
};

/// Adds `list`'s quads, under its backdrops, as batches of their own.
/// `slots` maps a quad's texture to its descriptor slot: it needs a method
/// `textureIndex(slots, ?Texture) u32` (null is the white texture).
pub fn append(batcher: *Batcher2d, list: *const DrawList, slots: anytype) std.mem.Allocator.Error!Range {
    const first_batch: u32 = @intCast(batcher.batches.items.len);
    const first_instance = batcher.instances.items.len;
    try batcher.instances.ensureUnusedCapacity(batcher.gpa, list.quads.items.len);
    for (list.quads.items) |quad| {
        try batcher.extendBatch(first_batch, quad.clip, quad.shader);
        const half_size: [2]f32 = .{ @abs(quad.rect.width) / 2, @abs(quad.rect.height) / 2 };
        batcher.instances.appendAssumeCapacity(.{
            .position = .{ quad.rect.x, quad.rect.y },
            .size = .{ quad.rect.width, quad.rect.height },
            .uv_position = .{ quad.uv.x, quad.uv.y },
            .uv_size = .{ quad.uv.width, quad.uv.height },
            .color = quad.color,
            .texture = slots.textureIndex(quad.texture),
            .corner_power = std.math.clamp(quad.corner_radius.power, DrawList.CornerRadius.power_min, DrawList.CornerRadius.power_max),
            .corner_radius = cornerRadius(quad.corner_radius, half_size),
            .border = borderWidths(quad.border),
            .rotation = quad.rotation,
            .flags = .{ .nearest = quad.filter == .nearest, .additive = quad.blend == .additive },
            .params = quad.params,
        });
    }
    const added = batcher.instances.items[first_instance..];
    for (list.backdrops.items) |backdrop| applyBackdrop(added, backdrop);
    return .{ .first = first_batch, .count = @intCast(batcher.batches.items.len - first_batch) };
}

fn applyBackdrop(instances: []Instance, backdrop: DrawList.Backdrop) void {
    switch (backdrop.effect) {
        .dim => |strength| for (instances[0..backdrop.first_quad]) |*instance| {
            for (instance.color[0..3]) |*channel| channel.* *= 1 - strength;
        },
    }
}

/// The shader's distance field needs radii no larger than the shorter half side.
fn cornerRadius(radius: DrawList.CornerRadius, half_size: [2]f32) [4]f32 {
    const limit = @min(half_size[0], half_size[1]);
    var out: [4]f32 = .{ radius.top_left, radius.top_right, radius.bottom_right, radius.bottom_left };
    for (&out) |*r| r.* = std.math.clamp(r.*, 0, limit);
    return out;
}

fn borderWidths(border: ?DrawList.BorderWidth) [4]f32 {
    const width = border orelse return .{ 0, 0, 0, 0 };
    return .{ @max(width.left, 0), @max(width.right, 0), @max(width.top, 0), @max(width.bottom, 0) };
}

/// Counts one more quad in the last batch, or starts a batch when the clip or
/// shader changes or there is none from `first_batch` on.
fn extendBatch(batcher: *Batcher2d, first_batch: u32, clip: ?DrawList.Rect, shader: ?Shader) std.mem.Allocator.Error!void {
    if (batcher.batches.items.len > first_batch) {
        const last = &batcher.batches.items[batcher.batches.items.len - 1];
        if (sameClip(last.clip, clip) and sameShader(last.shader, shader)) {
            last.instance_count += 1;
            return;
        }
    }
    try batcher.batches.append(batcher.gpa, .{
        .first_instance = @intCast(batcher.instances.items.len),
        .instance_count = 1,
        .clip = clip,
        .shader = shader,
    });
}

fn sameShader(a: ?Shader, b: ?Shader) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x.handle.id == y.handle.id;
}

fn sameClip(a: ?DrawList.Rect, b: ?DrawList.Rect) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.meta.eql(x, y);
}

/// Gives every texture slot 7, and white slot 0.
const TestSlots = struct {
    fn textureIndex(_: TestSlots, texture: ?Texture) u32 {
        return if (texture == null) 0 else 7;
    }
};

const test_texture: Texture = .{ .handle = .{ .id = 1 } };

test "an empty list builds no instances and no batches" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});
    try std.testing.expectEqual(0, batcher.instances.items.len);
    try std.testing.expectEqual(0, batcher.batches.items.len);
}

test "solid and textured quads share one batch when the clip does not change" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    try list.quad(.{ .x = 10, .y = 20, .width = 30, .height = 40 }, .{ 1, 0, 0, 1 });
    try list.texturedQuad(.{ .x = 0, .y = 0, .width = 8, .height = 8 }, test_texture, .{ .x = 0.5, .y = 0, .width = 0.5, .height = 0.25 }, .{ 1, 1, 1, 1 });
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});

    try std.testing.expectEqual(1, batcher.batches.items.len);
    try std.testing.expectEqual(Batch{ .first_instance = 0, .instance_count = 2, .clip = null }, batcher.batches.items[0]);
    const v = batcher.instances.items;
    try std.testing.expectEqual(2, v.len);
    try std.testing.expectEqual([2]f32{ 10, 20 }, v[0].position);
    try std.testing.expectEqual([2]f32{ 30, 40 }, v[0].size);
    try std.testing.expectEqual(0, v[0].texture);
    try std.testing.expectEqual(7, v[1].texture);
    try std.testing.expectEqual([2]f32{ 0.5, 0 }, v[1].uv_position);
    try std.testing.expectEqual([2]f32{ 0.5, 0.25 }, v[1].uv_size);
}

test "a new batch starts at every clip change and only there" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const a: DrawList.Rect = .{ .x = 0, .y = 0, .width = 100, .height = 100 };
    const b: DrawList.Rect = .{ .x = 50, .y = 0, .width = 100, .height = 100 };
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try list.quad(r, .{ 1, 1, 1, 1 });
    list.setClip(a);
    try list.quad(r, .{ 1, 1, 1, 1 });
    try list.texturedQuad(r, test_texture, .full_uv, .{ 1, 1, 1, 1 });
    list.setClip(b);
    try list.quad(r, .{ 1, 1, 1, 1 });
    list.setClip(a);
    try list.quad(r, .{ 1, 1, 1, 1 });
    list.setClip(null);
    try list.quad(r, .{ 1, 1, 1, 1 });
    try list.quad(r, .{ 1, 1, 1, 1 });

    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});
    const want = [_]Batch{
        .{ .first_instance = 0, .instance_count = 1, .clip = null },
        .{ .first_instance = 1, .instance_count = 2, .clip = a },
        .{ .first_instance = 3, .instance_count = 1, .clip = b },
        .{ .first_instance = 4, .instance_count = 1, .clip = a },
        .{ .first_instance = 5, .instance_count = 2, .clip = null },
    };
    try std.testing.expectEqualSlices(Batch, &want, batcher.batches.items);
    try std.testing.expectEqual(7, batcher.instances.items.len);
}

test "building again replaces the previous frame and keeps its memory" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    for (0..4) |_| try list.quad(r, .{ 1, 1, 1, 1 });
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});
    const capacity = batcher.instances.capacity;

    list.reset(.{ 0, 0, 0, 1 });
    try list.quad(r, .{ 1, 1, 1, 1 });
    try batcher.build(&list, TestSlots{});
    try std.testing.expectEqual(1, batcher.instances.items.len);
    try std.testing.expectEqual(1, batcher.batches.items.len);
    try std.testing.expectEqual(1, batcher.batches.items[0].instance_count);
    try std.testing.expectEqual(capacity, batcher.instances.capacity);
}

test "rounded quads and borders carry their shape, radii reduced to fit" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    try list.quad(.{ .x = 0, .y = 0, .width = 8, .height = 8 }, .{ 1, 1, 1, 1 });
    try list.roundedQuad(.{ .x = 10, .y = 20, .width = 100, .height = 30 }, .{ 1, 1, 1, 1 }, .{ .top_left = 4, .top_right = 40, .bottom_right = -2, .bottom_left = 15 });
    var squircle: DrawList.CornerRadius = .all(6);
    squircle.power = 40;
    try list.border(.{ .x = 0, .y = 0, .width = 50, .height = 50 }, .{ 1, 1, 1, 1 }, squircle, .{ .left = 1, .right = 2, .top = 3, .bottom = 4 });
    try list.border(.{ .x = 0, .y = 0, .width = 50, .height = 50 }, .{ 1, 1, 1, 1 }, .all(6), .{});
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});

    const v = batcher.instances.items;
    try std.testing.expectEqual(3, v.len);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, v[0].corner_radius);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, v[0].border);
    try std.testing.expectEqual([4]f32{ 4, 15, 0, 15 }, v[1].corner_radius);
    try std.testing.expectEqual(2, v[1].corner_power);
    try std.testing.expectEqual([4]f32{ 1, 2, 3, 4 }, v[2].border);
    try std.testing.expectEqual([4]f32{ 6, 6, 6, 6 }, v[2].corner_radius);
    try std.testing.expectEqual(DrawList.CornerRadius.power_max, v[2].corner_power);
    try std.testing.expectEqual(1, batcher.batches.items.len);
}

test "a dim darkens the quads before it and leaves their alpha and the quads after it" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try list.quad(r, .{ 1, 0.5, 0, 0.25 });
    try list.backdrop(.{ .dim = 0.5 });
    try list.quad(r, .{ 1, 1, 1, 1 });
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});

    try std.testing.expectEqual(DrawList.Color{ 0.5, 0.25, 0, 0.25 }, batcher.instances.items[0].color);
    try std.testing.expectEqual(DrawList.Color{ 1, 1, 1, 1 }, batcher.instances.items[1].color);
    try std.testing.expectEqual(1, batcher.batches.items.len);
}

test "dims in a row multiply, on quads and on the scene" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    list.clear_color = .{ 1, 1, 1, 1 };
    try list.quad(r, .{ 1, 1, 1, 1 });
    try list.backdrop(.{ .dim = 0.5 });
    try list.backdrop(.{ .dim = 0.5 });
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});

    try std.testing.expectEqual(0.25, batcher.instances.items[0].color[0]);
    try std.testing.expectEqual(0.25, list.sceneBrightness());
    try std.testing.expectEqual(DrawList.Color{ 0.25, 0.25, 0.25, 1 }, list.dimmedClearColor());
}

test "a new batch starts where the shader changes, and other differences share one" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const water: Shader = .{ .handle = .{ .id = 1 } };
    const fire: Shader = .{ .handle = .{ .id = 2 } };
    try list.addQuad(.{ .rect = r, .color = @splat(1) });
    try list.addQuad(.{ .rect = r, .color = @splat(1), .rotation = 1, .blend = .additive, .filter = .nearest });
    for ([_]Shader{ water, water, fire }) |shader| {
        try list.addQuad(.{ .rect = r, .color = @splat(1), .shader = shader, .params = .{ 1, 2, 3, 4 } });
    }
    try list.addQuad(.{ .rect = r, .color = @splat(1) });
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    try batcher.build(&list, TestSlots{});

    const want = [_]Batch{
        .{ .first_instance = 0, .instance_count = 2, .clip = null },
        .{ .first_instance = 2, .instance_count = 2, .clip = null, .shader = water },
        .{ .first_instance = 4, .instance_count = 1, .clip = null, .shader = fire },
        .{ .first_instance = 5, .instance_count = 1, .clip = null },
    };
    try std.testing.expectEqualSlices(Batch, &want, batcher.batches.items);
    try std.testing.expectEqual(1, batcher.instances.items[1].rotation);
    try std.testing.expectEqual(3, @as(u32, @bitCast(batcher.instances.items[1].flags)));
    try std.testing.expectEqual([4]f32{ 1, 2, 3, 4 }, batcher.instances.items[4].params);
}

test "an added quad takes the list's clip unless it has its own" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const own: DrawList.Rect = .{ .x = 5, .y = 5, .width = 2, .height = 2 };
    list.setClip(r);
    try list.addQuad(.{ .rect = r, .color = @splat(1) });
    try list.addQuad(.{ .rect = r, .color = @splat(1), .clip = own });
    try std.testing.expectEqual(r, list.quads.items[0].clip.?);
    try std.testing.expectEqual(own, list.quads.items[1].clip.?);
}

test "reset stops clipping" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    list.setClip(.{ .x = 0, .y = 0, .width = 4, .height = 4 });
    list.reset(.{ 0, 0, 0, 1 });
    try list.quad(.{ .x = 0, .y = 0, .width = 1, .height = 1 }, .{ 1, 1, 1, 1 });
    try std.testing.expectEqual(null, list.quads.items[0].clip);
}

test "lists appended one after another keep their own batches and backdrops" {
    var list = DrawList.init(std.testing.allocator);
    defer list.deinit();
    const r: DrawList.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    try list.quad(r, .{ 1, 1, 1, 1 });
    try list.backdrop(.{ .dim = 0.5 });
    try list.quad(r, .{ 1, 1, 1, 1 });
    var batcher = init(std.testing.allocator);
    defer batcher.deinit();
    const first = try batcher.append(&list, TestSlots{});
    const second = try batcher.append(&list, TestSlots{});

    try std.testing.expectEqual(Range{ .first = 0, .count = 1 }, first);
    try std.testing.expectEqual(Range{ .first = 1, .count = 1 }, second);
    try std.testing.expectEqual(Batch{ .first_instance = 2, .instance_count = 2, .clip = null }, batcher.batches.items[1]);
    for (batcher.instances.items, [_]f32{ 0.5, 1, 0.5, 1 }) |instance, red| try std.testing.expectEqual(red, instance.color[0]);
}

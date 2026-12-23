//! Decides which textures a file's materials need: an image of one flat
//! value becomes a number, single values share textures, up to four in each,
//! and opacity goes in the base colour's alpha.

const std = @import("std");
const core = @import("core");
const mipmaps = @import("mipmaps.zig");
const relief = @import("relief.zig");
const texture_import = @import("texture_import.zig");
const material_textures = @import("material_textures.zig");
const MaterialList = @import("MaterialList.zig");
const format = core.material_format;
const Pixels = texture_import.Pixels;

/// What deciding needs to know of an image.
pub const Stats = struct {
    width: u32,
    height: u32,
    /// Per channel, its value when every pixel has the same.
    flat: [4]?u8,

    pub fn of(pixels: Pixels) Stats {
        var flat: [4]?u8 = undefined;
        for (&flat, pixels.rgba[0..4]) |*channel, byte| channel.* = byte;
        var i: usize = 4;
        while (i < pixels.rgba.len) : (i += 4) {
            for (&flat, pixels.rgba[i..][0..4]) |*channel, byte| {
                if (channel.* != byte) channel.* = null;
            }
        }
        return .{ .width = pixels.width, .height = pixels.height, .flat = flat };
    }
};

/// One channel of an image.
pub const Ref = struct {
    /// Index into `Images.images`.
    image: u32,
    channel: format.Channel,
    conversion: Conversion = .keep,
};

pub const Conversion = enum { keep, to_linear, to_srgb };

/// How to make one texture.
pub const Recipe = struct {
    color_space: mipmaps.ColorSpace,
    wrap_u: format.Wrap,
    wrap_v: format.Wrap,
    /// Per channel, what fills it; null is all 255, which changes nothing it multiplies.
    channels: [4]?Ref,
    /// Makes it the horizons of the normal map in `channels` instead.
    horizons: ?Horizons = null,

    pub const Horizons = struct {
        directions: relief.Directions,
        /// The normal's.
        scale: f32,
    };

    /// The images it is made of, each once, in `buffer`.
    pub fn images(recipe: Recipe, buffer: *[4]u32) []u32 {
        var count: usize = 0;
        for (recipe.channels) |channel| {
            const image = (channel orelse continue).image;
            if (std.mem.indexOfScalar(u32, buffer[0..count], image) != null) continue;
            buffer[count] = image;
            count += 1;
        }
        return buffer[0..count];
    }

    /// Its pixels, as large as its largest image unless they are horizons, from
    /// every image's `decoded` pixels, of which it only reads its own. The
    /// result is allocated with `allocator`.
    pub fn make(recipe: Recipe, allocator: std.mem.Allocator, decoded: []const ?Pixels) error{OutOfMemory}!Pixels {
        var buffer: [4]u32 = undefined;
        if (recipe.horizons) |wanted| {
            const normals = decoded[recipe.images(&buffer)[0]].?;
            return relief.horizons(allocator, normals, wanted.scale, recipe.wrap_u, recipe.wrap_v, wanted.directions);
        }
        var width: u32 = 1;
        var height: u32 = 1;
        for (recipe.images(&buffer)) |image| {
            width = @max(width, decoded[image].?.width);
            height = @max(height, decoded[image].?.height);
        }
        const rgba = try allocator.alloc(u8, @as(usize, width) * height * 4);
        @memset(rgba, 255);
        for (recipe.channels, 0..) |channel, lane| {
            const ref = channel orelse continue;
            const source: Plane = .{ .pixels = decoded[ref.image].?, .channel = @backingInt(ref.channel), .wrap_u = recipe.wrap_u, .wrap_v = recipe.wrap_v };
            for (0..height) |y| {
                for (0..width) |x| {
                    rgba[(y * width + x) * 4 + lane] = convertByte(source.sample(x, y, width, height), ref.conversion);
                }
            }
        }
        return .{ .width = width, .height = height, .rgba = rgba };
    }
};

/// One channel of an image, read at the pixels of a texture at least as large.
const Plane = struct {
    pixels: Pixels,
    channel: usize,
    wrap_u: format.Wrap,
    wrap_v: format.Wrap,

    fn sample(plane: Plane, x: usize, y: usize, width: u32, height: u32) u8 {
        if (plane.pixels.width == width and plane.pixels.height == height) return plane.texel(x, y);
        const u = Blend.of(x, width, plane.pixels.width, plane.wrap_u);
        const v = Blend.of(y, height, plane.pixels.height, plane.wrap_v);
        const top = std.math.lerp(plane.float(u.first, v.first), plane.float(u.second, v.first), u.share);
        const bottom = std.math.lerp(plane.float(u.first, v.second), plane.float(u.second, v.second), u.share);
        return @intFromFloat(@round(std.math.lerp(top, bottom, v.share)));
    }

    fn float(plane: Plane, x: usize, y: usize) f32 {
        return @floatFromInt(plane.texel(x, y));
    }

    fn texel(plane: Plane, x: usize, y: usize) u8 {
        return plane.pixels.rgba[(y * plane.pixels.width + x) * 4 + plane.channel];
    }
};

/// The two texels of a smaller image around one of a larger one's, on one axis.
const Blend = struct {
    first: usize,
    second: usize,
    share: f32,

    fn of(at: usize, size: u32, source_size: u32, wrap: format.Wrap) Blend {
        const scale = @as(f32, @floatFromInt(source_size)) / @as(f32, @floatFromInt(size));
        const position = (@as(f32, @floatFromInt(at)) + 0.5) * scale - 0.5;
        const floor = @floor(position);
        const first: i64 = @intFromFloat(floor);
        return .{ .first = edge(first, source_size, wrap), .second = edge(first + 1, source_size, wrap), .share = position - floor };
    }

    /// Only ever one texel past either end; a mirrored image repeats its edge there.
    fn edge(at: i64, size: u32, wrap: format.Wrap) usize {
        return @intCast(switch (wrap) {
            .repeat => @mod(at, size),
            .clamp, .mirror => std.math.clamp(at, 0, size - 1),
        });
    }
};

fn convertByte(byte: u8, conversion: Conversion) u8 {
    const value = @as(f32, @floatFromInt(byte)) / 255;
    return switch (conversion) {
        .keep => byte,
        .to_linear => @intFromFloat(@round(mipmaps.srgbToLinear(value) * 255)),
        .to_srgb => @intFromFloat(@round(mipmaps.linearToSrgb(value) * 255)),
    };
}

/// A file's materials reading the textures of `recipes`.
pub const Plan = struct {
    /// Its sections, `strings` included.
    set: format.Set,
    /// One per `set.textures`.
    recipes: []const Recipe,
};

/// Plans the textures of `set`, whose texture indices are `images.uses`, with
/// an entry of `stats` per image. Their paths are in `folder`. Everything is
/// allocated with `arena`.
pub fn plan(arena: std.mem.Allocator, set: format.Set, images: material_textures.Images, stats: []const Stats, folder: []const u8) error{OutOfMemory}!Plan {
    var planner: Planner = .{ .arena = arena, .set = set, .images = images, .stats = stats, .folder = folder };
    for (0..set.materials.len) |i| try planner.addMaterial(.of(set, i));
    return planner.finish();
}

const Planner = struct {
    arena: std.mem.Allocator,
    set: format.Set,
    images: material_textures.Images,
    stats: []const Stats,
    folder: []const u8,
    list: MaterialList = .{},
    recipes: std.ArrayList(Recipe) = .empty,

    fn addMaterial(planner: *Planner, unpacked: MaterialList.Description) error{OutOfMemory}!void {
        var d = unpacked;
        if (d.material.alpha_mode == .@"opaque") d.material.geometry_opacity.texture = format.none;
        planner.flatten(&d.material);
        inline for (format.optional_parts) |part| planner.flatten(&@field(d, part.index));
        if (!d.material.emission_luminance.used()) d.material.emission_color.texture = format.none;
        if (!d.material.specular_roughness_anisotropy.used()) d.material.geometry_tangent.texture = format.none;
        if (!d.coat.roughness_anisotropy.used()) d.coat.tangent.texture = format.none;

        try planner.addHorizons(&d.material);

        var values: std.ArrayList(*format.Value) = .empty;
        if (try planner.addBaseColor(&d.material)) try values.append(planner.arena, &d.material.geometry_opacity);
        try planner.addImages(&d.material, &values);
        inline for (format.optional_parts) |part| {
            const element = &@field(d, part.index);
            if (element.weight.used()) try planner.addImages(element, &values);
        }
        try planner.addValues(&d.material, values.items);
        try planner.list.append(planner.arena, d);
    }

    /// Turns every image of one value `part` reads into a number.
    fn flatten(planner: *const Planner, part: anytype) void {
        const info = @typeInfo(@TypeOf(part.*)).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const field = &@field(part, name);
            switch (Field) {
                format.Value => if (planner.flatLane(field.texture, @backingInt(field.channel))) |flat| {
                    field.* = .of(field.value * flat);
                },
                format.Color => if (planner.flatColor(field.texture)) |flat| {
                    field.texture = format.none;
                    for (&field.value, flat) |*channel, f| channel.* *= f;
                },
                format.Normal => if (planner.flatNormal(field.texture)) {
                    field.* = .{};
                },
                format.Tangent => if (planner.flatDirection(field.texture)) |radians| {
                    field.* = .{ .rotation = field.rotation + radians };
                },
                else => {},
            }
        }
    }

    /// The linear value all of a channel has.
    fn flatLane(planner: *const Planner, texture: u32, lane: usize) ?f32 {
        if (texture == format.none) return null;
        const use = planner.images.uses[texture];
        const byte = planner.stats[use.image].flat[lane] orelse return null;
        const value = @as(f32, @floatFromInt(byte)) / 255;
        return if (use.color_space == .srgb and lane < 3) mipmaps.srgbToLinear(value) else value;
    }

    fn flatColor(planner: *const Planner, texture: u32) ?[3]f32 {
        var color: [3]f32 = undefined;
        for (&color, 0..) |*channel, lane| channel.* = planner.flatLane(texture, lane) orelse return null;
        return color;
    }

    /// Whether it is a normal map of no bumps; a byte holds no exact 0, so either next to it counts.
    fn flatNormal(planner: *const Planner, texture: u32) bool {
        if (texture == format.none) return false;
        const flat = planner.stats[planner.images.uses[texture].image].flat;
        for (flat[0..2]) |lane| if (lane != 127 and lane != 128) return false;
        return flat[2] != null;
    }

    /// The angle from +U of a direction image that points one way everywhere.
    fn flatDirection(planner: *const Planner, texture: u32) ?f32 {
        if (texture == format.none) return null;
        const flat = planner.stats[planner.images.uses[texture].image].flat;
        const x = flat[0] orelse return null;
        const y = flat[1] orelse return null;
        return std.math.atan2(@as(f32, @floatFromInt(y)) / 127.5 - 1, @as(f32, @floatFromInt(x)) / 127.5 - 1);
    }

    /// Adds the base colour with the opacity in its alpha, or returns that the
    /// opacity, which wraps differently, must go with the other values.
    fn addBaseColor(planner: *Planner, m: *format.Material) error{OutOfMemory}!bool {
        const opacity = m.geometry_opacity.texture;
        const texture = m.base_color.texture;
        if (texture == format.none and opacity == format.none) return false;
        if (opacity == format.none) {
            m.base_color.texture = try planner.addColor(texture, null);
            return false;
        }
        const alpha = planner.valueRef(m.geometry_opacity);
        if (texture == format.none) {
            const use = planner.images.uses[opacity];
            m.base_color.texture = try planner.addRecipe(.{ .color_space = .srgb, .wrap_u = use.wrap_u, .wrap_v = use.wrap_v, .channels = .{ null, null, null, alpha } });
        } else {
            const together = planner.sameWrap(opacity, texture);
            m.base_color.texture = try planner.addColor(texture, if (together) alpha else null);
            if (!together) return true;
        }
        m.geometry_opacity.texture = m.base_color.texture;
        m.geometry_opacity.channel = .a;
        return false;
    }

    /// Adds `part`'s colours and normals, and gathers its values.
    fn addImages(planner: *Planner, part: anytype, values: *std.ArrayList(*format.Value)) error{OutOfMemory}!void {
        const info = @typeInfo(@TypeOf(part.*)).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const field = &@field(part, name);
            const done = comptime std.mem.eql(u8, name, "base_color") or std.mem.eql(u8, name, "geometry_opacity");
            switch (Field) {
                format.Value => if (!done and field.texture != format.none) try values.append(planner.arena, field),
                format.Color => if (!done and field.texture != format.none) {
                    field.texture = try planner.addColor(field.texture, null);
                },
                format.Normal => if (field.texture != format.none) {
                    field.texture = try planner.addNormal(field.texture);
                },
                format.Tangent => if (field.texture != format.none) {
                    field.texture = try planner.addDirection(field.texture);
                },
                else => {},
            }
        }
    }

    fn sameWrap(planner: *const Planner, a: u32, b: u32) bool {
        const uses = planner.images.uses;
        return uses[a].wrap_u == uses[b].wrap_u and uses[a].wrap_v == uses[b].wrap_v;
    }

    fn valueRef(planner: *const Planner, value: format.Value) Ref {
        const use = planner.images.uses[value.texture];
        return .{
            .image = use.image,
            .channel = value.channel,
            .conversion = if (use.color_space == .srgb and value.channel != .a) .to_linear else .keep,
        };
    }

    fn addColor(planner: *Planner, texture: u32, alpha: ?Ref) error{OutOfMemory}!u32 {
        const use = planner.images.uses[texture];
        var recipe: Recipe = .{ .color_space = .srgb, .wrap_u = use.wrap_u, .wrap_v = use.wrap_v, .channels = .{ null, null, null, alpha } };
        for (recipe.channels[0..3], [_]format.Channel{ .r, .g, .b }) |*channel, from| {
            channel.* = .{ .image = use.image, .channel = from, .conversion = if (use.color_space == .linear) .to_srgb else .keep };
        }
        return planner.addRecipe(recipe);
    }

    fn addNormal(planner: *Planner, texture: u32) error{OutOfMemory}!u32 {
        return planner.addRecipe(planner.normalRecipe(texture));
    }

    /// Adds the horizons `m` asks for, of its normal map, which is not added
    /// yet; none when that has no bumps.
    fn addHorizons(planner: *Planner, m: *format.Material) error{OutOfMemory}!void {
        if (m.horizons_even.texture == format.none) return;
        const normal = m.geometry_normal;
        for ([_]*format.Horizons{ &m.horizons_even, &m.horizons_odd }, [_]relief.Directions{ .even, .odd }) |part, directions| {
            part.* = .{};
            if (normal.texture == format.none) continue;
            var recipe = planner.normalRecipe(normal.texture);
            recipe.horizons = .{ .directions = directions, .scale = normal.scale };
            part.texture = try planner.addRecipe(recipe);
        }
    }

    fn normalRecipe(planner: *const Planner, texture: u32) Recipe {
        const use = planner.images.uses[texture];
        var recipe: Recipe = .{ .color_space = .linear, .wrap_u = use.wrap_u, .wrap_v = use.wrap_v, .channels = @splat(null) };
        for (recipe.channels[0..3], [_]format.Channel{ .r, .g, .b }) |*channel, from| channel.* = .{ .image = use.image, .channel = from };
        return recipe;
    }

    /// A direction image's red and green, the only channels it is read by.
    fn addDirection(planner: *Planner, texture: u32) error{OutOfMemory}!u32 {
        const use = planner.images.uses[texture];
        var recipe: Recipe = .{ .color_space = .linear, .wrap_u = use.wrap_u, .wrap_v = use.wrap_v, .channels = @splat(null) };
        for (recipe.channels[0..2], [_]format.Channel{ .r, .g }) |*channel, from| channel.* = .{ .image = use.image, .channel = from };
        return planner.addRecipe(recipe);
    }

    /// Packs a material's remaining values, those that wrap alike together.
    fn addValues(planner: *Planner, m: *format.Material, values: []const *format.Value) error{OutOfMemory}!void {
        var packing: std.ArrayList(Recipe) = .empty;
        var places: std.ArrayList(Place) = .empty;
        const has_reserved = m.specular_roughness.texture != format.none or m.base_metalness.texture != format.none;
        for (values) |value| {
            const use = planner.images.uses[value.texture];
            const channels: Channels = if (value == &m.specular_roughness)
                .roughness
            else if (value == &m.base_metalness)
                .metalness
            else if (has_reserved) .others else .all;
            const place = try findPlace(planner.arena, &packing, use.wrap_u, use.wrap_v, planner.valueRef(value.*), channels);
            try places.append(planner.arena, place);
        }
        const textures = try planner.arena.alloc(u32, packing.items.len);
        for (textures, packing.items) |*texture, recipe| texture.* = try planner.addRecipe(recipe);
        for (values, places.items) |value, place| {
            value.texture = textures[place.texture];
            value.channel = place.channel;
        }
    }

    const Place = struct { texture: usize, channel: format.Channel };

    /// The channels of a material's first texture a value may go in. Those of
    /// roughness and metalness hold nothing else, so what reads one image for
    /// both finds 255 for one that has none.
    const Channels = enum {
        all,
        roughness,
        metalness,
        others,

        fn list(channels: Channels) []const format.Channel {
            return switch (channels) {
                .all => &.{ .r, .g, .b, .a },
                .roughness => &.{.g},
                .metalness => &.{.b},
                .others => &.{ .r, .a },
            };
        }
    };

    /// A channel of one of `packing` for `ref`, adding a texture when there is none.
    fn findPlace(arena: std.mem.Allocator, packing: *std.ArrayList(Recipe), wrap_u: format.Wrap, wrap_v: format.Wrap, ref: Ref, first_channels: Channels) error{OutOfMemory}!Place {
        var channels = first_channels;
        for (packing.items, 0..) |*recipe, texture| {
            if (recipe.wrap_u != wrap_u or recipe.wrap_v != wrap_v) continue;
            for (channels.list()) |channel| {
                const slot = &recipe.channels[@backingInt(channel)];
                if (slot.* != null and !std.meta.eql(slot.*.?, ref)) continue;
                slot.* = ref;
                return .{ .texture = texture, .channel = channel };
            }
            channels = .all;
        }
        try packing.append(arena, .{ .color_space = .linear, .wrap_u = wrap_u, .wrap_v = wrap_v, .channels = @splat(null) });
        return findPlace(arena, packing, wrap_u, wrap_v, ref, first_channels);
    }

    /// The texture made as `recipe` says, shared by every material wanting it.
    fn addRecipe(planner: *Planner, recipe: Recipe) error{OutOfMemory}!u32 {
        for (planner.recipes.items, 0..) |existing, i| if (std.meta.eql(existing, recipe)) return @intCast(i);
        try planner.recipes.append(planner.arena, recipe);
        return @intCast(planner.recipes.items.len - 1);
    }

    fn finish(planner: *Planner) error{OutOfMemory}!Plan {
        const arena = planner.arena;
        var strings: std.ArrayList(u8) = .empty;
        try strings.appendSlice(arena, planner.set.strings);
        var paths: std.ArrayList([]const u8) = .empty;
        for (planner.recipes.items) |recipe| {
            const path = try planner.texturePath(recipe, paths.items);
            try paths.append(arena, path);
            try planner.list.textures.append(arena, .{
                .path = .{ .offset = @intCast(strings.items.len), .len = @intCast(path.len) },
                .wrap_u = recipe.wrap_u,
                .wrap_v = recipe.wrap_v,
            });
            try strings.appendSlice(arena, path);
        }
        var set: format.Set = .{ .strings = strings.items };
        try planner.list.moveTo(arena, &set);
        return .{ .set = set, .recipes = planner.recipes.items };
    }

    /// `folder/<its images' names>.ktx2`, numbered if it is among `taken`.
    fn texturePath(planner: *const Planner, recipe: Recipe, taken: []const []const u8) error{OutOfMemory}![]const u8 {
        const arena = planner.arena;
        var buffer: [4]u32 = undefined;
        var stem: std.ArrayList(u8) = .empty;
        for (recipe.images(&buffer)) |image| {
            if (stem.items.len > 0) try stem.append(arena, '_');
            const name = planner.images.images[image].stem;
            if (name.len > 0) try stem.appendSlice(arena, name) else try stem.print(arena, "image{d}", .{image});
        }
        if (recipe.horizons) |horizons| try stem.print(arena, "_horizons_{t}", .{horizons.directions});
        for (stem.items) |*c| {
            if (!std.ascii.isAlphanumeric(c.*) and c.* != '-' and c.* != '_' and c.* != '.') c.* = '_';
        }
        const short = stem.items[0..@min(stem.items.len, stem_length_max)];
        var number: usize = if (std.ascii.eqlIgnoreCase(short, reserved_stem)) 2 else 1;
        while (true) : (number += 1) {
            const path = if (number == 1)
                try std.fmt.allocPrint(arena, "{s}/{s}.ktx2", .{ planner.folder, short })
            else
                try std.fmt.allocPrint(arena, "{s}/{s}_{d}.ktx2", .{ planner.folder, short, number });
            if (!isTaken(path, taken)) return path;
        }
    }
};

/// Some file systems refuse names over 255 bytes, and most read badly long before.
const stem_length_max = 100;
/// A map's lightmap goes beside its textures.
const reserved_stem = "lightmap";

/// Compared as file systems without case would.
fn isTaken(path: []const u8, taken: []const []const u8) bool {
    for (taken) |other| if (std.ascii.eqlIgnoreCase(path, other)) return true;
    return false;
}

const testing = std.testing;

const test_images: material_textures.Images = .{
    .images = &.{
        .{ .stem = "Brick wall", .source = .{ .file = "" } },
        .{ .stem = "rough", .source = .{ .file = "" } },
        .{ .stem = "", .source = .{ .file = "" } },
    },
    .uses = &.{
        .{ .image = 0, .color_space = .srgb, .wrap_u = .repeat, .wrap_v = .repeat },
        .{ .image = 1, .color_space = .linear, .wrap_u = .repeat, .wrap_v = .repeat },
        .{ .image = 2, .color_space = .linear, .wrap_u = .repeat, .wrap_v = .repeat },
        .{ .image = 1, .color_space = .linear, .wrap_u = .clamp, .wrap_v = .repeat },
    },
};

const varied: Stats = .{ .width = 2, .height = 2, .flat = @splat(null) };

fn planOne(arena: std.mem.Allocator, description: MaterialList.Description, stats: []const Stats) !Plan {
    var list: MaterialList = .{};
    try list.append(arena, description);
    var set: format.Set = .{ .strings = "name" };
    try list.moveTo(arena, &set);
    const textures = try arena.alloc(format.Texture, test_images.uses.len);
    @memset(textures, .{});
    set.textures = textures;
    const planned = try plan(arena, set, test_images, stats, "m");
    try testing.expect(planned.set.valid());
    return planned;
}

test "values share a texture, with roughness and metalness where glTF has them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const planned = try planOne(arena.allocator(), .{
        .material = .{
            .base_metalness = .{ .value = 0.5, .texture = 1, .channel = .r },
            .specular_roughness = .{ .value = 1, .texture = 2, .channel = .r },
            .specular_weight = .{ .value = 1, .texture = 1, .channel = .g },
            .specular_ior = .{ .value = 1, .texture = 1, .channel = .b },
        },
        .coat = .{ .weight = .of(1), .roughness = .{ .value = 1, .texture = 1, .channel = .g } },
        .fuzz = .{ .weight = .{ .value = 1, .texture = 2, .channel = .b } },
    }, &.{ varied, varied, varied });
    const m = planned.set.materials[0];
    try testing.expectEqual(2, planned.recipes.len);
    try testing.expectEqual(format.Value{ .value = 1, .texture = 0, .channel = .g }, m.specular_roughness);
    try testing.expectEqual(format.Value{ .value = 0.5, .texture = 0, .channel = .b }, m.base_metalness);
    try testing.expectEqual(.r, m.specular_weight.channel);
    try testing.expectEqual(.a, m.specular_ior.channel);
    const coat = planned.set.coats[0];
    const fuzz = planned.set.fuzzes[0];
    try testing.expectEqual(m.specular_weight.texture, coat.roughness.texture);
    try testing.expectEqual(.r, coat.roughness.channel);
    try testing.expectEqual(1, fuzz.weight.texture);
    try testing.expectEqualStrings("m/rough_image2.ktx2", planned.set.string(planned.set.textures[0].path));
}

test "values that wrap differently go in separate textures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const planned = try planOne(arena.allocator(), .{ .material = .{
        .base_metalness = .{ .value = 1, .texture = 1, .channel = .b },
        .specular_roughness = .{ .value = 1, .texture = 3, .channel = .g },
    } }, &.{ varied, varied, varied });
    try testing.expectEqual(2, planned.recipes.len);
    const roughness = planned.set.materials[0].specular_roughness.texture;
    try testing.expectEqual(.clamp, planned.set.textures[roughness].wrap_u);
    try testing.expectEqualStrings("m/rough_2.ktx2", planned.set.string(planned.set.textures[1].path));
}

test "opacity goes in the base colour's alpha, and only when it is drawn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const stats = [_]Stats{ varied, varied, varied };
    var material: format.Material = .{
        .base_color = .{ .value = @splat(1), .texture = 0 },
        .geometry_opacity = .{ .value = 1, .texture = 1, .channel = .r },
        .alpha_mode = .mask,
    };
    var planned = try planOne(arena.allocator(), .{ .material = material }, &stats);
    try testing.expectEqual(1, planned.recipes.len);
    try testing.expectEqual(format.Value{ .value = 1, .texture = 0, .channel = .a }, planned.set.materials[0].geometry_opacity);
    try testing.expectEqual(Ref{ .image = 1, .channel = .r }, planned.recipes[0].channels[3].?);
    try testing.expectEqualStrings("m/Brick_wall_rough.ktx2", planned.set.string(planned.set.textures[0].path));

    material.base_color.texture = format.none;
    planned = try planOne(arena.allocator(), .{ .material = material }, &stats);
    try testing.expectEqual(0, planned.set.materials[0].base_color.texture);
    try testing.expectEqual(null, planned.recipes[0].channels[0]);

    material.base_color.texture = 0;
    material.geometry_opacity.texture = 3;
    planned = try planOne(arena.allocator(), .{ .material = material }, &stats);
    try testing.expectEqual(2, planned.recipes.len);
    try testing.expectEqual(1, planned.set.materials[0].geometry_opacity.texture);

    material.alpha_mode = .@"opaque";
    planned = try planOne(arena.allocator(), .{ .material = material }, &stats);
    try testing.expectEqual(1, planned.recipes.len);
    try testing.expectEqual(null, planned.recipes[0].channels[3]);
}

test "flat images become numbers, and parts they turn off are dropped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const flat: Stats = .{ .width = 2, .height = 2, .flat = .{ 188, 51, 0, 128 } };
    const planned = try planOne(arena.allocator(), .{
        .material = .{
            .base_color = .{ .value = .{ 0.5, 1, 1 }, .texture = 0 },
            .specular_roughness = .{ .value = 0.5, .texture = 2, .channel = .g },
            .specular_ior = .{ .value = 1, .texture = 0, .channel = .r },
            .specular_weight = .{ .value = 1, .texture = 0, .channel = .a },
        },
        .coat = .{ .weight = .{ .value = 1, .texture = 2, .channel = .b }, .color = .{ .value = @splat(1), .texture = 0 } },
    }, &.{ flat, varied, flat });
    const m = planned.set.materials[0];
    try testing.expectEqual(0, planned.recipes.len);
    try testing.expectApproxEqAbs(0.25, m.base_color.value[0], 0.002);
    try testing.expectEqual(0, m.base_color.value[2]);
    try testing.expectApproxEqAbs(0.1, m.specular_roughness.value, 1e-6);
    try testing.expectApproxEqAbs(0.5, m.specular_ior.value, 0.005);
    try testing.expectApproxEqAbs(128.0 / 255.0, m.specular_weight.value, 1e-6);
    try testing.expectEqual(format.none, m.coat);
    try testing.expectEqual(0, planned.set.coats.len);
}

test "a normal map of no bumps is dropped, one leaning is kept" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const level: Stats = .{ .width = 2, .height = 2, .flat = .{ 128, 127, 255, 255 } };
    const leaning: Stats = .{ .width = 2, .height = 2, .flat = .{ 200, 128, 220, 255 } };
    const description: MaterialList.Description = .{ .material = .{ .geometry_normal = .{ .texture = 1 } } };
    try testing.expectEqual(0, (try planOne(arena.allocator(), description, &.{ varied, level, varied })).recipes.len);
    try testing.expectEqual(1, (try planOne(arena.allocator(), description, &.{ varied, leaning, varied })).recipes.len);
}

test "materials sharing a normal map share its horizons, unless its scale differs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const shadowed: format.Material = .{ .geometry_normal = .{ .texture = 1 }, .horizons_even = .{ .texture = 1 }, .horizons_odd = .{ .texture = 1 } };
    var steeper = shadowed;
    steeper.geometry_normal.scale = 2;
    const textures: [4]format.Texture = @splat(.{});
    const set: format.Set = .{ .materials = &.{ shadowed, shadowed, steeper, .{ .geometry_normal = .{ .texture = 1 } } }, .textures = &textures };
    const planned = try plan(arena.allocator(), set, test_images, &.{ varied, varied, varied }, "m");
    try testing.expectEqual(5, planned.recipes.len);
    const m = planned.set.materials;
    try testing.expectEqual(m[0], m[1]);
    try testing.expect(m[0].horizons_even.texture != m[2].horizons_even.texture and m[0].horizons_even.texture != m[0].horizons_odd.texture);
    try testing.expectEqual(m[0].geometry_normal.texture, m[2].geometry_normal.texture);
    try testing.expectEqual(format.none, m[3].horizons_even.texture);
    try testing.expectEqual(null, planned.recipes[m[0].geometry_normal.texture].horizons);
    try testing.expectEqual(Recipe.Horizons{ .directions = .odd, .scale = 2 }, planned.recipes[m[2].horizons_odd.texture].horizons.?);
    try testing.expectEqualStrings("m/rough_horizons_even.ktx2", planned.set.string(planned.set.textures[m[0].horizons_even.texture].path));

    const level: Stats = .{ .width = 2, .height = 2, .flat = .{ 128, 128, 255, 255 } };
    const flat = try plan(arena.allocator(), set, test_images, &.{ varied, level, varied }, "m");
    try testing.expectEqual(0, flat.recipes.len);
    try testing.expectEqual(format.none, flat.set.materials[0].horizons_even.texture);
}

test "a direction image is kept only with anisotropy, and one pointing one way becomes a turn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const up: Stats = .{ .width = 2, .height = 2, .flat = .{ 128, 255, 128, 255 } };
    var description: MaterialList.Description = .{ .material = .{
        .specular_roughness_anisotropy = .of(0.5),
        .geometry_tangent = .{ .texture = 1, .rotation = 0.25 },
    } };
    var planned = try planOne(arena.allocator(), description, &.{ varied, varied, varied });
    try testing.expectEqual(1, planned.recipes.len);
    try testing.expectEqual(format.Tangent{ .texture = 0, .rotation = 0.25 }, planned.set.materials[0].geometry_tangent);
    try testing.expectEqual(null, planned.recipes[0].channels[2]);

    planned = try planOne(arena.allocator(), description, &.{ varied, up, varied });
    try testing.expectEqual(0, planned.recipes.len);
    const turned = planned.set.materials[0].geometry_tangent;
    try testing.expectEqual(format.none, turned.texture);
    try testing.expectApproxEqAbs(0.25 + std.math.pi / 2.0, turned.rotation, 0.01);

    description.material.specular_roughness_anisotropy = .of(0);
    planned = try planOne(arena.allocator(), description, &.{ varied, varied, varied });
    try testing.expectEqual(0, planned.recipes.len);
}

test "materials made of the same images share their textures" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const material: format.Material = .{ .base_color = .{ .value = @splat(1), .texture = 0 }, .specular_roughness = .{ .value = 1, .texture = 1, .channel = .g } };
    const textures: [4]format.Texture = @splat(.{});
    const planned = try plan(arena.allocator(), .{ .materials = &.{ material, material }, .textures = &textures }, test_images, &.{ varied, varied, varied }, "m");
    try testing.expectEqual(2, planned.recipes.len);
    try testing.expectEqual(planned.set.materials[0], planned.set.materials[1]);
}

test "made textures place, scale up, and convert their channels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var large = [_]u8{ 10, 20, 30, 40 } ++ [_]u8{ 50, 60, 70, 80 };
    var small = [_]u8{ 188, 0, 0, 255 };
    const recipe: Recipe = .{ .color_space = .linear, .wrap_u = .repeat, .wrap_v = .repeat, .channels = .{
        .{ .image = 0, .channel = .b },
        .{ .image = 1, .channel = .r, .conversion = .to_linear },
        null,
        .{ .image = 1, .channel = .r },
    } };
    const made = try recipe.make(arena.allocator(), &.{ .{ .width = 2, .height = 1, .rgba = &large }, .{ .width = 1, .height = 1, .rgba = &small } });
    try testing.expectEqualSlices(u8, &.{ 30, 128, 255, 188, 70, 128, 255, 188 }, made.rgba);
}

test "scaling up blends across the edge only where the image repeats" {
    try testing.expectEqual(Blend{ .first = 1, .second = 0, .share = 0.75 }, Blend.of(0, 4, 2, .repeat));
    try testing.expectEqual(Blend{ .first = 0, .second = 0, .share = 0.75 }, Blend.of(0, 4, 2, .clamp));
    try testing.expectEqual(Blend{ .first = 1, .second = 1, .share = 0.25 }, Blend.of(3, 4, 2, .mirror));
}

test "stats find flat channels" {
    var rgba = [_]u8{ 1, 2, 3, 4, 1, 9, 3, 4 };
    try testing.expectEqual([4]?u8{ 1, null, 3, 4 }, Stats.of(.{ .width = 2, .height = 1, .rgba = &rgba }).flat);
}

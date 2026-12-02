//! MaterialX documents holding `open_pbr_surface` materials: values, images,
//! channel picking, normal maps, alpha cutoffs, and UV placement. Any other
//! node is refused, naming it, to be baked to an image instead.

const std = @import("std");
const core = @import("core");
const xml = @import("xml.zig");
const gltf = @import("gltf.zig");
const gltf_import = @import("gltf_import.zig");
const mipmaps = @import("mipmaps.zig");
const material_textures = @import("material_textures.zig");
const MaterialList = @import("MaterialList.zig");
const UvTransform = @import("UvTransform.zig");
const format = core.material_format;
const Description = MaterialList.Description;
const Element = xml.Element;
const Error = gltf.Error;

/// Documents before this declare image channels in ways not read here.
const version_minor_min = 38;
/// Longer chains of nodes are refused, which also catches loops.
const depth_max = 64;

/// Where the images a document names are.
pub const ImageFiles = union(enum) {
    /// Beside the document, which is in the glTF's folder.
    beside,
    /// In the glTF, by the name the document gives each.
    embedded: []const Embedded,

    pub const Embedded = struct {
        file: []const u8,
        /// Index of the glTF's image.
        source: u32,
    };
};

/// A parsed document; borrows from its text.
pub const Document = struct {
    root: Element,
    images: ImageFiles,
    /// For messages.
    name: []const u8,

    /// Parses `text`, allocating with `arena`.
    pub fn parse(arena: std.mem.Allocator, text: []const u8, name: []const u8, images: ImageFiles, diagnostics: *std.Io.Writer) Error!Document {
        const root = xml.parse(arena, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidXml => return gltf.fail(diagnostics, "{s}: not well-formed XML", .{name}),
        };
        if (!std.mem.eql(u8, root.name, "materialx")) return gltf.fail(diagnostics, "{s}: not a MaterialX document", .{name});
        const version = root.attribute("version") orelse "";
        if (!supportedVersion(version)) return gltf.unsupported(diagnostics, "{s}: MaterialX version '{s}' is not supported; 1.{d} and later 1.x are", .{ name, version, version_minor_min });
        return .{ .root = root, .images = images, .name = name };
    }

    /// The `surfacematerial` for the glTF material `material_name`.
    pub fn find(document: *const Document, material_name: []const u8) ?*const Element {
        for (document.root.children) |*element| {
            if (std.mem.eql(u8, element.name, "surfacematerial") and nameMatches(element.attribute("name") orelse "", material_name)) return element;
        }
        return null;
    }

    /// The only `surfacematerial`, or null when there are none or several.
    pub fn only(document: *const Document) ?*const Element {
        var found: ?*const Element = null;
        for (document.root.children) |*element| {
            if (!std.mem.eql(u8, element.name, "surfacematerial")) continue;
            if (found != null) return null;
            found = element;
        }
        return found;
    }
};

fn supportedVersion(version: []const u8) bool {
    if (!std.mem.startsWith(u8, version, "1.")) return false;
    const minor = std.fmt.parseInt(u32, version[2..], 10) catch return false;
    return minor >= version_minor_min;
}

/// Whether `name`, which may only hold letters, digits, and `_`, is
/// `material_name` with anything else made `_`.
fn nameMatches(name: []const u8, material_name: []const u8) bool {
    if (name.len != material_name.len) return false;
    for (name, material_name) |a, b| {
        const valid = std.ascii.isAlphanumeric(b) or b == '_';
        if (a != b and (valid or a != '_')) return false;
    }
    return true;
}

/// `material`, an element of `document`, as OpenPBR, its images collected
/// with `collector`. `name` is for messages, and left for the caller to store.
pub fn read(document: *const Document, material: *const Element, name: []const u8, collector: *material_textures.Collector) Error!Description {
    var reader: Reader = .{ .document = document, .collector = collector, .name = name };
    const input = child(material, "input", "surfaceshader") orelse return reader.fail("it has no surface shader", .{});
    const shader = switch (try reader.resolve(input, .{ .graph = &document.root })) {
        .node => |node| node,
        .text, .unset => return reader.fail("its surface shader is not a node", .{}),
    };
    if (!std.mem.eql(u8, shader.element.name, "open_pbr_surface")) {
        return reader.unsupported("its surface shader is <{s}>; only <open_pbr_surface> is supported", .{shader.element.name});
    }
    try reader.refuseUnknownInputs(shader.element);
    return reader.readShader(shader);
}

/// Where an element's connections are looked up.
const Scope = struct {
    /// A `nodegraph`, or the document's root.
    graph: *const Element,
};

const Node = struct {
    element: *const Element,
    scope: Scope,
    /// Which of its outputs, when it has several.
    output: ?[]const u8 = null,
};

const Operand = union(enum) {
    unset,
    text: struct { value: []const u8, input: *const Element },
    node: Node,
};

/// Numbers, or where each is read from an image.
const Signal = union(enum) {
    constant: Constant,
    image: ImageRead,
};

const ImageRead = struct {
    /// Index of a `material_textures.Use`.
    use: u32,
    color_space: mipmaps.ColorSpace,
    lanes: [4]format.Channel,
    count: usize,
    /// What each lane is multiplied by.
    scale: [4]f32 = @splat(1),

    fn isScaled(image: ImageRead) bool {
        for (image.scale[0..image.count]) |scale| if (scale != 1) return true;
        return false;
    }
};

const Constant = struct {
    lanes: [4]f32,
    count: usize,

    /// Lane `i`, or the only one for all of them.
    fn at(constant: Constant, i: usize) f32 {
        return constant.lanes[if (constant.count == 1) 0 else i];
    }

    fn isAll(constant: Constant, value: f32) bool {
        for (constant.lanes[0..constant.count]) |lane| if (lane != value) return false;
        return true;
    }
};

const Reader = struct {
    document: *const Document,
    collector: *material_textures.Collector,
    name: []const u8,
    /// The shader input being read, for messages.
    input: []const u8 = "",
    /// What the images so far are placed by, with V running up.
    uv: ?UvTransform = null,
    depth: usize = 0,

    fn readShader(reader: *Reader, shader: Node) Error!Description {
        var d: Description = .{};
        inline for (comptime std.enums.values(ShaderPart)) |part| try reader.readPart(shader, part, &d);
        try reader.readGeometry(shader, &d);
        if (reader.uv) |uv| d.uv = uv.flipped();
        return d;
    }

    /// Reads `part`'s inputs, or of one whose weight is 0, which comes first, only that.
    fn readPart(reader: *Reader, shader: Node, comptime part: ShaderPart, d: *Description) Error!void {
        const target = part.target(d);
        const info = @typeInfo(@TypeOf(target.*)).@"struct";
        inline for (info.field_names, info.field_types) |field, Field| {
            if (Field == format.Value or Field == format.Color) {
                const is_glow = comptime part == .material and std.mem.eql(u8, field, "emission_color");
                if (comptime part != .material and !std.mem.eql(u8, field, "weight")) {
                    if (!target.weight.used()) return;
                }
                if (!is_glow or d.material.emission_luminance.used()) {
                    try reader.readInput(shader, part.prefix() ++ field, &@field(target, field), d);
                }
            }
        }
    }

    fn readInput(reader: *Reader, shader: Node, comptime input: []const u8, target: anytype, d: *Description) Error!void {
        reader.input = input;
        const element = child(shader.element, "input", input) orelse return;
        if (comptime std.mem.eql(u8, input, "geometry_opacity")) return reader.readOpacity(element, shader.scope, &d.material);
        const signal = try reader.evaluateInput(element, shader.scope) orelse return;
        target.* = switch (@TypeOf(target.*)) {
            format.Value => try reader.valueOf(signal),
            format.Color => try reader.colorOf(signal),
            else => comptime unreachable,
        };
    }

    fn readGeometry(reader: *Reader, shader: Node, d: *Description) Error!void {
        d.material.geometry_normal = try reader.readNormal(shader, "geometry_normal");
        d.material.geometry_tangent = try reader.readTangent(shader, "geometry_tangent");
        if (d.coat.weight.used()) {
            d.coat.normal = try reader.readNormal(shader, "geometry_coat_normal");
            d.coat.tangent = try reader.readTangent(shader, "geometry_coat_tangent");
        }
        reader.input = "geometry_thin_walled";
        const thin = child(shader.element, "input", reader.input) orelse return;
        const text = thin.attribute("value") orelse return reader.bake("a connection", .{});
        d.material.geometry_thin_walled = @intFromBool(std.mem.eql(u8, text, "true"));
    }

    fn refuseUnknownInputs(reader: *Reader, shader: *const Element) Error!void {
        for (shader.children) |*element| {
            const name = element.attribute("name") orelse "";
            if (std.mem.eql(u8, element.name, "input") and !knownInput(name)) return reader.fail("<open_pbr_surface> has no input '{s}'", .{name});
        }
    }

    /// Opacity, or one compared with a cutoff, which makes it a mask.
    fn readOpacity(reader: *Reader, element: *const Element, scope: Scope, m: *format.Material) Error!void {
        switch (try reader.resolve(element, scope)) {
            .node => |node| if (isOneOf(node.element.name, &.{ "ifgreater", "ifgreatereq" })) return reader.readMask(node, m),
            .unset, .text => {},
        }
        const signal = try reader.evaluateInput(element, scope) orelse return;
        m.geometry_opacity = try reader.valueOf(signal);
        const solid = m.geometry_opacity.texture == format.none and m.geometry_opacity.value >= 1;
        m.alpha_mode = if (solid) .@"opaque" else .blend;
    }

    fn readMask(reader: *Reader, node: Node, m: *format.Material) Error!void {
        const inside = try reader.constantInput(node, "in1", 0);
        const outside = try reader.constantInput(node, "in2", 0);
        if (!inside.isAll(1) or !outside.isAll(0)) return reader.bake("a comparison that does not give 1 above its cutoff and 0 below", .{});
        const compared = child(node.element, "input", "value1") orelse return reader.bake("a comparison of nothing", .{});
        const signal = try reader.evaluateInput(compared, node.scope) orelse return reader.bake("a comparison of nothing", .{});
        m.geometry_opacity = try reader.valueOf(signal);
        m.alpha_cutoff = (try reader.constantInput(node, "value2", 0)).at(0);
        m.alpha_mode = .mask;
    }

    fn valueOf(reader: *Reader, signal: Signal) Error!format.Value {
        switch (signal) {
            .constant => |constant| return .of(constant.at(0)),
            .image => |image| {
                if (image.count != 1) return reader.bake("a colour where a number belongs", .{});
                return .{ .value = image.scale[0], .texture = image.use, .channel = image.lanes[0] };
            },
        }
    }

    fn colorOf(reader: *Reader, signal: Signal) Error!format.Color {
        switch (signal) {
            .constant => |constant| return .{ .value = .{ constant.at(0), constant.at(1), constant.at(2) } },
            .image => |image| {
                if (image.count < 3 or !std.mem.eql(format.Channel, image.lanes[0..3], &.{ .r, .g, .b })) {
                    return reader.bake("a colour made of an image's separate channels", .{});
                }
                return .{ .value = image.scale[0..3].*, .texture = image.use };
            },
        }
    }

    fn readNormal(reader: *Reader, shader: Node, input: []const u8) Error!format.Normal {
        reader.input = input;
        const element = child(shader.element, "input", input) orelse return .{};
        const node = switch (try reader.resolve(element, shader.scope)) {
            .unset => return .{},
            .text => return reader.bake("a fixed direction", .{}),
            .node => |found| try reader.pastDirections(found),
        };
        if (std.mem.eql(u8, node.element.name, "normal")) return .{};
        if (!std.mem.eql(u8, node.element.name, "normalmap")) return reader.bakeNode(node.element);
        return reader.normalMap(node);
    }

    fn normalMap(reader: *Reader, node: Node) Error!format.Normal {
        if (child(node.element, "input", "space")) |space| {
            if (!std.mem.eql(u8, space.attribute("value") orelse "", "tangent")) return reader.bake("a normal map that is not in tangent space", .{});
        }
        inline for (.{ "normal", "tangent", "bitangent" }) |frame| {
            if (child(node.element, "input", frame)) |element| switch (try reader.resolve(element, node.scope)) {
                .unset => {},
                .text => return reader.bake("a normal map on a fixed " ++ frame, .{}),
                .node => |found| {
                    const direction = try reader.pastDirections(found);
                    if (!std.mem.eql(u8, direction.element.name, frame)) return reader.bakeNode(direction.element);
                },
            };
        }
        const scale = try reader.constantInput(node, "scale", 1);
        for (scale.lanes[0..scale.count]) |lane| if (lane != scale.lanes[0]) return reader.bake("a normal map scaled unevenly", .{});
        const element = child(node.element, "input", "in") orelse return .{};
        const signal = try reader.evaluateInput(element, node.scope) orelse return .{};
        switch (signal) {
            .constant => return reader.bake("a fixed direction", .{}),
            .image => |image| {
                if (image.isScaled()) return reader.bake("a normal map multiplied by a constant", .{});
                if (image.color_space != .linear) return reader.unsupported("input '{s}': its normal map is read as sRGB; set the image to Non-Color", .{reader.input});
                if (image.count < 3 or !std.mem.eql(format.Channel, image.lanes[0..3], &.{ .r, .g, .b })) return reader.bake("a normal map made of an image's separate channels", .{});
                return .{ .texture = image.use, .scale = scale.lanes[0] };
            },
        }
    }

    /// The tangent in `input`: the mesh's, or a direction image read as a
    /// normal map, turned about the normal.
    fn readTangent(reader: *Reader, shader: Node, input: []const u8) Error!format.Tangent {
        reader.input = input;
        const element = child(shader.element, "input", input) orelse return .{};
        var operand = try reader.resolve(element, shader.scope);
        var turned: format.Tangent = .{};
        for (0..depth_max) |_| {
            const node = switch (operand) {
                .unset => return turned,
                .text => return reader.bake("a fixed direction", .{}),
                .node => |found| try reader.pastDirections(found),
            };
            if (std.mem.eql(u8, node.element.name, "tangent")) return turned;
            if (std.mem.eql(u8, node.element.name, "normalmap")) {
                const direction = try reader.normalMap(node);
                if (direction.scale != 1) return reader.bake("a tangent's direction image scaled", .{});
                turned.texture = direction.texture;
                return turned;
            }
            if (!std.mem.eql(u8, node.element.name, "rotate3d")) return reader.bakeNode(node.element);
            const axis = child(node.element, "input", "axis") orelse return reader.bakeNode(node.element);
            switch (try reader.resolve(axis, node.scope)) {
                .node => |found| {
                    const about = try reader.pastDirections(found);
                    if (!std.mem.eql(u8, about.element.name, "normal")) return reader.bakeNode(about.element);
                },
                .text, .unset => return reader.bake("a tangent turned about anything but the normal", .{}),
            }
            // MaterialX's own shaders turn clockwise.
            turned.rotation -= try reader.angleInput(node, "amount");
            operand = try reader.resolve(child(node.element, "input", "in") orelse return reader.bakeNode(node.element), node.scope);
        }
        return reader.tooDeep();
    }

    /// `node`, or what it leads to past nodes that leave a direction as it is.
    fn pastDirections(reader: *Reader, node: Node) Error!Node {
        var at = node;
        for (0..depth_max) |_| {
            if (!isOneOf(at.element.name, &.{ "normalize", "dot", "convert" })) return at;
            const in = child(at.element, "input", "in") orelse return reader.bakeNode(at.element);
            at = switch (try reader.resolve(in, at.scope)) {
                .node => |next| next,
                .text, .unset => return reader.bake("a fixed direction", .{}),
            };
        }
        return reader.tooDeep();
    }

    /// The value of `input`, or null when it says nothing.
    fn evaluateInput(reader: *Reader, input: *const Element, scope: Scope) Error!?Signal {
        if (input.attribute("unit") != null or input.attribute("channels") != null) return reader.bake("a unit or channels", .{});
        return switch (try reader.resolve(input, scope)) {
            .unset => null,
            .text => |text| .{ .constant = try reader.parseConstant(text.value, text.input) },
            .node => |node| try reader.evaluate(node),
        };
    }

    fn evaluate(reader: *Reader, node: Node) Error!Signal {
        reader.depth += 1;
        defer reader.depth -= 1;
        if (reader.depth > depth_max) return reader.tooDeep();
        const kind = node.element.name;
        if (isOneOf(kind, &.{ "image", "tiledimage" })) return reader.readImage(node);
        if (std.mem.eql(u8, kind, "constant")) return reader.required(node, "value");
        if (isOneOf(kind, &.{ "convert", "dot" })) return reader.converted(node);
        if (std.mem.eql(u8, kind, "extract")) {
            const index = (try reader.constantInput(node, "index", 0)).at(0);
            return reader.pickLane(try reader.required(node, "in"), index);
        }
        if (isOneOf(kind, &.{ "separate2", "separate3", "separate4" })) {
            const output = node.output orelse return reader.fail("input '{s}': <{s}> needs an output picked", .{ reader.input, kind });
            return reader.pickLane(try reader.required(node, "in"), @floatFromInt(try reader.laneOfLetter(output[output.len -| 1..])));
        }
        if (std.mem.eql(u8, kind, "swizzle")) return reader.swizzled(node);
        if (std.mem.eql(u8, kind, "multiply")) return reader.multiplied(node);
        return reader.bakeNode(node.element);
    }

    fn required(reader: *Reader, node: Node, input: []const u8) Error!Signal {
        const element = child(node.element, "input", input) orelse return reader.fail("input '{s}': <{s}> has no '{s}'", .{ reader.input, node.element.name, input });
        return try reader.evaluateInput(element, node.scope) orelse reader.fail("input '{s}': <{s}> has no '{s}'", .{ reader.input, node.element.name, input });
    }

    fn converted(reader: *Reader, node: Node) Error!Signal {
        var signal = try reader.required(node, "in");
        const wanted = try reader.componentCount(node.element);
        switch (signal) {
            inline else => |*lanes| {
                if (lanes.count == 1) {
                    @memset(lanes.lanes[1..], lanes.lanes[0]);
                    if (@TypeOf(lanes.*) == ImageRead) @memset(lanes.scale[1..], lanes.scale[0]);
                } else if (lanes.count < wanted) {
                    return reader.bake("a conversion that makes up channels", .{});
                }
                lanes.count = wanted;
            },
        }
        return signal;
    }

    fn pickLane(reader: *Reader, from: Signal, index: f32) Error!Signal {
        var signal = from;
        switch (signal) {
            inline else => |*lanes| {
                if (!(index >= 0 and index < @as(f32, @floatFromInt(lanes.count)))) return reader.fail("input '{s}': a channel is out of range", .{reader.input});
                lanes.lanes[0] = lanes.lanes[@intFromFloat(index)];
                if (@TypeOf(lanes.*) == ImageRead) lanes.scale[0] = lanes.scale[@intFromFloat(index)];
                lanes.count = 1;
            },
        }
        return signal;
    }

    fn swizzled(reader: *Reader, node: Node) Error!Signal {
        const from = try reader.required(node, "in");
        const channels = (child(node.element, "input", "channels") orelse return reader.bakeNode(node.element)).attribute("value") orelse "";
        if (channels.len == 0 or channels.len > 4) return reader.bakeNode(node.element);
        var signal = from;
        switch (signal) {
            inline else => |*lanes| {
                for (channels, 0..) |*letter, i| {
                    const index = try reader.laneOfLetter(letter[0..1]);
                    if (index >= lanes.count) return reader.fail("input '{s}': a channel is out of range", .{reader.input});
                    const source = @field(from, if (@TypeOf(lanes.*) == Constant) "constant" else "image");
                    lanes.lanes[i] = source.lanes[index];
                    if (@TypeOf(lanes.*) == ImageRead) lanes.scale[i] = source.scale[index];
                }
                lanes.count = channels.len;
            },
        }
        return signal;
    }

    /// An image times a constant.
    fn multiplied(reader: *Reader, node: Node) Error!Signal {
        const a = try reader.required(node, "in1");
        const b = try reader.required(node, "in2");
        if (a == .image and b == .image) return reader.bake("two images multiplied", .{});
        const by = if (a == .constant) a.constant else b.constant;
        switch (if (a == .constant) b else a) {
            .image => |image| {
                var scaled = image;
                for (scaled.scale[0..scaled.count], 0..) |*scale, i| scale.* *= by.at(i);
                return .{ .image = scaled };
            },
            .constant => return reader.bakeNode(node.element),
        }
    }

    fn laneOfLetter(reader: *Reader, letter: []const u8) Error!usize {
        for ([_][]const u8{ "rgba", "xyzw" }) |letters| {
            if (std.mem.indexOf(u8, letters, letter)) |index| if (letter.len == 1) return index;
        }
        return reader.fail("input '{s}': '{s}' is not a channel", .{ reader.input, letter });
    }

    fn readImage(reader: *Reader, node: Node) Error!Signal {
        const element = node.element;
        const count = try reader.componentCount(element);
        for ([_][]const u8{ "layer", "framerange" }) |unread| {
            if (child(element, "input", unread)) |input| {
                const value = input.attribute("value") orelse "";
                if (value.len != 0) return reader.bake("an image with layers or frames", .{});
            }
        }
        const file = child(element, "input", "file") orelse return reader.fail("input '{s}': an image has no file", .{reader.input});
        const colour = std.mem.startsWith(u8, element.attribute("type").?, "color");
        const color_space: mipmaps.ColorSpace = if (colour) try reader.colorSpace(&.{ file, element, node.scope.graph, &reader.document.root }) else .linear;
        try reader.place(node);
        const entry = try reader.imageEntry(file, node.scope);
        const use = try reader.collector.use(entry, color_space, try reader.wrapMode(element, "uaddressmode"), try reader.wrapMode(element, "vaddressmode"));
        return .{ .image = .{ .use = use, .color_space = color_space, .lanes = .{ .r, .g, .b, .a }, .count = count } };
    }

    fn imageEntry(reader: *Reader, file: *const Element, scope: Scope) Error!u32 {
        const text = switch (try reader.resolve(file, scope)) {
            .text => |text| text.value,
            .unset, .node => return reader.fail("input '{s}': an image has no file", .{reader.input}),
        };
        if (text.len == 0) return reader.fail("input '{s}': an image has no file", .{reader.input});
        switch (reader.document.images) {
            .beside => {
                const arena_free = reader.collector.allocator;
                const prefix = scope.graph.attribute("fileprefix") orelse reader.document.root.attribute("fileprefix") orelse "";
                const path = try std.mem.concat(arena_free, u8, &.{ prefix, text });
                defer arena_free.free(path);
                return reader.collector.fileImage(path);
            },
            .embedded => |images| {
                for (images) |embedded| {
                    if (!std.mem.eql(u8, embedded.file, text)) continue;
                    if (embedded.source >= reader.collector.data.images_count) break;
                    return reader.collector.gltfImage(embedded.source);
                }
                return reader.fail("input '{s}': the image '{s}' is not in the file", .{ reader.input, text });
            },
        }
    }

    /// What the nearest of `elements` that says so encodes colours as.
    fn colorSpace(reader: *Reader, elements: []const *const Element) Error!mipmaps.ColorSpace {
        for (elements) |element| {
            const name = element.attribute("colorspace") orelse continue;
            if (isOneOf(name, &.{ "srgb_texture", "srgb_rec709_scene" })) return .srgb;
            if (isOneOf(name, &.{ "", "none", "raw", "lin_rec709", "lin_rec709_scene" })) return .linear;
            return reader.unsupported("input '{s}': colour space '{s}' is not supported; use sRGB or linear Rec. 709", .{ reader.input, name });
        }
        return .linear;
    }

    fn wrapMode(reader: *Reader, element: *const Element, input: []const u8) Error!format.Wrap {
        const mode = (child(element, "input", input) orelse return .repeat).attribute("value") orelse return .repeat;
        if (std.mem.eql(u8, mode, "periodic")) return .repeat;
        if (std.mem.eql(u8, mode, "clamp")) return .clamp;
        if (std.mem.eql(u8, mode, "mirror")) return .mirror;
        return reader.unsupported("input '{s}': images that end at their edges (Clip) are not supported; use Repeat, Extend, or Mirror", .{reader.input});
    }

    /// Notes how `node`'s image is placed, which must be as all the material's are.
    fn place(reader: *Reader, node: Node) Error!void {
        var uv: UvTransform = .identity;
        if (child(node.element, "input", "texcoord")) |element| {
            switch (try reader.resolve(element, node.scope)) {
                .unset => {},
                .text => return reader.bake("a fixed texture coordinate", .{}),
                .node => |found| uv = try reader.placement(found),
            }
        }
        if (std.mem.eql(u8, node.element.name, "tiledimage")) uv = uv.then(try reader.tiling(node));
        if (!uv.equals(reader.uv orelse uv)) {
            return reader.unsupported("its images are placed differently; they must share one scale, rotation, and offset", .{});
        }
        reader.uv = uv;
    }

    fn tiling(reader: *Reader, node: Node) Error!UvTransform {
        const tiles = try reader.constantInput(node, "uvtiling", 1);
        const offset = try reader.constantInput(node, "uvoffset", 0);
        for ([_][]const u8{ "realworldimagesize", "realworldtilesize" }) |input| {
            if (child(node.element, "input", input) != null) return reader.bake("an image sized in the real world", .{});
        }
        return .placed(.{ tiles.at(0), tiles.at(1) }, 0, .{ -offset.at(0), -offset.at(1) });
    }

    /// How `node` moves the mesh's UVs.
    fn placement(reader: *Reader, node: Node) Error!UvTransform {
        reader.depth += 1;
        defer reader.depth -= 1;
        if (reader.depth > depth_max) return reader.tooDeep();
        const kind = node.element.name;
        if (std.mem.eql(u8, kind, "texcoord")) {
            if (!(try reader.constantInput(node, "index", 0)).isAll(0)) return reader.unsupported("input '{s}': an image uses another UV map than the first", .{reader.input});
            return .identity;
        }
        if (std.mem.eql(u8, kind, "geompropvalue")) {
            const property = (child(node.element, "input", "geomprop") orelse return reader.bakeNode(node.element)).attribute("value") orelse "";
            if (!isOneOf(property, &.{ "st", "UV0" })) return reader.unsupported("input '{s}': an image uses the UV map '{s}'; only the first is supported", .{ reader.input, property });
            return .identity;
        }
        if (isOneOf(kind, &.{ "convert", "dot" })) return reader.placementInput(node, "in");
        if (isOneOf(kind, &.{ "multiply", "divide", "add", "subtract" })) return reader.arithmetic(node);
        if (std.mem.eql(u8, kind, "rotate2d")) {
            return (try reader.placementInput(node, "in")).then(.placed(.{ 1, 1 }, try reader.angleInput(node, "amount"), .{ 0, 0 }));
        }
        if (std.mem.eql(u8, kind, "rotate3d")) {
            const turn = try reader.angleInput(node, "amount");
            const axis = try reader.constantInput(node, "axis", 0);
            if (turn != 0 and (axis.at(0) != 0 or axis.at(1) != 0 or axis.at(2) == 0)) return reader.bake("UVs turned about X or Y", .{});
            return (try reader.placementInput(node, "in")).then(.placed(.{ 1, 1 }, if (axis.at(2) < 0) -turn else turn, .{ 0, 0 }));
        }
        if (std.mem.eql(u8, kind, "place2d")) return reader.place2d(node);
        return reader.bakeNode(node.element);
    }

    fn placementInput(reader: *Reader, node: Node, input: []const u8) Error!UvTransform {
        const element = child(node.element, "input", input) orelse return reader.bakeNode(node.element);
        return switch (try reader.resolve(element, node.scope)) {
            .node => |found| reader.placement(found),
            .text, .unset => reader.bakeNode(node.element),
        };
    }

    /// UVs with a constant added, subtracted, multiplied, or divided.
    fn arithmetic(reader: *Reader, node: Node) Error!UvTransform {
        const kind = node.element.name;
        const commutes = isOneOf(kind, &.{ "add", "multiply" });
        const second_is_uv = if (child(node.element, "input", "in2")) |element| switch (try reader.resolve(element, node.scope)) {
            .node => |found| !std.mem.eql(u8, found.element.name, "constant"),
            .text, .unset => false,
        } else false;
        if (second_is_uv and !commutes) return reader.bakeNode(node.element);
        const uv = try reader.placementInput(node, if (second_is_uv) "in2" else "in1");
        const scales = isOneOf(kind, &.{ "multiply", "divide" });
        const by = try reader.constantInput(node, if (second_is_uv) "in1" else "in2", if (scales) 1 else 0);
        var x = by.at(0);
        var y = by.at(1);
        if (std.mem.eql(u8, kind, "divide")) {
            x = 1 / x;
            y = 1 / y;
        } else if (std.mem.eql(u8, kind, "subtract")) {
            x = -x;
            y = -y;
        }
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return reader.fail("input '{s}': UVs are divided by 0", .{reader.input});
        return uv.then(if (scales) .placed(.{ x, y }, 0, .{ 0, 0 }) else .placed(.{ 1, 1 }, 0, .{ x, y }));
    }

    /// Scale, rotation, then offset, or with an `operationorder` of 1 the other way round.
    fn place2d(reader: *Reader, node: Node) Error!UvTransform {
        const pivot = try reader.constantInput(node, "pivot", 0);
        const scale = try reader.constantInput(node, "scale", 1);
        const offset = try reader.constantInput(node, "offset", 0);
        if (scale.at(0) == 0 or scale.at(1) == 0) return reader.fail("input '{s}': UVs are divided by 0", .{reader.input});
        const turn: UvTransform = .placed(.{ 1, 1 }, try reader.angleInput(node, "rotate"), .{ 0, 0 });
        const shrink: UvTransform = .placed(.{ 1 / scale.at(0), 1 / scale.at(1) }, 0, .{ 0, 0 });
        const move: UvTransform = .placed(.{ 1, 1 }, 0, .{ -offset.at(0), -offset.at(1) });
        const to_pivot: UvTransform = .placed(.{ 1, 1 }, 0, .{ -pivot.at(0), -pivot.at(1) });
        const from_pivot: UvTransform = .placed(.{ 1, 1 }, 0, .{ pivot.at(0), pivot.at(1) });
        const reversed = !(try reader.constantInput(node, "operationorder", 0)).isAll(0);
        const uv = if (child(node.element, "input", "texcoord") != null) try reader.placementInput(node, "texcoord") else UvTransform.identity;
        const placed = uv.then(to_pivot);
        const moved = if (reversed) placed.then(move).then(turn).then(shrink) else placed.then(shrink).then(turn).then(move);
        return moved.then(from_pivot);
    }

    /// An angle input in radians.
    fn angleInput(reader: *Reader, node: Node, input: []const u8) Error!f32 {
        const element = child(node.element, "input", input) orelse return 0;
        const value = (try reader.constantInput(node, input, 0)).at(0);
        const unit = element.attribute("unit") orelse "degree";
        if (std.mem.eql(u8, unit, "radian")) return value;
        if (std.mem.eql(u8, unit, "degree")) return std.math.degreesToRadians(value);
        return reader.fail("input '{s}': '{s}' is not a unit of angle", .{ reader.input, unit });
    }

    fn constantInput(reader: *Reader, node: Node, input: []const u8, default: f32) Error!Constant {
        const unset: Constant = .{ .lanes = @splat(default), .count = 1 };
        const element = child(node.element, "input", input) orelse return unset;
        return switch (try reader.resolve(element, node.scope)) {
            .unset => unset,
            .text => |text| reader.parseConstant(text.value, text.input),
            .node => |found| switch (try reader.evaluate(found)) {
                .constant => |constant| constant,
                .image => reader.bakeNode(node.element),
            },
        };
    }

    fn parseConstant(reader: *Reader, text: []const u8, input: *const Element) Error!Constant {
        var constant: Constant = .{ .lanes = @splat(0), .count = 0 };
        var parts = std.mem.tokenizeAny(u8, text, ", \t\r\n");
        while (parts.next()) |part| : (constant.count += 1) {
            if (constant.count == 4) return reader.fail("input '{s}': '{s}' has too many numbers", .{ reader.input, text });
            const number = std.fmt.parseFloat(f32, part) catch std.math.nan(f32);
            if (!std.math.isFinite(number)) return reader.fail("input '{s}': '{s}' is not a number", .{ reader.input, part });
            constant.lanes[constant.count] = number;
        }
        if (constant.count != try reader.componentCount(input)) return reader.fail("input '{s}': '{s}' is not a {s}", .{ reader.input, text, input.attribute("type").? });
        if (std.mem.startsWith(u8, input.attribute("type").?, "color") and try reader.colorSpace(&.{ input, &reader.document.root }) == .srgb) {
            for (constant.lanes[0..3]) |*channel| channel.* = mipmaps.srgbToLinear(channel.*);
        }
        return constant;
    }

    fn componentCount(reader: *Reader, element: *const Element) Error!usize {
        const name = element.attribute("type") orelse "";
        if (isOneOf(name, &.{ "float", "integer" })) return 1;
        if (std.mem.eql(u8, name, "vector2")) return 2;
        if (isOneOf(name, &.{ "color3", "vector3" })) return 3;
        if (isOneOf(name, &.{ "color4", "vector4" })) return 4;
        return reader.fail("input '{s}': type '{s}' is not supported on <{s}>", .{ reader.input, name, element.name });
    }

    /// What `input`, or a nodegraph's output, is set or connected to.
    fn resolve(reader: *Reader, input: *const Element, scope: Scope) Error!Operand {
        var element = input;
        var graph = scope.graph;
        const root = &reader.document.root;
        for (0..depth_max) |_| {
            if (element.attribute("interfacename")) |interface| {
                element = child(graph, "input", interface) orelse return .unset;
                graph = root;
            } else if (element.attribute("nodegraph")) |name| {
                const found = child(root, "nodegraph", name) orelse return reader.fail("input '{s}': there is no nodegraph '{s}'", .{ reader.input, name });
                element = outputOf(found, element.attribute("output")) orelse return reader.fail("input '{s}': nodegraph '{s}' has no such output", .{ reader.input, name });
                graph = found;
            } else if (element.attribute("nodename")) |name| {
                for (graph.children) |*node| {
                    if (isOneOf(node.name, &.{ "input", "output", "nodegraph" })) continue;
                    if (!std.mem.eql(u8, node.attribute("name") orelse "", name)) continue;
                    return .{ .node = .{ .element = node, .scope = .{ .graph = graph }, .output = element.attribute("output") } };
                }
                return reader.fail("input '{s}': there is no node '{s}'", .{ reader.input, name });
            } else if (element.attribute("value")) |value| {
                return .{ .text = .{ .value = value, .input = element } };
            } else if (element.attribute("output") != null) {
                return reader.fail("input '{s}': an output is named without its nodegraph", .{reader.input});
            } else return .unset;
        }
        return reader.tooDeep();
    }

    fn tooDeep(reader: *Reader) Error {
        return reader.fail("input '{s}': its nodes loop, or are too many in a row", .{reader.input});
    }

    fn bakeNode(reader: *Reader, node: *const Element) Error {
        return reader.bake("<{s}> node '{s}'", .{ node.name, node.attribute("name") orelse "" });
    }

    fn bake(reader: *Reader, comptime what: []const u8, args: anytype) Error {
        return reader.unsupported("input '{s}' uses " ++ what ++ ", which cannot be read; bake it to an image", .{reader.input} ++ args);
    }

    fn fail(reader: *Reader, comptime fmt: []const u8, args: anytype) Error {
        return gltf.fail(reader.collector.diagnostics, "{s}: material '{s}': " ++ fmt, .{ reader.document.name, reader.name } ++ args);
    }

    fn unsupported(reader: *Reader, comptime fmt: []const u8, args: anytype) Error {
        return gltf.unsupported(reader.collector.diagnostics, "{s}: material '{s}': " ++ fmt, .{ reader.document.name, reader.name } ++ args);
    }
};

/// The parts of a `Description` the shader's inputs fill, by their prefix.
const ShaderPart = enum {
    material,
    transmission,
    subsurface,
    fuzz,
    coat,
    thin_film,

    fn prefix(comptime part: ShaderPart) []const u8 {
        return if (part == .material) "" else @tagName(part) ++ "_";
    }

    fn target(comptime part: ShaderPart, description: *Description) *@FieldType(Description, @tagName(part)) {
        return &@field(description, @tagName(part));
    }
};

fn knownInput(name: []const u8) bool {
    if (isOneOf(name, &.{ "geometry_normal", "geometry_tangent", "geometry_coat_normal", "geometry_coat_tangent", "geometry_thin_walled" })) return true;
    inline for (comptime std.enums.values(ShaderPart)) |part| {
        const info = @typeInfo(@FieldType(Description, @tagName(part))).@"struct";
        inline for (info.field_names, info.field_types) |field, Field| {
            if (Field == format.Value or Field == format.Color) {
                if (std.mem.eql(u8, name, comptime part.prefix() ++ field)) return true;
            }
        }
    }
    return false;
}

fn child(element: *const Element, kind: []const u8, name: []const u8) ?*const Element {
    for (element.children) |*found| {
        if (std.mem.eql(u8, found.name, kind) and std.mem.eql(u8, found.attribute("name") orelse "", name)) return found;
    }
    return null;
}

/// `graph`'s output called `name`, or with null its only one.
fn outputOf(graph: *const Element, name: ?[]const u8) ?*const Element {
    if (name) |wanted| return child(graph, "output", wanted);
    var found: ?*const Element = null;
    for (graph.children) |*element| {
        if (!std.mem.eql(u8, element.name, "output")) continue;
        if (found != null) return null;
        found = element;
    }
    return found;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, name, candidate)) return true;
    return false;
}

const testing = std.testing;

const TestRead = struct {
    arena: std.heap.ArenaAllocator,
    data: *gltf.cgltf.Data,
    diagnostics: std.Io.Writer.Allocating,
    collector: material_textures.Collector,

    fn init(t: *TestRead) !void {
        t.arena = .init(testing.allocator);
        errdefer t.arena.deinit();
        t.diagnostics = .init(testing.allocator);
        errdefer t.diagnostics.deinit();
        t.data = try gltf.parseBytes("{\"asset\":{\"version\":\"2.0\"}}", &t.diagnostics.writer);
        errdefer gltf.cgltf.free(t.data);
        t.collector = try .init(testing.allocator, t.data, &t.diagnostics.writer);
    }

    fn deinit(t: *TestRead) void {
        t.collector.deinit();
        gltf.cgltf.free(t.data);
        t.diagnostics.deinit();
        t.arena.deinit();
    }

    /// Reads a material whose document holds `nodes`, and its shader `inputs`.
    fn readText(t: *TestRead, nodes: []const u8, inputs: []const u8) Error!Description {
        const text = try std.mem.concat(t.arena.allocator(), u8, &.{
            "<materialx version=\"1.39\" colorspace=\"lin_rec709\">",                                                                                             nodes,
            "<open_pbr_surface name=\"s\" type=\"surfaceshader\">",                                                                                               inputs,
            "</open_pbr_surface><surfacematerial name=\"M\"><input name=\"surfaceshader\" type=\"surfaceshader\" nodename=\"s\"/></surfacematerial></materialx>",
        });
        const document: Document = try .parse(t.arena.allocator(), text, "test", .beside, &t.diagnostics.writer);
        return read(&document, document.only().?, "M", &t.collector);
    }
};

fn readOne(nodes: []const u8, inputs: []const u8) !Description {
    var t: TestRead = undefined;
    try t.init();
    defer t.deinit();
    return t.readText(nodes, inputs) catch |err| {
        std.debug.print("{s}", .{t.diagnostics.written()});
        return err;
    };
}

fn expectRefused(nodes: []const u8, inputs: []const u8, message: []const u8) !void {
    var t: TestRead = undefined;
    try t.init();
    defer t.deinit();
    if (t.readText(nodes, inputs)) |_| return error.TestUnexpectedResult else |_| {}
    if (std.mem.indexOf(u8, t.diagnostics.written(), message) == null) {
        std.debug.print("expected '{s}' in: {s}", .{ message, t.diagnostics.written() });
        return error.TestUnexpectedResult;
    }
}

/// Every number and colour of OpenPBR.
const value_inputs = [_][]const u8{
    "base_weight",        "base_diffuse_roughness", "base_metalness",                "specular_weight",
    "specular_roughness", "specular_ior",           "specular_roughness_anisotropy", "emission_luminance",
    "geometry_opacity",   "transmission_weight",    "transmission_depth",            "transmission_scatter_anisotropy",
    "subsurface_weight",  "subsurface_radius",      "subsurface_scatter_anisotropy", "transmission_dispersion_scale",
    "fuzz_weight",        "fuzz_roughness",         "coat_weight",                   "transmission_dispersion_abbe_number",
    "coat_roughness",     "coat_ior",               "coat_roughness_anisotropy",     "coat_darkening",
    "thin_film_weight",   "thin_film_thickness",    "thin_film_ior",
};
const color_inputs = [_][]const u8{
    "base_color",              "specular_color",       "emission_color", "transmission_color",
    "subsurface_color",        "transmission_scatter", "fuzz_color",     "coat_color",
    "subsurface_radius_scale",
};
/// What turns on the parts of the others.
const weights = [_][]const u8{ "emission_luminance", "transmission_weight", "subsurface_weight", "fuzz_weight", "coat_weight", "thin_film_weight" };

/// The shader input `name` with `content`, beside every weight at 1.
fn inputsWith(arena: std.mem.Allocator, name: []const u8, kind: []const u8, content: []const u8) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (weights) |weight| {
        if (std.mem.eql(u8, weight, name)) continue;
        try text.print(arena, "<input name=\"{s}\" type=\"float\" value=\"1\"/>", .{weight});
    }
    try text.print(arena, "<input name=\"{s}\" type=\"{s}\" {s}/>", .{ name, kind, content });
    return text.items;
}

/// The field of `d` the shader input `name` fills.
fn fieldOf(comptime T: type, d: *const Description, name: []const u8) ?T {
    inline for (comptime std.enums.values(ShaderPart)) |part| {
        const element = &@field(d, @tagName(part));
        const info = @typeInfo(@TypeOf(element.*)).@"struct";
        inline for (info.field_names, info.field_types) |field, Field| {
            if (Field == T) {
                if (std.mem.eql(u8, name, comptime part.prefix() ++ field)) return @field(element, field);
            }
        }
    }
    return null;
}

test "every number is read as a value and as an image's channel" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const nodes =
        \\<image name="i" type="vector4"><input name="file" type="filename" value="a.png"/></image>
        \\<extract name="g" type="float"><input name="in" type="vector4" nodename="i"/><input name="index" type="integer" value="1"/></extract>
    ;
    for (value_inputs) |name| {
        const constant = try readOne("", try inputsWith(arena.allocator(), name, "float", "value=\"0.37\""));
        try testing.expectEqual(format.Value.of(0.37), fieldOf(format.Value, &constant, name).?);
        const textured = try readOne(nodes, try inputsWith(arena.allocator(), name, "float", "nodename=\"g\""));
        try testing.expectEqual(format.Value{ .value = 1, .texture = 0, .channel = .g }, fieldOf(format.Value, &textured, name).?);
    }
}

test "every colour is read as a value and as an image" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const nodes =
        \\<image name="i" type="color3"><input name="file" type="filename" value="a.png" colorspace="srgb_texture"/></image>
    ;
    for (color_inputs) |name| {
        const constant = try readOne("", try inputsWith(arena.allocator(), name, "color3", "value=\"0.1, 0.2, 0.3\""));
        try testing.expectEqual(format.Color{ .value = .{ 0.1, 0.2, 0.3 } }, fieldOf(format.Color, &constant, name).?);
        const textured = try readOne(nodes, try inputsWith(arena.allocator(), name, "color3", "nodename=\"i\""));
        try testing.expectEqual(format.Color{ .value = @splat(1), .texture = 0 }, fieldOf(format.Color, &textured, name).?);
    }
}

test "the input lists above leave out nothing" {
    var count: usize = 0;
    inline for (comptime std.enums.values(ShaderPart)) |part| {
        inline for (@typeInfo(@FieldType(Description, @tagName(part))).@"struct".field_types) |Field| {
            if (Field == format.Value or Field == format.Color) count += 1;
        }
    }
    try testing.expectEqual(value_inputs.len + color_inputs.len, count);
    for (value_inputs ++ color_inputs) |name| try testing.expect(knownInput(name));
}

test "inputs left out keep OpenPBR's defaults, and unused parts go unread" {
    const d = try readOne(
        \\<noise2d name="n" type="float"/>
    ,
        \\<input name="coat_roughness" type="float" nodename="n"/><input name="emission_color" type="color3" nodename="n"/>
        \\<input name="geometry_coat_normal" type="vector3" nodename="n"/><input name="geometry_normal" type="vector3"/>
    );
    try testing.expectEqual(Description{}, d);
}

/// What Blender's exporter makes of one image's colour, alpha, and blue, placed by a Mapping node.
const blender_nodes =
    \\<nodegraph name="NG">
    \\ <texcoord name="uv" type="vector2"/>
    \\ <convert name="uv3" type="vector3"><input name="in" type="vector2" nodename="uv"/></convert>
    \\ <multiply name="scaled" type="vector3"><input name="in1" type="vector3" nodename="uv3"/><input name="in2" type="vector3" value="2, 3, 1"/></multiply>
    \\ <rotate3d name="x" type="vector3"><input name="in" type="vector3" nodename="scaled"/><input name="amount" type="float" value="0"/><input name="axis" type="vector3" value="1, 0, 0"/></rotate3d>
    \\ <rotate3d name="z" type="vector3"><input name="in" type="vector3" nodename="x"/><input name="amount" type="float" value="28.64789"/><input name="axis" type="vector3" value="0, 0, 1"/></rotate3d>
    \\ <add name="moved" type="vector3"><input name="in1" type="vector3" nodename="z"/><input name="in2" type="vector3" value="0.1, 0.2, 0"/></add>
    \\ <convert name="uv2" type="vector2"><input name="in" type="vector3" nodename="moved"/></convert>
    \\ <image name="i" type="color4"><input name="file" type="filename" value="tex/a.png" colorspace="srgb_texture"/><input name="texcoord" type="vector2" nodename="uv2"/>
    \\  <input name="uaddressmode" type="string" value="clamp"/><input name="vaddressmode" type="string" value="mirror"/></image>
    \\ <convert name="rgb" type="color3"><input name="in" type="color4" nodename="i"/></convert>
    \\ <extract name="alpha" type="float"><input name="in" type="color4" nodename="i"/><input name="index" type="integer" value="3"/></extract>
    \\ <separate3 name="parts" type="multioutput"><input name="in" type="color3" nodename="rgb"/></separate3>
    \\ <ifgreater name="mask" type="float"><input name="value1" type="float" nodename="alpha"/><input name="value2" type="float" value="0.4"/><input name="in1" type="float" value="1"/><input name="in2" type="float" value="0"/></ifgreater>
    \\ <output name="color" type="color3" nodename="rgb"/><output name="opacity" type="float" nodename="mask"/><output name="blue" type="float" nodename="parts" output="outb"/>
    \\</nodegraph>
;

test "one image serves colour, a channel, and a mask, placed and wrapped" {
    var t: TestRead = undefined;
    try t.init();
    defer t.deinit();
    const d = try t.readText(blender_nodes,
        \\<input name="base_color" type="color3" nodegraph="NG" output="color"/>
        \\<input name="base_metalness" type="float" nodegraph="NG" output="blue"/>
        \\<input name="geometry_opacity" type="float" nodegraph="NG" output="opacity"/>
        \\<input name="geometry_thin_walled" type="boolean" value="true"/>
    );
    try testing.expectEqual(0, d.material.base_color.texture);
    try testing.expectEqual(format.Value{ .value = 1, .texture = 0, .channel = .b }, d.material.base_metalness);
    try testing.expectEqual(format.Value{ .value = 1, .texture = 0, .channel = .a }, d.material.geometry_opacity);
    try testing.expectEqual(.mask, d.material.alpha_mode);
    try testing.expectEqual(0.4, d.material.alpha_cutoff);
    try testing.expectEqual(1, d.material.geometry_thin_walled);
    try testing.expect(d.uv.equals(UvTransform.placed(.{ 2, 3 }, 0.5, .{ 0.1, 0.2 }).flipped()));
    try testing.expectEqual(1, t.collector.uses.items.len);
    const use = t.collector.uses.items[0];
    try testing.expectEqual(.srgb, use.color_space);
    try testing.expectEqual(.clamp, use.wrap_u);
    try testing.expectEqual(.mirror, use.wrap_v);
    try testing.expectEqualStrings("tex/a.png", t.collector.images.items[0].source.file);
}

test "an image times a constant keeps the constant" {
    const image = "<image name=\"i\" type=\"color4\"><input name=\"file\" type=\"filename\" value=\"a.png\"/></image>";
    const d = try readOne(image ++
        \\<convert name="c" type="color3"><input name="in" type="color4" nodename="i"/></convert>
        \\<multiply name="scaled" type="color3"><input name="in1" type="color3" nodename="c"/><input name="in2" type="color3" value="2, 3, 4"/></multiply>
        \\<extract name="blue" type="float"><input name="in" type="color3" nodename="scaled"/><input name="index" type="integer" value="2"/></extract>
        \\<extract name="g" type="float"><input name="in" type="color4" nodename="i"/><input name="index" type="integer" value="1"/></extract>
        \\<multiply name="bright" type="float"><input name="in1" type="float" value="50"/><input name="in2" type="float" nodename="g"/></multiply>
        \\<multiply name="brighter" type="float"><input name="in1" type="float" nodename="bright"/><input name="in2" type="float" value="10"/></multiply>
    ,
        \\<input name="emission_color" type="color3" nodename="scaled"/>
        \\<input name="emission_luminance" type="float" nodename="brighter"/>
        \\<input name="specular_ior" type="float" nodename="blue"/>
    );
    try testing.expectEqual([3]f32{ 2, 3, 4 }, d.material.emission_color.value);
    try testing.expectEqual(500, d.material.emission_luminance.value);
    try testing.expectEqual(format.Channel.g, d.material.emission_luminance.channel);
    try testing.expectEqual(4, d.material.specular_ior.value);
    try testing.expectEqual(format.Channel.b, d.material.specular_ior.channel);
    for ([_][2][]const u8{
        .{ image ++ "<multiply name=\"n\" type=\"color4\"><input name=\"in1\" type=\"color4\" nodename=\"i\"/><input name=\"in2\" type=\"color4\" nodename=\"i\"/></multiply>", "two images" },
        .{ image ++ "<multiply name=\"n\" type=\"color4\"><input name=\"in1\" type=\"color4\" nodename=\"i\"/></multiply>", "no 'in2'" },
        .{ "<multiply name=\"n\" type=\"float\"><input name=\"in1\" type=\"float\" value=\"1\"/><input name=\"in2\" type=\"float\" value=\"2\"/></multiply>", "<multiply> node 'n'" },
    }) |case| try expectRefused(case[0], "<input name=\"base_color\" type=\"color3\" nodename=\"n\"/>", case[1]);
}

test "opacity without a cutoff blends, unless it is 1" {
    const input = "<input name=\"geometry_opacity\" type=\"float\" value=\"{s}\"/>";
    try testing.expectEqual(.@"opaque", (try readOne("", std.fmt.comptimePrint(input, .{"1"}))).material.alpha_mode);
    try testing.expectEqual(.blend, (try readOne("", std.fmt.comptimePrint(input, .{"0.5"}))).material.alpha_mode);
}

test "normal maps and turned tangents are read" {
    const d = try readOne(
        \\<image name="i" type="vector3"><input name="file" type="filename" value="n.png"/></image>
        \\<tangent name="t" type="vector3"><input name="space" type="string" value="world"/></tangent>
        \\<normal name="up" type="vector3"/>
        \\<normalize name="t1" type="vector3"><input name="in" type="vector3" nodename="t"/></normalize>
        \\<normalize name="n1" type="vector3"><input name="in" type="vector3" nodename="up"/></normalize>
        \\<rotate3d name="turned" type="vector3"><input name="in" type="vector3" nodename="t1"/><input name="amount" type="float" value="-90"/><input name="axis" type="vector3" nodename="n1"/></rotate3d>
        \\<normalmap name="n" type="vector3"><input name="in" type="vector3" nodename="i"/><input name="scale" type="float" value="0.5"/><input name="tangent" type="vector3" nodename="t1"/></normalmap>
    ,
        \\<input name="geometry_normal" type="vector3" nodename="n"/><input name="geometry_tangent" type="vector3" nodename="turned"/>
        \\<input name="coat_weight" type="float" value="1"/><input name="geometry_coat_normal" type="vector3" nodename="n1"/><input name="geometry_coat_tangent" type="vector3" nodename="t1"/>
    );
    try testing.expectEqual(format.Normal{ .texture = 0, .scale = 0.5 }, d.material.geometry_normal);
    try testing.expectApproxEqAbs(std.math.pi / 2.0, d.material.geometry_tangent.rotation, 1e-5);
    try testing.expectEqual(format.none, d.material.geometry_tangent.texture);
    try testing.expectEqual(format.Normal{}, d.coat.normal);
    try testing.expectEqual(format.Tangent{}, d.coat.tangent);
}

test "a tangent's direction image is read as a normal map, then turned" {
    const nodes =
        \\<image name="i" type="vector3"><input name="file" type="filename" value="direction.png"/></image>
        \\<normal name="up" type="vector3"/>
        \\<normalmap name="d" type="vector3"><input name="in" type="vector3" nodename="i"/><input name="scale" type="float" value="{s}"/></normalmap>
        \\<rotate3d name="turned" type="vector3"><input name="in" type="vector3" nodename="d"/><input name="amount" type="float" value="-90"/><input name="axis" type="vector3" nodename="up"/></rotate3d>
    ;
    const inputs = "<input name=\"geometry_tangent\" type=\"vector3\" nodename=\"turned\"/>";
    const d = try readOne(std.fmt.comptimePrint(nodes, .{"1"}), inputs);
    try testing.expectEqual(format.Tangent{ .texture = 0, .rotation = std.math.pi / 2.0 }, d.material.geometry_tangent);
    try expectRefused(std.fmt.comptimePrint(nodes, .{"0.5"}), inputs, "a tangent's direction image scaled");
}

test "a nodegraph's inputs, constants, and sRGB colours resolve" {
    const d = try readOne(
        \\<nodegraph name="NG"><input name="tint" type="color3" value="0.5, 0.5, 0.5" colorspace="srgb_texture"/>
        \\ <constant name="c" type="color3"><input name="value" type="color3" interfacename="tint"/></constant>
        \\ <swizzle name="y" type="float"><input name="in" type="color3" nodename="c"/><input name="channels" type="string" value="g"/></swizzle>
        \\ <output name="out" type="float" nodename="y"/></nodegraph>
    ,
        \\<input name="base_metalness" type="float" nodegraph="NG"/>
    );
    try testing.expectApproxEqAbs(0.21404, d.material.base_metalness.value, 1e-4);
}

test "place2d and tiledimage place images as MaterialX does" {
    const inputs = "<input name=\"base_metalness\" type=\"float\" nodename=\"i\"/>";
    const file = "<input name=\"file\" type=\"filename\" value=\"a.png\"/>";
    const placed = try readOne("<texcoord name=\"uv\" type=\"vector2\"/><place2d name=\"p\" type=\"vector2\"><input name=\"texcoord\" type=\"vector2\" nodename=\"uv\"/>" ++
        "<input name=\"scale\" type=\"vector2\" value=\"0.5, 0.25\"/><input name=\"rotate\" type=\"float\" value=\"30\"/><input name=\"offset\" type=\"vector2\" value=\"1, 2\"/></place2d>" ++
        "<image name=\"i\" type=\"float\">" ++ file ++ "<input name=\"texcoord\" type=\"vector2\" nodename=\"p\"/></image>", inputs);
    try testing.expect(placed.uv.equals(UvTransform.placed(.{ 2, 4 }, std.math.pi / 6.0, .{ -1, -2 }).flipped()));
    const tiled = try readOne("<tiledimage name=\"i\" type=\"float\">" ++ file ++ "<input name=\"uvtiling\" type=\"vector2\" value=\"2, 3\"/><input name=\"uvoffset\" type=\"vector2\" value=\"0.5, 0\"/></tiledimage>", inputs);
    try testing.expect(tiled.uv.equals(UvTransform.placed(.{ 2, 3 }, 0, .{ -0.5, 0 }).flipped()));
}

test "what cannot be read is refused, naming the input or node" {
    const metal = "<input name=\"base_metalness\" type=\"float\" nodename=\"n\"/>";
    const file = "<input name=\"file\" type=\"filename\" value=\"a.png\"/>";
    for ([_][3][]const u8{
        .{ "<noise2d name=\"n\" type=\"float\"/>", metal, "<noise2d> node 'n'" },
        .{ "", metal, "no node 'n'" },
        .{ "<dot name=\"n\" type=\"float\"><input name=\"in\" type=\"float\" nodename=\"n\"/></dot>", metal, "loop" },
        .{ "<image name=\"n\" type=\"float\"/>", metal, "no file" },
        .{ "<image name=\"n\" type=\"float\">" ++ file ++ "<input name=\"uaddressmode\" type=\"string\" value=\"constant\"/></image>", metal, "Clip" },
        .{ "<image name=\"n\" type=\"color3\">" ++ file ++ "</image>", metal, "a colour where a number" },
        .{ "<image name=\"n\" type=\"color3\"><input name=\"file\" type=\"filename\" value=\"a.png\" colorspace=\"acescg\"/></image>", metal, "acescg" },
        .{ "<texcoord name=\"uv\" type=\"vector2\"><input name=\"index\" type=\"integer\" value=\"1\"/></texcoord><image name=\"n\" type=\"float\">" ++ file ++ "<input name=\"texcoord\" type=\"vector2\" nodename=\"uv\"/></image>", metal, "another UV map" },
        .{ "<image name=\"n\" type=\"float\">" ++ file ++ "</image><tiledimage name=\"t\" type=\"float\">" ++ file ++ "<input name=\"uvtiling\" type=\"vector2\" value=\"2, 2\"/></tiledimage>", metal ++ "<input name=\"base_weight\" type=\"float\" nodename=\"t\"/>", "placed differently" },
        .{ "<image name=\"n\" type=\"color3\"><input name=\"file\" type=\"filename\" value=\"a.png\" colorspace=\"srgb_texture\"/></image><normalmap name=\"m\" type=\"vector3\"><input name=\"in\" type=\"vector3\" nodename=\"n\"/></normalmap>", "<input name=\"geometry_normal\" type=\"vector3\" nodename=\"m\"/>", "Non-Color" },
        .{ "<bump name=\"n\" type=\"vector3\"/>", "<input name=\"geometry_normal\" type=\"vector3\" nodename=\"n\"/>", "<bump> node 'n'" },
        .{ "", "<input name=\"base_metalness\" type=\"float\" value=\"x\"/>", "not a number" },
        .{ "", "<input name=\"base_metalness\" type=\"float\" value=\"inf\"/>", "not a number" },
        .{ "", "<input name=\"base_color\" type=\"color3\" value=\"1, 1\"/>", "not a color3" },
        .{ "", "<input name=\"base_colour\" type=\"float\" value=\"1\"/>", "no input 'base_colour'" },
    }) |case| try expectRefused(case[0], case[1], case[2]);
}

test "every truncation of a document is refused" {
    var t: TestRead = undefined;
    try t.init();
    defer t.deinit();
    const text = "<materialx version=\"1.39\">" ++ blender_nodes ++ "</materialx>";
    for (0..text.len) |length| {
        try testing.expectError(error.InvalidGltf, Document.parse(t.arena.allocator(), text[0..length], "test", .beside, &t.diagnostics.writer));
    }
}

test "other documents, versions, and shaders are refused" {
    var t: TestRead = undefined;
    try t.init();
    defer t.deinit();
    const arena = t.arena.allocator();
    for ([_][]const u8{ "<mtlx/>", "<materialx/>", "<materialx version=\"1.36\"/>", "<materialx version=\"2.0\"/>" }) |text| {
        if (Document.parse(arena, text, "test", .beside, &t.diagnostics.writer)) |_| return error.TestUnexpectedResult else |_| {}
    }
    const document: Document = try .parse(arena, "<materialx version=\"1.39\"><standard_surface name=\"s\" type=\"surfaceshader\"/><surfacematerial name=\"M\"><input name=\"surfaceshader\" type=\"surfaceshader\" nodename=\"s\"/></surfacematerial></materialx>", "test", .beside, &t.diagnostics.writer);
    try testing.expectError(error.Unsupported, read(&document, document.only().?, "M", &t.collector));
}

test "names match with what MaterialX cannot hold made underscores" {
    try testing.expect(nameMatches("Red_paint_001", "Red paint.001"));
    try testing.expect(nameMatches("plain", "plain"));
    try testing.expect(!nameMatches("Red_paint", "Red paint.001"));
    try testing.expect(!nameMatches("a_b", "acb"));
}

/// `tools/blender/test_ousia.py`'s GLB, as Blender's exporter wrote it.
const TestExport = struct {
    imported: gltf_import.Imported,

    fn init() !TestExport {
        var diagnostics: std.Io.Writer.Allocating = .init(testing.allocator);
        defer diagnostics.deinit();
        errdefer std.debug.print("{s}", .{diagnostics.written()});
        return .{ .imported = try gltf_import.importBytes(testing.allocator, @embedFile("test/openpbr_inputs.glb"), null, &diagnostics.writer) };
    }

    fn deinit(t: *TestExport) void {
        t.imported.model.deinit(testing.allocator);
        t.imported.images.deinit(testing.allocator);
    }

    fn material(t: *const TestExport, name: []const u8) !Description {
        const set: format.Set = .of(t.imported.model);
        for (set.materials, 0..) |m, i| {
            if (std.mem.eql(u8, set.string(m.name), name)) return .of(set, i);
        }
        return error.TestUnexpectedResult;
    }

    fn expectImage(t: *const TestExport, name: []const u8, color_space: mipmaps.ColorSpace, texture: u32) !void {
        const use = t.imported.images.uses[texture];
        try testing.expectEqualStrings(name, t.imported.images.images[use.image].stem);
        try testing.expectEqual(color_space, use.color_space);
    }

    /// The UVs of `name`'s triangle, which are (0, 0), (1, 0), and (0, 1) where V runs up.
    fn expectPlaced(t: *const TestExport, name: []const u8, placed: UvTransform) !void {
        const model = t.imported.model;
        const primitive = for (model.primitives) |primitive| {
            if (std.mem.eql(u8, model.string(model.materials[primitive.material].name), name)) break primitive;
        } else return error.TestUnexpectedResult;
        const corners = [_]core.math.Vec2{ .{ .x = 0, .y = 1 }, .{ .x = 1, .y = 1 }, .{ .x = 0, .y = 0 } };
        for (corners) |corner| {
            const want = placed.flipped().apply(corner);
            for (model.vertices[primitive.first_vertex..][0..primitive.vertex_count]) |vertex| {
                if (@abs(vertex.uv.x - want.x) < 1e-5 and @abs(vertex.uv.y - want.y) < 1e-5) break;
            } else return error.TestUnexpectedResult;
        }
    }
};

/// What the script sets number `name` to, or colour's red.
fn exportedValue(name: []const u8) f32 {
    var rank: f32 = 1;
    for (value_inputs ++ color_inputs) |other| {
        if (std.mem.lessThan(u8, other, name)) rank += 1;
    }
    return rank / 64;
}

test "every input of Blender's OpenPBR node arrives as a value" {
    var t: TestExport = try .init();
    defer t.deinit();
    const d = try t.material("values");
    for (value_inputs) |name| try testing.expectEqual(format.Value.of(exportedValue(name)), fieldOf(format.Value, &d, name).?);
    for (color_inputs) |name| {
        const red = exportedValue(name);
        try testing.expectEqual(format.Color{ .value = .{ red, red / 2, red / 4 } }, fieldOf(format.Color, &d, name).?);
    }
    try testing.expectEqual(1, d.material.geometry_thin_walled);
    const constants = (try t.material("constants")).material;
    try testing.expectEqual(format.Value.of(0.375), constants.specular_roughness);
    try testing.expectEqual(format.Color{ .value = .{ 0.25, 0.5, 0.75 } }, constants.base_color);
}

test "every input of Blender's OpenPBR node arrives as an image" {
    var t: TestExport = try .init();
    defer t.deinit();
    const d = try t.material("images");
    for (value_inputs) |name| try t.expectImage(name, .linear, fieldOf(format.Value, &d, name).?.texture);
    for (color_inputs) |name| try t.expectImage(name, .srgb, fieldOf(format.Color, &d, name).?.texture);
}

test "normal maps, tangents, and shared images arrive from Blender" {
    var t: TestExport = try .init();
    defer t.deinit();
    const geometry = try t.material("geometry");
    try t.expectImage("normal", .linear, geometry.material.geometry_normal.texture);
    try testing.expectEqual(0.5, geometry.material.geometry_normal.scale);
    try t.expectImage("coat_normal", .linear, geometry.coat.normal.texture);
    try testing.expectEqual(1, geometry.coat.normal.scale);
    try testing.expectApproxEqAbs(0.25, geometry.material.geometry_tangent.rotation, 1e-5);
    try testing.expectApproxEqAbs(-0.75, geometry.coat.tangent.rotation, 1e-5);

    const shared = (try t.material("channels")).material;
    const texture = shared.base_color.texture;
    try t.expectImage("shared", .srgb, texture);
    try testing.expectEqual(.mirror, t.imported.images.uses[texture].wrap_u);
    try testing.expectEqual(format.Value{ .value = 1, .texture = texture, .channel = .g }, shared.specular_roughness);
    try testing.expectEqual(format.Value{ .value = 1, .texture = texture, .channel = .b }, shared.base_metalness);
    try testing.expectEqual(format.Value{ .value = 1, .texture = texture, .channel = .a }, shared.geometry_opacity);
    try testing.expectEqual(.mask, shared.alpha_mode);
    try testing.expectEqual(0.25, shared.alpha_cutoff);
}

test "Blender's Mapping nodes place UVs as in Cycles" {
    var t: TestExport = try .init();
    defer t.deinit();
    // Blender turns counter-clockwise; a Texture mapping undoes a Point one.
    const turned: UvTransform = .placed(.{ 2, 3 }, -0.5, .{ 0, 0 });
    try t.expectPlaced("mapping_vector", turned);
    try t.expectPlaced("mapping_point", turned.then(.placed(.{ 1, 1 }, 0, .{ 0.1, 0.2 })));
    const back: UvTransform = .placed(.{ 1, 1 }, 0, .{ -0.1, -0.2 });
    try t.expectPlaced("mapping_texture", back.then(.placed(.{ 1, 1 }, 0.5, .{ 0, 0 })).then(.placed(.{ 1.0 / 2.0, 1.0 / 3.0 }, 0, .{ 0, 0 })));
}

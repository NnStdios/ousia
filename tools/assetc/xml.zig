//! A reader for the XML MaterialX documents are written in: elements and
//! attributes. Text between elements, comments, and processing instructions
//! are skipped; document types, which can define entities, are refused.

const std = @import("std");

pub const Error = error{ OutOfMemory, InvalidXml };

pub const Attribute = struct { name: []const u8, value: []const u8 };

pub const Element = struct {
    name: []const u8,
    attributes: []const Attribute,
    children: []const Element,

    pub fn attribute(element: *const Element, name: []const u8) ?[]const u8 {
        for (element.attributes) |a| if (std.mem.eql(u8, a.name, name)) return a.value;
        return null;
    }
};

/// Deeper nesting is refused.
const depth_max = 64;

/// The root element of `text`. Everything is allocated with `arena`, and
/// borrows from `text`.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Error!Element {
    var parser: Parser = .{ .arena = arena, .text = text };
    if (std.mem.startsWith(u8, text, "\xef\xbb\xbf")) parser.at = 3;
    try parser.skipMisc();
    const root = try parser.element(0);
    try parser.skipMisc();
    if (parser.at != text.len) return error.InvalidXml;
    return root;
}

const Parser = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    at: usize = 0,

    fn rest(parser: *const Parser) []const u8 {
        return parser.text[parser.at..];
    }

    fn accept(parser: *Parser, token: []const u8) bool {
        if (!std.mem.startsWith(u8, parser.rest(), token)) return false;
        parser.at += token.len;
        return true;
    }

    fn expect(parser: *Parser, token: []const u8) Error!void {
        if (!parser.accept(token)) return error.InvalidXml;
    }

    fn skipPast(parser: *Parser, token: []const u8) Error!void {
        const found = std.mem.indexOf(u8, parser.rest(), token) orelse return error.InvalidXml;
        parser.at += found + token.len;
    }

    fn skipSpace(parser: *Parser) void {
        while (parser.at < parser.text.len and std.ascii.isWhitespace(parser.text[parser.at])) parser.at += 1;
    }

    /// Skips white space, comments, and processing instructions.
    fn skipMisc(parser: *Parser) Error!void {
        while (true) {
            parser.skipSpace();
            if (parser.accept("<!--")) {
                try parser.skipPast("-->");
            } else if (parser.accept("<?")) {
                try parser.skipPast("?>");
            } else return;
        }
    }

    fn element(parser: *Parser, depth: usize) Error!Element {
        if (depth == depth_max) return error.InvalidXml;
        try parser.expect("<");
        const tag = try parser.name();
        var attributes: std.ArrayList(Attribute) = .empty;
        while (true) {
            parser.skipSpace();
            if (parser.accept("/>")) return .{ .name = tag, .attributes = attributes.items, .children = &.{} };
            if (parser.accept(">")) break;
            const attribute = try parser.attributeHere();
            for (attributes.items) |other| if (std.mem.eql(u8, other.name, attribute.name)) return error.InvalidXml;
            try attributes.append(parser.arena, attribute);
        }
        var children: std.ArrayList(Element) = .empty;
        while (true) {
            parser.at = std.mem.indexOfScalarPos(u8, parser.text, parser.at, '<') orelse return error.InvalidXml;
            try parser.skipMisc();
            if (!std.mem.startsWith(u8, parser.rest(), "<")) continue;
            if (parser.accept("</")) break;
            try children.append(parser.arena, try parser.element(depth + 1));
        }
        if (!std.mem.eql(u8, try parser.name(), tag)) return error.InvalidXml;
        parser.skipSpace();
        try parser.expect(">");
        return .{ .name = tag, .attributes = attributes.items, .children = children.items };
    }

    fn attributeHere(parser: *Parser) Error!Attribute {
        const attribute_name = try parser.name();
        parser.skipSpace();
        try parser.expect("=");
        parser.skipSpace();
        const quote = if (parser.accept("\"")) "\"" else if (parser.accept("'")) "'" else return error.InvalidXml;
        const start = parser.at;
        try parser.skipPast(quote);
        return .{ .name = attribute_name, .value = try unescape(parser.arena, parser.text[start .. parser.at - 1]) };
    }

    fn name(parser: *Parser) Error![]const u8 {
        const start = parser.at;
        while (parser.at < parser.text.len and nameByte(parser.text[parser.at])) parser.at += 1;
        if (parser.at == start) return error.InvalidXml;
        return parser.text[start..parser.at];
    }
};

fn nameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80 or std.mem.indexOfScalar(u8, "_-.:", c) != null;
}

/// `value` with its entities replaced.
fn unescape(arena: std.mem.Allocator, value: []const u8) Error![]const u8 {
    if (std.mem.indexOfScalar(u8, value, '<') != null) return error.InvalidXml;
    if (std.mem.indexOfScalar(u8, value, '&') == null) return value;
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] != '&') {
            try result.append(arena, value[i]);
            i += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, value, i, ';') orelse return error.InvalidXml;
        var buffer: [4]u8 = undefined;
        try result.appendSlice(arena, try entity(value[i + 1 .. end], &buffer));
        i = end + 1;
    }
    return result.items;
}

fn entity(name: []const u8, buffer: *[4]u8) Error![]const u8 {
    const named = [_][2][]const u8{ .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" } };
    for (named) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    if (!std.mem.startsWith(u8, name, "#")) return error.InvalidXml;
    const hex = std.mem.startsWith(u8, name, "#x");
    const code = std.fmt.parseInt(u21, name[if (hex) 2 else 1..], if (hex) 16 else 10) catch return error.InvalidXml;
    const length = std.unicode.utf8Encode(code, buffer) catch return error.InvalidXml;
    return buffer[0..length];
}

const testing = std.testing;

const sample =
    \\<?xml version="1.0"?>
    \\<!-- a <comment> -->
    \\<materialx version='1.39'>
    \\  text <node name="a &amp; &#x62;" /> <!-- <gone/> --> more
    \\  <graph name="g"><input name="x" value="1 > 0"/></graph>
    \\</materialx >
;

test "elements, attributes, and entities are read" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(), sample);
    try testing.expectEqualStrings("materialx", root.name);
    try testing.expectEqualStrings("1.39", root.attribute("version").?);
    try testing.expectEqual(2, root.children.len);
    try testing.expectEqualStrings("a & b", root.children[0].attribute("name").?);
    try testing.expectEqualStrings("1 > 0", root.children[1].children[0].attribute("value").?);
    try testing.expectEqual(null, root.attribute("absent"));
}

test "every truncation is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (0..sample.len) |length| {
        try testing.expectError(error.InvalidXml, parse(arena.allocator(), sample[0..length]));
    }
}

test "malformed documents are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "<a></b>",                              "<a/><b/>",          "<a x=1/>",
        "<a x=\"1\" x=\"2\"/>",                 "<a x=\"&nope;\"/>", "<a x=\"&#xD800;\"/>",
        "<!DOCTYPE a [<!ENTITY b \"c\">]><a/>", "<a x=\"&amp\"/>",   "<a><![CDATA[x]]></a>",
        "<a></a></a>",                          "< a/>",             "<a x=\"<\"/>",
    }) |text| try testing.expectError(error.InvalidXml, parse(arena.allocator(), text));

    var deep: std.ArrayList(u8) = .empty;
    for (0..depth_max + 1) |_| try deep.appendSlice(arena.allocator(), "<a>");
    try testing.expectError(error.InvalidXml, parse(arena.allocator(), deep.items));
}

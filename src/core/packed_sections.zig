//! The file layout the packed asset formats share: a four-byte magic, a
//! `u16` version, one `u32` element count per section, then each section's
//! elements in order, all little-endian with no padding. A section is a
//! slice field of a plain struct; elements are ints, floats, enums, arrays,
//! and structs of those.

const std = @import("std");

pub const DecodeError = error{
    BadMagic,
    UnsupportedVersion,
    /// The data ends early or has bytes past the last section.
    Truncated,
    /// An index or range points outside its section, or an enum is unknown.
    InvalidData,
    OutOfMemory,
};

/// Encoding and decoding of `Sections`, a struct whose fields are all slices.
pub fn Format(comptime Sections: type, comptime magic: [4]u8, comptime version: u16) type {
    return struct {
        pub const header_size = magic.len + @sizeOf(u16);
        pub const section_names = @typeInfo(Sections).@"struct".field_names;

        /// Serialises `sections`. The caller owns the result.
        pub fn encode(allocator: std.mem.Allocator, sections: Sections) error{OutOfMemory}![]u8 {
            var size: usize = header_size + section_names.len * @sizeOf(u32);
            inline for (section_names) |name| {
                size += @field(sections, name).len * packedSize(Element(name));
            }
            const bytes = try allocator.alloc(u8, size);
            var writer: std.Io.Writer = .fixed(bytes);
            // The buffer is sized exactly above, so no write can fail.
            writeAll(&writer, sections) catch unreachable;
            std.debug.assert(writer.end == bytes.len);
            return bytes;
        }

        /// Parses the sections without checking references between them.
        /// Every slice of the result is allocated with `allocator`; free
        /// them with `free`.
        pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Sections {
            var reader: std.Io.Reader = .fixed(bytes);
            const file_magic = reader.takeArray(magic.len) catch return error.Truncated;
            if (!std.mem.eql(u8, file_magic, &magic)) return error.BadMagic;
            const file_version = reader.takeInt(u16, .little) catch return error.Truncated;
            if (file_version != version) return error.UnsupportedVersion;

            var counts: [section_names.len]u32 = undefined;
            for (&counts) |*count| count.* = reader.takeInt(u32, .little) catch return error.Truncated;
            var expected_size: u64 = header_size + counts.len * @sizeOf(u32);
            inline for (section_names, counts) |name, count| {
                expected_size += @as(u64, count) * packedSize(Element(name));
            }
            if (expected_size != bytes.len) return error.Truncated;

            var sections: Sections = .{};
            errdefer free(allocator, &sections);
            inline for (section_names, counts) |name, count| {
                const elems = try allocator.alloc(Element(name), count);
                @field(sections, name) = elems;
                // The size check above guarantees every read succeeds.
                for (elems) |*elem| elem.* = try readValue(Element(name), &reader);
            }
            return sections;
        }

        /// Frees every slice; only for sections that all came from `allocator`.
        pub fn free(allocator: std.mem.Allocator, sections: *Sections) void {
            inline for (section_names) |name| allocator.free(@field(sections, name));
            sections.* = undefined;
        }

        fn Element(comptime name: []const u8) type {
            return @typeInfo(@FieldType(Sections, name)).pointer.child;
        }

        fn writeAll(writer: *std.Io.Writer, sections: Sections) std.Io.Writer.Error!void {
            try writer.writeAll(&magic);
            try writer.writeInt(u16, version, .little);
            inline for (section_names) |name| {
                try writer.writeInt(u32, @intCast(@field(sections, name).len), .little);
            }
            inline for (section_names) |name| {
                for (@field(sections, name)) |elem| try writeValue(writer, elem);
            }
        }
    };
}

/// Bytes `T` takes in the file: its fields back to back, with no padding.
pub fn packedSize(comptime T: type) comptime_int {
    return switch (@typeInfo(T)) {
        .int, .float => @sizeOf(T),
        .@"enum" => |info| @sizeOf(info.tag_type),
        .array => |info| info.len * packedSize(info.child),
        .@"struct" => |info| {
            comptime var size = 0;
            inline for (info.field_types) |Field| size += packedSize(Field);
            return size;
        },
        else => @compileError("no packed form for " ++ @typeName(T)),
    };
}

fn writeValue(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => try writer.writeInt(T, value, .little),
        .float => try writer.writeInt(@Int(.unsigned, @bitSizeOf(T)), @bitCast(value), .little),
        .@"enum" => |info| try writer.writeInt(info.tag_type, @backingInt(value), .little),
        .array => for (value) |elem| try writeValue(writer, elem),
        .@"struct" => |info| inline for (info.field_names) |name| try writeValue(writer, @field(value, name)),
        else => @compileError("no packed form for " ++ @typeName(T)),
    }
}

fn readValue(comptime T: type, reader: *std.Io.Reader) error{InvalidData}!T {
    switch (@typeInfo(T)) {
        .int => return reader.takeInt(T, .little) catch unreachable,
        .float => return @bitCast(reader.takeInt(@Int(.unsigned, @bitSizeOf(T)), .little) catch unreachable),
        .@"enum" => |info| {
            const tag = reader.takeInt(info.tag_type, .little) catch unreachable;
            return std.enums.fromInt(T, tag) orelse error.InvalidData;
        },
        .array => |info| {
            var result: T = undefined;
            for (&result) |*elem| elem.* = try readValue(info.child, reader);
            return result;
        },
        .@"struct" => |info| {
            var result: T = undefined;
            inline for (info.field_names, info.field_types) |name, Field| @field(result, name) = try readValue(Field, reader);
            return result;
        },
        else => @compileError("no packed form for " ++ @typeName(T)),
    }
}

/// Whether `first..first + count` fits in a section of `len` elements.
pub fn inRange(first: u32, count: u32, len: usize) bool {
    return @as(u64, first) + count <= len;
}

/// Whether an optional index (`none` when absent) fits in `len` elements.
pub fn optionalInRange(index: u32, len: usize) bool {
    return index == none or index < len;
}

/// Marks an optional index as absent.
pub const none = std.math.maxInt(u32);

/// A byte range of a format's `strings` section.
pub const Str = extern struct {
    offset: u32 = 0,
    len: u32 = 0,

    pub const empty: Str = .{};
};

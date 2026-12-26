//! Build-time shader compiler: compiles one Slang file, with every entry
//! point it defines, into a single SPIR-V module for Vulkan.
//!
//! Usage: shaderc [--surface | --surface-traced | --cpp <include folder>] <input.slang> <output> <output.d> <import folder>...
//! Imports are looked for beside the input, then in the folders. With
//! `--surface` the input defines `surface`, and the entry points are those of
//! the first folder's `surface_shader.slang`, which draw with it, or with
//! `--surface-traced` those of `surface_shader_traced.slang`, which also
//! trace rays. With `--cpp` the output is C++ source instead, for running
//! shader code in tests, and `#include`s are also looked for in the include folder.
//! The `.d` file lists every source the shader read (Make syntax), so the
//! build reruns this when an imported file changes.

const std = @import("std");
const slang = @import("slang");

/// Larger shader sources are treated as a mistake rather than read.
const max_source_bytes = 4 * 1024 * 1024;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const surface: ?SurfaceEntries = if (args.len < 2) null else SurfaceEntries.ofFlag(args[1]);
    const cpp = args.len > 2 and std.mem.eql(u8, args[1], "--cpp");
    const paths = args[if (surface != null) 2 else if (cpp) 3 else 1..];
    if (paths.len < 4) {
        std.debug.print("usage: shaderc [--surface | --surface-traced | --cpp <include folder>] <input.slang> <output> <output.d> <import folder>...\n", .{});
        return 2;
    }
    const input = paths[0];
    const output = paths[1];
    const dep_file = paths[2];
    const import_dir = paths[3];
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    const source = try readSource(arena, io, input);
    const search_dir = try arena.dupeSentinel(u8, std.Io.Dir.path.dirname(input) orelse ".", 0);
    const module_name = try arena.dupeSentinel(u8, std.Io.Dir.path.stem(input), 0);

    const global = try slang.GlobalSession.create();
    defer global.deinit();
    var target = slang.target(if (cpp) .cpp_source else .spirv);
    target.compiler_option_entries = &keep_entry_point_names;
    target.compiler_option_entry_count = 1;
    const targets = [_]slang.TargetDesc{target};
    var search_paths: std.ArrayList([*:0]const u8) = .empty;
    try search_paths.append(arena, search_dir.ptr);
    for (paths[3..]) |folder| try search_paths.append(arena, folder.ptr);
    if (cpp) try search_paths.append(arena, args[2].ptr);
    const session = try global.createSession(.{ .targets = &targets, .search_paths = search_paths.items });
    defer session.deinit();

    var diagnostics: slang.Diagnostics = .{};
    defer diagnostics.deinit();
    const entries: Source = if (surface) |which| entries: {
        const path = try std.Io.Dir.path.joinZ(arena, &.{ import_dir, which.file() });
        break :entries .{ .name = @tagName(which), .path = path, .text = try readSource(arena, io, path) };
    } else .{ .name = module_name, .path = input, .text = source };
    const game: ?Source = if (surface != null) .{ .name = "game_surface", .path = input, .text = source } else null;
    const spirv = compile(arena, session, game, entries, &diagnostics) catch |err| {
        std.debug.print("{s}: {t}\n{s}", .{ input, err, diagnostics.text() });
        if (surface != null) std.debug.print("a surface shader needs `import ousia_surface;` and `public Surface surface(SurfaceInput input)`\n", .{});
        return 1;
    };
    defer spirv.code.deinit();
    if (diagnostics.text().len != 0) std.debug.print("{s}", .{diagnostics.text()});

    try cwd.writeFile(io, .{ .sub_path = output, .data = spirv.code.bytes() });
    try cwd.writeFile(io, .{ .sub_path = dep_file, .data = try depFile(arena, output, spirv.sources) });
    return 0;
}

fn readSource(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![:0]const u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(max_source_bytes), .of(u8), 0);
}

/// The modules in the import folder that draw with a game's `surface`.
const SurfaceEntries = enum {
    surface_shader,
    surface_shader_traced,

    fn ofFlag(flag: []const u8) ?SurfaceEntries {
        if (std.mem.eql(u8, flag, "--surface")) return .surface_shader;
        if (std.mem.eql(u8, flag, "--surface-traced")) return .surface_shader_traced;
        return null;
    }

    fn file(which: SurfaceEntries) []const u8 {
        return switch (which) {
            inline else => |entries| @tagName(entries) ++ ".slang",
        };
    }
};

const Source = struct {
    /// What other modules import it as.
    name: [:0]const u8,
    path: [:0]const u8,
    text: [:0]const u8,
};

/// `slang::CompilerOptionEntry`, which the bindings leave opaque.
const CompilerOption = extern struct {
    name: c_int,
    value: Value,

    const Value = extern struct {
        kind: c_int,
        int_0: i32 = 0,
        int_1: i32 = 0,
        string_0: ?[*:0]const u8 = null,
        string_1: ?[*:0]const u8 = null,
    };
};

/// Without this, Slang renames the entry point of a shader with only one to
/// `main`. The numbers are `CompilerOptionName::VulkanUseEntryPointName` and
/// `CompilerOptionValueKind::Int` in `slang.h`.
const keep_entry_point_names: CompilerOption = .{ .name = 52, .value = .{ .kind = 0, .int_0 = 1 } };

const Compiled = struct {
    code: slang.Blob,
    /// Every file the module read, the input first.
    sources: []const []const u8,
};

/// Compiles the entry points of `entries`, which may import `game` by its name.
fn compile(
    arena: std.mem.Allocator,
    session: slang.Session,
    game: ?Source,
    entries: Source,
    diagnostics: *slang.Diagnostics,
) !Compiled {
    const game_module = if (game) |source| try session.loadModuleFromSource(source.name, source.path, source.text, diagnostics) else null;
    defer if (game_module) |loaded| loaded.deinit();
    const module = try session.loadModuleFromSource(entries.name, entries.path, entries.text, diagnostics);
    defer module.deinit();

    const entry_point_count = module.definedEntryPointCount();
    if (entry_point_count == 0) return error.NoEntryPoints;
    const entry_points = try arena.alloc(slang.Component, entry_point_count);
    var loaded: usize = 0;
    defer for (entry_points[0..loaded]) |entry_point| entry_point.deinit();
    const components = try arena.alloc(*slang.IComponentType, entry_point_count + 1);
    components[0] = module.asComponent().raw;
    for (entry_points, components[1..], 0..) |*entry_point, *component, i| {
        entry_point.* = try module.definedEntryPoint(@intCast(i));
        loaded += 1;
        component.* = entry_point.raw;
    }

    const composite = try session.createComposite(components, diagnostics);
    defer composite.deinit();
    const linked = try composite.link(diagnostics);
    defer linked.deinit();

    const sources = try arena.alloc([]const u8, module.dependencyFileCount());
    for (sources, 0..) |*dependency, i| dependency.* = try arena.dupe(u8, module.dependencyFilePath(@intCast(i)));
    return .{ .code = try linked.getTargetCode(0, diagnostics), .sources = sources };
}

/// A Make rule `target: source...`, with spaces in paths escaped.
fn depFile(arena: std.mem.Allocator, target: []const u8, sources: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try writeEscaped(&out.writer, target);
    try out.writer.writeByte(':');
    for (sources) |source| {
        try out.writer.writeByte(' ');
        try writeEscaped(&out.writer, source);
    }
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn writeEscaped(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        if (byte == ' ') try writer.writeByte('\\');
        try writer.writeByte(byte);
    }
}

test "depFile escapes spaces and lists every source" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rule = try depFile(arena.allocator(), "out/tri.spv", &.{ "shaders/tri.slang", "my shaders/common.slang" });
    try std.testing.expectEqualStrings("out/tri.spv: shaders/tri.slang my\\ shaders/common.slang\n", rule);
}

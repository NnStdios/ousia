//! Ordered virtual filesystem with overlay semantics: later mounts
//! shadow earlier ones file-by-file, and a miss falls through to the
//! older mounts, so a mod mounted over the base game replaces only the
//! files it carries. Directory mounts read a real tree today
//! (`DirSource`); zip/pack mounts reuse the same `Source` interface
//! later, so callers never change. Writes go to the newest covering mount
//! that accepts them, such as the user data folder.

const std = @import("std");
const log = @import("log.zig");
const vfs_path = @import("vfs_path.zig");

pub const Vfs = @This();

pub const Error = error{
    InvalidMountPoint,
    OutOfMemory,
};

/// Failure modes of `write`. `WriteFailed` covers the file system and a
/// failing `Content`; the old file is kept either way.
pub const WriteError = error{
    InvalidPath,
    NotWritable,
    WriteFailed,
};

/// Produces a file's bytes for `write`. Returning an error abandons the
/// write and keeps the old file.
pub const Content = struct {
    ctx: *const anyopaque,
    write: *const fn (ctx: *const anyopaque, w: *std.Io.Writer) std.Io.Writer.Error!void,
    /// Make the file readable and writable by its owner only, for secrets.
    /// POSIX only; on Windows the file keeps the folder's permissions.
    owner_only: bool = false,
};

/// One mount's backend. `path` is the mount-relative remainder:
/// `/`-separated, normalised, never containing `..`.
pub const Source = struct {
    ctx: *anyopaque,
    /// Reads the whole file; null when missing or unreadable. The result
    /// is allocated with `allocator` and freed by the caller.
    read: *const fn (ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[]u8,
    /// Whether the path exists (file or directory).
    exists: *const fn (ctx: *anyopaque, path: []const u8) bool,
    /// Lists one directory's entry names; the caller frees each name and
    /// the slice. Null when the path is not a readable directory.
    list: *const fn (ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[][]u8,
    /// Writes the whole file to `out` with no size cap. Null when the source
    /// can only `read` whole files; callers then fall back on `read`.
    stream: ?*const fn (ctx: *anyopaque, path: []const u8, out: *std.Io.Writer) StreamError!void = null,
    /// Replaces the whole file with `content`, creating missing parent
    /// directories; null for a read-only source.
    write: ?*const fn (ctx: *anyopaque, path: []const u8, content: Content) error{WriteFailed}!void = null,
};

pub const StreamError = error{
    /// The file is missing or reading it failed.
    Unreadable,
    /// `out` failed.
    WriteFailed,
};

const Mount = struct {
    point: []const u8,
    source: Source,
};

const MountTable = struct {
    mounts: []const Mount,
};

/// A file `readWithExtension` found.
pub const FoundFile = struct {
    /// Allocated with the `allocator` passed in; freed by the caller.
    data: []u8,
    /// The entry of `extensions` that matched.
    extension: []const u8,
};

allocator: std.mem.Allocator,
arena: std.heap.ArenaAllocator,
/// Oldest mount first. `mount` swaps in a whole new table, and old tables stay
/// in the arena, so a worker thread's lookup never sees one change under it.
table: std.atomic.Value(*const MountTable),

const no_mounts: MountTable = .{ .mounts = &.{} };

/// Starts with no mounts; every lookup fails until something is mounted.
/// Reads and writes may run on any thread, even during a `mount`; `mount`
/// itself stays on one thread at a time.
pub fn init(allocator: std.mem.Allocator) Vfs {
    return .{
        .allocator = allocator,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .table = .init(&no_mounts),
    };
}

/// Frees the VFS and its mount table; sources outlive it (they are owned
/// by whoever provided them).
pub fn deinit(vfs: *Vfs) void {
    vfs.arena.deinit();
}

/// Mounts `source` at `point`, an absolute VFS path (normalised first, so
/// "/game/" is "/game"). Lookups consult mounts newest-first and fall
/// through on a miss, so mounting "/" again after "/game" shadows it only
/// where the newer mount has the file.
pub fn mount(vfs: *Vfs, point: []const u8, source: Source) Error!void {
    var buf: [vfs_path.max_path_len]u8 = undefined;
    const normalized = normalizePoint(point, &buf) orelse return error.InvalidMountPoint;
    const a = vfs.arena.allocator();
    const old = vfs.mounts();
    const new = try a.alloc(Mount, old.len + 1);
    @memcpy(new[0..old.len], old);
    new[old.len] = .{ .point = try a.dupe(u8, normalized), .source = source };
    const table = try a.create(MountTable);
    table.* = .{ .mounts = new };
    vfs.table.store(table, .release);
}

/// How many mounts there are, to give `unmountTo` later.
pub fn mountCount(vfs: *const Vfs) usize {
    return vfs.mounts().len;
}

/// Drops every mount but the oldest `count`, leaving their sources to their
/// owners; a lookup already running on another thread may still read them
/// until it returns. On one thread at a time, as for `mount`.
pub fn unmountTo(vfs: *Vfs, count: usize) error{OutOfMemory}!void {
    const table = try vfs.arena.allocator().create(MountTable);
    table.* = .{ .mounts = vfs.mounts()[0..count] };
    vfs.table.store(table, .release);
}

fn mounts(vfs: *const Vfs) []const Mount {
    return vfs.table.load(.acquire).mounts;
}

/// Reads the whole file at absolute `path`: the newest covering mount
/// that has it wins, older mounts catch the misses. Null when the path is
/// not absolute, escapes the root (`..`), is over-long, is not mounted,
/// or is unreadable - null covers all of those alike, so a broken newer
/// override (unreadable, over-size) silently serves the older mount's
/// copy; give `Source.read` a real error union when mods land. The caller
/// frees the result.
pub fn read(vfs: *Vfs, path: []const u8, allocator: std.mem.Allocator) ?[]u8 {
    var buf: [vfs_path.max_path_len]u8 = undefined;
    const normalized = normalizedAbsolute(path, &buf) orelse return null;
    const table = vfs.mounts();
    var i = table.len;
    while (i > 0) {
        i -= 1;
        const m = table[i];
        const rest = remainderUnder(m.point, normalized) orelse continue;
        if (m.source.read(m.source.ctx, rest, allocator)) |data| return data;
    }
    return null;
}

/// Reads the file at absolute `stem` plus the first of `extensions` it finds,
/// taking mounts first: a newer mount's file wins over an older mount's,
/// whatever their extensions, so an override may change format. Null as in `read`.
pub fn readWithExtension(vfs: *Vfs, stem: []const u8, extensions: []const []const u8, allocator: std.mem.Allocator) ?FoundFile {
    var buf: [vfs_path.max_path_len]u8 = undefined;
    const normalized = normalizedAbsolute(stem, &buf) orelse return null;
    const table = vfs.mounts();
    var i = table.len;
    while (i > 0) {
        i -= 1;
        const m = table[i];
        const rest = remainderUnder(m.point, normalized) orelse continue;
        for (extensions) |extension| {
            var name_buf: [vfs_path.max_path_len]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}{s}", .{ rest, extension }) catch continue;
            if (m.source.read(m.source.ctx, name, allocator)) |data| return .{ .data = data, .extension = extension };
        }
    }
    return null;
}

/// Whether `path` resolves to an existing file or directory in any
/// covering mount (including a mount point that holds content). Mount
/// points are not synthesised: with only `/game/sub` mounted,
/// `exists("/game")` is false.
pub fn exists(vfs: *Vfs, path: []const u8) bool {
    var buf: [vfs_path.max_path_len]u8 = undefined;
    const normalized = normalizedAbsolute(path, &buf) orelse return false;
    const table = vfs.mounts();
    var i = table.len;
    while (i > 0) {
        i -= 1;
        const m = table[i];
        const rest = remainderUnder(m.point, normalized) orelse continue;
        if (m.source.exists(m.source.ctx, rest)) return true;
    }
    return false;
}

/// Lists the directory at absolute `path`: the sorted, deduplicated union
/// of every covering mount that lists it (newest mounts shadow by name,
/// not by hiding the base). A file in one mount and a same-named
/// directory in another still merge to a single name - reconcile that
/// when pack mounts land. The caller frees each name and the slice. Null
/// when no covering mount lists the path.
pub fn list(vfs: *Vfs, path: []const u8, allocator: std.mem.Allocator) ?[][]u8 {
    var buf: [vfs_path.max_path_len]u8 = undefined;
    const normalized = normalizedAbsolute(path, &buf) orelse return null;

    var names: std.ArrayList([]u8) = .empty;
    var listed_any = false;
    var ok = true;
    const table = vfs.mounts();
    var i = table.len;
    while (i > 0) {
        i -= 1;
        const m = table[i];
        const rest = remainderUnder(m.point, normalized) orelse continue;
        const part = m.source.list(m.source.ctx, rest, allocator) orelse continue;
        listed_any = true;

        var j: usize = 0;
        while (j < part.len) : (j += 1) {
            const name = part[j];
            var duplicate = false;
            for (names.items) |kept| {
                if (std.mem.eql(u8, kept, name)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) {
                allocator.free(name);
                continue;
            }
            names.append(allocator, name) catch {
                allocator.free(name);
                j += 1;
                while (j < part.len) : (j += 1) allocator.free(part[j]);
                ok = false;
                break;
            };
        }
        allocator.free(part);
        if (!ok) break;
    }

    if (!ok or !listed_any) {
        DirSource.freeNames(allocator, names.items);
        names.deinit(allocator);
        return null;
    }
    std.mem.sort([]u8, names.items, {}, nameLessThan);
    return names.toOwnedSlice(allocator) catch {
        DirSource.freeNames(allocator, names.items);
        names.deinit(allocator);
        return null;
    };
}

/// Replaces the file at absolute `path` with `content` through the newest
/// covering mount that accepts writes; older writable mounts are not tried
/// when it fails. The file is swapped in whole, so a failed or interrupted
/// write never leaves part of one.
pub fn write(vfs: *Vfs, path: []const u8, content: Content) WriteError!void {
    var buf: [vfs_path.max_path_len]u8 = undefined;
    const normalized = normalizedAbsolute(path, &buf) orelse return error.InvalidPath;
    const table = vfs.mounts();
    var i = table.len;
    while (i > 0) {
        i -= 1;
        const m = table[i];
        const rest = remainderUnder(m.point, normalized) orelse continue;
        const writeFn = m.source.write orelse continue;
        if (rest.len == 0) return error.InvalidPath;
        return writeFn(m.source.ctx, rest, content);
    }
    return error.NotWritable;
}

fn nameLessThan(_: void, a: []u8, b: []u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn normalizedAbsolute(path: []const u8, buf: *[vfs_path.max_path_len]u8) ?[]const u8 {
    const normalized = vfs_path.normalize(path, buf) orelse return null;
    if (normalized.len == 0 or normalized[0] != '/') return null;
    return normalized;
}

/// The part of `path` under `point`, or null when the point does not
/// cover the path; component-wise, so "/game" does not cover "/game2".
fn remainderUnder(point: []const u8, path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, point, "/")) return path[1..];
    if (std.mem.eql(u8, path, point)) return "";
    if (path.len > point.len + 1 and std.mem.startsWith(u8, path, point) and path[point.len] == '/') {
        return path[point.len + 1 ..];
    }
    return null;
}

fn normalizePoint(point: []const u8, buf: []u8) ?[]const u8 {
    if (point.len == 0 or point[0] != '/') return null;
    const normalized = vfs_path.normalize(point, buf) orelse return null;
    if (normalized.len == 0 or normalized[0] != '/') return null;
    return normalized;
}

/// Mount backend reading one real directory tree. The handle must be
/// opened with `.{ .iterate = true }` - `std.Io.Dir.cwd()` cannot iterate,
/// so open it via `openDir(io, ".", .{ .iterate = true })` first. Follows
/// symlinks by default, so a link inside the tree can reach outside it:
/// fine for local content, revisit before serving downloaded mods.
pub const DirSource = struct {
    io: std.Io,
    dir: std.Io.Dir,
    /// Reads larger than this report as unreadable.
    max_read_bytes: usize = 1 << 20,
    /// Whether `Vfs.write` may change files here; keep the game tree read-only.
    writable: bool = false,

    pub fn source(self: *DirSource) Source {
        return .{
            .ctx = self,
            .read = DirSource.read,
            .exists = DirSource.exists,
            .list = DirSource.list,
            .stream = DirSource.stream,
            .write = if (self.writable) DirSource.write else null,
        };
    }

    /// Writes to a temporary file in the target's folder and renames it over
    /// the target, so the old file stays until the new one is complete.
    fn write(ctx: *anyopaque, path: []const u8, content: Content) error{WriteFailed}!void {
        const self: *DirSource = @ptrCast(@alignCast(ctx));
        const permissions: std.Io.File.Permissions = if (content.owner_only) ownerOnly() else .default_file;
        var file = self.dir.createFileAtomic(self.io, path, .{ .permissions = permissions, .make_path = true, .replace = true }) catch |err| {
            log.warn(.core, "cannot create {s}: {t}", .{ path, err });
            return error.WriteFailed;
        };
        defer file.deinit(self.io);
        var buffer: [4096]u8 = undefined;
        var writer = file.file.writer(self.io, &buffer);
        content.write(content.ctx, &writer.interface) catch {
            if (writer.err) |err| log.warn(.core, "cannot write {s}: {t}", .{ path, err });
            return error.WriteFailed;
        };
        writer.interface.flush() catch {
            if (writer.err) |err| log.warn(.core, "cannot write {s}: {t}", .{ path, err });
            return error.WriteFailed;
        };
        file.replace(self.io) catch |err| {
            log.warn(.core, "cannot replace {s}: {t}", .{ path, err });
            return error.WriteFailed;
        };
    }

    fn ownerOnly() std.Io.File.Permissions {
        const Permissions = std.Io.File.Permissions;
        return if (@hasDecl(Permissions, "fromMode")) .fromMode(0o600) else .default_file;
    }

    fn read(ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[]u8 {
        const self: *DirSource = @ptrCast(@alignCast(ctx));
        return self.dir.readFileAlloc(self.io, path, allocator, .limited(self.max_read_bytes)) catch null;
    }

    fn stream(ctx: *anyopaque, path: []const u8, out: *std.Io.Writer) StreamError!void {
        const self: *DirSource = @ptrCast(@alignCast(ctx));
        const file = self.dir.openFile(self.io, path, .{}) catch return error.Unreadable;
        defer file.close(self.io);
        var buffer: [16 * 1024]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        _ = reader.interface.streamRemaining(out) catch |err| return switch (err) {
            error.ReadFailed => error.Unreadable,
            error.WriteFailed => error.WriteFailed,
        };
    }

    fn exists(ctx: *anyopaque, path: []const u8) bool {
        const self: *DirSource = @ptrCast(@alignCast(ctx));
        if (path.len == 0) return true;
        _ = self.dir.statFile(self.io, path, .{}) catch return false;
        return true;
    }

    fn list(ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[][]u8 {
        const self: *DirSource = @ptrCast(@alignCast(ctx));
        // An empty path means the mount point itself; openDir rejects "".
        var dir: std.Io.Dir = undefined;
        var opened = false;
        if (path.len == 0) {
            dir = self.dir;
        } else {
            dir = self.dir.openDir(self.io, path, .{ .iterate = true }) catch return null;
            opened = true;
        }
        defer if (opened) dir.close(self.io);

        var names: std.ArrayList([]u8) = .empty;
        var it = dir.iterate();
        while (true) {
            const entry = it.next(self.io) catch {
                DirSource.freeNames(allocator, names.items);
                names.deinit(allocator);
                return null;
            } orelse break;
            const name = allocator.dupe(u8, entry.name) catch {
                freeNames(allocator, names.items);
                names.deinit(allocator);
                return null;
            };
            names.append(allocator, name) catch {
                allocator.free(name);
                freeNames(allocator, names.items);
                names.deinit(allocator);
                return null;
            };
        }
        return names.toOwnedSlice(allocator) catch {
            freeNames(allocator, names.items);
            names.deinit(allocator);
            return null;
        };
    }

    fn freeNames(allocator: std.mem.Allocator, names: []const []u8) void {
        for (names) |name| allocator.free(name);
    }
};

/// In-memory `Source` for tests and, later, for pack files to be tested
/// against: exact paths hold files, prefixes hold directories.
const FakeSource = struct {
    const File = struct { path: []const u8, data: []const u8 };

    files: []const File,

    fn source(self: *FakeSource) Source {
        return .{ .ctx = self, .read = FakeSource.read, .exists = FakeSource.exists, .list = FakeSource.list };
    }

    fn read(ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[]u8 {
        const self: *FakeSource = @ptrCast(@alignCast(ctx));
        for (self.files) |f| {
            if (std.mem.eql(u8, f.path, path)) return allocator.dupe(u8, f.data) catch null;
        }
        return null;
    }

    fn exists(ctx: *anyopaque, path: []const u8) bool {
        const self: *FakeSource = @ptrCast(@alignCast(ctx));
        if (path.len == 0) return true;
        for (self.files) |f| {
            if (std.mem.eql(u8, f.path, path)) return true;
            if (f.path.len > path.len and std.mem.startsWith(u8, f.path, path) and f.path[path.len] == '/') return true;
        }
        return false;
    }

    fn list(ctx: *anyopaque, path: []const u8, allocator: std.mem.Allocator) ?[][]u8 {
        const self: *FakeSource = @ptrCast(@alignCast(ctx));
        var names: std.ArrayList([]u8) = .empty;
        var found_any = false;
        for (self.files) |f| {
            if (!covers(path, f.path)) continue;
            found_any = true;
            const rest = if (path.len == 0) f.path else f.path[path.len + 1 ..];
            const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            const name = rest[0..end];
            var duplicate = false;
            for (names.items) |existing| {
                if (std.mem.eql(u8, existing, name)) duplicate = true;
            }
            if (duplicate) continue;
            const owned = allocator.dupe(u8, name) catch {
                DirSource.freeNames(allocator, names.items);
                names.deinit(allocator);
                return null;
            };
            names.append(allocator, owned) catch {
                allocator.free(owned);
                DirSource.freeNames(allocator, names.items);
                names.deinit(allocator);
                return null;
            };
        }
        if (!found_any) return null;
        return names.toOwnedSlice(allocator) catch {
            DirSource.freeNames(allocator, names.items);
            names.deinit(allocator);
            return null;
        };
    }

    fn covers(dir: []const u8, file_path: []const u8) bool {
        if (dir.len == 0) return true;
        return file_path.len > dir.len and std.mem.startsWith(u8, file_path, dir) and file_path[dir.len] == '/';
    }
};

fn freeListing(allocator: std.mem.Allocator, listing: [][]u8) void {
    for (listing) |name| allocator.free(name);
    allocator.free(listing);
}

test "Vfs reads through the newest covering mount" {
    var a_files = [_]FakeSource.File{.{ .path = "x.cfg", .data = "old" }};
    var b_files = [_]FakeSource.File{.{ .path = "x.cfg", .data = "new" }};
    var a = FakeSource{ .files = &a_files };
    var b = FakeSource{ .files = &b_files };

    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", a.source());

    const old = vfs.read("/x.cfg", std.testing.allocator);
    defer std.testing.allocator.free(old.?);
    try std.testing.expectEqualStrings("old", old.?);

    try vfs.mount("/", b.source());
    const new = vfs.read("/x.cfg", std.testing.allocator);
    defer std.testing.allocator.free(new.?);
    try std.testing.expectEqualStrings("new", new.?);
}

test "Vfs newer root mount shadows an older deeper point where it has the file" {
    var root_files = [_]FakeSource.File{
        .{ .path = "x.cfg", .data = "root" },
        .{ .path = "game/x.cfg", .data = "root-game" },
    };
    var game_files = [_]FakeSource.File{.{ .path = "x.cfg", .data = "game" }};
    var root = FakeSource{ .files = &root_files };
    var game = FakeSource{ .files = &game_files };

    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/game", game.source());
    try vfs.mount("/", root.source());

    const through_game = vfs.read("/game/x.cfg", std.testing.allocator);
    defer std.testing.allocator.free(through_game.?);
    try std.testing.expectEqualStrings("root-game", through_game.?);

    const other = vfs.read("/x.cfg", std.testing.allocator);
    defer std.testing.allocator.free(other.?);
    try std.testing.expectEqualStrings("root", other.?);
}

test "Vfs rejects escaping, non-absolute, unknown, and over-long paths" {
    var files = [_]FakeSource.File{.{ .path = "a.cfg", .data = "a" }};
    var source = FakeSource{ .files = &files };

    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", source.source());

    try std.testing.expect(vfs.read("/../x.cfg", std.testing.allocator) == null);
    try std.testing.expect(vfs.read("/a/../..", std.testing.allocator) == null);
    try std.testing.expect(vfs.read("a.cfg", std.testing.allocator) == null);
    try std.testing.expect(vfs.read("/missing.cfg", std.testing.allocator) == null);
    try std.testing.expect(!vfs.exists("/missing.cfg"));
    try std.testing.expect(vfs.exists("/a.cfg"));
    try std.testing.expect(vfs.exists("/"));

    const long = try std.testing.allocator.alloc(u8, vfs_path.max_path_len + 1);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    try std.testing.expect(vfs.read(long, std.testing.allocator) == null);
    try std.testing.expect(!vfs.exists(long));
    try std.testing.expect(vfs.list(long, std.testing.allocator) == null);
}

test "Vfs.readWithExtension lets a newer mount win whatever its extension" {
    var older_tmp = std.testing.tmpDir(.{});
    defer older_tmp.cleanup();
    var newer_tmp = std.testing.tmpDir(.{});
    defer newer_tmp.cleanup();
    const io = std.testing.io;
    try older_tmp.dir.writeFile(io, .{ .sub_path = "shot.flac", .data = "older" });
    try newer_tmp.dir.writeFile(io, .{ .sub_path = "shot.opus", .data = "newer" });
    var older: DirSource = .{ .io = io, .dir = older_tmp.dir };
    var newer: DirSource = .{ .io = io, .dir = newer_tmp.dir };
    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", older.source());
    try vfs.mount("/", newer.source());

    const extensions = [_][]const u8{ ".flac", ".opus" };
    const found = vfs.readWithExtension("/shot", &extensions, std.testing.allocator) orelse return error.TestExpectedFile;
    defer std.testing.allocator.free(found.data);
    try std.testing.expectEqualStrings("newer", found.data);
    try std.testing.expectEqualStrings(".opus", found.extension);
    try std.testing.expect(vfs.readWithExtension("/missing", &extensions, std.testing.allocator) == null);
}

test "Vfs falls through to older mounts on a miss" {
    var base_files = [_]FakeSource.File{
        .{ .path = "base.cfg", .data = "base" },
        .{ .path = "shared.cfg", .data = "from base" },
    };
    var mod_files = [_]FakeSource.File{
        .{ .path = "mod.cfg", .data = "mod" },
        .{ .path = "shared.cfg", .data = "from mod" },
    };
    var base = FakeSource{ .files = &base_files };
    var mod = FakeSource{ .files = &mod_files };

    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", base.source());
    try vfs.mount("/", mod.source());

    const shared = vfs.read("/shared.cfg", std.testing.allocator);
    defer std.testing.allocator.free(shared.?);
    try std.testing.expectEqualStrings("from mod", shared.?);

    const base_file = vfs.read("/base.cfg", std.testing.allocator);
    defer std.testing.allocator.free(base_file.?);
    try std.testing.expectEqualStrings("base", base_file.?);

    const mod_file = vfs.read("/mod.cfg", std.testing.allocator);
    defer std.testing.allocator.free(mod_file.?);
    try std.testing.expectEqualStrings("mod", mod_file.?);

    const listing = vfs.list("/", std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer freeListing(std.testing.allocator, listing);
    try std.testing.expectEqual(@as(usize, 3), listing.len);
    try std.testing.expectEqualStrings("base.cfg", listing[0]);
    try std.testing.expectEqualStrings("mod.cfg", listing[1]);
    try std.testing.expectEqualStrings("shared.cfg", listing[2]);
}

test "Vfs strips a lone non-root mount point component-wise" {
    var files = [_]FakeSource.File{.{ .path = "x.cfg", .data = "game" }};
    var game = FakeSource{ .files = &files };

    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/game", game.source());

    const hit = vfs.read("/game/x.cfg", std.testing.allocator);
    defer std.testing.allocator.free(hit.?);
    try std.testing.expectEqualStrings("game", hit.?);

    try std.testing.expect(vfs.read("/game2/x.cfg", std.testing.allocator) == null);
    try std.testing.expect(vfs.read("/x.cfg", std.testing.allocator) == null);
    try std.testing.expect(vfs.exists("/game"));
}

test "Vfs lists one directory level, sorted and deduplicated" {
    var files = [_]FakeSource.File{
        .{ .path = "a/one.cfg", .data = "" },
        .{ .path = "a/two.cfg", .data = "" },
        .{ .path = "a/sub/three.cfg", .data = "" },
        .{ .path = "b/four.cfg", .data = "" },
    };
    var source = FakeSource{ .files = &files };

    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", source.source());

    const listing = vfs.list("/a", std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer freeListing(std.testing.allocator, listing);
    try std.testing.expectEqual(@as(usize, 3), listing.len);
    try std.testing.expectEqualStrings("one.cfg", listing[0]);
    try std.testing.expectEqualStrings("sub", listing[1]);
    try std.testing.expectEqualStrings("two.cfg", listing[2]);

    try std.testing.expect(vfs.list("/missing", std.testing.allocator) == null);
}

test "Vfs.unmountTo uncovers what the dropped mounts shadowed, and later mounts stack again" {
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const io = std.testing.io;
    try dir.dir.createDirPath(io, "base");
    try dir.dir.createDirPath(io, "mod");
    try dir.dir.writeFile(io, .{ .sub_path = "base/a.txt", .data = "base" });
    try dir.dir.writeFile(io, .{ .sub_path = "mod/a.txt", .data = "mod" });
    try dir.dir.writeFile(io, .{ .sub_path = "mod/b.txt", .data = "mod" });
    var base_source = DirSource{ .io = io, .dir = try dir.dir.openDir(io, "base", .{}) };
    defer base_source.dir.close(io);
    var mod_source = DirSource{ .io = io, .dir = try dir.dir.openDir(io, "mod", .{}) };
    defer mod_source.dir.close(io);
    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", base_source.source());
    const base_mounts = vfs.mountCount();

    for (0..2) |_| {
        try vfs.mount("/", mod_source.source());
        const shadowed = vfs.read("/a.txt", std.testing.allocator).?;
        defer std.testing.allocator.free(shadowed);
        try std.testing.expectEqualStrings("mod", shadowed);

        try vfs.unmountTo(base_mounts);
        const uncovered = vfs.read("/a.txt", std.testing.allocator).?;
        defer std.testing.allocator.free(uncovered);
        try std.testing.expectEqualStrings("base", uncovered);
        try std.testing.expect(!vfs.exists("/b.txt"));
    }
}

test "Vfs rejects invalid mount points" {
    var files = [_]FakeSource.File{.{ .path = "a", .data = "" }};
    var source = FakeSource{ .files = &files };

    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try std.testing.expectError(error.InvalidMountPoint, vfs.mount("game", source.source()));
    try std.testing.expectError(error.InvalidMountPoint, vfs.mount("/../x", source.source()));

    const long = try std.testing.allocator.alloc(u8, vfs_path.max_path_len + 1);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    try std.testing.expectError(error.InvalidMountPoint, vfs.mount(long, source.source()));
}

test "Vfs DirSource reads, stats, and lists a real tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.cfg", .data = "real" });
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/b.cfg", .data = "b" });

    var source = DirSource{ .io = io, .dir = tmp.dir };
    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", source.source());

    const real = vfs.read("/a.cfg", std.testing.allocator);
    defer std.testing.allocator.free(real.?);
    try std.testing.expectEqualStrings("real", real.?);

    try std.testing.expect(vfs.exists("/a.cfg"));
    try std.testing.expect(vfs.exists("/sub"));
    try std.testing.expect(!vfs.exists("/missing.cfg"));

    const listing = vfs.list("/", std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer freeListing(std.testing.allocator, listing);
    try std.testing.expectEqual(@as(usize, 2), listing.len);
    try std.testing.expectEqualStrings("a.cfg", listing[0]);
    try std.testing.expectEqualStrings("sub", listing[1]);
}

/// `Content` from a fixed string, or one that fails after writing part of it.
const TestContent = struct {
    text: []const u8,
    fail: bool = false,

    fn content(self: *const TestContent) Content {
        return .{ .ctx = self, .write = TestContent.write };
    }

    fn write(ctx: *const anyopaque, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *const TestContent = @ptrCast(@alignCast(ctx));
        try w.writeAll(self.text);
        if (self.fail) return error.WriteFailed;
    }
};

test "Vfs writes through the newest writable mount, creating folders, and reads it back" {
    const io = std.testing.io;
    var game_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer game_tmp.cleanup();
    var user_tmp = std.testing.tmpDir(.{ .iterate = true });
    defer user_tmp.cleanup();

    var game = DirSource{ .io = io, .dir = game_tmp.dir };
    var user = DirSource{ .io = io, .dir = user_tmp.dir, .writable = true };
    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", game.source());
    try vfs.mount("/user", user.source());

    const first: TestContent = .{ .text = "first" };
    try vfs.write("/user/sub/config.cfg", first.content());
    const second: TestContent = .{ .text = "second" };
    try vfs.write("/user/sub/config.cfg", second.content());

    const data = vfs.read("/user/sub/config.cfg", std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("second", data);
}

test "an owner-only write leaves a file only its owner can read, even over a readable one" {
    const Permissions = std.Io.File.Permissions;
    if (!@hasDecl(Permissions, "fromMode")) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var user = DirSource{ .io = io, .dir = tmp.dir, .writable = true };
    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", user.source());

    const text: TestContent = .{ .text = "secret" };
    try vfs.write("/key", text.content());
    var private = text.content();
    private.owner_only = true;
    try vfs.write("/key", private);
    const stat = try tmp.dir.statFile(io, "key", .{});
    try std.testing.expectEqual(0, stat.permissions.toMode() & 0o077);
}

test "Vfs refuses writes to read-only mounts, mount points, and bad paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var game = DirSource{ .io = io, .dir = tmp.dir };
    var user = DirSource{ .io = io, .dir = tmp.dir, .writable = true };
    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/", game.source());
    try vfs.mount("/user", user.source());

    const text: TestContent = .{ .text = "x" };
    try std.testing.expectError(error.NotWritable, vfs.write("/a.cfg", text.content()));
    try std.testing.expectError(error.InvalidPath, vfs.write("/user", text.content()));
    try std.testing.expectError(error.InvalidPath, vfs.write("user/a.cfg", text.content()));
    try std.testing.expectError(error.InvalidPath, vfs.write("/user/../../a.cfg", text.content()));
    try std.testing.expect(!vfs.exists("/a.cfg"));
}

test "Vfs keeps the old file and leaves no temporary file when a write fails partway" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "config.cfg", .data = "old" });
    var user = DirSource{ .io = io, .dir = tmp.dir, .writable = true };
    var vfs = Vfs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.mount("/user", user.source());

    const broken: TestContent = .{ .text = "half of the new file", .fail = true };
    try std.testing.expectError(error.WriteFailed, vfs.write("/user/config.cfg", broken.content()));

    const data = vfs.read("/user/config.cfg", std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("old", data);
    const listing = vfs.list("/user", std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer freeListing(std.testing.allocator, listing);
    try std.testing.expectEqual(@as(usize, 1), listing.len);
}

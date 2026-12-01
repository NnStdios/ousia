//! The driver's cache of compiled pipelines, kept on disk between launches
//! so pipelines build in a fraction of the time after the first run.
//!
//! File layout (version 1, little-endian): magic "OUPC", format version
//! (u32), data size (u64), CRC-32 of the data (u32), then the driver's
//! cache data, which starts with Vulkan's own header naming the GPU.

const std = @import("std");
const core = @import("core");
const vk = @import("vulkan");
const Device = @import("Device.zig");

const log = core.log;

/// Owns the `VkPipelineCache`; save with `save` and free with `deinit`
/// before the device. Main thread only.
pub const PipelineCache = @This();

/// Creation failures; the reason is logged before returning.
pub const Error = error{PipelineCacheCreateFailed};

/// The cache file's name inside the user data folder.
pub const file_name = "pipeline_cache.bin";

/// Bump when the file layout changes; older files are then discarded.
pub const file_version: u32 = 1;

/// The GPU and driver build a cache belongs to; caches from any other
/// GPU or driver version are discarded rather than handed to the driver.
pub const Identity = struct {
    vendor_id: u32,
    device_id: u32,
    pipeline_cache_uuid: [vk.UUID_SIZE]u8,

    /// The identity of the GPU described by `properties`.
    pub fn of(properties: vk.PhysicalDeviceProperties) Identity {
        return .{
            .vendor_id = properties.vendor_id,
            .device_id = properties.device_id,
            .pipeline_cache_uuid = properties.pipeline_cache_uuid,
        };
    }
};

/// Why a cache file was not used.
pub const Rejection = error{ TooShort, NotACacheFile, OldFormat, Truncated, Corrupt, OtherGpuOrDriver };

/// Bytes before the driver's data in our file.
pub const header_size = 20;

const magic = "OUPC";
/// Larger files are treated as damaged rather than read.
const max_file_bytes = 256 * 1024 * 1024;
/// Vulkan's `VkPipelineCacheHeaderVersionOne`: size, version, vendor, device, UUID.
const vulkan_header_size = 16 + vk.UUID_SIZE;

handle: vk.PipelineCache,
/// CRC of the data loaded at startup, so an unchanged cache is not rewritten.
loaded_crc: ?u32,

/// Creates the cache, filled from `dir`'s cache file when that file is
/// intact and was written for this GPU and driver. Without `dir`, the
/// cache starts empty. `gpa` is used only while reading.
pub fn init(gpa: std.mem.Allocator, io: std.Io, device: *const Device, identity: Identity, dir: ?std.Io.Dir) Error!PipelineCache {
    const file = if (dir) |d| readFile(gpa, io, d) else null;
    defer if (file) |bytes| gpa.free(bytes);
    const data: ?[]const u8 = if (file) |bytes| decode(bytes, identity) catch |reason| blk: {
        log.info(.render, "discarding the pipeline cache ({s})", .{describe(reason)});
        break :blk null;
    } else null;

    const handle = device.api().createPipelineCache(&.{
        .initial_data_size = if (data) |d| d.len else 0,
        .p_initial_data = if (data) |d| d.ptr else null,
    }, null) catch |err| {
        log.err(.render, "vkCreatePipelineCache failed: {t}", .{err});
        return error.PipelineCacheCreateFailed;
    };
    if (data) |d| log.info(.render, "pipeline cache loaded ({d} KiB)", .{d.len / 1024});
    return .{ .handle = handle, .loaded_crc = if (data) |d| std.hash.Crc32.hash(d) else null };
}

/// Destroys the cache; save it first to keep its contents.
pub fn deinit(cache: *PipelineCache, device: *const Device) void {
    device.api().destroyPipelineCache(cache.handle, null);
}

/// Writes the cache to `dir` when it changed since loading. Failures are
/// logged and otherwise ignored: the next launch just builds from scratch.
pub fn save(cache: *const PipelineCache, gpa: std.mem.Allocator, io: std.Io, device: *const Device, dir: std.Io.Dir) void {
    const data = device.api().getPipelineCacheDataAlloc(cache.handle, gpa) catch |err| {
        log.warn(.render, "reading the pipeline cache from the driver failed: {t}", .{err});
        return;
    };
    defer gpa.free(data);
    if (cache.loaded_crc == std.hash.Crc32.hash(data)) {
        log.debug(.render, "pipeline cache unchanged, not saved", .{});
        return;
    }
    writeFile(io, dir, data) catch |err| {
        log.warn(.render, "saving the pipeline cache failed: {t}", .{err});
        return;
    };
    log.info(.render, "pipeline cache saved ({d} KiB)", .{data.len / 1024});
}

/// Our file header for `data`.
pub fn encodeHeader(data: []const u8) [header_size]u8 {
    var header: [header_size]u8 = undefined;
    header[0..4].* = magic.*;
    std.mem.writeInt(u32, header[4..8], file_version, .little);
    std.mem.writeInt(u64, header[8..16], data.len, .little);
    std.mem.writeInt(u32, header[16..20], std.hash.Crc32.hash(data), .little);
    return header;
}

/// The driver data inside `file` (a slice of it), if the file is intact
/// and its data was written by the GPU and driver in `identity`.
pub fn decode(file: []const u8, identity: Identity) Rejection![]const u8 {
    if (file.len < header_size) return error.TooShort;
    if (!std.mem.eql(u8, file[0..4], magic)) return error.NotACacheFile;
    if (std.mem.readInt(u32, file[4..8], .little) != file_version) return error.OldFormat;
    const data = file[header_size..];
    if (std.mem.readInt(u64, file[8..16], .little) != data.len) return error.Truncated;
    if (std.mem.readInt(u32, file[16..20], .little) != std.hash.Crc32.hash(data)) return error.Corrupt;
    if (!madeBy(data, identity)) return error.OtherGpuOrDriver;
    return data;
}

/// A short reason for the log.
pub fn describe(reason: Rejection) []const u8 {
    return switch (reason) {
        error.TooShort, error.Truncated => "file is cut short",
        error.NotACacheFile => "not a pipeline cache file",
        error.OldFormat => "written by an older version",
        error.Corrupt => "file is damaged",
        error.OtherGpuOrDriver => "made by another GPU or driver version",
    };
}

/// Checks Vulkan's header at the start of the driver data. The data is in
/// the driver's byte order, which is this machine's.
fn madeBy(data: []const u8, identity: Identity) bool {
    if (data.len < vulkan_header_size) return false;
    const header_version_one = 1;
    return std.mem.readInt(u32, data[0..4], .native) >= vulkan_header_size and
        std.mem.readInt(u32, data[4..8], .native) == header_version_one and
        std.mem.readInt(u32, data[8..12], .native) == identity.vendor_id and
        std.mem.readInt(u32, data[12..16], .native) == identity.device_id and
        std.mem.eql(u8, data[16..vulkan_header_size], &identity.pipeline_cache_uuid);
}

fn readFile(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) ?[]u8 {
    return dir.readFileAlloc(io, file_name, gpa, .limited(max_file_bytes)) catch |err| {
        switch (err) {
            error.FileNotFound => log.info(.render, "no pipeline cache yet; pipelines build from scratch", .{}),
            else => log.warn(.render, "reading the pipeline cache failed: {t}", .{err}),
        }
        return null;
    };
}

/// Replaces the file atomically, so a crash mid-write never leaves half a file.
fn writeFile(io: std.Io, dir: std.Io.Dir, data: []const u8) !void {
    var file = try dir.createFileAtomic(io, file_name, .{ .replace = true });
    defer file.deinit(io);
    const header = encodeHeader(data);
    try file.file.writeStreamingAll(io, &header);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

const test_identity: Identity = .{ .vendor_id = 0x10de, .device_id = 0x2504, .pipeline_cache_uuid = @splat(7) };

fn testDriverData(buf: []u8, identity: Identity) []u8 {
    std.mem.writeInt(u32, buf[0..4], vulkan_header_size, .native);
    std.mem.writeInt(u32, buf[4..8], 1, .native);
    std.mem.writeInt(u32, buf[8..12], identity.vendor_id, .native);
    std.mem.writeInt(u32, buf[12..16], identity.device_id, .native);
    buf[16..vulkan_header_size].* = identity.pipeline_cache_uuid;
    for (buf[vulkan_header_size..], 0..) |*byte, i| byte.* = @truncate(i);
    return buf;
}

fn testFile(buf: []u8, data: []const u8) []u8 {
    buf[0..header_size].* = encodeHeader(data);
    @memcpy(buf[header_size..][0..data.len], data);
    return buf[0 .. header_size + data.len];
}

test "decode returns the driver data of a file it encoded" {
    var data_buf: [64]u8 = undefined;
    const data = testDriverData(&data_buf, test_identity);
    var file_buf: [128]u8 = undefined;
    const file = testFile(&file_buf, data);
    try std.testing.expectEqualSlices(u8, data, try decode(file, test_identity));
}

test "decode rejects damaged, foreign, and old files" {
    var data_buf: [64]u8 = undefined;
    const data = testDriverData(&data_buf, test_identity);
    var file_buf: [128]u8 = undefined;
    const file = testFile(&file_buf, data);

    try std.testing.expectError(error.TooShort, decode(file[0 .. header_size - 1], test_identity));
    try std.testing.expectError(error.Truncated, decode(file[0 .. file.len - 1], test_identity));

    var other_gpu = test_identity;
    other_gpu.pipeline_cache_uuid[15] +%= 1;
    try std.testing.expectError(error.OtherGpuOrDriver, decode(file, other_gpu));
    other_gpu = test_identity;
    other_gpu.device_id += 1;
    try std.testing.expectError(error.OtherGpuOrDriver, decode(file, other_gpu));

    file[file.len - 1] +%= 1;
    try std.testing.expectError(error.Corrupt, decode(file, test_identity));
    file[file.len - 1] -%= 1;
    std.mem.writeInt(u32, file[4..8], file_version - 1, .little);
    try std.testing.expectError(error.OldFormat, decode(file, test_identity));
    file[0] = 'X';
    try std.testing.expectError(error.NotACacheFile, decode(file, test_identity));
}

test "decode rejects driver data too short for Vulkan's header" {
    var file_buf: [header_size + 8]u8 = undefined;
    const file = testFile(&file_buf, &(@as([8]u8, @splat(0))));
    try std.testing.expectError(error.OtherGpuOrDriver, decode(file, test_identity));
}

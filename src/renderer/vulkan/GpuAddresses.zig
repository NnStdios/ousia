//! Which buffer lies at a device address, to say what a shader read when the
//! GPU stops at one.

const std = @import("std");
const vk = @import("vulkan");

/// Free with `deinit`. Main thread only.
pub const GpuAddresses = @This();

/// How many freed buffers are still known.
const freed_max = 64;

const Buffer = struct {
    /// Lives as long as the program.
    name: []const u8,
    address: vk.DeviceAddress,
    size: u64,
};

live: std.ArrayList(Buffer) = .empty,
/// The last ones, in no order.
freed: [freed_max]?Buffer = @splat(null),
freed_count: usize = 0,

/// What is known of an address; `print` it with `{f}`.
pub const Place = struct {
    buffer: ?Buffer,
    is_freed: bool,
    /// From the start of `buffer`.
    offset: u64,

    pub fn format(place: Place, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const buffer = place.buffer orelse return writer.writeAll("below every known buffer");
        const past = place.offset >= buffer.size;
        try writer.print("{s} the {s}{s} buffer (0x{x}, {d} bytes)", .{ if (past) "past the end of" else "in", if (place.is_freed) "freed " else "", buffer.name, buffer.address, buffer.size });
        try writer.print(", {d} bytes from its start", .{place.offset});
    }
};

pub fn deinit(addresses: *GpuAddresses, gpa: std.mem.Allocator) void {
    addresses.live.deinit(gpa);
}

/// Notes a new buffer. `name` must live as long as the program.
pub fn add(addresses: *GpuAddresses, gpa: std.mem.Allocator, name: []const u8, address: vk.DeviceAddress, size: u64) std.mem.Allocator.Error!void {
    try addresses.live.append(gpa, .{ .name = name, .address = address, .size = size });
}

/// Notes that the buffer at `address` is freed.
pub fn remove(addresses: *GpuAddresses, address: vk.DeviceAddress) void {
    for (addresses.live.items, 0..) |buffer, i| {
        if (buffer.address != address) continue;
        addresses.freed[addresses.freed_count % freed_max] = buffer;
        addresses.freed_count += 1;
        _ = addresses.live.swapRemove(i);
        return;
    }
}

/// The buffer `address` is in: one there is, else a freed one, else the nearest that starts before it.
pub fn find(addresses: *const GpuAddresses, address: vk.DeviceAddress) Place {
    var nearest: Place = .{ .buffer = null, .is_freed = false, .offset = 0 };
    for (addresses.live.items) |buffer| {
        if (buffer.address > address) continue;
        const offset = address - buffer.address;
        if (offset < buffer.size) return .{ .buffer = buffer, .is_freed = false, .offset = offset };
        if (nearest.buffer == null or offset < nearest.offset) nearest = .{ .buffer = buffer, .is_freed = false, .offset = offset };
    }
    for (addresses.freed) |maybe| {
        const buffer = maybe orelse continue;
        if (address >= buffer.address and address - buffer.address < buffer.size)
            return .{ .buffer = buffer, .is_freed = true, .offset = address - buffer.address };
    }
    return nearest;
}

test "an address is found in what there is, then in what was freed, then past the nearest" {
    const testing = std.testing;
    var addresses: GpuAddresses = .{};
    defer addresses.deinit(testing.allocator);
    try testing.expectEqual(null, addresses.find(50).buffer);
    try addresses.add(testing.allocator, "low", 100, 50);
    try addresses.add(testing.allocator, "high", 200, 50);
    try testing.expectEqualStrings("low", addresses.find(149).buffer.?.name);
    try testing.expectEqual(50, addresses.find(150).offset);
    addresses.remove(200);
    try testing.expect(addresses.find(210).is_freed);
    try testing.expectEqualStrings("high", addresses.find(210).buffer.?.name);
    // Taken by a new one since.
    try addresses.add(testing.allocator, "new", 200, 20);
    try testing.expectEqualStrings("new", addresses.find(210).buffer.?.name);
    try testing.expectEqualStrings("high", addresses.find(230).buffer.?.name);
    try testing.expectEqualStrings("new", addresses.find(400).buffer.?.name);
}

//! The cvars that tune connections, and the params structs read from them.
//! `registerShared` is for both sides, `registerClient` and `registerServer`
//! for one each. Read the params again whenever they may have changed: a
//! connection keeps the params it was created with.

const std = @import("std");
const core = @import("core");
const Cvar = core.Cvar;
const CvarRegistry = core.CvarRegistry;
const Connection = @import("Connection.zig");
const ClientConnection = @import("ClientConnection.zig");
const Listener = @import("Listener.zig");
const LossyTransport = @import("LossyTransport.zig");
const ReliableQueue = @import("ReliableQueue.zig");
const Duration = std.Io.Duration;

/// Error from reading params: `UnknownName` when their cvars are not registered.
pub const ReadError = error{UnknownName};

/// Connection and fake-network cvars both sides have. The fake network
/// applies to this side's own outgoing packets, as CS 1.6's `net_fakelag`.
pub fn registerShared(reg: *CvarRegistry) CvarRegistry.Error!void {
    const defaults: Connection.Params = .{};
    const shared: Cvar.Flags = .initMany(&.{ .server, .client });
    _ = try reg.register(.{
        .name = "net_timeout_seconds",
        .description = "Silence from the other side before a connection times out",
        .flags = shared,
        .default = .{ .floating = seconds(defaults.timeout) },
        .min = 1,
        .max = 120,
    });
    _ = try reg.register(.{
        .name = "net_send_interval_max_milliseconds",
        .description = "Longest gap between sent packets; an empty one keeps acks fresh while idle",
        .flags = shared,
        .default = .{ .integer = milliseconds(defaults.send_interval_max) },
        .min = 1,
        .max = @floatFromInt(milliseconds(ReliableQueue.resend_delay_min)),
    });
    _ = try reg.register(.{
        .name = "net_disconnect_copies",
        .description = "Copies of a disconnect sent, since any may be lost",
        .flags = shared,
        .default = .{ .integer = defaults.disconnect_copies },
        .min = 1,
        .max = 16,
    });

    const cheat: Cvar.Flags = .initMany(&.{ .server, .client, .cheat });
    _ = try reg.register(.{
        .name = "net_fake_loss",
        .description = "Share of outgoing packets dropped, to test a bad network (0.05 = 5%)",
        .flags = cheat,
        .default = .{ .floating = 0 },
        .min = 0,
        .max = 1,
        .step = 0.01,
    });
    _ = try reg.register(.{
        .name = "net_fake_duplicate",
        .description = "Share of outgoing packets sent twice, to test a bad network",
        .flags = cheat,
        .default = .{ .floating = 0 },
        .min = 0,
        .max = 1,
        .step = 0.01,
    });
    _ = try reg.register(.{
        .name = "net_fake_latency_milliseconds",
        .description = "Delay added to every outgoing packet, to test a far server",
        .flags = cheat,
        .default = .{ .integer = 0 },
        .min = 0,
        .max = 1000,
    });
    _ = try reg.register(.{
        .name = "net_fake_jitter_milliseconds",
        .description = "Most random extra delay per outgoing packet; reorders them",
        .flags = cheat,
        .default = .{ .integer = 0 },
        .min = 0,
        .max = 1000,
    });
}

/// Cvars only a connecting client reads.
pub fn registerClient(reg: *CvarRegistry) CvarRegistry.Error!void {
    const defaults: ClientConnection.Params = .{};
    _ = try reg.register(.{
        .name = "net_connect_request_interval_milliseconds",
        .description = "Wait between connect requests until the server answers",
        .flags = .initOne(.client),
        .default = .{ .integer = milliseconds(defaults.request_interval) },
        .min = 10,
        .max = 1000,
    });
    _ = try reg.register(.{
        .name = "net_connect_timeout_seconds",
        .description = "Longest wait for a server to let this client in",
        .flags = .initOne(.client),
        .default = .{ .floating = seconds(defaults.connect_timeout) },
        .min = 1,
        .max = 60,
    });
}

/// Cvars only the server reads.
pub fn registerServer(reg: *CvarRegistry) CvarRegistry.Error!void {
    const defaults: Listener.Params = .{};
    _ = try reg.register(.{
        .name = "sv_connect_requests_per_second_max",
        .description = "Most connect requests answered per second from everyone; each costs some CPU",
        .flags = .initOne(.server),
        .default = .{ .integer = defaults.connect_requests_per_second_max },
        .min = 0,
        .max = 100_000,
    });
}

/// Reads the cvars `registerShared` made.
pub fn connectionParams(reg: *const CvarRegistry) ReadError!Connection.Params {
    return .{
        .timeout = .fromNanoseconds(@intFromFloat(try float(reg, "net_timeout_seconds") * std.time.ns_per_s)),
        .send_interval_max = .fromMilliseconds(try integer(reg, "net_send_interval_max_milliseconds")),
        .disconnect_copies = @intCast(try integer(reg, "net_disconnect_copies")),
    };
}

/// Reads the cvars `registerShared` and `registerClient` made.
pub fn clientParams(reg: *const CvarRegistry) ReadError!ClientConnection.Params {
    return .{
        .connection = try connectionParams(reg),
        .request_interval = .fromMilliseconds(try integer(reg, "net_connect_request_interval_milliseconds")),
        .connect_timeout = .fromNanoseconds(@intFromFloat(try float(reg, "net_connect_timeout_seconds") * std.time.ns_per_s)),
    };
}

/// Reads the cvars `registerServer` made.
pub fn listenerParams(reg: *const CvarRegistry) ReadError!Listener.Params {
    return .{ .connect_requests_per_second_max = @intCast(try integer(reg, "sv_connect_requests_per_second_max")) };
}

/// Changes `options` to the fake network the cvars `registerShared` made
/// ask for, keeping its capacity and seed.
pub fn readFakeNetwork(reg: *const CvarRegistry, options: *LossyTransport.Options) ReadError!void {
    options.loss_chance = @floatCast(try float(reg, "net_fake_loss"));
    options.duplicate_chance = @floatCast(try float(reg, "net_fake_duplicate"));
    options.latency = .fromMilliseconds(try integer(reg, "net_fake_latency_milliseconds"));
    options.jitter = .fromMilliseconds(try integer(reg, "net_fake_jitter_milliseconds"));
}

fn float(reg: *const CvarRegistry, name: []const u8) ReadError!f64 {
    const cvar = reg.get(name) orelse return error.UnknownName;
    return cvar.value.floating;
}

fn integer(reg: *const CvarRegistry, name: []const u8) ReadError!i64 {
    const cvar = reg.get(name) orelse return error.UnknownName;
    return cvar.value.integer;
}

fn seconds(duration: Duration) f64 {
    return @as(f64, @floatFromInt(duration.nanoseconds)) / std.time.ns_per_s;
}

fn milliseconds(duration: Duration) i64 {
    return @intCast(@divExact(duration.nanoseconds, std.time.ns_per_ms));
}

const testing = std.testing;

test "params read back from freshly registered cvars equal the structs' defaults" {
    var reg = CvarRegistry.init(testing.allocator);
    defer reg.deinit();
    try reg.registerEngineCvars();
    try registerShared(&reg);
    try registerClient(&reg);
    try registerServer(&reg);
    try testing.expectEqual(ClientConnection.Params{}, try clientParams(&reg));
    try testing.expectEqual(Listener.Params{}, try listenerParams(&reg));
    var options: LossyTransport.Options = .{ .seed = 7 };
    try readFakeNetwork(&reg, &options);
    try testing.expectEqual(LossyTransport.Options{ .seed = 7 }, options);
}

test "the fake network follows its cvars once sv_cheats is on" {
    var reg = CvarRegistry.init(testing.allocator);
    defer reg.deinit();
    try reg.registerEngineCvars();
    try registerShared(&reg);
    try testing.expectError(error.CheatsOff, reg.setFromString("net_fake_latency_milliseconds", "100"));
    try reg.setFromString("sv_cheats", "1");
    try reg.setFromString("net_fake_latency_milliseconds", "100");
    try reg.setFromString("net_fake_loss", "0.05");
    var options: LossyTransport.Options = .{};
    try readFakeNetwork(&reg, &options);
    try testing.expectEqual(Duration.fromMilliseconds(100), options.latency);
    try testing.expectApproxEqAbs(0.05, options.loss_chance, 1e-6);
}

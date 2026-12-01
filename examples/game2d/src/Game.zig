//! The game's rules: a moth gathers the garden's embers and stays clear of
//! the drops drifting through it. Nothing here draws or plays sound, and all
//! of it advances in fixed ticks.

const std = @import("std");
const Vec2 = @import("core").math.Vec2;
const Tilemap = @import("tilemap").Tilemap;

/// Owns the map; free with `deinit`.
pub const Game = @This();

pub const tick_rate_hz = 60;
const tick_seconds = 1.0 / @as(f32, tick_rate_hz);

/// World units are pixels of the art.
pub const tile_size = 16;
const moth_half_size: Vec2 = .{ .x = 4, .y = 4 };
const drop_half_size: Vec2 = .{ .x = 5, .y = 5 };
const acceleration = 600;
/// How fast the moth slows down, per second.
const friction = 5;
const drop_speed = 45;
const collect_distance = 11;
const hit_distance = 9;
/// How hard a drop throws the moth back, units per second.
const knockback_speed = 190;
/// Between a hit and the next that counts.
const hit_pause_seconds = 1.2;

pub const embers_max = 16;
pub const drops_max = 8;

/// Cells of `assets/garden.png`, as `garden.txt` names them.
pub const symbols = [_]Tilemap.Symbol{
    .{ .char = '#', .tile = 4, .solid = true },
    .{ .char = ',', .tile = 0 },
    .{ .char = '.', .tile = 1 },
    .{ .char = 'f', .tile = 2 },
    .{ .char = '=', .tile = 3 },
    // Water has no tile: the pond's shader shows through. Wings do not mind it.
    .{ .char = '~' },
    .{ .char = 'o', .tile = 0 },
    .{ .char = 'd', .tile = 0 },
    .{ .char = '@', .tile = 0 },
};

/// What the player holds down, 1 or 0 each.
pub const Input = struct {
    left: bool = false,
    right: bool = false,
    up: bool = false,
    down: bool = false,

    fn direction(input: Input) Vec2 {
        return .{ .x = axis(input.left, input.right), .y = axis(input.up, input.down) };
    }

    fn axis(negative: bool, positive: bool) f32 {
        return @as(f32, @floatFromInt(@intFromBool(positive))) - @as(f32, @floatFromInt(@intFromBool(negative)));
    }
};

/// Something a tick did that can be heard.
pub const Event = enum { collected, hit, won };

/// Something that moves, with where it was a tick ago so drawing can blend the two.
pub const Mover = struct {
    position: Vec2,
    previous: Vec2,
    velocity: Vec2 = .zero,

    fn at(position: Vec2) Mover {
        return .{ .position = position, .previous = position };
    }

    /// Where to draw it, `alpha` of the way from the last tick to the next.
    pub fn blended(mover: Mover, alpha: f32) Vec2 {
        return mover.previous.add(mover.position.sub(mover.previous).scale(alpha));
    }
};

pub const Ember = struct {
    position: Vec2,
    collected: bool = false,
};

map: Tilemap,
moth: Mover,
/// Radians, from +X towards +Y.
heading: f32,
embers: [embers_max]Ember,
ember_count: usize,
drops: [drops_max]Mover,
drop_count: usize,
ticks: u64,
/// Ticks until a drop counts again.
hit_pause_ticks: u32,

/// Reads the garden from `text`.
pub fn init(gpa: std.mem.Allocator, text: []const u8) Tilemap.ParseError!Game {
    var game: Game = undefined;
    game.map = try .parse(gpa, text, &symbols, tile_size);
    game.restart();
    return game;
}

pub fn deinit(game: *Game, gpa: std.mem.Allocator) void {
    game.map.deinit(gpa);
}

/// Puts everything back where the map has it.
pub fn restart(game: *Game) void {
    game.ticks = 0;
    game.hit_pause_ticks = 0;
    game.heading = 0;
    var starts = game.map.find('@');
    game.moth = .at(starts.next() orelse game.map.size().scale(0.5));
    game.ember_count = 0;
    var embers = game.map.find('o');
    while (embers.next()) |position| {
        if (game.ember_count == embers_max) break;
        game.embers[game.ember_count] = .{ .position = position };
        game.ember_count += 1;
    }
    game.drop_count = 0;
    var drops = game.map.find('d');
    while (drops.next()) |position| {
        if (game.drop_count == drops_max) break;
        game.drops[game.drop_count] = .at(position);
        const angle = 0.7 + 2.4 * @as(f32, @floatFromInt(game.drop_count));
        game.drops[game.drop_count].velocity = .{ .x = @cos(angle) * drop_speed, .y = @sin(angle) * drop_speed };
        game.drop_count += 1;
    }
}

/// Advances one tick and returns what can be heard of it.
pub fn tick(game: *Game, input: Input) std.EnumSet(Event) {
    var events: std.EnumSet(Event) = .empty;
    game.ticks += 1;
    game.hit_pause_ticks -|= 1;
    game.moveMoth(input.direction());
    for (game.drops[0..game.drop_count]) |*drop| game.moveDrop(drop);
    if (game.collectEmbers()) events.insert(if (game.isWon()) .won else .collected);
    if (game.hitByDrop()) events.insert(.hit);
    return events;
}

pub fn collectedCount(game: *const Game) usize {
    var count: usize = 0;
    for (game.embers[0..game.ember_count]) |ember| count += @intFromBool(ember.collected);
    return count;
}

pub fn isWon(game: *const Game) bool {
    return game.ember_count > 0 and game.collectedCount() == game.ember_count;
}

/// Whether a drop just hit the moth and cannot yet again.
pub fn isDazed(game: *const Game) bool {
    return game.hit_pause_ticks > 0;
}

fn moveMoth(game: *Game, direction: Vec2) void {
    const moth = &game.moth;
    moth.previous = moth.position;
    moth.velocity = moth.velocity.add(direction.normalized().scale(acceleration * tick_seconds));
    moth.velocity = moth.velocity.scale(1 - friction * tick_seconds);
    const moved = game.map.move(moth.position, moth_half_size, moth.velocity.scale(tick_seconds));
    moth.position = moved.position;
    if (moved.hit_x) moth.velocity.x = 0;
    if (moved.hit_y) moth.velocity.y = 0;
    if (direction.lengthSq() > 0) game.heading = std.math.atan2(direction.y, direction.x);
}

fn moveDrop(game: *const Game, drop: *Mover) void {
    drop.previous = drop.position;
    const moved = game.map.move(drop.position, drop_half_size, drop.velocity.scale(tick_seconds));
    drop.position = moved.position;
    if (moved.hit_x) drop.velocity.x = -drop.velocity.x;
    if (moved.hit_y) drop.velocity.y = -drop.velocity.y;
}

fn collectEmbers(game: *Game) bool {
    var any = false;
    for (game.embers[0..game.ember_count]) |*ember| {
        if (ember.collected or !isNear(ember.position, game.moth.position, collect_distance)) continue;
        ember.collected = true;
        any = true;
    }
    return any;
}

/// Puts out one ember and throws the moth back when a drop touches it.
fn hitByDrop(game: *Game) bool {
    if (game.isDazed() or game.isWon()) return false;
    for (game.drops[0..game.drop_count]) |drop| {
        if (!isNear(drop.position, game.moth.position, hit_distance)) continue;
        game.moth.velocity = game.moth.position.sub(drop.position).normalized().scale(knockback_speed);
        game.hit_pause_ticks = hit_pause_seconds * tick_rate_hz;
        game.loseEmber();
        return true;
    }
    return false;
}

/// The collected ember farthest away goes back to its place.
fn loseEmber(game: *Game) void {
    var farthest: ?*Ember = null;
    var farthest_distance_sq: f32 = 0;
    for (game.embers[0..game.ember_count]) |*ember| {
        if (!ember.collected) continue;
        const distance_sq = ember.position.sub(game.moth.position).lengthSq();
        if (farthest != null and distance_sq <= farthest_distance_sq) continue;
        farthest = ember;
        farthest_distance_sq = distance_sq;
    }
    if (farthest) |ember| ember.collected = false;
}

fn isNear(a: Vec2, b: Vec2, distance: f32) bool {
    return a.sub(b).lengthSq() <= distance * distance;
}

const testing = std.testing;

test "the garden reads, and its embers, drops, and start all fit" {
    var game = try init(testing.allocator, @embedFile("garden.txt"));
    defer game.deinit(testing.allocator);
    try testing.expect(game.ember_count > 0 and game.ember_count < embers_max);
    try testing.expect(game.drop_count > 0 and game.drop_count < drops_max);
}

test "gathering the last ember wins" {
    var game = try init(testing.allocator, "#####\n#@oo#\n#####");
    defer game.deinit(testing.allocator);
    var heard: std.EnumSet(Event) = .empty;
    for (0..120) |_| heard.setUnion(game.tick(.{ .right = true }));
    try testing.expect(game.isWon());
    try testing.expect(heard.contains(.collected) and heard.contains(.won));
    game.restart();
    try testing.expectEqual(0, game.collectedCount());
}

test "a drop takes one ember back, once, and never after the end" {
    var game = try init(testing.allocator, "######\n#@o.o#\n######");
    defer game.deinit(testing.allocator);
    game.embers[0].collected = true;
    game.drops[0] = .{ .position = game.moth.position, .previous = game.moth.position };
    game.drop_count = 1;
    try testing.expect(game.tick(.{}).contains(.hit));
    try testing.expectEqual(0, game.collectedCount());
    game.drops[0].position = game.moth.position;
    try testing.expect(!game.tick(.{}).contains(.hit));
    for (game.embers[0..2]) |*ember| ember.collected = true;
    game.hit_pause_ticks = 0;
    try testing.expect(!game.tick(.{}).contains(.hit));
}

test "nothing ever leaves the garden" {
    var game = try init(testing.allocator, @embedFile("garden.txt"));
    defer game.deinit(testing.allocator);
    const far = game.map.size();
    for (0..6000) |i| {
        _ = game.tick(.{ .left = i / 97 % 2 == 0, .right = i / 61 % 2 == 0, .up = i / 43 % 2 == 0, .down = i / 127 % 2 == 0 });
        for (game.drops[0..game.drop_count]) |drop| try testing.expect(drop.position.x > 0 and drop.position.x < far.x and drop.position.y > 0 and drop.position.y < far.y);
        try testing.expect(!game.map.solidAt(@floor(game.moth.position.x / tile_size), @floor(game.moth.position.y / tile_size)));
    }
}

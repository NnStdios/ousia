// Loose ground, such as snow or sand, lying on the floors of a scene: images of
// the floors, a place in them for each square sheet, and of how much higher or
// lower than untouched the ground lies per cell, a place for each tile, where
// something was pressed in. All made by `loose_ground_sim.slang`.

import scene;
import ousia_noise;

// Must match `sheet_side` in src/renderer/LooseGround.zig.
public static const int sheet_side = 19;
// Must match those in src/renderer/vulkan/LooseGroundImages.zig.
public static const int sheets_per_row = 128;
public static const int slots_per_row = 64;
public static const int slot_side = 36;
public static const int block_cells = 8;
// Must match `tile_cells` in src/renderer/LooseGroundTiles.zig.
public static const int tile_cells = 32;
// Cells of the tiles beside it that a tile's place has round its own.
public static const int slot_edge = 2;
public static const int blocks_per_side = tile_cells / block_cells;
// A sheet that is none.
public static const uint no_sheet = 0xffffffffu;
// A slot that is none.
public static const uint no_slot = 0xffffffffu;

// Must match `GpuSheet` in src/renderer/vulkan/LooseGroundSim.zig.
public struct LooseSheet
{
    // World x and z of its first corner.
    public float2 corner;
    // What its heights are measured from, world m.
    public float base;
    uint padding;
    // The sheets it goes on into, before it and after it along x, then along z, or `no_sheet`.
    public uint beside[4];
};

// The floors, and how it lies on them where nothing touched it. Must match
// `GpuBed` in src/renderer/vulkan/LooseGroundSim.zig.
public struct LooseBed
{
    public LooseSheet* sheets;
    // Where it is open and not thinner, m.
    public float depth;
    public float unevenness;
    // Between samples, m.
    public float spacing;
    // Slots in `textures`.
    public uint floors;
    public uint shares;
    // One over the images' height, texels.
    public float texel_y;
    // Patches with less, as `LooseGround.State` has them.
    public float bare_share;
    public float bare_depth;
    public float bare_seed;
    public uint cliffs;
};

// Must match `Patch` in src/renderer/LooseGroundPatches.zig.
public struct LoosePatch
{
    public uint sheet;
    // Where its tiles' slots start, or `no_slot`.
    public uint slots;
    public float2 corner;
    public float spacing;
    public uint step;
    public float morph_from;
    public float morph_to;
};

// A round tunnel through the ground. Must match `Tunnel` in src/renderer/LooseGround.zig.
public struct LooseTunnel
{
    public float3 from;
    public float half_width;
    public float3 to;
    // 1 where it ends round in the ground at `to`, 0 where it goes on out of it.
    public uint is_closed;
};

// A stretch of one over one sheet, m from its `from` on. Must match `Piece` in src/renderer/LooseGroundTunnels.zig.
public struct LooseTunnelPiece
{
    public uint tunnel;
    public uint sheet;
    public float start;
    public float end;
};

// Must match src/renderer/LooseGroundTunnels.zig.
static const float tunnel_cell = 0.25;
static const uint tunnel_buckets = 1024;
// How uneven their walls are, m, the lumps to a metre, and between which distances from the camera, m, that goes.
static const float tunnel_torn = 0.011;
static const float tunnel_lumps = 26.0;
static const float2 tunnel_smooth = float2(4.0, 10.0);
// What stays on the floor under one, m, or of all that lies there where that is less: a tunnel has a bottom of it.
static const float tunnel_bed = 0.02;
static const float tunnel_bed_share = 0.4;
// But not where its middle is lower over the floor than the first, of its half width: it goes down to the floor there.
static const float2 tunnel_to_floor = float2(0.6, 1.0);
// So near the bottom, m, it is that of every tunnel there: only one is drawn.
static const float tunnel_on_bed = 0.003;

// How far over the floor, which is at `floor_`, the bottom of `tunnel` is at least at `position`, m, where `depth` m lie
// untouched: below 0 where it goes down to it.
public float tunnelBed(LooseTunnel tunnel, float3 position, float floor_, float depth)
{
    float3 way = tunnel.to - tunnel.from;
    float share = saturate(dot(position - tunnel.from, way) / max(dot(way, way), 1e-8));
    float middle = tunnel.from.y + share * way.y - floor_;
    float left = smoothstep(tunnel_to_floor.x, tunnel_to_floor.y, middle / tunnel.half_width);
    return lerp(-tunnel.half_width, min(tunnel_bed, tunnel_bed_share * depth), left);
}

// Where a spot is as one tunnel sees it.
public struct InTunnel
{
    // The nearest of its middle, and the way from there, unit length.
    public float3 middle;
    public float3 out_;
    // How far outside of it the spot is, m, below 0 inside.
    public float off;
};

// How far from its middle the wall of `tunnel` is, that way, m. The same for its mesh and for what it cuts away.
public float tunnelWidth(LooseTunnel tunnel, float3 middle, float3 out_, float3 eye)
{
    float3 at = middle + out_ * tunnel.half_width;
    float left = 1.0 - smoothstep(tunnel_smooth.x, tunnel_smooth.y, distance(at, eye));
    float torn = left > 0.0 ? 2.0 * noisePairAt(at * tunnel_lumps, 0.0).x - 1.0 : 0.0;
    return tunnel.half_width + min(tunnel_torn, 0.35 * tunnel.half_width) * torn * left;
}

public InTunnel inTunnel(LooseTunnel tunnel, float3 position, float3 eye)
{
    float3 way = tunnel.to - tunnel.from;
    float length_ = max(length(way), 1e-4);
    way /= length_;
    float along = dot(position - tunnel.from, way);
    if (tunnel.is_closed != 0)
        along = min(along, length_);
    InTunnel found;
    found.middle = tunnel.from + way * along;
    float3 out_ = position - found.middle;
    float away = length(out_);
    found.out_ = out_ / max(away, 1e-5);
    found.off = away - tunnel.half_width - tunnel_torn;
    // Where it is open it is cut off straight.
    if (along < 0.0 || (tunnel.is_closed == 0 && along > length_))
        found.off = 1.0;
    // Only near its wall does it matter how uneven that is.
    if (found.off < 0.0)
        found.off = away - tunnelWidth(tunnel, found.middle, found.out_, eye);
    return found;
}

// Must match `GpuGround` in src/renderer/vulkan/LooseGroundSim.zig.
public struct LooseGround
{
    public LooseBed bed;
    public LoosePatch* patches;
    // Squares of those that it may end in at a ledge: the patch, in the lowest 6 bits which of its
    // squares, and in the next one which of `LooseSpot.insides`.
    public uint* rims;
    // Null without any. `tunnel_starts` has where the numbers of those near a place start in `tunnels_near`, by `tunnelBucket`.
    public LooseTunnel* tunnels;
    public LooseTunnelPiece* tunnel_pieces;
    uint* tunnel_starts;
    uint* tunnels_near;
    // For a sheet with tiles: the slot of that for all of it, and those of its fine parts, row by row.
    uint* slots;
    // Per block of a tile's cells, whether it has anything but untouched ground.
    uint* touched;
    // By slot, `laid` as the tile's cells have it.
    float* laid_by_tile;
    // `LoosePatch.slots` by sheet, for those being drawn; null while nothing was pressed in.
    public uint* slots_by_sheet;
    // Between these distances from the camera, seen from above, the fine cells fade out; 0 without any.
    public float fine_from;
    public float fine_to;
    // Along each side of a sheet, and how large they and all of it are, m.
    uint parts;
    float part_size;
    public float size;
    public uint shades;
    // Slots in `textures`, by sheet: baked light, as `worldLight` has it.
    public uint light;
    public uint sky_color;
    public uint sky_direction;
    // The same by tile: height over untouched in m, how packed, and the height's slope along x and z.
    public uint drawn;
    // Sines of how high the ground stands around, as `Relief` has them.
    public uint even;
    public uint odd;
    // `State.laid` in src/renderer/LooseGround.zig.
    float laid;
};

uint tunnelBucket(float2 at)
{
    int2 cell = int2(floor(at / tunnel_cell));
    uint mixed = (uint(cell.x) * 0x9e3779b1u) ^ (uint(cell.y) * 0x85ebca77u);
    return (mixed ^ (mixed >> 15)) & (tunnel_buckets - 1);
}

public static const uint no_tunnel = 0xffffffff;
// In place of a tunnel, for what lies right on the floor, seen from below.
public static const uint underside = 0xfffffffe;
// And for the lip in which it wraps round the edge of a floor.
public static const uint lip = 0xfffffffd;

// Whether `position` is inside of any tunnel but `own`, at least `deep` m, wherever its bottom is.
public bool isTunnelled(LooseGround* ground, float3 position, uint own, float deep, float3 eye)
{
    if (ground.tunnels == nullptr)
        return false;
    uint bucket = tunnelBucket(position.xz);
    uint end = ground.tunnel_starts[bucket + 1];
    for (uint i = ground.tunnel_starts[bucket]; i < end; i++)
    {
        uint index = ground.tunnels_near[i];
        if (index != own && inTunnel(ground.tunnels[index], position, eye).off < -deep)
            return true;
    }
    return false;
}

// The same, but not under the bottom of that tunnel, by `tunnelBed`. Where the bottoms of several meet that is so for
// all but the one with the lowest number.
public bool isTunnelledOut(LooseGround* ground, float3 position, uint own, float deep, float3 eye, float floor_, float depth)
{
    if (ground.tunnels == nullptr)
        return false;
    uint bucket = tunnelBucket(position.xz);
    uint end = ground.tunnel_starts[bucket + 1];
    for (uint i = ground.tunnel_starts[bucket]; i < end; i++)
    {
        uint index = ground.tunnels_near[i];
        if (index == own || inTunnel(ground.tunnels[index], position, eye).off >= -deep)
            continue;
        // What hangs over a ledge has no floor under it that a tunnel could end on.
        if (own == lip)
            return true;
        float over = position.y - floor_ - tunnelBed(ground.tunnels[index], position, floor_, depth);
        if (own == no_tunnel ? over > 0.0 : over > (index < own ? -tunnel_on_bed : tunnel_on_bed))
            return true;
    }
    return false;
}

// Ground thinner than this, m, is not drawn: what is painted on the floor shows instead.
public static const float loose_thin = 0.012;
// Where it starts, it lies this far over the floor, m, not to be cut off by it.
static const float loose_lift = 0.002;
// Over how much more, m, it gets as steep as it lies.
static const float loose_rise = 0.012;
// Under this many times `loose_thin` pixels look for themselves whether it is that thin.
public static const float loose_near_thin = 4.0;
// Thinner than `loose_thin` it goes down under the floor, this many times as fast as it gets
// thin, so that it ends where it meets the floor and has no side to look in under.
static const float loose_dive = 3.0;
// How far under the floor the mesh goes at least past a ledge, m, so that it ends just before it.
static const float ledge_dive = 0.003;
// How far from a ledge it starts to get thin, in its depth there and at most, m: it
// piles up toward the middle, and slides off next to a ledge.
static const float ledge_slope = 2.5;
static const float ledge_least = 0.02;
static const float ledge_most = 0.7;
// Over how many of the mesh's squares it gets thin there at least, or their straight lines
// would still be over the floor where it ends; and as far off as ledges are surely known, m.
static const float ledge_squares = 1.2;
static const float ledge_known = 0.72;
// How far past a ledge it ends, m: hardly, or it is seen to stick out, but any less and what is painted on the floor
// shows as a line. How high at least the side is that it has there, m: `rimVertex` in `loose_ground_draw.slang`.
static const float ledge_over = 0.002;
static const float rim_least = 0.02;
// The same as a share of what lies there: snow stands at an edge, and is only a little rounder toward it.
static const float rim_share = 0.3;

// How a spot of a floor lies: heights are over the sheet's base, m.
public struct LooseSpot
{
    public float floor;
    // Of what lies there untouched.
    public float depth;
    // Below 0 in either where there is none, as the floor has ended: two lines, which can meet in a corner.
    public float2 insides;
    // What would lie there far from any ledge, and the share of it that does; past a
    // ledge that goes on down as steeply, to below 0.
    public float full;
    public float share;
    // The same by the next step down and by the next deep ledge, the share right at each, and how far off
    // they are, below 0 past them, m.
    float2 shares;
    float2 leasts;
    float2 ledges;

    // As a mesh with corners `spacing` m apart can show it: down to its least right where the floor ends.
    public LooseSpot onMesh(float spacing)
    {
        float2 most = (1.0 - leasts) * abs(ledges) / min(ledge_squares * spacing, ledge_known);
        float2 left = leasts + clamp(shares - leasts, -most, most);
        LooseSpot spot = this;
        spot.share = min(left.x, left.y);
        spot.depth = full * max(spot.share, 0.0);
        return spot;
    }

    // How far off the next of either is, below 0 past it, m.
    public property float ledge
    {
        get { return min(ledges.x, ledges.y); }
    }
};

// Where a spot of `sheet` is in the images of the sheets, `local` m from its corner.
public float2 sheetPlace(LooseBed bed, uint sheet, float2 local)
{
    float2 first = float2(int2(sheet % sheets_per_row, sheet / sheets_per_row) * sheet_side);
    return (first + 1.5 + local / bed.spacing) * float2(1.0 / float(sheets_per_row * sheet_side), bed.texel_y);
}

// How much of its larger and its smaller unevenness ground has that is `away` m off:
// each is gone before the mesh is too coarse for it, or it would change shape as one gets nearer.
public float2 unevenLeft(float away)
{
    return 1.0 - smoothstep(float2(8.0, 2.5), float2(24.0, 7.0), float2(away));
}

// The share of `full` that lies `ledges` m from where it ends at ledges as deep as `drops`, `leasts` right there.
// Where much is left there it gets thin in a straight line, so that over the steps of a stair it is a slope. Must
// match `bend` in src/renderer/LooseGroundOutline.zig.
float2 sharesBy(float2 ledges, float full, float2 drops, float2 leasts)
{
    float2 past = 1.0 - saturate(abs(ledges) / min(ledge_least + ledge_slope * min(float2(full), drops), float2(ledge_most)));
    float2 bent = pow(past, max(2.0 - 1.5 * leasts, 1.05));
    return leasts + (1.0 - leasts) * (1.0 - bent) * select(ledges < 0.0, float2(-1.0), float2(1.0));
}

// `uneven_left` is as `unevenLeft` has it, 1 for all there is.
public LooseSpot untouchedAt(LooseBed bed, uint sheet, float2 local, float2 uneven_left)
{
    float2 place = sheetPlace(bed, sheet, local);
    float4 floor_ = textures[NonUniformResourceIndex(bed.floors)].SampleLevel(clamp_sampler, place, 0.0);
    float3 cliff = textures[NonUniformResourceIndex(bed.cliffs)].SampleLevel(clamp_sampler, place, 0.0).xyz;
    float share = textures[NonUniformResourceIndex(bed.shares)].SampleLevel(clamp_sampler, place, 0.0).x;
    LooseSheet of = bed.sheets[sheet];
    float2 at = of.corner + local;
    float3 world = float3(at.x, of.base + floor_.x, at.y);
    // Two sizes of unevenness, turned so that no cell of the noise lines up with a
    // wall, and with the height, so that floors above each other are not alike.
    float3 turned = float3(0.8 * at.x - 0.6 * at.y, 2.3 * world.y, 0.6 * at.x + 0.8 * at.y);
    float2 bumps = float2(noisePairAt(turned * 0.8, 0.0).x, noisePairAt(turned * 2.9 + 17.0, 0.0).x);
    float uneven = 1.0 - bed.unevenness * dot(float2(0.75, 0.25), lerp(float2(0.5), bumps, uneven_left));
    float full = bed.depth * share * uneven;
    if (bed.bare_depth > 0.0 && full > 0.0)
        full = max(full - bed.bare_depth * patchesAt(world, bed.bare_share, bed.bare_seed, 0.0), 0.0);
    // At a ledge it is as thin as makes it meet what lies on the floor below, or a low side is left.
    LooseSpot spot;
    spot.floor = floor_.x;
    spot.full = full;
    float2 drops = float2(floor_.w, cliff.y);
    spot.leasts = max(saturate(1.0 - drops / max(full, 1e-4)), clamp(rim_least / max(full, 1e-4), rim_share, 0.5));
    spot.ledges = float2(floor_.z, cliff.x) + ledge_over;
    spot.shares = sharesBy(spot.ledges, full, drops, spot.leasts);
    spot.share = min(spot.shares.x, spot.shares.y);
    spot.depth = full * max(spot.share, 0.0);
    // The floor may end at a wall instead, up to which it goes.
    float2 insides = float2(floor_.y, cliff.z);
    float is_ledge = saturate(1.0 - 50.0 * abs(min(floor_.z, cliff.x) - min(insides.x, insides.y)));
    spot.insides = insides + ledge_over * is_ledge;
    return spot;
}

// How far a lip stands out past a ledge at most, m, and of how high the ground is there.
static const float lip_out = 0.065;
static const float lip_out_share = 0.4;
// How far it hangs down over the ledge at most, m, and how high the ground has to be there for that. The first must
// match `lip_most` in src/renderer/LooseGround.zig.
static const float lip_hangs = 0.07;
static const float lip_hangs_full = 0.05;
// How many waves its shape has along 1 m of a ledge, large and small ones, and lumps to 1 m; how high those are, m.
static const float2 lip_waves = float2(3.1, 15.0);
static const float lip_lumps = 11.0;
static const float lip_lump = 0.012;
// So near the other line, m, it turns toward that, or ends if there is a wall.
static const float lip_turns = 0.07;
// How far from a corner a line is looked at for whether it is that of a wall, m, and between which distances from any
// ledge it is: at corners those are a few centimeters off, as samples are farther apart.
static const float lip_looks = 0.14;
static const float2 lip_wall = float2(0.06, 0.1);
// How far apart, m, the lines are compared for which way they face.
static const float lip_step = 0.02;

// How what lies at a ledge wraps round it: from its top down over the edge, farthest out below its middle.
public struct LooseLip
{
    // Where the floor ends, world.
    public float3 edge;
    // Away from it, unit length.
    public float2 out_;
    // How high the ground is there, how far that stands out, and how far it hangs down, m.
    public float high;
    public float far;
    public float hangs;

    // How far out it is after `share` of its way down, m.
    public float outAt(float share)
    {
        float left = saturate(1.0 - share);
        float3 at = float3(edge.x, edge.y + high - share * (high + hangs), edge.z);
        float lump = lip_lump * (2.0 * noisePairAt(at * lip_lumps, 0.0).x - 1.0) * saturate(far / lip_out);
        return max((far + lump) * 2.598 * share * sqrt(left), 0.0);
    }

    public float3 at(float share)
    {
        float2 past = edge.xz + out_ * outAt(share);
        return float3(past.x, edge.y + high - share * (high + hangs), past.y);
    }

    // How deep inside of it a spot is that is `past` m past the ledge and at the height `y`, m, below 0 outside.
    public float inside(float past, float y)
    {
        float share = (edge.y + high - y) / max(high + hangs, 1e-4);
        return share <= 0.0 || share >= 1.0 ? -1.0 : outAt(share) - past;
    }
};

// `LooseSpot.insides` and `LooseSpot.ledges` alone.
float4 linesAt(LooseBed bed, uint sheet, float2 local)
{
    float2 place = sheetPlace(bed, sheet, local);
    float4 floor_ = textures[NonUniformResourceIndex(bed.floors)].SampleLevel(clamp_sampler, place, 0.0);
    float3 cliff = textures[NonUniformResourceIndex(bed.cliffs)].SampleLevel(clamp_sampler, place, 0.0).xyz;
    return float4(floor_.y, cliff.z, floor_.z, cliff.x);
}

// The lip at a ledge `local` m from the corner of `sheet`, where the floor ends by the `line`th of `LooseSpot.insides`
// at the world height `floor_`, with `high` m on it. The same from both lines where they meet.
public LooseLip lipAt(LooseBed bed, uint sheet, float2 local, uint line, float floor_, float high)
{
    float4 here = linesAt(bed, sheet, local);
    float4 right = linesAt(bed, sheet, local + float2(lip_step, 0.0)) - linesAt(bed, sheet, local - float2(lip_step, 0.0));
    float4 down = linesAt(bed, sheet, local + float2(0.0, lip_step)) - linesAt(bed, sheet, local - float2(0.0, lip_step));
    float2 own = -float2(right[line], down[line]);
    float2 other = -float2(right[1 - line], down[1 - line]);
    own /= max(length(own), 1e-6);
    other /= max(length(other), 1e-6);
    float near = 1.0 - smoothstep(0.0, lip_turns, here[1 - line]);
    // The other line is that of a wall if no ledge goes with it, a little before this one. Where both are the same line
    // there is no such place, and no wall.
    float2 along = own - other * dot(own, other);
    float apart = length(along);
    float4 before = linesAt(bed, sheet, local + other * here[1 - line] - along / max(apart, 1e-3) * lip_looks);
    float is_wall = near > 0.0 ? smoothstep(lip_wall.x, lip_wall.y, min(abs(before.z), abs(before.w))) * smoothstep(0.2, 0.5, apart) : 0.0;
    float is_own_wall = smoothstep(lip_wall.x, lip_wall.y, min(abs(here.z), abs(here.w)));
    LooseLip found;
    float2 at = bed.sheets[sheet].corner + local;
    found.edge = float3(at.x, floor_, at.y);
    // Round at corners, whatever their angle.
    float2 out_ = own + near * (1.0 - is_wall) * other;
    found.out_ = out_ / max(length(out_), 1e-3);
    found.high = high;
    float wide = noisePairAt(found.edge * lip_waves.x, 0.0).x;
    float torn = noisePairAt(found.edge.zyx * lip_waves.y, 0.0).x;
    float left = (1.0 - is_own_wall) * (1.0 - near * is_wall);
    found.far = min(lip_out, lip_out_share * high) * (0.45 + 1.1 * wide) * left;
    found.hangs = lip_hangs * saturate(high / lip_hangs_full) * clamp(1.6 * wide * wide + 0.8 * (torn - 0.3), 0.12, 1.0);
    return found;
}

// How deep inside of a lip a spot past a ledge is, m, below 0 outside; `local` m from the corner of `sheet` at the world height `y`.
public float insideLip(LooseBed bed, uint sheet, float2 local, float y)
{
    LooseSpot spot = untouchedAt(bed, sheet, local, float2(0.0));
    uint line = spot.insides.x < spot.insides.y ? 0 : 1;
    float past = -spot.insides[line];
    if (past < 0.0)
        return -1.0;
    float4 right = linesAt(bed, sheet, local + float2(lip_step, 0.0)) - linesAt(bed, sheet, local - float2(lip_step, 0.0));
    float4 down = linesAt(bed, sheet, local + float2(0.0, lip_step)) - linesAt(bed, sheet, local - float2(0.0, lip_step));
    float2 out_ = -float2(right[line], down[line]);
    out_ /= max(length(out_), 1e-6);
    float share = min(spot.leasts.x, spot.leasts.y);
    LooseLip there = lipAt(bed, sheet, local - out_ * past, line, bed.sheets[sheet].base + spot.floor, raisedBy(spot.full * share, share));
    return there.inside(past, y);
}

float4 readLoose(uint image, float2 texel)
{
    return textures[NonUniformResourceIndex(image)].SampleLevel(clamp_sampler, texel / float(slots_per_row * slot_side), 0.0);
}

// `readLoose` with a cubic B-spline, for where the cells are so large that
// blending in straight lines shows them. Four texture reads (Sigg and
// Hadwiger, "Fast Third-Order Texture Filtering", 2005).
float4 readLooseSmoothly(uint image, float2 texel)
{
    float2 at = texel - 0.5;
    float2 low = floor(at);
    float2 f = at - low;
    float2 f2 = f * f;
    float2 f3 = f2 * f;
    float2 w0 = (1.0 - 3.0 * f + 3.0 * f2 - f3) / 6.0;
    float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
    float2 w3 = f3 / 6.0;
    float2 g0 = w0 + w1;
    float2 g1 = 1.0 - g0;
    float2 h0 = low - 0.5 + w1 / g0;
    float2 h1 = low + 1.5 + w3 / g1;
    return g0.y * (g0.x * readLoose(image, h0) + g1.x * readLoose(image, float2(h1.x, h0.y)))
        + g1.y * (g0.x * readLoose(image, float2(h0.x, h1.y)) + g1.x * readLoose(image, h1));
}

// What was laid on top hides that what is under it was packed, m.
static const float packed_under = 0.03;
// What was laid reaches untouched height where it filled this much, m, more than there was: there the slopes
// fade out. Not where nothing was laid, or a line would show where a wall crosses that height.
static const float slope_ends = 0.001;

// How much of what is laid in the open gets to a spot with `depth` of it, untouched: a hole
// there is as much shallower, so that all of them are full at the same time.
public float laidShare(LooseBed bed, float depth)
{
    return depth / max(bed.depth, 1e-4);
}

// What `height` over untouched is once `fill` more was laid: holes fill in and rims sink.
public float heightUnder(float height, float fill)
{
    return height < 0.0 ? min(height + fill, 0.0) : max(height - fill, 0.0);
}

// How much of how packed it was still shows under `fill`.
public float packedUnder(float fill)
{
    return exp(-fill / packed_under);
}

// What `LooseGround.drawn` has, under `fill` more.
float4 laidOver(float4 drawn, float fill)
{
    float height = heightUnder(drawn.x, fill);
    return float4(height, drawn.y * packedUnder(fill), drawn.zw * saturate(1.0 - (fill - abs(height)) / slope_ends));
}

// A spot in the tiles over it.
public struct LooseTiles
{
    // How much of the fine one shows.
    public float share;
    uint coarse;
    uint fine;
    // In the images of the tiles, texels.
    float2 coarse_at;
    float2 fine_at;
    // Whether either has anything but untouched ground there.
    public bool touched;
    // How much was laid since on what lies in the open, m.
    float coarse_since;
    float fine_since;

    // `LooseGround.drawn` with what was laid since, `depth` being how much lies
    // there untouched: only now and then do the cells themselves get that.
    public float4 readDrawn(LooseGround* ground, float depth, bool smoothly)
    {
        float reaches = laidShare(ground.bed, depth);
        float4 found = float4(0.0);
        if (coarse != no_slot && share < 1.0)
            found = laidOver(readLoose(ground.drawn, coarse_at), coarse_since * reaches) * (1.0 - share);
        if (fine != no_slot && share > 0.0)
            found += laidOver(smoothly ? readLooseSmoothly(ground.drawn, fine_at) : readLoose(ground.drawn, fine_at), fine_since * reaches) * share;
        return found;
    }

    public float4 read(uint image, bool smoothly)
    {
        float4 found = float4(0.0);
        if (coarse != no_slot && share < 1.0)
            found = readLoose(image, coarse_at) * (1.0 - share);
        if (fine != no_slot && share > 0.0)
            found += (smoothly ? readLooseSmoothly(image, fine_at) : readLoose(image, fine_at)) * share;
        return found;
    }
};

float2 slotPlace(uint slot, float2 cell)
{
    return float2(int2(slot % slots_per_row, slot / slots_per_row) * slot_side + slot_edge) + cell;
}

bool touchedIn(uint* touched, uint slot, float2 cell)
{
    int2 block = clamp(int2(cell) / block_cells, 0, blocks_per_side - 1);
    return touched[slot * uint(blocks_per_side * blocks_per_side) + uint(block.y * blocks_per_side + block.x)] != 0;
}

// `slot`, or none where that cannot be one: what is read through it past the
// end of a buffer stops the graphics card.
uint checkedSlot(uint slot)
{
    return slot < uint(slots_per_row * slots_per_row) ? slot : no_slot;
}

// The tiles over `local`, m from the corner of a sheet whose slots start at `slots`, the camera being at `eye`.
public LooseTiles tilesAt(LooseGround* ground, uint sheet, uint slots, float2 local, float2 eye)
{
    LooseTiles at;
    at.share = 0.0;
    at.coarse = no_slot;
    at.fine = no_slot;
    at.coarse_at = float2(0.0);
    at.fine_at = float2(0.0);
    at.touched = false;
    at.coarse_since = 0.0;
    at.fine_since = 0.0;
    if (slots == no_slot)
        return at;
    if (ground.fine_to > 0.0)
    {
        float2 away = abs(local + ground.bed.sheets[sheet].corner - eye);
        at.share = 1.0 - smoothstep(ground.fine_from, ground.fine_to, max(away.x, away.y));
    }
    int2 part = clamp(int2(floor(local / ground.part_size)), 0, int(ground.parts) - 1);
    if (at.share > 0.0)
        at.fine = checkedSlot(ground.slots[slots + 1 + uint(part.y) * ground.parts + uint(part.x)]);
    // Where nothing was pressed in, or there was no room for more.
    if (at.fine == no_slot)
        at.share = 0.0;
    at.coarse = checkedSlot(ground.slots[slots]);
    float2 cell = local / ground.size * float(tile_cells);
    if (at.coarse != no_slot && at.share < 1.0)
    {
        at.coarse_at = slotPlace(at.coarse, cell);
        at.touched = touchedIn(ground.touched, at.coarse, cell);
        at.coarse_since = max(ground.laid - ground.laid_by_tile[at.coarse], 0.0);
    }
    if (at.fine == no_slot)
        return at;
    cell = (local / ground.part_size - float2(part)) * float(tile_cells);
    at.fine_at = slotPlace(at.fine, cell);
    at.touched = at.touched || touchedIn(ground.touched, at.fine, cell);
    at.fine_since = max(ground.laid - ground.laid_by_tile[at.fine], 0.0);
    return at;
}

// How large cells are where `share` of the fine ones shows, m.
public float cellSize(LooseGround* ground, float share)
{
    return lerp(ground.size, ground.part_size, share) / float(tile_cells);
}

// The least that is drawn where a ledge leaves `share` of what lies there: none
// right at the ledge, so that it goes on up to there.
public float thinnestAt(float share)
{
    return loose_thin * max(share, 0.0);
}

// Where the surface is over the floor, m, `depth` being how much lies there: next to
// nothing where that is `thinnestAt`, and flat there, so that it rises out of what is painted.
public float raisedBy(float depth, float share)
{
    float left = max(share, 0.0);
    float more = max(depth - thinnestAt(share), 0.0);
    return loose_lift * left + more * more / max(more + loose_rise * left, 1e-5);
}

// `raisedBy` for the mesh, `depth` being how much of `spot` is left: under the floor where
// it is too thin to be drawn, and past a ledge as far as it is over it before.
public float meshHeight(LooseSpot spot, float depth)
{
    if (spot.share <= 0.0)
        return spot.share * raisedBy(spot.full, 1.0) - ledge_dive;
    float thinnest = thinnestAt(spot.share);
    if (depth >= thinnest)
        return raisedBy(depth, spot.share);
    return loose_lift * spot.share - loose_dive * (thinnest - depth);
}

// How much steeper than the depth's own slope that is, 0 to 1.
public float raisedSlope(float depth, float share)
{
    float rise = loose_rise * max(share, 1e-3);
    float flat = rise / (max(depth - thinnestAt(share), 0.0) + rise);
    return 1.0 - flat * flat;
}

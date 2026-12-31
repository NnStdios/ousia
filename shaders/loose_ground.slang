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
    public uint lips;
    // How far it wraps round edges by its own mesh, of what it does as a rule.
    public float overhang;
    // Where it is the least wavy and where the most, of what it is as a rule.
    public float2 waviness;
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

// Must match `Vertex` in src/renderer/LooseGroundSkin.zig, whose fields these are, as they lie there.
public struct SkinVertex
{
    float x;
    float y;
    float z;
    uint away_and_drop;
    uint step;
    uint toward_and_slope;
    uint gap_and_sheet;
    uint from_gap;
    uint light;

    public property float3 at
    {
        get { return float3(x, y, z); }
    }
    // Where the light of what lies there is to be read, world x and z.
    public float2 lightAt()
    {
        return at.xz + float2(int2(int(light << 16) >> 16, int(light) >> 16)) * 1e-4;
    }
    // How far off the deep edges are, and how far it drops there, m.
    float2 edge()
    {
        return unpackHalf2x16ToFloat(away_and_drop);
    }
    // The same of steps, and which way is away from them.
    float2 stepEdge()
    {
        return float2(step & 0x3ff, (step >> 10) & 0x3ff) / 1023.0 * skin_step_most;
    }
    float2 stepToward()
    {
        return float2(int2(int(step << 6) >> 26, int(step) >> 26)) / 31.0;
    }
    float2 toward()
    {
        return signedPair(toward_and_slope);
    }
    float2 slope()
    {
        return signedPair(toward_and_slope >> 16) * skin_slope_most;
    }
    // How near a gap is, up to 1 at it, and which way is away from it.
    float gap()
    {
        return float(gap_and_sheet & 0xff) / 255.0;
    }
    float2 fromGap()
    {
        return signedPair(from_gap);
    }
    public uint sheet()
    {
        return (gap_and_sheet >> 8) & 0xfffff;
    }
    public bool isOnRing()
    {
        return ((gap_and_sheet >> 28) & 1) != 0;
    }
    // How far it is on its way onto the vertex `onto`, counted from its piece's first, seen from so far off, m.
    public float slide(float away)
    {
        return skinSlideAt(gap_and_sheet >> 29, away);
    }
    public uint onto()
    {
        return from_gap >> 16;
    }
};

// `Vertex.slope_most`, and `Ring.gap_most` and `Ring.seam` there.
static const float skin_slope_most = 1.5;
static const float2 skin_step_most = float2(1.25, 0.75);
static const float skin_gap_most = 0.2;
// `Vertex.gap_reach`, m.
static const float skin_gap_reach = 0.1;
// So far past an edge, in samples, all of them round a spot have the light of what is below: nearer, how much of it there is
// would go by where the edge lies between them, and corners would have more.
static const float skin_light_past = 1.5;
// From how far down round an edge on it is lit as what is below, and from where on not at all as its top, of how high it is there.
static const float2 round_light = float2(0.05, 0.8);
static const uint skin_seam = 255;
// `slides` in src/renderer/LooseGroundSkin.zig.
static const uint skin_slide_count = 5;
static const float2 skin_slides[skin_slide_count] = { float2(2.0, 6.0), float2(9.0, 13.5), float2(16.5, 25.0), float2(28.0, 48.0), float2(51.0, 96.0) };

// `pressed_instance` and `pressed_reach` there: an instance has it whose piece had anything pressed into it, and that many
// times as far off it gets coarser.
public static const uint skin_pressed = 0x80000000;
static const float skin_pressed_reach = 2.0;

// How far off `at` counts as for how coarse the sheets' own mesh is there, m.
public float skinAway(uint instance, float3 at, float3 eye)
{
    return distance(at, eye) / ((instance & skin_pressed) != 0 ? skin_pressed_reach : 1.0);
}

// How far what goes after `level` is on its way when it is `away` m off, 0 to 1.
public float skinSlideAt(uint level, float away)
{
    return level < skin_slide_count ? smoothstep(skin_slides[level].x, skin_slides[level].y, away) : 0.0;
}

// Two signed bytes, the lowest first, 127 for 1.
float2 signedPair(uint both)
{
    int2 found = int2(int(both << 24) >> 24, int(both << 16) >> 24);
    return float2(found) / 127.0;
}

// Must match `Ring` in src/renderer/LooseGroundSkin.zig.
public struct SkinRing
{
    // Its number.
    public uint vertex;
    uint out_wall_and_width;
    uint gap_and_over;

    // Away from the floor, unit length.
    public float2 out_()
    {
        float2 found = signedPair(out_wall_and_width);
        return found / max(length(found), 1e-3);
    }
    public float wall()
    {
        return float((out_wall_and_width >> 16) & 0xff) / 255.0;
    }
    public float gap()
    {
        return float(gap_and_over & 0xff) / 255.0;
    }
    // How far the floor drops right past the edge, or rises at a wall, m, up to `Ring.over_most` there.
    public float over()
    {
        return float((gap_and_over >> 8) & 0xff) / 255.0;
    }
    // How much of what wraps round it there is.
    public float wraps()
    {
        return float((gap_and_over >> 16) & 0xff) / 255.0;
    }
    // How many rings after it the one is that it slides onto, or 0.
    public int back()
    {
        return int(gap_and_over) >> 24;
    }
    // Whether no floor ends there, but the sheet.
    public bool isSeam()
    {
        return out_wall_and_width >> 24 == skin_seam;
    }
    // m.
    public float width()
    {
        return float(out_wall_and_width >> 24) / 254.0 * skin_gap_most;
    }
};

// Must match `Run` in src/renderer/LooseGroundSkin.zig.
public struct SkinRun
{
    public uint first;
    uint count_and_level;

    public uint count()
    {
        return count_and_level & 0xffff;
    }
    public uint level()
    {
        return count_and_level >> 16;
    }
};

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
    // The meshes of sheets, where there are any.
    public SkinVertex* skin_vertices;
    public SkinRing* skin_rings;
    public SkinRun* skin_runs;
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
// The same of a sheet that has its own mesh, and the top of that.
public static const uint skin_edge = 0xfffffffc;
public static const uint skin_top = 0xfffffffb;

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

    // How far off the next deep edge is, m, and whether that is behind.
    public float offEdge()
    {
        return max(ledges.y, 0.0);
    }
    public bool isPastEdge()
    {
        return ledges.y < 0.0;
    }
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

// Where the light on a sheet is, for what of its own mesh is lit as at `light_at`, world x and z.
public float2 skinLightPlace(LooseBed bed, uint sheet, float2 light_at)
{
    float size = float(sheet_side - 3) * bed.spacing;
    return sheetPlace(bed, sheet, clamp(light_at - bed.sheets[sheet].corner, -bed.spacing, size + bed.spacing));
}

// How much of its larger and its smaller unevenness ground has that is `away` m off:
// each is gone before the mesh is too coarse for it, or it would change shape as one gets nearer.
public float2 unevenLeft(float away)
{
    return 1.0 - smoothstep(float2(8.0, 4.0), float2(24.0, 13.0), float2(away));
}

// How wavy what lies there is, by `wavers`, a noise with cells of about a metre.
float wavinessBy(LooseBed bed, float wavers)
{
    return lerp(bed.waviness.x, bed.waviness.y, smoothstep(0.3, 0.7, wavers));
}

// However wavy, some is left everywhere. Must match `thinner_most` in src/renderer/LooseGround.zig.
static const float thinner_most = 0.85;

// The share of `full` that lies `ledges` m from where it ends at ledges as deep as `drops`, `leasts` right there.
// Where much is left there it gets thin in a straight line, so that over the steps of a stair it is a slope. Must
// match `bend` in src/renderer/LooseGroundOutline.zig.
float2 sharesBy(float2 ledges, float full, float2 drops, float2 leasts)
{
    float2 past = 1.0 - saturate(abs(ledges) / min(ledge_least + ledge_slope * min(float2(full), drops), float2(ledge_most)));
    float2 bent = pow(past, max(2.0 - 1.5 * leasts, 1.05));
    return leasts + (1.0 - leasts) * (1.0 - bent) * select(ledges < 0.0, float2(-1.0), float2(1.0));
}

// The share of what lies there that its unevenness leaves, `floor_` being the spot's height over the sheet's base.
float unevenAt(LooseBed bed, uint sheet, float2 local, float floor_, float2 uneven_left)
{
    LooseSheet of = bed.sheets[sheet];
    float2 at = of.corner + local;
    // Two sizes of unevenness, turned so that no cell of the noise lines up with a
    // wall, and with the height, so that floors above each other are not alike.
    float3 turned = float3(0.8 * at.x - 0.6 * at.y, 2.3 * (of.base + floor_), 0.6 * at.x + 0.8 * at.y);
    float2 large = noisePairAt(turned * 0.8, 0.0);
    float2 bumps = float2(large.x, noisePairAt(turned * 2.9 + 17.0, 0.0).x);
    float thinner = min(bed.unevenness * wavinessBy(bed, large.y), thinner_most);
    return 1.0 - thinner * dot(float2(0.55, 0.45), lerp(float2(0.5), bumps, uneven_left));
}

// How much deeper it lies `away` m off than it does up close, as a share, for `evenedOut`.
public float evenedAt(LooseGround* ground, uint sheet, float2 local, float away)
{
    float2 left = unevenLeft(away);
    if (all(left >= 1.0))
        return 1.0;
    float floor_ = textures[NonUniformResourceIndex(ground.bed.floors)].SampleLevel(clamp_sampler, sheetPlace(ground.bed, sheet, local), 0.0).x;
    return unevenAt(ground.bed, sheet, local, floor_, left) / unevenAt(ground.bed, sheet, local, floor_, float2(1.0));
}

// `pressed`, m, where it lies `evened` times as deep as when that was pressed in: a hole down to the floor still goes
// down to that, and one with little left in it has some left.
public float evenedOut(float pressed, float evened)
{
    return pressed < 0.0 ? pressed * evened : pressed;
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
    float uneven = unevenAt(bed, sheet, local, floor_.x, uneven_left);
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

// How much is left right at a gap that it closes, of what would lie there without.
static const float gap_share = 0.75;
// How far apart the depths are looked at that say how the top of a sheet's own mesh faces, m.
static const float skin_apart = 0.04;

// The top of a sheet's own mesh at one of its corners.
public struct SkinTop
{
    // Of what lies there untouched, and far from any edge, m.
    public float depth;
    public float full;
    public float share;
    // What would lie there but for steps, m: as high as that it goes on past them.
    public float beside;
    // Over the floor, m, with what was pressed in.
    public float height;
    // How it rises along x and z, but for what was pressed in.
    public float2 slope;
    public uint slots;
};

// How what would lie there far from any edge rises along x and z: to that side where it does less, as past an edge there
// may be none at all.
float2 fullSlope(LooseBed bed, uint sheet, float2 local, float2 uneven_left, float full)
{
    float2 after = float2(untouchedAt(bed, sheet, local + float2(skin_apart, 0.0), uneven_left).full, untouchedAt(bed, sheet, local + float2(0.0, skin_apart), uneven_left).full) - full;
    float2 before = full - float2(untouchedAt(bed, sheet, local - float2(skin_apart, 0.0), uneven_left).full, untouchedAt(bed, sheet, local - float2(0.0, skin_apart), uneven_left).full);
    return select(abs(after) < abs(before), after, before) / skin_apart;
}

// The share of `full` that lies `edge.x` m from edges that drop `edge.y` m, and how fast it grows away from them, 1/m.
// As `sharesBy`, but by how far off the edges truly are.
float2 skinShareBy(float2 edge, float full)
{
    float least = max(saturate(1.0 - edge.y / max(full, 1e-4)), clamp(rim_least / max(full, 1e-4), rim_share, 0.5));
    float reach = min(ledge_least + ledge_slope * min(full, edge.y), ledge_most);
    float past = 1.0 - saturate(edge.x / reach);
    if (past <= 0.0 || edge.y <= 0.0)
        return float2(1.0, 0.0);
    float bend = max(2.0 - 1.5 * least, 1.05);
    return float2(least + (1.0 - least) * (1.0 - pow(past, bend)), (1.0 - least) * bend * pow(past, bend - 1.0) / reach);
}

public SkinTop skinTopAt(LooseGround* ground, SkinVertex v, float3 eye)
{
    LooseBed bed = ground.bed;
    uint sheet = v.sheet();
    float2 local = v.at.xz - bed.sheets[sheet].corner;
    float away = length(v.at - eye);
    float2 uneven_left = unevenLeft(away);
    SkinTop found;
    LooseSpot spot = untouchedAt(bed, sheet, local, uneven_left);
    float full = spot.full;
    float2 deep = skinShareBy(v.edge(), full);
    float2 steps = skinShareBy(v.stepEdge(), full);
    // Past a step it goes on as high as before it, by what it is there by the deep edges alone.
    float share = deep.x + steps.x - 1.0;
    float thinnest = clamp(rim_least / max(full, 1e-4), rim_share, 0.5);
    float2 steep = deep.y * v.toward() + steps.y * v.stepToward();
    if (share < thinnest)
    {
        share = thinnest;
        steep = 0.0;
    }
    float sags = 1.0 - (1.0 - gap_share) * smoothstep(0.0, 1.0, v.gap());
    // It rises again away from there.
    float2 sag_steep = (1.0 - gap_share) * 6.0 * v.gap() * (1.0 - v.gap()) / skin_gap_reach * v.fromGap();
    steep = steep * sags + share * sag_steep;
    share *= sags;
    found.beside = full * deep.x * sags;
    spot.share = share;
    spot.depth = full * share;
    found.full = full;
    found.share = share;
    found.depth = spot.depth;
    found.slots = ground.slots_by_sheet != nullptr ? ground.slots_by_sheet[sheet] : no_slot;
    LooseTiles tiles = tilesAt(ground, sheet, found.slots, clamp(local, 0.0, ground.size), eye.xz);
    float pressed = tiles.touched ? evenedOut(tiles.readDrawn(ground, spot.depth, false).x, evenedAt(ground, sheet, local, away)) : 0.0;
    found.height = meshHeight(spot, max(spot.depth + pressed, 0.0));
    found.slope = v.slope() + share * fullSlope(bed, sheet, local, uneven_left, full) + full * steep;
    return found;
}

// How it goes round an edge of its own mesh, in and under: how far it stands out at most and of how high it is there; the
// most and how much less by a wall, m.
static const float round_out = 0.08;
static const float round_out_share = 0.55;
// However much it sticks. The first must match `skin_wraps_most` in src/renderer/LooseGround.zig.
static const float round_most = 0.25;
// How much has to lie there for it to stand out in full, m, and how late it begins to: a thin layer ends flush with what it
// lies on. It hangs down no farther than this times as far as it stands out.
static const float round_grown = 0.3;
static const float round_grows = 1.6;
static const float round_hangs_by_out = 1.3;
static const float round_out_share_most = 1.0;
static const float round_into_wall = 0.02;
// How far it goes in over the next floor at a gap, m, past its middle.
static const float round_into_gap = 0.012;
// How far it sinks into one, of how wide that is, m more, and of what lies there at most.
static const float round_sinks = 0.6;
static const float round_sinks_more = 0.02;
static const float round_sinks_share = 0.5;
// How far it hangs down under the edge at least and at most, m, and the last of how much lies there.
static const float round_hangs_least = 0.004;
static const float round_hangs = 0.09;
static const float round_hangs_share = 0.2;
// Waves to 1 m of an edge: how far it stands out, and how far it hangs down.
static const float round_waves = 2.3;
static const float2 round_ragged = float2(4.1, 6.2);

// How high the farthest out of it is, of how high it lies there, and how far out the lowest of it is, of how far it stands out.
static const float round_middle = 0.3;
static const float round_lowest = 0.45;
// How much higher than its lowest it meets the side of what it lies on, of how far it hangs down, and how far it goes in there, m.
static const float round_meets = 0.45;
public static const float round_closes = 0.004;
// How far round the farthest out and the lowest of it are, and how full it is between them, below 1 for more than a round.
static const float round_out_at = 0.4;
static const float round_lowest_at = 0.75;
static const float round_fullness = 0.85;
// The most that it falls by going on as steep as its top, of how high it is over its farthest out.
static const float round_falls_most = 0.8;

// A section through it: from the top round to its lowest, and from there back up to the side of what it lies on.
public struct SkinRound
{
    public float height;
    public float out_;
    public float hangs;
    // How much lower than right at the edge it is at its farthest out if it only goes on as steep as its top does, m.
    public float falls;

    // How far out, and how high over the floor, `share` of the way round.
    public float2 at(float share)
    {
        const float quarter = 0.5 * 3.14159265;
        float middle = round_middle * height;
        float lowest = round_lowest * out_;
        if (share < round_out_at)
        {
            float angle = share / round_out_at * quarter;
            return float2(out_ * sin(angle), middle + falls * (1.0 - sin(angle)) + (height - middle - falls) * cos(angle));
        }
        if (share < round_lowest_at)
        {
            float angle = (share - round_out_at) / (round_lowest_at - round_out_at) * quarter;
            return float2(lowest + (out_ - lowest) * pow(max(cos(angle), 0.0), round_fullness), middle - (middle + hangs) * pow(max(sin(angle), 0.0), round_fullness));
        }
        float angle = min((share - round_lowest_at) / (1.0 - round_lowest_at), 1.0) * quarter;
        return float2(lowest - (lowest + round_closes) * sin(angle), hangs * (round_meets * (1.0 - cos(angle)) - 1.0));
    }

    // From how far out to how far there is some of it at the height `y` over the floor, m; none where the second is not more.
    public float2 rangeAt(float y)
    {
        if (y >= height || y <= -hangs)
            return float2(0.0, -1.0);
        float middle = round_middle * height;
        if (y >= middle)
        {
            // The angle that `at` has this height at.
            float left = height - middle - falls;
            float angle = acos(clamp((y - middle - falls) / max(length(float2(left, falls)), 1e-5), -1.0, 1.0)) - atan2(falls, max(left, 1e-5));
            return float2(0.0, out_ * sin(clamp(angle, 0.0, 0.5 * 3.14159265)));
        }
        float lowest = round_lowest * out_;
        float deep = pow(saturate((middle - y) / max(middle + hangs, 1e-5)), 1.0 / round_fullness);
        float far = lowest + (out_ - lowest) * pow(saturate(1.0 - deep * deep), 0.5 * round_fullness);
        float under = saturate(1.0 - (y + hangs) / max(round_meets * hangs, 1e-5));
        return float2(under > 0.0 ? max(lowest - (lowest + round_closes) * sqrt(saturate(1.0 - under * under)), 0.0) : 0.0, far);
    }
};

// Where the light of what is below `edge` is to be read, world x and z, `out_` being away from its floor, and shorter near a gap.
public float2 skinLightBelow(LooseBed bed, float2 edge, float2 out_)
{
    return edge + out_ * skin_light_past * bed.spacing;
}

// How much of that light there is at the height `y` over the floor, m; the rest is that of its top.
public float skinLitBelow(SkinRound round_, float y)
{
    return smoothstep(round_light.x, round_light.y, (round_.height - y) / max(round_.height + round_.hangs, 1e-4));
}

// An edge that drops more is no mere step, m: `deep_from` in src/renderer/LooseGroundSkinMaker.zig.
static const float skin_deep_from = 0.35;

// By how much less it stands out and hangs down in places, where it is as wavy as a rule, and at most.
static const float2 round_wavers = float2(0.45, 0.7);
static const float round_wavers_most = 0.9;

// At a ring, whose corner of the top is `at`.
public SkinRound skinRoundAt(LooseBed bed, SkinRing ring, float3 at, SkinTop top)
{
    float overhang = bed.overhang;
    float height = max(top.height, 0.0);
    float2 wide = noisePairAt(at * round_waves, 0.0);
    float ragged = 0.65 * noisePairAt(at.zyx * round_ragged.x, 0.0).x + 0.35 * noisePairAt(at * round_ragged.y, 0.0).x;
    float2 less = min(round_wavers * wavinessBy(bed, wide.y), round_wavers_most) * smoothstep(0.15, 0.85, float2(1.0 - wide.x, 1.0 - ragged));
    // What lies on the next floor covers it as high as it reaches there.
    float level = lerp(top.beside, top.full, smoothstep(skin_deep_from - 0.05, skin_deep_from, ring.over()));
    float free = saturate((height + ring.over() - level) / max(rim_share * top.full, 1e-3));
    SkinRound found;
    found.height = height;
    found.out_ = min(min(round_out * overhang, round_most), min(round_out_share * overhang, round_out_share_most) * height) * pow(saturate(top.full / round_grown), round_grows) * (1.0 - less.x) * free;
    found.hangs = round_hangs_least + min(min(round_hangs * overhang, round_most - round_hangs_least), round_hangs_share * overhang * top.full) * free;
    // The waves last, or it would hang down in a straight line wherever how far it stands out is the least.
    found.hangs = min(found.hangs, round_hangs_by_out * found.out_) * (1.0 - less.y) * ring.wraps();
    found.out_ *= ring.wraps();
    float gap = ring.gap();
    found.out_ = lerp(found.out_, 0.5 * ring.width() + round_into_gap, gap);
    // Not into what lies on a floor that is hardly higher, which it is as high as there.
    float rise = ring.over();
    float into = rise > 0.0 ? round_into_wall * smoothstep(0.7, 1.2, rise / max(top.full, 1e-3)) : round_into_wall;
    found.out_ = lerp(found.out_, into * ring.wraps(), ring.wall());
    found.hangs = lerp(found.hangs, min(round_sinks * ring.width() + round_sinks_more, round_sinks_share * top.full), gap);
    found.hangs = lerp(found.hangs, round_hangs_least, ring.wall());
    // Next to nothing has no side.
    float left = saturate(height / loose_thin);
    found.out_ *= left;
    found.hangs *= left;
    found.falls = clamp(-dot(top.slope, ring.out_()) * found.out_, 0.0, round_falls_most * (1.0 - round_middle) * height);
    return found;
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
// `LooseGround.Lip.room_most` in src/renderer/LooseGround.zig, m.
static const float lip_room_most = 0.2;
// So near something in its way it stops, m.
static const float lip_free_least = 0.004;
// What is left between a hole and its outside falls if it is thinner, m.
static const float lip_least = 0.02;
// At how many spots it is looked for whether a part of it still hangs on the rest.
static const uint lip_hangs_on = 4;
// How far in over the floor that rest is, m: slivers right at the edge hold nothing.
static const float lip_root = 0.06;
// How steeply snow gets higher from the edge on at most: without that, one sees through its crest over a hole.
static const float lip_rises = 0.5;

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

    // How deep inside of it a spot is that is `past` m past the ledge, that way, and at the height `y`, m, below 0 outside.
    public float inside(float past, float y)
    {
        float share = (edge.y + high - y) / max(high + hangs, 1e-4);
        return share <= 0.0 || share >= 1.0 ? -1.0 : outAt(share) - past;
    }
};

// `LooseGround.Lip` in src/renderer/LooseGround.zig, `local` m from the corner of `sheet`. All that a lip's shape comes
// from is blended between samples, so that two pieces of it that meet are the same there.
float4 lipSample(LooseBed bed, uint sheet, float2 local)
{
    return textures[NonUniformResourceIndex(bed.lips)].SampleLevel(clamp_sampler, sheetPlace(bed, sheet, local), 0.0);
}

// The lip at a ledge `local` m from the corner of `sheet`, over the floor at the world height `floor_`, with `high` m on it.
public LooseLip lipAt(LooseBed bed, uint sheet, float2 local, float floor_, float high)
{
    float4 known = lipSample(bed, sheet, local);
    float2 room = known.zw * lip_room_most;
    float points = length(known.xy);
    LooseLip found;
    float2 at = bed.sheets[sheet].corner + local;
    found.edge = float3(at.x, floor_, at.y);
    found.out_ = known.xy / max(points, 1e-3);
    found.high = high;
    float wide = noisePairAt(found.edge * lip_waves.x, 0.0).x;
    float torn = noisePairAt(found.edge.zyx * lip_waves.y, 0.0).x;
    float full = min(lip_out, lip_out_share * high) * (0.45 + 1.1 * wide) * smoothstep(0.0, 0.5, points);
    // Toward a wall it ends as round as it stands out.
    float left = saturate(room.x / max(full, 1e-4));
    float ends = sqrt(left * (2.0 - left));
    found.far = min(full * ends, max(room.y - lip_free_least, 0.0));
    found.hangs = lip_hangs * ends * saturate(high / lip_hangs_full) * clamp(1.6 * wide * wide + 0.8 * (torn - 0.3), 0.12, 1.0);
    return found;
}

// What is at a spot near an edge: `is_solid` with how `deep` in, m, or not, and then by which tunnel, if any.
public struct EdgeSpot
{
    public bool is_solid;
    // Whether it is under the floor, where there is none of it.
    public bool is_past;
    public float deep;
    public bool is_cut;
    // Toward the middle of that tunnel, unit length, and half its width, m.
    public float3 inward;
    public float half_width;
};

// What is near an edge as a solid: what lies on the floor, what wraps round from there, and what is cut out of both.
public interface INearEdge
{
    public EdgeSpot look(float3 at);
};

// Whether a spot is inside of a tunnel or less than `least` m off, and which one's. Not under what stays on the floor,
// which is at `floor_`, `high` m deep.
bool cutAt(LooseGround* ground, float3 at, float floor_, float high, bool on_floor, float least, float3 eye, inout EdgeSpot spot)
{
    uint bucket = tunnelBucket(at.xz);
    uint end = ground.tunnel_starts[bucket + 1];
    for (uint i = ground.tunnel_starts[bucket]; i < end; i++)
    {
        LooseTunnel tunnel = ground.tunnels[ground.tunnels_near[i]];
        InTunnel found = inTunnel(tunnel, at, eye);
        if (found.off >= least || (on_floor && at.y < floor_ + tunnelBed(tunnel, at, floor_, high)))
            continue;
        spot.inward = -found.out_;
        spot.half_width = tunnel.half_width;
        return true;
    }
    return false;
}

// Whether a tunnel cuts off a spot that hangs past an edge from what it hangs on, which falls then: looked for all the
// way back to that, first up, for all below a hole to fall alike. `out_` is away from the edge, unit length.
bool isCutOff(LooseGround* ground, float3 at, float3 edge, float2 out_, float high, float3 eye, inout EdgeSpot spot)
{
    float3 root = float3(edge.x - out_.x * lip_root, clamp(at.y, edge.y + 0.15 * high, edge.y + high), edge.z - out_.y * lip_root);
    for (uint i = 0; i < lip_hangs_on; i++)
    {
        if (cutAt(ground, lerp(float3(at.x, root.y, at.z), root, float(i) / float(lip_hangs_on - 1)), edge.y, high, false, 0.0, eye, spot))
            return true;
    }
    return false;
}

// How far to either side what hangs past an edge of a sheet's own mesh holds on, m.
static const float skin_holds_on = 0.06;

// What is near an edge of a sheet's own mesh, as if that went on straight.
public struct SkinNear : INearEdge
{
    public LooseGround* ground;
    // Where the floor ends nearest, world, and away from it, unit length.
    public float3 edge;
    public float2 out_;
    public SkinRound round_;
    // Of what lies right at the edge and would far from it, m.
    public float depth;
    public float full;
    public float3 eye;

    // How high it lies `inside` m in from the edge, m.
    float heightAt(float inside)
    {
        float least = saturate(depth / max(full, 1e-4));
        float reach = min(ledge_least + ledge_slope * full, ledge_most);
        return round_.height + full * (1.0 - least) * (1.0 - pow(1.0 - saturate(inside / reach), max(2.0 - 1.5 * least, 1.05)));
    }

    public EdgeSpot look(float3 at)
    {
        EdgeSpot spot;
        spot.is_past = false;
        spot.is_cut = false;
        spot.inward = float3(0.0, 1.0, 0.0);
        spot.half_width = 1.0;
        float past = dot(at.xz - edge.xz, out_);
        float over = at.y - edge.y;
        bool on_floor = past <= 0.0;
        if (on_floor)
        {
            float top = heightAt(-past);
            spot.is_past = over < 0.0;
            spot.is_solid = over > 0.0 && over < top;
            spot.deep = max(min(top - over, -past), 0.0);
        }
        else
        {
            float2 range = round_.rangeAt(over);
            spot.is_solid = past >= range.x && past < range.y;
            spot.deep = 0.0;
        }
        if (!spot.is_solid && spot.is_past)
            return spot;
        // As wide as over the floor: it is thick, and any wider there would be a step round the hole.
        spot.is_cut = cutAt(ground, at, edge.y, round_.height, on_floor, 0.0, eye, spot);
        // Beside what lies on the floor it holds on to that all round a hole. What hangs under it holds on sideways, too:
        // it falls only where holes leave it nothing to either side.
        if (!on_floor && over < 0.0 && !spot.is_cut)
        {
            float3 side = float3(-out_.y, 0.0, out_.x) * skin_holds_on;
            EdgeSpot beside = spot;
            spot.is_cut = isCutOff(ground, at + side, edge + side, out_, round_.height, eye, beside) && isCutOff(ground, at - side, edge - side, out_, round_.height, eye, beside) && isCutOff(ground, at, edge, out_, round_.height, eye, spot);
        }
        spot.is_solid = spot.is_solid && !spot.is_cut;
        return spot;
    }
};

// What is near a ledge: the lip there as a solid, what lies on the floor before it, and what is cut out of both.
public struct LipNear : INearEdge
{
    LooseGround* ground;
    uint sheet;
    // Where it was made, m from the sheet's corner; `LooseSpot.insides` there, and the way out by each.
    float2 local;
    float2 insides;
    float2 outs[2];
    // How high the ground is at the ledge, m.
    float high;
    float3 eye;

    public EdgeSpot look(float3 at)
    {
        EdgeSpot spot;
        spot.is_solid = false;
        spot.is_past = false;
        spot.deep = 0.0;
        spot.is_cut = false;
        spot.inward = float3(0.0, 1.0, 0.0);
        spot.half_width = 1.0;
        LooseBed bed = ground.bed;
        float2 there = at.xz - bed.sheets[sheet].corner;
        float2 inside = insides - float2(dot(outs[0], there - local), dot(outs[1], there - local));
        uint line = inside.x < inside.y ? 0 : 1;
        float past = max(-inside[line], 0.0);
        // Back to the ledge, the way the lip goes out from there.
        float2 way = lipSample(bed, sheet, there - outs[line] * past).xy;
        way /= max(length(way), 1e-3);
        float far = past / max(dot(way, outs[line]), 0.4);
        float2 edge = there - way * far;
        float floor_ = bed.sheets[sheet].base + textures[NonUniformResourceIndex(bed.floors)].SampleLevel(clamp_sampler, sheetPlace(bed, sheet, edge), 0.0).x;
        bool on_floor = inside[line] >= 0.0;
        LooseLip shape = lipAt(bed, sheet, edge, floor_, high);
        if (on_floor)
        {
            spot.is_past = at.y < floor_;
            spot.deep = min(at.y - floor_, floor_ + high + lip_rises * inside[line] - at.y);
        }
        else
            spot.deep = shape.inside(far, at.y);
        spot.is_cut = cutAt(ground, at, floor_, high, on_floor, on_floor ? 0.0 : max(lip_least - max(spot.deep, 0.0), 0.0), eye, spot);
        if (!on_floor && !spot.is_cut)
            spot.is_cut = isCutOff(ground, at, shape.edge, way, high, eye, spot);
        spot.is_solid = spot.deep > 0.0 && !spot.is_cut;
        return spot;
    }
};

public LipNear lipNear(LooseGround* ground, uint sheet, float2 local, float high, float3 eye)
{
    // Lines are straight, and samples this far apart know them.
    const float apart = 0.02;
    LipNear near;
    near.ground = ground;
    near.sheet = sheet;
    near.local = local;
    near.high = high;
    near.eye = eye;
    near.insides = insidesAt(ground.bed, sheet, local);
    float2 right = insidesAt(ground.bed, sheet, local + float2(apart, 0.0)) - insidesAt(ground.bed, sheet, local - float2(apart, 0.0));
    float2 down = insidesAt(ground.bed, sheet, local + float2(0.0, apart)) - insidesAt(ground.bed, sheet, local - float2(0.0, apart));
    for (uint i = 0; i < 2; i++)
    {
        float2 out_ = -float2(right[i], down[i]);
        near.outs[i] = out_ / max(length(out_), 1e-6);
    }
    return near;
}

// `LooseSpot.insides` alone.
float2 insidesAt(LooseBed bed, uint sheet, float2 local)
{
    float2 place = sheetPlace(bed, sheet, local);
    return ledge_over + float2(
        textures[NonUniformResourceIndex(bed.floors)].SampleLevel(clamp_sampler, place, 0.0).y,
        textures[NonUniformResourceIndex(bed.cliffs)].SampleLevel(clamp_sampler, place, 0.0).z);
}

// Whether any tunnel comes within `reach` m of `at`.
public bool isTunnelNear(LooseGround* ground, float3 at, float reach, float3 eye)
{
    if (ground.tunnels == nullptr)
        return false;
    uint bucket = tunnelBucket(at.xz);
    uint end = ground.tunnel_starts[bucket + 1];
    for (uint i = ground.tunnel_starts[bucket]; i < end; i++)
    {
        LooseTunnel tunnel = ground.tunnels[ground.tunnels_near[i]];
        float3 way = tunnel.to - tunnel.from;
        float share = saturate(dot(at - tunnel.from, way) / max(dot(way, way), 1e-8));
        if (distance(at, tunnel.from + way * share) < tunnel.half_width + reach)
            return true;
    }
    return false;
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
            found = laidOver(smoothly ? readLooseSmoothly(ground.drawn, coarse_at) : readLoose(ground.drawn, coarse_at), coarse_since * reaches) * (1.0 - share);
        if (fine != no_slot && share > 0.0)
            found += laidOver(smoothly ? readLooseSmoothly(ground.drawn, fine_at) : readLoose(ground.drawn, fine_at), fine_since * reaches) * share;
        return found;
    }

    public float4 read(uint image, bool smoothly)
    {
        float4 found = float4(0.0);
        if (coarse != no_slot && share < 1.0)
            found = (smoothly ? readLooseSmoothly(image, coarse_at) : readLoose(image, coarse_at)) * (1.0 - share);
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
    return tilesAt(ground, sheet, slots, local, eye, 0.0);
}

// Between how many fine cells lying between two looks at them the coarse ones, each about the middle of those, show instead.
static const float2 fine_cells_most = float2(0.7, 3.0);

// The same for looks that are `apart`, m.
public LooseTiles tilesAt(LooseGround* ground, uint sheet, uint slots, float2 local, float2 eye, float apart)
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
        at.share *= 1.0 - smoothstep(fine_cells_most.x, fine_cells_most.y, apart * float(tile_cells) / ground.part_size);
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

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
public static const int slots_per_row = 52;
public static const int slot_side = 36;
public static const int block_cells = 8;
// Must match `tile_cells` in src/renderer/LooseGroundTiles.zig.
public static const int tile_cells = 32;
// Cells of the tiles beside it that a tile's place has round its own.
public static const int slot_edge = 2;
public static const int blocks_per_side = tile_cells / block_cells;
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
    uint padding;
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

// Must match `GpuGround` in src/renderer/vulkan/LooseGroundSim.zig.
public struct LooseGround
{
    public LooseBed bed;
    public LoosePatch* patches;
    // For a sheet with tiles: the slot of that for all of it, and those of its fine parts, row by row.
    uint* slots;
    // Per block of a tile's cells, whether it has anything but untouched ground.
    uint* touched;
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
};

// Ground thinner than this, m, sinks under the floor, which then shows, by up to so much.
static const float loose_thin = 0.012;
static const float loose_hidden = 0.006;
// How far from a ledge it starts to get thin, in its depth there.
static const float ledge_round = 1.3;
static const float ledge_least = 0.02;
static const float ledge_near = 0.03;

// How a spot of a floor lies: heights are over the sheet's base, m.
public struct LooseSpot
{
    public float floor;
    // Of what lies there untouched, and what would if a spot this near a ledge was right at it.
    public float depth;
    public float at_ledge;
    // Below 0 where there is none, as the floor has ended.
    public float inside;
};

// Where a spot of `sheet` is in the images of the sheets, `local` m from its corner.
public float2 sheetPlace(LooseBed bed, uint sheet, float2 local)
{
    float2 first = float2(int2(sheet % sheets_per_row, sheet / sheets_per_row) * sheet_side);
    return (first + 1.5 + local / bed.spacing) * float2(1.0 / float(sheets_per_row * sheet_side), bed.texel_y);
}

public LooseSpot untouchedAt(LooseBed bed, uint sheet, float2 local)
{
    float2 place = sheetPlace(bed, sheet, local);
    float4 floor_ = textures[NonUniformResourceIndex(bed.floors)].SampleLevel(clamp_sampler, place, 0.0);
    float share = textures[NonUniformResourceIndex(bed.shares)].SampleLevel(clamp_sampler, place, 0.0).x;
    LooseSheet of = bed.sheets[sheet];
    float2 at = of.corner + local;
    float3 world = float3(at.x, of.base + floor_.x, at.y);
    // Two sizes of unevenness, turned so that no cell of the noise lines up with a
    // wall, and with the height, so that floors above each other are not alike.
    float3 turned = float3(0.8 * at.x - 0.6 * at.y, 2.3 * world.y, 0.6 * at.x + 0.8 * at.y);
    float uneven = 1.0 - bed.unevenness * (0.75 * noisePairAt(turned * 0.8, 0.0).x + 0.25 * noisePairAt(turned * 2.9 + 17.0, 0.0).x);
    float full = bed.depth * share * uneven;
    if (bed.bare_depth > 0.0 && full > 0.0)
        full = max(full - bed.bare_depth * patchesAt(world, bed.bare_share, bed.bare_seed, 0.0), 0.0);
    // At a ledge it is as thin as makes it meet what lies on the floor below.
    float drop = floor_.w;
    float least = max(full - drop, 0.0);
    float past = 1.0 - saturate(max(floor_.z, 0.0) / (ledge_least + ledge_round * min(full, drop)));
    LooseSpot spot;
    spot.floor = floor_.x;
    spot.depth = lerp(least, full, sqrt(max(1.0 - past * past, 0.0)));
    spot.at_ledge = floor_.z < ledge_near ? least : spot.depth;
    spot.inside = floor_.y;
    return spot;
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
    if (slots == no_slot)
        return at;
    if (ground.fine_to > 0.0)
    {
        float2 away = abs(local + ground.bed.sheets[sheet].corner - eye);
        at.share = 1.0 - smoothstep(ground.fine_from, ground.fine_to, max(away.x, away.y));
    }
    at.coarse = ground.slots[slots];
    float2 cell = local / ground.size * float(tile_cells);
    if (at.coarse != no_slot && at.share < 1.0)
    {
        at.coarse_at = slotPlace(at.coarse, cell);
        at.touched = touchedIn(ground.touched, at.coarse, cell);
    }
    if (at.share <= 0.0)
        return at;
    int2 part = clamp(int2(floor(local / ground.part_size)), 0, int(ground.parts) - 1);
    at.fine = ground.slots[slots + 1 + uint(part.y) * ground.parts + uint(part.x)];
    if (at.fine == no_slot)
        return at;
    cell = (local / ground.part_size - float2(part)) * float(tile_cells);
    at.fine_at = slotPlace(at.fine, cell);
    at.touched = at.touched || touchedIn(ground.touched, at.fine, cell);
    return at;
}

// How large cells are where `share` of the fine ones shows, m.
public float cellSize(LooseGround* ground, float share)
{
    return lerp(ground.size, ground.part_size, share) / float(tile_cells);
}

// Where the surface is over the floor, m, `depth` being how much lies there.
public float raisedBy(float depth)
{
    return depth - loose_hidden * (1.0 - smoothstep(0.0, loose_thin, depth));
}

// Loose ground, such as snow or sand, as it is drawn: images of how much
// higher or lower than untouched it lies per cell, coarse for all of it and
// fine around the camera, made by `loose_ground_sim.slang`.

import scene;

// Must match `Patch` in src/renderer/LooseGroundPatches.zig.
public struct LoosePatch
{
    // World x and z.
    public float2 corner;
    public float spacing;
    public float morph_from;
    public float morph_to;
    float padding[3];
};

// Must match `GpuLevel` in src/renderer/vulkan/LooseGroundSim.zig.
public struct LooseLevel
{
    // Repeats of its images per metre along x and z; they wrap around.
    public float2 per_meter;
    public float cell_size;
    // Slots in `textures`: height over untouched in m, how packed, and the
    // height's slope along x and z.
    public uint drawn;
    // Sines of how high the ground stands around, as `Relief` has them.
    public uint even;
    public uint odd;
    // Blocks of cells along x and z, wrapping around as the images do, and
    // whether each has anything but untouched ground.
    uint2 blocks;
    uint* touched;
};

// Must match `GpuGround` in src/renderer/vulkan/LooseGroundSim.zig.
public struct LooseGround
{
    // World x and z of its corner.
    public float2 corner;
    public float2 size;
    public float floor;
    // Where nothing touched it and it is not thinner, m.
    public float depth;
    // Between these distances from the camera, seen from above, the fine level fades out; 0 without one.
    public float fine_from;
    public float fine_to;
    public LooseLevel coarse;
    public LooseLevel fine;
    // The slot of the share of `depth` lying in each place, and its slopes along x and z, per m.
    public uint bed;
    public uint shades;
    uint2 padding;
    // World x, z, and 1 to the place in its light's images; w is unused.
    public float4 lightmap_u;
    public float4 lightmap_v;
    public LoosePatch* patches;
};

// Ground thinner than this, m, sinks under the floor, which then shows, by up to so much.
static const float loose_thin = 0.012;
static const float loose_hidden = 0.006;

public float4 readLoose(uint slot, float2 uv)
{
    return textures[NonUniformResourceIndex(slot)].SampleLevel(material_samplers[0], uv, 0.0);
}

// `readLoose` with a cubic B-spline, for where the cells are so large that
// blending in straight lines shows them. Four texture reads (Sigg and
// Hadwiger, "Fast Third-Order Texture Filtering", 2005).
float4 readLooseSmoothly(uint slot, float2 uv, float2 cells)
{
    float2 at = uv * cells - 0.5;
    float2 low = floor(at);
    float2 f = at - low;
    float2 f2 = f * f;
    float2 f3 = f2 * f;
    float2 w0 = (1.0 - 3.0 * f + 3.0 * f2 - f3) / 6.0;
    float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
    float2 w3 = f3 / 6.0;
    float2 g0 = w0 + w1;
    float2 g1 = 1.0 - g0;
    float2 h0 = (low - 0.5 + w1 / g0) / cells;
    float2 h1 = (low + 1.5 + w3 / g1) / cells;
    return g0.y * (g0.x * readLoose(slot, h0) + g1.x * readLoose(slot, float2(h1.x, h0.y)))
        + g1.y * (g0.x * readLoose(slot, float2(h0.x, h1.y)) + g1.x * readLoose(slot, h1));
}

// How much of the fine level shows at `from_corner`, m from the corner, the camera being at `eye`.
public float fineShare(LooseGround* ground, float2 from_corner, float2 eye)
{
    if (ground.fine_to <= 0.0)
        return 0.0;
    float2 away = abs(from_corner + ground.corner - eye);
    return 1.0 - smoothstep(ground.fine_from, ground.fine_to, max(away.x, away.y));
}

public float4 readBed(LooseGround* ground, float2 from_corner)
{
    return textures[ground.bed].SampleLevel(clamp_sampler, from_corner / ground.size, 0.0);
}

// An image of each level, blended; `smoothly` where a cell of the fine one covers several pixels.
public float4 blendedLoose(uint coarse, uint fine, LooseGround* ground, float2 from_corner, float share, bool smoothly)
{
    float4 read = float4(0.0);
    if (share < 1.0)
        read = readLoose(coarse, from_corner * ground.coarse.per_meter) * (1.0 - share);
    if (share > 0.0 && smoothly)
        read += readLooseSmoothly(fine, from_corner * ground.fine.per_meter, 1.0 / (ground.fine.per_meter * ground.fine.cell_size)) * share;
    else if (share > 0.0)
        read += readLoose(fine, from_corner * ground.fine.per_meter) * share;
    return read;
}

public float4 drawnAt(LooseGround* ground, float2 from_corner, float share, bool smoothly)
{
    return blendedLoose(ground.coarse.drawn, ground.fine.drawn, ground, from_corner, share, smoothly);
}

// Whether anything but untouched ground is in the level's block of cells at `from_corner`.
bool touchedIn(LooseLevel level, float2 from_corner)
{
    uint2 block = min(uint2(frac(from_corner * level.per_meter) * float2(level.blocks)), level.blocks - 1);
    return level.touched[block.y * level.blocks.x + block.x] != 0;
}

// Whether `drawnAt` or a level's horizons can be anything but 0 there.
public bool isTouched(LooseGround* ground, float2 from_corner, float share)
{
    return (share < 1.0 && touchedIn(ground.coarse, from_corner)) || (share > 0.0 && touchedIn(ground.fine, from_corner));
}

// Where the surface is over the floor, m, `depth` being how much lies there.
public float raisedBy(float depth)
{
    return depth - loose_hidden * (1.0 - smoothstep(0.0, loose_thin, depth));
}

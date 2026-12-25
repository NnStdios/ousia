// The copy of the scene glass reads, with its smaller, blurrier levels, in
// two dispatches in place of a blit and a barrier per level, after AMD's
// single-pass downsampler: each group of 16 by 16 threads takes a tile 32
// pixels wide of its first level and halves it five times in shared memory.

// Must match `Constants` in src/renderer/vulkan/GlassChain.zig.
struct ChainConstants
{
    // The scene's colour in `textures`, copied into level `first`, or 0 when
    // level `first` is already written and is read instead.
    uint source;
    // Level `first`, whose tiles the groups take.
    uint first;
    // The last level written.
    uint last;
    // The scene's depth in `textures`, copied into the alpha of level `first`
    // with its colour, so each level also holds how far away its light is from.
    uint depth;
    // Where the groups' tiles start at level `first`: a multiple of `tile`.
    int2 offset;
    // Level 0's size in pixels.
    int2 size;
    // What the smaller levels leave out; see `Cover` in GlassChain.zig.
    float4 fronts[3];
    float3 hidden;
    // Whether they leave anything out, and `coverage` is written.
    uint covers;
};

[[vk::push_constant]]
ConstantBuffer<ChainConstants> chain;

// Bindings must match src/renderer/vulkan/Textures.zig and GlassChain.zig.
[[vk::binding(0, 0)]]
Texture2D textures[];
[[vk::binding(0, 1)]]
[format("rgba16f")]
RWTexture2D<float4> levels[];
// How much of each texel of level 1 and on is left in it: their colour and depth are times this.
[[vk::binding(1, 1)]]
[format("rgba16f")]
RWTexture2D<float4> coverage[];

static const int tile = 32;
static const int threads = tile / 2;

// The level below `first` each thread last made, for the next to halve.
groupshared float4 halved[threads][threads];
groupshared float halved_coverage[threads][threads];

int2 levelSize(uint level)
{
    return max(chain.size >> level, int2(1));
}

// How much of what is at `pixel` of level 0, `stored` deep, is left in the smaller levels.
float leftIn(int2 pixel, float stored)
{
    float4 at = float4(float2(pixel) + 0.5, stored, 1.0);
    float left = 1.0;
    for (uint i = 0; i < 3; i++)
        left *= dot(chain.fronts[i], at) > 0.0 ? 1.0 - chain.hidden[i] : 1.0;
    return left;
}

// A texel of level `first`, as the smaller levels take it, and how much of it is left.
float4 readFirst(int2 pixel, out float left)
{
    int2 inside = min(pixel, levelSize(chain.first) - 1);
    left = 1.0;
    if (chain.source == 0)
    {
        if (chain.covers != 0)
            left = coverage[chain.first - 1][inside].r;
        return levels[chain.first][inside];
    }
    float4 texel = float4(textures[NonUniformResourceIndex(chain.source)].Load(int3(inside, 0)).rgb, textures[NonUniformResourceIndex(chain.depth)].Load(int3(inside, 0)).r);
    if (all(pixel == inside))
        levels[chain.first][pixel] = texel;
    if (chain.covers != 0)
        left = leftIn(inside, texel.a);
    return texel * left;
}

// Writes `texel` of level `level`, `left` of it left in it.
void writeLevel(uint level, int2 pixel, float4 texel, float left)
{
    if (any(pixel >= levelSize(level)))
        return;
    levels[level][pixel] = texel;
    if (chain.covers != 0)
        coverage[level - 1][pixel] = float4(left);
}

[shader("compute")]
[numthreads(threads, threads, 1)]
void computeMain(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    int2 corner = chain.offset + int2(group.xy) * tile;
    int2 at = int2(thread.xy);
    int2 quad = corner + at * 2;
    float4 left;
    float4 sum = readFirst(quad, left.x) + readFirst(quad + int2(1, 0), left.y) + readFirst(quad + int2(0, 1), left.z) + readFirst(quad + int2(1, 1), left.w);
    float4 mean = sum * 0.25;
    float mean_left = dot(left, float4(0.25));
    halved[at.y][at.x] = mean;
    halved_coverage[at.y][at.x] = mean_left;

    uint level = chain.first + 1;
    if (level > chain.last)
        return;
    writeLevel(level, (corner >> 1) + at, mean, mean_left);

    // Each further level is half as wide, made by a quarter of the threads
    // before, from the four texels below it, the last texel of a level
    // standing in for those past its edge.
    int width = threads / 2;
    for (level++; level <= chain.last && width > 0; level++, width /= 2)
    {
        GroupMemoryBarrierWithGroupSync();
        bool active = all(at < width);
        float4 made = float4(0.0);
        float made_left = 0.0;
        if (active)
        {
            int2 below_first = corner >> (level - 1 - chain.first);
            int2 below_last = max(levelSize(level - 1) - 1 - below_first, int2(0));
            int2 low = min(at * 2, below_last);
            int2 high = min(at * 2 + 1, below_last);
            made = 0.25 * (halved[low.y][low.x] + halved[low.y][high.x] + halved[high.y][low.x] + halved[high.y][high.x]);
            made_left = 0.25 * (halved_coverage[low.y][low.x] + halved_coverage[low.y][high.x] + halved_coverage[high.y][low.x] + halved_coverage[high.y][high.x]);
        }
        GroupMemoryBarrierWithGroupSync();
        if (!active)
            continue;
        halved[at.y][at.x] = made;
        halved_coverage[at.y][at.x] = made_left;
        writeLevel(level, (corner >> (level - chain.first)) + at, made, made_left);
    }
}

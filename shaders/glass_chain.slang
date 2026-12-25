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
};

[[vk::push_constant]]
ConstantBuffer<ChainConstants> chain;

// Bindings must match src/renderer/vulkan/Textures.zig and GlassChain.zig.
[[vk::binding(0, 0)]]
Texture2D textures[];
[[vk::binding(0, 1)]]
[format("rgba16f")]
RWTexture2D<float4> levels[];

static const int tile = 32;
static const int threads = tile / 2;

// The level below `first` each thread last made, for the next to halve.
groupshared float4 halved[threads][threads];

int2 levelSize(uint level)
{
    return max(chain.size >> level, int2(1));
}

float4 readFirst(int2 pixel)
{
    int2 inside = min(pixel, levelSize(chain.first) - 1);
    if (chain.source == 0)
        return levels[chain.first][inside];
    float4 texel = float4(textures[NonUniformResourceIndex(chain.source)].Load(int3(inside, 0)).rgb, textures[NonUniformResourceIndex(chain.depth)].Load(int3(inside, 0)).r);
    if (all(pixel == inside))
        levels[chain.first][pixel] = texel;
    return texel;
}

[shader("compute")]
[numthreads(threads, threads, 1)]
void computeMain(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    int2 corner = chain.offset + int2(group.xy) * tile;
    int2 at = int2(thread.xy);
    int2 quad = corner + at * 2;
    float4 sum = readFirst(quad) + readFirst(quad + int2(1, 0)) + readFirst(quad + int2(0, 1)) + readFirst(quad + int2(1, 1));
    float4 mean = sum * 0.25;
    halved[at.y][at.x] = mean;

    uint level = chain.first + 1;
    if (level > chain.last)
        return;
    int2 pixel = (corner >> 1) + at;
    if (all(pixel < levelSize(level)))
        levels[level][pixel] = mean;

    // Each further level is half as wide, made by a quarter of the threads
    // before, from the four texels below it, the last texel of a level
    // standing in for those past its edge.
    int width = threads / 2;
    for (level++; level <= chain.last && width > 0; level++, width /= 2)
    {
        GroupMemoryBarrierWithGroupSync();
        bool active = all(at < width);
        float4 made = float4(0.0);
        if (active)
        {
            int2 below_first = corner >> (level - 1 - chain.first);
            int2 below_last = max(levelSize(level - 1) - 1 - below_first, int2(0));
            int2 child = at * 2;
            made = 0.25 * (halved[min(child.y, below_last.y)][min(child.x, below_last.x)]
                + halved[min(child.y, below_last.y)][min(child.x + 1, below_last.x)]
                + halved[min(child.y + 1, below_last.y)][min(child.x, below_last.x)]
                + halved[min(child.y + 1, below_last.y)][min(child.x + 1, below_last.x)]);
        }
        GroupMemoryBarrierWithGroupSync();
        if (!active)
            continue;
        halved[at.y][at.x] = made;
        int2 made_pixel = (corner >> (level - chain.first)) + at;
        if (all(made_pixel < levelSize(level)))
            levels[level][made_pixel] = made;
    }
}

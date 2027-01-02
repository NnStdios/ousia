// Finds which draws something solid hides, for `HiddenPass`: the farthest depth of each tile of the screen, and what each
// draw's box may reach of them. Depth is reverse, so the farthest is the least.

import scene;

// Must match `tile_size` in src/renderer/vulkan/HiddenPass.zig.
static const uint tile_size = 8;
// Must match `levels` there. Of each the tiles are twice as large as of the one before.
static const uint levels = 6;
// The most tiles a box is compared with, each way.
static const int tiles_most = 4;

// Must match `Box` in src/renderer/vulkan/HiddenPass.zig.
struct HiddenBox
{
    float3 low;
    float padding0;
    float3 high;
    float padding1;
};

// Must match `Draw` there, which begins as `vk.DrawIndexedIndirectCommand`.
struct HiddenDraw
{
    uint index_count;
    uint instance_count;
    uint first_index;
    int vertex_offset;
    uint first_instance;
    uint box;
};

// Must match `View` there.
struct HiddenView
{
    float4x4 view_projection;
    // Pixels are these times what the camera makes of a point, -1 to 1, plus those.
    float2 pixel_scale;
    float2 pixel_offset;
    // The same of the depth that is stored.
    float depth_scale;
    // Of the depth, in pixels.
    uint width;
    uint height;
    uint padding;
    HiddenBox* boxes;
    HiddenDraw* draws;
    // The draws again, those of hidden boxes without any instance.
    HiddenDraw* kept;
    // Level after level, row by row.
    float* tiles;
};

// Must match `Constants` there.
struct HiddenConstants
{
    HiddenView* view;
    // Among the bindless textures.
    uint depth;
    // Made by `halve`.
    uint level;
    uint draw_count;
};

[[vk::push_constant]]
ConstantBuffer<HiddenConstants> constants;

uint2 tilesAt(HiddenView* view, uint level)
{
    uint size = tile_size << level;
    return (uint2(view.width, view.height) + size - 1) / size;
}

// Where the tiles of `level` start.
uint firstTile(HiddenView* view, uint level)
{
    uint first = 0;
    for (uint i = 0; i < level; i++)
    {
        uint2 count = tilesAt(view, i);
        first += count.x * count.y;
    }
    return first;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void reduce(uint3 tile : SV_DispatchThreadID)
{
    HiddenView* view = constants.view;
    uint2 count = tilesAt(view, 0);
    if (any(tile.xy >= count))
        return;
    Texture2D depth = textures[constants.depth];
    uint2 last = uint2(view.width, view.height) - 1;
    float farthest = 1.0;
    for (uint y = 0; y < tile_size; y++)
        for (uint x = 0; x < tile_size; x++)
            farthest = min(farthest, depth.Load(int3(min(tile.xy * tile_size + uint2(x, y), last), 0)).x);
    view.tiles[tile.y * count.x + tile.x] = farthest;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void halve(uint3 tile : SV_DispatchThreadID)
{
    HiddenView* view = constants.view;
    uint2 count = tilesAt(view, constants.level);
    if (any(tile.xy >= count))
        return;
    uint2 from = tilesAt(view, constants.level - 1);
    uint first = firstTile(view, constants.level - 1);
    float farthest = 1.0;
    for (uint i = 0; i < 4; i++)
    {
        uint2 at = min(tile.xy * 2 + uint2(i & 1, i >> 1), from - 1);
        farthest = min(farthest, view.tiles[first + at.y * from.x + at.x]);
    }
    view.tiles[first + from.x * from.y + tile.y * count.x + tile.x] = farthest;
}

bool isHidden(HiddenView* view, HiddenBox box)
{
    float2 low = float2(1e30);
    float2 high = float2(-1e30);
    float nearest = 0.0;
    for (uint i = 0; i < 8; i++)
    {
        float3 corner = float3((i & 1) != 0 ? box.high.x : box.low.x, (i & 2) != 0 ? box.high.y : box.low.y, (i & 4) != 0 ? box.high.z : box.low.z);
        float4 clip = mul(float4(corner, 1.0), view.view_projection);
        // Beside or behind the eye, where it has no place on the screen.
        if (clip.w < 1e-3 || clip.z > clip.w)
            return false;
        float2 pixel = clip.xy / clip.w * view.pixel_scale + view.pixel_offset;
        low = min(low, pixel);
        high = max(high, pixel);
        nearest = max(nearest, clip.z / clip.w * view.depth_scale);
    }
    float2 size = float2(view.width, view.height);
    if (any(high < 0.0) || any(low > size))
        return true;
    int2 first = int2(clamp(low, 0.0, size - 1.0)) / int(tile_size);
    int2 last = int2(clamp(high, 0.0, size - 1.0)) / int(tile_size);
    for (uint level = 0; level < levels; level++)
    {
        if (all(last - first < tiles_most))
        {
            uint at = firstTile(view, level);
            uint across = tilesAt(view, level).x;
            for (int y = first.y; y <= last.y; y++)
                for (int x = first.x; x <= last.x; x++)
                    if (view.tiles[at + uint(y) * across + uint(x)] <= nearest)
                        return false;
            return true;
        }
        first >>= 1;
        last >>= 1;
    }
    return false;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void test(uint3 at : SV_DispatchThreadID)
{
    if (at.x >= constants.draw_count)
        return;
    HiddenView* view = constants.view;
    HiddenDraw draw = view.draws[at.x];
    if (isHidden(view, view.boxes[draw.box]))
        draw.instance_count = 0;
    view.kept[at.x] = draw;
}

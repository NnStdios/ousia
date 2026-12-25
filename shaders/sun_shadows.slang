// How much of a sun's light reaches a point: its shadow maps, square levels
// around the camera (`SunShadowLevels`), each with a layer of what stands
// still and one of what moves. Filtered over a fixed pattern of comparisons,
// so nothing is noisy and nothing is kept between frames.

// Must match `SunShadowLevels.levels_max`, `tiles_per_side`, `border`, and
// `blend_width` in src/renderer/SunShadowLevels.zig.
static const uint sun_shadow_levels_max = 4;
static const uint moving_tiles_per_side = 16;
static const float border = 1.0 / 16.0;
static const float blend_width = 1.0 / 16.0;

// Whether the scene has shadow maps; without them its suns light it as if
// they cast none. Compute nothing from it but branches, so it can be made a
// plain constant (`frozen` in src/renderer/vulkan/spirv.zig). Must match `sun_shadows_constant` in src/renderer/vulkan/Pipeline.zig.
[[vk::constant_id(0)]]
public const bool sun_shadows_on = false;

// Must match `GpuLevel` in src/renderer/vulkan/SunShadowPass.zig.
public struct SunShadowLevel
{
    // The dot products of (world point, 1) with these are its place in the
    // level, 0 to 1, and its depth, 1 nearest the sun.
    public float4 to_u;
    public float4 to_v;
    public float4 to_depth;
    // In the world, m.
    public float pixel_size;
    public float depth_per_meter;
    // Added to every depth, for how coarsely the maps store them.
    public float depth_bias;
    // As a share of the level.
    public float pixel_uv;
    // A bit per tile a moving thing may shade.
    public uint moving_tiles[8];
};

// Must match `GpuShadow` in src/renderer/vulkan/SunShadowPass.zig.
public struct SunShadow
{
    public SunShadowLevel levels[sun_shadow_levels_max];
    // 0 while the sun lights nothing.
    public uint level_count;
    // Slots in `shadow_maps`.
    public uint static_map;
    public uint moving_map;
    // 1 when the world reaches past the last level, at whose edge the shadow then fades out.
    public uint fades;
};

// Bindings must match src/renderer/vulkan/Textures.zig.
[[vk::binding(5, 0)]]
Texture2DArray<float> shadow_maps[];
[[vk::binding(6, 0)]]
SamplerComparisonState shadow_sampler;

// How far along its face a point is moved off it, in pixels, and how much
// nearer the sun it is taken to be, in pixels times the slope, against
// surfaces shading themselves.
public static const float normal_offset = 1.5;
public static const float slope_bias = 1.0;
public static const float slope_max = 2.0;

// Where to compare along one axis, in pixels from the nearest pixel corner's
// lower pixel, and how much each counts: a tent over 2 to 8 pixels, each
// comparison covering two of them (Castano, "Shadow Mapping Summary", 2013).
struct Kernel
{
    float4 offsets;
    float4 weights;
};

// `s` is how far between two pixels the point lies, 0 to 1.
Kernel tent<let count : int>(float s)
{
    Kernel k;
    if (count == 1)
    {
        k.weights = float4(1.0, 0.0, 0.0, 0.0);
        k.offsets = float4(s, 0.0, 0.0, 0.0);
    }
    else if (count == 2)
    {
        k.weights = float4(3.0 - 2.0 * s, 1.0 + 2.0 * s, 0.0, 0.0) / 4.0;
        k.offsets = float4((2.0 - s) / (3.0 - 2.0 * s) - 1.0, s / (1.0 + 2.0 * s) + 1.0, 0.0, 0.0);
    }
    else if (count == 3)
    {
        k.weights = float4(4.0 - 3.0 * s, 7.0, 1.0 + 3.0 * s, 0.0) / 12.0;
        k.offsets = float4((3.0 - 2.0 * s) / (4.0 - 3.0 * s) - 2.0, (3.0 + s) / 7.0, s / (1.0 + 3.0 * s) + 2.0, 0.0);
    }
    else
    {
        k.weights = float4(6.0 - 5.0 * s, 28.0 - 11.0 * s, 17.0 + 11.0 * s, 1.0 + 5.0 * s) / 52.0;
        k.offsets = float4((5.0 - 4.0 * s) / (6.0 - 5.0 * s) - 3.0, (16.0 - 4.0 * s) / (28.0 - 11.0 * s) - 1.0, (7.0 * s + 5.0) / (17.0 + 11.0 * s) + 1.0, s / (1.0 + 5.0 * s) + 3.0);
    }
    return k;
}

// Unrolled for each size: looping over a `count` read at run time was about 0.09 ms
// slower at 1920x1080 on an RTX 3060.
float tentFiltered<let count : int>(uint map, uint layer, float2 uv, float depth, float pixel_uv)
{
    float2 pixels = uv / pixel_uv + 0.5;
    float2 corner = floor(pixels);
    float2 s = pixels - corner;
    Kernel x = tent<count>(s.x);
    Kernel y = tent<count>(s.y);
    float2 first = (corner - 0.5) * pixel_uv;
    float sum = 0.0;
    [ForceUnroll]
    for (int row = 0; row < count; row++)
    {
        [ForceUnroll]
        for (int column = 0; column < count; column++)
        {
            float2 at = first + float2(x.offsets[column], y.offsets[row]) * pixel_uv;
            sum += x.weights[column] * y.weights[row] * shadow_maps[map].SampleCmpLevelZero(shadow_sampler, float3(at, float(layer)), depth);
        }
    }
    return sum;
}

// The share of the filter around `uv` in layer `layer` of `map` that holds
// nothing nearer the light than `depth`.
public float filtered(uint map, uint layer, float2 uv, float depth, float pixel_uv, uint filter)
{
    switch (filter)
    {
    case 0: return tentFiltered<1>(map, layer, uv, depth, pixel_uv);
    case 1: return tentFiltered<2>(map, layer, uv, depth, pixel_uv);
    case 2: return tentFiltered<3>(map, layer, uv, depth, pixel_uv);
    default: return tentFiltered<4>(map, layer, uv, depth, pixel_uv);
    }
}

float2 placeIn(SunShadowLevel* level, float3 world)
{
    float4 point = float4(world, 1.0);
    return float2(dot(point, level.to_u), dot(point, level.to_v));
}

float levelVisibility(SunShadow* shadow, uint index, float3 world, float3 face_normal, float cosine, uint filter, bool moving)
{
    SunShadowLevel* level = &shadow.levels[index];
    float sine = sqrt(saturate(1.0 - cosine * cosine));
    float slope = min(sine / max(cosine, 1e-3), slope_max);
    float3 off_face = world + face_normal * (level.pixel_size * normal_offset * sine);
    float2 uv = placeIn(level, off_face);
    float depth = saturate(dot(float4(off_face, 1.0), level.to_depth) + level.depth_bias + slope_bias * slope * level.pixel_size * level.depth_per_meter);
    float visibility = filtered(shadow.static_map, index, uv, depth, level.pixel_uv, filter);
    if (moving && visibility > 0.0)
    {
        uint2 tiles = uint2(saturate(uv) * (float(moving_tiles_per_side) - 1e-3));
        uint tile = tiles.y * moving_tiles_per_side + tiles.x;
        // The darker of the two, as a caster in another's soft edge covers much of the same light.
        if ((level.moving_tiles[tile / 32] >> (tile % 32) & 1) != 0)
            visibility = min(visibility, filtered(shadow.moving_map, index, uv, depth, level.pixel_uv, filter));
    }
    return visibility;
}

// How much of the sun's light reaches `world`, 0 to 1, on a surface whose
// real face (no normal map) points along unit `face_normal` and turns
// `cosine` from the sun. `filter` is `SunShadows.filter`; `moving` also
// looks for moving things.
public float sunVisibility(SunShadow* shadow, float3 world, float3 face_normal, float cosine, uint filter, bool moving)
{
    float sum = 0.0;
    float remaining = 1.0;
    for (uint i = 0; i < shadow.level_count && remaining > 0.0; i++)
    {
        float2 uv = placeIn(&shadow.levels[i], world);
        float2 inside = min(uv, 1.0 - uv);
        float edge = min(inside.x, inside.y);
        bool holds_world = i + 1 == shadow.level_count && shadow.fades == 0;
        float share = holds_world ? (edge > 0.0 ? 1.0 : 0.0) : saturate((edge - border) / blend_width);
        if (share <= 0.0)
            continue;
        sum += remaining * share * levelVisibility(shadow, i, world, face_normal, cosine, filter, moving);
        remaining *= 1.0 - share;
    }
    return sum + remaining;
}

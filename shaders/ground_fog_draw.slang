// Draws ground fog over a scene's solid things and sky, up to their depth.
// The vertex stage is `fullscreen.slang`'s.

import ground_fog;
import ground_fogs;
import scene;

// Must match `Constants` in src/renderer/vulkan/GroundFogPass.zig.
struct GroundFogDrawConstants
{
    // A world-space ray to each pixel, one metre deep: its corner, then what
    // a pixel to the right and one down add.
    float3 corner;
    float padding0;
    float3 right;
    float padding1;
    float3 down;
    float padding2;
    float3 camera;
    // A pixel's depth in metres is this over what is stored.
    float depth_scale;
    GroundFogs* fogs;
    // The scene's depth, and what `fragmentHalf` wrote, among the bindless textures.
    uint depth;
    uint half_fog;
    uint half_depth;
    uint padding3;
    // The first and last pixel of the scene, and of what `fragmentHalf` drew.
    int2 last;
    int2 half_first;
    int2 half_last;
};

[[vk::push_constant]]
ConstantBuffer<GroundFogDrawConstants> constants;

// Far enough for what has no depth, the sky.
static const float farthest = 1e6;

// Eight by eight pixels, each value once: -0.5 to 0.5. The same in every
// frame, so it is not seen, where a changing one would crawl.
float evenPattern(uint2 pixel)
{
    uint value = 0;
    for (uint bit = 0; bit < 3; bit++)
    {
        uint x = pixel.x >> bit & 1;
        uint y = pixel.y >> bit & 1;
        value |= ((x ^ y) << 1 | y) << (4 - 2 * bit);
    }
    return (float(value) + 0.5) / 64.0 - 0.5;
}

// Moves smooth `light` by up to half the step between the colours a screen
// with 8 bits can show, against bands.
float3 withoutBands(float3 light, uint2 pixel)
{
    // How much light such a step is, near enough, with sRGB's curve taken as a power.
    float3 step = 2.2 / 255.0 * pow(light, 1.0 - 1.0 / 2.2);
    return max(light + evenPattern(pixel) * step, 0.0);
}

float3 rayTo(float2 pixel)
{
    return constants.corner + pixel.x * constants.right + pixel.y * constants.down;
}

// The fog in front of what is `stored` in the depth, at `pixel`.
GroundFogSeen fogBefore(float2 pixel, float stored)
{
    float3 ray = rayTo(pixel);
    float metres = length(ray);
    float far = stored > 0.0 ? constants.depth_scale / stored : farthest;
    return groundFogsAlong(constants.fogs, constants.camera, ray / metres, far * metres, constants.fogs.steps);
}

// Premultiplied over the scene.
[shader("fragment")]
float4 fragmentWhole(float4 position : SV_Position) : SV_Target
{
    uint2 pixel = uint2(position.xy);
    GroundFogSeen seen = fogBefore(position.xy, textures[constants.depth].Load(int3(pixel, 0)).x);
    return over(seen, pixel);
}

// Premultiplied over the scene.
float4 over(GroundFogSeen seen, uint2 pixel)
{
    if (seen.passed >= 1.0)
        discard;
    return float4(withoutBands(seen.light, pixel), 1.0 - seen.passed);
}

float storedAt(int2 pixel)
{
    return textures[constants.depth].Load(int3(clamp(pixel, int2(0), constants.last), 0)).x;
}

struct HalfOutput
{
    float4 fog : SV_Target0;
    // As the scene stores it.
    float depth : SV_Target1;
};

// Depths this close, as a share of them, are taken as one surface's.
static const float one_surface = 0.05;

// The fog for two by two pixels. Over one surface it is that at their middle,
// whose depth is the mean of theirs, as depth is stored so that it is even
// across a plane. Where surfaces meet it is that of the nearest or the
// farthest pixel, in a checkerboard, so that `fragmentHalved` finds both around.
[shader("fragment")]
HalfOutput fragmentHalf(float4 position : SV_Position)
{
    int2 half_pixel = int2(position.xy);
    int2 first = half_pixel * 2;
    float stored = 0.0;
    float nearest = -1.0;
    float farthest_stored = 2.0;
    int2 nearest_at = first;
    int2 farthest_at = first;
    for (int i = 0; i < 4; i++)
    {
        int2 at = min(first + int2(i & 1, i >> 1), constants.last);
        float its = storedAt(at);
        stored += 0.25 * its;
        if (its > nearest)
        {
            nearest = its;
            nearest_at = at;
        }
        if (its < farthest_stored)
        {
            farthest_stored = its;
            farthest_at = at;
        }
    }
    float2 pixel = float2(first) + 1.0;
    if (nearest - farthest_stored > one_surface * nearest)
    {
        bool near = ((half_pixel.x + half_pixel.y) & 1) == 0;
        stored = near ? nearest : farthest_stored;
        pixel = float2(near ? nearest_at : farthest_at) + 0.5;
    }
    GroundFogSeen seen = fogBefore(pixel, stored);
    return { float4(seen.light, seen.passed), stored };
}

// How much the stored depth changes from one pixel to the next, by the
// neighbour it changes less to, which is of the same surface if either is.
float slope(float own, int2 pixel, int2 way)
{
    float ahead = storedAt(pixel + way) - own;
    float behind = own - storedAt(pixel - way);
    return abs(ahead) < abs(behind) ? ahead : behind;
}

// How far apart depths may be for the fog before them to be taken as the same, m.
static const float same_depth = 0.01;
// As much farther for each m, in haze, which is thin.
static const float same_depth_haze = 0.03;
// The least of a pixel's fog that must come from neighbours that fit.
static const float fitting_min = 0.1;

// Premultiplied over the scene: the fog of the nearest pixels of
// `fragmentHalf` that are of this pixel's surface, or its own where they are not.
[shader("fragment")]
float4 fragmentHalved(float4 position : SV_Position) : SV_Target
{
    int2 pixel = int2(position.xy);
    float own = storedAt(pixel);
    float3 ray = rayTo(position.xy);
    float metres = length(ray);
    float2 span = groundFogsSpan(constants.fogs, constants.camera, ray / metres);
    float far = own > 0.0 ? constants.depth_scale * metres / own : farthest;
    if (min(far, span.y) <= span.x)
        discard;
    // All that lies past the fog has the same fog before it.
    float reach = min(far, span.y);
    float2 slopes = float2(slope(own, pixel, int2(1, 0)), slope(own, pixel, int2(0, 1)));

    float2 place = position.xy * 0.5 - 0.5;
    int2 corner = int2(floor(place));
    float2 share = place - float2(corner);
    float4 fog = float4(0.0);
    float fitting = 0.0;
    for (int i = 0; i < 4; i++)
    {
        int2 way = int2(i & 1, i >> 1);
        int2 at = clamp(corner + way, constants.half_first, constants.half_last);
        // Where this pixel's surface would be there, if it is not seen too flat to say.
        float expected = own + dot(slopes, float2(at) * 2.0 + 1.0 - position.xy);
        float stored = textures[constants.half_depth].Load(int3(at, 0)).x;
        float expected_reach = expected > 0.0 ? min(constants.depth_scale * metres / expected, span.y) : span.y;
        float its_reach = stored > 0.0 ? min(constants.depth_scale * metres / stored, span.y) : span.y;
        bool fits = abs(expected - own) <= one_surface * own && abs(its_reach - expected_reach) <= same_depth + (constants.fogs.haze.density > 0.0 ? same_depth_haze * expected_reach : 0.0);
        float2 weights = lerp(1.0 - share, share, float2(way));
        float weight = fits ? weights.x * weights.y : 0.0;
        fog += weight * textures[constants.half_fog].Load(int3(at, 0));
        fitting += weight;
    }
    if (fitting < fitting_min)
        return over(groundFogsAlong(constants.fogs, constants.camera, ray / metres, reach, constants.fogs.steps), uint2(pixel));
    fog /= fitting;
    return over({ fog.rgb, fog.a }, uint2(pixel));
}

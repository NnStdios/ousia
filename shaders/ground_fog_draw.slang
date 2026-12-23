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
    // The scene's depth, among the bindless textures.
    uint depth;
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
    if (seen.passed >= 1.0)
        discard;
    return float4(withoutBands(seen.light, pixel), 1.0 - seen.passed);
}

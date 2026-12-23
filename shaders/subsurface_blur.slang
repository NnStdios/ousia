// Spreads the light that entered surfaces scattering it inside, from one
// pixel to those around it, by Burley's profile: across the screen, then down
// it, the second pass adding what leaves them to the scene. Every length is
// the material's own, in metres, so the blur is as wide on the surface
// wherever it is seen from. Christensen and Burley, "Approximate Reflectance
// Profiles for Efficient Subsurface Scattering" (Pixar, 2015).

import subsurface;

// Must match `Constants` in src/renderer/vulkan/SubsurfaceBlur.zig.
struct BlurConstants
{
    // Slots in `textures`: `SplitOutput.entering`, or it spread across, and the other two.
    uint light;
    uint shape;
    uint tint;
    // To either side of a pixel, itself in the first.
    uint bins;
    // The pixels nothing was drawn outside, from `xy` up to but not including `zw`.
    int4 area;
    // How many pixels a metre covers at 1 m, the way this pass goes.
    float pixels_per_metre;
    // The most pixels it reaches.
    float reach_max;
};

[[vk::push_constant]]
ConstantBuffer<BlurConstants> blur;

// Must match src/renderer/vulkan/Textures.zig.
[[vk::binding(0, 0)]]
Texture2D textures[];

// The light leaving at `pixel`, reached from along `way`; its alpha the pixel's own.
float4 gathered(int2 pixel, int2 way)
{
    float4 own = textures[blur.light].Load(int3(pixel, 0));
    float z = own.a;
    if (z == 0.0)
        discard;
    float2 shape = textures[blur.shape].Load(int3(pixel, 0)).rg;
    float reach = min(blur_reach * shape.r * blur.pixels_per_metre / z, blur.reach_max);
    if (reach < 1.0)
        return own;

    // No more than there are pixels to read.
    uint bins = min(blur.bins, uint(ceil(reach)));
    float metres = z / blur.pixels_per_metre;
    float3 ratios = unpackRatios(shape.g);
    float3 falloff = surfaceFalloff(shape.r * ratios);
    BinShares shares = binShares(bins, ratios);
    float3 weights = shares.next();
    float3 sum = own.rgb * weights;
    for (uint i = 1; i < bins; i++)
    {
        float3 share = shares.next() * 0.5;
        int offset = int(round(binMiddle(i, bins) * reach));
        for (int side = -1; side <= 1; side += 2)
        {
            int2 at = pixel + way * (offset * side);
            if (any(at < blur.area.xy) || any(at >= blur.area.zw))
                continue;
            float4 light = textures[blur.light].Load(int3(at, 0));
            if (light.a == 0.0)
                continue;
            float3 weight = share * sameSurface(offset * metres, light.a - z, falloff);
            sum += light.rgb * weight;
            weights += weight;
        }
    }
    return float4(sum / weights, z);
}

[shader("fragment")]
float4 fragmentAcross(float4 position : SV_Position) : SV_Target
{
    return gathered(int2(position.xy), int2(1, 0));
}

// Drawn over the scene, adding to it.
[shader("fragment")]
float4 fragmentDown(float4 position : SV_Position) : SV_Target
{
    int2 pixel = int2(position.xy);
    return float4(gathered(pixel, int2(0, 1)).rgb * textures[blur.tint].Load(int3(pixel, 0)).rgb, 1.0);
}

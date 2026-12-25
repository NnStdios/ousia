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

// Light gathered at a pixel.
struct Gathered
{
    float3 light;
    // The pixel's distance along the view, 0 where nothing was drawn.
    float z;
    // From 0, where every pixel within reach may be read, to 1, where many are passed over.
    float sparse;
};

// The light leaving at `pixel`, reached from along `way`. Where many pixels
// are passed over, those in even rows read half of the bins and those in odd
// rows the other half, for half the reads, `aside` of the middle of each, in
// bins; rows are evened out later.
Gathered gathered(int2 pixel, int2 way, float aside)
{
    // Pixels shaded only for their neighbours' derivatives may lie outside, over whatever memory held.
    float4 own = any(pixel < blur.area.xy) || any(pixel >= blur.area.zw) ? float4(0.0) : textures[blur.light].Load(int3(pixel, 0));
    float z = own.a;
    Gathered result = { own.rgb, z, 0.0 };
    if (z == 0.0)
        return result;
    float2 shape = textures[blur.shape].Load(int3(pixel, 0)).rg;
    float reach = min(blur_reach * shape.r * blur.pixels_per_metre / z, blur.reach_max);
    if (reach < 1.0)
        return result;

    // No more than there are pixels to read.
    uint bins = min(blur.bins, uint(ceil(reach)));
    result.sparse = saturate(reach / float(bins) - 1.0);
    bool halved = result.sparse == 1.0;
    uint first = halved ? 1 + (uint(pixel.y) & 1) : 1;
    Bins which = !halved ? Bins.all : first == 1 ? Bins.odd : Bins.even;
    float within = 0.5 + aside * result.sparse;

    float metres = z / blur.pixels_per_metre;
    float3 ratios = unpackRatios(shape.g);
    float3 falloff = surfaceFalloff(shape.r * ratios);
    BinShares shares = binShares(bins, ratios, which);
    float3 weights = shares.nearest;
    float3 sum = own.rgb * weights;
    for (uint i = first; i < bins; i += halved ? 2 : 1)
    {
        // Of both sides together: as much for each, or for each of half the bins.
        float3 share = shares.next() * (halved ? 1.0 : 0.5);
        int offset = int(round(binPlace(i, within, bins) * reach));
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
    result.light = sum / weights;
    return result;
}

// The second pass evens rows out, so pairs of them sample either side of
// the middle of a bin: sampled all at one place, a hard edge is repeated as
// faint lines as far apart as the bins.
[shader("fragment")]
float4 fragmentAcross(float4 position : SV_Position) : SV_Target
{
    int2 pixel = int2(position.xy);
    Gathered across = gathered(pixel, int2(1, 0), (pixel.y & 2) == 0 ? -0.25 : 0.25);
    return float4(across.light, across.z);
}

// How much farther than the pixel beside it, as a share of its distance,
// one may be and be taken for the same surface.
static const float same_surface_step = 0.01;

// Drawn over the scene, adding to it.
[shader("fragment")]
float4 fragmentDown(float4 position : SV_Position) : SV_Target
{
    int2 pixel = int2(position.xy);
    // Half of the way to the other column and row shaded together with this one.
    float2 toward = 0.5 - float2(pixel & 1);
    Gathered down = gathered(pixel, int2(0, 1), -0.5 * toward.x);
    float3 even = down.light + ddx_fine(down.light) * toward.x;
    even += ddy_fine(even) * toward.y;
    bool one_surface = abs(ddx_fine(down.z)) + abs(ddy_fine(down.z)) < same_surface_step * down.z;
    if (down.z == 0.0)
        return float4(0.0);
    float3 light = lerp(down.light, even, one_surface ? down.sparse : 0.0);
    return float4(light * textures[blur.tint].Load(int3(pixel, 0)).rgb, 1.0);
}

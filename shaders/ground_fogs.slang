// The ground fogs a scene shows, as `ground_fog_sim.slang` left them, and
// what they do to any ray through them.

import ground_fog;
import scene;

// Must match `GpuFog` in src/renderer/vulkan/GroundFogPass.zig.
public struct DrawnGroundFog
{
    public GroundFogBox box;
    float padding0;
    public float3 color;
    float padding1;
    // World x and z of the first cell's outer corner.
    public float2 corner;
    // Texture coordinates over metres.
    public float2 per_metre;
    public float cell_size;
    // Slots in `textures`: how much fog there is, after the last step in x
    // and before it in y, and its light.
    public uint drawn;
    public uint light;
    uint padding2;
};

// Must match `GpuHaze` in src/renderer/vulkan/GroundFogPass.zig, and `Haze` in src/renderer/Haze.zig.
public struct DrawnHaze
{
    // Baked round the view, for a scene without a sky.
    public float3 baked_light;
    // Light lost per metre; 0 without haze.
    public float density;
    public float top;
    public float bottom;
    public float slice_height;
    public float cell_size;
    // World x and z of the first cell's outer corner, and texture coordinates over metres.
    public float2 corner;
    public float2 per_metre;
    // Slots in `textures`.
    public uint lower;
    public uint upper;
    public uint has_cover;
    public uint has_light;
    public SkyLight* sky;
    public uint has_sky;
    uint padding;
};

// Must match `GpuFogs` in src/renderer/vulkan/GroundFogPass.zig.
public struct GroundFogs
{
    public uint count;
    // Along each view ray.
    public uint steps;
    // How far the frame is past the last step, 0 to 1.
    public float share;
    // Multiplies the light; see `Scene.brightness`.
    public float brightness;
    public DrawnGroundFog fogs[4];
    public DrawnHaze haze;
};

// Must match `drawn_levels` in shaders/ground_fog_sim.slang, less one.
static const float last_level = 4.0;

struct DrawnField : IGroundFogField
{
    DrawnGroundFog* fog;
    float share;
    float brightness;

    float amount(float2 place, float width)
    {
        float level = clamp(log2(max(width / fog.cell_size, 1.0)), 0.0, last_level);
        float2 stepped = textures[NonUniformResourceIndex(fog.drawn)].SampleLevel(clamp_sampler, (place - fog.corner) * fog.per_metre, level).xy;
        return lerp(stepped.y, stepped.x, share);
    }

    float3 light(float2 place)
    {
        return brightness * fog.color * textures[NonUniformResourceIndex(fog.light)].SampleLevel(clamp_sampler, (place - fog.corner) * fog.per_metre, 0.0).rgb;
    }
};

// Haze farther off is as thick as makes no difference, m.
static const float haze_far = 600.0;
static const uint haze_steps = 10;
// They grow with distance from this far before the camera, m.
static const float haze_growth_start = 6.0;

// From where to where a ray from `origin` along `direction` is below the top of `haze`.
float2 hazeSpan(DrawnHaze* haze, float3 origin, float3 direction)
{
    float2 span = float2(0.0, haze_far);
    float to_top = (haze.top - origin.y) / (abs(direction.y) < 1e-6 ? 1e-6 : direction.y);
    if (origin.y > haze.top)
        span = direction.y < 0.0 ? float2(to_top, to_top + haze_far) : float2(0.0);
    else if (direction.y > 0.0)
        span.y = min(span.y, to_top);
    return span;
}

// The share of the air around `at` that has nothing over it, the mean over about `width` metres.
float openAt(DrawnHaze* haze, float3 at, float width)
{
    if (haze.has_cover == 0)
        return 1.0;
    float2 place = (at.xz - haze.corner) * haze.per_metre;
    if (any(place < 0.0) || any(place > 1.0))
        return 1.0;
    float level = log2(max(width / haze.cell_size, 1.0));
    float slice = clamp((at.y - haze.bottom) / haze.slice_height, 0.0, 7.0);
    float4 lower = saturate(1.0 - abs(slice - float4(0.0, 1.0, 2.0, 3.0)));
    float4 upper = saturate(1.0 - abs(slice - float4(4.0, 5.0, 6.0, 7.0)));
    return dot(lower, textures[NonUniformResourceIndex(haze.lower)].SampleLevel(clamp_sampler, place, level))
        + dot(upper, textures[NonUniformResourceIndex(haze.upper)].SampleLevel(clamp_sampler, place, level));
}

// What a bit of haze gives off: as bright as the mean of the sky, which is about that of the horizon it
// fades into, in the colour of the sky above, as the ground's is in the mean. Without a sky, what was baked.
float3 hazeLight(DrawnHaze* haze)
{
    if (haze.has_sky == 0 && haze.has_light != 0)
        return haze.baked_light;
    float3 mean = meanOpenLight(haze.sky, haze.has_sky != 0, false);
    if (haze.has_sky == 0)
        return mean;
    static const float3 brightness = float3(0.2126, 0.7152, 0.0722);
    float3 above = openSkyLight(haze.sky, float3(0.0, 1.0, 0.0));
    return above * dot(mean, brightness) / max(dot(above, brightness), 1e-6);
}

// What the haze adds and takes away along `length` metres from `origin` along unit `direction`, in `steps` steps.
GroundFogSeen hazeAlong(GroundFogs* fogs, float3 origin, float3 direction, float length_, uint steps)
{
    DrawnHaze* haze = &fogs.haze;
    float2 span = hazeSpan(haze, origin, direction);
    span.y = min(span.y, length_);
    if (span.y <= span.x)
        return noGroundFog();
    float growth = pow((span.y + haze_growth_start) / (span.x + haze_growth_start), 1.0 / float(steps));
    float across = length(direction.xz);
    float from = span.x;
    float open = 0.0;
    for (uint i = 0; i < steps; i++)
    {
        float to = i + 1 == steps ? span.y : (from + haze_growth_start) * growth - haze_growth_start;
        open += (to - from) * openAt(haze, origin + direction * (0.5 * (from + to)), (to - from) * across);
        from = to;
    }
    float passed = exp(-haze.density * open);
    return { (1.0 - passed) * fogs.brightness * hazeLight(haze), passed };
}

// Where along a ray from `origin` along `direction` the first of `fogs`
// begins and the last ends; nothing when the second is not larger.
public float2 groundFogsSpan(GroundFogs* fogs, float3 origin, float3 direction)
{
    float2 all = fogs.haze.density > 0.0 ? hazeSpan(&fogs.haze, origin, direction) : float2(1e30, 0.0);
    for (uint i = 0; i < fogs.count; i++)
    {
        float2 span = groundFogSpan(fogs.fogs[i].box, origin, direction);
        if (span.y > span.x)
            all = float2(min(all.x, span.x), max(all.y, span.y));
    }
    return all;
}

// What `fogs` add and take away along `length` metres from `origin` along
// unit `direction`, the nearest first, each in `steps` steps. Where two
// overlap, one is taken as behind the other.
public GroundFogSeen groundFogsAlong(GroundFogs* fogs, float3 origin, float3 direction, float length, uint steps)
{
    GroundFogSeen seen = noGroundFog();
    uint done = 0;
    for (uint n = 0; n < fogs.count; n++)
    {
        uint nearest = fogs.count;
        float2 span = float2(1e30, 0.0);
        for (uint i = 0; i < fogs.count; i++)
        {
            if ((done >> i & 1) != 0)
                continue;
            float2 its = groundFogSpan(fogs.fogs[i].box, origin, direction);
            its.y = min(its.y, length);
            if (its.y <= its.x || its.x >= span.x)
                continue;
            nearest = i;
            span = its;
        }
        if (nearest == fogs.count)
            break;
        done |= 1u << nearest;
        DrawnGroundFog* fog = &fogs.fogs[nearest];
        DrawnField field = { fog, fogs.share, fogs.brightness };
        GroundFogBox box = { fog.box.low, fog.box.density, fog.box.high };
        seen = groundFogBehind(seen, groundFogWithin(field, box, origin, direction, span, steps));
    }
    // There is little haze within what ground fog there is, so it is taken as behind that.
    if (fogs.haze.density > 0.0)
        seen = groundFogBehind(seen, hazeAlong(fogs, origin, direction, length, min(steps, haze_steps)));
    return seen;
}

// Few, as sprites and particles are drawn many over each other.
static const uint sprite_steps = 3;

GroundFogs* groundFogsOf(Scene* scene)
{
    return (GroundFogs*)((uint*)scene + scene.ground_fogs);
}

GroundFogSeen groundFogTo(Scene* scene, float3 world, uint steps)
{
    float3 ray = world - scene.camera.xyz;
    float metres = max(length(ray), 1e-6);
    return groundFogsAlong(groundFogsOf(scene), scene.camera.xyz, ray / metres, metres, steps);
}

// What is held is stored nearer than this. Must match `held_depth_min` in
// src/renderer/vulkan/depth.zig.
static const float held_depth_min = 0.5;

// Whether what blends is seen through ground fog. Compute nothing from it but
// branches, as from `sun_shadows_on`. Must match `ground_fog_constant` in
// src/renderer/vulkan/Pipeline.zig.
[[vk::constant_id(2)]]
const bool ground_fog_on = false;

// The fog between the camera and a fragment at `position` on `world`: none
// before what is held, which is drawn in front of everything.
public GroundFogSeen groundFogBefore(Scene* scene, float3 world, float4 position)
{
    if (ground_fog_on)
    {
        if (scene.ground_fogs != 0 && position.z < held_depth_min)
            return groundFogTo(scene, world, groundFogsOf(scene).steps);
    }
    return noGroundFog();
}

// The fog between the camera and a fragment of a sprite or particle on `world`.
public GroundFogSeen groundFogBeforeSprite(Scene* scene, float3 world)
{
    if (scene.ground_fogs == 0)
        return noGroundFog();
    return groundFogTo(scene, world, sprite_steps);
}

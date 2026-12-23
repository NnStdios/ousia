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

// Where along a ray from `origin` along `direction` the first of `fogs`
// begins and the last ends; nothing when the second is not larger.
public float2 groundFogsSpan(GroundFogs* fogs, float3 origin, float3 direction)
{
    float2 all = float2(1e30, 0.0);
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

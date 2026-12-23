// The light of surfaces that scatter it inside, such as skin, wax, and
// leaves: what enters them is kept apart from what they reflect, so it can be
// spread before it leaves.

implementing scene;

import subsurface;

// The light a surface sends toward the camera is direct + entering, spread, times leaving.
public struct SplitLight
{
    // Reflections, emission, and what the base reflects without subsurface.
    public float3 direct;
    // What a white surface would take in and give back.
    public float3 entering;
    // What light is multiplied by on its way out.
    public float3 leaving;
};

// Reads the subsurface of a material that has one, whose sections are written.
public void readSubsurface(Sections* sections, float2 uv, inout Surface surface)
{
    Subsurface read = sections.subsurface;
    surface.subsurface_weight = subsurfaceValue(read, read.color.a, subsurface_weight_image, subsurface_weight_channel, uv);
    surface.subsurface_color = subsurfaceColor(read, read.color.rgb, subsurface_color_image, uv);
    float radius = subsurfaceValue(read, read.radius.a, subsurface_radius_image, subsurface_radius_channel, uv);
    surface.subsurface_radius = radius * subsurfaceColor(read, read.radius.rgb, subsurface_radius_scale_image, uv);
    surface.subsurface_anisotropy = subsurfaceValue(read, read.anisotropy, subsurface_anisotropy_image, subsurface_anisotropy_channel, uv);
}

uint subsurfaceSlot(Subsurface read, uint which)
{
    return (read.images[which >> 1] >> ((which & 1) * 16)) & 0xffff;
}

float subsurfaceValue(Subsurface read, float value, uint which, uint channel, float2 uv)
{
    uint slot = subsurfaceSlot(read, which);
    return slot == 0 ? value : value * sampleImage(slot, uv)[(read.bits >> channel) & 3];
}

float3 subsurfaceColor(Subsurface read, float3 value, uint which, float2 uv)
{
    uint slot = subsurfaceSlot(read, which);
    return slot == 0 ? value : value * sampleImage(slot, uv).rgb;
}

public bool isThinWalled(Sections* sections)
{
    return (sections.bits & bit_thin_walled) != 0;
}

// Burley's d per colour of `surface`, m.
public float3 surfaceSpread(Surface surface)
{
    return spreadOf(surface.subsurface_color, surface.subsurface_radius, surface.subsurface_anisotropy);
}

// How light spreading inside a curved surface reaches around its bend, for
// one drawn without a blur to do it.
public struct Bend
{
    // For `wrappedCosine`.
    public float3 widths;
    // How far off the surface light passes that gets around it, m.
    public float height;
};

public Bend noBend()
{
    return { float3(0.0), 0.0 };
}

// `normal` is the mesh's, without a normal map; for fragment shaders.
public Bend bendOf(float3 normal, float3 world, float3 spread)
{
    float3 widths = min(length(fwidth(normal)) / max(length(fwidth(world)), 1e-6) * spread, 1.0);
    float3 heights = spread * widths * 0.5;
    return { widths, max(max(heights.r, heights.g), heights.b) };
}

// The light of `surface` at `world`, given the baked light reaching it, what
// it mirrors, and the baked light behind it, which only a thin-walled one
// shows.
public SplitLight splitLight(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 reflected_light, float3 light_behind, bool thin_walled, Bend bend)
{
    float3 v = normalize(scene.camera.xyz - world);
    Response response = respond<true>(surface, v, scene.layer_tables);
    SplitLight split;
    split.leaving = (surface.subsurface_weight * response.under) * surface.subsurface_color;
    float3 out_of_coat = float3(1.0);
    if (response.layered)
    {
        split.leaving *= response.coat_through * (1.0 - response.fuzz_albedo);
        // Along the view, as light comes from all around; see `bakedUnderLayers`.
        out_of_coat = coatPassage(surface.coat_color, surface.coat_weight, surface.coat_ior, response.coat_n_dot_v);
    }
    float2 sides = thin_walled ? thinShares(surface.subsurface_anisotropy) : float2(1.0, 0.0);
    split.entering = (sides.x * diffuse_light + sides.y * light_behind) * out_of_coat;
    float unused;
    split.direct = restingLight<true>(scene, surface, response, world, v, diffuse_light, reflected_light, 1.0 - surface.subsurface_weight, unused);

    Receiver receiver = { surface, response, world, v, sides, bend };
    addDynamicLight(scene, receiver, split);
    if (sun_shadows_on)
        addSunLight(scene, receiver, split);
    split.direct *= scene.brightness;
    split.entering *= scene.brightness;
    return split;
}

// `splitLight` of a model's `surface`.
public SplitLight splitModelLight(DrawData* data, Scene* scene, Surface surface, float3 world, bool thin_walled, Bend bend)
{
    float3 diffuse;
    float3 reflected;
    modelLight(data, scene, surface, world, diffuse, reflected);
    float3 behind = thin_walled ? bakedModelLight(data, scene, -surface.normal) : float3(0.0);
    return splitLight(scene, surface, world, diffuse, reflected, behind, thin_walled, bend);
}

// The final colour of light split and not spread.
public float3 joinedLight(SplitLight split)
{
    return split.direct + split.entering * split.leaving;
}

// What a surface draws whose light is spread over the screen afterwards, by
// `subsurface_blur.slang`, into the scene and the images of
// src/renderer/vulkan/SubsurfaceTargets.zig.
public struct SplitOutput
{
    public float4 direct : SV_Target0;
    // What entered, and in alpha how far away along the view, m, never 0.
    public float4 entering : SV_Target1;
    public float4 leaving : SV_Target2;
    // The widest colour's d, m, and `packRatios`.
    public float2 shape : SV_Target3;
};

static const float half_float_max = 65504.0;

// `shade` darkens the surface, at `world`.
public SplitOutput splitOutput(Scene* scene, SplitLight split, float3 spread, float shade, float3 world)
{
    float widest = max(max(spread.r, spread.g), spread.b);
    SplitOutput output;
    output.direct = float4(split.direct * shade, 1.0);
    // In range, or one broken pixel spreads.
    output.entering = float4(clamp(split.entering, 0.0, half_float_max), mul(float4(world, 1.0), scene.view).z);
    output.leaving = float4(split.leaving * shade, 1.0);
    output.shape = float2(widest, packRatios(spread, widest));
    return output;
}

// The shares of light a thin wall sends back, and through, by OpenPBR.
float2 thinShares(float anisotropy)
{
    return float2(1.0 - anisotropy, 1.0 + anisotropy) * 0.5;
}

// What the lights are added up for.
struct Receiver
{
    Surface surface;
    Response response;
    float3 world;
    float3 v;
    // How much of the light on the side being seen, and on the other, comes to the camera.
    float2 sides;
    Bend bend;

    // How much of light from `l`, at `cosine` to the surface, enters and may come to the camera.
    float3 takes(float3 l, float cosine)
    {
        float3 share = sides.x * wrappedCosine(cosine, bend.widths) + sides.y * saturate(-cosine);
        if (response.layered)
            share *= coatPassage(surface.coat_color, surface.coat_weight, surface.coat_ior, abs(dot(surface.coat_normal, l)));
        return share;
    }

    // Adds light from `l`, per surface facing it, over pi.
    void add(inout SplitLight split, float3 arriving, float3 l, float cosine)
    {
        if (cosine > 0.0)
            split.direct += arriving * cosine * reflectLight<true>(surface, response, v, l, cosine);
        split.entering += arriving * takes(l, cosine);
    }
};

void addDynamicLight(Scene* scene, Receiver receiver, inout SplitLight split)
{
    float3 view = mul(float4(receiver.world, 1.0), scene.view).xyz;
    ClusterRange range = scene.clusters[clusterOf(scene, view)];
    for (uint i = 0; i < range.count; i++)
    {
        Light light = scene.lights[scene.light_indices[range.offset + i]];
        float3 direction;
        float distance_sq;
        if (!reaches(light, receiver.world, direction, distance_sq))
            continue;
        float cosine = dot(receiver.surface.normal, direction);
        receiver.add(split, receivedLight(light, direction, distance_sq, 1.0), direction, cosine);
    }
}

void addSunLight(Scene* scene, Receiver receiver, inout SplitLight split)
{
    SkyLight* sky = scene.sky;
    float3 face = drawnFace(receiver.world, receiver.surface.normal);
    for (uint i = 0; i < sky.sun_count; i++)
    {
        SkySun sun = sky.suns[i];
        float3 l = sun.direction.xyz;
        float cosine = dot(receiver.surface.normal, l);
        if (sun.light.w == 0.0 || all(sun.light.rgb <= 0.0) || all(receiver.takes(l, cosine) <= 0.0))
            continue;
        // Light through a thin wall fell on its other side.
        float3 lit_face = receiver.sides.y > 0.0 && dot(face, l) < 0.0 ? -face : face;
        SunShadow* shadow = &scene.sun_shadows[uint(sun.light.w) - 1];
        float visibility = sunVisibility(shadow, receiver.world + face * receiver.bend.height, lit_face, dot(lit_face, l), scene.sun_shadow_filter, scene.moving_shadows != 0);
        if (visibility > 0.0)
            receiver.add(split, sun.light.rgb * (visibility / pi), l, cosine);
    }
}

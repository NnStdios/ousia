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

// Where light comes through a surface from, and how much of it.
public struct FarSide
{
    // How much of the light entering the seen side still leaves there.
    public float3 kept;
    // How much of the light reaching the far side comes through.
    public float3 through;
    public float3 world;
    // Outward.
    public float3 normal;
    // The same without a normal map, where that is known, for `sunVisibility`.
    public float3 face;

    // Whether the light there matters.
    public bool shows()
    {
        return any(through > 0.0);
    }

    // What enters and leaves on the seen side, of light resting on both.
    public float3 entering(float3 seen_light, float3 far_light)
    {
        return kept * seen_light + through * far_light;
    }
};

// How far light behind `surface` has to come at `world`, drawn at
// `position`: a thin wall lets it through as OpenPBR says, and anything else
// by how thick it is there, if its back faces were drawn (`Glass.back`).
// `mesh_normal` is without a normal map; for fragment shaders.
public FarSide farSide(Scene* scene, Sections* sections, Surface surface, float3 world, float4 position, float3 mesh_normal)
{
    if (isThinWalled(sections))
    {
        float g = surface.subsurface_anisotropy;
        return { float3((1.0 - g) * 0.5), float3((1.0 + g) * 0.5), world, -surface.normal, -drawnFace(world, surface.normal) };
    }
    FarSide solid = { float3(1.0), float3(0.0), world, -mesh_normal, -mesh_normal };
    Glass glass = sections.glass;
    if (glass.back == 0)
        return solid;
    float pixel_width = length(fwidth(world));
    float4 back = backAt(glass, position.xy);
    if (back.x <= 0.0)
        return solid;
    float3 view = world - scene.camera.xyz;
    float3 inside = view * max(storedToDepth(glass, position.z) / back.x - 1.0, 0.0);
    // Not by the view, which a normal may point along a little at an outline.
    float3 front = normalize(dot(mesh_normal, surface.normal) < 0.0 ? -mesh_normal : mesh_normal);
    float thickness = thicknessBetween(inside, front, back.yzw, pixel_width);
    SlabShares slab = slabShares(surface.subsurface_color, surface.subsurface_radius, surface.subsurface_anisotropy, thickness);
    float3 through = max(slab.through - through_min, 0.0) / (1.0 - through_min);
    // Light leaves times the colour, which `through` holds already.
    return { slab.returned, through / max(surface.subsurface_color, leaving_color_min), world + inside, back.yzw, back.yzw };
}

// So little coming through counts as none, as then nobody has to ask how much
// light is behind: most of a head lets this much red through.
static const float through_min = 0.02;

// Darker colours let less through than they should, rather than too much be divided by them.
static const float leaving_color_min = 0.02;

// How thick a thing is around a line crossing it along `inside`, from a face
// of `front` normal to one of `back`: across, for a slab, and through the
// middle, for a ball, wherever the line crosses it. So a ball's outline is
// not thin, nor made of flat faces, whose outline ends sooner than their
// normals say, by a `pixel_width` where these are alike.
float thicknessBetween(float3 inside, float3 front, float3 back, float pixel_width)
{
    float alike = dot(front, back);
    float across = abs(dot(inside, front)) + abs(dot(inside, back)) + pixel_width * (1.0 + alike);
    return across / max(1.0 - alike, 1e-4);
}

// The light of `surface` at `world`, given the baked light reaching it, what
// it mirrors, and the baked light entering it and from its `far` side.
public SplitLight splitLight(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 reflected_light, float3 entering_light, FarSide far, Bend bend)
{
    // First, as the GPU then has less to keep meanwhile.
    float3 live_behind = far.shows() ? liveLightBehind(scene, surface, far) : float3(0.0);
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
    split.entering = entering_light * out_of_coat + far.through * live_behind;
    float unused;
    split.direct = restingLight<true>(scene, surface, response, world, v, diffuse_light, reflected_light, 1.0 - surface.subsurface_weight, unused);

    Receiver receiver = { surface, response, world, v, far.kept, bend };
    addDynamicLight(scene, receiver, split);
    if (sun_shadows_on)
        addSunLight(scene, receiver, split);
    split.direct *= scene.brightness;
    split.entering *= scene.brightness;
    return split;
}

// `splitLight` of a model's `surface`.
public SplitLight splitModelLight(DrawData* data, Scene* scene, Surface surface, float3 world, FarSide far, Bend bend)
{
    float3 diffuse;
    float3 reflected;
    modelLight(data, scene, surface, world, diffuse, reflected);
    float3 behind = far.shows() ? bakedModelLight(data, scene, far.normal) : float3(0.0);
    return splitLight(scene, surface, world, diffuse, reflected, far.entering(diffuse, behind), far, bend);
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

// How much of light from `l` crosses the coat of `surface`, if it has one.
float3 intoCoat(Surface surface, float3 l)
{
    return surface.coat_weight > 0.0 ? coatPassage(surface.coat_color, surface.coat_weight, surface.coat_ior, abs(dot(surface.coat_normal, l))) : float3(1.0);
}

// What the lights are added up for.
struct Receiver
{
    Surface surface;
    Response response;
    float3 world;
    float3 v;
    // See `FarSide`.
    float3 kept;
    Bend bend;

    // How much of light from `l`, at `cosine` to the surface, enters and may come to the camera.
    float3 takes(float3 l, float cosine)
    {
        return kept * wrappedCosine(cosine, bend.widths) * intoCoat(surface, l);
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
    float3 face = drawnFace(receiver.world, receiver.surface.normal);
    for (uint i = 0; i < range.count; i++)
    {
        Light light = scene.lights[scene.light_indices[range.offset + i]];
        float3 direction;
        float distance_sq;
        if (!reaches(light, receiver.world, direction, distance_sq))
            continue;
        float cosine = dot(receiver.surface.normal, direction);
        float3 arriving = receivedLight(light, direction, distance_sq, 1.0);
        if (all(arriving <= 0.0) || all(receiver.takes(direction, cosine) <= 0.0))
            continue;
        float3 visibility = shadowOf(scene, light, receiver.world + face * receiver.bend.height, face, direction, scene.light_shadow_filter);
        if (any(visibility > 0.0))
            receiver.add(split, arriving * visibility, direction, cosine);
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
        SunShadow* shadow = &scene.sun_shadows[uint(sun.light.w) - 1];
        float visibility = sunVisibility(shadow, receiver.world + face * receiver.bend.height, face, dot(face, l), scene.sun_shadow_filter, scene.moving_shadows != 0);
        if (visibility > 0.0)
            receiver.add(split, sun.light.rgb * (visibility / pi), l, cosine);
    }
}

// The dynamic lights' and shadowed suns' light entering `surface` on its `far` side, over pi.
// Asked for there, as the seen side of an ear is in the ear's own shadow.
float3 liveLightBehind(Scene* scene, Surface surface, FarSide far)
{
    float3 sum = float3(0.0);
    ClusterRange range = scene.clusters[clusterOf(scene, mul(float4(far.world, 1.0), scene.view).xyz)];
    for (uint i = 0; i < range.count; i++)
    {
        Light light = scene.lights[scene.light_indices[range.offset + i]];
        float3 direction;
        float distance_sq;
        if (!reaches(light, far.world, direction, distance_sq))
            continue;
        float cosine = dot(far.normal, direction);
        if (cosine > 0.0)
            sum += receivedLight(light, direction, distance_sq, cosine) * shadowOf(scene, light, far.world, far.face, direction, scene.light_shadow_filter) * intoCoat(surface, direction);
    }
    if (!sun_shadows_on)
        return sum;
    SkyLight* sky = scene.sky;
    for (uint i = 0; i < sky.sun_count; i++)
    {
        SkySun sun = sky.suns[i];
        float3 l = sun.direction.xyz;
        float cosine = dot(far.normal, l);
        if (sun.light.w == 0.0 || cosine <= 0.0 || all(sun.light.rgb <= 0.0))
            continue;
        SunShadow* shadow = &scene.sun_shadows[uint(sun.light.w) - 1];
        float visibility = sunVisibility(shadow, far.world, far.face, dot(far.face, l), scene.sun_shadow_filter, scene.moving_shadows != 0);
        sum += sun.light.rgb * (cosine * visibility / pi) * intoCoat(surface, l);
    }
    return sum;
}

// Glass: surfaces letting light through (OpenPBR transmission). Light from
// behind is read from a copy of the scene made just before the glass was
// drawn: the view ray bends in at the front, is marched inside against the
// glass's own back faces, bends out (or reflects back in, up to
// `internal_bounces_max` times), and is marched on against the scene's depth.
// Where that ray leaves the screen or reaches something hidden in front of
// the glass, the reflection probes stand in. Rough glass reads a blurrier
// level of the copy, as wide as its spread on screen.

import scene;

// Must match `Glass` in src/renderer/vulkan/MaterialSections.zig.
public struct Glass
{
    // x, y, width, height of the scene in the target, as `vk.Viewport` has them.
    float4 viewport;
    float2 inverse_size;
    // A layer's depth d is stored as depth_min + d * depth_scale.
    float depth_min;
    float depth_scale;
    // Slots in `textures`; `behind` 0 means there is no copy.
    uint behind;
    uint behind_depth;
    uint back;
    float behind_last_level;
    // x0, y0, x1, y1 in pixels: where the back faces are.
    float4 rect;
};

// Which fragments a transparent draw keeps, by depth images: slots in
// `textures`, 0 for none. Must match `Peel` in src/renderer/vulkan/MaterialSections.zig.
public struct Peel
{
    // Only fragments nearer than this are kept.
    public uint farther;
    // Only fragments farther than this are kept.
    public uint nearer;
    // Only fragments at this depth are kept.
    public uint layer;
    // Only fragments not hidden by the scene's depth are kept.
    public uint scene;
};

// Must match `MaterialSections` in src/renderer/vulkan/MaterialSections.zig.
public struct Sections
{
    // Colour, weight.
    float4 transmission;
    // Scatter colour, anisotropy.
    float4 scatter;
    // Depth, dispersion scale, Abbe number.
    float3 detail;
    uint bits;
    uint images[4];
    Glass glass;
    Peel peel;
};

// Must match `Bits` in src/renderer/vulkan/MaterialSections.zig.
static const uint bit_thin_walled = 1;
static const uint weight_channel = 1;
static const uint depth_channel = 3;

// Indices of `Sections.images`.
static const uint weight_image = 0;
static const uint color_image = 1;
static const uint depth_image = 2;

// Steps marching inside the glass, and over the scene behind it.
static const uint inside_steps = 12;
static const uint behind_steps = 20;
// Halvings refining where a march crossed.
static const uint refine_steps = 5;
// Reflections off the inside of the faces before the ray is let out anyway.
static const uint internal_bounces_max = 2;
// The first step over the scene behind, in metres, each one this much longer.
static const float behind_step_first = 0.04;
static const float behind_step_growth = 1.45;
// How far behind a surface of the scene a ray may be and still be taken to
// hit it, as a share of its distance: more is taken as passing behind it.
static const float hit_thickness = 0.08;
// The quantisation of `encodeNormal`: 12 bits an axis.
static const float normal_steps = 4095.0;
// What a peel image holds where no layer was found; see `GlassPass.no_layer`.
static const float no_layer = 1.0;
// How far apart, as a share of their depth, two fragments may be and still
// be taken as the same layer: the pipelines peeling and drawing it may
// place it a rounding apart.
static const float peel_tolerance = 1e-5;

float depthImageAt(uint slot, float2 pixel)
{
    return textures[NonUniformResourceIndex(slot)].Load(int3(int2(pixel), 0)).r;
}

// Whether `peel` keeps a fragment at `position`.
public bool peelKeeps(Peel peel, float4 position)
{
    float z = position.z;
    if (peel.scene != 0 && z < depthImageAt(peel.scene, position.xy))
        return false;
    if (peel.farther != 0 && z <= depthImageAt(peel.farther, position.xy) * (1.0 + peel_tolerance))
        return false;
    if (peel.nearer != 0 && z >= depthImageAt(peel.nearer, position.xy))
        return false;
    if (peel.layer != 0)
    {
        float layer = depthImageAt(peel.layer, position.xy);
        if (abs(z - layer) > layer * peel_tolerance)
            return false;
    }
    return true;
}

// Discards a fragment at `position` that the draw's peel leaves out.
public void peelOut(Sections* sections, float4 position)
{
    if (!peelKeeps(sections.peel, position))
        discard;
}

uint sectionImage(Sections* sections, uint which)
{
    return (sections.images[which >> 1] >> ((which & 1) * 16)) & 0xffff;
}

float sectionValue(Sections* sections, float value, uint which, uint channel, float2 uv)
{
    uint slot = sectionImage(sections, which);
    if (slot == 0)
        return value;
    return value * sampleImage(slot, uv)[(sections.bits >> channel) & 3];
}

float2 octahedral(float3 n)
{
    float2 p = n.xy / (abs(n.x) + abs(n.y) + abs(n.z));
    if (n.z < 0.0)
        p = (1.0 - abs(p.yx)) * select(p >= 0.0, float2(1.0), float2(-1.0));
    return p;
}

float3 fromOctahedral(float2 p)
{
    float3 n = float3(p, 1.0 - abs(p.x) - abs(p.y));
    float t = saturate(-n.z);
    n.xy += select(n.xy >= 0.0, float2(-t), float2(t));
    return normalize(n);
}

// A unit normal as a whole number below 2^24, which a float holds exactly.
float encodeNormal(float3 n)
{
    uint2 q = uint2(round((octahedral(n) * 0.5 + 0.5) * normal_steps));
    return float(q.x | (q.y << 12));
}

float3 decodeNormal(float packed)
{
    uint bits = uint(packed);
    float2 q = float2(bits & 0xfff, bits >> 12) / normal_steps;
    return fromOctahedral(q * 2.0 - 1.0);
}

// What a back face writes to `GlassTargets.back_format`: its stored depth
// and outward normal. A stored depth of 0, the far plane, is no back face.
public float2 glassBack(Sections* sections, float4 position, float3 outward)
{
    peelOut(sections, position);
    return float2(position.z, encodeNormal(normalize(outward)));
}

// Where `world` lands in the target.
struct Projected
{
    float2 pixel;
    // Normalised depth: bigger is nearer, 0 is infinitely far.
    float depth;
    // The camera's near distance over the point's distance along the view.
    float near_depth_product;
    bool in_front;
};

Projected project(Scene* scene, Glass glass, float3 world)
{
    float4 clip = mul(float4(world, 1.0), scene.view_projection);
    Projected p;
    p.in_front = clip.w > 1e-5;
    float w = max(clip.w, 1e-5);
    p.pixel = glass.viewport.xy + (clip.xy / w * 0.5 + 0.5) * glass.viewport.zw;
    p.depth = clip.z / w;
    p.near_depth_product = clip.z;
    return p;
}

bool onScreen(Glass glass, float2 pixel)
{
    float2 low = min(glass.viewport.xy, glass.viewport.xy + glass.viewport.zw);
    float2 high = max(glass.viewport.xy, glass.viewport.xy + glass.viewport.zw);
    return all(pixel >= low) && all(pixel < high);
}

float storedToDepth(Glass glass, float stored)
{
    return (stored - glass.depth_min) / glass.depth_scale;
}

// The glass's back face at `pixel`: x its normalised depth (0 for none), yzw its outward normal.
float4 backAt(Glass glass, float2 pixel)
{
    if (!inRect(glass, pixel))
        return float4(0.0);
    float2 texel = textures[NonUniformResourceIndex(glass.back)].Load(int3(int2(pixel), 0)).rg;
    if (texel.x <= 0.0)
        return float4(0.0);
    return float4(storedToDepth(glass, texel.x), decodeNormal(texel.y));
}

bool inRect(Glass glass, float2 pixel)
{
    return all(pixel >= glass.rect.xy) && all(pixel < glass.rect.zw);
}

// The nearest of the scene's depth and the layer peeled just before this
// one, which is in the copy too.
float behindDepthAt(Glass glass, Peel peel, float2 pixel)
{
    float stored = depthImageAt(glass.behind_depth, pixel);
    if (peel.farther != 0 && inRect(glass, pixel))
    {
        float layer = depthImageAt(peel.farther, pixel);
        if (layer < no_layer)
            stored = max(stored, layer);
    }
    return storedToDepth(glass, stored);
}

// A ray through the glass, where it got to, and how far it went inside.
struct Ray
{
    float3 origin;
    float3 direction;
    float inside;
    // Of the light at the last face it left by.
    float exit_transmittance;
};

// Marches `ray` inside the glass to its back faces, bending it out there or
// reflecting it back in.
Ray throughInside(Scene* scene, Glass glass, Ray ray, float ior, float reach)
{
    for (uint bounce = 0; bounce <= internal_bounces_max; bounce++)
    {
        float before = 0.0;
        float after = reach;
        float3 exit_normal = -ray.direction;
        bool crossed = false;
        for (uint i = 1; i <= inside_steps; i++)
        {
            float t = reach * float(i) / float(inside_steps);
            Projected p = project(scene, glass, ray.origin + ray.direction * t);
            float4 back = backAt(glass, p.pixel);
            // Off the glass on screen: the ray left by a side no back face shows.
            if (!p.in_front || back.x <= 0.0 || p.depth <= back.x)
            {
                after = t;
                crossed = true;
                break;
            }
            before = t;
        }
        if (!crossed)
            before = reach;
        for (uint i = 0; crossed && i < refine_steps; i++)
        {
            float middle = 0.5 * (before + after);
            Projected p = project(scene, glass, ray.origin + ray.direction * middle);
            float4 back = backAt(glass, p.pixel);
            if (!p.in_front || back.x <= 0.0 || p.depth <= back.x)
                after = middle;
            else
                before = middle;
        }
        float travelled = crossed ? after : reach;
        float3 exit_point = ray.origin + ray.direction * travelled;
        float4 back = backAt(glass, project(scene, glass, exit_point).pixel);
        if (back.x > 0.0)
            exit_normal = back.yzw;
        ray.inside += travelled;
        ray.origin = exit_point;
        // Leaving: from glass into air, against the outward normal.
        float3 facing = -exit_normal;
        if (dot(ray.direction, exit_normal) < 0.0)
            facing = exit_normal;
        float3 out_direction = refract(ray.direction, facing, ior);
        if (dot(out_direction, out_direction) > 0.0)
        {
            float cosine = abs(dot(out_direction, exit_normal));
            ray.exit_transmittance = 1.0 - schlickExit(ior, cosine);
            ray.direction = normalize(out_direction);
            return ray;
        }
        ray.direction = reflect(ray.direction, facing);
    }
    ray.exit_transmittance = 1.0;
    return ray;
}

// Fresnel reflectance at a face light leaves through at `cosine` outside.
float schlickExit(float ior, float cosine)
{
    float f0 = square((ior - 1.0) / (ior + 1.0));
    return f0 + (1.0 - f0) * pow(1.0 - saturate(cosine), 5.0);
}

float square(float x)
{
    return x * x;
}

// What is seen along `ray` once out of the glass: the copy where it hits the
// scene, blurred by `spread` metres per metre travelled, or the probes.
float3 behindLight(Scene* scene, Glass glass, Peel peel, Ray ray, float glass_depth, float spread, float spread_inside, float roughness)
{
    float step = behind_step_first;
    float travelled = 0.0;
    for (uint i = 0; i < behind_steps; i++)
    {
        travelled += step;
        float3 point = ray.origin + ray.direction * travelled;
        Projected p = project(scene, glass, point);
        if (!p.in_front || !onScreen(glass, p.pixel))
            break;
        float scene_depth = behindDepthAt(glass, peel, p.pixel);
        if (p.depth <= scene_depth)
        {
            // In front of the scene again: passed behind something there?
            float scene_distance = p.near_depth_product / max(scene_depth, 1e-7);
            float point_distance = p.near_depth_product / max(p.depth, 1e-7);
            if (point_distance - scene_distance > hit_thickness * scene_distance + step)
            {
                step *= behind_step_growth;
                continue;
            }
            float low = travelled - step;
            float high = travelled;
            for (uint r = 0; r < refine_steps; r++)
            {
                float middle = 0.5 * (low + high);
                Projected m = project(scene, glass, ray.origin + ray.direction * middle);
                if (m.depth <= behindDepthAt(glass, peel, m.pixel))
                    high = middle;
                else
                    low = middle;
            }
            Projected hit = project(scene, glass, ray.origin + ray.direction * high);
            float hit_depth = behindDepthAt(glass, peel, hit.pixel);
            // What the copy shows there is in front of the glass, hiding what is behind it.
            if (hit_depth > glass_depth)
                break;
            float distance_to_hit = hit.near_depth_product / max(hit_depth, 1e-7);
            float width = (spread * high + spread_inside) * scene.projection_scale.y * 0.5 * abs(glass.viewport.w) / max(distance_to_hit, 1e-4);
            float level = clamp(log2(max(width, 1.0)), 0.0, glass.behind_last_level);
            return textures[NonUniformResourceIndex(glass.behind)].SampleLevel(clamp_sampler, hit.pixel * glass.inverse_size, level).rgb;
        }
        step *= behind_step_growth;
    }
    return probeLight(scene, ray.origin, ray.direction, roughness, ray.direction, -1.0, sceneLight(ray.direction)) * scene.brightness;
}

// Beer-Lambert: `color` after `depth` metres, through `distance` of the glass.
float3 absorbed(float3 color, float depth, float distance)
{
    if (depth <= 0.0)
        return color;
    float3 coefficient = -log(max(color, 1e-4)) / depth;
    return exp(-coefficient * distance);
}

// Glass at `world`, lit by `diffuse_light` and `reflected_light`, with what
// is behind it seen through. Premultiplied by its opacity.
public float4 glassColor<let detailed : bool>(Scene* scene, Sections* sections, Surface surface, float3 world, float4 position, float2 uv, float3 diffuse_light, float3 reflected_light)
{
    peelOut(sections, position);
    float weight = saturate(sectionValue(sections, sections.transmission.w, weight_image, weight_channel, uv));
    float3 color = sections.transmission.rgb;
    uint color_slot = sectionImage(sections, color_image);
    if (color_slot != 0)
        color *= sampleImage(color_slot, uv).rgb;
    float depth = sectionValue(sections, sections.detail.x, depth_image, depth_channel, uv);
    float through;
    float3 lit = shadeScattering<detailed>(scene, surface, world, diffuse_light, reflected_light, 1.0 - weight, through);
    float share = weight * through;
    Glass glass = sections.glass;
    if (glass.behind == 0)
    {
        // No copy to read: tint what is behind, as blending can.
        float3 tint = absorbed(color, depth, depth);
        float coverage = saturate(surface.opacity) * (1.0 - share * luminance(tint));
        return float4(lit * saturate(surface.opacity), coverage);
    }

    float3 view = normalize(world - scene.camera.xyz);
    float ior = max(surface.ior, 1.0);
    float alpha = square(surface.roughness);
    Ray ray = { world, view, 0.0, 1.0 };
    float glass_depth = storedToDepth(glass, position.z);
    bool thin = (sections.bits & bit_thin_walled) != 0;
    float3 bent = refract(view, surface.normal, 1.0 / ior);
    if (!thin && dot(bent, bent) > 0.0)
    {
        ray.direction = normalize(bent);
        float4 back = backAt(glass, position.xy);
        // How far the view ray goes inside, from how much farther the back face is.
        float view_inside = back.x > 0.0 ? distance(world, scene.camera.xyz) * (glass_depth / back.x - 1.0) : 0.0;
        if (view_inside > 1e-4)
            ray = throughInside(scene, glass, ray, ior, 3.0 * view_inside);
    }
    float spread = 2.0 * alpha * (1.0 - 1.0 / ior);
    float3 transmittance = thin ? color : absorbed(color, depth, ray.inside);
    float3 seen = behindLight(scene, glass, sections.peel, ray, glass_depth, spread, spread * ray.inside, surface.roughness);
    float3 total = lit + share * ray.exit_transmittance * transmittance * seen;
    return blended(total, surface.opacity);
}

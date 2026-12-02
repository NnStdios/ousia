// Glass: surfaces letting light through (OpenPBR transmission). Light from
// behind is read from a copy of the scene made just before the glass was
// drawn: the view ray bends in at the front, is marched inside against the
// glass's own back faces, bends out (or reflects back in, up to
// `internal_bounces_max` times), and is marched on against the scene's depth.
// Where that ray leaves the screen or reaches something hidden in front of
// the glass, the reflection probes stand in, and near the screen's edges
// the two fade into each other. Rough glass reads a blurrier
// level of the copy, as wide as its spread on screen. Dispersive glass
// follows the ray at several wavelengths, each bent by its own index, and
// adds them up into colour. Light scattered inside a murky glass is seen as
// a wider blur of what is behind, or of the light in front for what turns back.
// Without a copy (`Pipeline.Blend.tinted`), glass is drawn by `glassTinted`
// instead: what is behind is tinted by blending, unbent and unblurred.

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
    // Slots in `textures`.
    uint behind;
    uint behind_depth;
    uint back;
    float behind_last_level;
    // x0, y0, x1, y1 in pixels: where the back faces are.
    float4 rect;
    // Wavelengths dispersive glass is followed at; 1 disperses nothing.
    uint spectrum_samples;
    uint padding0;
    uint padding1;
    uint padding2;
    // For glass tinting what is behind it: the box it is in, as its middle and
    // the way from there to each face's middle. All zero for no box.
    float4 box_center;
    float4 box_axes[3];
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
static const uint scatter_anisotropy_channel = 5;
static const uint dispersion_scale_channel = 7;
static const uint abbe_number_channel = 9;

// Indices of `Sections.images`.
static const uint weight_image = 0;
static const uint color_image = 1;
static const uint depth_image = 2;
static const uint scatter_image = 3;
static const uint scatter_anisotropy_image = 4;
static const uint dispersion_scale_image = 5;
static const uint abbe_number_image = 6;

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
// How thick a surface of the scene is taken to be, in metres: a ray further
// behind it than this and its step passes behind it.
static const float hit_thickness = 0.25;
// How far in from the screen's edges, as a share of it, what the copy shows
// fades into the probes, so rays leaving it show no seam.
static const float edge_fade = 0.08;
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

// 1 well inside the screen, falling to 0 at its edges over `edge_fade`.
float awayFromEdges(Glass glass, float2 pixel)
{
    float2 across = (pixel - glass.viewport.xy) / glass.viewport.zw;
    float2 inside = min(across, 1.0 - across);
    return saturate(min(inside.x, inside.y) / edge_fade);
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


// Where a ray out of the glass meets the scene in the copy, if it does on
// screen and behind the glass.
struct Behind
{
    bool found;
    float2 pixel;
    // How far the ray went to it, and its distance from the camera, in metres.
    float travelled;
    float distance;
};

// Marches `ray` once out of the glass over the scene behind it.
Behind marchBehind(Scene* scene, Glass glass, Peel peel, Ray ray, float glass_depth)
{
    Behind none = { false, float2(0.0), 0.0, 0.0 };
    float step = behind_step_first;
    float travelled = 0.0;
    for (uint i = 0; i < behind_steps; i++)
    {
        travelled += step;
        Projected p = project(scene, glass, ray.origin + ray.direction * travelled);
        if (!p.in_front || !onScreen(glass, p.pixel))
            return none;
        float scene_depth = behindDepthAt(glass, peel, p.pixel);
        if (p.depth <= scene_depth)
        {
            // In front of the scene again: passed behind something there?
            float scene_distance = p.near_depth_product / max(scene_depth, 1e-7);
            float point_distance = p.near_depth_product / max(p.depth, 1e-7);
            if (point_distance - scene_distance > hit_thickness + step)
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
                return none;
            Behind found = { true, hit.pixel, high, hit.near_depth_product / max(hit_depth, 1e-7) };
            return found;
        }
        step *= behind_step_growth;
    }
    return none;
}

// The light seen along `ray` at `behind`, blurred over `width` metres there,
// or the probes' as blurred as `roughness` makes it.
float3 behindRead(Scene* scene, Glass glass, Ray ray, Behind behind, float width, float roughness)
{
    float shown = behind.found ? awayFromEdges(glass, behind.pixel) : 0.0;
    float3 light = float3(0.0);
    if (shown < 1.0)
        light = probeLight(scene, ray.origin, ray.direction, roughness, ray.direction, -1.0, sceneLight(ray.direction)) * scene.brightness;
    if (shown <= 0.0)
        return light;
    float pixels = width * scene.projection_scale.y * 0.5 * abs(glass.viewport.w) / max(behind.distance, 1e-4);
    float level = clamp(log2(max(pixels, 1.0)), 0.0, glass.behind_last_level);
    float3 copied = textures[NonUniformResourceIndex(glass.behind)].SampleLevel(clamp_sampler, behind.pixel * glass.inverse_size, level).rgb;
    return lerp(light, copied, shown);
}

// Beer-Lambert: `color` after `depth` metres, through `distance` of the glass.
float3 absorbed(float3 color, float depth, float distance)
{
    if (depth <= 0.0)
        return color;
    float3 coefficient = -log(max(color, 1e-4)) / depth;
    return exp(-coefficient * distance);
}

// The inside of a glass, per metre, as OpenPBR derives it from the
// transmission colour, depth, and scatter.
struct Medium
{
    float3 absorption;
    float3 scattering;
    // Henyey-Greenstein's g: the mean cosine of the turn light takes scattering.
    float anisotropy;
};

Medium mediumOf(float3 color, float depth, float3 scatter, float anisotropy)
{
    Medium medium = { float3(0.0), float3(0.0), anisotropy };
    if (depth <= 0.0)
        return medium;
    float3 extinction = -log(max(color, 1e-4)) / depth;
    medium.scattering = max(scatter, 0.0) / depth;
    float3 absorption = extinction - medium.scattering;
    medium.absorption = absorption - min(0.0, min(min(absorption.x, absorption.y), absorption.z));
    return medium;
}

// Of light crossing `distance` of `medium`: how much goes on unturned, and
// how much scatters on and still gets out, each per colour.
struct Crossing
{
    float3 direct;
    float3 scattered;
};

Crossing cross(Medium medium, float distance)
{
    float3 absorbed_only = exp(-medium.absorption * distance);
    Crossing crossing = { absorbed_only * exp(-medium.scattering * distance), absorbed_only * (1.0 - exp(-medium.scattering * distance)) };
    return crossing;
}

// What scattered light turns back toward where it came from, by
// Henyey-Greenstein's `g`: half when it scatters evenly.
float backScattered(float g)
{
    return saturate(0.5 * (1.0 - g));
}

// How much wider scattered light spreads than unscattered, in metres per
// metre it goes on: as wide as it travels when it scatters evenly.
float scatterSpread(float g)
{
    return 2.0 * (1.0 - max(g, 0.0));
}

// Light seen through the glass from `world` along `view`, bent into it by
// `ior`, with what scatters inside turned forward from behind or back from
// `front_light`. Includes leaving by the back face, not entering by the front.
float3 seenThrough(Scene* scene, Glass glass, Peel peel, float3 world, float3 view, float3 normal, float view_inside, float glass_depth, float ior, bool thin, float3 color, float depth, Medium medium, float roughness, float3 front_light)
{
    Ray ray = { world, view, 0.0, 1.0 };
    float3 bent = refract(view, normal, 1.0 / ior);
    if (!thin && dot(bent, bent) > 0.0)
    {
        ray.direction = normalize(bent);
        if (view_inside > 1e-4)
            ray = throughInside(scene, glass, ray, ior, 3.0 * view_inside);
    }
    float spread = 2.0 * square(roughness) * (1.0 - 1.0 / ior);
    Behind behind = marchBehind(scene, glass, peel, ray, glass_depth);
    float behind_travelled = behind.found ? behind.travelled : 0.0;
    float3 sharp = behindRead(scene, glass, ray, behind, spread * (behind_travelled + ray.inside), roughness);
    if (thin)
        return ray.exit_transmittance * color * sharp;
    if (depth <= 0.0)
        return ray.exit_transmittance * color * sharp;
    Crossing crossing = cross(medium, ray.inside);
    float3 light = crossing.direct * sharp;
    if (any(crossing.scattered > 0.0))
    {
        float g = medium.anisotropy;
        float wide = max(spread, scatterSpread(g));
        float wide_roughness = max(roughness, sqrt(saturate(1.0 - max(g, 0.0))));
        float3 diffused = behindRead(scene, glass, ray, behind, wide * (behind_travelled + ray.inside), wide_roughness);
        float back = backScattered(g);
        light += crossing.scattered * ((1.0 - back) * diffused + back * front_light);
    }
    return ray.exit_transmittance * light;
}

// The wavelengths sampled are spread evenly over this range, in nanometres.
static const float wavelength_shortest = 400.0;
static const float wavelength_longest = 700.0;
// The Fraunhofer lines the Abbe number is measured at, in nanometres.
static const float line_d = 587.6;
static const float line_f = 486.1;
static const float line_c = 656.3;

// The index of refraction at `wavelength` nanometres of a glass with `ior`
// at the d line and Abbe number `abbe`, by Cauchy's equation as OpenPBR has it.
float iorAt(float ior, float abbe, float wavelength)
{
    float b = (ior - 1.0) / (abbe * (1.0 / square(line_f) - 1.0 / square(line_c)));
    float a = ior - b / square(line_d);
    return a + b / square(wavelength);
}

// The middle of sample `i` of `count` over the wavelengths sampled.
float sampledWavelength(uint i, uint count)
{
    return wavelength_shortest + (float(i) + 0.5) * (wavelength_longest - wavelength_shortest) / float(count);
}

// A lobe of `wavelengthRgb`'s fit: a Gaussian with a different width each side of `middle`.
float lobe(float wavelength, float middle, float below, float above)
{
    float width = wavelength < middle ? below : above;
    return exp(-0.5 * square((wavelength - middle) / width));
}

// Linear sRGB of light of one `wavelength` in nanometres, never negative:
// the CIE 1931 observer as Wyman, Sloan and Shirley (2013) fit it.
float3 wavelengthRgb(float wavelength)
{
    float x = 1.056 * lobe(wavelength, 599.8, 37.9, 31.0) + 0.362 * lobe(wavelength, 442.0, 16.0, 26.7) - 0.065 * lobe(wavelength, 501.1, 20.4, 26.2);
    float y = 0.821 * lobe(wavelength, 568.8, 46.9, 40.5) + 0.286 * lobe(wavelength, 530.9, 16.3, 31.1);
    float z = 1.217 * lobe(wavelength, 437.0, 11.8, 36.0) + 0.681 * lobe(wavelength, 459.0, 26.0, 13.8);
    float3 rgb = float3(
        3.2406 * x - 1.5372 * y - 0.4986 * z,
        -0.9689 * x + 1.8758 * y + 0.0415 * z,
        0.0557 * x - 0.2040 * y + 1.0570 * z);
    return max(rgb, 0.0);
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
    Medium medium = mediumIn(sections, color, depth, uv);
    float dispersion = sectionValue(sections, sections.detail.y, dispersion_scale_image, dispersion_scale_channel, uv);
    float abbe = sectionValue(sections, sections.detail.z, abbe_number_image, abbe_number_channel, uv);

    float3 view = normalize(world - scene.camera.xyz);
    float ior = max(surface.ior, 1.0);
    float glass_depth = storedToDepth(glass, position.z);
    bool thin = (sections.bits & bit_thin_walled) != 0;
    float4 back = backAt(glass, position.xy);
    // How far the view ray goes inside, from how much farther the back face is.
    float view_inside = back.x > 0.0 ? distance(world, scene.camera.xyz) * (glass_depth / back.x - 1.0) : 0.0;
    float3 front_light = diffuse_light * scene.brightness;

    bool disperses = !thin && dispersion > 0.0 && abbe > 0.0 && glass.spectrum_samples > 1 && ior > 1.0;
    float3 seen;
    if (!disperses)
    {
        seen = seenThrough(scene, glass, sections.peel, world, view, surface.normal, view_inside, glass_depth, ior, thin, color, depth, medium, surface.roughness, front_light);
    }
    else
    {
        float effective_abbe = abbe / dispersion;
        float3 sum = float3(0.0);
        float3 weights = float3(0.0);
        for (uint i = 0; i < glass.spectrum_samples; i++)
        {
            float wavelength = sampledWavelength(i, glass.spectrum_samples);
            float3 rgb = wavelengthRgb(wavelength);
            float bent_ior = max(iorAt(ior, effective_abbe, wavelength), 1.0);
            sum += rgb * seenThrough(scene, glass, sections.peel, world, view, surface.normal, view_inside, glass_depth, bent_ior, thin, color, depth, medium, surface.roughness, front_light);
            weights += rgb;
        }
        // Each colour divided by its weights' sum, so white light stays white.
        seen = sum / max(weights, 1e-4);
    }
    float3 total = lit + share * seen;
    return blended(total, surface.opacity);
}

// The glass's medium, by `color` and `depth` and the scatter its sections hold.
Medium mediumIn(Sections* sections, float3 color, float depth, float2 uv)
{
    float3 scatter = sections.scatter.rgb;
    uint scatter_slot = sectionImage(sections, scatter_image);
    if (scatter_slot != 0)
        scatter *= sampleImage(scatter_slot, uv).rgb;
    float anisotropy = clamp(sectionValue(sections, sections.scatter.w, scatter_anisotropy_image, scatter_anisotropy_channel, uv), -0.99, 0.99);
    return mediumOf(color, depth, scatter, anisotropy);
}

// How far `view` goes inside the glass's box from `world` on its front, as
// if the glass filled it unbent: 0 for a flat box, `fallback` without one.
float acrossBox(Glass glass, float3 world, float3 view, float fallback)
{
    float3 offset = world - glass.box_center.xyz;
    float nearest_exit = 1e30;
    uint flat_axes = 0;
    for (uint i = 0; i < 3; i++)
    {
        float3 axis = glass.box_axes[i].xyz;
        float length_squared = dot(axis, axis);
        if (length_squared <= 0.0)
        {
            flat_axes++;
            continue;
        }
        float along = dot(offset, axis) / length_squared;
        float step = dot(view, axis) / length_squared;
        if (abs(step) > 1e-6)
            nearest_exit = min(nearest_exit, (sign(step) - along) / step);
    }
    if (flat_axes == 3)
        return fallback;
    return flat_axes > 0 ? 0.0 : max(nearest_exit, 0.0);
}

// What `Pipeline.Blend.tinted` blends: `color` added to the target, and the
// target multiplied by `tint` first. Index 1 is the second output dual-source blending reads.
public struct TintedGlass
{
    [[vk::location(0)]]
    float4 color : SV_Target0;
    [[vk::location(0), vk::index(1)]]
    float4 tint : SV_Target1;
}

// Glass as `glassColor` draws it, but with no copy of what is behind: that
// is tinted by blending, as if crossing `transmission_depth` of the glass,
// with what scatters forward still let through and what turns back lit from
// the front. Nothing is bent or blurred.
public TintedGlass glassTinted<let detailed : bool>(Scene* scene, Sections* sections, Surface surface, float3 world, float4 position, float2 uv, float3 diffuse_light, float3 reflected_light)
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
    bool thin = (sections.bits & bit_thin_walled) != 0;

    float3 view = normalize(world - scene.camera.xyz);
    float inside = acrossBox(sections.glass, world, view, depth);
    float3 passed = color;
    float3 turned_back = float3(0.0);
    if (!thin && depth > 0.0)
    {
        Medium medium = mediumIn(sections, color, depth, uv);
        Crossing crossing = cross(medium, inside);
        float back = backScattered(medium.anisotropy);
        passed = crossing.direct + (1.0 - back) * crossing.scattered;
        turned_back = back * crossing.scattered * diffuse_light * scene.brightness;
    }
    if (!thin)
        passed *= 1.0 - schlickExit(max(surface.ior, 1.0), 1.0);

    float opacity = saturate(surface.opacity);
    TintedGlass result;
    result.color = float4(opacity * (lit + share * turned_back), opacity * (1.0 - share * luminance(passed)));
    result.tint = float4((1.0 - opacity) + opacity * share * passed, 1.0);
    return result;
}

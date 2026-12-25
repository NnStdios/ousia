// Glass: surfaces letting light through (OpenPBR transmission). Light from
// behind is read from a copy of the scene made just before the glass was
// drawn: the view ray bends in at the front, goes on inside to one of the
// glass's flat sides, or without those is marched against its back faces on
// screen, bends out (or reflects back in, a few times), and is marched on
// against the scene's depth.
// Where that ray leaves the screen or reaches something hidden or in front of
// the glass, the reflection probes stand in, and near the screen's edges
// the two fade into each other. Rough glass reads a blurrier
// level of the copy, as wide as its spread on screen, from which what is
// before the glass is left out (`GlassChain.Cover`). Dispersive glass
// follows the ray at several wavelengths, each bent by its own index, and
// adds them up into colour. Light scattered inside a murky glass is seen as
// a wider blur of what is behind, or of the light in front for what turns back.
// Without a copy (`Pipeline.Blend.tinted`), glass is drawn by `glassTinted`
// instead: what is behind is tinted by blending, unbent and unblurred.
// With distance, glass gives up its costliest parts as `GlassDetail` says:
// dispersion fades out; the traces inside and behind give way to rough ones
// with fewer steps; and bending fades into what `glassTinted` draws.

import scene;
import material_sections;
import ground_fog;
import ground_fogs;

// How hard the marches inside the glass and over the scene behind it try.
struct Effort
{
    // Steps marching inside the glass, and over the scene behind it.
    uint inside_steps;
    uint behind_steps;
    // Halvings refining where a march crossed.
    uint refine_steps;
    // Each step over the scene behind this much longer than the last.
    float behind_step_growth;
};

// Full detail.
Effort fullEffort()
{
    Effort effort = { 12, 20, 5, 1.45 };
    return effort;
}

// For glass far enough away that `GlassDetail.trace` gives full detail up:
// a third of the reads, marching as far behind in longer steps.
Effort roughEffort()
{
    Effort effort = { 4, 8, 2, 3.0 };
    return effort;
}
// Reflections off the inside of the faces before the ray is let out anyway.
static const uint internal_bounces_max = 2;
// The first step over the scene behind, in metres.
static const float behind_step_first = 0.04;
// How thick a surface of the scene is taken to be, in metres: a ray further
// behind it than this and its step passes behind it.
static const float hit_thickness = 0.25;
// How far in from the screen's edges, as a share of it, glass bends less,
// down to none at the edge, so rays leaving the screen show no seam.
static const float edge_fade = 0.08;
// The most of the copy's pixels, across, one pixel of glass takes in for how
// its rays part: at an outline they part without end.
static const float squeezed_pixels_max = 32.0;
// The projection scale `GlassDetail`'s distances are measured at; see
// `GlassDetail.reference_projection_scale`.
static const float detail_reference_projection_scale = 16.0 / 9.0;
// Indices of `Glass.detail_start`.
static const uint detail_dispersion = 0;
static const uint detail_trace = 1;
static const uint detail_refraction = 2;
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

// What a back face writes to `GlassTargets.back_format`: its stored depth
// and outward normal. A stored depth of 0, the far plane, is no back face.
// Where the scene hides the back face, as a floor the glass stands on or a
// frame it is sunk into does, the glass is seen through as far as that.
public float2 glassBack(Sections* sections, float4 position, float3 outward)
{
    Peel peel = sections.peel;
    float scene_depth = peel.scene != 0 ? depthImageAt(peel.scene, position.xy) : 0.0;
    peel.scene = 0;
    if (!peelKeeps(peel, position))
        discard;
    return float2(max(position.z, scene_depth), encodeNormal(normalize(outward)));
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

// Takes `ray`, inside the glass, on by `travelled` to the face with outward
// normal `normal`, and bends it out there or throws it back in; whether it got out.
bool leaveBy(inout Ray ray, float travelled, float3 normal, float ior)
{
    ray.inside += travelled;
    ray.origin += ray.direction * travelled;
    float3 out_direction = refract(ray.direction, -normal, ior);
    if (dot(out_direction, out_direction) > 0.0)
    {
        ray.direction = normalize(out_direction);
        ray.exit_transmittance = 1.0 - schlickExit(ior, dot(ray.direction, normal));
        return true;
    }
    ray.direction = reflect(ray.direction, -normal);
    return false;
}

// `throughInside` for glass whose flat sides are known: exact, whether the screen shows them or not.
Ray throughFlatSides(Sections* sections, Ray ray, float ior)
{
    for (uint bounce = 0; bounce <= exact_bounces_max; bounce++)
    {
        float travelled = no_side;
        float3 normal = ray.direction;
        for (uint i = 0; i < sections.flat_side_count; i++)
        {
            float4 side = sections.flat_sides[i];
            float toward = dot(side.xyz, ray.direction);
            if (toward <= 1e-6)
                continue;
            float away = max((side.w - dot(side.xyz, ray.origin)) / toward, 0.0);
            if (away >= travelled)
                continue;
            travelled = away;
            normal = side.xyz;
        }
        if (travelled >= no_side || leaveBy(ray, travelled, normal, ior))
            return ray;
    }
    return ray;
}

// Farther than any side.
static const float no_side = 1e30;
// How often a ray followed exactly may be thrown back inside the glass.
static const uint exact_bounces_max = 6;

// Marches `ray` inside the glass to its back faces, bending it out there or
// reflecting it back in.
Ray throughInside(Scene* scene, Glass glass, Ray ray, float ior, float reach, Effort effort)
{
    for (uint bounce = 0; bounce <= internal_bounces_max; bounce++)
    {
        float before = 0.0;
        float after = reach;
        float3 exit_normal = -ray.direction;
        bool crossed = false;
        for (uint i = 1; i <= effort.inside_steps; i++)
        {
            float t = reach * float(i) / float(effort.inside_steps);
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
        for (uint i = 0; crossed && i < effort.refine_steps; i++)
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

// How much of `GlassDetail` step `step` is given up at `world`: 0 kept, 1 given up.
float givenUp(Scene* scene, Glass glass, float3 world, uint step)
{
    if (glass.piece_size <= 0.0)
        return 0.0;
    float apparent = distance(world, scene.camera.xyz) * detail_reference_projection_scale / (scene.projection_scale.y * glass.piece_size);
    return saturate((apparent - glass.detail_start[step]) * glass.detail_inverse_fade[step]);
}


// Where a ray out of the glass meets the scene in the copy.
struct Behind
{
    float2 pixel;
    // How far the ray went to it, in metres.
    float travelled;
    // Whether the copy shows what the ray meets, from 0, when it left the
    // screen or went behind something, to 1.
    float shown;
};

// Marches `ray` once out of the glass at `straight`, the glass's own pixel,
// over the scene behind it.
Behind marchBehind(Scene* scene, Glass glass, Peel peel, Ray ray, float glass_depth, Projected straight, Effort effort)
{
    Behind seen = { straight.pixel, 0.0, 0.0 };
    float step = behind_step_first;
    float travelled = 0.0;
    for (uint i = 0; i < effort.behind_steps; i++)
    {
        travelled += step;
        Projected p = project(scene, glass, ray.origin + ray.direction * travelled);
        if (!p.in_front || !onScreen(glass, p.pixel))
        {
            seen.shown = 0.0;
            return seen;
        }
        seen.pixel = p.pixel;
        seen.travelled = travelled;
        seen.shown = 1.0;
        float scene_depth = behindDepthAt(glass, peel, p.pixel);
        if (p.depth <= scene_depth)
        {
            // In front of the scene again: passed behind something there?
            float scene_distance = p.near_depth_product / max(scene_depth, 1e-7);
            float point_distance = p.near_depth_product / max(p.depth, 1e-7);
            if (point_distance - scene_distance > hit_thickness + step)
            {
                seen.shown = 0.0;
                step *= effort.behind_step_growth;
                continue;
            }
            float low = travelled - step;
            float high = travelled;
            for (uint r = 0; r < effort.refine_steps; r++)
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
            // At an outline the scene there is far nearer than the ray, which went on behind it.
            float past = hit.near_depth_product / max(hit.depth, 1e-7) - hit.near_depth_product / max(hit_depth, 1e-7);
            if (past > same_min + 2.0 * (high - low))
            {
                seen.shown = 0.0;
                step *= effort.behind_step_growth;
                continue;
            }
            // What the copy shows there is in front of the glass, hiding what is behind it.
            if (hit_depth > glass_depth)
            {
                Behind unbent = { straight.pixel, 0.0, 0.0 };
                return unbent;
            }
            Behind found = { hit.pixel, high, 1.0 };
            return found;
        }
        step *= effort.behind_step_growth;
    }
    return seen;
}

// `full` turned into `rough` by `amount`.
Behind blendBehind(Behind full, Behind rough, float amount)
{
    Behind result = { lerp(full.pixel, rough.pixel, amount), lerp(full.travelled, rough.travelled, amount), lerp(full.shown, rough.shown, amount) };
    return result;
}

// `full` turned into `rough` by `amount`.
Ray blendRay(Ray full, Ray rough, float amount)
{
    Ray result = { lerp(full.origin, rough.origin, amount), normalize(lerp(full.direction, rough.direction, amount)), lerp(full.inside, rough.inside, amount), lerp(full.exit_transmittance, rough.exit_transmittance, amount) };
    return result;
}

// The ray out of the glass, and where it meets the scene behind, marched with `effort`.
struct Traced
{
    Ray ray;
    Behind behind;
};

// `view_inside` is how far the view ray goes inside unbent; 0 for `ray` already out.
Traced trace(Scene* scene, Glass glass, Peel peel, Ray ray, float view_inside, float ior, float glass_depth, Projected straight, Effort effort)
{
    Traced traced;
    traced.ray = ray;
    if (view_inside > 1e-4)
        traced.ray = throughInside(scene, glass, ray, ior, 3.0 * view_inside, effort);
    traced.behind = marchBehind(scene, glass, peel, traced.ray, glass_depth, straight, effort);
    return traced;
}

// `trace` with `rough` of the effort given up: 0 none, 1 all that may be.
Traced traceAt(Scene* scene, Glass glass, Peel peel, Ray ray, float view_inside, float ior, float glass_depth, Projected straight, float rough)
{
    if (rough <= 0.0)
        return trace(scene, glass, peel, ray, view_inside, ior, glass_depth, straight, fullEffort());
    Traced coarse = trace(scene, glass, peel, ray, view_inside, ior, glass_depth, straight, roughEffort());
    if (rough >= 1.0)
        return coarse;
    Traced full = trace(scene, glass, peel, ray, view_inside, ior, glass_depth, straight, fullEffort());
    Traced blend = { blendRay(full.ray, coarse.ray, rough), blendBehind(full.behind, coarse.behind, rough) };
    return blend;
}

// Where the copy is read for `behind`, which a ray turned by `bend` from the
// view meets, and in z how much what it shows there is right. A ray hardly
// bent that meets nothing on screen, or only near its edges, is read nearer
// `straight`, unbent, which is always on screen and hardly wrong; one bent far
// would show the wrong piece of the scene there, so nothing is right.
float3 readAt(Glass glass, float2 straight, Behind behind, float bend)
{
    float right = behind.shown * awayFromEdges(glass, behind.pixel);
    float far = smoothstep(bend_small, bend_large, bend);
    return float3(lerp(straight, behind.pixel, lerp(right, 1.0, far)), lerp(1.0, right, far));
}

// How far apart the view's unit vector and the bent ray's are for `readAt` to
// start, and to have given up, reading unbent.
static const float bend_small = 0.05;
static const float bend_large = 0.3;

// The light the probes hold for `ray` out of glass of `roughness`, softened,
// as their picture of the scene is a coarse one. As the copy has it, less the
// light of `fog` before the glass.
float3 probedBehind(Scene* scene, GroundFogSeen fog, Ray ray, float roughness)
{
    float3 light = probeLight(scene, ray.origin, ray.direction, max(roughness, probed_roughness_min), ray.direction, -1.0, sceneLight(scene, ray.direction));
    return fog.passed * scene.brightness * light;
}

static const float probed_roughness_min = 0.15;

// The light the copy shows at `pixel`, where `ray` out of the glass meets it,
// blurred over `spread` metres for each it goes, inside the glass too, and
// over `squeezed` pixels at least. Less the light of `fog`, which is
// before the glass, so that the glass does not tint it; bent to where less
// of it is, nothing is left.
float3 behindRead(Scene* scene, Glass glass, GroundFogSeen fog, float2 pixel, Ray ray, float squeezed, float spread)
{
    float pixels = spread > 0.0 ? blurredPixels(scene, glass, pixel, ray, spread) : 0.0;
    float level = clamp(log2(max(max(pixels, squeezed), 1.0)), 0.0, glass.behind_last_level);
    // Only frosted glass shows a level large enough for its pixels to be seen.
    float3 light = shownBehind(glass, pixel, level, pixels > 1.0);
    return max(light - fog.light, 0.0);
}

// How many pixels wide light of `ray` out of the glass is blurred at `pixel`
// by spreading `spread` metres a metre. Measured to how far away the light of
// as large a blur comes from on the whole, not to what the ray itself meets:
// that jumps at every outline, which would show through the blur.
float blurredPixels(Scene* scene, Glass glass, float2 pixel, Ray ray, float spread)
{
    float exit_distance = mul(float4(ray.origin, 1.0), scene.view).z;
    float forward = max(mul(float4(ray.direction, 0.0), scene.view).z, 0.1);
    float near = mul(float4(ray.origin, 1.0), scene.view_projection).z;
    float pixels = blur_guess_pixels;
    for (uint i = 0; i < blur_guesses; i++)
    {
        float depth = max(storedToDepth(glass, storedAround(glass, pixel, clamp(log2(max(pixels, 1.0)), 0.0, glass.behind_last_level))), 1e-6);
        float away = max(near / depth, exit_distance);
        float width = spread * ((away - exit_distance) / forward + ray.inside);
        pixels = width * scene.projection_scale.y * 0.5 * abs(glass.viewport.w) / max(away, 1e-4);
    }
    return pixels;
}

// How wide a blur `blurredPixels` starts from, and how often it looks again.
static const float blur_guess_pixels = 32.0;
static const uint blur_guesses = 3;

// The scene's depth as stored around `pixel`, `level` levels down the copy,
// of what the copy does not leave out.
float storedAround(Glass glass, float2 pixel, float level)
{
    float below = floor(level);
    float above = min(below + 1.0, glass.behind_last_level);
    Texture2D copy = textures[NonUniformResourceIndex(glass.behind)];
    float2 below_uv = pixel / exp2(below) / levelSize(glass, below);
    float2 above_uv = pixel / exp2(above) / levelSize(glass, above);
    float stored = lerp(copy.SampleLevel(clamp_sampler, below_uv, below).a, copy.SampleLevel(clamp_sampler, above_uv, above).a, level - below);
    if (glass.coverage == 0)
        return stored;
    float left = lerp(plainCoverage(glass, below_uv, below), plainCoverage(glass, above_uv, above), level - below);
    return stored / max(left, coverage_min);
}

// The least of the copy taken to be there, not to divide by nothing.
static const float coverage_min = 1e-4;

// How much of whole level `level` of the copy is left in it at `uv`.
float plainCoverage(Glass glass, float2 uv, float level)
{
    return level < 1.0 ? 1.0 : textures[NonUniformResourceIndex(glass.coverage)].SampleLevel(clamp_sampler, uv, level - 1.0).r;
}

// Of level `level` of the copy, in its pixels. Halves are rounded down, so
// a level does not reach quite as far as the one above it.
float2 levelSize(Glass glass, float level)
{
    return max(floor(round(1.0 / glass.inverse_size) / exp2(level)), 1.0);
}

// The light of the copy at `pixel` of its first level, `level` levels down,
// `smooth` between its pixels or not. Where little there is not left out, it
// is taken from farther round too.
float3 shownBehind(Glass glass, float2 pixel, float level, bool smooth)
{
    float4 shown = copyAt(glass, pixel, level, smooth);
    if (glass.coverage == 0)
        return shown.rgb;
    for (uint i = 0; i < wider_reads_max && shown.a < coverage_enough && level < glass.behind_last_level; i++)
    {
        level = min(level + 1.0, glass.behind_last_level);
        shown += (1.0 - shown.a / coverage_enough) * copyAt(glass, pixel, level, smooth);
    }
    return shown.rgb / max(shown.a, coverage_min);
}

// How much of the copy has to be left where it is read for that to do, and
// how many levels farther down it is looked for.
static const float coverage_enough = 0.15;
static const uint wider_reads_max = 4;

// The copy at `pixel`, `level` levels down, its colour times how much of it is left, which is in w.
float4 copyAt(Glass glass, float2 pixel, float level, bool smooth)
{
    float below = floor(level);
    float above = min(below + 1.0, glass.behind_last_level);
    if (smooth)
        return lerp(smoothLevel(glass, pixel, below), smoothLevel(glass, pixel, above), level - below);
    float2 uv = pixel * glass.inverse_size;
    float3 light = textures[NonUniformResourceIndex(glass.behind)].SampleLevel(clamp_sampler, uv, level).rgb;
    return float4(light, glass.coverage != 0 ? lerp(plainCoverage(glass, uv, below), plainCoverage(glass, uv, above), level - below) : 1.0);
}

// One level of the copy as `copyAt` has it, smooth between its pixels, as a small
// level read plainly shows them as squares. The first level is sharp, and stays so.
float4 smoothLevel(Glass glass, float2 pixel, float level)
{
    if (level < 1.0)
        return float4(textures[NonUniformResourceIndex(glass.behind)].SampleLevel(clamp_sampler, pixel * glass.inverse_size, 0.0).rgb, 1.0);
    float2 texel_size = 1.0 / levelSize(glass, level);
    float2 uv = pixel / exp2(level) * texel_size;
    return float4(cubicRead(glass.behind, uv, texel_size, level), glass.coverage != 0 ? cubicRead(glass.coverage, uv, texel_size, level - 1.0).r : 1.0);
}

// Glass rougher than this is blurred too much for rays to help, which are sharp.
static const float traced_roughness_max = 0.1;
// How far into the glass, m, a ray that left it starts, to meet what the glass stands on.
static const float traced_overlap = 0.002;
// The most a ray that left it widens, m per m: rays part without end where faces meet.
static const float traced_spread_max = 0.03;
// How far apart what a ray met and what the screen shows there may be to be
// the same, as a share of their distance, and at least in metres.
static const float same_share = 0.01;
static const float same_min = 0.02;

// `throughInside` with rays against the glass's own faces, from any side of it.
Ray tracedInside(Scene* scene, Ray ray, float ior)
{
    for (uint bounce = 0; bounce <= exact_bounces_max; bounce++)
    {
        float travelled;
        float3 exit_normal;
        // Glass without a far side has no inside.
        if (!glassExit(scene, ray.origin, ray.direction, travelled, exit_normal) || leaveBy(ray, travelled, exit_normal, ior))
            return ray;
    }
    return ray;
}

// How much `value` differs from one pixel to the next.
float widest(float3 value)
{
    return max(length(ddx(value)), length(ddy(value)));
}

// What a ray out of the glass meets.
struct TracedBehind
{
    Behind behind;
    // Its light where the screen does not show it, less what `fog` before the glass keeps.
    float3 light;
    // How much the screen shows it, 0 to 1.
    float shown;
};

// A ray turned less than this from the view, as through a pane, crosses the
// glass the screen shows it behind. The cosine of 0.02 radians.
static const float unbent_cosine = 0.9998;

// Whether the glass the screen shows before what a ray from `origin` met, at
// `p`, is the glass the ray crosses on its way there, or neither has any.
bool sameGlassShown(Scene* scene, Glass glass, Peel peel, float3 origin, float3 direction, float distance, Projected p, bool may_cross)
{
    // Glass of other groups is in the copy too, but in no layer of this one,
    // and glass drawn by itself has no layers at all.
    bool may_show = !inRect(glass, p.pixel) || peel.layer == 0;
    if (!may_show && peel.farther != 0)
    {
        float layer = depthImageAt(peel.farther, p.pixel);
        may_show = layer < no_layer && storedToDepth(glass, layer) > p.depth;
    }
    if (!may_cross && !may_show)
        return true;
    float3 met = origin + direction * distance;
    if (dot(normalize(met - scene.camera.xyz), direction) > unbent_cosine)
        return true;
    uint crossed = may_cross ? glassNear(scene, met, -direction, distance - 2.0 * traced_overlap) : no_glass;
    if (!may_show)
        return crossed == no_glass;
    float3 to_eye = scene.camera.xyz - met;
    float eye_distance = length(to_eye);
    return crossed == glassNear(scene, met, to_eye / eye_distance, eye_distance);
}

// Where `behindFrost` first looks, m behind the frosted glass, and how often it looks again.
static const float frost_guess = 2.0;
static const uint frost_guesses = 5;
// A ray going less than this forward for each metre finds nothing on the screen.
static const float frost_forward_min = 0.1;

// The light a ray along `direction` gathers behind frosted glass it met at
// `at`, blurred over `spread` metres a metre, from the copy, which need not
// hold that glass itself. In w how much the screen shows it, 0 to 1. Like
// `blurredPixels` it goes by the blurred depth, or outlines would show.
float4 behindFrost(Scene* scene, Glass glass, float3 at, float3 direction, float spread)
{
    float glass_distance = mul(float4(at, 1.0), scene.view).z;
    float forward = mul(float4(direction, 0.0), scene.view).z;
    if (forward <= frost_forward_min)
        return float4(0.0);
    float travelled = frost_guess;
    float level = 0.0;
    float2 pixel = float2(0.0);
    for (uint i = 0; i < frost_guesses; i++)
    {
        Projected p = project(scene, glass, at + direction * travelled);
        if (!p.in_front || !onScreen(glass, p.pixel))
            return float4(0.0);
        pixel = p.pixel;
        float pixels = spread * travelled * scene.projection_scale.y * 0.5 * abs(glass.viewport.w) / max(glass_distance + forward * travelled, 1e-4);
        level = clamp(log2(max(pixels, 1.0)), 0.0, glass.behind_last_level);
        float shown_distance = p.near_depth_product / max(storedToDepth(glass, storedAround(glass, pixel, level)), 1e-6);
        travelled = max(shown_distance - glass_distance, 0.0) / forward;
    }
    // What is before the frosted glass hides what is behind it.
    float shown = saturate(travelled / same_min) * saturate(forward / frost_forward_min - 1.0) * awayFromEdges(glass, pixel);
    return float4(shownBehind(glass, pixel, level, true), shown);
}

// `parting` is how far apart the rays of pixels side by side leave the glass, m,
// in x, and how much their directions differ, in y.
TracedBehind tracedBehind(Scene* scene, Glass glass, Peel peel, GroundFogSeen fog, Ray ray, float2 parting, Projected straight)
{
    float3 origin = ray.origin - ray.direction * traced_overlap;
    bool crosses_glass;
    RayHit hit = solidBehind(scene, origin, ray.direction, crosses_glass);
    // Frosted glass is looked for on the screen itself, which shows it with all that is blurred in it.
    Frost frost = { no_frost, 0.0 };
    float3 tint = float3(1.0);
    if (crosses_glass)
        frost = frostBefore(scene, origin, ray.direction, hit.distance, tint);
    bool frosted = frost.distance < no_frost;
    float met = min(hit.distance, frost.distance);
    Projected p = project(scene, glass, origin + ray.direction * met);
    TracedBehind traced = { { straight.pixel, met, 1.0 }, float3(0.0), 0.0 };
    if (p.in_front && onScreen(glass, p.pixel))
    {
        traced.behind.pixel = p.pixel;
        float distance = p.near_depth_product / max(p.depth, 1e-7);
        // Glass drawn before this is in the copy, but in no depth: it shows unless something solid hides it.
        bool drawn_before = frosted && distance > glass.far && inRect(glass, p.pixel);
        float solid = storedToDepth(glass, depthImageAt(glass.behind_depth, p.pixel));
        float there = !frosted ? solid : drawn_before ? max(solid, p.depth) : behindDepthAt(glass, peel, p.pixel);
        float shown_distance = p.near_depth_product / max(there, 1e-7);
        float apart = abs(distance - shown_distance) / max(distance * same_share, same_min);
        // Past the reach of rays there is only the sky.
        traced.shown = hit.found || frosted ? saturate(2.0 - apart) : (there <= 0.0 ? 1.0 : 0.0);
        if (traced.shown > 0.0)
        {
            bool same = frosted
                ? glassNear(scene, origin + ray.direction * (met - traced_overlap), -ray.direction, met - 3.0 * traced_overlap) == no_glass
                : sameGlassShown(scene, glass, peel, origin, ray.direction, hit.distance, p, crosses_glass);
            if (!same)
                traced.shown = 0.0;
        }
        traced.shown *= awayFromEdges(glass, p.pixel);
    }
    if (traced.shown >= 1.0)
        return traced;
    if (frosted)
    {
        float4 copied = behindFrost(scene, glass, origin + ray.direction * met, ray.direction, square(frost.roughness));
        float3 probed = float3(0.0);
        if (copied.w < 1.0)
            probed = fog.passed * scene.brightness * lightThroughFrost(scene, frost, origin, ray.direction);
        traced.light = tint * lerp(probed, max(copied.rgb - fog.light, 0.0), copied.w);
    }
    else
        traced.light = fog.passed * scene.brightness * lightBehind(scene, hit, crosses_glass, origin, ray.direction, min(parting.x / max(hit.distance, traced_overlap) + parting.y, traced_spread_max));
    return traced;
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
// `rough` is how much of the full traces inside and behind are given up for rough ones.
// What `fog` before the glass lets through of it, without that fog's own light.
float3 seenThrough(Scene* scene, Sections* sections, Glass glass, GroundFogSeen fog, float3 world, float3 view, float3 normal, float view_inside, float glass_depth, float ior, bool thin, float3 color, float depth, Medium medium, float roughness, float3 front_light, float rough)
{
    Ray ray = { world, view, 0.0, 1.0 };
    float3 bent = refract(view, normal, 1.0 / ior);
    bool bends = !thin && dot(bent, bent) > 0.0;
    if (bends)
        ray.direction = normalize(bent);
    float spread = 2.0 * square(roughness) * (1.0 - 1.0 / ior);
    Projected straight = project(scene, glass, world);
    float inside = bends ? view_inside : 0.0;
    Traced traced = { ray, { straight.pixel, 0.0, 1.0 } };
    // Its sides say exactly where the ray leaves; only then does it need no march.
    bool flat_sided = bends && sections.flat_side_count > 0;
    if (flat_sided)
    {
        ray = throughFlatSides(sections, ray, ior);
        inside = 0.0;
    }
    // Where the copy is read, and in z how much that is right; else `other_light` is.
    float3 read = float3(straight.pixel, 1.0);
    float3 other_light = float3(0.0);
    bool by_rays = false;
    // By itself, so that shaders without rays hold none of it.
    if (traces_reflections)
    {
        by_rays = bends && roughness < traced_roughness_max && bendsGlassByRays(scene);
        if (by_rays)
            traced.ray = flat_sided ? ray : tracedInside(scene, ray, ior);
        float2 parting = float2(widest(traced.ray.origin), widest(traced.ray.direction));
        if (by_rays)
        {
            TracedBehind found = tracedBehind(scene, glass, sections.peel, fog, traced.ray, parting, straight);
            traced.behind = found.behind;
            read = float3(lerp(straight.pixel, found.behind.pixel, awayFromEdges(glass, found.behind.pixel)), found.shown);
            other_light = found.light;
        }
    }
    if (!by_rays)
    {
        traced = traceAt(scene, glass, sections.peel, ray, inside, ior, glass_depth, straight, rough);
        read = readAt(glass, straight.pixel, traced.behind, distance(traced.ray.direction, view));
        if (read.z < 1.0)
            other_light = probedBehind(scene, fog, traced.ray, roughness);
    }
    ray = traced.ray;
    // Where the glass squeezes much of the scene into few pixels, each takes in all of its share.
    float squeezed = min(max(length(ddx(traced.behind.pixel)), length(ddy(traced.behind.pixel))), squeezed_pixels_max);
    float3 sharp = read.z > 0.0 ? behindRead(scene, glass, fog, read.xy, ray, squeezed, spread) : float3(0.0);
    sharp = lerp(other_light, sharp, read.z);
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
        float3 diffused = lerp(other_light, behindRead(scene, glass, fog, read.xy, ray, squeezed, wide), by_rays ? 1.0 : read.z);
        float back = backScattered(g);
        light += crossing.scattered * ((1.0 - back) * diffused + back * fog.passed * front_light);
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
// is behind it seen through. Premultiplied by its opacity. `peelOut` comes before any light is worked out.
public float4 glassColor<let detailed : bool>(Scene* scene, Sections* sections, Surface surface, float3 world, float4 position, float2 uv, float3 diffuse_light, float3 reflected_light)
{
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
    GroundFogSeen fog = groundFogBefore(scene, world, position);

    float tinted = givenUp(scene, glass, world, detail_refraction);
    float rough = givenUp(scene, glass, world, detail_trace);
    dispersion *= 1.0 - givenUp(scene, glass, world, detail_dispersion);
    bool disperses = !thin && dispersion > 0.0 && abbe > 0.0 && glass.spectrum_samples > 1 && ior > 1.0;
    float3 seen = float3(0.0);
    if (tinted < 1.0 && !disperses)
    {
        seen = seenThrough(scene, sections, glass, fog, world, view, surface.normal, view_inside, glass_depth, ior, thin, color, depth, medium, surface.roughness, front_light, rough);
    }
    else if (tinted < 1.0)
    {
        float effective_abbe = abbe / dispersion;
        float3 sum = float3(0.0);
        float3 weights = float3(0.0);
        for (uint i = 0; i < glass.spectrum_samples; i++)
        {
            float wavelength = sampledWavelength(i, glass.spectrum_samples);
            float3 rgb = wavelengthRgb(wavelength);
            float bent_ior = max(iorAt(ior, effective_abbe, wavelength), 1.0);
            sum += rgb * seenThrough(scene, sections, glass, fog, world, view, surface.normal, view_inside, glass_depth, bent_ior, thin, color, depth, medium, surface.roughness, front_light, rough);
            weights += rgb;
        }
        // Each colour divided by its weights' sum, so white light stays white.
        seen = sum / max(weights, 1e-4);
    }
    if (tinted > 0.0)
    {
        // What `glassTinted` would make of the copy here, so giving bending up shows no seam.
        Tint tint = tintOf(scene, sections, surface, color, depth, acrossBox(glass, world, view, depth), thin, diffuse_light, uv);
        float3 straight_behind = textures[NonUniformResourceIndex(glass.behind)].SampleLevel(clamp_sampler, position.xy * glass.inverse_size, 0.0).rgb - fog.light;
        seen = lerp(seen, fog.passed * tint.turned_back + tint.passed * straight_behind, tinted);
    }
    float3 total = fog.passed * lit + share * seen + fog.light;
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
    Tint tint = tintOf(scene, sections, surface, color, depth, acrossBox(sections.glass, world, view, depth), thin, diffuse_light, uv);

    float opacity = saturate(surface.opacity);
    TintedGlass result;
    result.tint = float4((1.0 - opacity) + opacity * share * tint.passed, 1.0);
    float3 added = groundFogOverTinted(groundFogBefore(scene, world, position), opacity * (lit + share * tint.turned_back), result.tint.rgb);
    result.color = float4(added, opacity * (1.0 - share * luminance(tint.passed)));
    return result;
}

// What glass tinting by blending lets through of what is behind it, and
// adds of the light in front its murk turns back.
struct Tint
{
    float3 passed;
    float3 turned_back;
};

// As if crossing `inside` metres of the glass, unbent.
Tint tintOf(Scene* scene, Sections* sections, Surface surface, float3 color, float depth, float inside, bool thin, float3 diffuse_light, float2 uv)
{
    Tint tint = { color, float3(0.0) };
    if (!thin && depth > 0.0)
    {
        Medium medium = mediumIn(sections, color, depth, uv);
        Crossing crossing = cross(medium, inside);
        float back = backScattered(medium.anisotropy);
        tint.passed = crossing.direct + (1.0 - back) * crossing.scattered;
        tint.turned_back = back * crossing.scattered * diffuse_light * scene.brightness;
    }
    if (!thin)
        tint.passed *= 1.0 - schlickExit(max(surface.ior, 1.0), 1.0);
    return tint;
}

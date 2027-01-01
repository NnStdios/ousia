// Reflections of moving things, and of the map if asked for, traced with ray
// queries against `TracedScene`.
// Only modules exporting `traces_reflections` as true hold any of it, as a GPU
// without ray queries cannot load the rest.

implementing scene;

// Set by the `*_traced` modules.
public extern static const bool traces_reflections = false;

// Must match `TracedPart` in src/renderer/vulkan/traced_things.zig.
public struct TracedPart
{
    Material material;
    uint first_index;
    uint bits;
    // Glass only: what one face lets through, and what the inside takes per metre.
    float3 tint;
    // The map's only, as `DrawConstants` in world_pass.slang has them.
    uint lightmap;
    float3 absorption;
    uint sky_lightmaps;
};

// Must match `TracedPart.Bits` there.
static const uint part_is_glass = 1;
static const uint part_tints_from_behind = 2;
static const uint part_is_frosted = 4;

// Must match `TracedThing` there. Read it through a pointer, never a copy.
public struct TracedThing
{
    DrawData* data;
    Vertex* vertices;
    uint* indices;
    uint first_part;
    uint first_light;
    uint light_count;
    // 1 for the map, which is in world space and has no `data`.
    uint is_map;
};

// Must match `TracedScene` there.
public struct TracedScene
{
    // The top level's device address.
    uint2 structure;
    float distance_max;
    float roughness_max;
    // 0 mirrors nothing.
    uint bounces;
    // Which masks have anything in them for reflections, but for `mask_moving` and `mask_blocker`.
    uint masks;
    TracedThing* things;
    TracedPart* parts;
    // Unlike `Scene.lights`, those off the screen too.
    Light* lights;
    // Whether rays find the shadows of lights; the map is always met by those.
    uint shades_lights;
    // Whether they find what is seen through glass; the map is then met by all.
    uint bends_glass;
};

// Must match `Mask` there.
static const uint mask_moving = 1;
static const uint mask_blocker = 2;
static const uint mask_moving_glass = 4;
static const uint mask_map_glass = 8;
static const uint mask_map = 16;

RaytracingAccelerationStructure structureOf(uint2 address)
{
    return spirv_asm { result:$$RaytracingAccelerationStructure = OpConvertUToAccelerationStructureKHR $address; };
}

// A ray that is safe to trace. One that starts or points nowhere, as a surface shader's
// bad normal makes, can hang the GPU: that one is so short that it meets nothing.
RayDesc rayOf(float3 origin, float nearest, float3 direction, float farthest)
{
    bool is_ray = all(isfinite(origin)) && all(isfinite(direction)) && dot(direction, direction) > 1e-8 && farthest >= nearest;
    if (!is_ray)
        return { float3(0.0), 0.0, float3(0.0, 1.0, 0.0), 0.0 };
    return { origin, nearest, direction, farthest };
}

public struct RayHit
{
    public float distance;
    public uint thing;
    public uint part;
    public uint triangle;
    public float2 barycentrics;
    public bool found;
};

// The nearest of what moves and of the map, if it is there to be met. Holes cut
// out by a material are seen through; `spread` is how fast the ray widens.
// `crosses_glass` is whether the ray may meet the front of the glass of `glass_masks`, even
// behind the thing: one ray for both, as few pixels need another for the tint.
RayHit nearestThing(TracedScene* t, float3 origin, float3 direction, float spread, uint glass_masks, out bool crosses_glass)
{
    crosses_glass = false;
    RayHit hit = { t.distance_max, 0, 0, 0, float2(0.0), false };
    RayDesc ray = rayOf(origin, 0.0, direction, t.distance_max);
    RayQuery<RAY_FLAG_CULL_BACK_FACING_TRIANGLES> query;
    query.TraceRayInline(structureOf(t.structure), RAY_FLAG_NONE, mask_moving | glass_masks | (t.masks & mask_map), ray);
    while (query.Proceed())
    {
        TracedThing* thing = &t.things[query.CandidateInstanceID()];
        TracedPart* part = &t.parts[thing.first_part + query.CandidateGeometryIndex()];
        // Glass is left uncommitted, so that the ray goes on.
        if ((part.bits & part_is_glass) != 0)
            crosses_glass = true;
        else if (!isCutOut(thing, part, query.CandidatePrimitiveIndex(), query.CandidateTriangleBarycentrics(), query.CandidateTriangleRayT() * spread))
            query.CommitNonOpaqueTriangleHit();
    }
    if (query.CommittedStatus() != COMMITTED_TRIANGLE_HIT)
        return hit;
    hit.distance = query.CommittedRayT();
    hit.thing = query.CommittedInstanceID();
    hit.part = query.CommittedGeometryIndex();
    hit.triangle = query.CommittedPrimitiveIndex();
    hit.barycentrics = query.CommittedTriangleBarycentrics();
    hit.found = true;
    return hit;
}

// Whether the material of `part` leaves a hole where a ray `width` metres wide meets it.
bool isCutOut(TracedThing* thing, TracedPart* part, uint triangle, float2 barycentrics, float width)
{
    uint first = part.first_index + triangle * 3;
    Vertex a = thing.vertices[thing.indices[first]];
    Vertex b = thing.vertices[thing.indices[first + 1]];
    Vertex c = thing.vertices[thing.indices[first + 2]];
    float3 w = float3(1.0 - barycentrics.x - barycentrics.y, barycentrics);
    Material material = part.material;
    float opacity = unpackHalfFloats(material.base_color).a * dot(w, float3(unpackColor(a.color).a, unpackColor(b.color).a, unpackColor(c.color).a));
    uint slot = imageSlot(material, opacity_image);
    if (slot != 0)
    {
        // Not by how a moving thing is scaled, which is near enough for a hole.
        float footprint = width * uvPerMetre(a, b, c, length(cross(b.position - a.position, c.position - a.position)));
        opacity *= sampleHit(slot, a.uv * w.x + b.uv * w.y + c.uv * w.z, footprint)[(material.bits >> opacity_channel) & 3];
    }
    return saturate(opacity) < alphaCutoff(material);
}

// How much of an image a metre of a triangle crosses, `twice_area` in square metres.
float uvPerMetre(Vertex a, Vertex b, Vertex c, float twice_area)
{
    float2 e1 = b.uv - a.uv;
    float2 e2 = c.uv - a.uv;
    return sqrt(abs(e1.x * e2.y - e1.y * e2.x) / max(twice_area, 1e-12));
}

bool isBlocked(TracedScene* t, float3 origin, float3 direction, float distance)
{
    RayDesc ray = rayOf(origin, 0.0, direction, distance);
    RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH | RAY_FLAG_CULL_BACK_FACING_TRIANGLES> query;
    query.TraceRayInline(structureOf(t.structure), RAY_FLAG_NONE, mask_blocker, ray);
    query.Proceed();
    return query.CommittedStatus() == COMMITTED_TRIANGLE_HIT;
}

// How far the nearest wall is, or the ray's reach. Not with the map there to be met.
float wallDistance(TracedScene* t, float3 origin, float3 direction)
{
    RayDesc ray = rayOf(origin, 0.0, direction, t.distance_max);
    RayQuery<RAY_FLAG_FORCE_OPAQUE | RAY_FLAG_CULL_BACK_FACING_TRIANGLES> query;
    query.TraceRayInline(structureOf(t.structure), RAY_FLAG_NONE, mask_blocker, ray);
    query.Proceed();
    return query.CommittedStatus() == COMMITTED_TRIANGLE_HIT ? query.CommittedRayT() : t.distance_max;
}

// The first frosted glass on a ray's way: nothing behind it is seen sharp.
public struct Frost
{
    // `no_frost` where there is none.
    public float distance;
    // As rough as a surface mirroring as blurry as the glass is seen through.
    public float roughness;
};

public static const float no_frost = 1e30;

// What the panes of `masks` let through of light crossing them within
// `distance`, and the first of them that is frosted. Front faces tint; the way inside is the distances of the faces
// it leaves by less those it enters by, whatever order they come in, and
// `distance` for what it is still in at its end.
public float3 glassTint(TracedScene* t, float3 origin, float3 direction, float distance, uint masks, out Frost frost)
{
    frost = { no_frost, 0.0 };
    if ((t.masks & masks) == 0)
        return float3(1.0);
    float3 tint = float3(1.0);
    float3 absorbed = float3(0.0);
    // What the glass it entered and has not left takes, per metre.
    float3 still_in = float3(0.0);
    RayDesc ray = rayOf(origin, 0.0, direction, distance);
    RayQuery<RAY_FLAG_CULL_OPAQUE> query;
    query.TraceRayInline(structureOf(t.structure), RAY_FLAG_NONE, masks, ray);
    while (query.Proceed())
    {
        if (query.CandidateType() != CANDIDATE_NON_OPAQUE_TRIANGLE)
            continue;
        TracedThing* thing = &t.things[query.CandidateInstanceID()];
        TracedPart* part = &t.parts[thing.first_part + query.CandidateGeometryIndex()];
        // Moving things with glass may have cut-out parts too.
        if ((part.bits & part_is_glass) == 0)
            continue;
        bool enters = query.CandidateTriangleFrontFace();
        if ((part.bits & part_is_frosted) != 0 && query.CandidateTriangleRayT() < frost.distance)
        {
            float4 values = unpackHalfFloats(part.material.surface);
            frost.distance = query.CandidateTriangleRayT();
            frost.roughness = values.z * sqrt(2.0 * (1.0 - 1.0 / max(values.w, 1.0)));
        }
        absorbed += part.absorption * (enters ? -query.CandidateTriangleRayT() : query.CandidateTriangleRayT());
        still_in += enters ? part.absorption : -part.absorption;
        if (enters || (part.bits & part_tints_from_behind) != 0)
            tint *= part.tint;
    }
    // A ray that starts in glass leaves more than it enters. Rounding must not count over a long way.
    absorbed += select(still_in > 1e-3, still_in, float3(0.0)) * distance;
    return tint * exp(-max(absorbed, 0.0));
}

float4 sampleHit(uint slot, float2 uv, float footprint)
{
    uint width;
    uint height;
    Texture2D image = textures[NonUniformResourceIndex(slot & 0xfff)];
    image.GetDimensions(width, height);
    float level = log2(max(footprint * sqrt(float(width) * float(height)), 1e-6));
    return image.SampleLevel(material_samplers[NonUniformResourceIndex(slot >> 12)], uv, level);
}

// How much of `light`, the unit `direction` toward it, reaches `world`: 0
// behind anything solid, else coloured by the glass on the way. `face` is the
// surface's normal without a normal map.
float3 tracedShadow(TracedScene* t, Light light, float3 world, float3 face, float3 direction)
{
    // Its own fitting casts none. Must match `LightShadowFace.of`.
    float near = clamp(light.range * 0.02, 0.05, 0.12);
    float distance = length(light.position - world) - near;
    if (distance <= 0.0)
        return float3(1.0);
    float3 origin = world + face * (dot(face, direction) < 0.0 ? -ray_offset : ray_offset);
    RayDesc ray = rayOf(origin, 0.0, direction, distance);
    RayQuery<RAY_FLAG_ACCEPT_FIRST_HIT_AND_END_SEARCH> query;
    query.TraceRayInline(structureOf(t.structure), RAY_FLAG_NONE, mask_moving | mask_map, ray);
    while (query.Proceed())
    {
        TracedThing* thing = &t.things[query.CandidateInstanceID()];
        TracedPart* part = &t.parts[thing.first_part + query.CandidateGeometryIndex()];
        if ((part.bits & part_is_glass) == 0 && !isCutOut(thing, part, query.CandidatePrimitiveIndex(), query.CandidateTriangleBarycentrics(), query.CandidateTriangleRayT() * pixel_spread))
            query.CommitNonOpaqueTriangleHit();
    }
    if (query.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
        return float3(0.0);
    Frost frost;
    return glassTint(t, origin, direction, distance, mask_moving_glass | mask_map_glass, frost);
}

struct ShadedHit
{
    float3 light;
    float3 specular_albedo;
    float3 world;
    float3 geometric_normal;
    Surface surface;
    float own;
    float3 mirrored_direction;
    // The baked light it mirrors where no probe reaches.
    float3 fallback;
};

// How much of the grid's plane a ray `width` wide along `direction` covers: more
// along its way, the flatter it meets the surface.
float2 gridWidth(float width, float3 direction, float3 normal)
{
    float facing = max(abs(dot(direction, normal)), 0.02);
    return width * (1.0 + abs(gridPlane(direction, normal)) * (1.0 / facing - 1.0));
}

ShadedHit shadeHit(Scene* scene, TracedScene* t, RayHit hit, float3 direction, float spread)
{
    TracedThing* thing = &t.things[hit.thing];
    TracedPart* part = &t.parts[thing.first_part + hit.part];
    uint first = part.first_index + hit.triangle * 3;
    Vertex a = thing.vertices[thing.indices[first]];
    Vertex b = thing.vertices[thing.indices[first + 1]];
    Vertex c = thing.vertices[thing.indices[first + 2]];
    float3 w = float3(1.0 - hit.barycentrics.x - hit.barycentrics.y, hit.barycentrics);
    bool is_map = thing.is_map != 0;
    float4x4 model = is_map ? identity : thing.data.model;
    float3 position = a.position * w.x + b.position * w.y + c.position * w.z;
    float3 edge_b = mul(float4(b.position - a.position, 0.0), model).xyz;
    float3 edge_c = mul(float4(c.position - a.position, 0.0), model).xyz;
    // As long as twice the triangle's area, so taken after the model's scale.
    float3 cross_world = cross(edge_b, edge_c);
    float2 uv = a.uv * w.x + b.uv * w.y + c.uv * w.z;
    float footprint = hit.distance * spread * uvPerMetre(a, b, c, length(cross_world));

    Material material = part.material;
    float4 values = unpackHalfFloats(material.surface);
    float4 specular = unpackHalfFloats(material.specular_color);
    float4 vertex_color = unpackColor(a.color) * w.x + unpackColor(b.color) * w.y + unpackColor(c.color) * w.z;
    Surface surface;
    surface.base_color = unpackHalfFloats(material.base_color).rgb * srgbToLinear(vertex_color.rgb);
    uint slot = imageSlot(material, base_color_image);
    if (slot != 0)
        surface.base_color *= sampleHit(slot, uv, footprint).rgb;
    surface.metalness = values.x;
    surface.roughness = values.z;
    slot = imageSlot(material, roughness_image);
    if (slot != 0)
        surface.roughness *= sampleHit(slot, uv, footprint)[(material.bits >> roughness_channel) & 3];
    slot = imageSlot(material, metalness_image);
    if (slot != 0)
        surface.metalness *= sampleHit(slot, uv, footprint)[(material.bits >> metalness_channel) & 3];
    surface.emission = unpackHalfFloats(material.emission).rgb;
    slot = imageSlot(material, emission_color_image);
    if (slot != 0)
        surface.emission *= sampleHit(slot, uv, footprint).rgb;
    surface.specular_color = specular.rgb;
    surface.specular_weight = specular.a;
    surface.ior = values.w;
    surface.diffuse_roughness = 0.0;
    surface.anisotropy = 0.0;
    surface.tangent = float3(0.0);
    surface.opacity = 1.0;
    float3 n = normalize(mul(float4(a.normal * w.x + b.normal * w.y + c.normal * w.z, 0.0), model).xyz);
    float3 v = -direction;
    if (dot(n, v) < 0.0)
        n = normalize(n - 2.0 * dot(n, v) * v);
    surface.normal = n;
    noLayers(surface);
    noSubsurface(surface);

    ShadedHit shaded;
    shaded.surface = surface;
    shaded.world = mul(float4(position, 1.0), model).xyz;
    float3 g = normalize(cross_world);
    shaded.geometric_normal = dot(g, v) < 0.0 ? -g : g;
    Response response = respond<false>(surface, v, scene.layer_tables);
    float2 lightmap_uv = a.lightmap_uv * w.x + b.lightmap_uv * w.y + c.lightmap_uv * w.z;
    float3 diffuse = is_map ? bakedMapLight(scene, part, lightmap_uv, n) : bakedModelLight(thing.data, scene, n);
    shaded.own = luminance(diffuse);
    shaded.light = surface.emission + response.diffuse_albedo * diffuse;
    for (uint i = 0; i < thing.light_count; i++)
        shaded.light += lightFrom<false>(scene, t.lights[thing.first_light + i], surface, response, shaded.world, v, shaded.geometric_normal, 0);
    if (sun_shadows_on)
        shaded.light += sunLight<false>(scene, surface, response, shaded.world, v, shaded.geometric_normal, 0);
    if (hasGrid(material))
        shaded.light *= 1.0 - grid_strength * gridLineAt(gridPlane(shaded.world, n), gridWidth(hit.distance * spread, direction, n));
    shaded.specular_albedo = response.specular_albedo;
    shaded.mirrored_direction = reflect(direction, n);
    shaded.fallback = is_map ? diffuse : bakedModelLight(thing.data, scene, shaded.mirrored_direction);
    return shaded;
}

static const float4x4 identity = float4x4(1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0);

// As `worldLight` in world_pass.slang lights the map without what moves.
float3 bakedMapLight(Scene* scene, TracedPart* part, float2 uv, float3 n)
{
    if (part.lightmap == 0)
        return sceneLight(scene, n);
    float3 light = textures[NonUniformResourceIndex(part.lightmap & 0xffff)].SampleLevel(clamp_sampler, uv, 0.0).rgb;
    if (part.sky_lightmaps != 0)
    {
        float3 color = textures[NonUniformResourceIndex(part.sky_lightmaps & 0xffff)].SampleLevel(clamp_sampler, uv, 0.0).rgb;
        float3 direction = textures[NonUniformResourceIndex(part.sky_lightmaps >> 16)].SampleLevel(clamp_sampler, uv, 0.0).rgb;
        float3 lamps = part.lightmap >> 16 != 0 ? textures[NonUniformResourceIndex(part.lightmap >> 16)].SampleLevel(clamp_sampler, uv, 0.0).rgb : light;
        light = bakedUnderSky(scene, light, lamps) + skyResponse(scene, color, direction * 2.0 - 1.0);
    }
    return light;
}

// How far off a surface rays start, m, so they do not hit it again.
static const float ray_offset = 0.002;
// How fast a cone one pixel wide grows, m per m: picks the image level of a hit.
static const float pixel_spread = 0.001;
// The last 1/5 of a ray's reach fades, so things do not pop in.
static const float reach_fade = 5.0;

public struct SeenThing
{
    public float3 light;
    public float coverage;
    public float distance;
    // Whether glass may be on the way, or behind the thing.
    public bool crosses_glass;
    public bool is_map;
};

// The nearest thing no wall hides.
RayHit visibleThing(TracedScene* t, float3 origin, float3 direction, float spread, out bool crosses_glass)
{
    RayHit hit = nearestThing(t, origin, direction, spread, t.masks & (mask_moving_glass | mask_map_glass), crosses_glass);
    if (hit.found && (t.masks & mask_map) == 0 && isBlocked(t, origin, direction, hit.distance))
        hit.found = false;
    return hit;
}

// The thing seen from `origin` along `direction`, in a surface as rough as
// `roughness`: coverage 0 when there is none.
public SeenThing thingAlong(Scene* scene, float3 origin, float3 direction, float roughness)
{
    TracedScene* t = scene.traced;
    float spread = spreadOf(roughness);
    bool crosses_glass;
    RayHit hit = visibleThing(t, origin, direction, spread, crosses_glass);
    return thingAt(scene, hit, crosses_glass ? mask_map_glass | mask_moving_glass : 0, origin, direction, spread);
}

// How fast a ray widens by which a surface as rough as `roughness` mirrors, m per m.
float spreadOf(float roughness)
{
    return max(pixel_spread, roughness * roughness);
}

// The light behind frosted glass that a ray meets, before any tint: the
// probes', as blurry as the glass, as one ray sees only sharp things.
public float3 lightThroughFrost(Scene* scene, Frost frost, float3 origin, float3 direction)
{
    return probeLight(scene, origin + direction * frost.distance, direction, frost.roughness, direction, -1.0, sceneLight(scene, direction));
}

// What `thingAlong` sees at `hit`, the nearest thing it met, past the glass of `tinting`.
SeenThing thingAt(Scene* scene, RayHit hit, uint tinting, float3 origin, float3 direction, float spread)
{
    TracedScene* t = scene.traced;
    SeenThing seen = { float3(0.0), 0.0, t.distance_max, (tinting & mask_moving_glass) != 0, false };
    float3 throughput = float3(1.0);
    float3 mirrored = float3(0.0);
    bool goes_on = true;
    for (uint i = 0; i <= t.bounces; i++)
    {
        if (i > 0)
        {
            hit.found = false;
            tinting = 0;
            if (goes_on && i < t.bounces)
            {
                bool crosses_glass;
                hit = visibleThing(t, origin, direction, spread, crosses_glass);
                if (crosses_glass)
                    tinting = mask_moving_glass | mask_map_glass;
            }
        }
        if (!hit.found)
        {
            seen.light += throughput * mirrored;
            break;
        }
        if (i == 0)
        {
            seen.distance = hit.distance;
            seen.is_map = t.things[hit.thing].is_map != 0;
            seen.coverage = saturate((1.0 - hit.distance / t.distance_max) * reach_fade);
        }
        Frost frost;
        throughput *= glassTint(t, origin, direction, hit.distance, tinting, frost);
        if (frost.distance < no_frost)
        {
            seen.light += throughput * lightThroughFrost(scene, frost, origin, direction);
            break;
        }
        ShadedHit shaded = shadeHit(scene, t, hit, direction, spread);
        seen.light += throughput * shaded.light;
        throughput *= shaded.specular_albedo;
        origin = shaded.world + shaded.geometric_normal * ray_offset;
        direction = shaded.mirrored_direction;
        spread = max(spread, shaded.surface.roughness * shaded.surface.roughness);
        goes_on = shaded.surface.roughness < t.roughness_max && dot(direction, shaded.geometric_normal) > 0.0;
        mirrored = probeLight(scene, shaded.world, direction, shaded.surface.roughness, shaded.surface.normal, shaded.own, shaded.fallback);
    }
    return seen;
}

// Whether a probe that a surface at `world` facing `normal` is in, or no probe
// covering it, leaves a thing it could mirror.
bool nearThings(Scene* scene, float3 world, float3 normal)
{
    float remaining = 1.0;
    for (uint i = 0; i < scene.reflection_probe_count && remaining > 1e-3; i++)
    {
        ReflectionProbe* probe = &scene.reflection_probes[i];
        float weight = probeWeight(probe, world, normal) * remaining;
        if (weight > 0.0 && probe.moving_count != 0)
            return true;
        remaining -= weight;
    }
    return remaining > 1e-3;
}

// Where the map in reflections turns back into the probes', as shares of `roughness_max`.
static const float map_fade_start = 0.25;
static const float map_fade_end = 0.5;

// `probeLight`, with the moving things the probes do not hold in front.
// `face` is that of `drawnFace` on the side of `normal`, needed only if
// `traces_reflections`: a normal map may mirror toward what is under the real
// surface, which would show the thing's own back sides as lines on it.
public float3 mirroredLight(Scene* scene, float3 world, float3 face, float3 direction, float roughness, float3 normal, float own, float3 fallback)
{
    float3 light = probeLight(scene, world, direction, roughness, normal, own, fallback);
    if (!traces_reflections)
        return light;
    if (scene.has_traced == 0)
        return light;
    TracedScene* t = scene.traced;
    if (t.bounces == 0)
        return light;
    float sharp = 1.0 - smoothstep(0.5 * t.roughness_max, t.roughness_max, roughness);
    bool meets_map = (t.masks & mask_map) != 0;
    if (sharp <= 0.0 || dot(direction, face) <= 0.0 || !(meets_map || nearThings(scene, world, normal)))
        return light;
    float3 origin = world + face * ray_offset;
    SeenThing seen = thingAlong(scene, origin, direction, roughness);
    // The probe holds the map's own glass already.
    if (seen.crosses_glass)
    {
        Frost frost;
        light *= lerp(float3(1.0), glassTint(t, origin, direction, meets_map ? seen.distance : wallDistance(t, origin, direction), mask_moving_glass, frost), sharp);
    }
    // A ray shows the map as if in a mirror, where the probe blurs it as the surface does.
    if (seen.is_map)
        sharp *= 1.0 - smoothstep(map_fade_start * t.roughness_max, map_fade_end * t.roughness_max, roughness);
    return lerp(light, seen.light, seen.coverage * sharp);
}

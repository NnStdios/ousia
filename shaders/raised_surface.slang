// Surfaces of the world lifted along their normals as the game's overlays say
// (`IOverlay.raise`), cut finer the nearer they are. The fragment stage is the
// surface's own. Entry points must match `Shaders.overlaidDesc`.

import scene;
import ousia_surface;
import game_overlays;
import world_pass;

// How long a cut edge is at 1 m, m, where the view is 90 degrees high, and at least.
static const float edge_per_meter = 0.08;
static const float edge_min = 0.1;
// What is farther than this many times its height, in the same view, is left to
// the flat surface, to which it sinks over the rest of the way from this share on.
static const float seen_heights = 350.0;
static const float sinks_from = 0.6;
static const float cuts_max = 64.0;

struct Cuts
{
    float edges[3] : SV_TessFactor;
    float inside : SV_InsideTessFactor;
};

[shader("vertex")]
WorldVertex raisedVertex(uint vertex_index : SV_VulkanVertexID)
{
    return worldVertex(vertex_index);
}

// `precise`, as patches have to agree on the edge they share to the last bit, or
// cracks show: fused multiply-adds would round it by which corner comes first.
WorldVertex between(WorldVertex a, WorldVertex b, WorldVertex c, float3 share)
{
    precise float3 world = a.world * share.x + b.world * share.y + c.world * share.z;
    precise float3 normal = a.normal * share.x + b.normal * share.y + c.normal * share.z;
    precise float4 color = a.color * share.x + b.color * share.y + c.color * share.z;
    precise float2 uv = a.uv * share.x + b.uv * share.y + c.uv * share.z;
    precise float2 lightmap_uv = a.lightmap_uv * share.x + b.lightmap_uv * share.y + c.lightmap_uv * share.z;
    WorldVertex v = a;
    v.world = world;
    v.normal = normalize(normal);
    v.tangent = a.tangent * share.x + b.tangent * share.y + c.tangent * share.z;
    v.color = color;
    v.uv = uv;
    v.lightmap_uv = lightmap_uv;
    return v;
}

float heightOf(WorldVertex v, float spacing)
{
    float height = raiseOverlays(worldInput<false>(v, true), spacing);
    float seen = max(height * seen_heights * worldProjectionScale(), 1e-6);
    return height * (1.0 - smoothstep(sinks_from, 1.0, distance(worldCamera(), v.world) / seen));
}

// Whether no part of a patch can be on screen, being up to `height` off its corners.
bool isOutside(WorldVertex corners[3], float height)
{
    bool4 outside = bool4(true);
    for (uint i = 0; i < 3; i++)
    {
        float4 at = worldPosition(corners[i].world);
        // How far that moves a point on screen at most, before dividing by its depth.
        float reach = height * (1.0 + 2.0 * worldProjectionScale());
        outside = outside && bool4(at.x > at.w + reach, at.x < -at.w - reach, at.y > at.w + reach, at.y < -at.w - reach);
    }
    return any(outside);
}

float edgeSpacing(float distance)
{
    return max(edge_per_meter * distance / worldProjectionScale(), edge_min);
}

// From its ends alone, so that both sides of an edge cut it alike. Doubling, so that
// no cut moves along the surface as the view comes closer: more only come between them.
float cutsOf(WorldVertex a, WorldVertex b)
{
    float near = distance(worldCamera(), 0.5 * (a.world + b.world));
    return exp2(round(log2(clamp(distance(a.world, b.world) / edgeSpacing(near), 1.0, cuts_max))));
}

Cuts cuts(InputPatch<WorldVertex, 3> corners)
{
    WorldVertex a = corners[0];
    WorldVertex b = corners[1];
    WorldVertex c = corners[2];
    WorldVertex middle = between(a, b, c, float3(1.0 / 3.0));
    float highest = max(heightOf(middle, 0.0), max(heightOf(a, 0.0), max(heightOf(b, 0.0), heightOf(c, 0.0))));
    Cuts result;
    if (highest <= 0.0 || isOutside({ a, b, c }, 2.0 * highest))
    {
        result.edges[0] = 0.0;
        result.edges[1] = 0.0;
        result.edges[2] = 0.0;
        result.inside = 0.0;
        return result;
    }
    result.edges[0] = cutsOf(b, c);
    result.edges[1] = cutsOf(c, a);
    result.edges[2] = cutsOf(a, b);
    result.inside = max(result.edges[0], max(result.edges[1], result.edges[2]));
    return result;
}

[shader("hull")]
[domain("tri")]
[partitioning("integer")]
[outputtopology("triangle_cw")]
[outputcontrolpoints(3)]
[patchconstantfunc("cuts")]
WorldVertex raisedCuts(InputPatch<WorldVertex, 3> corners, uint corner : SV_OutputControlPointID)
{
    return corners[corner];
}

[shader("domain")]
[domain("tri")]
[partitioning("integer")]
[outputtopology("triangle_cw")]
WorldVertex raisedPoint(Cuts cut, float3 share : SV_DomainLocation, const OutputPatch<WorldVertex, 3> corners)
{
    WorldVertex v = between(corners[0], corners[1], corners[2], share);
    v.world += v.normal * heightOf(v, edgeSpacing(distance(worldCamera(), v.world)));
    v.position = worldPosition(v.world);
    return v;
}

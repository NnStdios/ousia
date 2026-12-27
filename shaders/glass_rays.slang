// What `glass` asks of rays: where one leaves the glass it is in, and what one
// that left meets, whether the screen shows it or not.

implementing scene;

// Whether glass is to be followed by rays here.
public bool bendsGlassByRays(Scene* scene)
{
    if (!traces_reflections)
        return false;
    return scene.has_traced != 0 && scene.traced.bends_glass != 0;
}

// Rays start this far into glass, m, not to meet the face they came in by.
static const float glass_ray_start = 1e-4;

// Where a ray inside glass, from `origin` along `direction`, meets a face from
// within: how far, and its outward `normal`. False when it meets none.
public bool glassExit(Scene* scene, float3 origin, float3 direction, out float distance, out float3 normal)
{
    TracedScene* t = scene.traced;
    distance = 0.0;
    normal = direction;
    RayDesc ray = rayOf(origin, glass_ray_start, direction, t.distance_max);
    RayQuery<RAY_FLAG_CULL_FRONT_FACING_TRIANGLES> query;
    query.TraceRayInline(structureOf(t.structure), RAY_FLAG_NONE, mask_moving_glass | mask_map_glass, ray);
    while (query.Proceed())
    {
        TracedThing* thing = &t.things[query.CandidateInstanceID()];
        if ((t.parts[thing.first_part + query.CandidateGeometryIndex()].bits & part_is_glass) != 0)
            query.CommitNonOpaqueTriangleHit();
    }
    if (query.CommittedStatus() != COMMITTED_TRIANGLE_HIT)
        return false;
    distance = query.CommittedRayT();
    TracedThing* thing = &t.things[query.CommittedInstanceID()];
    uint first = t.parts[thing.first_part + query.CommittedGeometryIndex()].first_index + query.CommittedPrimitiveIndex() * 3;
    Vertex a = thing.vertices[thing.indices[first]];
    Vertex b = thing.vertices[thing.indices[first + 1]];
    Vertex c = thing.vertices[thing.indices[first + 2]];
    float2 at = query.CommittedTriangleBarycentrics();
    float4x4 model = thing.is_map != 0 ? identity : thing.data.model;
    normal = normalize(mul(float4(a.normal * (1.0 - at.x - at.y) + b.normal * at.x + c.normal * at.y, 0.0), model).xyz);
    if (dot(normal, direction) > 0.0)
        return true;
    // Smoothed past the face it is on.
    float3 face = normalize(cross(mul(float4(b.position - a.position, 0.0), model).xyz, mul(float4(c.position - a.position, 0.0), model).xyz));
    normal = dot(face, direction) < 0.0 ? -face : face;
    return true;
}

// The nearest solid thing a ray that left glass meets, and whether more glass
// is on the way.
public RayHit solidBehind(Scene* scene, float3 origin, float3 direction, out bool crosses_glass)
{
    return nearestThing(scene.traced, origin, direction, pixel_spread, mask_moving_glass | mask_map_glass, crosses_glass);
}

// `glassNear` where there is none.
public static const uint no_glass = ~0u;

// Which glass is the first within `distance` of `point` along `direction`:
// a number of its own for each piece.
public uint glassNear(Scene* scene, float3 point, float3 direction, float distance)
{
    TracedScene* t = scene.traced;
    RayDesc ray = rayOf(point, 0.0, direction, distance);
    RayQuery<RAY_FLAG_CULL_OPAQUE> query;
    query.TraceRayInline(structureOf(t.structure), RAY_FLAG_NONE, mask_moving_glass | mask_map_glass, ray);
    while (query.Proceed())
    {
        TracedThing* thing = &t.things[query.CandidateInstanceID()];
        if ((t.parts[thing.first_part + query.CandidateGeometryIndex()].bits & part_is_glass) != 0)
            query.CommitNonOpaqueTriangleHit();
    }
    if (query.CommittedStatus() != COMMITTED_TRIANGLE_HIT)
        return no_glass;
    return t.things[query.CommittedInstanceID()].first_part + query.CommittedGeometryIndex();
}

// The first frosted glass on the way to what `solidBehind` met, its distance
// `no_frost` if there is none, and what the glass on the way lets through.
public Frost frostBefore(Scene* scene, float3 origin, float3 direction, float distance, out float3 tint)
{
    Frost frost;
    tint = glassTint(scene.traced, origin, direction, distance, mask_moving_glass | mask_map_glass, frost);
    return frost;
}

// The light of `hit`, from `solidBehind`, or of what is past everything, for a
// ray that widens by `spread` metres a metre.
public float3 lightBehind(Scene* scene, RayHit hit, bool crosses_glass, float3 origin, float3 direction, float spread)
{
    TracedScene* t = scene.traced;
    if (hit.found)
        return thingAt(scene, hit, crosses_glass ? mask_moving_glass | mask_map_glass : 0, origin, direction, max(spread, pixel_spread)).light;
    float3 far = probeLight(scene, origin, direction, 0.0, direction, -1.0, sceneLight(scene, direction));
    if (!crosses_glass)
        return far;
    Frost frost;
    float3 tint = glassTint(t, origin, direction, t.distance_max, mask_moving_glass | mask_map_glass, frost);
    return tint * (frost.distance < no_frost ? lightThroughFrost(scene, frost, origin, direction) : far);
}

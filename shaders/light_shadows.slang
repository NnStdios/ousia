// How much of a dynamic light reaches a point: its shadow maps, a square for
// each way it looks, each with a layer of what stands still and one of what
// moves, filtered as those of suns.

__exported import sun_shadows;

// Must match `GpuShadow` in src/renderer/vulkan/LightShadowPass.zig.
public struct LightShadow
{
    public float3 position;
    // The nearest things in the maps, m.
    public float near;
    // The axes of the only map of a narrow spot light, or the world's.
    public float3 u;
    // From a slope away from the middle of a map to a share of it.
    public float uv_scale;
    public float3 v;
    // How wide a pixel is 1 m from the light, m.
    public float pixel_angle;
    public float3 forward;
    // Added to every depth, for how coarsely the maps store them.
    public float depth_bias;
    // Slots in `shadow_maps`.
    public uint static_map;
    public uint moving_map;
    public uint first_layer;
    // 1, or 6 along -X, +X, -Y, +Y, -Z, and +Z.
    public uint face_count;
    // A bit for each with moving things in it.
    public uint moving_faces;
    // As a share of a map.
    public float pixel_uv;
    uint2 padding;
};

// How much of the light of `shadow` reaches `world`, 0 to 1, on a surface
// whose real face (no normal map) points along unit `face_normal`, the unit
// `direction` toward the light. `filter` is `LightShadows.filter`; `moving`
// also looks for moving things.
public float lightVisibility(LightShadow* shadow, float3 world, float3 face_normal, float3 direction, uint filter, bool moving)
{
    float cosine = dot(face_normal, direction);
    float sine = sqrt(saturate(1.0 - cosine * cosine));
    float slope = min(sine / max(cosine, 1e-3), slope_max);
    float3 away = world - shadow.position;
    bool is_lamp = shadow.face_count > 1;
    float distance = is_lamp ? max(max(abs(away.x), abs(away.y)), abs(away.z)) : dot(away, shadow.forward);
    float pixel_size = max(distance, 0.0) * shadow.pixel_angle;
    away += face_normal * (pixel_size * normal_offset * sine);

    float3 local = float3(dot(away, shadow.u), dot(away, shadow.v), dot(away, shadow.forward));
    uint face = 0;
    if (is_lamp)
    {
        // Must match `LightShadowFace.of`.
        float3 size = abs(local);
        if (size.x >= size.y && size.x >= size.z)
        {
            face = local.x > 0.0 ? 1 : 0;
            local = float3(local.y, local.z, size.x);
        }
        else if (size.y >= size.z)
        {
            face = local.y > 0.0 ? 3 : 2;
            local = float3(local.z, local.x, size.y);
        }
        else
        {
            face = local.z > 0.0 ? 5 : 4;
            local = float3(local.x, local.y, size.z);
        }
    }
    if (local.z <= shadow.near)
        return 1.0;
    float2 uv = 0.5 + local.xy / local.z * shadow.uv_scale;
    float depth = saturate(shadow.near / max(local.z - slope_bias * slope * pixel_size, shadow.near) + shadow.depth_bias);
    uint layer = shadow.first_layer + face;
    float visibility = filtered(shadow.static_map, layer, uv, depth, shadow.pixel_uv, filter);
    // The darker of the two, as a caster in another's soft edge covers much of the same light.
    if (moving && visibility > 0.0 && (shadow.moving_faces >> face & 1) != 0)
        visibility = min(visibility, filtered(shadow.moving_map, layer, uv, depth, shadow.pixel_uv, filter));
    return visibility;
}

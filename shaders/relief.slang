// How a material's own relief shades it: its horizons, how high the relief
// stands around each point, are compared with how high a light is. What they
// hold is in src/core/material_format.zig, `Horizons`.

static const float relief_pi = 3.14159265358979;

// How far under its horizon a light fades out, as the sine of its elevation.
static const float relief_softness = 0.1;

// At one point of a surface.
public struct Relief
{
    // Without it nothing else is read, and no light is kept out.
    public bool shades;
    // Tangents of the horizon's elevation at 0, 90, 180, and 270 deg from +U
    // toward up the image.
    public float4 even;
    // And at 45, 135, 225, and 315 deg.
    public float4 odd;
    // The mesh's own, before its normal image: unit length, the tangent
    // along +U and the bitangent up the image.
    public float3 normal;
    public float3 tangent;
    public float3 bitangent;
};

public Relief noRelief()
{
    return { false, float4(0.0), float4(0.0), float3(0.0), float3(0.0), float3(0.0) };
}

// From the sines its horizon images hold, on a mesh facing `normal` with
// `tangent`, both interpolated and the normal unit length.
public Relief reliefOf(float4 even, float4 odd, float3 normal, float4 tangent)
{
    Relief relief;
    relief.shades = true;
    relief.even = tangentOf(even);
    relief.odd = tangentOf(odd);
    relief.normal = normal;
    relief.tangent = normalize(tangent.xyz - normal * dot(normal, tangent.xyz));
    relief.bitangent = cross(normal, relief.tangent) * tangent.w;
    return relief;
}

float4 tangentOf(float4 sine)
{
    return sine * rsqrt(max(1.0 - sine * sine, 1e-4));
}

float horizonToward(Relief relief, uint direction)
{
    uint lane = (direction >> 1) & 3;
    return (direction & 1) == 0 ? relief.even[lane] : relief.odd[lane];
}

// How much of the light from along `direction` (unit length, toward it) gets
// past the relief: 0 to 1. All of it where nothing stands in its way, down to
// light along the surface.
public float reliefVisibility(Relief relief, float3 direction)
{
    if (!relief.shades)
        return 1.0;
    float2 along = float2(dot(direction, relief.tangent), dot(direction, relief.bitangent));
    // Light straight down the normal comes from no side, for which GPUs may return NaN. Any side does.
    if (all(along == 0.0))
        along.x = 1.0;
    float turn = atan2(along.y, along.x) * (4.0 / relief_pi);
    float before = floor(turn);
    uint from = uint(int(before) + 8);
    float tangent = lerp(horizonToward(relief, from), horizonToward(relief, from + 1), turn - before);
    float horizon = tangent * rsqrt(1.0 + tangent * tangent);
    return smoothstep(horizon - relief_softness, horizon, dot(direction, relief.normal));
}

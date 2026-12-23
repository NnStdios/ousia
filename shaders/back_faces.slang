// Back faces as `GlassTargets.back_format` holds them, which tell glass and
// thin parts light shines through how thick they are.

implementing scene;

// The quantisation of `encodeNormal`: 12 bits an axis.
static const float normal_steps = 4095.0;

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
public float encodeNormal(float3 n)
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

public float storedToDepth(Glass glass, float stored)
{
    return (stored - glass.depth_min) / glass.depth_scale;
}

// The drawn thing's back face at `pixel`: x its normalised depth (0 for none), yzw its outward normal.
public float4 backAt(Glass glass, float2 pixel)
{
    if (!inRect(glass, pixel))
        return float4(0.0);
    float2 texel = textures[NonUniformResourceIndex(glass.back)].Load(int3(int2(pixel), 0)).rg;
    if (texel.x <= 0.0)
        return float4(0.0);
    return float4(storedToDepth(glass, texel.x), decodeNormal(texel.y));
}

public bool inRect(Glass glass, float2 pixel)
{
    return all(pixel >= glass.rect.xy) && all(pixel < glass.rect.zw);
}

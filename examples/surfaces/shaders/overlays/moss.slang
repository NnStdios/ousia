// Moss in patches, over puddles too.

import ousia_surface;

// Must match `Moss` in src/main.zig.
struct Params
{
    float3 color;
    float amount;
};

public struct Moss : IOverlay
{
    public static void apply(SurfaceInput input, inout Surface s)
    {
        Params p = readParams<Params>(input);
        float grown = smoothstep(0.5, 0.65, fractalNoise(input.position * 1.3 + 40.0, 4) + p.amount - 0.5);
        s.base_color = lerp(s.base_color, p.color * (0.5 + fractalNoise(input.position * 25.0, 2)), grown);
        s.roughness = lerp(s.roughness, 1.0, grown);
        s.metalness *= 1.0 - grown;
        s.coat_weight *= 1.0 - grown;
    }
};

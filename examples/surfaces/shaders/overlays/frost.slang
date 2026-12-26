// Frost on what faces up, over everything else.

import ousia_surface;

// Must match `Frost` in src/main.zig.
struct Params
{
    float amount;
};

public struct Frost : IOverlay
{
    public static void apply(SurfaceInput input, inout Surface s)
    {
        Params p = readParams<Params>(input);
        float reach = p.amount * (0.4 + 0.6 * saturate(input.normal.y));
        float frozen = smoothstep(0.45, 0.6, fractalNoise(input.position * 6.0, 4) + reach - 0.5);
        s.base_color = lerp(s.base_color, float3(0.8, 0.85, 0.9), frozen);
        s.roughness = lerp(s.roughness, 0.5, frozen);
        s.metalness *= 1.0 - frozen;
        s.coat_weight *= 1.0 - frozen;
    }
};

// Puddles of rain on what is level: a clear coat in patches, the ground darker under them.

import ousia_surface;

// Must match `Wet` in src/main.zig.
struct Params
{
    float amount;
    float scale;
};

public struct Wet : IOverlay
{
    public static void apply(SurfaceInput input, inout Surface s)
    {
        Params p = readParams<Params>(input);
        float level = smoothstep(0.6, 0.9, input.normal.y);
        float puddle = level * smoothstep(0.55, 0.6, fractalNoise(input.position * p.scale, 3) + p.amount - 0.5);
        s.base_color *= lerp(1.0, 0.6, puddle);
        s.coat_weight = max(s.coat_weight, puddle);
        s.coat_roughness = lerp(s.coat_roughness, 0.02, puddle);
        s.coat_ior = lerp(s.coat_ior, 1.33, puddle);
    }
};

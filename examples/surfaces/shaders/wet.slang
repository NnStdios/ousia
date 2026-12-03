// Puddles of rain: a clear coat in patches, the ground darker under them.

import ousia_surface;

// Must match `Wet` in src/main.zig.
struct Params
{
    float wetness;
    float scale;
};

public Surface surface(SurfaceInput input)
{
    Params p = readParams<Params>(input);
    Surface s = readMaterial(input, input.uv);
    float puddle = smoothstep(0.55, 0.6, fractalNoise(input.position * p.scale, 3) + p.wetness - 0.5);
    s.base_color *= lerp(1.0, 0.6, puddle);
    s.coat_weight = puddle;
    s.coat_roughness = 0.02;
    s.coat_ior = 1.33;
    return s;
}

// Cells burning away with a glowing edge.

import ousia_surface;

// Must match `Burn` in src/main.zig.
struct Params
{
    float3 glow;
    float amount;
};

public Surface surface(SurfaceInput input)
{
    Params p = readParams<Params>(input);
    Surface s = readMaterial(input, scroll(input, input.uv, float2(0.1, 0.0)));
    Voronoi cells = voronoi(input.object_position * 5.0);
    s.base_color *= 0.5 + 0.5 * cells.id;
    float pattern = lerp(fractalNoise(input.object_position * 3.0, 3), cells.distance, 0.3);
    dissolve(s, pattern, p.amount, 0.06, p.glow);
    return s;
}

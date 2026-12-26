// Rock over moving lava.

import ousia_surface;

// Must match `Lava` in src/main.zig.
struct Params
{
    float3 glow;
    float scale;
    float speed;
};

public Surface surface(SurfaceInput input)
{
    Params p = readParams<Params>(input);
    float3 at = input.object_position * p.scale;
    float3 drift = float3(0.0, 1.0, 0.0) * (input.time * p.speed);
    float2 push = noisePair(at * 0.5 + drift) - 0.5;
    float heat = fractalNoise(at + float3(push.x, 0.0, push.y) * 1.5 - drift, 5);
    float lava = smoothstep(0.48, 0.62, heat);

    Surface s = readMaterial(input, input.uv);
    s.base_color *= 1.0 - 0.8 * lava;
    s.roughness = lerp(0.9, 0.4, lava);
    s.emission = p.glow * (lava * (0.4 + 1.2 * lava * heat));
    s.emission += p.glow * (0.15 * fresnel(input, s.normal, 4.0));
    return s;
}

// Nothing lies on what glows.
public Surface covered(SurfaceInput input, uint overlay, Surface before, Surface after)
{
    float glow = max(before.emission.r, max(before.emission.g, before.emission.b));
    return glow > 0.25 ? before : after;
}

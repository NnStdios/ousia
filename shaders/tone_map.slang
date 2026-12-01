// Target 0, a scene with light over 1, as the screen can show it: a glow
// added, colours over 0.8 eased to white in place of cut off, and dimmed.
// The curve is Khronos PBR Neutral without its dark end, so colours under
// 0.8 stay exactly as they are.

import ousia_fullscreen;

// Must match `ToneMapParams` in src/renderer/passes.zig.
struct Params
{
    float brightness;
    float glow_strength;
    uint curve;
};

static const float curve_start = 0.8;
static const float desaturation = 0.15;

float3 toneMap(float3 color)
{
    float peak = max(color.r, max(color.g, color.b));
    if (peak <= curve_start)
        return color;
    float range = 1.0 - curve_start;
    float new_peak = 1.0 - range * range / (peak + range - curve_start);
    float whiteness = 1.0 - 1.0 / (desaturation * (peak - new_peak) + 1.0);
    return lerp(color * (new_peak / peak), float3(new_peak), whiteness);
}

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    float3 color = readTarget(0, input.uv).rgb;
    if (params.glow_strength > 0.0)
        color += readTarget(1, input.uv).rgb * params.glow_strength;
    color = clamp(color, 0.0, half_float_max);
    if (params.curve != 0)
        color = toneMap(color);
    return float4(saturate(color) * params.brightness, 1.0);
}

// A pond: one quad over all of its water, in bands of colour that drift.
// The quad's params are seconds, the pond's size in pixels of its art, and unused.

import ousia_quad;

static const float3 deep = float3(0.012, 0.045, 0.10);
static const float3 shallow = float3(0.04, 0.16, 0.24);
static const float3 glint = float3(0.35, 0.55, 0.6);

[shader("fragment")]
float4 fragmentMain(QuadInput input) : SV_Target
{
    float seconds = input.params.x;
    // Whole art pixels, so the water is as blocky as everything around it.
    float2 p = floor(input.uv * input.params.yz);
    float wave = sin(p.x * 0.21 + seconds * 0.9 + 2.0 * sin(p.y * 0.17 - seconds * 0.5))
               + sin(p.y * 0.33 - seconds * 0.7 + 1.5 * sin(p.x * 0.11 + seconds * 0.4));
    float3 water = lerp(deep, shallow, floor(saturate(wave * 0.25 + 0.5) * 5.0) / 5.0);
    if (abs(wave - 1.55) < 0.06)
        water = glint;
    return quadOutput(input, float4(water, 1.0) * input.color);
}

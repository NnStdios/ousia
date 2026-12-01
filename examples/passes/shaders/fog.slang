// Fog over a scene, thicker with the depth in target 0.

import ousia_fullscreen;

struct Params
{
    float4 color;
    float distance;
};

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    float amount = 1.0 - exp(-pow(readDepth(0, input.uv) / params.distance, 2.0));
    return float4(params.color.rgb, 1.0) * amount;
}

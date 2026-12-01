// A round magnifying glass showing target 0.

import ousia_fullscreen;

struct Params
{
    float2 center;
    float radius;
    float zoom;
};

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    float2 away = input.uv - params.center;
    float2 size = 1.0 / targetPixel();
    float distance = length(away * float2(size.x / size.y, 1.0)) / params.radius;
    if (distance > 1.0)
        return float4(0.0);
    if (distance > 0.97)
        return float4(1.0);
    return float4(readTarget(0, params.center + away / params.zoom).rgb, 1.0);
}

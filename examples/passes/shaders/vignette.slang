// Target 0 with darker corners.

import ousia_fullscreen;

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    float2 away = input.uv - 0.5;
    return float4(readTarget(0, input.uv).rgb * (1.0 - 0.9 * dot(away, away)), 1.0);
}

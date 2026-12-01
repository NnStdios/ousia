// What is over 1 in target 0.

import ousia_fullscreen;

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    return float4(max(readTarget(0, input.uv).rgb - 1.0, 0.0), 1.0);
}

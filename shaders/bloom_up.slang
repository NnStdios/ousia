// Target 0 at twice its size, smoothed by a tent three pixels wide.

import ousia_fullscreen;

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    float2 pixel = 1.0 / readSize(0);
    float3 sum = float3(0.0);
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++)
            sum += readTarget(0, input.uv + float2(x, y) * pixel).rgb * float((2 - abs(x)) * (2 - abs(y)));
    return float4(sum / 16.0, 1.0);
}

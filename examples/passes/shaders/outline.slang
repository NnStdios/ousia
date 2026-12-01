// An outline around what the mask in target 0 marks.

import ousia_fullscreen;

static const int reach = 3;

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    if (readTargetPixel(0, input.uv).r > 0.5)
        return float4(0.0);
    float near = 0.0;
    for (int y = -reach; y <= reach; y++)
        for (int x = -reach; x <= reach; x++)
            if (x * x + y * y <= reach * reach)
                near = max(near, readTargetPixel(0, input.uv + float2(x, y) * targetPixel()).r);
    float4 color = readParams<float4>();
    return float4(color.rgb, 1.0) * color.a * near;
}

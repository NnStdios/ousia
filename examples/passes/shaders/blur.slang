// Target 0 blurred along a direction: a Gaussian in five reads.

import ousia_fullscreen;

static const float offsets[2] = { 1.3846, 3.2308 };
static const float weights[2] = { 0.3162, 0.0703 };

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    float2 step = readParams<float2>() * targetPixel();
    float4 sum = readTarget(0, input.uv) * 0.2270;
    for (int i = 0; i < 2; i++)
        sum += (readTarget(0, input.uv + step * offsets[i]) + readTarget(0, input.uv - step * offsets[i])) * weights[i];
    return sum;
}

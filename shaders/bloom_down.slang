// Target 0 at half its size, in thirteen reads that keep small bright spots
// from flickering as they move (Jimenez, "Next Generation Post Processing in
// Call of Duty: Advanced Warfare").

import ousia_fullscreen;

// Must match `BloomDownParams` in src/renderer/passes.zig.
struct Params
{
    // Keeps only light over 1, for the first size down.
    uint bright_only;
    // Multiplies the result.
    float scale;
};

float3 bright(float3 color)
{
    float peak = max(color.r, max(color.g, color.b));
    return color * (max(peak - 1.0, 0.0) / max(peak, 1.0));
}

// The mean of four neighbouring reads and its weight. At first, a lone
// blinding pixel counts for less, so it does not flash as it moves.
float4 box(float3 a, float3 b, float3 c, float3 d, bool bright_only)
{
    float3 mean = (a + b + c + d) * 0.25;
    if (!bright_only)
        return float4(mean, 1.0);
    return float4(mean, 1.0 / (1.0 + max(mean.r, max(mean.g, mean.b))));
}

float3 read(float2 uv, bool bright_only)
{
    float3 color = clamp(readTarget(0, uv).rgb, 0.0, half_float_max);
    return bright_only ? bright(color) : color;
}

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    bool first = params.bright_only != 0;
    float2 pixel = 1.0 / readSize(0);
    float3 outer[9];
    for (int i = 0; i < 9; i++)
        outer[i] = read(input.uv + float2(i % 3 - 1, i / 3 - 1) * 2.0 * pixel, first);
    float3 inner[4];
    for (int i = 0; i < 4; i++)
        inner[i] = read(input.uv + (float2(i % 2, i / 2) * 2.0 - 1.0) * pixel, first);

    float4 sum = float4(0.0);
    float4 middle = box(inner[0], inner[1], inner[2], inner[3], first);
    sum += float4(middle.rgb, 1.0) * middle.w * 0.5;
    for (int i = 0; i < 4; i++)
    {
        int corner = i % 2 + i / 2 * 3;
        float4 part = box(outer[corner], outer[corner + 1], outer[corner + 3], outer[corner + 4], first);
        sum += float4(part.rgb, 1.0) * part.w * 0.125;
    }
    return float4(sum.rgb / sum.w * params.scale, 1.0);
}

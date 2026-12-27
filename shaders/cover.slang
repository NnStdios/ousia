// Target 0 over all of another of any shape: as large as it takes to leave no
// bars, with what sticks out on two sides cut off.

import ousia_fullscreen;

// Must match `CoverParams` in src/renderer/passes.zig.
struct Params
{
    /// How much of target 0 is seen, across and down.
    float2 seen;
};

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    return float4(readTarget(0, (input.uv - 0.5) * params.seen + 0.5).rgb, 1.0);
}

// Darkens a target toward its edges, away from one direction, whichever way
// its own camera is turned.

import ousia_fullscreen;

// Must match `TunnelParams` in src/renderer/passes.zig.
struct Params
{
    /// The middle of what stays clear, in the camera's space, of length one.
    float3 middle;
    /// Radians from it to where it starts to darken.
    float clear;
    /// What the camera sees to each side and up, as tangents.
    float2 tangents;
    /// Radians from there to black.
    float edge;
};

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    float2 across = float2(input.uv.x * 2.0 - 1.0, 1.0 - input.uv.y * 2.0) * params.tangents;
    float from_middle = acos(clamp(dot(normalize(float3(across, 1.0)), params.middle), -1.0, 1.0));
    return float4(0.0, 0.0, 0.0, smoothstep(params.clear, params.clear + params.edge, from_middle));
}

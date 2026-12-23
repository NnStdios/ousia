// Runs `reliefVisibility` of `shaders/relief.slang` over cases from Zig,
// compiled to C++ by `shaderc --cpp` for `relief_check.zig`.

import relief;

// Must match `Case` in relief_check.zig.
struct Case
{
    // Sines of the horizons, as images hold them.
    float4 even;
    float4 odd;
    // The mesh's tangent and which way its bitangent goes; its normal is +Z.
    float4 tangent;
    // Toward the light.
    float3 direction;
    float visibility;
};

RWStructuredBuffer<Case> cases;

[shader("compute")]
[numthreads(1, 1, 1)]
void checkVisibility(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    float3 normal = float3(0.0, 0.0, 1.0);
    cases[group.x].visibility = reliefVisibility(reliefOf(c.even, c.odd, normal, c.tangent), c.direction);
}

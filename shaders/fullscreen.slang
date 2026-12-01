// The vertex stage of every full-screen pass: one triangle covering the
// viewport. Games' shaders supply the fragment stage.

import ousia_fullscreen;

[shader("vertex")]
FullscreenInput vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    FullscreenInput output;
    output.uv = float2((vertex_index << 1) & 2, vertex_index & 2);
    output.position = float4(output.uv * 2.0 - 1.0, 0.0, 1.0);
    return output;
}

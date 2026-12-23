// Draws what a sun shines on into its shadow maps, only its depth: the
// world, meshes, and skinned meshes, each with a fragment stage only when
// its alpha cutoff cuts holes in it.

import scene;

// Must match `DrawConstants` in src/renderer/vulkan/SunShadowPass.zig, which
// leaves out what an entry does not read.
struct DrawConstants
{
    SunShadowLevel* level;
    Vertex* vertices;
    DrawData* data;
    SkinWeights* skin;
    Joint* joints;
    Material material;
};

[[vk::push_constant]]
ConstantBuffer<DrawConstants> draw;

struct ShadowVertex
{
    float4 position : SV_Position;
    float2 uv : TEXCOORD0;
    float opacity : TEXCOORD1;
};

ShadowVertex shadowVertex(Vertex v, float3 world)
{
    SunShadowLevel* level = draw.level;
    float4 point = float4(world, 1.0);
    float2 uv = float2(dot(point, level.to_u), dot(point, level.to_v));
    ShadowVertex output;
    // What stands above the maps' depths is flattened onto their top, not lost.
    output.position = float4(uv * 2.0 - 1.0, min(dot(point, level.to_depth), 1.0), 1.0);
    output.uv = v.uv;
    output.opacity = unpackColor(v.color).a;
    return output;
}

[shader("vertex")]
ShadowVertex worldVertex(uint vertex_index : SV_VulkanVertexID)
{
    Vertex v = draw.vertices[vertex_index];
    return shadowVertex(v, v.position);
}

[shader("vertex")]
ShadowVertex meshVertex(uint vertex_index : SV_VulkanVertexID)
{
    Vertex v = draw.vertices[vertex_index];
    return shadowVertex(v, mul(float4(v.position, 1.0), draw.data.model).xyz);
}

[shader("vertex")]
ShadowVertex skinnedVertex(uint vertex_index : SV_VulkanVertexID)
{
    Vertex v = draw.vertices[vertex_index];
    float4x4 skin = skinMatrix(draw.joints, draw.skin[vertex_index]);
    return shadowVertex(v, mul(mul(float4(v.position, 1.0), skin), draw.data.model).xyz);
}

[shader("fragment")]
void fragmentCut(ShadowVertex v)
{
    maskSurface(draw.material, v.uv, float4(1.0, 1.0, 1.0, v.opacity));
}

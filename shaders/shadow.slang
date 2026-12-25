// Draws what a light shines on into its shadow maps, only its depth: the
// world, meshes, and skinned meshes, each with a fragment stage only when
// its alpha cutoff cuts holes in it.

import scene;

// Must match `View` in src/renderer/vulkan/ShadowDraws.zig.
struct ShadowView
{
    // The dot products of (world point, 1) with these, over that with
    // `to_w`, are its place in the map, 0 to 1, and its depth, 1 nearest the light.
    float4 to_u;
    float4 to_v;
    float4 to_depth;
    float4 to_w;
    // 1 flattens what is nearer than depth 1 onto it, 0 leaves it out.
    uint flattens;
    uint padding[3];
};

// Must match `DrawConstants` in src/renderer/vulkan/ShadowDraws.zig, which
// leaves out what an entry does not read.
struct DrawConstants
{
    ShadowView* view;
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
    ShadowView* view = draw.view;
    float4 point = float4(world, 1.0);
    float2 uv = float2(dot(point, view.to_u), dot(point, view.to_v));
    float w = dot(point, view.to_w);
    float depth = dot(point, view.to_depth);
    ShadowVertex output;
    output.position = float4(uv * 2.0 - w, view.flattens != 0 ? min(depth, w) : depth, w);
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

// Skinned meshes: each vertex moved by up to four joint matrices, then
// textured and lit like the mesh pass, part by part. Everything but the
// material is pulled through buffer device addresses.

import scene;

struct Joint
{
    float4x4 matrix;
};

// Must match `DrawConstants` in src/renderer/vulkan/SkinnedPass.zig.
struct DrawConstants
{
    Material material;
    DrawData* data;
    Vertex* vertices;
    SkinWeights* skin;
    Joint* joints;
    Scene* scene;
};

[[vk::push_constant]]
ConstantBuffer<DrawConstants> draw;

struct VertexOutput
{
    float4 position : SV_Position;
    float3 world : POSITION0;
    float3 normal : NORMAL0;
    float4 tangent : TANGENT0;
    float4 color : COLOR0;
    float2 uv : TEXCOORD0;
};

uint4 unpackHalves(uint2 packed)
{
    return uint4(packed.x & 0xffff, packed.x >> 16, packed.y & 0xffff, packed.y >> 16);
}

float4x4 skinMatrix(SkinWeights skin)
{
    uint4 joints = unpackHalves(skin.joints);
    float4 weights = float4(unpackHalves(skin.weights)) / 65535.0;
    return draw.joints[joints.x].matrix * weights.x
        + draw.joints[joints.y].matrix * weights.y
        + draw.joints[joints.z].matrix * weights.z
        + draw.joints[joints.w].matrix * weights.w;
}

[shader("vertex")]
VertexOutput vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    Vertex v = draw.vertices[vertex_index];
    float4x4 skin = skinMatrix(draw.skin[vertex_index]);
    float4 world = mul(mul(float4(v.position, 1.0), skin), draw.data.model);
    VertexOutput output;
    output.position = mul(world, draw.scene.view_projection);
    output.world = world.xyz;
    // Right for rotations and uniform scales, as in the mesh shader.
    output.normal = mul(mul(float4(v.normal, 0.0), skin), draw.data.model).xyz;
    output.tangent = float4(mul(mul(float4(v.tangent.xyz, 0.0), skin), draw.data.model).xyz, v.tangent.w);
    float4 color = unpackColor(v.color);
    output.color = float4(srgbToLinear(color.rgb), color.a);
    output.uv = v.uv;
    return output;
}

float4 surfaceColor<let detailed : bool>(VertexOutput input, bool front_face)
{
    Surface surface = readSurface<detailed>(draw.material, input.uv, input.color, input.normal, input.tangent, front_face);
    return float4(shadeModel<detailed>(draw.data, draw.scene, surface, input.world), 1.0);
}

[shader("fragment")]
float4 fragmentMain(VertexOutput input, bool front_face : SV_IsFrontFace) : SV_Target
{
    return surfaceColor<false>(input, front_face);
}

// For materials that are `MaterialConstants.isDetailed`.
[shader("fragment")]
float4 fragmentDetailed(VertexOutput input, bool front_face : SV_IsFrontFace) : SV_Target
{
    return surfaceColor<true>(input, front_face);
}

// For `Frame.Format.mask` targets.
[shader("fragment")]
float4 fragmentMask(VertexOutput input) : SV_Target
{
    return maskSurface(draw.material, input.uv, input.color);
}

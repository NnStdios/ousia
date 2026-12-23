// Poses a skinned mesh's vertices into memory of their own, still in mesh
// space, for rays to meet; see `DeformedMeshes`.

import scene;

// Must match `Constants` in src/renderer/vulkan/DeformedMeshes.zig.
struct SkinningConstants
{
    Vertex* vertices;
    SkinWeights* skin;
    Joint* joints;
    Vertex* posed;
    uint vertex_count;
};

[[vk::push_constant]]
ConstantBuffer<SkinningConstants> skinning;

// Must match `group_size` there.
static const uint skinning_group_size = 64;

[shader("compute")]
[numthreads(skinning_group_size, 1, 1)]
void pose(uint3 thread : SV_DispatchThreadID)
{
    uint index = thread.x;
    if (index >= skinning.vertex_count)
        return;
    Vertex v = skinning.vertices[index];
    float4x4 matrix = skinMatrix(skinning.joints, skinning.skin[index]);
    v.position = mul(float4(v.position, 1.0), matrix).xyz;
    // Right for rotations and uniform scales, as in `skinned_pass`.
    v.normal = mul(float4(v.normal, 0.0), matrix).xyz;
    v.tangent = float4(mul(float4(v.tangent.xyz, 0.0), matrix).xyz, v.tangent.w);
    skinning.posed[index] = v;
}

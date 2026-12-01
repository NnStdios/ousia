// Lit, textured meshes in world space (metres, +Y up), drawn with reverse
// depth, part by part. Vertices and the draw's transform and light are
// pulled through buffer device addresses rather than bound, so a part needs
// only push constants.

import scene;

// Must match `DrawConstants` in src/renderer/vulkan/MeshPass.zig.
struct DrawConstants
{
    Material material;
    DrawData* data;
    Vertex* vertices;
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

// How much darker the 1 m grid lines are on materials with it.
static const float grid_strength = 0.18;

[shader("vertex")]
VertexOutput vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    Vertex v = draw.vertices[vertex_index];
    float4 world = mul(float4(v.position, 1.0), draw.data.model);
    VertexOutput output;
    output.position = mul(world, draw.scene.view_projection);
    output.world = world.xyz;
    // Right for rotations and uniform scales, the only transforms meshes get so far.
    output.normal = mul(float4(v.normal, 0.0), draw.data.model).xyz;
    output.tangent = float4(mul(float4(v.tangent.xyz, 0.0), draw.data.model).xyz, v.tangent.w);
    float4 color = unpackColor(v.color);
    output.color = float4(srgbToLinear(color.rgb), color.a);
    output.uv = v.uv;
    return output;
}

float4 surfaceColor<let detailed : bool>(VertexOutput input, bool front_face)
{
    Surface surface = readSurface<detailed>(draw.material, input.uv, input.color, input.normal, input.tangent, front_face);
    float3 color = shadeModel<detailed>(draw.data, draw.scene, surface, input.world);
    float grid = hasGrid(draw.material) ? grid_strength * gridLine(input.world, surface.normal) : 0.0;
    return float4(color * (1.0 - grid), 1.0);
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

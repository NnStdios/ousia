// The static world: one mesh in world space drawn surface by surface, each
// with a material and a lightmap (bindless, by slot) from push constants.
// Surfaces without a lightmap get the fixed sun and sky. Lightmaps hold no
// direction, so baked light ignores normal maps; only dynamic lights show them.

import scene;

// Must match `DrawConstants` in src/renderer/vulkan/WorldPass.zig.
struct DrawConstants
{
    Material material;
    Vertex* vertices;
    Scene* scene;
    // Slot in `textures` of the lightmap; 0 means none.
    uint lightmap;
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
    float2 lightmap_uv : TEXCOORD1;
};

// How much darker the 1 m grid lines are on materials with it.
static const float grid_strength = 0.18;

[shader("vertex")]
VertexOutput vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    Vertex v = draw.vertices[vertex_index];
    VertexOutput output;
    output.position = mul(float4(v.position, 1.0), draw.scene.view_projection);
    output.world = v.position;
    output.normal = v.normal;
    output.tangent = v.tangent;
    float4 color = unpackColor(v.color);
    output.color = float4(srgbToLinear(color.rgb), color.a);
    output.uv = v.uv;
    output.lightmap_uv = v.lightmap_uv;
    return output;
}

float4 surfaceColor<let detailed : bool>(VertexOutput input, Surface surface)
{
    float grid = hasGrid(draw.material) ? grid_strength * gridLine(input.world, surface.normal) : 0.0;
    float3 light = draw.lightmap == 0
        ? sceneLight(surface.normal)
        : textures[NonUniformResourceIndex(draw.lightmap)].Sample(clamp_sampler, input.lightmap_uv).rgb;
    return float4(shade<detailed>(draw.scene, surface, input.world, light, light) * (1.0 - grid), 1.0);
}

[shader("fragment")]
float4 fragmentMain(VertexOutput input, bool front_face : SV_IsFrontFace) : SV_Target
{
    return surfaceColor<false>(input, readOpaqueSurface<false>(draw.material, input.uv, input.color, input.normal, input.tangent, front_face));
}

[shader("fragment")]
float4 fragmentMasked(VertexOutput input, bool front_face : SV_IsFrontFace) : SV_Target
{
    return surfaceColor<false>(input, readSurface<false>(draw.material, input.uv, input.color, input.normal, input.tangent, front_face));
}

// For materials that are `MaterialConstants.isDetailed`.
[shader("fragment")]
float4 fragmentDetailed(VertexOutput input, bool front_face : SV_IsFrontFace) : SV_Target
{
    return surfaceColor<true>(input, readOpaqueSurface<true>(draw.material, input.uv, input.color, input.normal, input.tangent, front_face));
}

[shader("fragment")]
float4 fragmentDetailedMasked(VertexOutput input, bool front_face : SV_IsFrontFace) : SV_Target
{
    return surfaceColor<true>(input, readSurface<true>(draw.material, input.uv, input.color, input.normal, input.tangent, front_face));
}

// For `Frame.Format.mask` targets.
[shader("fragment")]
float4 fragmentMask(VertexOutput input) : SV_Target
{
    return maskSurface(draw.material, input.uv, input.color);
}

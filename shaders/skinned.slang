// Skinned meshes drawn with the engine's own shading; see `skinned_pass`.

import skinned_pass;
import glass;
import scene;

[shader("vertex")]
SkinnedVertex vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    return skinnedVertex(vertex_index);
}

// For games' own shaders.
[shader("vertex")]
ShadedSkinnedVertex vertexShaded(uint vertex_index : SV_VulkanVertexID)
{
    return shadedSkinnedVertex(vertex_index);
}

[shader("fragment")]
float4 fragmentMain(SkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return skinnedLit<false>(v, front_face);
}

// For materials that are `MaterialConstants.isDetailed`.
[shader("fragment")]
float4 fragmentDetailed(SkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return skinnedLit<true>(v, front_face);
}

// For materials scattering light inside; see `Material.scattersInside`.
[shader("fragment")]
float4 fragmentSubsurface(SkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return skinnedSubsurface(v, front_face);
}

// The same, its light left for subsurface_blur.slang to spread.
[shader("fragment")]
SplitOutput fragmentSubsurfaceSplit(SkinnedVertex v, bool front_face : SV_IsFrontFace)
{
    return skinnedSubsurfaceSplit(v, front_face);
}

// For materials that blend; see `Material.isTransparent`.
[shader("fragment")]
float4 fragmentBlended(SkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return skinnedBlended<false>(v, front_face);
}

[shader("fragment")]
float4 fragmentDetailedBlended(SkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return skinnedBlended<true>(v, front_face);
}

// For materials letting light through; see `Material.letsLightThrough`.
[shader("fragment")]
float4 fragmentGlass(SkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return skinnedGlass(v, front_face);
}

// As `fragmentGlass`, with no copy of what is behind; see `glassTinted`.
[shader("fragment")]
TintedGlass fragmentGlassTinted(SkinnedVertex v, bool front_face : SV_IsFrontFace)
{
    return skinnedGlassTinted(v, front_face);
}

[shader("fragment")]
float2 fragmentGlassBack(SkinnedVertex v) : SV_Target
{
    return skinnedGlassBack(v);
}

[shader("fragment")]
void fragmentPeel(SkinnedVertex v)
{
    skinnedPeel(v);
}

[shader("fragment")]
float4 fragmentMask(SkinnedVertex v) : SV_Target
{
    return skinnedMask(v);
}

// The world drawn with the engine's own shading; see `world_pass`.

import world_pass;
import glass;
import scene;

[shader("vertex")]
WorldVertex vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    return worldVertex(vertex_index);
}

[shader("fragment")]
float4 fragmentMain(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldOpaque<false>(v, front_face);
}

[shader("fragment")]
float4 fragmentMasked(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldMasked<false>(v, front_face);
}

// For materials that are `MaterialConstants.isDetailed`.
[shader("fragment")]
float4 fragmentDetailed(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldOpaque<true>(v, front_face);
}

[shader("fragment")]
float4 fragmentDetailedMasked(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldMasked<true>(v, front_face);
}

// For materials scattering light inside; see `Material.scattersInside`.
[shader("fragment")]
float4 fragmentSubsurface(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldSubsurface(v, front_face);
}

// The same, its light left for subsurface_blur.slang to spread.
[shader("fragment")]
SplitOutput fragmentSubsurfaceSplit(WorldVertex v, bool front_face : SV_IsFrontFace)
{
    return worldSubsurfaceSplit(v, front_face);
}

// For materials that blend; see `Material.isTransparent`.
[shader("fragment")]
float4 fragmentBlended(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldBlended<false>(v, front_face);
}

[shader("fragment")]
float4 fragmentDetailedBlended(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldBlended<true>(v, front_face);
}

// For materials letting light through; see `Material.letsLightThrough`.
[shader("fragment")]
float4 fragmentGlass(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return worldGlass(v, front_face);
}

// As `fragmentGlass`, with no copy of what is behind; see `glassTinted`.
[shader("fragment")]
TintedGlass fragmentGlassTinted(WorldVertex v, bool front_face : SV_IsFrontFace)
{
    return worldGlassTinted(v, front_face);
}

[shader("fragment")]
float2 fragmentGlassBack(WorldVertex v) : SV_Target
{
    return worldGlassBack(v);
}

[shader("fragment")]
void fragmentPeel(WorldVertex v)
{
    worldPeel(v);
}

[shader("fragment")]
float4 fragmentMask(WorldVertex v) : SV_Target
{
    return worldMask(v);
}

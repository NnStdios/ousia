// Meshes drawn with the engine's own shading; see `mesh_pass`.

import mesh_pass;
import glass;
import scene;

[shader("vertex")]
MeshVertex vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    return meshVertex(vertex_index);
}

// For games' own shaders.
[shader("vertex")]
ShadedMeshVertex vertexShaded(uint vertex_index : SV_VulkanVertexID)
{
    return shadedMeshVertex(vertex_index);
}

[shader("fragment")]
float4 fragmentMain(MeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return meshLit<false>(v, front_face);
}

// For materials that are `MaterialConstants.isDetailed`.
[shader("fragment")]
float4 fragmentDetailed(MeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return meshLit<true>(v, front_face);
}

// For materials scattering light inside; see `Material.scattersInside`.
[shader("fragment")]
float4 fragmentSubsurface(MeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return meshSubsurface(v, front_face);
}

// The same, its light left for subsurface_blur.slang to spread.
[shader("fragment")]
SplitOutput fragmentSubsurfaceSplit(MeshVertex v, bool front_face : SV_IsFrontFace)
{
    return meshSubsurfaceSplit(v, front_face);
}

// For materials that blend; see `Material.isTransparent`.
[shader("fragment")]
float4 fragmentBlended(MeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return meshBlended<false>(v, front_face);
}

[shader("fragment")]
float4 fragmentDetailedBlended(MeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return meshBlended<true>(v, front_face);
}

// For materials letting light through; see `Material.letsLightThrough`.
[shader("fragment")]
float4 fragmentGlass(MeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return meshGlass(v, front_face);
}

// As `fragmentGlass`, with no copy of what is behind; see `glassTinted`.
[shader("fragment")]
TintedGlass fragmentGlassTinted(MeshVertex v, bool front_face : SV_IsFrontFace)
{
    return meshGlassTinted(v, front_face);
}

[shader("fragment")]
float2 fragmentGlassBack(MeshVertex v) : SV_Target
{
    return meshGlassBack(v);
}

[shader("fragment")]
void fragmentPeel(MeshVertex v)
{
    meshPeel(v);
}

[shader("fragment")]
float4 fragmentMask(MeshVertex v) : SV_Target
{
    return meshMask(v);
}

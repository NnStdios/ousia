// Every way the engine draws with a game's surface shader, which `shaderc`
// loads as `game_surface`. Entry points must match `Shaders.SurfacePipeline`.

import game_surface;
import game_overlays;
import mesh_pass;
import skinned_pass;
import world_pass;
import glass;
import scene;

struct GameReaction : IReaction
{
    static Surface covered(SurfaceInput input, uint overlay, Surface before, Surface after)
    {
        return ::covered(input, overlay, before, after);
    }
};

struct GameSurface : ISurfaceShader
{
    static Surface surface(SurfaceInput input)
    {
        Surface surface = ::surface(input);
        applyOverlays<GameReaction>(input, surface);
        return surface;
    }
};

[shader("fragment")]
float4 worldMain(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorld<GameSurface, false, false>(v, front_face);
}

[shader("fragment")]
float4 worldMasked(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorld<GameSurface, false, true>(v, front_face);
}

[shader("fragment")]
float4 worldDetailed(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorld<GameSurface, true, false>(v, front_face);
}

[shader("fragment")]
float4 worldDetailedMasked(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorld<GameSurface, true, true>(v, front_face);
}

[shader("fragment")]
float4 worldBlended(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorldBlended<GameSurface, false>(v, front_face);
}

[shader("fragment")]
float4 worldDetailedBlended(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorldBlended<GameSurface, true>(v, front_face);
}

[shader("fragment")]
float4 worldMask(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorldMask<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 looseMain(WorldVertex v, LoosePlace place, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedLooseGround<GameSurface>(v, place, front_face);
}

[shader("fragment")]
float4 meshMain(ShadedMeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedMesh<GameSurface, false>(v, front_face);
}

[shader("fragment")]
float4 meshDetailed(ShadedMeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedMesh<GameSurface, true>(v, front_face);
}

[shader("fragment")]
float4 meshBlended(ShadedMeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedMeshBlended<GameSurface, false>(v, front_face);
}

[shader("fragment")]
float4 meshDetailedBlended(ShadedMeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedMeshBlended<GameSurface, true>(v, front_face);
}

[shader("fragment")]
float4 meshMask(ShadedMeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedMeshMask<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 skinnedMain(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedSkinned<GameSurface, false>(v, front_face);
}

[shader("fragment")]
float4 skinnedDetailed(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedSkinned<GameSurface, true>(v, front_face);
}

[shader("fragment")]
float4 skinnedBlended(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedSkinnedBlended<GameSurface, false>(v, front_face);
}

[shader("fragment")]
float4 skinnedDetailedBlended(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedSkinnedBlended<GameSurface, true>(v, front_face);
}

[shader("fragment")]
float4 skinnedMask(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedSkinnedMask<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 worldGlass(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorldGlass<GameSurface>(v, front_face);
}

[shader("fragment")]
TintedGlass worldGlassTinted(WorldVertex v, bool front_face : SV_IsFrontFace)
{
    return shadedWorldGlassTinted<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 meshGlass(ShadedMeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedMeshGlass<GameSurface>(v, front_face);
}

[shader("fragment")]
TintedGlass meshGlassTinted(ShadedMeshVertex v, bool front_face : SV_IsFrontFace)
{
    return shadedMeshGlassTinted<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 skinnedGlass(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedSkinnedGlass<GameSurface>(v, front_face);
}

[shader("fragment")]
TintedGlass skinnedGlassTinted(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace)
{
    return shadedSkinnedGlassTinted<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 worldSubsurface(WorldVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedWorldSubsurface<GameSurface>(v, front_face);
}

[shader("fragment")]
SplitOutput worldSubsurfaceSplit(WorldVertex v, bool front_face : SV_IsFrontFace)
{
    return shadedWorldSubsurfaceSplit<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 meshSubsurface(ShadedMeshVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedMeshSubsurface<GameSurface>(v, front_face);
}

[shader("fragment")]
SplitOutput meshSubsurfaceSplit(ShadedMeshVertex v, bool front_face : SV_IsFrontFace)
{
    return shadedMeshSubsurfaceSplit<GameSurface>(v, front_face);
}

[shader("fragment")]
float4 skinnedSubsurface(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace) : SV_Target
{
    return shadedSkinnedSubsurface<GameSurface>(v, front_face);
}

[shader("fragment")]
SplitOutput skinnedSubsurfaceSplit(ShadedSkinnedVertex v, bool front_face : SV_IsFrontFace)
{
    return shadedSkinnedSubsurfaceSplit<GameSurface>(v, front_face);
}

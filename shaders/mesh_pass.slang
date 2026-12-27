// Lit, textured meshes in world space (metres, +Y up), drawn with reverse
// depth, part by part. Vertices and the draw's transform and light are
// pulled through buffer device addresses rather than bound, so a part needs
// only push constants.

import scene;
import glass;
import ground_fog;
import ground_fogs;
__exported import ousia_surface;

// Must match `DrawConstants` in src/renderer/vulkan/MeshPass.zig.
struct DrawConstants
{
    Material material;
    DrawData* data;
    Vertex* vertices;
    Scene* scene;
    // What the game's shader reads; see `surfaceInput`.
    uint* shader_data;
    // The material's sections, written for transparent and layered ones and those with a subsurface.
    Sections* sections;
};

[[vk::push_constant]]
ConstantBuffer<DrawConstants> draw;

public struct MeshVertex
{
    public float4 position : SV_Position;
    public float3 world : POSITION0;
    public float3 normal : NORMAL0;
    public float4 tangent : TANGENT0;
    public float4 color : COLOR0;
    public float2 uv : TEXCOORD0;
};

public MeshVertex meshVertex(uint vertex_index)
{
    Vertex v = draw.vertices[vertex_index];
    float4 world = mul(float4(v.position, 1.0), draw.data.model);
    MeshVertex output;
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

float gridShade(MeshVertex v, Surface surface)
{
    return 1.0 - (hasGrid(draw.material) ? grid_strength * gridLine(v.world, surface.normal) : 0.0);
}

float4 meshColor<let detailed : bool>(MeshVertex v, Surface surface)
{
    float3 color = shadeModel<detailed>(draw.data, draw.scene, surface, v.world);
    return float4(color * gridShade(v, surface), 1.0);
}

// For opaque and masked materials with a subsurface, not spreading its light over the screen.
float4 meshSubsurfaceColor(MeshVertex v, Surface surface)
{
    Bend bend = bendOf(normalize(v.normal), v.world, surfaceSpread(surface));
    SplitLight split = splitModelLight(draw.data, draw.scene, surface, v.world, farSide(draw.scene, draw.sections, surface, v.world, v.position, v.normal), bend);
    return float4(joinedLight(split) * gridShade(v, surface), 1.0);
}

// The same with its light to be spread over the screen.
SplitOutput meshSplitOutput(MeshVertex v, Surface surface)
{
    return splitOutput(draw.scene, splitModelLight(draw.data, draw.scene, surface, v.world, farSide(draw.scene, draw.sections, surface, v.world, v.position, v.normal), noBend()), surfaceSpread(surface), gridShade(v, surface), v.world);
}

public float4 meshSubsurface(MeshVertex v, bool front_face)
{
    Surface surface = readSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    readSubsurface(draw.sections, v.uv, surface);
    return meshSubsurfaceColor(v, surface);
}

public SplitOutput meshSubsurfaceSplit(MeshVertex v, bool front_face)
{
    Surface surface = readSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    readSubsurface(draw.sections, v.uv, surface);
    return meshSplitOutput(v, surface);
}

public float4 meshLit<let detailed : bool>(MeshVertex v, bool front_face)
{
    return meshColor<detailed>(v, readSurface<detailed>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// Premultiplied by its opacity, behind the ground fog in front of it.
float4 meshBlendedColor<let detailed : bool>(MeshVertex v, Surface surface)
{
    return groundFogOver(groundFogBefore(draw.scene, v.world, v.position), blended(meshColor<detailed>(v, surface).rgb, surface.opacity));
}

public float4 meshBlended<let detailed : bool>(MeshVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    Surface surface = readBlendedSurface<detailed>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    return meshBlendedColor<detailed>(v, surface);
}

float4 meshGlassColor(MeshVertex v, Surface surface)
{
    float3 diffuse;
    float3 reflected;
    modelLight(draw.data, draw.scene, surface, v.world, diffuse, reflected);
    return glassColor<true>(draw.scene, draw.sections, surface, v.world, v.position, v.uv, diffuse, reflected);
}

TintedGlass meshGlassTintedColor(MeshVertex v, Surface surface)
{
    float3 diffuse;
    float3 reflected;
    modelLight(draw.data, draw.scene, surface, v.world, diffuse, reflected);
    return glassTinted<true>(draw.scene, draw.sections, surface, v.world, v.position, v.uv, diffuse, reflected);
}

// For materials letting light through; see `Material.letsLightThrough`.
public float4 meshGlass(MeshVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return meshGlassColor(v, readBlendedSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// As `meshGlass`, with no copy of what is behind; see `glassTinted`.
public TintedGlass meshGlassTinted(MeshVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return meshGlassTintedColor(v, readBlendedSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// The back faces of glass, into `GlassTargets.back_format`.
public float2 meshGlassBack(MeshVertex v)
{
    return glassBack(draw.sections, v.position, readOpaqueSurface<false>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, true).normal);
}

// The depth of a layer peeled from transparent things; see `GlassPass.beginPeel`.
public void meshPeel(MeshVertex v)
{
    peelOut(draw.sections, v.position);
}

// For `Frame.Format.mask` targets.
public float4 meshMask(MeshVertex v)
{
    return maskSurface(draw.material, v.uv, v.color);
}

public struct ShadedMeshVertex
{
    public MeshVertex base;
    public float3 object_position : POSITION1;
};

public ShadedMeshVertex shadedMeshVertex(uint vertex_index)
{
    return { meshVertex(vertex_index), draw.vertices[vertex_index].position };
}

SurfaceInput meshInput<let detailed : bool>(ShadedMeshVertex v, bool front_face)
{
    return surfaceInput(draw.material, draw.sections, draw.scene, draw.shader_data, v.base.world, v.object_position, v.base.uv, float2(0.0), draw.data.values, v.base.color, v.base.normal, v.base.tangent, front_face, detailed);
}

// The mesh as a game's shader draws it.
public float4 shadedMesh<S : ISurfaceShader, let detailed : bool>(ShadedMeshVertex v, bool front_face)
{
    Surface surface = S.surface(meshInput<detailed>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return meshColor<detailed>(v.base, surface);
}

public float4 shadedMeshSubsurface<S : ISurfaceShader>(ShadedMeshVertex v, bool front_face)
{
    Surface surface = S.surface(meshInput<true>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return meshSubsurfaceColor(v.base, surface);
}

public SplitOutput shadedMeshSubsurfaceSplit<S : ISurfaceShader>(ShadedMeshVertex v, bool front_face)
{
    Surface surface = S.surface(meshInput<true>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return meshSplitOutput(v.base, surface);
}

public float4 shadedMeshBlended<S : ISurfaceShader, let detailed : bool>(ShadedMeshVertex v, bool front_face)
{
    peelOut(draw.sections, v.base.position);
    Surface surface = S.surface(meshInput<detailed>(v, front_face));
    return meshBlendedColor<detailed>(v.base, surface);
}

public float4 shadedMeshGlass<S : ISurfaceShader>(ShadedMeshVertex v, bool front_face)
{
    peelOut(draw.sections, v.base.position);
    return meshGlassColor(v.base, S.surface(meshInput<true>(v, front_face)));
}

public TintedGlass shadedMeshGlassTinted<S : ISurfaceShader>(ShadedMeshVertex v, bool front_face)
{
    peelOut(draw.sections, v.base.position);
    return meshGlassTintedColor(v.base, S.surface(meshInput<true>(v, front_face)));
}

public float4 shadedMeshMask<S : ISurfaceShader>(ShadedMeshVertex v, bool front_face)
{
    cutOut(draw.material, S.surface(meshInput<true>(v, front_face)).opacity);
    return float4(1.0);
}

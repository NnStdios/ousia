// Skinned meshes: each vertex moved by up to four joint matrices, then
// textured and lit like the mesh pass, part by part. Everything but the
// material is pulled through buffer device addresses.

import scene;
import glass;
import ground_fog;
import ground_fogs;
__exported import ousia_surface;

// Must match `DrawConstants` in src/renderer/vulkan/SkinnedPass.zig.
struct DrawConstants
{
    Material material;
    DrawData* data;
    Vertex* vertices;
    SkinWeights* skin;
    Joint* joints;
    Scene* scene;
    // What the game's shader reads; see `surfaceInput`.
    uint* shader_data;
    // The material's sections, written for transparent and layered ones and those with a subsurface.
    Sections* sections;
};

[[vk::push_constant]]
ConstantBuffer<DrawConstants> draw;

public struct SkinnedVertex
{
    public float4 position : SV_Position;
    public float3 world : POSITION0;
    public float3 normal : NORMAL0;
    public float4 tangent : TANGENT0;
    public float4 color : COLOR0;
    public float2 uv : TEXCOORD0;
};

public SkinnedVertex skinnedVertex(uint vertex_index)
{
    Vertex v = draw.vertices[vertex_index];
    float4x4 skin = skinMatrix(draw.joints, draw.skin[vertex_index]);
    float4 world = mul(mul(float4(v.position, 1.0), skin), draw.data.model);
    SkinnedVertex output;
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

float4 skinnedColor<let detailed : bool>(SkinnedVertex v, Surface surface)
{
    float3 color = shadeModel<detailed>(draw.data, draw.scene, surface, v.world);
    return float4(color, 1.0);
}

// For opaque and masked materials with a subsurface, not spreading its light over the screen.
float4 skinnedSubsurfaceColor(SkinnedVertex v, Surface surface)
{
    Bend bend = bendOf(normalize(v.normal), v.world, surfaceSpread(surface));
    return float4(joinedLight(splitModelLight(draw.data, draw.scene, surface, v.world, farSide(draw.scene, draw.sections, surface, v.world, v.position, v.normal), bend)), 1.0);
}

// The same with its light to be spread over the screen.
SplitOutput skinnedSplitOutput(SkinnedVertex v, Surface surface)
{
    return splitOutput(draw.scene, splitModelLight(draw.data, draw.scene, surface, v.world, farSide(draw.scene, draw.sections, surface, v.world, v.position, v.normal), noBend()), surfaceSpread(surface), 1.0, v.world);
}

public float4 skinnedSubsurface(SkinnedVertex v, bool front_face)
{
    Surface surface = readSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    readSubsurface(draw.sections, v.uv, surface);
    return skinnedSubsurfaceColor(v, surface);
}

public SplitOutput skinnedSubsurfaceSplit(SkinnedVertex v, bool front_face)
{
    Surface surface = readSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    readSubsurface(draw.sections, v.uv, surface);
    return skinnedSplitOutput(v, surface);
}

public float4 skinnedLit<let detailed : bool>(SkinnedVertex v, bool front_face)
{
    return skinnedColor<detailed>(v, readSurface<detailed>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// Premultiplied by its opacity, behind the ground fog in front of it.
float4 skinnedBlendedColor<let detailed : bool>(SkinnedVertex v, Surface surface)
{
    return groundFogOver(groundFogBefore(draw.scene, v.world, v.position), blended(skinnedColor<detailed>(v, surface).rgb, surface.opacity));
}

public float4 skinnedBlended<let detailed : bool>(SkinnedVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    Surface surface = readBlendedSurface<detailed>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    return skinnedBlendedColor<detailed>(v, surface);
}

float4 skinnedGlassColor(SkinnedVertex v, Surface surface)
{
    float3 diffuse;
    float3 reflected;
    modelLight(draw.data, draw.scene, surface, v.world, diffuse, reflected);
    return glassColor<true>(draw.scene, draw.sections, surface, v.world, v.position, v.uv, diffuse, reflected);
}

TintedGlass skinnedGlassTintedColor(SkinnedVertex v, Surface surface)
{
    float3 diffuse;
    float3 reflected;
    modelLight(draw.data, draw.scene, surface, v.world, diffuse, reflected);
    return glassTinted<true>(draw.scene, draw.sections, surface, v.world, v.position, v.uv, diffuse, reflected);
}

// For materials letting light through; see `Material.letsLightThrough`.
public float4 skinnedGlass(SkinnedVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return skinnedGlassColor(v, readBlendedSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// As `skinnedGlass`, with no copy of what is behind; see `glassTinted`.
public TintedGlass skinnedGlassTinted(SkinnedVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return skinnedGlassTintedColor(v, readBlendedSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// The back faces of glass, into `GlassTargets.back_format`.
public float2 skinnedGlassBack(SkinnedVertex v)
{
    return glassBack(draw.sections, v.position, readOpaqueSurface<false>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, true).normal);
}

// The depth of a layer peeled from transparent things; see `GlassPass.beginPeel`.
public void skinnedPeel(SkinnedVertex v)
{
    peelOut(draw.sections, v.position);
}

// For `Frame.Format.mask` targets.
public float4 skinnedMask(SkinnedVertex v)
{
    return maskSurface(draw.material, v.uv, v.color);
}

public struct ShadedSkinnedVertex
{
    public SkinnedVertex base;
    public float3 object_position : POSITION1;
};

public ShadedSkinnedVertex shadedSkinnedVertex(uint vertex_index)
{
    return { skinnedVertex(vertex_index), draw.vertices[vertex_index].position };
}

SurfaceInput skinnedInput<let detailed : bool>(ShadedSkinnedVertex v, bool front_face)
{
    return surfaceInput(draw.material, draw.sections, draw.scene, draw.shader_data, v.base.world, v.object_position, v.base.uv, float2(0.0), draw.data.values, v.base.color, v.base.normal, v.base.tangent, front_face, detailed);
}

// The mesh as a game's shader draws it.
public float4 shadedSkinned<S : ISurfaceShader, let detailed : bool>(ShadedSkinnedVertex v, bool front_face)
{
    Surface surface = S.surface(skinnedInput<detailed>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return skinnedColor<detailed>(v.base, surface);
}

public float4 shadedSkinnedSubsurface<S : ISurfaceShader>(ShadedSkinnedVertex v, bool front_face)
{
    Surface surface = S.surface(skinnedInput<true>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return skinnedSubsurfaceColor(v.base, surface);
}

public SplitOutput shadedSkinnedSubsurfaceSplit<S : ISurfaceShader>(ShadedSkinnedVertex v, bool front_face)
{
    Surface surface = S.surface(skinnedInput<true>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return skinnedSplitOutput(v.base, surface);
}

public float4 shadedSkinnedBlended<S : ISurfaceShader, let detailed : bool>(ShadedSkinnedVertex v, bool front_face)
{
    peelOut(draw.sections, v.base.position);
    Surface surface = S.surface(skinnedInput<detailed>(v, front_face));
    return skinnedBlendedColor<detailed>(v.base, surface);
}

public float4 shadedSkinnedGlass<S : ISurfaceShader>(ShadedSkinnedVertex v, bool front_face)
{
    peelOut(draw.sections, v.base.position);
    return skinnedGlassColor(v.base, S.surface(skinnedInput<true>(v, front_face)));
}

public TintedGlass shadedSkinnedGlassTinted<S : ISurfaceShader>(ShadedSkinnedVertex v, bool front_face)
{
    peelOut(draw.sections, v.base.position);
    return skinnedGlassTintedColor(v.base, S.surface(skinnedInput<true>(v, front_face)));
}

public float4 shadedSkinnedMask<S : ISurfaceShader>(ShadedSkinnedVertex v, bool front_face)
{
    cutOut(draw.material, S.surface(skinnedInput<true>(v, front_face)).opacity);
    return float4(1.0);
}

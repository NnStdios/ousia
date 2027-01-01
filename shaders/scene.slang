// What the 3D scene's shaders share: the vertex, scene, and material layouts,
// the bindless textures, colour decoding, reading materials, clustered
// dynamic lights, the sky's light (`SkyLight`), its suns' shadowed light, and
// the fixed sun and sky light for whatever has no baked light when there is no sky.
//
// Matrices compile row-major (zslang's default), matching `Mat4`'s memory
// order, and points are row vectors: `mul(p, M)` is `Mat4.transformPoint`.
module scene;

__include reflection_rays;
__include glass_rays;
__include subsurface_light;
__include back_faces;

__exported import openpbr;
__exported import material_sections;
__exported import light_shadows;

// Must match `Mesh.Vertex` in src/renderer/Mesh.zig.
public struct Vertex
{
    public float3 position;
    // sRGB-encoded RGBA, R in the low byte.
    public uint color;
    public float3 normal;
    public uint padding;
    public float2 uv;
    public float2 lightmap_uv;
    // xyz along +U; the bitangent is cross(normal, xyz) * w.
    public float4 tangent;
};

// Must match `Mesh.SkinWeights` in src/renderer/Mesh.zig: four u16s in each
// vector, the first in the low half of `x`.
public struct SkinWeights
{
    public uint2 joints;
    public uint2 weights;
};

public struct Joint
{
    public float4x4 matrix;
};

// Must match `MeshPass.DrawData` in src/renderer/vulkan/MeshPass.zig.
public struct DrawData
{
    public float4x4 model;
    // An ambient cube: +X, -X, +Y, -Y, +Z, -Z, rgb used.
    public float4 ambient[6];
    // How each face of the ambient cube answers the sky (`skyResponse`):
    // the share of the sky it sees, rgb, and its mean direction to it, xyz, with the share of its light from lamps in w.
    public float4 sky_color[6];
    public float4 sky_direction[6];
    // 0 lights the mesh with the open sky instead (or the fixed sun and sky).
    public uint has_ambient;
    uint3 padding;
    // `MeshDraw.values`.
    public float4 values;
};

// Must match `DynamicLights.GpuLight` in src/renderer/DynamicLights.zig.
public struct Light
{
    public float3 position;
    public float range;
    // Colour times intensity over pi.
    public float3 color;
    public float spot_scale;
    public float3 direction;
    public float spot_offset;
    // 1 more than its index in `Scene.light_shadows`; 0 shines through everything.
    public uint shadow;
    // How much of it shines where `shadow` is read.
    public float map_share;
    // Of the ball that shines, m.
    public float radius;
    uint padding;
};

// Must match `DynamicLights.ClusterRange`.
public struct ClusterRange
{
    public uint offset;
    public uint count;
};

// Must match `ReflectionProbeList.GpuProbe` in src/renderer/vulkan/ReflectionProbeList.zig.
public struct ReflectionProbe
{
    public float3 position;
    public float blend_distance;
    public float3 box_min;
    // Its slot in `cubes`.
    public uint cube;
    public float3 box_max;
    public float last_level;
    // The luminance of the light at `position`, per ambient cube direction.
    public float ambient[6];
    // Moving things a reflection in its box could show; see `reflection_rays`.
    public uint moving_count;
    uint padding;
    // The share of each face's light that is from lamps.
    public float lamps[6];
    uint2 padding2;
    // How each face answers the sky, as `DrawData.sky_color` and
    // `sky_direction`: the direction in xyz, the colour's luminance in w.
    public float4 sky[6];
};

// Must match `SkyPass.Light` in src/renderer/vulkan/SkyPass.zig: the sky's
// light as L1 spherical harmonics, multiplied out so that the light from
// along a unit direction d is ambient + d.x * directional[0] + d.y *
// directional[1] + d.z * directional[2] (rgb used).
public struct SkyLight
{
    public float4 ambient;
    public float4 directional[3];
    // Soft suns are in `ambient` and `directional` instead.
    public uint sun_count;
    // How much of the light of what is baked into the scene clouds let through; see `bakedUnderSky`.
    public float baked_through;
    // How much of the answers to this sky counts: less than 1 where the scene's lightmap has its light.
    public float share;
    public uint padding2;
    public SkySun suns[sky_suns_max];
    // Lightning: rgb is the mean over the sky, w how bright its bolt is.
    public float4 flash;
    // Toward where it is brightest; w is the bolt's seed.
    public float4 flash_direction;
};

// Must match `Sky.layers_max` in src/renderer/Sky.zig: every layer may be a sun.
public static const uint sky_suns_max = 8;

// Must match `SkyPass.Sun` in src/renderer/vulkan/SkyPass.zig.
public struct SkySun
{
    // The sun's light reaching the ground, rgb, after the sky's layers in
    // front of it; w is its shadow slot plus one, 0 when it casts none.
    public float4 light;
    // Toward the sun in xyz; w is the cosine of its disc's angular radius.
    public float4 direction;
};

// Must match `Scene` in src/renderer/vulkan/scene_constants.zig.
public struct Scene
{
    public float4x4 view_projection;
    // World to view space (+Z forward), for finding a point's light cluster.
    public float4x4 view;
    // The camera's world position in xyz.
    public float4 camera;
    public Light* lights;
    public ClusterRange* clusters;
    // Indices into `lights`, grouped by cluster.
    public uint* light_indices;
    // The projection's x and y scale: normalised device xy is view xy * scale / z.
    public float2 projection_scale;
    // A depth's slice is floor(log2(depth) * slice_scale + slice_bias).
    public float slice_scale;
    public float slice_bias;
    // Multiplies everything the scene draws; see `DrawList.Backdrop`.
    public float brightness;
    // Seconds; see `DrawList.time_seconds`.
    public float time;
    // Smallest box first.
    public ReflectionProbe* reflection_probes;
    public uint reflection_probe_count;
    // 0 without a sky, when `sky` is null and what has no baked light gets
    // the fixed sun and sky. A flag, as comparing pointers needs 64-bit integers.
    public uint has_sky;
    public LayerTables layer_tables;
    public SkyLight* sky;
    // One per shadow slot, for the suns with `SkySun.light.w` set; only when `sun_shadows_on`.
    public SunShadow* sun_shadows;
    // See `sunVisibility`.
    public uint sun_shadow_filter;
    // 1 when the moving things in the shadow maps are this scene's.
    public uint moving_shadows;
    // What rays may meet; null without `has_traced`.
    public TracedScene* traced;
    public uint has_traced;
    // How many 4-byte words after this the ground fogs are; 0 without. Only
    // what blends reads it, by `groundFogBefore`.
    public uint ground_fogs;
    // For `Light.shadow`.
    public LightShadow* light_shadows;
    // See `lightVisibility`.
    public uint light_shadow_filter;
    // 1 when the moving things in the lights' shadow maps are this scene's.
    public uint moving_light_shadows;
    // Where each of the game's overlays finds its data, in 4-byte words after this, one
    // word for each; null without. See `SurfaceDrawing.writeOverlays`.
    public uint* overlays;
};

// Must match `MaterialConstants` in src/renderer/vulkan/MaterialConstants.zig,
// where each part is explained: half floats, then bits, then the images, two to a word.
public struct Material
{
    uint2 base_color;
    uint2 emission;
    uint2 specular_color;
    uint2 surface;
    uint2 detail;
    uint bits;
    uint images[7];
};

// Must match `Bits` in src/renderer/vulkan/MaterialConstants.zig.
static const uint bit_grid = 1;
static const uint bit_uncommon_images = 2;
static const uint metalness_channel = 2;
static const uint roughness_channel = 4;
static const uint opacity_channel = 6;
static const uint base_weight_channel = 8;
static const uint diffuse_roughness_channel = 10;
static const uint specular_weight_channel = 12;
static const uint ior_channel = 14;
static const uint anisotropy_channel = 16;
static const uint emission_luminance_channel = 18;
static const uint bit_layers = 1u << 20;
static const uint bit_subsurface = 1u << 21;

// Must match `Images` in src/renderer/vulkan/MaterialConstants.zig.
static const uint base_color_image = 0;
static const uint normal_image = 1;
static const uint metalness_image = 2;
static const uint roughness_image = 3;
static const uint emission_color_image = 4;
static const uint opacity_image = 5;
static const uint base_weight_image = 6;
static const uint diffuse_roughness_image = 7;
static const uint specular_weight_image = 8;
static const uint specular_color_image = 9;
static const uint ior_image = 10;
static const uint anisotropy_image = 11;
static const uint emission_luminance_image = 12;
static const uint tangent_image = 13;

// Bindings must match src/renderer/vulkan/Textures.zig.
[[vk::binding(0, 0)]]
public Texture2D textures[];
[[vk::binding(1, 0)]]
public SamplerState clamp_sampler;

// `level` of the image in `slot` through a cubic B-spline, in four bilinear
// reads, so that its pixels do not show however large they are drawn.
public float3 cubicRead(uint slot, float2 uv, float2 texel_size, float level)
{
    Texture2D image = textures[NonUniformResourceIndex(slot)];
    float2 texel = uv / texel_size - 0.5;
    float2 corner = floor(texel);
    float2 f = texel - corner;
    float2 f2 = f * f;
    float2 f3 = f2 * f;
    float2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0;
    float2 w1 = (4.0 - 6.0 * f2 + 3.0 * f3) / 6.0;
    float2 w3 = f3 / 6.0;
    float2 low = w0 + w1;
    float2 high = 1.0 - low;
    // Between each two texels, where the bilinear read weighs them as wanted.
    float2 low_uv = (corner - 0.5 + w1 / low) * texel_size;
    float2 high_uv = (corner + 1.5 + w3 / high) * texel_size;
    return low.y * (low.x * image.SampleLevel(clamp_sampler, low_uv, level).rgb + high.x * image.SampleLevel(clamp_sampler, float2(high_uv.x, low_uv.y), level).rgb)
        + high.y * (low.x * image.SampleLevel(clamp_sampler, float2(low_uv.x, high_uv.y), level).rgb + high.x * image.SampleLevel(clamp_sampler, high_uv, level).rgb);
}
[[vk::binding(2, 0)]]
public SamplerState material_samplers[9];
[[vk::binding(4, 0)]]
public TextureCube cubes[];

// Must match `Textures.noise_descriptor` in src/renderer/vulkan/Textures.zig.
public static const uint noise_slot = 4608;

// Must match `DynamicLights.tiles_x`, `tiles_y`, and `slices`.
static const uint tiles_x = 16;
static const uint tiles_y = 9;
static const uint slices = 24;

static const float pi = 3.14159265358979;

// Whether the surface is shaded by its material's relief. Compute nothing from
// it but branches, as from `sun_shadows_on`. Must match `relief_shadows_constant`
// in src/renderer/vulkan/Pipeline.zig.
[[vk::constant_id(1)]]
const bool relief_shadows_on = false;

static const float3 sun_direction = normalize(float3(0.45, 0.8, -0.35));
static const float3 sun_color = float3(1.0, 0.95, 0.85);
static const float3 sky_ambient = float3(0.32, 0.36, 0.45);
static const float3 ground_ambient = float3(0.16, 0.14, 0.12);

public float3 srgbToLinear(float3 c)
{
    return select(c <= 0.04045, c / 12.92, pow((c + 0.055) / 1.055, 2.4));
}

public float4 unpackColor(uint packed)
{
    return float4(packed & 0xff, (packed >> 8) & 0xff, (packed >> 16) & 0xff, packed >> 24) / 255.0;
}

uint4 unpackHalves(uint2 packed)
{
    return uint4(packed.x & 0xffff, packed.x >> 16, packed.y & 0xffff, packed.y >> 16);
}

// How `joints` move a vertex weighted by `skin`.
public float4x4 skinMatrix(Joint* joints, SkinWeights skin)
{
    uint4 which = unpackHalves(skin.joints);
    float4 weights = float4(unpackHalves(skin.weights)) / 65535.0;
    return joints[which.x].matrix * weights.x
        + joints[which.y].matrix * weights.y
        + joints[which.z].matrix * weights.z
        + joints[which.w].matrix * weights.w;
}

// The light reaching a surface facing `n` (unit length) with nothing around
// it: the open sky and its suns, but those `sunLight` adds with shadows, or
// without a sky, a fixed one.
public float3 sceneLight(Scene* scene, float3 n)
{
    SkyLight* sky = scene.sky;
    if (scene.has_sky != 0)
    {
        float3 light = openSkyLight(sky, n);
        for (uint i = 0; i < sky.sun_count; i++)
        {
            if (sun_shadows_on && sky.suns[i].light.w != 0.0)
                continue;
            light += sky.suns[i].light.rgb * saturate(dot(n, sky.suns[i].direction.xyz)) / pi;
        }
        return light;
    }
    float3 ambient = lerp(ground_ambient, sky_ambient, n.y * 0.5 + 0.5);
    return ambient + sun_color * saturate(dot(n, sun_direction));
}

// The mean of `sceneLight` over every direction, under `sky` if there is one,
// without the suns casting shadows if `shadowed_apart`.
public float3 meanOpenLight(SkyLight* sky, bool has_sky, bool shadowed_apart)
{
    // A sphere's mean of a light's cosine is a quarter.
    if (!has_sky)
        return 0.5 * (ground_ambient + sky_ambient) + 0.25 * sun_color;
    float3 light = sky.ambient.rgb + sky.flash.rgb;
    for (uint i = 0; i < sky.sun_count; i++)
    {
        if (!shadowed_apart || sky.suns[i].light.w == 0.0)
            light += sky.suns[i].light.rgb * (0.25 / pi);
    }
    return light;
}

// The sky's light from along `d`, which may be shorter than unit length: a
// baked response's mean direction to the sky (`skyResponse`).
public float3 skyRadiance(SkyLight* sky, float3 d)
{
    return max(sky.ambient.rgb + d.x * sky.directional[0].rgb + d.y * sky.directional[1].rgb + d.z * sky.directional[2].rgb, 0.0);
}

// The light of lightning from along `d`, as for `skyRadiance`: more from its own side.
float3 flashRadiance(SkyLight* sky, float3 d)
{
    return sky.flash.rgb * max(1.0 + 1.4 * dot(d, sky.flash_direction.xyz), 0.0);
}

// The sky's light on a surface facing `n` (unit length) that sees all of
// it: a cosine-weighted mean of the sky over the hemisphere, whose mean
// direction is 2/3 of the normal.
public float3 openSkyLight(SkyLight* sky, float3 n)
{
    return skyRadiance(sky, n * (2.0 / 3.0)) + flashRadiance(sky, n * (2.0 / 3.0));
}

// The light the sky gives a spot whose bake found it sees `color` of the
// sky (rgb, bounces included, 1 for all of it), along mean direction
// `direction` (unit length or shorter); none without a sky.
public float3 skyResponse(Scene* scene, float3 color, float3 direction)
{
    if (scene.has_sky == 0)
        return float3(0.0);
    SkyLight* sky = scene.sky;
    return color * (skyRadiance(sky, direction) * sky.share + flashRadiance(sky, direction));
}

// `baked` light, of which `lamps` is from lamps, as clouds in front of the sun and the sky it was baked under leave it.
public float3 bakedUnderSky(Scene* scene, float3 baked, float3 lamps)
{
    return scene.has_sky == 0 ? baked : lerp(lamps, baked, scene.sky.baked_through);
}

// How much of the baked light clouds leave at a spot that has the share `lamps` of it from lamps, 0 to 1.
public float bakedKept(SkyLight* sky, float lamps)
{
    return lerp(sky.baked_through, 1.0, saturate(lamps));
}

uint tileOf(float ndc, uint count)
{
    return uint(clamp(floor((ndc + 1.0) * 0.5 * count), 0.0, float(count - 1)));
}

// Must match `DynamicLights.clusterOf`.
uint clusterOf(Scene* scene, float3 view)
{
    float2 ndc = view.xy * scene.projection_scale / view.z;
    uint slice = uint(clamp(floor(log2(view.z) * scene.slice_scale + scene.slice_bias), 0.0, float(slices - 1)));
    return (slice * tiles_y + tileOf(ndc.y, tiles_y)) * tiles_x + tileOf(ndc.x, tiles_x);
}

// What slot 0 holds is white, so it reads as no image.
public float4 sampleImage(uint slot, float2 uv)
{
    return textures[NonUniformResourceIndex(slot & 0xfff)].Sample(material_samplers[slot >> 12], uv);
}

// The same at full size, in any stage.
public float4 sampleImageAt(uint slot, float2 uv)
{
    return textures[NonUniformResourceIndex(slot & 0xfff)].SampleLevel(material_samplers[slot >> 12], uv, 0.0);
}

// The last image a material's numbers were read from, as most share one.
struct ImageCache
{
    uint image;
    float4 texel;
};

float4 unpackHalfFloats(uint2 packed)
{
    return float4(unpackHalf2x16ToFloat(packed.x), unpackHalf2x16ToFloat(packed.y));
}

// The `ImageSlot` of image `which`; 0 is none.
uint imageSlot(Material material, uint which)
{
    return (material.images[which >> 1] >> ((which & 1) * 16)) & 0xffff;
}

float4 sampleCached(uint slot, float2 uv, inout ImageCache cache)
{
    if (slot != cache.image)
    {
        cache.image = slot;
        cache.texel = sampleImage(slot, uv);
    }
    return cache.texel;
}

float readValue(Material material, float value, uint which, uint channel, float2 uv, inout ImageCache cache)
{
    uint slot = imageSlot(material, which);
    if (slot == 0)
        return value;
    return value * sampleCached(slot, uv, cache)[(material.bits >> channel) & 3];
}

float3 readColor(Material material, float3 value, uint which, float2 uv)
{
    uint slot = imageSlot(material, which);
    return slot == 0 ? value : value * sampleImage(slot, uv).rgb;
}

// Colour times weight, and opacity.
float4 baseColor(Material material, float2 uv, float4 vertex_color)
{
    float4 color = unpackHalfFloats(material.base_color) * vertex_color;
    ImageCache cache = { 0, float4(1.0) };
    uint slot = imageSlot(material, base_color_image);
    if (slot != 0)
        color.rgb *= sampleCached(slot, uv, cache).rgb;
    color.a = readValue(material, color.a, opacity_image, opacity_channel, uv, cache);
    return color;
}

float alphaCutoff(Material material)
{
    return unpackHalf2x16ToFloat(material.detail.x).y;
}

// Discards what the alpha cutoff masks out.
public void cutOut(Material material, float opacity)
{
    if (saturate(opacity) < alphaCutoff(material))
        discard;
}

// Like `readOpaqueSurface`, discarding what the alpha cutoff masks out.
public Surface readSurface<let detailed : bool>(Material material, Sections* sections, float2 uv, float4 vertex_color, float3 normal, float4 tangent, bool front_face)
{
    float4 base = baseColor(material, uv, vertex_color);
    if (base.a < alphaCutoff(material))
        discard;
    return readRest<detailed>(material, sections, base.rgb, uv, normal, tangent, front_face);
}

// Reads all of `material` with its opacity, discarding nothing, for surfaces
// drawn over what is behind them.
public Surface readBlendedSurface<let detailed : bool>(Material material, Sections* sections, float2 uv, float4 vertex_color, float3 normal, float4 tangent, bool front_face)
{
    float4 base = baseColor(material, uv, vertex_color);
    Surface surface = readRest<detailed>(material, sections, base.rgb, uv, normal, tangent, front_face);
    surface.opacity = base.a;
    return surface;
}

// `color` covering `opacity` of what is behind it, premultiplied, as blended pipelines take it.
public float4 blended(float3 color, float opacity)
{
    float coverage = saturate(opacity);
    return float4(color * coverage, coverage);
}

// What a pass into a `Frame.Format.mask` target writes: 1 wherever the surface is.
public float4 maskSurface(Material material, float2 uv, float4 vertex_color)
{
    if (baseColor(material, uv, vertex_color).a < alphaCutoff(material))
        discard;
    return float4(1.0);
}

// Reads `material` at `uv`, its uncommon images and its layers from
// `sections` only if `detailed`. `normal` and `tangent` are the interpolated
// ones, in world space, and `vertex_color` the linear vertex colour. A shader
// that can reach `discard` loses early depth rejection, so surfaces with no
// alpha cutoff are drawn through this.
public Surface readOpaqueSurface<let detailed : bool>(Material material, Sections* sections, float2 uv, float4 vertex_color, float3 normal, float4 tangent, bool front_face)
{
    float3 base = readColor(material, unpackHalfFloats(material.base_color).rgb * vertex_color.rgb, base_color_image, uv);
    return readRest<detailed>(material, sections, base, uv, normal, tangent, front_face);
}

// Reads all of `material`, opacity included, discarding nothing. Its uncommon
// images, layers, subsurface, and tangent only if `detailed`, as nothing else is lit by them.
public Surface readWholeSurface<let detailed : bool>(Material material, Sections* sections, float2 uv, float4 vertex_color, float3 normal, float4 tangent, bool front_face)
{
    float4 base = baseColor(material, uv, vertex_color);
    Surface surface = readRest<detailed>(material, sections, base.rgb, uv, normal, tangent, front_face);
    surface.opacity = base.a;
    if (!detailed)
        return surface;
    if ((material.bits & bit_subsurface) != 0)
        readSubsurface(sections, uv, surface);
    if (surface.anisotropy <= 0.0)
        surface.tangent = turnedTangent(material, normalize(normal), tangent, uv);
    return surface;
}

// Along the surface facing `n`, turned as the material says at `uv`.
public float3 turnedTangent(Material material, float3 n, float4 tangent, float2 uv)
{
    float4 detail = unpackHalfFloats(material.detail);
    return turned(n, tangent, imageSlot(material, tangent_image), detail.zw, uv);
}

// The mesh's `tangent` along the surface facing `n`, turned by the direction
// image in `slot` (0 for none) at `uv`, then by the angle of cosine and sine `turn`.
float3 turned(float3 n, float4 tangent, uint slot, float2 turn, float2 uv)
{
    float3 t = tangent.xyz - n * dot(n, tangent.xyz);
    t *= rsqrt(max(dot(t, t), 1e-12));
    if (slot != 0)
    {
        float2 direction = sampleImage(slot, uv).rg * 2.0 - 1.0;
        t = t * direction.x + cross(n, t) * (tangent.w * direction.y);
        t *= rsqrt(max(dot(t, t), 1e-12));
    }
    // The world is left-handed, so counter-clockwise is this way round.
    return t * turn.x + cross(t, n) * turn.y;
}

// `readOpaqueSurface` with the base colour read.
Surface readRest<let detailed : bool>(Material material, Sections* sections, float3 base_color, float2 uv, float3 normal, float4 tangent, bool front_face)
{
    float4 emission = unpackHalfFloats(material.emission);
    float4 specular = unpackHalfFloats(material.specular_color);
    float4 values = unpackHalfFloats(material.surface);
    float4 detail = unpackHalfFloats(material.detail);
    ImageCache cache = { 0, float4(1.0) };
    Surface surface;
    surface.base_color = base_color;
    surface.metalness = readValue(material, values.x, metalness_image, metalness_channel, uv, cache);
    surface.roughness = readValue(material, values.z, roughness_image, roughness_channel, uv, cache);
    surface.emission = readColor(material, emission.rgb, emission_color_image, uv);
    surface.specular_color = specular.rgb;
    surface.specular_weight = specular.a;
    surface.ior = values.w;
    surface.diffuse_roughness = values.y;
    surface.anisotropy = detail.x;
    if (detailed && (material.bits & bit_uncommon_images) != 0)
        readUncommonImages(material, uv, cache, surface);

    float3 mesh_normal = normalize(normal);
    float3 n = mappedNormal(mesh_normal, tangent, imageSlot(material, normal_image), emission.a, uv);
    surface.normal = front_face ? n : -n;
    surface.tangent = float3(0.0);
    if (detailed && surface.anisotropy > 0.0)
        surface.tangent = turnedTangent(material, n, tangent, uv);
    surface.opacity = 1.0;
    noLayers(surface);
    noSubsurface(surface);
    if (detailed && (material.bits & bit_layers) != 0)
        readLayers(sections.layers, uv, mesh_normal, tangent, front_face, surface);
    // Seen from behind, what stands out goes in.
    if (relief_shadows_on && front_face)
        surface.relief = readRelief(sections.relief, uv, mesh_normal, tangent);
    return surface;
}

// The relief of a surface at `uv` from its horizons in `slots` (as
// `Sections.relief`), on a mesh facing `n`; none unless both images are there.
Relief readRelief(uint slots, float2 uv, float3 n, float4 tangent)
{
    uint even = slots & 0xffff;
    uint odd = slots >> 16;
    if (even == 0 || odd == 0)
        return noRelief();
    return reliefOf(sampleImage(even, uv), sampleImage(odd, uv), n, tangent);
}

// How much of a live light or a sun from along `direction` (unit length, toward it)
// gets past the relief of `surface`: 0 to 1.
float pastRelief(Surface surface, float3 direction)
{
    return relief_shadows_on ? reliefVisibility(surface.relief, direction) : 1.0;
}

// `n`, the mesh's unit normal, turned by the tangent-space normal image in
// `slot` (0 for none) at `uv`, its X and Y times `scale`.
float3 mappedNormal(float3 n, float4 tangent, uint slot, float scale, float2 uv)
{
    if (slot == 0)
        return n;
    float3 texel = sampleImage(slot, uv).rgb * 2.0 - 1.0;
    float3 t = normalize(tangent.xyz - n * dot(n, tangent.xyz));
    float3 b = cross(n, t) * tangent.w;
    return normalize(t * texel.x * scale + b * texel.y * scale + n * texel.z);
}

uint layerSlot(Layers layers, uint which)
{
    return (layers.images[which >> 1] >> ((which & 1) * 16)) & 0xffff;
}

float layerValue(Layers layers, float value, uint which, uint channel, float2 uv)
{
    uint slot = layerSlot(layers, which);
    return slot == 0 ? value : value * sampleImage(slot, uv)[(layers.bits >> channel) & 3];
}

float3 layerColor(Layers layers, float3 value, uint which, float2 uv)
{
    uint slot = layerSlot(layers, which);
    return slot == 0 ? value : value * sampleImage(slot, uv).rgb;
}

// Reads the coat, fuzz, and thin film into `surface`, whose normal and
// tangent are set; `mesh_normal` is the mesh's, before its normal image.
void readLayers(Layers layers, float2 uv, float3 mesh_normal, float4 tangent, bool front_face, inout Surface surface)
{
    surface.coat_weight = layerValue(layers, layers.coat.a, coat_weight_image, coat_weight_channel, uv);
    surface.coat_color = layerColor(layers, layers.coat.rgb, coat_color_image, uv);
    surface.coat_roughness = layerValue(layers, layers.coat_detail.x, coat_roughness_image, coat_roughness_channel, uv);
    surface.coat_anisotropy = layerValue(layers, layers.coat_detail.y, coat_anisotropy_image, coat_anisotropy_channel, uv);
    surface.coat_ior = layerValue(layers, layers.coat_detail.z, coat_ior_image, coat_ior_channel, uv);
    surface.coat_darkening = layerValue(layers, layers.coat_detail.w, coat_darkening_image, coat_darkening_channel, uv);
    float3 coat_n = mappedNormal(mesh_normal, tangent, layerSlot(layers, coat_normal_image), layers.coat_normal_scale, uv);
    surface.coat_normal = front_face ? coat_n : -coat_n;
    if (surface.coat_anisotropy > 0.0)
        surface.coat_tangent = turned(coat_n, tangent, layerSlot(layers, coat_tangent_image), layers.coat_turn, uv);
    surface.fuzz_weight = layerValue(layers, layers.fuzz.a, fuzz_weight_image, fuzz_weight_channel, uv);
    surface.fuzz_color = layerColor(layers, layers.fuzz.rgb, fuzz_color_image, uv);
    surface.fuzz_roughness = layerValue(layers, layers.film.x, fuzz_roughness_image, fuzz_roughness_channel, uv);
    surface.thin_film_weight = layerValue(layers, layers.film.y, film_weight_image, film_weight_channel, uv);
    surface.thin_film_thickness = layerValue(layers, layers.film.z, film_thickness_image, film_thickness_channel, uv);
    surface.thin_film_ior = layerValue(layers, layers.film.w, film_ior_image, film_ior_channel, uv);
}

void readUncommonImages(Material material, float2 uv, inout ImageCache cache, inout Surface surface)
{
    surface.base_color *= readValue(material, 1.0, base_weight_image, base_weight_channel, uv, cache);
    surface.diffuse_roughness = readValue(material, surface.diffuse_roughness, diffuse_roughness_image, diffuse_roughness_channel, uv, cache);
    surface.specular_weight = readValue(material, surface.specular_weight, specular_weight_image, specular_weight_channel, uv, cache);
    surface.ior = readValue(material, surface.ior, ior_image, ior_channel, uv, cache);
    surface.anisotropy = readValue(material, surface.anisotropy, anisotropy_image, anisotropy_channel, uv, cache);
    surface.emission *= readValue(material, 1.0, emission_luminance_image, emission_luminance_channel, uv, cache);
    surface.specular_color = readColor(material, surface.specular_color, specular_color_image, uv);
}

// The light of the scene's dynamic lights that `surface` at `world` sends
// toward the camera. `face` is its normal without a normal map.
float3 dynamicLight<let detailed : bool>(Scene* scene, Surface surface, Response response, float3 world, float3 v, float3 face)
{
    float3 view = mul(float4(world, 1.0), scene.view).xyz;
    ClusterRange range = scene.clusters[clusterOf(scene, view)];
    float3 sum = float3(0.0);
    for (uint i = 0; i < range.count; i++)
        sum += lightFrom<detailed>(scene, scene.lights[scene.light_indices[range.offset + i]], surface, response, world, v, face, scene.light_shadow_filter);
    return sum;
}

// The light of `light` that `surface` at `world` sends along `v`, with the
// same falloff and cone as baked lights. `face` is its normal without a
// normal map, and `filter` that of `lightVisibility`.
float3 lightFrom<let detailed : bool>(Scene* scene, Light light, Surface surface, Response response, float3 world, float3 v, float3 face, uint filter)
{
    float3 direction;
    float distance_sq;
    if (!reaches(light, world, direction, distance_sq))
        return float3(0.0);
    float cosine = dot(surface.normal, direction);
    if (cosine <= 0.0)
        return float3(0.0);
    float visibility = pastRelief(surface, direction);
    if (visibility <= 0.0)
        return float3(0.0);
    float3 received = visibility * overHorizon(light, dot(face, direction), distance_sq) * receivedLight(light, direction, distance_sq, cosine);
    if (all(received <= 0.0))
        return float3(0.0);
    return received * shadowOf(scene, light, world, face, direction, filter) * reflectLight<detailed>(surface, response, v, direction, cosine);
}

// How much of the ball that shines is over the horizon of a real face turned `cosine` from its middle.
// Without it what is bright and near lights every bump that just turns toward it, and none beside it.
float overHorizon(Light light, float cosine, float distance_sq)
{
    return light.radius > 0.0 ? saturate(cosine * sqrt(distance_sq) / light.radius) : 1.0;
}

// How much of `light`, the unit `direction` toward it, is not stopped before
// `world`, from its maps as `lightVisibility` or, if asked for, by a ray.
public float3 shadowOf(Scene* scene, Light light, float3 world, float3 face, float3 direction, uint filter)
{
    if (traces_reflections)
    {
        if (scene.has_traced != 0 && scene.traced.shades_lights != 0)
            return tracedShadow(scene.traced, light, world, face, direction);
    }
    if (light.shadow == 0)
        return float3(light.map_share);
    return float3(light.map_share * lightVisibility(&scene.light_shadows[light.shadow - 1], world, face, direction, filter, scene.moving_light_shadows != 0));
}

// Whether `world` is in the range of `light`, the unit `direction` toward it, and how far it is, squared.
public bool reaches(Light light, float3 world, out float3 direction, out float distance_sq)
{
    float3 to_light = light.position - world;
    distance_sq = dot(to_light, to_light);
    direction = to_light * rsqrt(max(distance_sq, 1e-8));
    return distance_sq < light.range * light.range;
}

// The light of `light`, over pi, on a surface it `reaches` turned `cosine` from it.
public float3 receivedLight(Light light, float3 direction, float distance_sq, float cosine)
{
    float ratio_sq = distance_sq / (light.range * light.range);
    float window = saturate(1.0 - ratio_sq * ratio_sq);
    float spot = saturate(dot(light.direction, -direction) * light.spot_scale + light.spot_offset);
    // The 1 cm floor keeps a surface touching the light finite.
    return light.color * (cosine * window * window * spot * spot / max(distance_sq, min_light_distance_sq));
}

// The real face of the drawn surface at `world`, on the side of `n`, as a
// normal map must not move where shadow maps are read.
float3 drawnFace(float3 world, float3 n)
{
    float3 face = cross(ddx(world), ddy(world));
    face *= rsqrt(max(dot(face, face), 1e-30));
    return dot(face, n) < 0.0 ? -face : face;
}

// The light of the suns casting shadows that `surface` at `world` sends along
// `v`. `face` is its normal without a normal map, and `filter` that of `sunVisibility`.
float3 sunLight<let detailed : bool>(Scene* scene, Surface surface, Response response, float3 world, float3 v, float3 face, uint filter)
{
    SkyLight* sky = scene.sky;
    float3 sum = float3(0.0);
    for (uint i = 0; i < sky.sun_count; i++)
    {
        SkySun sun = sky.suns[i];
        float3 direction = sun.direction.xyz;
        float cosine = dot(surface.normal, direction);
        if (sun.light.w == 0.0 || cosine <= 0.0 || all(sun.light.rgb <= 0.0))
            continue;
        float visibility = pastRelief(surface, direction);
        if (visibility <= 0.0)
            continue;
        SunShadow* shadow = &scene.sun_shadows[uint(sun.light.w) - 1];
        visibility *= sunVisibility(shadow, world, face, dot(face, direction), filter, scene.moving_shadows != 0);
        if (visibility > 0.0)
            sum += sun.light.rgb * (cosine * visibility / pi) * reflectLight<detailed>(surface, response, v, direction, cosine);
    }
    return sum;
}

// The final colour of `surface` at `world`, given the baked light reaching it
// (`diffuse_light`) and the baked light it mirrors toward the camera
// (`reflected_light`).
public float3 shade<let detailed : bool>(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 reflected_light)
{
    float unused;
    return shadeScattering<detailed>(scene, surface, world, diffuse_light, reflected_light, 1.0, unused);
}

// `shade` for ground that is round but drawn with flat triangles, `face` being its smooth normal.
public float3 shadeGround(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 reflected_light, float3 face)
{
    float unused;
    return shadeFacing<false>(scene, surface, world, diffuse_light, reflected_light, 1.0, face, unused);
}

// `shade` with the base's diffuse light scaled by `diffuse_share`, the rest
// of it passing through instead, as in glass. `through` is how much of the
// light from behind gets past the surface's own reflection and the metal.
public float3 shadeScattering<let detailed : bool>(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 reflected_light, float diffuse_share, out float through)
{
    return shadeFacing<detailed>(scene, surface, world, diffuse_light, reflected_light, diffuse_share, drawnFace(world, surface.normal), through);
}

float3 shadeFacing<let detailed : bool>(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 reflected_light, float diffuse_share, float3 face, out float through)
{
    float3 v = normalize(scene.camera.xyz - world);
    Response response = respond<detailed>(surface, v, scene.layer_tables);
    float3 resting = restingLight<detailed>(scene, surface, response, world, v, diffuse_light, reflected_light, diffuse_share, through);
    float3 live = dynamicLight<detailed>(scene, surface, response, world, v, face);
    if (sun_shadows_on)
        live += sunLight<detailed>(scene, surface, response, world, v, face, scene.sun_shadow_filter);
    return (resting + live) * scene.brightness;
}

// The baked light and emission of `shadeScattering`, which also scales the diffuse part of `response`.
float3 restingLight<let detailed : bool>(Scene* scene, Surface surface, inout Response response, float3 world, float3 v, float3 diffuse_light, float3 reflected_light, float diffuse_share, out float through)
{
    through = response.under;
    response.diffuse *= diffuse_share;
    response.diffuse_albedo *= diffuse_share;
    // Not where the coat is, as derivatives are undefined where neighbouring pixels have none.
    float3 face = detailed && traces_reflections ? drawnFace(world, surface.coat_normal) : float3(0.0);
    float3 baked = response.diffuse_albedo * diffuse_light + response.specular_albedo * reflected_light;
    float3 emission = surface.emission;
    if (detailed && response.layered)
    {
        float3 coat_light = surface.coat_weight > 0.0 ? coatReflectedLight(scene, surface, world, face, v, diffuse_light, reflected_light) : float3(0.0);
        baked = bakedUnderLayers(surface, response, baked, coat_light, diffuse_light);
        float3 layers_through = response.coat_through * (1.0 - response.fuzz_albedo);
        emission *= layers_through;
        through *= luminance(layers_through * coatPassage(surface.coat_color, surface.coat_weight, surface.coat_ior, response.coat_n_dot_v));
    }
    return emission + baked;
}

// The baked light the coat mirrors toward `v`: the reflection probes along
// its own normal and roughness, the base's `reflected_light` where none
// covers it, with moving things in front. `face` as in `mirroredLight`.
float3 coatReflectedLight(Scene* scene, Surface surface, float3 world, float3 face, float3 v, float3 diffuse_light, float3 reflected_light)
{
    float3 direction = reflect(-v, surface.coat_normal);
    return mirroredLight(scene, world, face, direction, surface.coat_roughness, surface.coat_normal, luminance(diffuse_light), reflected_light);
}

// `base`, the baked light the base sends toward the viewer, under the coat
// and fuzz: crossing the coat out is taken along the view, as light comes from all around.
float3 bakedUnderLayers(Surface surface, Response response, float3 base, float3 coat_light, float3 diffuse_light)
{
    float3 out_of_coat = coatPassage(surface.coat_color, surface.coat_weight, surface.coat_ior, response.coat_n_dot_v);
    float3 coated = base * response.coat_through * out_of_coat + response.coat_albedo * coat_light;
    return (1.0 - response.fuzz_albedo) * coated + response.fuzz_albedo * surface.fuzz_color * diffuse_light;
}

// The direction a surface mirrors the view into.
float3 reflectionOf(Scene* scene, Surface surface, float3 world)
{
    return reflect(normalize(world - scene.camera.xyz), surface.normal);
}

static const float min_light_distance_sq = 1e-4;

// How much brighter than its probe's capture a reflection may be made by the
// surface's own light; more would make noise in a capture glare.
static const float probe_light_ratio_max = 2.0;

// Must match `luminance` in src/renderer/vulkan/ReflectionProbeList.zig.
public float luminance(float3 rgb)
{
    return dot(rgb, float3(0.2126, 0.7152, 0.0722));
}

// The probe's light on a surface facing `n`, weighted as `ambientLight`.
float probeAmbient(Scene* scene, ReflectionProbe* probe, float3 n)
{
    float3 weights = n * n;
    uint3 faces = select(n >= 0.0, uint3(0, 2, 4), uint3(1, 3, 5));
    float3 own = float3(probe.ambient[faces.x], probe.ambient[faces.y], probe.ambient[faces.z]);
    if (scene.has_sky != 0)
    {
        for (uint axis = 0; axis < 3; axis++)
        {
            float4 seen = probe.sky[faces[axis]];
            own[axis] = own[axis] * bakedKept(scene.sky, probe.lamps[faces[axis]]) + seen.w * luminance(skyRadiance(scene.sky, seen.xyz)) * scene.sky.share;
        }
    }
    return dot(weights, own);
}

// Where the ray from `world` along `r` leaves the probe's box, as a direction
// from the probe, so the reflection lands on the room's walls (box projection).
float3 boxProjected(ReflectionProbe* probe, float3 world, float3 r)
{
    float3 safe_r = select(abs(r) < 1e-6, 1e-6, r);
    float3 to_max = (probe.box_max - world) / safe_r;
    float3 to_min = (probe.box_min - world) / safe_r;
    float3 exits = max(to_max, to_min);
    float t = min(min(exits.x, exits.y), exits.z);
    return world + r * t - probe.position;
}

// How far outside a probe's box what hangs on its walls may be, in metres.
static const float probe_wall_slack = 0.1;

// 0 outside the probe's box, rising to 1 its blend distance inside. A surface
// facing `normal` may be right at the box's side behind it, as a mirror is on
// its room's wall: what it shows is all in the box.
float probeWeight(ReflectionProbe* probe, float3 world, float3 normal)
{
    float3 above_min = world - probe.box_min;
    float3 below_max = probe.box_max - world;
    if (any(min(above_min, below_max) < -probe_wall_slack))
        return 0.0;
    float reach = probe.blend_distance + probe_wall_slack;
    float3 inside = min(above_min + max(normal, 0.0) * reach, below_max + max(-normal, 0.0) * reach);
    float depth = min(min(inside.x, inside.y), inside.z);
    if (depth <= 0.0)
        return 0.0;
    return probe.blend_distance > 0.0 ? saturate(depth / probe.blend_distance) : 1.0;
}

// The light `surface` at `world` mirrors: the reflection probes it is in,
// smallest box first, each scaled by the surface's own light (`diffuse_light`)
// over its probe's, and `fallback` for what no probe covers, with moving
// things in front.
public float3 reflectedLight(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 fallback)
{
    float3 face = traces_reflections ? drawnFace(world, surface.normal) : float3(0.0);
    return mirroredLight(scene, world, face, reflectionOf(scene, surface, world), surface.roughness, surface.normal, luminance(diffuse_light), fallback);
}

// The light the reflection probes hold coming toward `world` from along
// `direction`, as blurred as `roughness` makes it, scaled by `own` light over
// the probe's toward `normal`; `fallback` for what no probe covers. A
// negative `own` takes the probes' light as it is.
public float3 probeLight(Scene* scene, float3 world, float3 direction, float roughness, float3 normal, float own, float3 fallback)
{
    float3 r = direction;
    float3 sum = float3(0.0);
    float remaining = 1.0;
    for (uint i = 0; i < scene.reflection_probe_count && remaining > 1e-3; i++)
    {
        // Read in place: a copy of each probe made this several times slower.
        ReflectionProbe* probe = &scene.reflection_probes[i];
        float weight = probeWeight(probe, world, normal) * remaining;
        if (weight <= 0.0)
            continue;
        float level = roughness * probe.last_level;
        float3 mirrored = cubes[NonUniformResourceIndex(probe.cube)].SampleLevel(clamp_sampler, boxProjected(probe, world, r), level).rgb;
        float ratio = own < 0.0 ? 1.0 : min(own / max(probeAmbient(scene, probe, normal), 1e-4), probe_light_ratio_max);
        sum += weight * ratio * mirrored;
        remaining -= weight;
    }
    return sum + remaining * fallback;
}

// The ambient cube's light on a surface facing `n` (unit length): each
// face weighted by the squared normal component pointing at it.
float3 ambientLight(DrawData* data, Scene* scene, float3 n)
{
    float3 weights = n * n;
    uint3 faces = select(n >= 0.0, uint3(0, 2, 4), uint3(1, 3, 5));
    return weights.x * ambientFace(data, scene, faces.x) + weights.y * ambientFace(data, scene, faces.y) + weights.z * ambientFace(data, scene, faces.z);
}

// Face `face` of the ambient cube, its answer to the sky included.
float3 ambientFace(DrawData* data, Scene* scene, uint face)
{
    return bakedUnderSky(scene, data.ambient[face].rgb, data.ambient[face].rgb * data.sky_direction[face].w) + skyResponse(scene, data.sky_color[face].rgb, data.sky_direction[face].xyz);
}

float3 bakedModelLight(DrawData* data, Scene* scene, float3 n)
{
    return data.has_ambient != 0 ? ambientLight(data, scene, n) : sceneLight(scene, n);
}

// The final colour of a model's `surface` at `world`. Outside reflection
// probes, the ambient cube stands in for what it mirrors, blending toward
// the diffuse light as it gets rougher.
public float3 shadeModel<let detailed : bool>(DrawData* data, Scene* scene, Surface surface, float3 world)
{
    float3 diffuse;
    float3 reflected;
    modelLight(data, scene, surface, world, diffuse, reflected);
    return shade<detailed>(scene, surface, world, diffuse, reflected);
}

// The baked light reaching a model's `surface` at `world`, and what it mirrors.
public void modelLight(DrawData* data, Scene* scene, Surface surface, float3 world, out float3 diffuse, out float3 reflected)
{
    diffuse = bakedModelLight(data, scene, surface.normal);
    float3 mirrored = bakedModelLight(data, scene, reflectionOf(scene, surface, world));
    reflected = reflectedLight(scene, surface, world, diffuse, lerp(mirrored, diffuse, surface.roughness));
}

public bool hasGrid(Material material)
{
    return (material.bits & bit_grid) != 0;
}

// How much darker the 1 m grid lines are on materials with it.
public static const float grid_strength = 0.18;

// 1 where a 1 m grid line crosses the surface, antialiased to about a pixel.
public float gridLine(float3 world, float3 normal)
{
    float2 uv = gridPlane(world, normal);
    return gridLineAt(uv, fwidth(uv));
}

// Where on the grid of the plane it faces most `world` is.
float2 gridPlane(float3 world, float3 normal)
{
    float3 a = abs(normal);
    return a.y >= a.x && a.y >= a.z ? world.xz : (a.x >= a.z ? world.zy : world.xy);
}

float gridLineAt(float2 uv, float2 width)
{
    float2 distance = abs(frac(uv - 0.5) - 0.5) / max(width, 1e-5);
    return 1.0 - saturate(min(distance.x, distance.y));
}

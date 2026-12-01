// What the 3D scene's shaders share: the vertex, scene, and material layouts,
// the bindless textures, colour decoding, shading (Lambert diffuse and GGX
// specular), clustered dynamic lights, and the fixed sun and sky light for
// whatever has no baked light (maps converted without lighting, and models
// on them).
//
// Matrices compile row-major (zslang's default), matching `Mat4`'s memory
// order, and points are row vectors: `mul(p, M)` is `Mat4.transformPoint`.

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

// Must match `MeshPass.DrawData` in src/renderer/vulkan/MeshPass.zig.
public struct DrawData
{
    public float4x4 model;
    // An ambient cube: +X, -X, +Y, -Y, +Z, -Z, rgb used.
    public float4 ambient[6];
    // 0 lights the mesh with the fixed sun and sky instead.
    public uint has_ambient;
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
};

// Must match `DynamicLights.ClusterRange`.
public struct ClusterRange
{
    public uint offset;
    public uint count;
};

// Must match `Scene` in src/renderer/vulkan/SceneConstants.zig.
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
};

// Must match `MaterialConstants` in src/renderer/vulkan/MaterialConstants.zig.
public struct Material
{
    public float4 color;
    public float3 emissive;
    public float normal_scale;
    public float metallic;
    public float roughness;
    public float alpha_cutoff;
    // Slots in `textures`; 0 is white, and for `normal_texture` means flat.
    public uint texture;
    public uint normal_texture;
    public uint metallic_roughness_texture;
    public uint emissive_texture;
    // 1 draws the grid.
    public uint grid;
};

// Bindings must match src/renderer/vulkan/Textures.zig.
[[vk::binding(0, 0)]]
public Texture2D textures[];
[[vk::binding(1, 0)]]
public SamplerState clamp_sampler;
[[vk::binding(2, 0)]]
public SamplerState repeat_sampler;

// Must match `DynamicLights.tiles_x`, `tiles_y`, and `slices`.
static const uint tiles_x = 16;
static const uint tiles_y = 9;
static const uint slices = 24;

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

// The light reaching a surface facing `n` (unit length).
public float3 sceneLight(float3 n)
{
    float3 ambient = lerp(ground_ambient, sky_ambient, n.y * 0.5 + 0.5);
    return ambient + sun_color * saturate(dot(n, sun_direction));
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

// What a material makes of one point of a surface.
public struct Surface
{
    public float3 albedo;
    public float metallic;
    public float3 normal;
    public float roughness;
    public float3 emissive;
};

// A mirror-smooth GGX lobe is an infinitely small highlight on a point light.
static const float roughness_min = 0.045;
// What a non-metal reflects head-on.
static const float dielectric_reflectance = 0.04;

float4 baseColor(Material material, float2 uv, float4 vertex_color)
{
    return textures[NonUniformResourceIndex(material.texture)].Sample(repeat_sampler, uv) * material.color * vertex_color;
}

// Like `readOpaqueSurface`, discarding what the alpha cutoff masks out.
public Surface readSurface(Material material, float2 uv, float4 vertex_color, float3 normal, float4 tangent, bool front_face)
{
    if (baseColor(material, uv, vertex_color).a < material.alpha_cutoff)
        discard;
    return readOpaqueSurface(material, uv, vertex_color, normal, tangent, front_face);
}

// What a pass into a `Frame.Format.mask` target writes: 1 wherever the surface is.
public float4 maskSurface(Material material, float2 uv, float4 vertex_color)
{
    if (baseColor(material, uv, vertex_color).a < material.alpha_cutoff)
        discard;
    return float4(1.0);
}

// Reads `material` at `uv`. `normal` and `tangent` are the interpolated
// ones, in world space, and `vertex_color` the linear vertex colour. A shader
// that can reach `discard` loses early depth rejection, so surfaces with no
// alpha cutoff are drawn through this.
public Surface readOpaqueSurface(Material material, float2 uv, float4 vertex_color, float3 normal, float4 tangent, bool front_face)
{
    float4 base = baseColor(material, uv, vertex_color);
    float3 n = normalize(normal);
    if (material.normal_texture != 0)
    {
        float3 texel = textures[NonUniformResourceIndex(material.normal_texture)].Sample(repeat_sampler, uv).rgb * 2.0 - 1.0;
        float3 t = normalize(tangent.xyz - n * dot(n, tangent.xyz));
        float3 b = cross(n, t) * tangent.w;
        n = normalize(t * texel.x * material.normal_scale + b * texel.y * material.normal_scale + n * texel.z);
    }
    // Slot 0 is white, and most surfaces have neither map, so skip reading it per pixel.
    float4 metal_rough = float4(1.0);
    if (material.metallic_roughness_texture != 0)
        metal_rough = textures[NonUniformResourceIndex(material.metallic_roughness_texture)].Sample(repeat_sampler, uv);
    float3 emissive = float3(1.0);
    if (material.emissive_texture != 0)
        emissive = textures[NonUniformResourceIndex(material.emissive_texture)].Sample(repeat_sampler, uv).rgb;
    Surface surface;
    surface.albedo = base.rgb;
    surface.metallic = material.metallic * metal_rough.b;
    surface.normal = front_face ? n : -n;
    surface.roughness = max(material.roughness * metal_rough.g, roughness_min);
    surface.emissive = material.emissive * emissive;
    return surface;
}

// GGX specular for light from `l`, viewed from `v`, both unit length, with
// `n_dot_l` over 0. Schlick Fresnel, and Smith visibility as Karis's fit.
float3 specularBrdf(Surface surface, float3 f0, float3 v, float3 l, float n_dot_l)
{
    float3 h = normalize(v + l);
    float n_dot_h = saturate(dot(surface.normal, h));
    float n_dot_v = max(dot(surface.normal, v), 1e-4);
    float a = surface.roughness * surface.roughness;
    float a_sq = a * a;
    float d = n_dot_h * n_dot_h * (a_sq - 1.0) + 1.0;
    float distribution = a_sq / (pi * d * d);
    float k = (surface.roughness + 1.0) * (surface.roughness + 1.0) / 8.0;
    float visibility = 0.25 / ((n_dot_l * (1.0 - k) + k) * (n_dot_v * (1.0 - k) + k));
    float3 fresnel = f0 + (1.0 - f0) * pow(1.0 - saturate(dot(v, h)), 5.0);
    return fresnel * distribution * visibility;
}

// How much of its surroundings a surface reflects toward the camera, the
// pre-integrated environment BRDF as Karis's fit for it.
float3 environmentBrdf(float3 f0, float roughness, float n_dot_v)
{
    float4 r = roughness * float4(-1.0, -0.0275, -0.572, 0.022) + float4(1.0, 0.0425, 1.04, -0.04);
    float scale = min(r.x * r.x, pow(2.0, -9.28 * n_dot_v)) * r.x + r.y;
    float2 terms = float2(-1.04, 1.04) * scale + r.zw;
    return f0 * terms.x + terms.y;
}

// The light the scene's dynamic lights send from `surface` at `world` toward
// the camera, with the same falloff and cone as baked lights.
float3 dynamicLight(Scene* scene, Surface surface, float3 world, float3 v, float3 diffuse_color, float3 f0)
{
    float3 view = mul(float4(world, 1.0), scene.view).xyz;
    ClusterRange range = scene.clusters[clusterOf(scene, view)];
    float3 sum = float3(0.0);
    for (uint i = 0; i < range.count; i++)
    {
        Light light = scene.lights[scene.light_indices[range.offset + i]];
        float3 to_light = light.position - world;
        float distance_sq = dot(to_light, to_light);
        float range_sq = light.range * light.range;
        if (distance_sq >= range_sq)
            continue;
        float3 direction = to_light * rsqrt(max(distance_sq, 1e-8));
        float cosine = dot(surface.normal, direction);
        if (cosine <= 0.0)
            continue;
        float ratio_sq = distance_sq / range_sq;
        float window = saturate(1.0 - ratio_sq * ratio_sq);
        float spot = saturate(dot(light.direction, -direction) * light.spot_scale + light.spot_offset);
        // The 1 cm floor keeps a surface touching the light finite.
        float3 received = light.color * (cosine * window * window * spot * spot / max(distance_sq, min_light_distance_sq));
        // `light.color` is over pi already, which only the diffuse term wants.
        sum += received * (diffuse_color + pi * specularBrdf(surface, f0, v, direction, cosine));
    }
    return sum;
}

// The final colour of `surface` at `world`, given the baked light reaching it
// (`diffuse_light`) and the baked light it mirrors toward the camera
// (`reflected_light`).
public float3 shade(Scene* scene, Surface surface, float3 world, float3 diffuse_light, float3 reflected_light)
{
    float3 v = normalize(scene.camera.xyz - world);
    float3 f0 = lerp(float3(dielectric_reflectance), surface.albedo, surface.metallic);
    float3 diffuse_color = surface.albedo * (1.0 - surface.metallic);
    float n_dot_v = saturate(dot(surface.normal, v));
    float3 baked = diffuse_color * diffuse_light + reflected_light * environmentBrdf(f0, surface.roughness, n_dot_v);
    return (surface.emissive + baked + dynamicLight(scene, surface, world, v, diffuse_color, f0)) * scene.brightness;
}

// The direction a surface mirrors the view into.
float3 reflectionOf(Scene* scene, Surface surface, float3 world)
{
    return reflect(normalize(world - scene.camera.xyz), surface.normal);
}

static const float min_light_distance_sq = 1e-4;
static const float pi = 3.14159265;

// The ambient cube's light on a surface facing `n` (unit length): each
// face weighted by the squared normal component pointing at it.
float3 ambientLight(DrawData* data, float3 n)
{
    float3 weights = n * n;
    uint3 faces = select(n >= 0.0, uint3(0, 2, 4), uint3(1, 3, 5));
    return weights.x * data.ambient[faces.x].rgb + weights.y * data.ambient[faces.y].rgb + weights.z * data.ambient[faces.z].rgb;
}

float3 bakedModelLight(DrawData* data, float3 n)
{
    return data.has_ambient != 0 ? ambientLight(data, n) : sceneLight(n);
}

// The final colour of a model's `surface` at `world`. It has no sharp
// reflections: the ambient cube stands in for what it mirrors, blending
// toward the diffuse light as it gets rougher.
public float3 shadeModel(DrawData* data, Scene* scene, Surface surface, float3 world)
{
    float3 diffuse = bakedModelLight(data, surface.normal);
    float3 mirrored = bakedModelLight(data, reflectionOf(scene, surface, world));
    return shade(scene, surface, world, diffuse, lerp(mirrored, diffuse, surface.roughness));
}

// 1 where a 1 m grid line crosses the surface, antialiased to about a pixel.
public float gridLine(float3 world, float3 normal)
{
    float3 a = abs(normal);
    float2 uv = a.y >= a.x && a.y >= a.z ? world.xz : (a.x >= a.z ? world.zy : world.xy);
    float2 distance = abs(frac(uv - 0.5) - 0.5) / max(fwidth(uv), 1e-5);
    return 1.0 - saturate(min(distance.x, distance.y));
}

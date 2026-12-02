// One face of one blurred level of a reflection probe: the surroundings in a
// cubemap (with its smaller levels filled) as a GGX surface of the given
// roughness mirrors them, looking straight at it (Karis, "Real Shading in
// Unreal Engine 4"). Reads at a coarser level where a sample covers more of
// the sphere, so few samples give no noise (Colbert and Krivanek, GPU Gems 3,
// ch. 20, "GPU-Based Importance Sampling").

import ousia_fullscreen;

// Must match `FilterParams` in src/renderer/ReflectionCapture.zig.
struct Params
{
    // The cube-array slot of the surroundings.
    uint source;
    // `Texture.Face`, which face of the result this is.
    uint face;
    // Perceptual, 0 to 1.
    float roughness;
    // Pixels along a face of the surroundings at level 0.
    float source_size;
    uint sample_count;
};

static const float pi = 3.14159265358979;

// The direction through `uv` (0 to 1 from the top left) of `face`, as Vulkan
// lays out cube faces.
float3 faceDirection(uint face, float2 uv)
{
    float a = uv.x * 2.0 - 1.0;
    float b = uv.y * 2.0 - 1.0;
    switch (face)
    {
    case 0: return float3(1.0, -b, -a);
    case 1: return float3(-1.0, -b, a);
    case 2: return float3(a, 1.0, b);
    case 3: return float3(a, -1.0, -b);
    case 4: return float3(a, -b, 1.0);
    default: return float3(-a, -b, -1.0);
    }
}

// The `i`th of `count` points spread evenly over the unit square.
float2 hammersley(uint i, uint count)
{
    return float2((float(i) + 0.5) / float(count), float(reversebits(i)) * 2.3283064365386963e-10);
}

// A half vector around +Z drawn with GGX's distribution of `alpha`.
float3 ggxHalfVector(float2 xi, float alpha)
{
    float phi = 2.0 * pi * xi.x;
    float cos_theta = sqrt((1.0 - xi.y) / (1.0 + (alpha * alpha - 1.0) * xi.y));
    float sin_theta = sqrt(1.0 - cos_theta * cos_theta);
    return float3(sin_theta * cos(phi), sin_theta * sin(phi), cos_theta);
}

float ggxDistribution(float n_dot_h, float alpha)
{
    float a2 = alpha * alpha;
    float d = n_dot_h * n_dot_h * (a2 - 1.0) + 1.0;
    return a2 / (pi * d * d);
}

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    float3 n = normalize(faceDirection(params.face, input.uv));
    float alpha = max(params.roughness * params.roughness, 1e-3);
    float3 up = abs(n.y) < 0.999 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
    float3 tangent_x = normalize(cross(up, n));
    float3 tangent_y = cross(n, tangent_x);
    float texel_solid_angle = 4.0 * pi / (6.0 * params.source_size * params.source_size);

    float3 sum = float3(0.0);
    float weight = 0.0;
    for (uint i = 0; i < params.sample_count; i++)
    {
        float3 h_local = ggxHalfVector(hammersley(i, params.sample_count), alpha);
        float3 h = tangent_x * h_local.x + tangent_y * h_local.y + n * h_local.z;
        float3 l = 2.0 * dot(n, h) * h - n;
        float n_dot_l = dot(n, l);
        if (n_dot_l <= 0.0)
            continue;
        // With the view along the normal, the pdf of `l` is D / 4.
        float pdf = ggxDistribution(h_local.z, alpha) / 4.0;
        float sample_solid_angle = 1.0 / (float(params.sample_count) * pdf + 1e-6);
        float level = max(0.5 * log2(sample_solid_angle / texel_solid_angle) + 1.0, 0.0);
        float3 color = readCube(params.source, l, level).rgb;
        sum += clamp(color, 0.0, half_float_max) * n_dot_l;
        weight += n_dot_l;
    }
    return float4(sum / max(weight, 1e-6), 1.0);
}

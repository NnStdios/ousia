// OpenPBR v1.1's base, specular, and metal as Cycles draws them: EON diffuse,
// GGX with height-correlated Smith masking, F82-tint metal, light lost
// between microfacets added back, and diffuse light lowered by what the
// specular over it reflects. `detailed` functions do all of it; the others
// leave out what few materials use, which then costs them nothing:
// anisotropy, diffuse roughness, and tinted specular.

// What a material makes of one point of a surface.
public struct Surface
{
    // Colour times weight.
    public float3 base_color;
    public float metalness;
    public float3 specular_color;
    public float specular_weight;
    public float diffuse_roughness;
    public float roughness;
    public float ior;
    // 0 reads no tangent; this and diffuse roughness only if `detailed`.
    public float anisotropy;
    // Unit length, along the surface; read only with anisotropy.
    public float3 tangent;
    public float3 normal;
    public float3 emission;
    // Compared with the material's alpha cutoff.
    public float opacity;
};

// How a `Surface` answers light toward one viewer, worked out once for all lights.
public struct Response
{
    // Diffuse colour, after the specular over it.
    public float3 diffuse;
    // How much of even light all around comes back, diffuse and specular.
    public float3 diffuse_albedo;
    public float3 specular_albedo;
    // Both lobes' Fresnel as one: facing + grazing (1 - v.h)^5 - edge v.h (1 - v.h)^6.
    float3 facing;
    float3 grazing;
    float3 edge;
    // Along the tangent, and across it.
    float2 alpha;
    float n_dot_v;
    // The part of Smith masking only the viewer decides.
    float mask_v;
    // What of light from under the surface gets past its specular and metal.
    public float under;
};

static const float pi = 3.14159265;
// A mirror-smooth GGX lobe is an infinitely small highlight on a point light.
static const float roughness_min = 0.045;
// The fitted formulas below are for facing above this.
static const float n_dot_v_min = 0.01;

float square(float x)
{
    return x * x;
}

// The fraction of even light a GGX surface reflects in one bounce, as
// x: all of it, y: what Schlick's (1 - v.h)^5 weighs, z: what v.h (1 - v.h)^6
// weighs. Fitted to the integrals; off by 0.006, 0.002, and 0.001 on average.
float3 directionalAlbedo(float n_dot_v, float alpha)
{
    float x = n_dot_v;
    float y = alpha;
    float3 numerator = float3(0.90773, 0.95424, 0.0081595)
        + y * (float3(96.358, 7.3539, 1.7244) + y * float3(-89.606, -3.8524, -1.0369))
        + x * (float3(-11.525, -2.2176, 0.28255) + y * (float3(23.004, -16.171, -5.2616) + y * float3(232.44, 7.989, 3.4406))
            + x * (float3(313.28, 1.262, -0.37216) + y * (float3(-133.61, 9.0164, 3.9817) + y * float3(-169.47, -4.3315, -2.7975))));
    float3 denominator = float3(1.0)
        + y * (float3(98.27, 23.909, 30.91) + y * float3(-91.723, 97.051, 96.229))
        + x * (float3(-13.441, 0.67362, -6.8206) + y * (float3(156.02, -100.93, -107.82) + y * float3(152.67, 577.25, 218.34))
            + x * (float3(315.2, 14.789, 32.488) + y * (float3(-311.56, 189.38, 115.78) + y * float3(541.96, -795.29, -282.34))));
    return saturate(numerator / denominator);
}

// `directionalAlbedo`'s x over every view, fitted.
float averageAlbedo(float roughness)
{
    return saturate(0.99956 + roughness * (-0.0086173 + roughness * (0.31136 + roughness * (-2.1709 + roughness * 1.279))));
}

// What to scale a lobe by for the light that bounces between microfacets,
// as Turquin and Cycles do. `fresnel` is the lobe's average.
float3 bounceScale(float3 fresnel, float single, float average)
{
    float missing = (1.0 - single) / max(single, 1e-3);
    return 1.0 + fresnel * average / (1.0 - fresnel * (1.0 - average)) * missing;
}

static const float eon_a = 0.5 - 2.0 / (3.0 * pi);
static const float eon_b = 2.0 / 3.0 - 28.0 / (15.0 * pi);

// The fraction of even light rough diffuse reflects in one bounce, for white.
float eonAlbedo(float mu, float roughness)
{
    float m = 1.0 - mu;
    float g = m * (0.0571085289 + m * (0.491881867 + m * (-0.332181442 + m * 0.0714429953)));
    return (1.0 + roughness * g) / (1.0 + eon_a * roughness);
}

// The colour of light that bounced between rough diffuse's facets.
float3 eonBounced(float3 color, float roughness, out float average)
{
    average = (1.0 + eon_b * roughness) / (1.0 + eon_a * roughness);
    return color * color * average / (1.0 - color * (1.0 - average));
}

public Response respond<let detailed : bool>(Surface surface, float3 v)
{
    Response response;
    float n_dot_v = max(dot(surface.normal, v), n_dot_v_min);
    float alpha = square(max(surface.roughness, roughness_min));
    response.n_dot_v = n_dot_v;
    response.alpha = float2(alpha);
    if (detailed && surface.anisotropy > 0.0)
    {
        float across = 1.0 - surface.anisotropy;
        float along = alpha * sqrt(2.0 / (1.0 + across * across));
        response.alpha = max(float2(along, along * across), square(roughness_min));
        alpha = sqrt(response.alpha.x * response.alpha.y);
    }
    response.mask_v = sqrt(n_dot_v * n_dot_v * (1.0 - alpha * alpha) + alpha * alpha);
    float3 single = directionalAlbedo(n_dot_v, alpha);
    float average = averageAlbedo(sqrt(alpha));

    float epsilon = (surface.ior - 1.0) / (surface.ior + 1.0);
    float f0 = min(surface.specular_weight * epsilon * epsilon, 1.0);
    // Schlick's grazing 1 is wrong for an index near 1, which reflects nothing.
    float f90 = saturate(50.0 * f0);
    float dielectric_bounces = bounceScale(float3(lerp(f0, f90, 1.0 / 21.0)), single.x, average).x;
    float dielectric = saturate((f0 * (single.x - single.y) + f90 * single.y) * dielectric_bounces);
    float3 tint = detailed ? surface.specular_color : float3(1.0);
    float3 dielectric_scale = tint * ((1.0 - surface.metalness) * dielectric_bounces);

    float3 metal_f0 = surface.base_color;
    // How far F82-tint is below Schlick at 82 degrees, over v.h (1 - v.h)^6 there.
    float3 edge = float3(0.0);
    if (detailed)
        edge = 17.6513846 * (metal_f0 + (1.0 - metal_f0) * 0.46266436) * (1.0 - surface.specular_color);
    float3 metal_average = saturate(metal_f0 + (1.0 - metal_f0) / 21.0 - edge / 126.0);
    float3 metal_scale = (surface.metalness * surface.specular_weight) * bounceScale(metal_average, single.x, average);
    float3 metal = saturate(metal_f0 * (single.x - single.y) + single.y - edge * single.z) * metal_scale;

    response.facing = dielectric_scale * f0 + metal_scale * metal_f0;
    response.grazing = dielectric_scale * (f90 - f0) + metal_scale * (1.0 - metal_f0);
    response.edge = metal_scale * edge;
    response.specular_albedo = dielectric * (1.0 - surface.metalness) * tint + metal;
    response.under = (1.0 - surface.metalness) * (1.0 - dielectric);
    response.diffuse = surface.base_color * response.under;
    response.diffuse_albedo = response.diffuse;
    if (detailed && surface.diffuse_roughness > 0.0)
    {
        float unused;
        float seen = eonAlbedo(n_dot_v, surface.diffuse_roughness);
        response.diffuse_albedo = response.under * (surface.base_color * seen + eonBounced(surface.base_color, surface.diffuse_roughness, unused) * (1.0 - seen));
    }
    return response;
}

// Rough diffuse toward `v` of light from `l`, times pi.
float3 roughDiffuse(Surface surface, Response response, float3 v, float3 l, float n_dot_l)
{
    float roughness = surface.diffuse_roughness;
    float s = dot(l, v) - n_dot_l * response.n_dot_v;
    float s_over_t = s > 0.0 ? s / max(n_dot_l, response.n_dot_v) : s;
    float average;
    float3 bounced = eonBounced(surface.base_color, roughness, average);
    float3 single = surface.base_color * (1.0 + roughness * s_over_t) / (1.0 + eon_a * roughness);
    float missing_l = max(1.0 - eonAlbedo(n_dot_l, roughness), 1e-7);
    float missing_v = max(1.0 - eonAlbedo(response.n_dot_v, roughness), 1e-7);
    float3 multiple = bounced * (missing_l * missing_v / max(1.0 - average, 1e-7));
    // `diffuse` over the colour it was scaled from, without dividing by black.
    float3 under = response.diffuse / max(surface.base_color, 1e-6);
    return under * (single + multiple);
}

// GGX's distribution times masking and shadowing, over 4 (n.l) (n.v).
float microfacets<let detailed : bool>(Surface surface, Response response, float3 v, float3 l, float3 h, float n_dot_l)
{
    float n_dot_h = saturate(dot(surface.normal, h));
    float n_dot_v = response.n_dot_v;
    if (detailed && surface.anisotropy > 0.0)
    {
        float3 t = surface.tangent;
        float3 b = cross(surface.normal, t);
        float2 alpha = response.alpha;
        float3 scaled = float3(dot(t, h) / alpha.x, dot(b, h) / alpha.y, n_dot_h);
        float d = 1.0 / (pi * alpha.x * alpha.y * square(dot(scaled, scaled)));
        float mask_v = n_dot_l * length(float3(alpha.x * dot(t, v), alpha.y * dot(b, v), n_dot_v));
        float mask_l = n_dot_v * length(float3(alpha.x * dot(t, l), alpha.y * dot(b, l), n_dot_l));
        return d * 0.5 / (mask_v + mask_l);
    }
    float a_sq = response.alpha.x * response.alpha.x;
    float d = n_dot_h * n_dot_h * (a_sq - 1.0) + 1.0;
    float mask_v = n_dot_l * response.mask_v;
    float mask_l = n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a_sq) + a_sq);
    return a_sq * 0.5 / (pi * d * d * (mask_v + mask_l));
}

// The light `surface` sends toward `v` of light from `l`, both unit length,
// `n_dot_l` over 0, per light received over pi.
public float3 reflectLight<let detailed : bool>(Surface surface, Response response, float3 v, float3 l, float n_dot_l)
{
    float3 h = normalize(v + l);
    float v_dot_h = saturate(dot(v, h));
    float m = 1.0 - v_dot_h;
    float m5 = square(m * m) * m;
    float3 fresnel = response.facing + m5 * response.grazing;
    if (detailed)
        fresnel = max(fresnel - response.edge * (m5 * m * v_dot_h), 0.0);
    float3 diffuse = response.diffuse;
    if (detailed && surface.diffuse_roughness > 0.0)
        diffuse = roughDiffuse(surface, response, v, l, n_dot_l);
    return diffuse + pi * fresnel * microfacets<detailed>(surface, response, v, l, h, n_dot_l);
}

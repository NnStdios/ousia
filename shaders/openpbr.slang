// OpenPBR v1.1's base, specular, and metal: EON diffuse, GGX with
// height-correlated Smith masking, F82-tint metal, light lost between
// microfacets added back, and diffuse light lowered by what the specular over
// it reflects; and over them the coat, fuzz, and thin film of
// `openpbr_layers`. `detailed` functions do all of it; the others leave out
// what few materials use, which then costs them nothing: anisotropy, diffuse
// roughness, tinted specular, and the layers.

__exported import openpbr_layers;
__exported import relief;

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

    // The layers, drawn only if `detailed` and their weights are above 0; see `noLayers`.
    public float coat_weight;
    // What light crossing the coat straight in and out again keeps.
    public float3 coat_color;
    public float coat_roughness;
    public float coat_anisotropy;
    public float coat_ior;
    // 0 to 1: how much light caught inside the coat darkens the base.
    public float coat_darkening;
    // Unit length, world space; read only with a coat.
    public float3 coat_normal;
    // Unit length, along the surface; read only with coat anisotropy.
    public float3 coat_tangent;
    public float fuzz_weight;
    public float3 fuzz_color;
    public float fuzz_roughness;
    public float thin_film_weight;
    // Micrometres.
    public float thin_film_thickness;
    public float thin_film_ior;

    // How much of the base scatters light inside instead of reflecting it
    // diffusely. Drawn only by subsurface shaders; see `splitLight` and `noSubsurface`.
    public float subsurface_weight;
    // As the inside is seen.
    public float3 subsurface_color;
    // How far light goes between two scatterings, per colour, m.
    public float3 subsurface_radius;
    // -1 (back toward the light) to 1 (on along its way).
    public float subsurface_anisotropy;

    // Its own relief, shading it from live lights. Drawn only with materials
    // that have horizon images; see `noLayers`.
    public Relief relief;
};

// Sets `surface`'s layers to OpenPBR's defaults, all of weight 0, over no relief.
public void noLayers(inout Surface surface)
{
    surface.coat_weight = 0.0;
    surface.coat_color = float3(1.0);
    surface.coat_roughness = 0.0;
    surface.coat_anisotropy = 0.0;
    surface.coat_ior = 1.6;
    surface.coat_darkening = 1.0;
    surface.coat_normal = surface.normal;
    surface.coat_tangent = surface.tangent;
    surface.fuzz_weight = 0.0;
    surface.fuzz_color = float3(1.0);
    surface.fuzz_roughness = 0.5;
    surface.thin_film_weight = 0.0;
    surface.thin_film_thickness = 0.5;
    surface.thin_film_ior = 1.4;
    surface.relief = noRelief();
}

// Sets `surface`'s subsurface to OpenPBR's defaults, of weight 0.
public void noSubsurface(inout Surface surface)
{
    surface.subsurface_weight = 0.0;
    surface.subsurface_color = float3(0.8);
    surface.subsurface_radius = float3(1.0, 0.5, 0.25);
    surface.subsurface_anisotropy = 0.0;
}

// Whether any of `surface`'s layers shows.
public bool hasLayers(Surface surface)
{
    return surface.coat_weight > 0.0 || surface.fuzz_weight > 0.0 || surface.thin_film_weight > 0.0;
}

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

    // The layers', meaningful only if `layered`.
    public bool layered;
    // The base's dielectric and metal reflectance scales, for the thin film.
    float3 dielectric_scale;
    float3 metal_scale;
    float thin_film;
    // The base's IOR over that of what is over it.
    float base_eta;
    // IORs outside the film and under it.
    float film_outside;
    float film_base;
    // What of the base reaches the viewer through the coat, before it crosses the coat toward the light.
    public float3 coat_through;
    // Of even light, how much the coat and fuzz reflect toward the viewer.
    public float coat_albedo;
    public float fuzz_albedo;
    public float coat_n_dot_v;
    float2 coat_alpha;
    float coat_mask_v;
    // The fuzz's normal, and along the surface toward the viewer.
    float3 fuzz_normal;
    float3 fuzz_toward_v;
    float4 fuzz_coefficients;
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

float fourthRoot(float x)
{
    return sqrt(sqrt(x));
}

float fourthPower(float x)
{
    return square(square(x));
}

// GGX's alphas along and across the tangent for `roughness` stretched by `anisotropy`.
float2 anisotropicAlpha(float roughness, float anisotropy)
{
    float alpha = square(max(roughness, roughness_min));
    if (anisotropy <= 0.0)
        return float2(alpha);
    float across = 1.0 - anisotropy;
    float along = alpha * sqrt(2.0 / (1.0 + across * across));
    return max(float2(along, along * across), square(roughness_min));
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

// How `surface` answers light toward `v`, its layers read from `tables`.
public Response respond<let detailed : bool>(Surface surface, float3 v, LayerTables tables)
{
    Response response;
    response.layered = detailed && hasLayers(surface);
    float coat_roughness = 0.0;
    // The IOR over the base: air, or the coat as far as it covers it.
    float outside_ior = 1.0;
    if (response.layered)
    {
        // The fuzz and coat blur what is under them; empirical, as the reference's.
        float fuzz_spread = 0.005 * (surface.fuzz_color.r + surface.fuzz_color.g + surface.fuzz_color.b) / 3.0 * surface.fuzz_roughness;
        coat_roughness = lerp(surface.coat_roughness, fourthRoot(min(1.0, fourthPower(surface.coat_roughness) + fuzz_spread * fourthPower(surface.fuzz_roughness))), surface.fuzz_weight);
        float coat_spread = 1.0 - (surface.coat_ior >= 1.0 ? 1.0 / surface.coat_ior : surface.coat_ior);
        surface.roughness = lerp(surface.roughness, fourthRoot(min(1.0, fourthPower(surface.roughness) + coat_spread * fourthPower(coat_roughness))), surface.coat_weight);
        outside_ior = lerp(1.0, surface.coat_ior, surface.coat_weight);
        // A coat denser than the base would reflect it totally at grazing
        // angles the coat never lets light reach, as it does not bend rays.
        response.base_eta = outside_ior > surface.ior && surface.ior >= 1.0 ? outside_ior / surface.ior : surface.ior / outside_ior;
        surface.ior /= outside_ior;
    }
    float n_dot_v = max(dot(surface.normal, v), n_dot_v_min);
    float alpha = square(max(surface.roughness, roughness_min));
    response.n_dot_v = n_dot_v;
    response.alpha = float2(alpha);
    if (detailed && surface.anisotropy > 0.0)
    {
        response.alpha = anisotropicAlpha(surface.roughness, surface.anisotropy);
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
    response.dielectric_scale = dielectric_scale;
    response.metal_scale = metal_scale;
    response.thin_film = 0.0;
    if (response.layered)
    {
        response.thin_film = thinFilmPresence(surface.thin_film_weight, surface.thin_film_thickness * 1000.0);
        if (response.thin_film > 0.0)
            thinFilmAlbedo(surface, response, single.x, f0, outside_ior, dielectric_bounces);
    }
    response.diffuse = surface.base_color * response.under;
    response.diffuse_albedo = response.diffuse;
    if (detailed && surface.diffuse_roughness > 0.0)
    {
        float unused;
        float seen = eonAlbedo(n_dot_v, surface.diffuse_roughness);
        response.diffuse_albedo = response.under * (surface.base_color * seen + eonBounced(surface.base_color, surface.diffuse_roughness, unused) * (1.0 - seen));
    }
    if (response.layered)
        respondLayers(surface, response, v, tables, coat_roughness, f0, metal_average);
    return response;
}

// The thin film's reflectance in place of the base's, as seen from `v`:
// `single` is GGX's albedo before Fresnel, `f0` the base's facing reflectance under the coat.
void thinFilmAlbedo(Surface surface, inout Response response, float single, float f0, float outside_ior, float dielectric_bounces)
{
    // The base's IOR as its specular weight left it, under the coat.
    float root = sqrt(min(f0, 0.9999));
    float relative = (1.0 + root) / (1.0 - root);
    response.film_outside = outside_ior;
    response.film_base = outside_ior * (surface.ior < 1.0 ? 1.0 / relative : relative);
    float3 dielectric;
    float3 metal;
    thinFilmReflectance(response.n_dot_v, response.film_outside, surface.thin_film_ior, response.film_base, surface.base_color, surface.specular_color, surface.thin_film_thickness * 1000.0, dielectric, metal);
    float3 filmed = (response.dielectric_scale * dielectric + response.metal_scale * metal) * single;
    response.specular_albedo = lerp(response.specular_albedo, filmed, response.thin_film);
    float dielectric_filmed = saturate((dielectric.r + dielectric.g + dielectric.b) / 3.0 * single * dielectric_bounces);
    response.under = lerp(response.under, (1.0 - surface.metalness) * (1.0 - dielectric_filmed), response.thin_film);
}

// The coat's and fuzz's answer to the viewer at `v`, and what they leave of the base.
void respondLayers(Surface surface, inout Response response, float3 v, LayerTables tables, float coat_roughness, float f0, float3 metal_average)
{
    response.coat_n_dot_v = max(dot(surface.coat_normal, v), n_dot_v_min);
    response.coat_alpha = anisotropicAlpha(coat_roughness, surface.coat_anisotropy);
    float coat_alpha = sqrt(response.coat_alpha.x * response.coat_alpha.y);
    response.coat_mask_v = sqrt(square(response.coat_n_dot_v) * (1.0 - coat_alpha * coat_alpha) + coat_alpha * coat_alpha);
    response.coat_albedo = 0.0;
    response.coat_through = float3(1.0);
    if (surface.coat_weight > 0.0)
    {
        response.coat_albedo = surface.coat_weight * coatReflected(tables, surface.coat_ior, sqrt(coat_alpha), response.coat_n_dot_v);
        response.coat_through = coatPassage(surface.coat_color, surface.coat_weight, surface.coat_ior, response.coat_n_dot_v) * (1.0 - response.coat_albedo) * coatDarkening(surface, f0, metal_average);
    }
    response.fuzz_normal = normalize(lerp(surface.normal, surface.coat_normal, surface.coat_weight));
    float fuzz_n_dot_v = dot(response.fuzz_normal, v);
    float3 along = v - response.fuzz_normal * fuzz_n_dot_v;
    float along_sq = dot(along, along);
    response.fuzz_toward_v = along_sq > 1e-12 ? along * rsqrt(along_sq) : perpendicular(response.fuzz_normal);
    response.fuzz_coefficients = fuzzCoefficients(tables, surface.fuzz_roughness, fuzz_n_dot_v);
    response.fuzz_albedo = fuzz_n_dot_v > 0.0 ? surface.fuzz_weight * response.fuzz_coefficients.z : 0.0;
}

// Any unit vector at right angles to unit vector `n`.
float3 perpendicular(float3 n)
{
    float3 axis = abs(n.x) < 0.9 ? float3(1.0, 0.0, 0.0) : float3(0.0, 1.0, 0.0);
    return normalize(cross(n, axis));
}

// How light bouncing inside the coat darkens the base, by colour (OpenPBR's
// interfaced Lambertian, with the base's albedo estimated as the reference does).
float3 coatDarkening(Surface surface, float f0, float3 metal_average)
{
    float coat_ior = surface.coat_ior;
    float smooth_base = averageFresnel(coat_ior);
    float rough_base = 1.0 - (1.0 - smooth_base) / (coat_ior * coat_ior);
    float root = sqrt(min(f0, 0.9999));
    float specularity = averageFresnel((1.0 + root) / (1.0 - root));
    float dielectric = 1.0 - surface.metalness;
    float base_roughness = lerp(1.0, surface.roughness, dielectric * specularity + surface.metalness);
    float k = lerp(smooth_base, rough_base, base_roughness);
    float3 inside = lerp(surface.base_color, surface.subsurface_color, surface.subsurface_weight);
    float3 albedo = surface.metalness * surface.specular_weight * metal_average + dielectric * lerp(inside, float3(1.0), specularity);
    float3 darkening = (1.0 - k) / (1.0 - albedo * k);
    return lerp(float3(1.0), darkening, surface.coat_weight * surface.coat_darkening);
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
    if (detailed && response.layered && surface.coat_weight > 0.0)
        fresnel = coatedFresnel(surface, response, v_dot_h, m5);
    if (detailed && response.layered && response.thin_film > 0.0)
        fresnel = lerp(fresnel, filmFresnel(surface, response, v_dot_h), response.thin_film);
    float3 diffuse = response.diffuse;
    if (detailed && surface.diffuse_roughness > 0.0)
        diffuse = roughDiffuse(surface, response, v, l, n_dot_l);
    float3 base = diffuse + pi * fresnel * microfacets<detailed>(surface, response, v, l, h, n_dot_l);
    if (detailed && response.layered)
        return layersOver(surface, response, base, v, l, h, n_dot_l);
    return base;
}

// The base's reflectance under a coat at `v_dot_h`, `m5` being
// (1 - v_dot_h)^5: exact for the dielectric, whose IOR under a coat is near
// 1, where Schlick's is far off.
float3 coatedFresnel(Surface surface, Response response, float v_dot_h, float m5)
{
    float dielectric = min(surface.specular_weight * fresnelDielectric(response.base_eta, v_dot_h), 1.0);
    float3 metal = response.metal_scale * (surface.base_color + m5 * (1.0 - surface.base_color)) - response.edge * (m5 * (1.0 - v_dot_h) * v_dot_h);
    return max(response.dielectric_scale * dielectric + metal, 0.0);
}

// The base's reflectance with the thin film over it, at `v_dot_h`.
float3 filmFresnel(Surface surface, Response response, float v_dot_h)
{
    float3 dielectric;
    float3 metal;
    thinFilmReflectance(v_dot_h, response.film_outside, surface.thin_film_ior, response.film_base, surface.base_color, surface.specular_color, surface.thin_film_thickness * 1000.0, dielectric, metal);
    return response.dielectric_scale * dielectric + response.metal_scale * metal;
}

// `base`, the light the base sends toward `v` of light from `l` (as
// `reflectLight`'s), under the coat and fuzz, and their own.
float3 layersOver(Surface surface, Response response, float3 base, float3 v, float3 l, float3 h, float n_dot_l)
{
    float coat_n_dot_l = dot(surface.coat_normal, l);
    float3 coated = base * response.coat_through * coatPassage(surface.coat_color, surface.coat_weight, surface.coat_ior, coat_n_dot_l);
    if (surface.coat_weight > 0.0 && coat_n_dot_l > 0.0)
    {
        float fresnel = fresnelDielectric(surface.coat_ior, abs(dot(v, h)));
        float lobe = ggx(surface.coat_normal, surface.coat_tangent, response.coat_alpha, response.coat_n_dot_v, response.coat_mask_v, v, l, h, coat_n_dot_l);
        coated += surface.coat_weight * pi * fresnel * lobe * (coat_n_dot_l / n_dot_l);
    }
    float3 fuzz = float3(0.0);
    if (response.fuzz_albedo > 0.0)
    {
        float3 n = response.fuzz_normal;
        float3 t = response.fuzz_toward_v;
        float3 local = float3(dot(l, t), dot(l, cross(n, t)), dot(l, n));
        fuzz = surface.fuzz_weight * response.fuzz_coefficients.z * surface.fuzz_color * fuzzLight(response.fuzz_coefficients, local) * (pi / n_dot_l);
    }
    return (1.0 - response.fuzz_albedo) * coated + fuzz;
}

// Anisotropic GGX's distribution times masking and shadowing, over 4 (n.l)
// (n.v), about normal `n` and tangent `t`, `mask_v` the part of masking only the viewer decides.
float ggx(float3 n, float3 t, float2 alpha, float n_dot_v, float mask_v, float3 v, float3 l, float3 h, float n_dot_l)
{
    float n_dot_h = saturate(dot(n, h));
    if (alpha.x == alpha.y)
    {
        float a_sq = alpha.x * alpha.x;
        float d = n_dot_h * n_dot_h * (a_sq - 1.0) + 1.0;
        float mask_l = n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a_sq) + a_sq);
        return a_sq * 0.5 / (pi * d * d * (n_dot_l * mask_v + mask_l));
    }
    float3 b = cross(n, t);
    float3 scaled = float3(dot(t, h) / alpha.x, dot(b, h) / alpha.y, n_dot_h);
    float d = 1.0 / (pi * alpha.x * alpha.y * square(dot(scaled, scaled)));
    float masked_v = n_dot_l * length(float3(alpha.x * dot(t, v), alpha.y * dot(b, v), n_dot_v));
    float masked_l = n_dot_v * length(float3(alpha.x * dot(t, l), alpha.y * dot(b, l), n_dot_l));
    return d * 0.5 / (masked_v + masked_l);
}

// Evaluates `shaders/openpbr.slang` beside Adobe's OpenPBR reference for
// each `Case`, compiled to C++ by `shaderc --cpp` for `openpbr_check.zig`.

#define OPENPBR_LANGUAGE_TARGET_SLANG 1
// Slang reads `unsigned short`, the interop's default, as two types.
#define OPENPBR_UINT16 uint16_t
#include "openpbr.h"
import openpbr;

// Must match `Case` in openpbr_check.zig.
struct Case
{
    // Unit length, in a frame whose normal is +Z and tangent +X.
    float3 view;
    float3 light;
    float3 base_color;
    float metalness;
    float roughness;
    float specular_ior;
    float coat_weight;
    float3 coat_color;
    float coat_roughness;
    float coat_ior;
    float coat_darkening;
    float fuzz_weight;
    float3 fuzz_color;
    float fuzz_roughness;
    float thin_film_weight;
    float thin_film_thickness;
    float thin_film_ior;
    // Light from `light` that reaches the viewer, per light received: f * cos.
    float3 ours;
    float3 reference;
};

RWStructuredBuffer<Case> cases;
// `LayerTables`' contents, filled from `openpbr_tables.zig`.
uniform float* coat_table;
uniform float4* fuzz_table;

Surface ourSurface(Case c)
{
    Surface s;
    s.base_color = c.base_color;
    s.metalness = c.metalness;
    s.specular_color = float3(1.0);
    s.specular_weight = 1.0;
    s.diffuse_roughness = 0.0;
    s.roughness = c.roughness;
    s.ior = c.specular_ior;
    s.anisotropy = 0.0;
    s.tangent = float3(1.0, 0.0, 0.0);
    s.normal = float3(0.0, 0.0, 1.0);
    s.emission = float3(0.0);
    s.opacity = 1.0;
    noLayers(s);
    noSubsurface(s);
    s.coat_weight = c.coat_weight;
    s.coat_color = c.coat_color;
    s.coat_roughness = c.coat_roughness;
    s.coat_ior = c.coat_ior;
    s.coat_darkening = c.coat_darkening;
    s.fuzz_weight = c.fuzz_weight;
    s.fuzz_color = c.fuzz_color;
    s.fuzz_roughness = c.fuzz_roughness;
    s.thin_film_weight = c.thin_film_weight;
    s.thin_film_thickness = c.thin_film_thickness;
    s.thin_film_ior = c.thin_film_ior;
    return s;
}

OpenPBR_ResolvedInputs referenceInputs(Case c)
{
    OpenPBR_ResolvedInputs inputs = openpbr_make_default_resolved_inputs();
    inputs.base_color = c.base_color;
    inputs.base_metalness = c.metalness;
    inputs.specular_roughness = c.roughness;
    inputs.specular_ior = c.specular_ior;
    inputs.coat_weight = c.coat_weight;
    inputs.coat_color = c.coat_color;
    inputs.coat_roughness = c.coat_roughness;
    inputs.coat_ior = c.coat_ior;
    inputs.coat_darkening = c.coat_darkening;
    inputs.fuzz_weight = c.fuzz_weight;
    inputs.fuzz_color = c.fuzz_color;
    inputs.fuzz_roughness = c.fuzz_roughness;
    inputs.thin_film_weight = c.thin_film_weight;
    inputs.thin_film_thickness = c.thin_film_thickness;
    inputs.thin_film_ior = c.thin_film_ior;
    return inputs;
}

float3 referenceAt(Case c, float3 wavelengths)
{
    OpenPBR_PreparedBsdf prepared = openpbr_prepare(referenceInputs(c), float3(1.0), wavelengths, OpenPBR_VacuumIor, c.view);
    return openpbr_get_sum_of_diffuse_specular(openpbr_eval(prepared, c.light));
}

float lobe(float wavelength, float mean, float below, float above)
{
    float t = (wavelength - mean) / (wavelength < mean ? below : above);
    return exp(-0.5 * t * t);
}

// The CIE 1931 colour matching functions (Wyman, Sloan, and Shirley 2013),
// independent of the fit `openpbr_layers` uses.
float3 matching(float wavelength)
{
    float x = 1.056 * lobe(wavelength, 599.8, 37.9, 31.0) + 0.362 * lobe(wavelength, 442.0, 16.0, 26.7) - 0.065 * lobe(wavelength, 501.1, 20.4, 26.2);
    float y = 0.821 * lobe(wavelength, 568.8, 46.9, 40.5) + 0.286 * lobe(wavelength, 530.9, 16.3, 31.1);
    float z = 1.217 * lobe(wavelength, 437.0, 11.8, 36.0) + 0.681 * lobe(wavelength, 459.0, 26.0, 13.8);
    return float3(x, y, z);
}

static const float3x3 xyz_to_rec709 = float3x3(
    3.2404542, -1.5371385, -0.4985314,
    -0.9692660, 1.8760108, 0.0415560,
    0.0556434, -0.2040259, 1.0572252);

// The reference averaged over the visible spectrum, each channel weighted
// by its own sensitivity, as it converges to when given random wavelengths.
float3 spectralReference(Case c)
{
    float3 sum = float3(0.0);
    float3 weights = float3(0.0);
    for (float wavelength = 380.0; wavelength <= 780.0; wavelength += 2.0)
    {
        float3 weight = mul(xyz_to_rec709, matching(wavelength));
        sum += weight * referenceAt(c, float3(wavelength));
        weights += weight;
    }
    return sum / weights;
}

[shader("compute")]
[numthreads(1, 1, 1)]
void check(uint3 id: SV_DispatchThreadID)
{
    Case c = cases[id.x];
    LayerTables tables = { coat_table, fuzz_table };
    Surface surface = ourSurface(c);
    Response response = respond<true>(surface, c.view, tables);
    float n_dot_l = c.light.z;
    // `reflectLight` is per light received over pi.
    cases[id.x].ours = reflectLight<true>(surface, response, c.view, c.light, n_dot_l) * (n_dot_l / 3.14159265);
    cases[id.x].reference = c.thin_film_weight > 0.0 ? spectralReference(c) : referenceAt(c, OpenPBR_BaseRgbWavelengths_nm);
}

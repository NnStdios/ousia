// OpenPBR v1.1's coat, fuzz, and thin film, as Adobe's reference
// implementation draws them (`openpbr_bsdf` in build.zig.zon), checked against
// it by tools/openpbr_check. The thin film is integrated over the spectrum
// (Belcour and Barla 2017), as the reference converges to with random
// wavelengths, instead of read at three.

// The reference's tables, which src/renderer/openpbr_tables.zig loads.
public struct LayerTables
{
    // 1 - the light an opaque rough dielectric reflects in one bounce, by
    // IOR, roughness, and cosine, 32 of each: OpenPBR_OpaqueDielectricEnergyComplement.
    public float* coat_unreflected;
    // The fuzz's LTC by roughness (rows) and cosine, 32 of each: a over 1,
    // b over 1, and reflectance; OpenPBR_LTC_Array.
    public float4* fuzz;
};

static const float pi = 3.14159265;
static const uint table_size = 32;
// The largest IOR the coat table holds; past it, and below its inverse, values are extrapolated.
static const float table_ior_max = 2.5;

float square(float x)
{
    return x * x;
}

// Unpolarised Fresnel reflectance of a dielectric, `eta` the far side's IOR over the near side's.
public float fresnelDielectric(float eta, float cosine)
{
    if (eta == 1.0)
        return 0.0;
    float sin_t_sq = (1.0 - cosine * cosine) / (eta * eta);
    if (sin_t_sq >= 1.0)
        return 1.0;
    float cos_t = sqrt(1.0 - sin_t_sq);
    float s = (cosine - eta * cos_t) / (cosine + eta * cos_t);
    float p = (cos_t - eta * cosine) / (cos_t + eta * cosine);
    return 0.5 * (s * s + p * p);
}

// Fresnel reflectance averaged over the hemisphere, cosine weighted (Imageworks 2017).
public float averageFresnel(float eta)
{
    if (eta > 1.0)
        return (eta - 1.0) / (4.08567 + 1.00071 * eta);
    return 0.997118 + 0.1014 * eta - 0.965241 * eta * eta - 0.130607 * eta * eta * eta;
}

float f0OfIor(float eta)
{
    return square((eta - 1.0) / (eta + 1.0));
}

float iorIndex(float eta)
{
    float half_size = float(table_size / 2);
    if (eta < 1.0)
        return (half_size - 1.0) - (1.0 / eta - 1.0) / (table_ior_max - 1.0) * (half_size - 1.0);
    return half_size + (eta - 1.0) / (table_ior_max - 1.0) * (half_size - 1.0);
}

float coatTable(LayerTables tables, uint3 i)
{
    return tables.coat_unreflected[(i.x * table_size + i.y) * table_size + i.z];
}

// The light a full coat of relative IOR `eta` and `roughness` reflects in
// one bounce of even light from along `cosine`.
public float coatReflected(LayerTables tables, float eta, float roughness, float cosine)
{
    if (roughness == 0.0)
        return fresnelDielectric(eta, cosine);
    float last = float(table_size - 1);
    float3 exact = clamp(float3(iorIndex(eta), roughness * last, cosine * last), 0.0, last);
    uint3 low = uint3(floor(exact));
    uint3 high = min(low + 1, table_size - 1);
    float3 t = exact - float3(low);
    float x00 = lerp(coatTable(tables, low), coatTable(tables, uint3(high.x, low.y, low.z)), t.x);
    float x01 = lerp(coatTable(tables, uint3(low.x, low.y, high.z)), coatTable(tables, uint3(high.x, low.y, high.z)), t.x);
    float x10 = lerp(coatTable(tables, uint3(low.x, high.y, low.z)), coatTable(tables, uint3(high.x, high.y, low.z)), t.x);
    float x11 = lerp(coatTable(tables, uint3(low.x, high.y, high.z)), coatTable(tables, high), t.x);
    float unreflected = lerp(lerp(x00, x10, t.y), lerp(x01, x11, t.y), t.z);
    if (eta > table_ior_max || eta < 1.0 / table_ior_max)
    {
        float f0_max = f0OfIor(table_ior_max);
        unreflected *= 1.0 - (f0OfIor(eta) - f0_max) / (1.0 - f0_max);
    }
    return 1.0 - unreflected;
}

// What of light crossing a coat of `color`, covering `weight`, along
// `cosine` outside it gets through: `color` is what two crossings straight
// through leave.
public float3 coatPassage(float3 color, float weight, float eta, float cosine)
{
    if (cosine <= 0.0 || min(min(color.r, color.g), color.b) >= 1.0)
        return float3(1.0);
    float refracted = sqrt(max(0.0, 1.0 - (1.0 - cosine * cosine) / (eta * eta)));
    return lerp(float3(1.0), pow(sqrt(color), 1.0 / max(refracted, 1e-4)), weight);
}

// The fuzz's LTC coefficients and reflectance at `cosine`.
public float4 fuzzCoefficients(LayerTables tables, float roughness, float cosine)
{
    // Keeps the next row and column inside the table.
    const float below_one = 1.0 - 1.0 / 16777216.0;
    float last = float(table_size - 1);
    float row = clamp(roughness, 0.0, below_one) * last;
    float column = clamp(cosine, 0.0, below_one) * last;
    uint r = uint(row);
    uint c = uint(column);
    float4 top = lerp(tables.fuzz[r * table_size + c], tables.fuzz[r * table_size + c + 1], column - float(c));
    float4 bottom = lerp(tables.fuzz[(r + 1) * table_size + c], tables.fuzz[(r + 1) * table_size + c + 1], column - float(c));
    return lerp(top, bottom, row - float(r));
}

// The fuzz's light toward the viewer of light from `l`, times its cosine,
// before its reflectance and colour: `l` in a frame whose Z is the fuzz's
// normal and whose X leans toward the viewer.
public float fuzzLight(float4 coefficients, float3 l)
{
    float a = coefficients.x;
    float3 original = float3(a * l.x + coefficients.y * l.z, a * l.y, l.z);
    float length_sq = dot(original, original);
    if (length_sq == 0.0 || a == 0.0 || l.z <= 0.0)
        return 0.0;
    float scale = a / length_sq;
    return l.z * scale * scale / pi;
}

// `x + iy`.
typealias Complex = float2;

Complex multiply(Complex a, Complex b)
{
    return Complex(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
}

Complex divide(Complex a, Complex b)
{
    float length_sq = dot(b, b);
    if (length_sq < 1e-18)
        return Complex(1.0, 0.0);
    return Complex(a.x * b.x + a.y * b.y, a.y * b.x - a.x * b.y) / length_sq;
}

Complex complexSqrt(Complex z)
{
    float r = length(z);
    float x = sqrt(max(0.5 * (r + z.x), 0.0));
    float y = sqrt(max(0.5 * (r - z.x), 0.0));
    return Complex(x, z.y < 0.0 ? -y : y);
}

// The amplitudes a film of IOR `eta_film` reflects from a base of complex
// IOR `eta_base` at `cos_film` inside the film, s and p.
void baseAmplitudes(float cos_film, float eta_film, Complex eta_base, out Complex s, out Complex p)
{
    float sin_sq = 1.0 - cos_film * cos_film;
    Complex ratio = divide(Complex(eta_film, 0.0), eta_base);
    Complex sin_t_sq = multiply(ratio, ratio) * sin_sq;
    Complex cos_t = complexSqrt(Complex(1.0 - sin_t_sq.x, -sin_t_sq.y));
    // The branch whose wave decays into the base.
    if (multiply(eta_base, cos_t).y < 0.0)
        cos_t = -cos_t;
    Complex film_i = Complex(eta_film * cos_film, 0.0);
    Complex base_t = multiply(eta_base, cos_t);
    Complex base_i = eta_base * cos_film;
    Complex film_t = eta_film * cos_t;
    s = divide(film_i - base_t, film_i + base_t);
    p = divide(base_i - film_t, base_i + film_t);
}

// Gulbrandsen's complex IOR for a metal of reflectance `f0` and edge tint `tint`, one channel.
Complex metalIor(float f0, float tint)
{
    float r = clamp(f0, 0.0, 0.99);
    float n_min = (1.0 - r) / (1.0 + r);
    float n_max = (1.0 + sqrt(r)) / (1.0 - sqrt(r));
    float n = lerp(n_max, n_min, tint);
    float k_sq = (square(n + 1.0) * r - square(n - 1.0)) / (1.0 - r);
    return Complex(n, sqrt(max(k_sq, 0.0)));
}

// Linear Rec. 709 from CIE XYZ.
static const float3x3 xyz_to_rec709 = float3x3(
    3.2404542, -1.5371385, -0.4985314,
    -0.9692660, 1.8760108, 0.0415560,
    0.0556434, -0.2040259, 1.0572252);

// The CIE colour matching functions' Fourier transform at an optical path
// difference of `opd` nm, phase shifted by `shift`, in Rec. 709, each
// channel over its own integral, so a flat spectrum stays as it is
// (Belcour and Barla 2017, fitted as Gaussians; they scale all by Y's).
float3 sensitivity(float opd, float3 shift)
{
    float phase = 2.0 * pi * opd * 1e-9;
    float3 value = float3(5.4856e-13, 4.4201e-13, 5.2481e-13);
    float3 position = float3(1.6810e+06, 1.7953e+06, 2.2084e+06);
    float3 variance = float3(4.3278e+09, 9.3046e+09, 6.6121e+09);
    float3 xyz = value * sqrt(2.0 * pi * variance) * cos(position * phase + shift) * exp(-phase * phase * variance);
    xyz.x += 9.7470e-14 * sqrt(2.0 * pi * 4.5282e+09) * cos(2.2399e+06 * phase + shift.x) * exp(-4.5282e+09 * phase * phase);
    float3 whole = value * sqrt(2.0 * pi * variance) + float3(9.7470e-14 * sqrt(2.0 * pi * 4.5282e+09), 0.0, 0.0);
    return mul(xyz_to_rec709, xyz) / mul(xyz_to_rec709, whole);
}

// The spectrum a film reflects with the base under it, the Airy sum's first
// three terms integrated over the colour matching functions, for one
// polarisation: `r12` the amplitude from outside into the film, `r23` from
// the film into the base per channel, `opd` the optical path difference, nm.
float3 airyReflectance(float r12, Complex r23[3], float opd)
{
    float R12 = r12 * r12;
    float T121 = 1.0 - R12;
    // Reflecting back into the film from inside flips the phase.
    float phi21 = r12 > 0.0 ? pi : 0.0;
    float3 R23 = float3(dot(r23[0], r23[0]), dot(r23[1], r23[1]), dot(r23[2], r23[2]));
    float3 phi23 = float3(atan2(r23[0].y, r23[0].x), atan2(r23[1].y, r23[1].x), atan2(r23[2].y, r23[2].x));
    float3 R123 = clamp(R12 * R23, 1e-5, 0.9999);
    float3 r123 = sqrt(R123);
    float3 Rs = T121 * T121 * R23 / (1.0 - R123);
    float3 result = R12 + Rs;
    float3 Cm = Rs - T121;
    for (int m = 1; m <= 2; m++)
    {
        Cm *= r123;
        result += Cm * 2.0 * sensitivity(float(m) * opd, float(m) * (phi21 + phi23));
    }
    return max(result, 0.0);
}

// What a thin film of IOR `eta_film`, `thickness` nm, reflects with the
// base under it, light arriving at `cosine` from a medium of IOR `eta_outside`:
// over a dielectric of IOR `eta_base`, and over a metal of reflectance `f0` and edge tint `tint`.
public void thinFilmReflectance(float cosine, float eta_outside, float eta_film, float eta_base, float3 f0, float3 tint, float thickness, out float3 dielectric, out float3 metal)
{
    float sin_t = eta_outside / eta_film * sqrt(saturate(1.0 - cosine * cosine));
    if (sin_t >= 1.0)
    {
        dielectric = float3(1.0);
        metal = float3(1.0);
        return;
    }
    float cos_film = sqrt(1.0 - sin_t * sin_t);
    float outside_i = eta_outside * cosine;
    float film_t = eta_film * cos_film;
    float s12 = (outside_i - film_t) / max(outside_i + film_t, 1e-9);
    float p12 = (eta_film * cosine - eta_outside * cos_film) / max(eta_film * cosine + eta_outside * cos_film, 1e-9);
    float opd = 2.0 * eta_film * thickness * cos_film;

    Complex s23;
    Complex p23;
    baseAmplitudes(cos_film, eta_film, Complex(eta_base, 0.0), s23, p23);
    Complex s_base[3] = { s23, s23, s23 };
    Complex p_base[3] = { p23, p23, p23 };
    dielectric = 0.5 * (airyReflectance(s12, s_base, opd) + airyReflectance(p12, p_base, opd));

    Complex s_metal[3];
    Complex p_metal[3];
    for (int c = 0; c < 3; c++)
        baseAmplitudes(cos_film, eta_film, metalIor(f0[c], tint[c]), s_metal[c], p_metal[c]);
    metal = 0.5 * (airyReflectance(s12, s_metal, opd) + airyReflectance(p12, p_metal, opd));
}

// How much of a thin film of `weight` and `thickness` nm shows: films far
// thinner than light's wavelength fade out.
public float thinFilmPresence(float weight, float thickness)
{
    return weight * smoothstep(1e-9, 30.0, thickness);
}

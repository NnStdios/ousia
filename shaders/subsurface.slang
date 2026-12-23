// How light travels under a subsurface: how far it spreads (Burley's
// diffusion profile), how much crosses a slab, and the light a curved surface
// gets from around its bend. The numbers are fitted to Cycles' random walk,
// checked by tools/subsurface_check.

// Burley's d per colour, m: how far light entering at a point spreads before
// it leaves, in a material seen as `color` that light crosses
// `mean_free_path` of, m, between two scatterings. `anisotropy` is OpenPBR's.
public float3 spreadOf(float3 color, float3 mean_free_path, float anisotropy)
{
    return mean_free_path / max(1.0 - anisotropy, anisotropy_room_min) * (0.252 + color * (0.134 + color * 0.963));
}

// Light only scattered straight on would never leave.
static const float anisotropy_room_min = 0.01;

// The share of light arriving behind a slab of a material seen as `color`
// that leaves at its front, the colour included: 1 for no thickness.
public float3 throughSlab(float3 color, float3 mean_free_path, float anisotropy, float thickness)
{
    float3 crossed = thickness * max(1.0 - anisotropy, anisotropy_room_min) / max(mean_free_path, 1e-6);
    float3 k = max(1.116 + color * (-1.485 + color * 0.413), 0.02);
    float3 b = (0.882 + color * (-0.917 + color * 0.612)) / k;
    float3 e = exp(-k * crossed);
    return 2.0 * e / ((1.0 + b) + (1.0 - b) * e * e);
}

// The share of light spread over a surface that lands farther than `u` times
// its d to either side of a line through where it entered: Burley's profile
// integrated along the line.
public float3 spreadOutside(float3 u)
{
    return 0.5810 * exp(-0.4263 * u) + 0.3547 * exp(-1.6882 * u) + 0.0643 * exp(-14.4392 * u);
}

// How far the blur reaches, in d of the widest colour; 1.5% of the light lands beyond.
public static const float blur_reach = 9.0;

// Where bin `i` of `bins` to either side begins, in d of the widest colour:
// narrow near the middle, where most light lands.
public float binStart(uint i, uint bins)
{
    float share = float(i) / float(bins);
    return blur_reach * share * share;
}

// The share of light landing in both bins between `low` and `high`, in d of
// the widest colour, for colours whose own d is `ratios` of it.
public float3 binShare(float low, float high, float3 ratios)
{
    return spreadOutside(low / ratios) - spreadOutside(high / ratios);
}

// How much of the light at a sample `across` metres beside a point and
// `behind` it counts for the point, 1 on one flat surface: the way between
// them is longer than it looks, as from a nose to the cheek behind it.
public float3 sameSurface(float across, float behind, float3 spread)
{
    float longer = sqrt(across * across + behind * behind) - abs(across);
    return exp(-longer / max(3.0 * spread, 1e-6));
}

// The cosine a curved surface is lit with, per colour, for light at `cosine`
// to it: reaching `widths` past where the surface turns away, `widths` being d
// over the radius of the bend. Over all directions as much as plain diffuse gives.
public float3 wrappedCosine(float cosine, float3 widths)
{
    float3 room = 1.0 + widths;
    return saturate((cosine + widths) / room) / room;
}

// Each colour's share of the widest one's d, in 8 bits each of a whole number a float holds exactly.
public float packRatios(float3 spread, float widest)
{
    uint3 steps = widest > 0.0 ? uint3(round(saturate(spread / widest) * 255.0)) : uint3(255);
    return float(steps.x | steps.y << 8 | steps.z << 16);
}

// At least a step, as they are divided by.
public float3 unpackRatios(float packed)
{
    uint steps = uint(packed);
    return max(float3(steps & 0xff, (steps >> 8) & 0xff, steps >> 16), 1.0) / 255.0;
}

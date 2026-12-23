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

// What a slab of a material does with light, by how thick it is.
public struct SlabShares
{
    // Of light arriving behind it, what leaves at its front, the colour included: 1 for no thickness.
    public float3 through;
    // Of light arriving in front, what leaves there, over what it is for a
    // very thick slab: 0 for no thickness, as the light is let through.
    public float3 returned;
};

// For a material seen as `color`; the rest is as for `spreadOf`.
public SlabShares slabShares(float3 color, float3 mean_free_path, float anisotropy, float thickness)
{
    float3 crossed = thickness * max(1.0 - anisotropy, anisotropy_room_min) / max(mean_free_path, 1e-6);
    float3 k = max(1.116 + color * (-1.485 + color * 0.413), 0.02);
    float3 b = (0.882 + color * (-0.917 + color * 0.612)) / k;
    float3 e = exp(-k * crossed);
    float3 room = (1.0 + b) + (1.0 - b) * e * e;
    return { 2.0 * e / room, (1.0 + b) * (1.0 - e * e) / room };
}

// The share of light spread over a surface that lands farther than `u` times
// its d to either side of a line through where it entered: Burley's profile
// integrated along the line.
public float3 spreadOutside(float3 u)
{
    return outside_weights.x * exp(-outside_rates.x * u) + outside_weights.y * exp(-outside_rates.y * u) + outside_weights.z * exp(-outside_rates.z * u);
}

static const float3 outside_weights = float3(0.5810, 0.3547, 0.0643);
static const float3 outside_rates = float3(0.4263, 1.6882, 14.4392);

// How far the blur reaches, in d of the widest colour; 1.5% of the light lands beyond.
public static const float blur_reach = 9.0;

// Of `bins` to either side, bin `i` begins at `blur_reach` (i / bins)^2:
// narrow near the middle, where most light lands. This is where `within` of
// it is passed, 0 to 1, as a share of the reach.
public float binPlace(uint i, float within, uint bins)
{
    float place = (float(i) + within) / float(bins);
    return place * place;
}

// Which of the blur's bins past the nearest are gone through.
public enum Bins
{
    all,
    // The second, fourth, and so on.
    odd,
    // The third, fifth, and so on.
    even,
};

// One exponential of `spreadOutside` where one bin after another starts. As
// bins start at squares, each value is the last one times a factor that
// itself shrinks by a fixed one, which is much faster than `exp`.
struct FallingTerm
{
    float3 value;
    // What it is multiplied by across the bin, and from there to the next one gone through.
    float3 across;
    float3 onward;
    float3 across_shrink;
    float3 onward_shrink;

    // The share of the term that falls in the bin.
    [mutating] float3 next()
    {
        float3 share = value - value * across;
        value *= onward;
        across *= across_shrink;
        onward *= onward_shrink;
        return share;
    }
};

// `nearest` is what the exponential is after the nearest bin.
FallingTerm fallingTerm(float3 nearest, Bins which)
{
    float3 squared = nearest * nearest;
    float3 fourth = squared * squared;
    float3 cubed = squared * nearest;
    switch (which)
    {
    case Bins.all: return { nearest, cubed, cubed, squared, squared };
    case Bins.odd: return { nearest, cubed, fourth * fourth, fourth, fourth * fourth };
    default: return { fourth, fourth * nearest, fourth * fourth * fourth, fourth, fourth * fourth };
    }
}

// The shares of light landing in one bin after another, both sides together, out from the middle.
public struct BinShares
{
    // Of the nearest bin, which `next` does not give.
    public float3 nearest;
    FallingTerm wide;
    FallingTerm middle;
    FallingTerm narrow;

    public [mutating] float3 next()
    {
        return outside_weights.x * wide.next() + outside_weights.y * middle.next() + outside_weights.z * narrow.next();
    }
};

// For colours whose own d is `ratios` of the widest.
public BinShares binShares(uint bins, float3 ratios, Bins which)
{
    // The nearest bin's width, in each colour's own d.
    float3 width = blur_reach / (float(bins) * float(bins) * ratios);
    float3 wide = exp(-outside_rates.x * width);
    float3 middle = exp(-outside_rates.y * width);
    float3 narrow = exp(-outside_rates.z * width);
    float3 past = outside_weights.x * wide + outside_weights.y * middle + outside_weights.z * narrow;
    BinShares shares;
    shares.nearest = 1.0 - past;
    shares.wide = fallingTerm(wide, which);
    shares.middle = fallingTerm(middle, which);
    shares.narrow = fallingTerm(narrow, which);
    return shares;
}

// How much of the light at a sample `across` metres beside a point and
// `behind` it counts for the point, 1 on one flat surface: the way between
// them is longer than it looks, as from a nose to the cheek behind it.
// `falloff` is from `surfaceFalloff`.
public float3 sameSurface(float across, float behind, float3 falloff)
{
    float longer = sqrt(across * across + behind * behind) - abs(across);
    // About exp(-longer / (3 d)), which took a quarter of the blur's time.
    float3 share = saturate(1.0 - longer * falloff);
    share *= share;
    share *= share;
    return share * share;
}

public float3 surfaceFalloff(float3 spread)
{
    return 1.0 / max(24.0 * spread, 1e-6);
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

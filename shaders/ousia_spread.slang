// How far round it is to a spot near where something spread from, as `physics.Spread`
// found it: what is behind a wall is farther off than it looks, or out of reach.
// The image has one byte for each cell, in the slices of each place one beside another.

// Must match `SpreadImage` in src/renderer/LooseGround.zig.
static const float cells = 25.0;
static const float slices_across = 5.0;
static const float places_across = 16.0;
static const float place_side = cells * slices_across;
static const float detour_most = 16.0;

// Where to read a spot, as its slices are apart in the image: at both, `upper` of the second.
public struct SpreadAt
{
    public float2 below;
    public float2 above;
    public float upper;
};

float2 inSlice(uint place, float slice, float2 cell)
{
    float2 corner = float2(place % uint(places_across), place / uint(places_across)) * place_side;
    corner += float2(slice - slices_across * floor(slice / slices_across), floor(slice / slices_across)) * cells;
    return (corner + cell + 0.5) / (places_across * place_side);
}

// `from` is how far the spot is from the middle, in cells.
public SpreadAt spreadAt(uint place, float3 from)
{
    float3 cell = clamp(from + 0.5 * (cells - 1.0), 0.0, cells - 1.0);
    float slice = min(floor(cell.y), cells - 2.0);
    return { inSlice(place, slice, cell.xz), inSlice(place, slice + 1.0, cell.xz), cell.y - slice };
}

// Of all that spreads `away` cells, the share that is left for a spot so far off, where the
// image has `below` and `above`: as much narrower it is there.
public float spreadLeft(SpreadAt at, float below, float above, float away)
{
    float detour = lerp(below, above, at.upper) * detour_most;
    return away / max(away + detour, 1e-3);
}

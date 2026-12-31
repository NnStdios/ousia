// Patterns for games' shaders, 0 to 1 unless said otherwise, with a cell for
// each unit of `p`. Noise repeats every 256 units. It fades to its average
// where a cell is smaller than a pixel, so it does not shimmer far away.

import scene;

static const float noise_size = 256.0;
// How far apart two layers of 3D noise are in the texture; must match `layer_offset` in src/renderer/noise_image.zig.
static const float2 layer_offset = float2(37.0, 17.0);

// Cubic, so cells show no creases.
float3 eased(float3 f)
{
    return f * f * (3.0 - 2.0 * f);
}

float2 eased(float2 f)
{
    return f * f * (3.0 - 2.0 * f);
}

float4 sampleNoise(float2 p)
{
    return textures[noise_slot].SampleLevel(material_samplers[0], (p + 0.5) / noise_size, 0.0);
}

// How much of a pattern to show where a pixel spans `width` cells.
public float detailLeft(float width)
{
    return 1.0 - smoothstep(0.5, 1.5, width);
}

// The pixel's size in cells.
float pixelWidth(float3 p)
{
    float3 w = fwidth(p);
    return max(w.x, max(w.y, w.z));
}

float pixelWidth(float2 p)
{
    float2 w = fwidth(p);
    return max(w.x, w.y);
}

// Two 3D noises that have nothing to do with each other, for the price of one.
float2 rawNoise(float3 p)
{
    float3 cell = floor(p);
    float3 f = eased(p - cell);
    float4 texel = sampleNoise(cell.xy + f.xy + layer_offset * cell.z);
    return lerp(texel.xz, texel.yw, f.z);
}

float2 rawNoise(float2 p)
{
    float2 cell = floor(p);
    return sampleNoise(cell + eased(p - cell)).xz;
}

// `noise` however small its cells are, for where there are no pixels, as in compute shaders.
public float noiseAlways(float2 p)
{
    return rawNoise(p).x;
}

// Smooth random values. One texture read.
public float noise(float2 p)
{
    return lerp(0.5, rawNoise(p).x, detailLeft(pixelWidth(p)));
}

public float noise(float3 p)
{
    return lerp(0.5, rawNoise(p).x, detailLeft(pixelWidth(p)));
}

// Two noises that have nothing to do with each other, to push a pattern
// about with. One texture read.
public float2 noisePair(float2 p)
{
    return lerp(float2(0.5), rawNoise(p), detailLeft(pixelWidth(p)));
}

public float2 noisePair(float3 p)
{
    return lerp(float2(0.5), rawNoise(p), detailLeft(pixelWidth(p)));
}

// `noisePair` in any stage, faded as if a pixel spanned `width` of its cells.
public float2 noisePairAt(float3 p, float width)
{
    return lerp(float2(0.5), rawNoise(p), detailLeft(width));
}

// Patches with soft edges that cover `share` of a space, 1 within them, m; others
// for each `seed`. The same in any stage where points are `spacing` apart.
public float patchesAt(float3 p, float share, float seed, float spacing)
{
    // Turned, as the cells of noise would else line up with floors and walls.
    p = mul(float3x3(0.36, 0.48, -0.8, -0.8, 0.6, 0.0, 0.48, 0.64, 0.6), p) + seed;
    float field = 0.65 * noisePairAt(p * 0.21, 0.0).x + 0.25 * noisePairAt(p.yzx * 0.9, spacing * 0.9).x + 0.1 * noisePairAt(p.zxy * 3.7, spacing * 3.7).x;
    float edge = lerp(0.2, 0.8, share);
    return 1.0 - smoothstep(edge - 0.05, edge + 0.05, field);
}

// `noise` without the texture's filtering, whose steps show when a cell
// covers hundreds of pixels. Four texture reads, which cost little more.
public float noiseExact(float3 p)
{
    float3 cell = floor(p);
    float3 f = eased(p - cell);
    int2 at = int2(cell.xy + layer_offset * cell.z);
    float2 low = lerp(loadNoise(at), loadNoise(at + int2(1, 0)), f.x);
    float2 high = lerp(loadNoise(at + int2(0, 1)), loadNoise(at + int2(1, 1)), f.x);
    float2 layers = lerp(low, high, f.y);
    return lerp(0.5, lerp(layers.x, layers.y, f.z), detailLeft(pixelWidth(p)));
}

// Two noises that have nothing to do with each other, exact as `noiseExact` and without its fading.
public float2 noisePairExact(float2 p)
{
    float2 cell = floor(p);
    float2 f = eased(p - cell);
    int2 at = int2(cell);
    return lerp(lerp(loadNoise(at), loadNoise(at + int2(1, 0)), f.x), lerp(loadNoise(at + int2(0, 1)), loadNoise(at + int2(1, 1)), f.x), f.y);
}

float2 loadNoise(int2 at)
{
    return textures[noise_slot].Load(int3(at & 255, 0)).xy;
}

// Noise over noise, each `octaves` of it half the size and half the
// strength of the one before. A texture read each.
public float fractalNoise(float2 p, uint octaves)
{
    float width = pixelWidth(p);
    float sum = 0.0;
    float strength = 0.5;
    for (uint i = 0; i < octaves; i++)
    {
        sum += strength * (lerp(0.5, rawNoise(p).x, detailLeft(width)));
        // Not quite 2, so the cells of two octaves do not line up.
        p = p * 2.03 + 17.3;
        width *= 2.03;
        strength *= 0.5;
    }
    return sum / (1.0 - 2.0 * strength);
}

public float fractalNoise(float3 p, uint octaves)
{
    float width = pixelWidth(p);
    float sum = 0.0;
    float strength = 0.5;
    for (uint i = 0; i < octaves; i++)
    {
        sum += strength * (lerp(0.5, rawNoise(p).x, detailLeft(width)));
        p = p * 2.03 + 17.3;
        width *= 2.03;
        strength *= 0.5;
    }
    return sum / (1.0 - 2.0 * strength);
}

// Random numbers from whole ones, from 0 up to but not including 1 (PCG, Jarzynski and Olano 2020).
public float3 hash(int3 cell)
{
    uint3 v = uint3(cell) * 1664525u + 1013904223u;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    v ^= v >> 16;
    v.x += v.y * v.z;
    v.y += v.z * v.x;
    v.z += v.x * v.y;
    return float3(v >> 8) / 16777216.0;
}

// Cells around scattered points.
public struct Voronoi
{
    // To the nearest point, in cells; can pass 1.
    public float distance;
    // To the second nearest, less `distance`: 0 on the borders.
    public float border;
    // Random, the same all over a cell.
    public float3 id;
};

void addPoint(inout Voronoi result, float distance, float3 random)
{
    if (distance < result.distance)
    {
        result.border = result.distance;
        result.distance = distance;
        result.id = random;
    }
    else
        result.border = min(result.border, distance);
}

Voronoi noPoints()
{
    return { 8.0, 8.0, float3(0.0) };
}

// Nine cells looked at, no texture read.
public Voronoi voronoi(float2 p)
{
    int2 cell = int2(floor(p));
    float2 f = p - float2(cell);
    Voronoi result = noPoints();
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++)
        {
            float3 random = hash(int3(cell + int2(x, y), 0));
            addPoint(result, length(float2(x, y) + random.xy - f), hash(int3(cell + int2(x, y), 1)));
        }
    result.border -= result.distance;
    return result;
}

// Three times the work of the 2D one.
public Voronoi voronoi(float3 p)
{
    int3 cell = int3(floor(p));
    float3 f = p - float3(cell);
    Voronoi result = noPoints();
    for (int z = -1; z <= 1; z++)
        for (int y = -1; y <= 1; y++)
            for (int x = -1; x <= 1; x++)
            {
                float3 random = hash(cell + int3(x, y, z));
                addPoint(result, length(float3(x, y, z) + random - f), random.zxy);
            }
    result.border -= result.distance;
    return result;
}

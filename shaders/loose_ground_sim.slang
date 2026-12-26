// Presses into loose ground, lets it slide where it is too steep, and makes
// the images it is drawn with. A height per cell over what lies untouched,
// in whole numbers, so that what one cell gives the next one gets to the last
// bit. Runs only over tiles that have work (`LooseGroundTiles`).

import scene;
import ousia_noise;

// Must match `tile_cells` in src/renderer/LooseGroundTiles.zig.
static const int tile_cells = 32;
static const int group_cells = 8;
static const int groups_per_side = tile_cells / group_cells;

// Must match `Job` in src/renderer/LooseGroundTiles.zig.
struct Job
{
    int2 tile;
    uint first_press;
    uint press_count;
    uint reset;
    uint sliding;
    uint2 padding;
};

// Must match `GpuPress` in src/renderer/vulkan/LooseGroundSim.zig.
struct Press
{
    // From the ground's corner, m.
    float2 at;
    // Where its length points.
    float2 along;
    float half_width;
    float half_length;
    float share;
    float rim;
    float laid;
    uint shape;
    float2 padding;
};

// Must match `Step` in src/renderer/vulkan/LooseGroundSim.zig.
struct Step
{
    // Tiles along x and z; the cells wrap around in them.
    int2 tiles;
    float cell_size;
    float depth;
    float2 size;
    float laid;
    float unevenness;
    // The steepest it lies, as height over length.
    float slide;
    float packed_slide;
    // The slot of the bed's image.
    uint bed;
    uint padding;
    uint* cells;
    uint* next_cells;
    Press* presses;
    uint* press_indices;
    uint* shapes;
    // Per block of `group_cells` by as many cells, whether it is to be drawn as anything but untouched.
    uint* touched;
};

struct Constants
{
    Step* step;
    Job* jobs;
};

[[vk::push_constant]]
ConstantBuffer<Constants> constants;

// Must match `LooseGroundImages.writeSet`.
static const uint target_bed = 0;
static const uint target_drawn = 1;
[[vk::binding(0, 1)]]
[format("rgba16f")]
RWTexture2D<float4> targets[2];
// The sines of `Relief`: even, then odd.
[[vk::binding(1, 1)]]
[format("rgba8")]
RWTexture2D<float4> horizons[2];

// A cell is its height over untouched in the high bits, signed, and how packed it is in the low ones.
static const int packed_bits = 8;
static const float packed_max = 255.0;
static const float units_per_meter = 1000000.0;

int heightUnits(uint cell)
{
    return int(cell) >> packed_bits;
}

float heightOf(uint cell)
{
    return float(heightUnits(cell)) / units_per_meter;
}

float packedOf(uint cell)
{
    return float(cell & 0xff) / packed_max;
}

uint cellOf(int units, float packed)
{
    return uint(units << packed_bits) | uint(saturate(packed) * packed_max + 0.5);
}

uint wrapped(int2 cell)
{
    int2 count = constants.step.tiles * tile_cells;
    int2 at = ((cell % count) + count) % count;
    return uint(at.y * count.x + at.x);
}

int2 pixelOf(int2 cell)
{
    int2 count = constants.step.tiles * tile_cells;
    return ((cell % count) + count) % count;
}

uint load(int2 cell)
{
    return constants.step.cells[wrapped(cell)];
}

// Dispatched with a tile per group along x and its parts along y. The cell of this thread, counted from the ground's corner.
int2 cellOfThread(uint3 group, uint3 thread, out Job job, out int2 in_tile)
{
    job = constants.jobs[group.x];
    int part = int(group.y);
    in_tile = int2(part % groups_per_side, part / groups_per_side) * group_cells + int2(thread.xy);
    return job.tile * tile_cells + in_tile;
}

float bedValue(float2 from_corner)
{
    // Two sizes of unevenness, turned so that no cell of the noise lines up with a wall.
    float2 at = float2(0.8 * from_corner.x - 0.6 * from_corner.y, 0.6 * from_corner.x + 0.8 * from_corner.y);
    return 1.0 - constants.step.unevenness * (0.75 * noiseAlways(at * 0.8) + 0.25 * noiseAlways(at * 2.9 + 17.0));
}

// How thick it lies in each place, for all of it at once.
[shader("compute")]
[numthreads(8, 8, 1)]
void lay(uint3 thread : SV_DispatchThreadID)
{
    uint2 count;
    targets[target_bed].GetDimensions(count.x, count.y);
    if (any(thread.xy >= count))
        return;
    float2 texel = constants.step.size / float2(count);
    float2 at = (float2(thread.xy) + 0.5) * texel;
    float2 slope = float2(
        bedValue(at + float2(texel.x, 0.0)) - bedValue(at - float2(texel.x, 0.0)),
        bedValue(at + float2(0.0, texel.y)) - bedValue(at - float2(0.0, texel.y))) / (2.0 * texel);
    targets[target_bed][thread.xy] = float4(bedValue(at), slope, 0.0);
}

float untouchedDepth(float2 from_corner)
{
    return constants.step.depth * textures[constants.step.bed].SampleLevel(clamp_sampler, from_corner / constants.step.size, 0.0).x;
}

// Must match `LooseGround.Shape` in src/renderer/LooseGround.zig.
static const int shape_side = 128;
static const float shape_reach = 1.5;

float2 shapeTexel(uint shape, int2 at)
{
    at = clamp(at, 0, shape_side - 1);
    uint index = shape * uint(shape_side * shape_side) + uint(at.y * shape_side + at.x);
    uint pair = constants.step.shapes[index >> 1] >> ((index & 1) * 16);
    return float2(pair & 0xff, (pair >> 8) & 0xff) / 255.0;
}

// How far it is pressed down in x and how high its rim is in y, `at` in half widths and half lengths.
float2 readShape(uint shape, float2 at)
{
    float2 texel = (at / shape_reach + 1.0) * 0.5 * float(shape_side) - 0.5;
    int2 low = int2(floor(texel));
    float2 f = texel - float2(low);
    return lerp(
        lerp(shapeTexel(shape, low), shapeTexel(shape, low + int2(1, 0)), f.x),
        lerp(shapeTexel(shape, low + int2(0, 1)), shapeTexel(shape, low + int2(1, 1)), f.x), f.y);
}

// How much of what it takes away the rims round a print pack, as feet do.
static const float rim_packs = 0.6;
// Rims are at most as high as this share of the depth.
static const float rim_most = 0.8;

[shader("compute")]
[numthreads(8, 8, 1)]
void stamp(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 in_tile;
    int2 cell = cellOfThread(group, thread, job, in_tile);
    Step* step = constants.step;
    uint before = job.reset != 0 ? 0 : load(cell);
    float height = heightOf(before);
    float packed = packedOf(before);
    float2 at = (float2(cell) + 0.5) * step.cell_size;
    float untouched = untouchedDepth(at);
    for (uint i = 0; i < job.press_count; i++)
    {
        Press press = step.presses[step.press_indices[job.first_press + i]];
        float2 from = at - press.at;
        float2 place = float2(from.x * press.along.y - from.y * press.along.x, dot(from, press.along)) / float2(press.half_width, press.half_length);
        if (any(abs(place) >= shape_reach))
            continue;
        float hole = max(press.share * untouched - (step.laid - press.laid), 0.0);
        float2 shape = readShape(press.shape, place);
        float to = -hole * shape.x;
        if (shape.x > 0.0)
            height = min(height, lerp(height, to, saturate(shape.x * 8.0)));
        height = min(height + hole * press.rim * shape.y, max(height, rim_most * untouched));
        packed = max(packed, max(shape.x, rim_packs * shape.y) * saturate(hole / 0.01));
    }
    step.cells[wrapped(cell)] = cellOf(int(round(max(height, -untouched) * units_per_meter)), packed);
}

// The share of what is too steep that goes to each cell beside, a step.
static const float slide_share = 0.11;
// What slides a way this high, m, is loose again.
static const float loosened_by = 0.01;

// How much `from` gives `to`, in units, `apart` cells away. The same whichever of the two asks.
int given(uint from, uint to, float apart)
{
    Step* step = constants.step;
    float down = float(heightUnits(from) - heightUnits(to));
    float steepest = lerp(step.slide, step.packed_slide, packedOf(from)) * apart * step.cell_size * units_per_meter;
    float excess = down - steepest;
    if (excess <= 0.0)
        return 0;
    // By the least that may lie there, as that needs no image.
    float there = step.depth * (1.0 - step.unevenness) * units_per_meter + float(heightUnits(from));
    return int(min(excess * slide_share / apart, max(there, 0.0) * 0.125));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void slide(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 in_tile;
    int2 cell = cellOfThread(group, thread, job, in_tile);
    uint own = load(cell);
    int gained = 0;
    int lost = 0;
    for (int z = -1; z <= 1; z++)
    {
        for (int x = -1; x <= 1; x++)
        {
            if (x == 0 && z == 0)
                continue;
            int2 beside = in_tile + int2(x, z);
            // Tiles at rest neither give nor take.
            int2 tile = int2(beside.x < 0 ? -1 : (beside.x >= tile_cells ? 1 : 0), beside.y < 0 ? -1 : (beside.y >= tile_cells ? 1 : 0));
            if (any(tile != 0))
            {
                int bit = (tile.y + 1) * 3 + tile.x + 1;
                bit -= bit > 4 ? 1 : 0;
                if ((job.sliding >> bit & 1) == 0)
                    continue;
            }
            uint other = load(cell + int2(x, z));
            float apart = x != 0 && z != 0 ? 1.41421356 : 1.0;
            gained += given(other, own, apart);
            lost += given(own, other, apart);
        }
    }
    float packed = packedOf(own) * saturate(1.0 - float(gained) / (loosened_by * units_per_meter));
    constants.step.next_cells[wrapped(cell)] = gained == 0 && lost == 0 ? own : cellOf(heightUnits(own) + gained - lost, packed);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void keep(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 in_tile;
    uint index = wrapped(cellOfThread(group, thread, job, in_tile));
    constants.step.cells[index] = constants.step.next_cells[index];
}

groupshared uint any_touched;

// Notes for the block of `cell`, a group's, whether any of its threads found something. All of its threads must call it.
void noteTouched(bool found, int2 cell, uint3 thread, bool starts)
{
    if (thread.x + thread.y == 0)
        any_touched = 0;
    GroupMemoryBarrierWithGroupSync();
    if (found)
        InterlockedOr(any_touched, 1);
    GroupMemoryBarrierWithGroupSync();
    if (thread.x + thread.y != 0)
        return;
    int2 block = pixelOf(cell) / group_cells;
    int index = block.y * constants.step.tiles.x * groups_per_side + block.x;
    if (starts)
        constants.step.touched[index] = any_touched;
    else if (any_touched != 0)
        constants.step.touched[index] = 1;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void publish(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 in_tile;
    int2 cell = cellOfThread(group, thread, job, in_tile);
    float around[9];
    // Of the cells next to the block, too, which are blended in at its edges.
    uint any = 0;
    for (int i = 0; i < 9; i++)
    {
        uint beside = load(cell + int2(i % 3 - 1, i / 3 - 1));
        any |= beside;
        around[i] = heightOf(beside);
    }
    noteTouched(any != 0, cell, thread, true);
    float2 slope = float2(
        around[2] - around[0] + 2.0 * (around[5] - around[3]) + around[8] - around[6],
        around[6] - around[0] + 2.0 * (around[7] - around[1]) + around[8] - around[2]) / (8.0 * constants.step.cell_size);
    targets[target_drawn][pixelOf(cell)] = float4(around[4], packedOf(load(cell)), slope);
}

// How far away, in cells, what may stand in the light is looked for.
static const int looks[] = { 1, 2, 3, 5, 8, 12, 18, 27 };

// A lower one keeps no light out that would be missed.
static const float horizon_seen = 0.03;

float horizonAlong(int2 cell, int2 direction, float height)
{
    float steepest = 0.0;
    float apart = all(direction != 0) ? 1.41421356 : 1.0;
    for (int i = 0; i < 8; i++)
        steepest = max(steepest, (heightOf(load(cell + direction * looks[i])) - height) / (float(looks[i]) * apart));
    steepest /= constants.step.cell_size;
    return steepest / sqrt(1.0 + steepest * steepest);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void shadow(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 in_tile;
    int2 cell = cellOfThread(group, thread, job, in_tile);
    float height = heightOf(load(cell));
    int2 pixel = pixelOf(cell);
    float4 even = float4(
        horizonAlong(cell, int2(1, 0), height), horizonAlong(cell, int2(0, 1), height),
        horizonAlong(cell, int2(-1, 0), height), horizonAlong(cell, int2(0, -1), height));
    float4 odd = float4(
        horizonAlong(cell, int2(1, 1), height), horizonAlong(cell, int2(-1, 1), height),
        horizonAlong(cell, int2(-1, -1), height), horizonAlong(cell, int2(1, -1), height));
    horizons[0][pixel] = even;
    horizons[1][pixel] = odd;
    noteTouched(any(max(even, odd) > horizon_seen), cell, thread, false);
}

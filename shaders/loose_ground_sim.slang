// Presses into loose ground, lets it slide where it is too steep, and makes
// the images it is drawn with. A height per cell over what lies untouched,
// in whole numbers, so that what one cell gives the next one gets to the last
// bit. Runs only over tiles that have work (`LooseGroundTiles`).

import scene;
import loose_ground;
import ousia_spread;
import ousia_torn;

static const int group_cells = block_cells;

// Must match `Job` in src/renderer/LooseGroundTiles.zig.
struct Job
{
    uint sheet;
    uint slot;
    uint2 part;
    float cell_size;
    uint first_press;
    uint press_count;
    uint reset;
    // By `neighbors` in src/renderer/LooseGround.zig, or `no_slot`.
    uint around[8];
    uint sliding;
    float fill;
    uint jumps;
    uint arrives;
};

// Must match `GpuPress` in src/renderer/vulkan/LooseGroundSim.zig.
struct Press
{
    // World m.
    float3 at;
    float half_width;
    // Where its length points.
    float2 along;
    float half_length;
    float share;
    float depth;
    float rim;
    // As `Step.laid` was when it was made.
    float laid;
    uint shape;
    // 1 for what goes as far up and down as to its sides.
    uint ball;
    // 1 more than its place in `Step.spreads`, or 0, and how large the cells there are, m.
    uint spread;
    float spread_cell;
    // How far over `at` its underside is at its back and front end, m.
    float2 over;
    // How much what is round it gets packed.
    float packs;
    // How much its floor rises along its length, m for each m.
    float climbs;
    // The same toward its right.
    float leans;
    // How far its outline is torn, m, and how much it leaves behind where that is the most.
    float ragged;
    float leaves;
};

// Must match `Sample` in src/renderer/LooseGround.zig.
struct Sample
{
    // Its height and how far inside it is.
    uint floor_;
    // How far the next step down is, and how deep, and the same of the next deep ledge.
    uint step_;
    uint cliff;
    uint light;
    // What it goes round to there, and in the lower half how much of the light is from that.
    uint light_beside;
    // In the upper half where the ground is cut off by its other line.
    uint beside;
};

// Must match `Step` in src/renderer/vulkan/LooseGroundSim.zig.
struct Step
{
    LooseBed bed;
    float laid;
    // The steepest it lies, as height over length.
    float slide;
    float packed_slide;
    // Slots in `textures` of the floors' baked light, as `DrawConstants` has them; 0 means none.
    uint light;
    uint sky_color;
    uint sky_direction;
    // Slot in `textures` of what is in the way of balls; 0 for none.
    uint spreads;
    // How much of the way to what the cells hold is gone this frame.
    float eased;
    Sample* samples;
    // Four to a number, 255 for `share_most`.
    uint* sample_shares;
    uint* cells;
    uint* next_cells;
    // What is drawn of them.
    uint* shown;
    Press* presses;
    uint* press_indices;
    uint* shapes;
    // Per block of `block_cells` by as many cells, whether it is to be drawn as anything but untouched.
    uint* touched;
    // By slot.
    LooseLaid* laid_by_tile;
    // How many cells along each side have one texel of shade: 1 or 2.
    int shade_cells;
    uint padding;
};

struct Constants
{
    Step* step;
    Job* jobs;
};

[[vk::push_constant]]
ConstantBuffer<Constants> constants;

// In the order of `Image` in src/renderer/vulkan/LooseGroundImages.zig.
[[vk::binding(0, 1)]]
[format("rgba16f")]
RWTexture2D<float4> floors;
[[vk::binding(1, 1)]]
[format("r16f")]
RWTexture2D<float> shares;
[[vk::binding(2, 1)]]
[format("rgba16f")]
RWTexture2D<float4> cliffs;
[[vk::binding(3, 1)]]
[format("r11f_g11f_b10f")]
RWTexture2D<float3> light;
[[vk::binding(4, 1)]]
[format("r11f_g11f_b10f")]
RWTexture2D<float3> sky_color;
[[vk::binding(5, 1)]]
[format("rgba8")]
RWTexture2D<float4> sky_direction;
[[vk::binding(6, 1)]]
[format("rgba16f")]
RWTexture2D<float4> drawn;
// The sines of `Relief`.
[[vk::binding(7, 1)]]
[format("rgba8")]
RWTexture2D<float4> even_horizons;
[[vk::binding(8, 1)]]
[format("rgba8")]
RWTexture2D<float4> odd_horizons;
[[vk::binding(9, 1)]]
[format("r11f_g11f_b10f")]
RWTexture2D<float3> lamps;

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

// Which of `Job.around` lies over that edge, along x and z; not for `int2(0, 0)`.
int besideAt(int2 over)
{
    int index = (over.y + 1) * 3 + over.x + 1;
    return index > 4 ? index - 1 : index;
}

// Where a cell of the job's tile or up to a tile past its edges is kept; `no_slot` for one that is nowhere.
uint placeOf(Job job, int2 cell)
{
    int2 over = int2(cell.x < 0 ? -1 : (cell.x >= tile_cells ? 1 : 0), cell.y < 0 ? -1 : (cell.y >= tile_cells ? 1 : 0));
    uint slot = all(over == 0) ? job.slot : job.around[besideAt(over)];
    if (slot == no_slot)
        return no_slot;
    cell -= over * tile_cells;
    return slot * uint(tile_cells * tile_cells) + uint(cell.y * tile_cells + cell.x);
}

uint load(Job job, int2 cell)
{
    uint place = placeOf(job, cell);
    return place == no_slot ? 0 : constants.step.cells[place];
}

uint loadShown(Job job, int2 cell)
{
    uint place = placeOf(job, cell);
    return place == no_slot ? 0 : constants.step.shown[place];
}

// How much more was laid on the job's tile than on the one that has `cell`, m.
float aheadOf(Job job, int2 cell)
{
    uint place = placeOf(job, cell);
    if (place == no_slot)
        return 0.0;
    return constants.step.laid_by_tile[job.slot].cells - constants.step.laid_by_tile[place / uint(tile_cells * tile_cells)].cells;
}

// How high `cell` is drawn once as much was laid on it as on the job's tile, of which `reaches` gets there. The tiles are
// given that in turns, so what is read over an edge would be a step there.
float shownHeight(Job job, int2 cell, float reaches)
{
    float height = heightOf(loadShown(job, cell));
    return reaches == 0.0 ? height : heightUnder(height, aheadOf(job, cell) * reaches);
}

// Whether any tile around the job's was given more or less than it.
bool anyAhead(Job job)
{
    bool any_ahead = false;
    for (int i = 0; i < 8; i++)
        if (job.around[i] != no_slot && constants.step.laid_by_tile[job.around[i]].cells != constants.step.laid_by_tile[job.slot].cells)
            any_ahead = true;
    return any_ahead;
}

// How much of what is laid in the open gets to the job's `cell`, or 0 where no `shownHeight` asks for it.
float reachesTo(Job job, int2 cell)
{
    if (!anyAhead(job))
        return 0.0;
    LooseBed bed = constants.step.bed;
    float size = float(sheet_side - 3) * bed.spacing;
    return laidShare(bed, untouchedAt(bed, job.sheet, clamp(localOf(job, cell), 0.0, size), float2(1.0)).depth);
}

// Dispatched with a tile per group along x and its parts along y. The cell of this thread in its tile.
int2 cellOfThread(uint3 group, uint3 thread, out Job job)
{
    job = constants.jobs[group.x];
    int part = int(group.y);
    return int2(part % blocks_per_side, part / blocks_per_side) * group_cells + int2(thread.xy);
}

// The middle of the job's `cell`, m from the corner of its sheet.
float2 localOf(Job job, int2 cell)
{
    return (float2(int2(job.part) * tile_cells + cell) + 0.5) * job.cell_size;
}

// The most a spot can have, of what lies in the open. Must match `share_most` in src/renderer/LooseGround.zig.
static const float share_most = 2.0;

static const int groups_per_sheet = 3;

// The baked light in `slot`, as smooth as the floors have it up close, or shadows would
// have other edges on what lies on them.
float3 smoothLight(uint slot, float2 uv)
{
    float2 size;
    textures[slot].GetDimensions(size.x, size.y);
    return cubicRead(slot, uv, 1.0 / size, 0.0);
}

// The same at `sample`, whose floor has it at `uv`, with what it goes round to.
float3 lightRound(uint slot, Sample sample, float2 uv)
{
    float3 own = smoothLight(slot, uv);
    float share = unpackHalf2x16ToFloat(sample.beside).x;
    if (share <= 0.0)
        return own;
    return max(lerp(own, smoothLight(slot, unpackUnorm2x16ToFloat(sample.light_beside)), share), 0.0);
}

// Puts the floors, and the light on them, where they can be read blended. Dispatched with a sheet per group along x and its parts along y.
[shader("compute")]
[numthreads(8, 8, 1)]
void lay(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Step* step = constants.step;
    int2 at = int2(int(group.y) % groups_per_sheet, int(group.y) / groups_per_sheet) * 8 + int2(thread.xy);
    if (any(at >= sheet_side))
        return;
    uint index = group.x * uint(sheet_side * sheet_side) + uint(at.y * sheet_side + at.x);
    int2 pixel = int2(group.x % uint(sheets_per_row), group.x / uint(sheets_per_row)) * sheet_side + at;
    Sample sample = step.samples[index];
    floors[pixel] = float4(unpackHalf2x16ToFloat(sample.floor_), unpackHalf2x16ToFloat(sample.step_));
    cliffs[pixel] = float4(unpackHalf2x16ToFloat(sample.cliff), unpackHalf2x16ToFloat(sample.beside).y, 0.0);
    shares[pixel] = float(step.sample_shares[index >> 2] >> ((index & 3) * 8) & 0xff) / 255.0 * share_most;
    float2 uv = unpackUnorm2x16ToFloat(sample.light);
    if (step.light != 0)
        light[pixel] = lightRound(step.light & 0xffff, sample, uv);
    if (step.light >> 16 != 0)
        lamps[pixel] = lightRound(step.light >> 16, sample, uv);
    if (step.sky_color == 0)
        return;
    sky_color[pixel] = lightRound(step.sky_color, sample, uv);
    sky_direction[pixel] = textures[step.sky_direction].SampleLevel(clamp_sampler, uv, 0.0);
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

// Rims are at most as high as this share of the depth.
static const float rim_most = 0.8;
// A press reaches floors as much higher or lower as this, m, and for each m from its middle, as slopes are.
static const float press_reach = 0.06;
static const float press_slope = 0.9;
// Must match `press_height` in src/renderer/LooseGroundTiles.zig.
static const float press_height = 0.6;
// Where a ball is less wide than this share of its width, it does nothing.
static const float ball_least = 0.05;
// Of what lay there untouched, how much still has to for a ball to pile up more on it.
static const float ball_piles_from = 0.6;
// Nothing piles up where a ball is narrower than the first of these shares of its width, as what is thrown does not come
// down behind corners, and as much as in the open from the second on.
static const float2 ball_piles_wide = float2(0.6, 0.92);

// How much narrower `press`, a ball, is for a spot of a floor `from` its middle, m, by how far round it is to there.
float leftOfBall(Press press, float3 from)
{
    Step* step = constants.step;
    if (press.spread == 0 || step.spreads == 0)
        return 1.0;
    float away = length(from) / press.spread_cell;
    // Over the floor, as what is in it has nothing to say.
    SpreadAt at = spreadAt(press.spread - 1, from / press.spread_cell + float3(0.0, 1.0, 0.0));
    Texture2D image = textures[step.spreads];
    return spreadLeft(at, image.SampleLevel(clamp_sampler, at.below, 0.0).a, image.SampleLevel(clamp_sampler, at.above, 0.0).a, away);
}

// So near an edge that drops, m, what lies there is also open to what comes from below, past the edge by as much and
// so far under it; and how much of that is left right at the edge, and at the end of its reach.
static const float ball_edge_reach = 0.14;
static const float ball_edge_past = 0.16;
static const float ball_edge_under = 0.1;
static const float2 ball_edge_left = float2(1.0, 0.6);

// The same for a spot by an edge, `ledge` m from it, at `local` of the job's sheet: over the edge from below it would be a
// sharp turn, but what hangs there is in the way.
float leftPastEdge(Press press, float3 from, Job job, float2 local, float ledge)
{
    static const int2 ways[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
    LooseBed bed = constants.step.bed;
    float size = float(sheet_side - 3) * bed.spacing;
    float most = 0.0;
    for (int i = 0; i < 4; i++)
    {
        float2 past = ball_edge_past * float2(ways[i]);
        if (untouchedAt(bed, job.sheet, clamp(local + past, -bed.spacing, size + bed.spacing), float2(0.0)).isPastEdge())
            most = max(most, leftOfBall(press, from + float3(past.x, -ball_edge_under, past.y)));
    }
    return most * lerp(ball_edge_left.x, ball_edge_left.y, saturate(ledge / ball_edge_reach));
}

// What `cell` is once `fill` more was laid on it.
uint filled(uint cell, float fill)
{
    return cellOf(int(round(heightUnder(heightOf(cell), fill) * units_per_meter)), packedOf(cell) * packedUnder(fill));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void stamp(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 cell = cellOfThread(group, thread, job);
    Step* step = constants.step;
    float2 local = localOf(job, cell);
    LooseSpot spot = untouchedAt(step.bed, job.sheet, local, float2(1.0));
    float untouched = spot.depth;
    float reaches = laidShare(step.bed, untouched);
    uint before = job.reset != 0 ? 0 : load(job, cell);
    if (job.fill > 0.0 && before != 0)
        before = filled(before, job.fill * reaches);
    uint seen = job.reset != 0 ? 0 : loadShown(job, cell);
    if (job.fill > 0.0 && seen != 0)
        seen = filled(seen, job.fill * reaches);
    float height = heightOf(before);
    float packed = packedOf(before);
    // How much was laid by the last press. Each is pressed into what lay there then, and what came later lies on it, or a
    // tile made late would differ from one beside it that was there all along.
    float laid = job.reset != 0 ? 0.0 : step.laid;
    float3 at = float3(step.bed.sheets[job.sheet].corner + local, step.bed.sheets[job.sheet].base + spot.floor).xzy;
    for (uint i = 0; i < job.press_count; i++)
    {
        Press press = step.presses[step.press_indices[job.first_press + i]];
        float3 from = at - press.at;
        if (press.ragged > 0.0)
            from.xz += tornAside(at, press.ragged);
        float2 place = float2(from.x * press.along.y - from.z * press.along.x, dot(from.xz, press.along)) / float2(press.half_width, press.half_length);
        // How much of its width it has at the height of what lies here, and what is too low for it, m.
        float wide = 1.0;
        float under = 0.0;
        float piles = 1.0;
        if (press.ball != 0)
        {
            float narrowed = leftOfBall(press, from);
            float ledge = spot.offEdge();
            if (ledge < ball_edge_reach && press.spread != 0)
                narrowed = max(narrowed, leftPastEdge(press, from, job, local, ledge));
            piles = smoothstep(ball_piles_wide.x, ball_piles_wide.y, narrowed);
            float radius = min(press.half_width, press.half_length) * narrowed;
            if (radius < 1e-3)
                continue;
            place /= narrowed;
            float off = from.y < 0.0 ? max(-from.y - untouched, 0.0) : from.y;
            wide = sqrt(saturate(1.0 - off * off / (radius * radius)));
            if (wide < ball_least)
                continue;
            place /= wide;
            under = max(-from.y - sqrt(max(radius * radius - dot(from.xz, from.xz), 0.0)), 0.0);
        }
        // Floors above and below are not pressed.
        else if (abs(from.y - press.climbs * dot(from.xz, press.along) - press.leans * (from.x * press.along.y - from.z * press.along.x)) > min(press_reach + press_slope * length(from.xz), press_height))
            continue;
        if (any(abs(place) >= shape_reach))
            continue;
        if (press.laid > laid)
        {
            float fill = (press.laid - laid) * reaches;
            height = heightUnder(height, fill);
            packed *= packedUnder(fill);
            laid = press.laid;
        }
        // A ball is the weaker the farther off it is: that goes down far faster than how wide it is there.
        float force = wide * wide * wide * wide * wide;
        // Where the snow is gone, none is thrown up again.
        float left = saturate(1.0 + min(height, 0.0) / max(untouched, 1e-4));
        float then = min(1.0, press.depth / max(step.bed.depth, 1e-4));
        float goes = press.share * untouched * then * force;
        if (any(press.over != 0.0))
            goes = min(goes, untouched - (lerp(press.over.x, press.over.y, saturate(place.y * 0.5 + 0.5)) - from.y));
        if (press.leaves > 0.0)
            goes *= 1.0 - press.leaves * tornLeft(at);
        float hole = max(goes - (laid - press.laid) * reaches, 0.0);
        float2 shape = readShape(press.shape, place);
        float to = max(-hole * shape.x, under - untouched);
        if (shape.x > 0.0 && hole > 0.0)
            height = min(height, lerp(height, to, saturate(shape.x * 8.0)));
        // A blast in the hole of another one clears that, and piles up nothing in it.
        if (press.ball != 0)
            left = smoothstep(ball_piles_from, 1.0, left);
        // Nor where there is too little for a rim, which would only make it look deeper.
        left *= saturate((untouched - loose_thin) / (2.0 * loose_thin));
        // It piles up only what still lies over its bottom.
        float moved = clamp(untouched + height - (untouched - hole), 0.0, hole);
        float raised = min(height, 0.0) + moved * wide * press.rim * shape.y * left * piles;
        height = max(height, min(raised, rim_most * untouched));
        packed = max(packed, max(shape.x, press.packs * shape.y) * saturate(hole / 0.01));
    }
    float since = (step.laid - laid) * reaches;
    height = heightUnder(height, since);
    packed *= packedUnder(since);
    uint after = cellOf(int(round(max(height, -untouched) * units_per_meter)), packed);
    uint index = placeOf(job, cell);
    step.cells[index] = after;
    step.shown[index] = job.jumps != 0 ? after : seen;
}

// The share of what is too steep that goes to each cell beside, a step.
static const float slide_share = 0.11;
// What slides a way this high, m, is loose again.
static const float loosened_by = 0.01;

// How much `from` gives `to`, in units, `apart` cells away. The same whichever of the two asks.
int given(Job job, int2 at, uint from, uint to, float apart)
{
    Step* step = constants.step;
    float down = float(heightUnits(from) - heightUnits(to));
    float steepest = lerp(step.slide, step.packed_slide, packedOf(from)) * apart * job.cell_size * units_per_meter;
    float excess = down - steepest;
    if (excess <= 0.0)
        return 0;
    float there = untouchedAt(step.bed, job.sheet, localOf(job, at), float2(1.0)).depth * units_per_meter + float(heightUnits(from));
    return int(min(excess * slide_share / apart, max(there, 0.0) * 0.125));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void slide(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 cell = cellOfThread(group, thread, job);
    uint own = load(job, cell);
    int gained = 0;
    int lost = 0;
    for (int z = -1; z <= 1; z++)
    {
        for (int x = -1; x <= 1; x++)
        {
            if (x == 0 && z == 0)
                continue;
            int2 beside = cell + int2(x, z);
            // Tiles at rest neither give nor take.
            int2 over = int2(beside.x < 0 ? -1 : (beside.x >= tile_cells ? 1 : 0), beside.y < 0 ? -1 : (beside.y >= tile_cells ? 1 : 0));
            if (any(over != 0) && (job.sliding >> besideAt(over) & 1) == 0)
                continue;
            uint other = load(job, beside);
            float apart = x != 0 && z != 0 ? 1.41421356 : 1.0;
            gained += given(job, beside, other, own, apart);
            lost += given(job, cell, own, other, apart);
        }
    }
    float packed = packedOf(own) * saturate(1.0 - float(gained) / (loosened_by * units_per_meter));
    constants.step.next_cells[placeOf(job, cell)] = gained == 0 && lost == 0 ? own : cellOf(heightUnits(own) + gained - lost, packed);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void keep(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 cell = cellOfThread(group, thread, job);
    uint index = placeOf(job, cell);
    constants.step.cells[index] = constants.step.next_cells[index];
}

// What was there gives way to what the cells hold over a moment, as nothing in the world jumps.
[shader("compute")]
[numthreads(8, 8, 1)]
void ease(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 cell = cellOfThread(group, thread, job);
    Step* step = constants.step;
    uint index = placeOf(job, cell);
    uint to = step.cells[index];
    uint from = step.shown[index];
    if (from == to)
        return;
    int went = int(round(float(heightUnits(to) - heightUnits(from)) * step.eased));
    step.shown[index] = job.arrives != 0 ? to : cellOf(heightUnits(from) + went, lerp(packedOf(from), packedOf(to), step.eased));
}

groupshared uint any_found;

// Whether any thread of the group found something. All of them must call it.
bool anyOfGroup(bool found, uint3 thread)
{
    if (thread.x + thread.y == 0)
        any_found = 0;
    GroupMemoryBarrierWithGroupSync();
    if (found)
        InterlockedOr(any_found, 1);
    GroupMemoryBarrierWithGroupSync();
    return any_found != 0;
}

// Where `Step.touched` has `block` of the tile in `slot`.
uint touchedPlace(uint slot, int2 block)
{
    return slot * uint(blocks_per_side * blocks_per_side) + uint(block.y * blocks_per_side + block.x);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void mark(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 cell = cellOfThread(group, thread, job);
    // Of the cells next to the block, too, which are blended in at its edges.
    uint any = 0;
    for (int i = 0; i < 9; i++)
        any |= load(job, cell + int2(i % 3 - 1, i / 3 - 1)) | loadShown(job, cell + int2(i % 3 - 1, i / 3 - 1));
    bool touched = anyOfGroup(any != 0, thread);
    if (thread.x + thread.y == 0)
        constants.step.touched[touchedPlace(job.slot, cell / block_cells)] = uint(touched);
}

// The groups along each side of a tile's place in the images, which goes past its edges.
static const int groups_per_slot = 5;

// As `cellOfThread`, for all of its place; false for one past that.
bool cellOfPlace(uint3 group, uint3 thread, out Job job, out int2 cell, out int2 pixel)
{
    job = constants.jobs[group.x];
    int2 at = int2(int(group.y) % groups_per_slot, int(group.y) / groups_per_slot) * 8 + int2(thread.xy);
    cell = at - slot_edge;
    pixel = slotCorner(job.slot, slot_side) + at;
    return all(at < slot_side);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void publish(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 cell;
    int2 pixel;
    if (!cellOfPlace(group, thread, job, cell, pixel))
        return;
    float reaches = reachesTo(job, cell);
    float around[9];
    for (int i = 0; i < 9; i++)
        around[i] = shownHeight(job, cell + int2(i % 3 - 1, i / 3 - 1), reaches);
    float2 slope = float2(
        around[2] - around[0] + 2.0 * (around[5] - around[3]) + around[8] - around[6],
        around[6] - around[0] + 2.0 * (around[7] - around[1]) + around[8] - around[2]) / (8.0 * job.cell_size);
    drawn[pixel] = float4(around[4], packedOf(loadShown(job, cell)) * packedUnder(aheadOf(job, cell) * reaches), slope);
}

// How far away, in cells, what may stand in the light is looked for: at most as far as the tiles beside it go.
static const int looks_far = 27;
static const int looks[] = { 1, 2, 3, 5, 8, 12, 18, looks_far };

// A lower one keeps no light out that would be missed.
static const float horizon_seen = 0.03;

// How high the ground stands along `direction` from the middle of a texel of shade whose lowest cell is `cell`, as a sine.
float horizonAlong(Job job, int2 cell, int2 direction, float height, float reaches)
{
    int cells = constants.step.shade_cells;
    // The middle of two by two cells is a corner of each: from there, the one that lies toward `direction`, or to its left.
    int2 toward = int2(direction.x == 0 ? direction.y : direction.x, direction.y == 0 ? -direction.x : direction.y);
    int2 from = cell + (cells - 1) * int2(toward > 0);
    float over = 0.5 * float(cells - 1);
    float steepest = 0.0;
    for (int i = 0; i < 8; i++)
        steepest = max(steepest, (shownHeight(job, from + direction * looks[i], reaches) - height) / (float(looks[i]) + over));
    steepest /= job.cell_size * (all(direction != 0) ? 1.41421356 : 1.0);
    return steepest / sqrt(1.0 + steepest * steepest);
}

// Whether anything was pressed in or piled up in `block`, which may lie up to a tile past the edges of the job's.
bool isTouched(Job job, int2 block)
{
    int2 over = int2(block.x < 0 ? -1 : (block.x >= blocks_per_side ? 1 : 0), block.y < 0 ? -1 : (block.y >= blocks_per_side ? 1 : 0));
    uint slot = all(over == 0) ? job.slot : job.around[besideAt(over)];
    return slot != no_slot && constants.step.touched[touchedPlace(slot, block - over * blocks_per_side)] != 0;
}

// Whether any thread of a group whose texels' cells start at `low` and end before `high` looks at what `isTouched`.
bool anySeen(Job job, int2 low, int2 high, uint3 thread)
{
    int2 first = max((low - looks_far + tile_cells) / block_cells - blocks_per_side, -blocks_per_side);
    int2 last = min((high + looks_far - 1 + tile_cells) / block_cells - blocks_per_side, 2 * blocks_per_side - 1);
    int2 across = last - first + 1;
    bool found = false;
    for (int i = int(thread.y * 8 + thread.x); i < across.x * across.y; i += 64)
        found = found || isTouched(job, first + int2(i % across.x, i / across.x));
    return anyOfGroup(found, thread);
}

// Dispatched with a tile per group along x and the parts of its place along y.
[shader("compute")]
[numthreads(8, 8, 1)]
void shadow(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job = constants.jobs[group.x];
    int cells = constants.step.shade_cells;
    int side = slotSide(cells);
    int groups = (side + 7) / 8;
    int2 first = int2(int(group.y) % groups, int(group.y) / groups) * 8;
    int2 low = (first - slot_edge) * cells;
    bool seen = anySeen(job, low, low + 8 * cells, thread) && job.reset == 0;
    int2 at = first + int2(thread.xy);
    if (any(at >= side))
        return;
    int2 pixel = slotCorner(job.slot, side) + at;
    if (!seen)
    {
        even_horizons[pixel] = float4(0.0);
        odd_horizons[pixel] = float4(0.0);
        return;
    }
    int2 cell = (at - slot_edge) * cells;
    float reaches = reachesTo(job, cell);
    float height = 0.0;
    for (int i = 0; i < cells * cells; i++)
        height += shownHeight(job, cell + int2(i % cells, i / cells), reaches) / float(cells * cells);
    even_horizons[pixel] = float4(
        horizonAlong(job, cell, int2(1, 0), height, reaches), horizonAlong(job, cell, int2(0, 1), height, reaches),
        horizonAlong(job, cell, int2(-1, 0), height, reaches), horizonAlong(job, cell, int2(0, -1), height, reaches));
    odd_horizons[pixel] = float4(
        horizonAlong(job, cell, int2(1, 1), height, reaches), horizonAlong(job, cell, int2(-1, 1), height, reaches),
        horizonAlong(job, cell, int2(-1, -1), height, reaches), horizonAlong(job, cell, int2(1, -1), height, reaches));
}

// Has blocks drawn that lie in the shade of something, though untouched themselves.
[shader("compute")]
[numthreads(8, 8, 1)]
void markShaded(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    Job job;
    int2 cell = cellOfThread(group, thread, job);
    uint index = touchedPlace(job.slot, cell / block_cells);
    int cells = constants.step.shade_cells;
    bool shaded = false;
    if (constants.step.touched[index] == 0 && all(cell % cells == 0))
    {
        int2 pixel = slotCorner(job.slot, slotSide(cells)) + slot_edge + cell / cells;
        // Those beside it are blended in, too.
        for (int i = 0; i < 9; i++)
        {
            int2 beside = pixel + int2(i % 3 - 1, i / 3 - 1);
            shaded = shaded || any(max(even_horizons[beside], odd_horizons[beside]) > horizon_seen);
        }
    }
    shaded = anyOfGroup(shaded, thread);
    if (shaded && thread.x + thread.y == 0)
        constants.step.touched[index] = 1;
}

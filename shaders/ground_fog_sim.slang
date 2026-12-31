// Ground fog moving over the ground, seen from above: a flat fluid, after
// Harris, "Fast Fluid Dynamics Simulation on the GPU" (GPU Gems, 2004). Each
// step carries the flow and the fog along the flow, adds what stirs them,
// then finds the pressure that makes the flow go round things and close
// behind them. Where nothing stirs it the fog eases back into a drifting
// pattern, which the flow draws out into wisps.

import scene;
import ousia_noise;

// Must match `Stirring` in src/renderer/vulkan/GroundFogSim.zig.
struct GroundFogStirrer
{
    // Where it was at the step's start and end, world x and z.
    float2 from;
    float2 to;
    float2 velocity;
    float radius;
    // How much of the fog it goes through, by height, 0 to 1.
    float share;
    // How much it opens the fog, from 0 for one that hardly moves; 1 at a run, and more beyond.
    float opening;
    float padding;
};

// Must match `GpuLight` in src/renderer/vulkan/GroundFogSim.zig: `GroundFog.Light`.
struct GroundFogBakedLight
{
    float3 ambient;
    float padding0;
    float3 sky_color;
    float padding1;
    float3 sky_direction;
    float padding2;
};

// Must match `Step` in src/renderer/vulkan/GroundFogSim.zig.
struct GroundFogStep
{
    // World x and z of the first cell's outer corner.
    float2 corner;
    // The fog's box, seen from above.
    float2 low;
    float2 high;
    // How far the resting pattern has drifted, m.
    float2 drifted;
    float cell_size;
    float seconds;
    // World height of the layer's middle, where its light is found.
    float middle;
    // Over which it fades out inside the box's sides, m.
    float side_fade;
    int2 cells;
    // The slot of `field_flow` in `textures`.
    uint flow;
    uint stirrer_count;
    uint light_count;
    uint has_walls;
    uint has_baked_light;
    uint has_sky;
    uint has_suns;
    uint sun_filter;
    GroundFogStirrer* stirrers;
    // `wall_` bits of four cells in each, the first in the low byte.
    uint* walls;
    GroundFogBakedLight* baked_light;
    Light* lights;
    SkyLight* sky;
    // One per shadow slot.
    SunShadow* suns;
    // For `Light.shadow`.
    LightShadow* light_shadows;
    uint light_shadow_filter;
    uint padding;
};

struct GroundFogSimConstants
{
    GroundFogStep* step;
};

[[vk::push_constant]]
ConstantBuffer<GroundFogSimConstants> constants;

// Must match `Field` in src/renderer/vulkan/GroundFogImages.zig.
// The flow, m/s, along x and z, how much fog there is, and how much there was a step before.
static const uint field_flow = 0;
// The flow before the pressure moved it, the fog carried along, and how much it is stirred.
static const uint field_carried = 1;
// Light for each `light_cells` by `light_cells` cells.
static const uint field_light = 2;
// How much fog there is after the last step and before it, as it is drawn, and its smaller copies.
static const uint field_drawn = 3;
static const uint drawn_levels = 5;
// Must match `Scalar` in src/renderer/vulkan/GroundFogImages.zig.
static const uint scalar_pressure = 0;
static const uint scalar_pressure_next = 1;
static const uint scalar_divergence = 2;

[[vk::binding(0, 1)]]
[format("rgba16f")]
RWTexture2D<float4> fields[field_drawn + drawn_levels];
[[vk::binding(1, 1)]]
[format("r32f")]
RWTexture2D<float> scalars[3];

// Must match `Walls` in src/renderer/vulkan/GroundFogSim.zig.
static const uint wall_here = 1;
static const uint wall_low_x = 2;
static const uint wall_high_x = 4;
static const uint wall_low_z = 8;
static const uint wall_high_z = 16;

// Must match `GroundFog.light_cells` in src/renderer/GroundFog.zig.
static const int light_cells = 8;

// How fast the flow slows down to the drift, per second.
static const float damping = 0.6;
// How fast a thing takes the flow along, thins the fog, and pushes it aside, per second.
static const float push = 20.0;
static const float thinning = 6.0;
static const float outflow = 10.0;
// Gives back the small curls that moving in steps smooths away. In cells
// wider than this, m, it would feed them faster than they slow down.
static const float confinement = 2.0;
static const float confined_cell_max = 0.5;
// How long the fog takes to come back, s.
static const float closing_seconds = 6.0;
// The least of the thickest fog that lies there at rest.
static const float resting_min = 0.25;
// Lets pressure out very slowly, so that it does not build up in a closed room.
static const float pressure_leak = 0.001;
// Must match `drift` in src/renderer/vulkan/GroundFogSim.zig, m/s.
static const float2 drift = float2(0.1, 0.06);

GroundFogStep* step()
{
    return constants.step;
}

uint wallsAt(int2 cell)
{
    if (step().has_walls == 0)
        return 0;
    uint index = uint(cell.y * step().cells.x + cell.x);
    return step().walls[index / 4] >> (index % 4 * 8) & 0xff;
}

float2 worldOf(int2 cell)
{
    return step().corner + (float2(cell) + 0.5) * step().cell_size;
}

bool isOutside(int2 cell)
{
    return any(cell < 0) || any(cell >= step().cells);
}

int2 inside(int2 cell)
{
    return clamp(cell, int2(0), step().cells - 1);
}

// The fog around `world` left alone, 0 to 1: patches a few metres wide, with smaller ones in them.
float restingFog(float2 world)
{
    float2 p = world - step().drifted;
    float patches = noiseAlways(p / 3.7) * 0.55 + noiseAlways(p / 1.6 + 31.7) * 0.3 + noiseAlways(p / 0.7 + 74.3) * 0.15;
    return lerp(resting_min, 1.0, smoothstep(0.25, 0.7, patches));
}

// How much `stirrer` stirs `world`: all over it, less and less just outside.
float stirredBy(GroundFogStirrer stirrer, float2 world)
{
    float2 way = stirrer.to - stirrer.from;
    float along = saturate(dot(world - stirrer.from, way) / max(dot(way, way), 1e-6));
    float away = length(world - stirrer.from - way * along);
    return stirrer.share * (1.0 - smoothstep(0.6, 1.3, away / stirrer.radius));
}

float curl(int2 cell)
{
    float2 low_x = fields[field_flow][inside(cell - int2(1, 0))].xy;
    float2 high_x = fields[field_flow][inside(cell + int2(1, 0))].xy;
    float2 low_z = fields[field_flow][inside(cell - int2(0, 1))].xy;
    float2 high_z = fields[field_flow][inside(cell + int2(0, 1))].xy;
    return (high_x.y - low_x.y - high_z.x + low_z.x) / (2.0 * step().cell_size);
}

// The speed that vorticity confinement adds in a second.
float2 confined(int2 cell)
{
    float2 slope = float2(abs(curl(cell + int2(1, 0))) - abs(curl(cell - int2(1, 0))), abs(curl(cell + int2(0, 1))) - abs(curl(cell - int2(0, 1))));
    float steepness = length(slope);
    if (steepness < 1e-3)
        return float2(0.0);
    float2 toward = slope / steepness;
    return confinement * min(step().cell_size, confined_cell_max) * curl(cell) * float2(toward.y, -toward.x);
}

// Fog at rest, before the first step.
[shader("compute")]
[numthreads(8, 8, 1)]
void settle(uint3 thread : SV_DispatchThreadID)
{
    int2 cell = int2(thread.xy);
    bool wall = (wallsAt(cell) & wall_here) != 0;
    float fog = restingFog(worldOf(cell));
    fields[field_flow][cell] = float4(wall ? float2(0.0) : drift, fog, fog);
    scalars[scalar_pressure][cell] = 0.0;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void carry(uint3 thread : SV_DispatchThreadID)
{
    int2 cell = int2(thread.xy);
    float seconds = step().seconds;
    float2 own = fields[field_flow][cell].xy;
    float2 from = float2(cell) + 0.5 - own * seconds / step().cell_size;
    float4 carried = textures[step().flow].SampleLevel(clamp_sampler, from / float2(step().cells), 0.0);
    if ((wallsAt(cell) & wall_here) != 0)
    {
        fields[field_carried][cell] = float4(0.0, 0.0, carried.z, 0.0);
        return;
    }
    float2 flow = drift + (carried.xy - drift) * exp(-damping * seconds) + confined(cell) * seconds;
    float2 world = worldOf(cell);
    float stirred = 0.0;
    for (uint i = 0; i < step().stirrer_count; i++)
    {
        GroundFogStirrer stirrer = step().stirrers[i];
        float share = stirredBy(stirrer, world);
        if (share <= 0.0)
            continue;
        flow = lerp(flow, stirrer.velocity, 1.0 - exp(-push * share * seconds));
        stirred = max(stirred, share * stirrer.opening);
    }
    fields[field_carried][cell] = float4(flow, carried.z, stirred);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void diverge(uint3 thread : SV_DispatchThreadID)
{
    int2 cell = int2(thread.xy);
    float x = fields[field_carried][inside(cell + int2(1, 0))].x - fields[field_carried][inside(cell - int2(1, 0))].x;
    float z = fields[field_carried][inside(cell + int2(0, 1))].y - fields[field_carried][inside(cell - int2(0, 1))].y;
    scalars[scalar_divergence][cell] = (x + z) / (2.0 * step().cell_size) - outflow * fields[field_carried][cell].w;
}

// The pressure in `cell` as one beside it with pressure `own` sees it: a wall
// pushes back as hard as it is pushed, and past the fog's sides the air is free.
float pressureBeside<let read : uint>(int2 cell, float own, bool wall)
{
    if (wall)
        return own;
    return isOutside(cell) ? 0.0 : scalars[read][cell];
}

// One step of Jacobi's method toward the pressure that evens out the divergence.
void relax<let read : uint, let write : uint>(int2 cell)
{
    uint walls = wallsAt(cell);
    float own = scalars[read][cell];
    float sum = pressureBeside<read>(cell - int2(1, 0), own, (walls & wall_low_x) != 0)
        + pressureBeside<read>(cell + int2(1, 0), own, (walls & wall_high_x) != 0)
        + pressureBeside<read>(cell - int2(0, 1), own, (walls & wall_low_z) != 0)
        + pressureBeside<read>(cell + int2(0, 1), own, (walls & wall_high_z) != 0);
    float size = step().cell_size;
    scalars[write][cell] = (sum - size * size * scalars[scalar_divergence][cell]) / (4.0 + pressure_leak);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void relaxThere(uint3 thread : SV_DispatchThreadID)
{
    relax<scalar_pressure, scalar_pressure_next>(int2(thread.xy));
}

[shader("compute")]
[numthreads(8, 8, 1)]
void relaxBack(uint3 thread : SV_DispatchThreadID)
{
    relax<scalar_pressure_next, scalar_pressure>(int2(thread.xy));
}

// The mean of the fog beside a wall's cell, so that a hole beside the wall
// has no rim of fog left in it; at rest inside the wall.
float fogInWall(int2 cell, uint walls, float resting)
{
    float sum = 0.0;
    float count = 0.0;
    static const int2 ways[4] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    static const uint bits[4] = { wall_low_x, wall_high_x, wall_low_z, wall_high_z };
    [ForceUnroll]
    for (uint i = 0; i < 4; i++)
    {
        if ((walls & bits[i]) != 0 || isOutside(cell + ways[i]))
            continue;
        sum += fields[field_carried][cell + ways[i]].z;
        count += 1.0;
    }
    return count > 0.0 ? sum / count : resting;
}

[shader("compute")]
[numthreads(8, 8, 1)]
void project(uint3 thread : SV_DispatchThreadID)
{
    int2 cell = int2(thread.xy);
    uint walls = wallsAt(cell);
    float4 carried = fields[field_carried][cell];
    float before = fields[field_flow][cell].z;
    float resting = restingFog(worldOf(cell));
    if ((walls & wall_here) != 0)
    {
        fields[field_flow][cell] = float4(0.0, 0.0, fogInWall(cell, walls, resting), before);
        return;
    }
    float own = scalars[scalar_pressure][cell];
    float2 slope = float2(
        pressureBeside<scalar_pressure>(cell + int2(1, 0), own, (walls & wall_high_x) != 0) - pressureBeside<scalar_pressure>(cell - int2(1, 0), own, (walls & wall_low_x) != 0),
        pressureBeside<scalar_pressure>(cell + int2(0, 1), own, (walls & wall_high_z) != 0) - pressureBeside<scalar_pressure>(cell - int2(0, 1), own, (walls & wall_low_z) != 0));
    float fog = carried.z * exp(-thinning * carried.w * step().seconds);
    fog = lerp(resting, fog, exp(-step().seconds / closing_seconds));
    fields[field_flow][cell] = float4(carried.xy - slope / (2.0 * step().cell_size), fog, before);
}

static const int tile = 16;
groupshared float2 halved[tile][tile];

// What is drawn, faded out toward the box's sides, and its smaller copies.
[shader("compute")]
[numthreads(tile, tile, 1)]
void shrink(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID)
{
    int2 corner = int2(group.xy) * tile;
    int2 at = int2(thread.xy);
    float2 world = worldOf(corner + at);
    float2 inward = min(world - step().low, step().high - world);
    float fade = smoothstep(0.0, step().side_fade, min(inward.x, inward.y));
    float2 fog = fields[field_flow][corner + at].zw * fade;
    fields[field_drawn][corner + at] = float4(fog, 0.0, 0.0);
    halved[at.y][at.x] = fog;
    [ForceUnroll]
    for (uint level = 1; level < drawn_levels; level++)
    {
        int width = tile >> level;
        GroupMemoryBarrierWithGroupSync();
        bool active = all(at < width);
        int2 child = at * 2;
        float2 mean = float2(0.0);
        if (active)
            mean = 0.25 * (halved[child.y][child.x] + halved[child.y][child.x + 1] + halved[child.y + 1][child.x] + halved[child.y + 1][child.x + 1]);
        GroupMemoryBarrierWithGroupSync();
        if (active)
        {
            halved[at.y][at.x] = mean;
            fields[field_drawn + level][(corner >> level) + at] = float4(mean, 0.0, 0.0);
        }
    }
}

// Fog sends light on evenly in every direction, so of a light's light, given
// as on a surface facing it, a sphere's mean arrives: a quarter.
static const float scattered = 0.25;

// The light the fog gets around the middle of a light cell.
[shader("compute")]
[numthreads(8, 8, 1)]
void gatherLight(uint3 thread : SV_DispatchThreadID)
{
    int2 cell = int2(thread.xy);
    int2 count = step().cells / light_cells;
    if (any(cell >= count))
        return;
    float size = step().cell_size * float(light_cells);
    float2 ground = step().corner + (float2(cell) + 0.5) * size;
    float3 world = float3(ground.x, step().middle, ground.y);

    float3 sum;
    if (step().has_baked_light != 0)
    {
        GroundFogBakedLight* baked = &step().baked_light[cell.y * count.x + cell.x];
        sum = baked.ambient;
        if (step().has_sky != 0)
            sum = sum * bakedKept(step().sky, dot(baked.sky_color, float3(1.0 / 3.0))) + baked.sky_color * skyRadiance(step().sky, baked.sky_direction) * step().sky.share;
    }
    else
        sum = meanOpenLight(step().sky, step().has_sky != 0, step().has_suns != 0);

    for (uint i = 0; i < step().light_count; i++)
    {
        Light light = step().lights[i];
        float3 direction;
        float distance_sq;
        // No nearer than the cell is wide, or a light passing its middle would make all of it flash.
        if (!reaches(light, world, direction, distance_sq))
            continue;
        // Fog has no face of its own, so it faces the light.
        float visibility = light.map_share;
        if (light.shadow != 0)
            visibility *= lightVisibility(&step().light_shadows[light.shadow - 1], world, direction, direction, step().light_shadow_filter, false);
        sum += scattered * visibility * receivedLight(light, direction, max(distance_sq, 0.25 * size * size), 1.0);
    }
    for (uint s = 0; step().has_suns != 0 && s < step().sky.sun_count; s++)
    {
        SkySun sun = step().sky.suns[s];
        if (sun.light.w == 0.0 || all(sun.light.rgb <= 0.0))
            continue;
        // Without what moves: its shadow is narrower than a cell and would make cells blink.
        float visibility = sunVisibility(&step().suns[uint(sun.light.w) - 1], world, sun.direction.xyz, 1.0, step().sun_filter, false);
        sum += scattered / 3.14159265358979 * visibility * sun.light.rgb;
    }
    fields[field_light][cell] = float4(sum, 1.0);
}

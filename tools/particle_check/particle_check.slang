// Runs the functions of `shaders/particle_model.slang`,
// `shaders/particle_collision.slang`, and `shaders/particle_weather.slang`
// over cases from Zig, compiled to C++ by `shaderc --cpp` for `particle_check.zig`.

import particle_model;
import particle_collision;
import particle_weather;

RWStructuredBuffer<ParticleState> particles;
RWStructuredBuffer<ParticleBurst> bursts;
RWStructuredBuffer<ParticleCounters> counters;
RWStructuredBuffer<float> depths;
RWStructuredBuffer<uint> results;
uniform ParticleBurst* burst_list;
uniform float* boundaries;
uniform ParticleCrossing* crossings;
uniform ParticleKind* kinds;
uniform ParticleWorld* world;
// What the entry point in use says.
uniform uint4 numbers;
uniform float3 motion;

// Steps each particle by gravity, drag, and seconds in `motion`; `results` says which died.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkStep(uint3 group : SV_GroupID)
{
    stepParticle(particles[group.x], motion.x, motion.y, motion.z);
    results[group.x] = isParticleDead(particles[group.x]) ? 1 : 0;
}

[shader("compute")]
[numthreads(1, 1, 1)]
void checkBorn(uint3 group : SV_GroupID)
{
    particles[group.x] = bornParticle(bursts[0], group.x);
}

[shader("compute")]
[numthreads(1, 1, 1)]
void checkSize(uint3 group : SV_GroupID)
{
    depths[group.x] = particleSize(particles[group.x]);
}

// The burst each particle is of, `numbers.x` of them in `burst_list`.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkBurst(uint3 group : SV_GroupID)
{
    results[group.x] = findParticleBurst(burst_list, numbers.x, group.x);
}

// `numbers.x` requested, at most `numbers.y` alive.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkPlan(uint3 group : SV_GroupID)
{
    planParticles(counters[group.x], numbers.x, numbers.y);
}

// The key of each depth in slot `numbers.x`.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkKey(uint3 group : SV_GroupID)
{
    results[group.x] = particleKey(numbers.x, depths[group.x]);
}

// The gap of each depth between `numbers.x` boundaries.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkGap(uint3 group : SV_GroupID)
{
    results[group.x] = particleGap(boundaries, numbers.x, depths[group.x]);
}

// Which of `numbers.x` crossings each particle crosses, its position being
// its middle in clip space and `motion` how far it extends.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkCrossing(uint3 group : SV_GroupID)
{
    results[group.x] = particleCrossing(crossings, numbers.x, particles[group.x].position, motion.xy);
}

// Where a path from each particle's position, as long as its velocity,
// first meets the world's first grid: how far along in its age, the normal
// in its velocity, and in `results` whether it does.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkTrace(uint3 group : SV_GroupID)
{
    PathEnd end = traceGrid(world.grids[0], particles[group.x].position, particles[group.x].velocity);
    particles[group.x].age = end.share;
    particles[group.x].velocity = end.normal;
    results[group.x] = end.hit ? 1 : 0;
}

// Moves each particle `numbers.x` times by `motion.z` seconds, the shapes the same way each time.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkCollide(uint3 group : SV_GroupID)
{
    for (uint i = 0; i < numbers.x; i++)
        stepCollidingParticle(particles[group.x], kinds[particleKind(particles[group.x])], *world, motion.z);
}

// Makes each particle one of weather, the `numbers.x`-th seed's.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkWeatherStart(uint3 group : SV_GroupID)
{
    startWeatherParticle(particles[group.x], kinds[particleKind(particles[group.x])], *world, numbers.x, group.x);
}

// Moves each `numbers.x` times by `motion.z` seconds.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkWeather(uint3 group : SV_GroupID)
{
    for (uint i = 0; i < numbers.x; i++)
        stepWeatherParticle(particles[group.x], kinds[particleKind(particles[group.x])], *world, motion.z);
}

// The share of each particle's alpha as seen from `motion`.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkWeatherShare(uint3 group : SV_GroupID)
{
    depths[group.x] = weatherShare(particles[group.x], kinds[particleKind(particles[group.x])], motion);
}

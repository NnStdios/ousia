// The pool of particles: each frame the living move, the dead give their
// slots back, and bursts take free slots. Slots are listed as alive or dead,
// so nothing is moved in memory. `ParticlePool` runs the passes in the order
// they are here, with a barrier between each.

import particle_model;
import particle_collision;
import particle_weather;

// Must match `Constants` in src/renderer/vulkan/ParticlePool.zig.
struct PoolConstants
{
    ParticleState* particles;
    // Slots free to take, the last first.
    uint* dead;
    // Slots of the living, last frame's and this frame's.
    uint* alive_before;
    uint* alive;
    ParticleCounters* counters;
    // Indirect dispatch groups for a pass over the living.
    uint* alive_groups;
    ParticleKind* kinds;
    ParticleBurst* bursts;
    // Only of the colliding passes.
    ParticleWorld* world;
    uint burst_count;
    // Particles all bursts ask for.
    uint requested;
    uint alive_max;
    // Slots in the pool.
    uint capacity;
    // How far the living move.
    float seconds;
};

[[vk::push_constant]]
ConstantBuffer<PoolConstants> pool;

void setAliveGroups(uint alive)
{
    pool.alive_groups[0] = (alive + particle_group_size - 1) / particle_group_size;
    pool.alive_groups[1] = 1;
    pool.alive_groups[2] = 1;
}

// Empties the pool.
[shader("compute")]
[numthreads(particle_group_size, 1, 1)]
void reset(uint3 thread : SV_DispatchThreadID)
{
    pool.dead[thread.x] = thread.x;
    if (thread.x != 0)
        return;
    ParticleCounters counters = {};
    counters.dead = pool.capacity;
    *pool.counters = counters;
    setAliveGroups(0);
}

// Moves a particle; without `Colliding` the whole search for what is around
// it is left out of the pass, so those that fly through it all pay nothing.
// Weather always collides.
void move<let Colliding : bool>(inout ParticleState particle, ParticleKind kind, float seconds)
{
    if (Colliding && kind.weather != 0)
        stepWeatherParticle(particle, kind, *pool.world, seconds);
    else if (Colliding && kind.collides != 0)
        stepCollidingParticle(particle, kind, *pool.world, seconds, kind.wind);
    else
        stepParticle(particle, kind.gravity, kind.drag, seconds, kind.wind);
}

void simulateOne<let Colliding : bool>(uint index)
{
    if (index >= pool.counters.alive)
        return;
    uint slot = pool.alive_before[index];
    ParticleState particle = pool.particles[slot];
    move<Colliding>(particle, pool.kinds[particleKind(particle)], pool.seconds);
    uint at;
    if (isParticleDead(particle))
    {
        InterlockedAdd(pool.counters.dead, 1, at);
        pool.dead[at] = slot;
        return;
    }
    pool.particles[slot] = particle;
    InterlockedAdd(pool.counters.survivors, 1, at);
    pool.alive[at] = slot;
}

// Moves the living, and sorts out who still lives.
[shader("compute")]
[numthreads(particle_group_size, 1, 1)]
void simulate(uint3 thread : SV_DispatchThreadID)
{
    simulateOne<false>(thread.x);
}

[shader("compute")]
[numthreads(particle_group_size, 1, 1)]
void simulateColliding(uint3 thread : SV_DispatchThreadID)
{
    simulateOne<true>(thread.x);
}

// Works out how many are born, and how many then live.
[shader("compute")]
[numthreads(1, 1, 1)]
void plan()
{
    ParticleCounters counters = *pool.counters;
    planParticles(counters, pool.requested, pool.alive_max);
    *pool.counters = counters;
    setAliveGroups(counters.alive);
}

void spawnOne<let Colliding : bool>(uint index)
{
    if (index >= pool.counters.accepted)
        return;
    ParticleBurst burst = pool.bursts[findParticleBurst(pool.bursts, pool.burst_count, index)];
    ParticleState particle = bornParticle(burst, index - burst.first);
    ParticleKind kind = pool.kinds[burst.kind];
    if (Colliding && kind.weather != 0)
        startWeatherParticle(particle, kind, *pool.world, burst.seed, index - burst.first);
    else
    {
        if (Colliding && kind.collides != 0)
            startBefore(particle, *pool.world, burst.origin);
        move<Colliding>(particle, kind, burst.seconds);
    }
    uint slot = pool.dead[pool.counters.dead_base - 1 - index];
    pool.particles[slot] = particle;
    pool.alive[pool.counters.alive_base + index] = slot;
}

// Bears particles as old as their burst is.
[shader("compute")]
[numthreads(particle_group_size, 1, 1)]
void spawn(uint3 thread : SV_DispatchThreadID)
{
    spawnOne<false>(thread.x);
}

[shader("compute")]
[numthreads(particle_group_size, 1, 1)]
void spawnColliding(uint3 thread : SV_DispatchThreadID)
{
    spawnOne<true>(thread.x);
}

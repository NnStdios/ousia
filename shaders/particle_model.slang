// How particles are born, move, look, and are ordered, as functions of plain
// data: no resources, atomics, or barriers, so that it also compiles to C++
// for `tools/particle_check`.

static const float tau = 6.28318530718;

// Particles each group of a compute pass over many takes.
public static const uint particle_group_size = 64;

// One particle. Must match `ParticleState` in src/renderer/vulkan/ParticlePool.zig.
public struct ParticleState
{
    public float3 position;
    // Seconds.
    public float age;
    public float3 velocity;
    public float lifetime;
    // Radians, and radians per second.
    public float rotation;
    public float spin;
    // Width at birth and at death, as half floats.
    public uint sizes;
    // Index among the frame's kinds in the low half, `particleKind`, and
    // `particle_resting`, `particle_hidden`, `particle_landed`, and `particle_standing`.
    public uint kind;
};

// Set in `ParticleState.kind` while a surface of the map holds it still.
public static const uint particle_resting = 1u << 31;
// Weather where something is between it and the sky: not drawn, and flies through everything.
public static const uint particle_hidden = 1u << 30;
// Once something that moves has held it still against itself: it does not
// turn any more, also when that has gone from under it.
public static const uint particle_landed = 1u << 29;
// Set with `particle_resting` for one that stands on a floor, and is not held by a wall.
public static const uint particle_standing = 1u << 28;

public uint particleKind(ParticleState particle)
{
    return particle.kind & 0xffff;
}

// What the living particles of a burst share. Must match `GpuKind` in
// src/renderer/vulkan/ParticleKinds.zig.
public struct ParticleKind
{
    public float4 color_start;
    public float4 color_end;
    public float gravity;
    public float drag;
    // Slot in `textures`.
    public uint texture;
    // 1 adds its light to what is behind, 0 covers it by its alpha.
    public uint additive;
    // 1 for particles that collide; the rest is only used then.
    public uint collides;
    // The share of its speed into a surface a particle leaves it with.
    public float bounce;
    // How much speed along a surface it loses for each m/s into or off it.
    public float friction;
    // Whether it is weather, and how it goes on: `weather_on` and the others
    // in `particle_weather.slang`, or 0. The rest up to `has_light` but for `wind` is only used for weather.
    public uint weather;
    // It is all round this place.
    public float3 center;
    public float reach;
    public float3 wind;
    // How long it lies where it landed, seconds; 0 for the rest of its life.
    public float landed_seconds;
    // Baked, but for the sky's.
    public float3 light;
    // 1 where anything is baked, suns that cast no shadows included.
    public uint has_light;
    // Before what is solid it fades over this, metres, or not with 0, by this exponent.
    public float fade_reach;
    public float fade_exponent;
    // How far before a wall it stops, of its width; with any, its picture ends at what is solid, too.
    public float standoff;
    // The share of its life over which it comes into sight.
    public float appear_share;
    // Drawn as long as the way it flies in this time, seconds; 0 for a square.
    public float streak_seconds;
    // How many times its size one gets while it fades where it landed.
    public float landed_growth;
    // 1 for those that the open sky lights.
    public uint lit;
    public float padding;
};

// Particles to be born; ranges are the least and the most. Must match
// `GpuBurst` in src/renderer/vulkan/ParticlePool.zig.
public struct ParticleBurst
{
    public float3 origin;
    // How many the bursts before it ask for.
    public uint first;
    public uint count;
    public uint kind;
    public uint seed;
    // Since it was played.
    public float seconds;
    public float2 lifetime;
    public float2 speed;
    public float2 start_radius;
    public float2 size_start;
    public float2 size_end;
    public float2 spin;
    // What all of them start with besides.
    public float3 velocity;
    // 0 goes as far up and down as to the sides, 1 only to the sides.
    public float flatness;
};

// How the pool is filled. Must match `Counters` in src/renderer/vulkan/ParticlePool.zig.
public struct ParticleCounters
{
    // In the alive list last written.
    public uint alive;
    // In the alive list being written.
    public uint survivors;
    // Free slots, in the dead list.
    public uint dead;
    // How many of the frame's bursts' are born, and where they go in the
    // alive list and are taken from in the dead one.
    public uint accepted;
    public uint alive_base;
    public uint dead_base;
    // Never born for want of room, since the pool was emptied.
    public uint dropped;
    // This frame's: drawn over every scene, and drawn before one they are nearer than.
    public uint visible;
    public uint misordered;
    public uint padding[3];
};

// PCG (Jarzynski and Olano, "Hash Functions for GPU Rendering"), its output from its state.
uint pcgOutput(uint state)
{
    uint word = ((state >> ((state >> 28) + 4)) ^ state) * 277803737u;
    return (word >> 22) ^ word;
}

uint pcgNext(uint state)
{
    return state * 747796405u + 2891336453u;
}

public struct ParticleRandom
{
    uint state;

    public __init(uint seed, uint index)
    {
        state = pcgOutput(pcgNext(seed)) + index;
    }

    // From 0 up to but not including 1.
    [mutating]
    public float next()
    {
        state = pcgNext(state);
        return float(pcgOutput(state) >> 8) * (1.0 / 16777216.0);
    }

    [mutating]
    public float pick(float2 range)
    {
        return range.x + (range.y - range.x) * next();
    }
};

// Which burst born particle `index` is of: the last whose `first` is not
// after it. Bursts hold at least one particle each.
public uint findParticleBurst(ParticleBurst* bursts, uint burst_count, uint index)
{
    uint low = 0;
    uint high = burst_count;
    while (high - low > 1)
    {
        uint middle = (low + high) / 2;
        if (bursts[middle].first <= index)
            low = middle;
        else
            high = middle;
    }
    return low;
}

// Particle `index` of `burst`, just born.
public ParticleState bornParticle(ParticleBurst burst, uint index)
{
    ParticleRandom random = ParticleRandom(burst.seed, index);
    float y = random.next() * 2.0 - 1.0;
    float angle = random.next() * tau;
    float ring = sqrt(max(1.0 - y * y, 0.0));
    float3 direction = float3(ring * cos(angle), y * (1.0 - burst.flatness), ring * sin(angle));
    ParticleState particle;
    particle.age = 0.0;
    particle.position = burst.origin + direction * random.pick(burst.start_radius);
    float spin = random.pick(burst.spin);
    particle.velocity = burst.velocity + direction * random.pick(burst.speed);
    particle.lifetime = random.pick(burst.lifetime);
    float size_start = random.pick(burst.size_start);
    float size_end = random.pick(burst.size_end);
    // Not `f32tof16`: it needs the 16-bit capabilities, which the device does not enable.
    particle.sizes = packHalf2x16(float2(size_start, size_end));
    particle.rotation = random.next() * tau;
    particle.spin = random.next() < 0.5 ? spin : -spin;
    particle.kind = burst.kind;
    return particle;
}

// How long a pull lasting `seconds` would last without `drag` to do as much:
// at most 1 / drag, so that what falls gets as fast in short steps as in long.
float slowedSeconds(float drag, float seconds)
{
    float slowing = drag * seconds;
    // Too little for 1 - exp to be exact, or to divide by.
    if (abs(slowing) < 1e-3)
        return seconds * (1.0 - 0.5 * slowing);
    return (1.0 - exp(-slowing)) / drag;
}

// All of a step but the move itself, in air that moves at `air`.
public void ageParticle(inout ParticleState particle, float gravity, float drag, float seconds, float3 air = float3(0.0))
{
    particle.age += seconds;
    particle.velocity = air + (particle.velocity - air) * exp(-drag * seconds);
    particle.velocity.y -= gravity * slowedSeconds(drag, seconds);
    particle.rotation += particle.spin * seconds;
}

public void stepParticle(inout ParticleState particle, float gravity, float drag, float seconds, float3 air = float3(0.0))
{
    ageParticle(particle, gravity, drag, seconds, air);
    particle.position += particle.velocity * seconds;
}

public bool isParticleDead(ParticleState particle)
{
    return particle.age >= particle.lifetime;
}

// Width and height, metres.
public float particleSize(ParticleState particle)
{
    float2 sizes = unpackHalf2x16ToFloat(particle.sizes);
    return lerp(sizes.x, sizes.y, particle.age / particle.lifetime);
}

// The last part of a life of weather, in which it vanishes, and all that is left to one that landed.
public static const float vanishing = 0.25;

// How many times its size a particle is drawn, by how long ago it landed.
public float landedGrowth(ParticleState particle, ParticleKind kind)
{
    if (kind.landed_seconds <= 0.0 || (particle.kind & (particle_resting | particle_landed)) == 0)
        return 1.0;
    float gone = saturate(1.0 - (1.0 - particle.age / particle.lifetime) / vanishing);
    // Fast at first, as what splashes.
    return lerp(1.0, kind.landed_growth, sqrt(gone));
}

// Half of the way it is drawn along, metres, from its front to its middle; nothing for a square, and for one that landed.
public float3 particleStreak(ParticleState particle, ParticleKind kind)
{
    bool is_still = (particle.kind & (particle_resting | particle_landed)) != 0;
    return is_still ? float3(0.0) : -0.5 * kind.streak_seconds * particle.velocity;
}

// The middle of what is drawn: one at rest on a floor stands on it.
public float3 particleMiddle(ParticleState particle)
{
    float raised = (particle.kind & particle_standing) != 0 ? 0.5 * particleSize(particle) : 0.0;
    return particle.position + float3(0.0, raised, 0.0);
}

public float4 particleColor(ParticleState particle, ParticleKind kind)
{
    float lived = particle.age / particle.lifetime;
    float4 color = lerp(kind.color_start, kind.color_end, lived);
    if (kind.appear_share > 0.0)
        color.a *= smoothstep(0.0, kind.appear_share, lived);
    return color;
}

// How much of a particle's picture is not yet open while it comes into sight, 0 to 1: its thickest parts are first.
public float particleClosed(ParticleState particle, ParticleKind kind)
{
    return kind.appear_share > 0.0 ? 1.0 - smoothstep(0.0, kind.appear_share, particle.age / particle.lifetime) : 0.0;
}

// How far a particle turned any way reaches from its middle.
public float particleRadius(float size)
{
    return 0.70710678 * abs(size);
}

// Works out how many of the `requested` particles are born into a pool whose
// dead were just taken out, leaving at most `alive_max` alive.
public void planParticles(inout ParticleCounters counters, uint requested, uint alive_max)
{
    uint room = alive_max > counters.survivors ? alive_max - counters.survivors : 0;
    counters.accepted = min(requested, min(room, counters.dead));
    counters.dropped += requested - counters.accepted;
    counters.alive_base = counters.survivors;
    counters.dead_base = counters.dead;
    counters.alive = counters.survivors + counters.accepted;
    counters.dead -= counters.accepted;
    counters.survivors = 0;
    counters.visible = 0;
    counters.misordered = 0;
}

static const uint depth_key_bits = 20;
static const uint depth_key_max = (1u << depth_key_bits) - 1;
// Depths are told apart from here to 2^20 times as far, metres.
static const float depth_key_near = 0.01;

// Sorts particles by `slot`, and those of one slot far to near. `depth` is
// along the view direction, metres.
public uint particleKey(uint slot, float depth)
{
    float nearness = saturate(log2(max(depth, depth_key_near) / depth_key_near) / float(depth_key_bits));
    return (slot << depth_key_bits) | (depth_key_max - uint(nearness * float(depth_key_max)));
}

// Which gap between `boundaries`, depths far to near, something at `depth`
// is drawn in: gap i is before boundary i. At the same depth it is drawn after.
public uint particleGap(float* boundaries, uint boundary_count, float depth)
{
    uint low = 0;
    uint high = boundary_count;
    while (low < high)
    {
        uint middle = (low + high) / 2;
        if (boundaries[middle] >= depth)
            low = middle + 1;
        else
            high = middle;
    }
    return low;
}

// A group of transparent surfaces whose layers particles are drawn between:
// its box in normalised device x and y, and its depths, metres. Must match
// `Crossing` in src/renderer/vulkan/ParticleView.zig.
public struct ParticleCrossing
{
    public float2 low;
    public float2 high;
    public float near;
    public float far;
    public uint2 padding;
};

// Which of `crossings` a particle crosses, the one it covers most of the
// screen with if several; `count` when none. `clip` is its middle in clip
// space, w in z, and `reach` how far it extends there. It faces the camera,
// so it is all at one depth.
public uint particleCrossing(ParticleCrossing* crossings, uint count, float3 clip, float2 reach)
{
    uint best = count;
    float best_area = 0.0;
    for (uint i = 0; i < count; i++)
    {
        ParticleCrossing crossing = crossings[i];
        if (clip.z < crossing.near || clip.z > crossing.far)
            continue;
        float2 shared = min(clip.xy + reach, crossing.high * clip.z) - max(clip.xy - reach, crossing.low * clip.z);
        float area = shared.x * shared.y;
        if (any(shared <= 0.0) || area < best_area)
            continue;
        best = i;
        best_area = area;
    }
    return best;
}

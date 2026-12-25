// Particles that are always all round one place, such as snow round the
// view, as functions of plain data like `particle_model`. They live in a box
// round it, and one leaving on a side comes in on the other: how thick they
// are does not depend on how the place moves, and each stays where it is in
// the world. Nothing shows of that, as they fade toward the sides.

import particle_model;
import particle_collision;

// For `ParticleKind.weather`; must match `ParticleKinds.Weather.Course`.
// Those that die are born again.
public static const uint weather_on = 1;
// None is born again, and those alive age so fast that all are gone after `ending_seconds`.
public static const uint weather_ending = 2;
// None is left.
public static const uint weather_gone = 3;

// Must match `Weather.ending_seconds`.
static const float ending_seconds = 1.5;

// How far below the place the box starts, of its reach, as below is mostly
// ground. Must match `Weather.box`.
static const float reach_below = 0.4;
static const float reach_above = 0.6;
// How fast those that turn swing sideways, of the speed they fall at.
static const float swing = 0.35;

// How far ahead of a particle a surface it comes out of is looked for, metres:
// so far over the `skin` in which surfaces hold particles that it is also found
// by one moving nearly along it.
static const float solid_look_ahead = 0.2;

// Parts of a life in which one appears and vanishes.
static const float appearing = 0.12;
static const float vanishing = 0.25;
// Of the reach, from where on they fade sideways, and how far they do from the box's top and bottom.
static const float fading_from = 0.7;
static const float fading_height = 0.15;
// Metres from the eye nearer than which none are drawn, and from which on they are in full.
static const float eye_near = 0.3;
static const float eye_far = 1.2;

float3 boxLow(ParticleKind kind)
{
    return kind.center - kind.reach * float3(1.0, reach_below, 1.0);
}

float3 boxSize(ParticleKind kind)
{
    return kind.reach * float3(2.0, reach_below + reach_above, 2.0);
}

float fallSpeed(ParticleKind kind)
{
    return kind.drag > 0.0 ? kind.gravity / kind.drag : 0.0;
}

// Where it goes when nothing is in the way, but for swinging.
float3 weatherVelocity(ParticleKind kind)
{
    return kind.wind - float3(0.0, fallSpeed(kind), 0.0);
}

// Puts a particle at `position`, away from where it was.
void place(inout ParticleState particle, ParticleKind kind, ParticleWorld world, float3 position)
{
    particle.position = position;
    particle.velocity = weatherVelocity(kind);
    particle.kind = particleKind(particle);
    if (isCovered(world, position, particle.velocity))
        particle.kind |= particle_hidden;
}

float3 anywhere(ParticleKind kind, inout ParticleRandom random)
{
    float x = random.next();
    float y = random.next();
    float z = random.next();
    return boxLow(kind) + boxSize(kind) * float3(x, y, z);
}

// Makes a particle just born, the `index`-th of `seed`, one of weather
// that has long been going on.
public void startWeatherParticle(inout ParticleState particle, ParticleKind kind, ParticleWorld world, uint seed, uint index)
{
    ParticleRandom random = ParticleRandom(~seed, index);
    particle.age = particle.lifetime * random.next();
    place(particle, kind, world, anywhere(kind, random));
}

// Ages one that lies still so that it fades from as much as is seen of it to
// nothing in `landed_seconds`.
void ageLanded(inout ParticleState particle, ParticleKind kind, float seconds)
{
    float life = particle.age / particle.lifetime;
    float left = min(min(vanishing, 1.0 - life), vanishing * life / appearing);
    particle.age = particle.lifetime * (1.0 - left + vanishing * seconds / kind.landed_seconds);
}

public void stepWeatherParticle(inout ParticleState particle, ParticleKind kind, ParticleWorld world, float seconds)
{
    if (kind.weather == weather_gone)
    {
        particle.age = particle.lifetime;
        return;
    }
    if (kind.weather == weather_ending)
        particle.age += particle.lifetime * seconds / ending_seconds;
    if ((particle.kind & particle_hidden) != 0)
    {
        // What covers it covers all of this line.
        particle.age += seconds;
        particle.position += weatherVelocity(kind) * seconds;
    }
    else
    {
        float3 air = kind.wind;
        if (particle.spin != 0.0)
            air += swing * fallSpeed(kind) * float3(cos(particle.rotation), 0.0, sin(particle.rotation));
        float3 before = particle.position;
        stepCollidingParticle(particle, kind, world, seconds, air);
        float3 path = particle.position - before;
        float moved = length(path);
        // One that began in the map's solid parts, where none can be seen, would fall into the rooms below.
        if (moved > 0.0 && leavesSolid(world.grids[0], before, path * (1.0 + solid_look_ahead / moved)))
            particle.kind |= particle_hidden;
        if (kind.landed_seconds > 0.0 && (particle.kind & (particle_resting | particle_landed)) != 0)
            ageLanded(particle, kind, seconds);
    }
    if (isParticleDead(particle))
    {
        if (kind.weather != weather_on)
            return;
        ParticleRandom random = ParticleRandom(asuint(particle.position.x) ^ asuint(particle.position.y), asuint(particle.position.z));
        particle.age = fmod(particle.age, particle.lifetime);
        place(particle, kind, world, anywhere(kind, random));
        return;
    }
    float3 size = boxSize(kind);
    float3 boxes_off = floor((particle.position - boxLow(kind)) / size);
    if (any(boxes_off != 0.0))
        place(particle, kind, world, particle.position - boxes_off * size);
}

// How much of its alpha a particle of weather is drawn with, seen from `eye`.
public float weatherShare(ParticleState particle, ParticleKind kind, float3 eye)
{
    float life = particle.age / particle.lifetime;
    float share = smoothstep(0.0, appearing, life) * smoothstep(0.0, vanishing, 1.0 - life);
    float3 inside = (particle.position - boxLow(kind)) / boxSize(kind);
    share *= 1.0 - smoothstep(fading_from, 1.0, length(inside.xz * 2.0 - 1.0));
    share *= smoothstep(0.0, fading_height, min(inside.y, 1.0 - inside.y));
    return share * smoothstep(eye_near, eye_far, distance(particle.position, eye));
}

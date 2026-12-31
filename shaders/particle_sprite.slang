// Draws particles as camera-facing squares, six vertices each, in the order
// they were sorted into. Both blends are one draw: what is added to is what
// covers nothing.

import scene;
import glass;
import ground_fog;
import ground_fogs;
import particle_collision;
import particle_model;
import particle_weather;
import soft_edge;

// Must match `Constants` in src/renderer/vulkan/ParticlePass.zig.
struct ParticleDrawConstants
{
    ParticleState* particles;
    // Slots of those to draw, far to near.
    uint* visible;
    ParticleKind* kinds;
    Scene* scene;
    // Which of their fragments are drawn, between two layers peeled from
    // the transparent things they cross; see `Peel`.
    uint peel_farther;
    uint peel_nearer;
    // 1 when the target holds nothing over 1.
    uint saturates;
    // Slot in `textures` of the depth of what is solid, or 0, and what divided by it is metres.
    uint solid_depth;
    float solid_scale;
    // 1 with a `world`.
    uint has_world;
    // What particles collide with.
    ParticleWorld* world;
};

[[vk::push_constant]]
ConstantBuffer<ParticleDrawConstants> draw;

struct VertexOutput
{
    float4 position : SV_Position;
    float4 color : COLOR0;
    float2 uv : TEXCOORD0;
    nointerpolation uint texture : TEXCOORD1;
    nointerpolation uint additive : TEXCOORD2;
    nointerpolation float2 fade : TEXCOORD3;
    // One over how far the picture goes before something solid, of half its width, in
    // eight ways round its middle; `free` for all of it.
    nointerpolation float4 ends_a : TEXCOORD4;
    nointerpolation float4 ends_b : TEXCOORD5;
    // `particleClosed`.
    nointerpolation float closed : TEXCOORD6;
    float3 world : POSITION0;
};

static const uint way_count = 8;
// Of `ends`, for a way as far as to the corners.
static const float free = 0.70710678;
static const float end_nearest = 0.02;
// From how much of the way to what is solid it gets fainter, and where it is gone: a little before, as between
// two ways a wall is nearer than what they have.
static const float end_soft = 0.5;
static const float end_gone = 0.92;
// How much of a picture's thickness its thinner parts wait for as it opens.
static const float opening = 0.6;

// Two triangles counter-clockwise on screen, +Y up.
static const float2 corners[6] = {
    float2(-1.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
    float2(-1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0),
};

static const float pi = 3.14159265358979;
// What lies on something fades before it over this much of half its width: it is drawn that half in front of it.
static const float lying_fade = 0.9;

// `VertexOutput.ends` of a particle at `middle`, whose picture's half sides are `right` and `up` in the world.
void endsOf(ParticleKind kind, float3 middle, float3 right, float3 up, out float4 ends_a, out float4 ends_b)
{
    ends_a = float4(free);
    ends_b = float4(free);
    // Only of what is wide; `standoff` says so.
    if (draw.has_world == 0 || kind.collides == 0 || kind.standoff <= 0.0)
        return;
    ParticleWorld world = *draw.world;
    if (!nearsSolid(world, middle, length(right) / free))
        return;
    for (uint i = 0; i < way_count; i++)
    {
        float angle = float(i) * (2.0 * pi / float(way_count));
        float3 path = (cos(angle) * right + sin(angle) * up) / free;
        float end = free / max(freeShare(world, middle, path), end_nearest);
        if (i < 4)
            ends_a[i] = end;
        else
            ends_b[i - 4] = end;
    }
}

// How much of its picture is left at `uv` by what is solid.
float leftBySolid(VertexOutput input)
{
    if (all(input.ends_a <= free) && all(input.ends_b <= free))
        return 1.0;
    float2 at = float2(input.uv.x * 2.0 - 1.0, 1.0 - input.uv.y * 2.0);
    float way = frac(atan2(at.y, at.x) / (2.0 * pi) + 1.0) * float(way_count);
    uint first = uint(way) % way_count;
    uint next = (first + 1) % way_count;
    float ends[way_count] = { input.ends_a.x, input.ends_a.y, input.ends_a.z, input.ends_a.w, input.ends_b.x, input.ends_b.y, input.ends_b.z, input.ends_b.w };
    float end = lerp(ends[first], ends[next], frac(way));
    float left = 1.0 - smoothstep(end_soft, end_gone, length(at) * end);
    return lerp(1.0, left, smoothstep(free, 1.2 * free, end));
}

// Draws one that is `half_size` wide along `streak`, `particleStreak`, seen from `toward`, unless it flies straight at the eye.
void stretch(float3 streak, float3 toward, float half_size, inout float3 middle, inout float3 right, inout float3 up)
{
    middle += streak;
    float3 seen = streak - toward * dot(streak, toward);
    float along = length(seen);
    if (along < 1e-4)
        return;
    up = seen * (1.0 + half_size / along);
    right = cross(toward, seen / along) * half_size;
}

// The mean light on a small ball in the open. Suns casting no shadows are
// in what was baked, if anything was.
float3 openLight(ParticleKind kind)
{
    SkyLight* sky = draw.scene.sky;
    if (kind.has_light == 0)
        return meanOpenLight(sky, draw.scene.has_sky != 0, false);
    float3 light = kind.light;
    if (draw.scene.has_sky == 0)
        return light;
    light = light * sky.baked_through + sky.ambient.rgb * sky.share + sky.flash.rgb;
    for (uint i = 0; i < sky.sun_count; i++)
    {
        if (sky.suns[i].light.w != 0.0)
            light += sky.suns[i].light.rgb * (0.25 / pi);
    }
    return light;
}

[shader("vertex")]
VertexOutput vertexMain(uint vertex_index : SV_VulkanVertexID)
{
    ParticleState particle = draw.particles[draw.visible[vertex_index / 6]];
    ParticleKind kind = draw.kinds[particleKind(particle)];
    float2 corner = corners[vertex_index % 6];
    float half_size = particleSize(particle) * landedGrowth(particle, kind) * 0.5;
    float sine = sin(particle.rotation);
    float cosine = cos(particle.rotation);
    // The view matrix's columns are the camera's axes in world space.
    float4x4 view = draw.scene.view;
    float3 view_right = float3(view[0][0], view[1][0], view[2][0]);
    float3 view_up = float3(view[0][1], view[1][1], view[2][1]);
    float3 right = half_size * (cosine * view_right + sine * view_up);
    float3 up = half_size * (cosine * view_up - sine * view_right);
    float3 middle = particleMiddle(particle);
    // One held by a wall would be half in it, and is raised by half its size only from a floor.
    if ((particle.kind & particle_resting) != 0)
        middle += normalize(draw.scene.camera.xyz - particle.position) * half_size;
    float3 streak = particleStreak(particle, kind);
    if (any(streak != 0.0))
        stretch(streak, normalize(draw.scene.camera.xyz - particle.position), half_size, middle, right, up);
    float3 world = middle + right * corner.x + up * corner.y;
    float4 color = particleColor(particle, kind);
    if (kind.weather != 0)
        color.a *= weatherShare(particle, kind, draw.scene.camera.xyz);
    if (kind.lit != 0)
        color.rgb *= openLight(kind);
    VertexOutput output;
    output.position = mul(float4(world, 1.0), draw.scene.view_projection);
    output.color = float4(color.rgb * draw.scene.brightness, color.a);
    output.world = world;
    output.uv = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
    output.texture = kind.texture;
    output.additive = kind.additive;
    output.fade = float2(kind.fade_reach, kind.fade_exponent);
    // Lying on something it is half in it from most sides, however small it is, and would end there in a hard line.
    if ((particle.kind & (particle_resting | particle_landed)) != 0)
        output.fade = float2(max(kind.fade_reach, lying_fade * half_size), kind.fade_reach > 0.0 ? kind.fade_exponent : 1.0);
    output.closed = particleClosed(particle, kind);
    endsOf(kind, middle, right, up, output.ends_a, output.ends_b);
    return output;
}

float4 particleSample(VertexOutput input)
{
    float4 color = textures[NonUniformResourceIndex(input.texture)].Sample(clamp_sampler, input.uv);
    float thinner = opening * input.closed;
    color.a = max(color.a - thinner, 0.0) / (1.0 - thinner);
    color *= input.color;
    color.a *= leftBySolid(input);
    if (draw.solid_depth == 0 || input.fade.x <= 0.0)
        return color;
    float solid = textures[NonUniformResourceIndex(draw.solid_depth)].Load(int3(int2(input.position.xy), 0)).x;
    // Nothing is behind it where that is 0.
    if (solid > 0.0)
        color.a *= softEdge(draw.solid_scale / solid, draw.solid_scale / input.position.z, input.fade.x, input.fade.y);
    return color;
}

[shader("fragment")]
float4 fragmentMain(VertexOutput input) : SV_Target
{
    Peel peel = { draw.peel_farther, draw.peel_nearer, 0, 0 };
    if (!peelKeeps(peel, input.position))
        discard;
    float4 color = particleSample(input);
    // Blending clamps to such a target only after alpha is multiplied in here.
    if (draw.saturates != 0)
        color = saturate(color);
    float4 blended = float4(color.rgb * color.a, input.additive != 0 ? 0.0 : color.a);
    return groundFogOver(groundFogBeforeSprite(draw.scene, input.world), blended);
}

// For `Frame.Format.mask` targets: as much of 1 as the particle covers.
[shader("fragment")]
float4 fragmentMask(VertexOutput input) : SV_Target
{
    float coverage = particleSample(input).a;
    return float4(float3(coverage), input.additive != 0 ? 0.0 : coverage);
}

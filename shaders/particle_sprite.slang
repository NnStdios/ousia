// Draws particles as camera-facing squares, six vertices each, in the order
// they were sorted into. Both blends are one draw: what is added to is what
// covers nothing.

import scene;
import glass;
import ground_fog;
import ground_fogs;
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
    uint padding;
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
    float3 world : POSITION0;
};

// Two triangles counter-clockwise on screen, +Y up.
static const float2 corners[6] = {
    float2(-1.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
    float2(-1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0),
};

static const float pi = 3.14159265358979;

// The mean light on a small ball in the open. Suns casting no shadows are
// in what was baked, if anything was.
float3 weatherLight(ParticleKind kind)
{
    SkyLight* sky = draw.scene.sky;
    if (kind.has_light == 0)
        return meanOpenLight(sky, draw.scene.has_sky != 0, false);
    float3 light = kind.light;
    if (draw.scene.has_sky == 0)
        return light;
    light += sky.ambient.rgb;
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
    float2 half_extent = corner * particleSize(particle) * 0.5;
    float sine = sin(particle.rotation);
    float cosine = cos(particle.rotation);
    float2 turned = float2(half_extent.x * cosine - half_extent.y * sine, half_extent.x * sine + half_extent.y * cosine);
    // The view matrix's columns are the camera's axes in world space.
    float4x4 view = draw.scene.view;
    float3 right = float3(view[0][0], view[1][0], view[2][0]);
    float3 up = float3(view[0][1], view[1][1], view[2][1]);
    float3 world = particleMiddle(particle) + right * turned.x + up * turned.y;
    // One held by a wall would be half in it, and is raised by half its size only from a floor.
    if ((particle.kind & particle_resting) != 0)
        world += normalize(draw.scene.camera.xyz - particle.position) * 0.5 * particleSize(particle);
    float4 color = particleColor(particle, kind);
    if (kind.weather != 0)
    {
        color.a *= weatherShare(particle, kind, draw.scene.camera.xyz);
        // What covers is lit, as a small ball in the open; what adds is light itself.
        if (kind.additive == 0)
            color.rgb *= weatherLight(kind);
    }
    VertexOutput output;
    output.position = mul(float4(world, 1.0), draw.scene.view_projection);
    output.color = float4(color.rgb * draw.scene.brightness, color.a);
    output.world = world;
    output.uv = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
    output.texture = kind.texture;
    output.additive = kind.additive;
    output.fade = float2(kind.fade_reach, kind.fade_exponent);
    return output;
}

float4 particleSample(VertexOutput input)
{
    float4 color = textures[NonUniformResourceIndex(input.texture)].Sample(clamp_sampler, input.uv) * input.color;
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

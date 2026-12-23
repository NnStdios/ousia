// Runs `shaders/ground_fog.slang` over cases from Zig, compiled to C++ by
// `shaderc --cpp` for `ground_fog_check.zig`.

import ground_fog;

// Must match `Case` in ground_fog_check.zig.
struct Case
{
    float3 low;
    float density;
    float3 high;
    // 0 is even fog, 1 a smooth pattern with a hole in it.
    uint pattern;
    float3 origin;
    // How far along the ray to look, m.
    float end;
    // Unit length.
    float3 direction;
    uint steps;
    // How far along it to start, m.
    float start;
    float passed;
    float light;
    float padding;
};

RWStructuredBuffer<Case> cases;

struct Pattern : IGroundFogField
{
    uint pattern;

    float amount(float2 place, float width)
    {
        if (pattern == 0)
            return 1.0;
        float waves = 0.6 + 0.2 * sin(place.x * 0.9 + 1.0) * cos(place.y * 0.7) + 0.2 * sin(place.x * 0.31 - place.y * 0.43);
        float2 from_hole = place - float2(1.0, 4.0);
        return waves * (1.0 - exp(-dot(from_hole, from_hole)));
    }

    float3 light(float2 place)
    {
        return float3(pattern == 0 ? 1.0 : 1.0 + 0.5 * sin(place.x * 0.4));
    }
};

[shader("compute")]
[numthreads(1, 1, 1)]
void checkFog(uint3 group : SV_GroupID)
{
    Case c = cases[group.x];
    GroundFogBox box = { c.low, c.density, c.high };
    Pattern field = { c.pattern };
    float2 span = groundFogSpan(box, c.origin, c.direction);
    span = float2(max(span.x, c.start), min(span.y, c.end));
    GroundFogSeen seen = groundFogWithin(field, box, c.origin, c.direction, span, c.steps);
    cases[group.x].passed = seen.passed;
    cases[group.x].light = seen.light.x;
}

// Must match `Blend` in ground_fog_check.zig.
struct Blend
{
    // The fog before what blends, and that between it and the scene.
    GroundFogSeen front;
    GroundFogSeen behind;
    // Of what blends: premultiplied, and what it multiplies the scene by.
    float4 color;
    float3 tint;
    float padding0;
    float3 scene;
    float padding1;
    // The colour on screen, blended by alpha and by the tint.
    float3 over;
    float padding2;
    float3 tinted;
    float padding3;
};

RWStructuredBuffer<Blend> blends;

// As the GPU blends: what is there has all its fog already.
[shader("compute")]
[numthreads(1, 1, 1)]
void checkBlend(uint3 group : SV_GroupID)
{
    Blend b = blends[group.x];
    GroundFogSeen all = groundFogBehind(b.front, b.behind);
    float3 there = all.light + all.passed * b.scene;
    float4 over = groundFogOver(b.front, b.color);
    blends[group.x].over = over.rgb + (1.0 - over.a) * there;
    blends[group.x].tinted = groundFogOverTinted(b.front, b.color.rgb, b.tint) + b.tint * there;
}

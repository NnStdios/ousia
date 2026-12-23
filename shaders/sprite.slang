// Camera-facing sprites: each instance is one quad, built in the vertex
// shader from the camera's axes and pulled through a buffer device address.
// Textures are bindless, so every sprite of a blend mode is one draw.

import scene;
import glass;
import ground_fog;
import ground_fogs;

// Must match `SpritePass.GpuSprite` in src/renderer/vulkan/SpritePass.zig.
struct Sprite
{
    float3 position;
    float rotation;
    float2 size;
    // Slot in `textures`.
    uint texture;
    uint padding;
    // Linear RGBA multiplier.
    float4 color;
    // Left, top, width, height.
    float4 uv;
};

// Must match `DrawConstants` in src/renderer/vulkan/SpritePass.zig.
struct DrawConstants
{
    Sprite* sprites;
    Scene* scene;
    // Which of their fragments are drawn, between two layers peeled from
    // the transparent things they cross; see `Peel`.
    uint peel_farther;
    uint peel_nearer;
    // 1 when they add light and hide nothing.
    uint additive;
};

[[vk::push_constant]]
ConstantBuffer<DrawConstants> draw;

struct VertexOutput
{
    float4 position : SV_Position;
    float4 color : COLOR0;
    float2 uv : TEXCOORD0;
    nointerpolation uint texture : TEXCOORD1;
    float3 world : POSITION0;
};

// Two triangles counter-clockwise on screen, +Y up.
static const float2 corners[6] = {
    float2(-1.0, -1.0), float2(1.0, -1.0), float2(1.0, 1.0),
    float2(-1.0, -1.0), float2(1.0, 1.0), float2(-1.0, 1.0),
};

[shader("vertex")]
VertexOutput vertexMain(uint vertex_index : SV_VulkanVertexID, uint instance_index : SV_VulkanInstanceID)
{
    Sprite sprite = draw.sprites[instance_index];
    float2 corner = corners[vertex_index];
    float2 half_extent = corner * sprite.size * 0.5;
    float sine = sin(sprite.rotation);
    float cosine = cos(sprite.rotation);
    float2 turned = float2(half_extent.x * cosine - half_extent.y * sine, half_extent.x * sine + half_extent.y * cosine);
    // The view matrix's columns are the camera's axes in world space.
    float4x4 view = draw.scene.view;
    float3 right = float3(view[0][0], view[1][0], view[2][0]);
    float3 up = float3(view[0][1], view[1][1], view[2][1]);
    float3 world = sprite.position + right * turned.x + up * turned.y;
    VertexOutput output;
    output.position = mul(float4(world, 1.0), draw.scene.view_projection);
    output.color = float4(sprite.color.rgb * draw.scene.brightness, sprite.color.a);
    output.world = world;
    output.uv = sprite.uv.xy + float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5) * sprite.uv.zw;
    output.texture = sprite.texture;
    return output;
}

float4 spriteColor(VertexOutput input)
{
    return textures[NonUniformResourceIndex(input.texture)].Sample(clamp_sampler, input.uv) * input.color;
}

[shader("fragment")]
float4 fragmentMain(VertexOutput input) : SV_Target
{
    Peel peel = { draw.peel_farther, draw.peel_nearer, 0, 0 };
    if (!peelKeeps(peel, input.position))
        discard;
    float4 color = spriteColor(input);
    GroundFogSeen fog = groundFogBeforeSprite(draw.scene, input.world);
    return float4(fog.passed * color.rgb + (draw.additive != 0 ? float3(0.0) : fog.light), color.a);
}

// For `Frame.Format.mask` targets: as much of 1 as the sprite covers.
[shader("fragment")]
float4 fragmentMask(VertexOutput input) : SV_Target
{
    return float4(float3(1.0), spriteColor(input).a);
}

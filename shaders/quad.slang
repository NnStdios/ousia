// Batched 2D quads: one instance per textured, tinted rectangle in content
// pixels (top-left origin, +Y down), from one vertex buffer per frame. A quad
// with corner radii or border widths is cut to that shape by a signed
// distance field, with an edge about one window pixel wide. The projection
// maps pixels to clip space with +Y up (the renderer flips the viewport).
//
// `ousia_quad.slang` holds the fragment side, shared with games' own shaders.
// Matrices compile row-major (zslang's default), matching `Mat4`'s memory
// order, and points are row vectors: `mul(p, M)` is `Mat4.transformPoint`.

import ousia_quad;

// Must match `Instance` in src/renderer/Batcher2d.zig.
struct InstanceInput
{
    [[vk::location(0)]] float2 position : POSITION;
    [[vk::location(1)]] float2 size : TEXCOORD0;
    [[vk::location(2)]] float2 uv_position : TEXCOORD1;
    [[vk::location(3)]] float2 uv_size : TEXCOORD2;
    [[vk::location(4)]] float4 color : COLOR0;
    [[vk::location(5)]] uint texture : TEXCOORD3;
    [[vk::location(6)]] float corner_power : TEXCOORD4;
    [[vk::location(7)]] float4 corner_radius : TEXCOORD5;
    [[vk::location(8)]] float4 border : TEXCOORD6;
    [[vk::location(9)]] float rotation : TEXCOORD7;
    [[vk::location(10)]] uint flags : TEXCOORD8;
    [[vk::location(11)]] float4 params : TEXCOORD9;
};

// A quad's corners as fractions of its rectangle, in drawing order. Both
// triangles wind counter-clockwise on screen, so back-face culling keeps them.
static const float2 corners[6] = {
    float2(0.0, 0.0), float2(0.0, 1.0), float2(1.0, 1.0),
    float2(0.0, 0.0), float2(1.0, 1.0), float2(1.0, 0.0),
};

// Must match `QuadConstants` in src/renderer/vulkan/Backend.zig.
struct QuadConstants
{
    float4x4 projection;
};

[[vk::push_constant]]
ConstantBuffer<QuadConstants> quad;

[shader("vertex")]
QuadInput vertexMain(InstanceInput input, uint vertex_index : SV_VulkanVertexID)
{
    float2 corner = corners[vertex_index];
    QuadInput output;
    float2 local = (corner - 0.5) * input.size;
    float sine;
    float cosine;
    sincos(input.rotation, sine, cosine);
    float2 rotated = float2(local.x * cosine - local.y * sine, local.x * sine + local.y * cosine);
    output.position = mul(float4(input.position + input.size * 0.5 + rotated, 0.0, 1.0), quad.projection);
    output.color = input.color;
    output.uv = input.uv_position + corner * input.uv_size;
    output.texture = input.texture;
    output.local = local;
    output.half_size = abs(input.size) * 0.5;
    output.corner_radius = input.corner_radius;
    output.border = input.border;
    output.corner_power = input.corner_power;
    output.flags = input.flags;
    output.params = input.params;
    return output;
}

[shader("fragment")]
float4 fragmentMain(QuadInput input) : SV_Target
{
    return quadOutput(input, quadColor(input));
}

// What a quad's fragment shader works with: `import ousia_quad;` in a shader
// made with `Renderer.createShader`, whose entry point is
//
//     [shader("fragment")]
//     float4 fragmentMain(QuadInput input) : SV_Target
//     {
//         return quadOutput(input, quadColor(input));
//     }

// One pixel of a quad.
public struct QuadInput
{
    public float4 position : SV_Position;
    // The quad's tint: linear RGB, straight alpha.
    public float4 color : COLOR0;
    public float2 uv : TEXCOORD0;
    // The quad's texture, for `sampleQuad`.
    public nointerpolation uint texture : TEXCOORD1;
    // Content pixels from the quad's centre, +Y down, before it is rotated.
    public float2 local : TEXCOORD2;
    public nointerpolation float2 half_size : TEXCOORD3;
    // Top-left, top-right, bottom-right, bottom-left.
    public nointerpolation float4 corner_radius : TEXCOORD4;
    // Left, right, top, bottom; all zero fills the shape.
    public nointerpolation float4 border : TEXCOORD5;
    // 2 is a circular corner, higher squarer (a superellipse).
    public nointerpolation float corner_power : TEXCOORD6;
    public nointerpolation uint flags : TEXCOORD7;
    // `DrawList.Quad.params`.
    public nointerpolation float4 params : TEXCOORD8;
};

// Must match `Flags` in src/renderer/Batcher2d.zig.
static const uint nearest_flag = 1;
static const uint additive_flag = 2;

// Bindless: every texture, indexed by its handle's slot. Bindings must
// match src/renderer/vulkan/Textures.zig.
[[vk::binding(0, 0)]]
Texture2D textures[];
[[vk::binding(1, 0)]]
SamplerState texture_sampler;
[[vk::binding(3, 0)]]
SamplerState nearest_sampler;

// The quad's texture at `uv`, white when it has none.
public float4 sampleQuad(QuadInput input, float2 uv)
{
    // Slot 0 is white, so solid quads, which can cover the window, skip the read.
    if (input.texture == 0)
        return float4(1.0);
    // NonUniformResourceIndex: neighbouring pixels in one draw may pick different textures.
    Texture2D texture = textures[NonUniformResourceIndex(input.texture)];
    if ((input.flags & nearest_flag) != 0)
        return texture.Sample(nearest_sampler, uv);
    return texture.Sample(texture_sampler, uv);
}

// What a quad without a shader shows: its texture times its colour.
public float4 quadColor(QuadInput input)
{
    return input.color * sampleQuad(input, input.uv);
}

// Length of `v` (both parts >= 0) in the p-norm; 2 is the usual length.
float powerLength(float2 v, float power)
{
    return pow(pow(v.x, power) + pow(v.y, power), 1.0 / power);
}

// Distance from `p` (relative to the box's centre, +Y down) to the edge of
// a box with rounded corners; negative inside. Corners other than circular
// give an approximate distance, close enough for a one-pixel edge.
float roundedBoxDistance(float2 p, float2 half_size, float4 corner_radius, float power)
{
    float r = p.x < 0.0 ? (p.y < 0.0 ? corner_radius.x : corner_radius.w)
                        : (p.y < 0.0 ? corner_radius.y : corner_radius.z);
    float2 q = abs(p) - half_size + r;
    // Only the corners need the powers, and they are most of a big panel's cost.
    if (q.x <= 0.0 || q.y <= 0.0)
        return max(q.x, q.y) - r;
    return powerLength(q, power) - r;
}

// How much of a pixel `distance` content pixels from an edge is inside it.
float coverage(float distance, float pixel)
{
    return saturate(0.5 - distance / pixel);
}

float shapeCoverage(QuadInput input, float pixel)
{
    float outer = coverage(roundedBoxDistance(input.local, input.half_size, input.corner_radius, input.corner_power), pixel);
    float4 b = input.border;
    if (all(b == 0.0))
        return outer;
    float2 inner_half = input.half_size - float2(b.x + b.y, b.z + b.w) * 0.5;
    if (any(inner_half <= 0.0))
        return outer;
    float2 inner_centre = float2(b.x - b.y, b.z - b.w) * 0.5;
    float4 thickest = float4(max(b.x, b.z), max(b.y, b.z), max(b.y, b.w), max(b.x, b.w));
    float4 inner_radius = min(max(input.corner_radius - thickest, 0.0), min(inner_half.x, inner_half.y));
    float hole = coverage(roundedBoxDistance(input.local - inner_centre, inner_half, inner_radius, input.corner_power), pixel);
    return outer * (1.0 - hole);
}

// What to return for `color` (linear RGB, straight alpha): cut to the
// quad's rounded shape or outline, and blended as the quad asks.
public float4 quadOutput(QuadInput input, float4 color)
{
    // Derivatives before the branch: content pixels per window pixel.
    float pixel = max(length(float2(ddx(input.local.x), ddy(input.local.x))), 1e-6);
    if (any(input.corner_radius > 0.0) || any(input.border > 0.0))
        color.a *= shapeCoverage(input, pixel);
    // Premultiplied, so adding light is only a matter of covering nothing.
    return float4(color.rgb * color.a, (input.flags & additive_flag) != 0 ? 0.0 : color.a);
}

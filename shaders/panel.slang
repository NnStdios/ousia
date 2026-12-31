// A flat panel standing in a scene: part of target 0, a picture drawn before,
// over the screen where the depth in target 1 is not nearer. The picture may
// be shown much smaller than it is, so each pixel is the mean of what it covers.

import ousia_fullscreen;

// Must match `PanelParams` in src/renderer/passes.zig.
struct Params
{
    // The panel's middle, and from there to its right and top edges, in view space.
    float4 center;
    float4 right;
    float4 up;
    // The part of the screen being drawn: its corner, then its size.
    float4 area;
    // The part of target 0 the panel shows: its corner, then its size.
    float4 part;
    // How far right and up the view reaches at 1 m.
    float2 slope;
    float brightness;
    float opacity;
};

// Reads per axis at most; with smooth reads this is good down to an eighth of the size.
static const int reads_max = 4;
// How much farther than a surface the panel still shows, so it can lie on one: this share of the way there, and so
// many m. More of it would show through what rises before the panel at a flat angle, such as snow.
static const float depth_slack = 0.0002;
static const float depth_slack_least = 0.0005;
// A surface up to this far behind the panel, m, is what it lies on; the light
// on it is gone from the panel at twice as far.
static const float surface_near = 0.05;
// How much of the light on that surface is added: all would drown the picture in strong light.
static const float surface_share = 0.5;

[shader("fragment")]
float4 fragmentMain(FullscreenInput input) : SV_Target
{
    Params params = readParams<Params>();
    float2 screen_uv = params.area.xy + input.uv * params.area.zw;
    float3 ray = float3((screen_uv.x * 2.0 - 1.0) * params.slope.x, (1.0 - screen_uv.y * 2.0) * params.slope.y, 1.0);
    float3 normal = cross(params.right.xyz, params.up.xyz);
    // The ray moves 1 m along the view per unit, so this is a depth.
    float depth = dot(normal, params.center.xyz) / dot(normal, ray);
    float3 from_center = ray * depth - params.center.xyz;
    float2 at = 0.5 + 0.5 * float2(
        dot(from_center, params.right.xyz) / dot(params.right.xyz, params.right.xyz),
        -dot(from_center, params.up.xyz) / dot(params.up.xyz, params.up.xyz));

    float2 across = ddx(at);
    float2 down = ddy(at);
    float2 inside = saturate((0.5 - abs(at - 0.5)) / max(abs(across) + abs(down), 1e-6) + 0.5);
    float coverage = inside.x * inside.y;
    float scene_depth = readDepth(1, screen_uv);
    if (!(depth > 0.0) || !(coverage > 0.0) || depth > scene_depth * (1.0 + depth_slack) + depth_slack_least)
        discard;

    float2 picture_size = readSize(0);
    float2 part_size = picture_size * params.part.zw;
    int2 reads = int2(clamp(ceil(0.5 * float2(length(across * part_size), length(down * part_size))), 1.0, float(reads_max)));
    float2 margin = 0.5 / part_size;
    float4 color = 0.0;
    for (int y = 0; y < reads.y; y++)
    {
        for (int x = 0; x < reads.x; x++)
        {
            float2 offset = (float2(x, y) + 0.5) / float2(reads) - 0.5;
            float2 read_at = clamp(at + across * offset.x + down * offset.y, margin, 1.0 - margin);
            color += readTarget(0, params.part.xy + read_at * params.part.zw);
        }
    }
    color *= coverage * params.opacity / float(reads.x * reads.y);
    // A screen glows, and mirrors light besides: what falls on the surface it lies on is added to it.
    float behind = (scene_depth - depth) * abs(dot(normalize(normal), ray));
    float hides = lerp(1.0 - surface_share, 1.0, saturate(behind / surface_near - 1.0));
    return float4(color.rgb * params.brightness, color.a * hides);
}

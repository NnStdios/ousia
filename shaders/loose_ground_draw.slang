// The corners of loose ground's patches (`LooseGroundPatches`); the fragment
// stage is `looseMain` of the game's surface shader.

import scene;
import loose_ground;
import world_pass;

// Must match `quads` in src/renderer/LooseGroundPatches.zig.
static const int quads = 8;
// With one more on each side, for the strip hanging down round a patch.
static const int corners_per_side = quads + 3;
// How far that hangs, in the sides of the patch's squares.
static const float strip_depth = 0.3;

[shader("vertex")]
WorldVertex looseVertex(uint vertex_index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    LooseGround* ground = worldLooseGround();
    LoosePatch patch = ground.patches[instance];
    float3 eye = worldCamera();
    int2 corner = int2(vertex_index % corners_per_side, vertex_index / corners_per_side) - 1;
    int2 inside = clamp(corner, 0, quads);
    bool hangs = any(corner != inside);
    float2 grid = float2(inside);
    // Measured to the floor, which both patches sharing a corner agree on.
    float2 at = patch.corner + grid * patch.spacing;
    float distance = length(float3(at.x, ground.floor, at.y) - eye);
    float moved = saturate((distance - patch.morph_from) / (patch.morph_to - patch.morph_from));
    at -= frac(grid * 0.5) * 2.0 * patch.spacing * moved;
    float2 from_corner = clamp(at - ground.corner, float2(0.0), ground.size);
    float3 bed = readBed(ground, from_corner).xyz;
    float share = fineShare(ground, from_corner, eye.xz);
    float depth = ground.depth * bed.x + drawnAt(ground, from_corner, share, false).x;

    WorldVertex output;
    float2 place = from_corner + ground.corner;
    float height = raisedBy(depth);
    // Down to the floor where the ground ends.
    if (hangs)
        height -= any(from_corner <= 0.0 || from_corner >= ground.size) ? height + 0.01 : strip_depth * patch.spacing;
    output.world = float3(place.x, ground.floor + height, place.y);
    output.position = worldPosition(output.world);
    // Not yet with the slopes of what was pressed, which `looseMain` reads per pixel.
    output.normal = float3(-ground.depth * bed.y, 1.0, -ground.depth * bed.z);
    output.tangent = float4(1.0, 0.0, 0.0, 1.0);
    output.color = float4(1.0, 1.0, 1.0, ground.depth * bed.x);
    output.uv = place;
    float4 flat = float4(place, 1.0, 0.0);
    output.lightmap_uv = float2(dot(flat, ground.lightmap_u), dot(flat, ground.lightmap_v));
    return output;
}

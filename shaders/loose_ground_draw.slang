// The corners of loose ground's patches (`LooseGroundPatches`); the fragment
// stage is `looseMain` of the game's surface shader.

import scene;
import loose_ground;
import world_pass;

// Must match `quads` in src/renderer/LooseGroundPatches.zig.
static const int quads = 8;
// With one more on each side, for the strip hanging down round a patch.
static const int corners_per_side = quads + 3;
// How far that hangs, in the sides of the patch's squares, and at most, m; less by a
// floor's end, not to be seen from below it.
static const float strip_depth = 0.3;
static const float strip_most = 0.1;
// How far apart, m, heights are compared for the way the surface faces, at
// least; at most as far as samples are, as a sheet knows no more beside it.
static const float slope_step = 0.02;
// As good as at the end of a floor, m: walls cut the ground this far inside them.
static const float edge_slack = 0.012;
// Corners less than this many sides of a square past an end are moved onto it: all that
// share a triangle with one before it, as distances grow faster across the samples.
static const float end_reach = 2.5;
// How far apart distances to an end are compared for the way to it, m: well less than
// samples are, as the ground may be narrower than that, such as a ladder's rung.
static const float end_step = 0.005;

struct LooseVertex
{
    WorldVertex surface;
    // The ground is cut off where the floor ends, to the pixel.
    float inside : SV_ClipDistance;
};

float topAt(LooseGround* ground, uint sheet, float2 local, float2 uneven_left)
{
    LooseSpot spot = untouchedAt(ground.bed, sheet, local, uneven_left);
    return spot.floor + raisedBy(spot.depth);
}

float insideAt(LooseGround* ground, uint sheet, float2 local)
{
    return untouchedAt(ground.bed, sheet, local, float2(1.0)).inside;
}

// Where a corner less than `end_reach` past a floor's end is moved to: onto the
// end, so that the ground comes down to the floor there and is not cut off above it.
// Unchanged for all others.
float2 ontoEnd(LooseGround* ground, uint sheet, float2 local, float spacing)
{
    float inside = insideAt(ground, sheet, local);
    if (inside >= -edge_slack || inside <= -end_reach * spacing)
        return local;
    float2 at = local;
    for (int i = 0; i < 3; i++)
    {
        float2 slope = float2(
            insideAt(ground, sheet, at + float2(end_step, 0.0)) - insideAt(ground, sheet, at - float2(end_step, 0.0)),
            insideAt(ground, sheet, at + float2(0.0, end_step)) - insideAt(ground, sheet, at - float2(0.0, end_step))) / (2.0 * end_step);
        // Not farther than how far off it says it is, however flat it gets.
        at -= slope / max(dot(slope, slope), 0.5) * inside;
        inside = insideAt(ground, sheet, at);
    }
    // Not found by corners of small things, where it is cut off instead.
    return abs(inside) <= edge_slack ? at : local;
}

[shader("vertex")]
LooseVertex looseVertex(uint vertex_index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    LooseGround* ground = worldLooseGround();
    LoosePatch patch = ground.patches[instance];
    LooseSheet sheet = ground.bed.sheets[patch.sheet];
    float3 eye = worldCamera();
    int2 corner = int2(vertex_index % corners_per_side, vertex_index / corners_per_side) - 1;
    int2 inside = clamp(corner, 0, quads);
    float2 grid = float2(inside);
    float spacing = patch.spacing * float(patch.step);
    float2 local = patch.corner + grid * patch.spacing;
    // Measured to where it lies before it moves, which both patches sharing a corner agree on.
    float3 before = float3(sheet.corner.x + local.x, sheet.base + untouchedAt(ground.bed, patch.sheet, local, float2(1.0)).floor, sheet.corner.y + local.y);
    float away = length(before - eye);
    float2 uneven_left = unevenLeft(away);
    float moved = saturate((away - patch.morph_from) / (patch.morph_to - patch.morph_from));
    local -= frac(grid * 0.5 / float(patch.step)) * 2.0 * spacing * moved;
    float2 end = ontoEnd(ground, patch.sheet, local, spacing);
    bool is_end = any(end != local);
    local = end;
    LooseSpot spot = untouchedAt(ground.bed, patch.sheet, local, uneven_left);
    if (is_end || (spot.inside < 0.0 && spot.inside > -edge_slack))
    {
        // It gets thin so fast there that missing the end by millimetres would leave teeth.
        spot.depth = spot.at_ledge;
        spot.inside = max(spot.inside, 0.0);
        spot.floor -= curlAt(spot, spacing);
    }
    LooseTiles tiles = tilesAt(ground, patch.sheet, patch.slots, local, eye.xz);
    float height = raisedBy(max(spot.depth + (tiles.touched ? tiles.read(ground.drawn, false).x : 0.0), 0.0));
    if (any(corner != inside))
        height -= min(min(strip_depth * spacing, strip_most), max(spot.inside, 0.0));

    float apart = clamp(spacing, slope_step, ground.bed.spacing);
    float2 slope = float2(
        topAt(ground, patch.sheet, local + float2(apart, 0.0), uneven_left) - topAt(ground, patch.sheet, local - float2(apart, 0.0), uneven_left),
        topAt(ground, patch.sheet, local + float2(0.0, apart), uneven_left) - topAt(ground, patch.sheet, local - float2(0.0, apart), uneven_left)) / (2.0 * apart);

    LooseVertex output;
    WorldVertex surface;
    surface.world = float3(sheet.corner.x + local.x, sheet.base + spot.floor + height, sheet.corner.y + local.y);
    surface.position = worldPosition(surface.world);
    // Not yet with the slopes of what was pressed, which `looseMain` reads per pixel.
    surface.normal = float3(-slope.x, 1.0, -slope.y);
    surface.tangent = float4(1.0, 0.0, 0.0, 1.0);
    // The first two are the same at all corners of a patch, so blending keeps them whole.
    surface.color = float4(float(patch.sheet), patch.slots == no_slot ? -1.0 : float(patch.slots), 0.0, spot.depth);
    surface.uv = surface.world.xz;
    surface.lightmap_uv = sheetPlace(ground.bed, patch.sheet, local);
    output.surface = surface;
    output.inside = spot.inside;
    return output;
}

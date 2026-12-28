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
// floor's end, and hardly into the floor, not to be seen from below it.
static const float strip_depth = 2.0;
static const float strip_most = 0.4;
static const float strip_into_floor = 0.05;
// How far it does right before a floor's end, m, not to the floor: patches of two sizes are apart by no more there.
static const float strip_by_ledge = 0.03;
// How far apart, m, heights are compared for the way the surface faces, at
// least; at most as far as samples are, as a sheet knows no more beside it.
static const float slope_step = 0.02;
struct LooseVertex
{
    WorldVertex surface;
    LoosePlace place;
    // The ground is cut off where the floor ends, to the pixel.
    float inside : SV_ClipDistance;
};

float topAt(LooseGround* ground, uint sheet, float2 local, float2 uneven_left)
{
    LooseSpot spot = untouchedAt(ground.bed, sheet, local, uneven_left);
    return spot.floor + (spot.share > 0.0 ? raisedBy(spot.depth, spot.share) : meshHeight(spot, 0.0));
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
    LooseSpot spot = untouchedAt(ground.bed, patch.sheet, local, uneven_left);
    LooseTiles tiles = tilesAt(ground, patch.sheet, patch.slots, local, eye.xz);
    // As far apart as its corners are once they have moved, which patches of two sizes agree on where they meet.
    LooseSpot shown = spot.onMesh(spacing * (1.0 + moved));
    float height = meshHeight(shown, max(shown.depth + (tiles.touched ? tiles.readDrawn(ground, spot.depth, false).x : 0.0), 0.0));
    // Not to be seen from under a ledge, which a thin roof does not hide: from the last corner before
    // one it would go on below the floor to the first past it. Beside a wall it is as deep as anywhere.
    if (any(corner != inside))
    {
        float before_ledge = max(spot.ledge - 1.5 * spacing * (1.0 + moved), 0.0);
        float hangs = min(min(strip_depth * spacing, strip_most), before_ledge);
        height -= max(hangs, clamp(height, 0.0, strip_by_ledge));
        height = max(height, before_ledge > 0.0 ? -strip_into_floor : height);
    }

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
    surface.color = float4(0.0, 0.0, 0.0, spot.depth);
    surface.uv = surface.world.xz;
    surface.lightmap_uv = sheetPlace(ground.bed, patch.sheet, local);
    output.surface = surface;
    output.place = { patch.sheet, patch.slots };
    output.inside = spot.inside;
    return output;
}

// The corners of loose ground's patches (`LooseGroundPatches`) and of its strips
// along ledges (`LooseGroundLedges`); the fragment stage is `looseMain` of the game's surface shader.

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
// The strips along ledges lie over the patches from this far before the ledge on, m, so
// that patches need not end where it does.
static const float ledge_covered = 0.03;

// Must match `levels` in src/renderer/LooseGroundLedges.zig.
static const int ledge_columns[] = { 8, 3, 1, 1 };
static const int ledge_rows[] = { 20, 10, 6, 3 };
static const uint ledge_corners = 4096;
static const int ledge_rows_down = 2;
// How much wider a strip is than what is rounded off, and how far its other side goes
// under the patches there, m, not to be seen as a line.
static const float ledge_wider = 1.1;
static const float ledge_sunk = 0.006;
// How far a strip is over the patches elsewhere, m.
static const float ledge_lift = 0.0015;
// How far it comes down over the ledge at least, m, besides twice how far it hangs over, for
// nobody to see in under it; and how far it then goes back into what is under the ledge.
static const float ledge_down = 0.005;
static const float ledge_back = 0.01;
// What was pressed in is known this far from a ledge, m, and is taken to be the same nearer to it.
static const float ledge_pressed = 0.04;
// Nearer than the first, m, how far off the ledge is known from the strip alone, and
// farther than the second from the samples, as the patches do.
static const float2 ledge_known = float2(0.01, 0.05);
static const float ledge_steepest = 6.0;
// The outermost of a sheet's own strips is not cut off where the sheet ends, m.
static const float ledge_own = 0.03;

struct LooseVertex
{
    WorldVertex surface;
    // The ground is cut off where the floor ends, and a strip where its sheet does, to the pixel.
    float inside[4] : SV_ClipDistance;
};

float topAt(LooseGround* ground, uint sheet, float2 local, float2 uneven_left)
{
    LooseSpot spot = untouchedAt(ground.bed, sheet, local, uneven_left);
    return spot.floor + raisedBy(spot.depth);
}

// How the floor goes on past a spot `past` m from `spot`, which is as far as its sheet knows it.
float floorPast(LooseGround* ground, uint sheet, float2 known, float2 past, LooseSpot spot, float2 uneven_left)
{
    if (all(past == 0.0))
        return spot.floor;
    return 2.0 * spot.floor - untouchedAt(ground.bed, sheet, known - past, uneven_left).floor;
}

// How the surface slopes along x and z `local` m from the sheet's corner, but for its ledges.
float2 slopeAt(LooseGround* ground, uint sheet, float2 local, float apart, float2 uneven_left)
{
    float2 slope;
    for (int i = 0; i < 2; i++)
    {
        float2 to = i == 0 ? float2(apart, 0.0) : float2(0.0, apart);
        LooseSpot high = untouchedAt(ground.bed, sheet, local + to, uneven_left);
        LooseSpot low = untouchedAt(ground.bed, sheet, local - to, uneven_left);
        slope[i] = (high.floor + raisedBy(high.full) - low.floor - raisedBy(low.full)) / (2.0 * apart);
    }
    return slope;
}

// A corner of the strip `instance`: rows go from where the ground is as deep as elsewhere
// out to the ledge, down over it, and back under.
LooseVertex ledgeVertex(uint level, uint index, uint instance)
{
    LooseGround* ground = worldLooseGround();
    LooseStrip strip = ground.strips[instance];
    LooseLedge ledge = ground.ledges[strip.ledge];
    LooseSheet sheet = ground.bed.sheets[strip.sheet];
    int rows = ledge_rows[level];
    int across = rows + 1 + ledge_rows_down;
    int row = int(index) % across;
    float share = float(int(index) / across) / float(ledge_columns[level]);
    float2 foot = lerp(ledge.from, ledge.to, share);
    float2 inward = lerp(ledge.inward_from, ledge.inward_to, share);
    float room = lerp(ledge.room.x, ledge.room.y, share);
    float3 eye = worldCamera();
    LooseSpot at_foot = untouchedAt(ground.bed, strip.sheet, foot, float2(1.0));
    float2 uneven_left = unevenLeft(length(float3(sheet.corner.x + foot.x, sheet.base + at_foot.floor, sheet.corner.y + foot.y) - eye));

    // By the same angle each, as what is rounded off is a quarter of an ellipse.
    float width = ledge_wider * roundedOver(ground.bed.depth, lerp(ledge.drop.x, ledge.drop.y, share));
    float turned = float(max(rows - row, 0)) / float(rows) * 1.5707963;
    float over = at_foot.over;
    float away = min((width + over) * (1.0 - cos(turned)) - over, room);
    if (row == rows + ledge_rows_down)
        away = ledge_back;
    float2 local = foot + inward * away;
    // A sheet knows one sample past its sides.
    float2 known = clamp(local, -ground.bed.spacing, ground.size + ground.bed.spacing);
    LooseSpot spot = untouchedAt(ground.bed, strip.sheet, known, uneven_left);
    float from_ledge = away;
    if (all(known == local))
        from_ledge = lerp(away, spot.ledge, smoothstep(ledge_known.x, ledge_known.y, away));
    float depth = depthBy(from_ledge + over, spot.full, spot.drop);

    // What is left of it where something was pressed in.
    float left = 1.0;
    float2 pressed_at = foot + inward * min(max(away, ledge_pressed), room);
    LooseTiles tiles = tilesAt(ground, strip.sheet, strip.slots, clamp(pressed_at, 0.0, ground.size), eye.xz);
    if (tiles.touched)
    {
        float drawn = tiles.read(ground.drawn, false).x;
        if (drawn < 0.0)
            left = saturate(1.0 + drawn / max(untouchedAt(ground.bed, strip.sheet, clamp(pressed_at, 0.0, ground.size), uneven_left).depth, 1e-3));
        else
            depth += drawn * saturate((away + over) / ledge_pressed);
    }
    depth *= left;
    float height = floorPast(ground, strip.sheet, known, local - known, spot, uneven_left) + raisedBy(depth) + ledge_lift;
    if (row == 0 && room > width)
        height -= ledge_sunk;
    if (row > rows)
        height -= min(2.0 * over + ledge_down, spot.drop);

    float apart = ground.bed.spacing * 0.5;
    float2 slope = slopeAt(ground, strip.sheet, clamp(known, -apart, ground.size + apart), apart, uneven_left);
    float2 way = normalize(inward);
    float rise = ledge_steepest;
    if (row <= rows)
    {
        static const float step = 0.004;
        float low = max(from_ledge - step, -over);
        rise = (raisedBy(depthBy(from_ledge + step + over, spot.full, spot.drop)) - raisedBy(depthBy(low + over, spot.full, spot.drop))) / (from_ledge + step - low);
    }
    slope += way * min(rise, ledge_steepest);

    LooseVertex output;
    WorldVertex surface;
    surface.world = float3(sheet.corner.x + local.x, sheet.base + height, sheet.corner.y + local.y);
    surface.position = worldPosition(surface.world);
    surface.normal = float3(-slope.x, 1.0, -slope.y);
    surface.tangent = float4(1.0, 0.0, 0.0, 1.0);
    surface.color = float4(float(strip.sheet), strip.slots == no_slot ? -1.0 : float(strip.slots), spot.full * left, depth);
    surface.uv = surface.world.xz;
    surface.lightmap_uv = sheetPlace(ground.bed, strip.sheet, known);
    output.surface = surface;
    // What lies in the sheet beside is that one's to draw.
    float own = ledge.is_own != 0 ? ledge_own - away : -1.0;
    output.inside = { max(local.x, own), max(local.y, own), max(ground.size - local.x, own), max(ground.size - local.y, own) };
    return output;
}

[shader("vertex")]
LooseVertex looseVertex(uint vertex_index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    if (vertex_index >= ledge_corners)
        return ledgeVertex(vertex_index / ledge_corners - 1, vertex_index % ledge_corners, instance);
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
    // The first two are the same at all corners of a patch, so blending keeps them whole. The
    // third is how much would lie there far from the ledge on a strip, and below 0 on a patch.
    surface.color = float4(float(patch.sheet), patch.slots == no_slot ? -1.0 : float(patch.slots), -1.0, spot.depth);
    surface.uv = surface.world.xz;
    surface.lightmap_uv = sheetPlace(ground.bed, patch.sheet, local);
    output.surface = surface;
    output.inside = { min(spot.inside, spot.ledge - ledge_covered), 1.0, 1.0, 1.0 };
    return output;
}

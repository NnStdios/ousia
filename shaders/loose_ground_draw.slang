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
// floor's end, and hardly into the floor, or only to the underside for an eye below it.
static const float strip_depth = 2.0;
static const float strip_most = 0.4;
static const float strip_into_floor = 0.05;
// How far it does right before a floor's end, m, not to the floor: patches of two sizes are apart by no more there.
static const float strip_by_ledge = 0.03;
// How far apart, m, heights are compared for the way the surface faces, at
// least; at most as far as samples are, as a sheet knows no more beside it.
static const float slope_step = 0.02;
// From this vertex on they are those of its sides at ledges, two for each square of a patch. Must match
// `rim_first` in src/renderer/vulkan/LooseGroundPass.zig.
static const uint rim_first = uint(corners_per_side * corners_per_side);
// How far those go into the floor, m, and how steep they are shaded at their upper and lower end.
static const float rim_dive = 0.002;
// How far a side may go on past the other line that cuts the ground off, m, for both being the same to leave it.
static const float rim_past = 0.0005;
static const float2 rim_steep = float2(0.5, 2.0);
// How far its lower end goes in over the floor, m, for an eye at least so far below that, m.
static const float rim_under = 0.006;
static const float rim_under_from = 0.3;
// How far each side goes on over the next, m, for no pixel between the two to be left out, and more by how far it goes in.
static const float2 rim_overlap = float2(0.0007, 0.3);
// How far what lies at a ledge hangs down over it at most, m, for all that it is higher there than this, m.
static const float overhang_most = 0.06;
static const float overhang_full = 0.05;
struct LooseVertex
{
    WorldVertex surface;
    LoosePlace place;
    // The ground is cut off where the floor ends, to the pixel.
    float insides[2] : SV_ClipDistance;
};

float topAt(LooseGround* ground, uint sheet, float2 local, float2 uneven_left)
{
    LooseSpot spot = untouchedAt(ground.bed, sheet, local, uneven_left);
    return spot.floor + (spot.share > 0.0 ? raisedBy(spot.depth, spot.share) : meshHeight(spot, 0.0));
}

struct LooseCorner
{
    float3 world;
    // How high the floor is there, world m.
    float floor;
    float2 slope;
    float depth;
    float2 light_place;
    float2 insides;

    // `share` of the way to `other`.
    LooseCorner towards(LooseCorner other, float share)
    {
        LooseCorner between;
        between.world = lerp(world, other.world, share);
        between.floor = lerp(floor, other.floor, share);
        between.slope = lerp(slope, other.slope, share);
        between.depth = lerp(depth, other.depth, share);
        between.light_place = lerp(light_place, other.light_place, share);
        between.insides = lerp(insides, other.insides, share);
        return between;
    }

    LooseVertex asVertex(LoosePatch patch)
    {
        LooseVertex output;
        WorldVertex surface;
        surface.world = world;
        surface.position = worldPosition(world);
        // Not yet with the slopes of what was pressed, which `looseMain` reads per pixel.
        surface.normal = float3(-slope.x, 1.0, -slope.y);
        surface.tangent = float4(1.0, 0.0, 0.0, 1.0);
        surface.color = float4(0.0, 0.0, 0.0, depth);
        surface.uv = world.xz;
        surface.lightmap_uv = light_place;
        output.surface = surface;
        output.place = { patch.sheet, patch.slots, no_tunnel };
        output.insides = { insides.x, insides.y };
        return output;
    }
};

// A corner of a patch, counted from its first one; those outside of it hang down round it.
LooseCorner cornerAt(LooseGround* ground, LoosePatch patch, int2 corner)
{
    LooseSheet sheet = ground.bed.sheets[patch.sheet];
    float3 eye = worldCamera();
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
        float into_floor = eye.y < sheet.base + spot.floor ? -2.0 * under_lift : strip_into_floor;
        height = max(height, before_ledge > 0.0 ? -into_floor : height);
    }

    float apart = clamp(spacing, slope_step, ground.bed.spacing);
    float2 slope = float2(
        topAt(ground, patch.sheet, local + float2(apart, 0.0), uneven_left) - topAt(ground, patch.sheet, local - float2(apart, 0.0), uneven_left),
        topAt(ground, patch.sheet, local + float2(0.0, apart), uneven_left) - topAt(ground, patch.sheet, local - float2(0.0, apart), uneven_left)) / (2.0 * apart);

    LooseCorner found;
    found.floor = sheet.base + spot.floor;
    found.world = float3(sheet.corner.x + local.x, found.floor + height, sheet.corner.y + local.y);
    found.slope = slope;
    found.depth = spot.depth;
    found.light_place = sheetPlace(ground.bed, patch.sheet, local);
    found.insides = spot.insides;
    return found;
}

// Where the ground is cut off before a ledge, it gets a side there: a strip from where the cut goes through each
// triangle of its mesh down to the floor, for one of the two lines and up to the other. Made of that triangle's own corners, so the two cannot come apart.
// From `rim_hangs_from` on they are those of what hangs over from there, whose ragged end is found per pixel.
static const uint rim_hangs_from = 12;
static const uint rim_corners = 24;

LooseVertex rimVertex(LooseGround* ground, uint rim, uint index)
{
    LoosePatch patch = ground.patches[rim >> 7];
    uint line = (rim >> 6) & 1;
    int step = int(patch.step);
    int2 square = int2(rim & 7, (rim >> 3) & 7) * step;
    bool hangs = index >= rim_hangs_from;
    index %= rim_hangs_from;
    bool second = index >= 6;
    LooseCorner corners[3];
    corners[0] = cornerAt(ground, patch, square + (second ? int2(step, 0) : int2(0, 0)));
    corners[1] = cornerAt(ground, patch, square + int2(0, step));
    corners[2] = cornerAt(ground, patch, square + (second ? int2(step, step) : int2(step, 0)));
    LooseCorner ends[2];
    ends[0] = corners[0];
    ends[1] = corners[0];
    uint count = 0;
    for (uint i = 0; i < 3; i++)
    {
        LooseCorner a = corners[i];
        LooseCorner b = corners[(i + 1) % 3];
        float from = a.insides[line];
        float to = b.insides[line];
        if ((from >= 0.0) == (to >= 0.0) || count == 2)
            continue;
        ends[count++] = a.towards(b, from / (from - to));
    }
    if (count < 2)
    {
        LooseVertex none = corners[0].asVertex(patch);
        none.surface.position = float4(0.0);
        none.insides = { -1.0, -1.0 };
        return none;
    }
    // Out of the ground, seen from above, as the corner farthest from the cut says.
    float2 along = ends[1].world.xz - ends[0].world.xz;
    float2 out_ = normalize(float2(along.y, -along.x) + 1e-9);
    float farthest = 0.0;
    bool is_out = false;
    for (uint i = 0; i < 3; i++)
    {
        float away = dot(corners[i].world.xz - ends[0].world.xz, out_);
        if (abs(away) <= abs(farthest))
            continue;
        farthest = away;
        is_out = corners[i].insides[line] < 0.0;
    }
    bool flipped = (farthest > 0.0) != is_out;
    if (flipped)
        out_ = -out_;
    uint corner = index % 6;
    // Two triangles, facing out: upper first, upper second, lower first, and lower first, upper second, lower second.
    bool at_second = corner == 1 || corner == 4 || corner == 5;
    bool lower = corner == 2 || corner == 3 || corner == 5;
    uint which = at_second != flipped ? 1 : 0;
    float under = rim_under * saturate((ends[which].floor - worldCamera().y) / rim_under_from);
    float overlap = rim_overlap.x + rim_overlap.y * under;
    LooseCorner end = ends[1 - which].towards(ends[which], 1.0 + overlap / max(length(along), overlap));
    end.insides = float2(end.insides[1 - line] + rim_past, 1.0);
    if (hangs)
    {
        float high = max(end.world.y - end.floor, 0.0);
        end.world.y = end.floor + (lower ? -overhang_most * saturate(high / overhang_full) : rim_dive);
        end.slope -= out_ * rim_steep.y;
        LooseVertex output = end.asVertex(patch);
        output.surface.color.x = lower ? 1.0 : 0.0;
        output.place.tunnel = overhang;
        return output;
    }
    if (lower)
    {
        end.world.y = min(end.floor - rim_dive, end.world.y);
        // From under a ledge one would see in between the two.
        end.world.xz -= out_ * under;
    }
    end.slope -= out_ * (lower ? rim_steep.y : rim_steep.x);
    return end.asVertex(patch);
}

// From this vertex on they are those of a tunnel's wall, `tunnel_around` for each ring of it, the last few of them for a
// round end. Must match src/renderer/vulkan/LooseGroundPass.zig.
static const uint tunnel_first = rim_first + rim_corners;
static const uint tunnel_around = 14;
static const uint tunnel_rings = 28;
static const uint tunnel_end_rings = 5;
static const float half_turn = 3.14159265;
// How much wider than what is cut away its wall is drawn, or its few corners would leave cracks: of its width, and m.
static const float2 tunnel_wider = float2(0.03, 0.003);

LooseVertex tunnelVertex(LooseGround* ground, LooseTunnelPiece piece, uint index)
{
    LooseTunnel tunnel = ground.tunnels[piece.tunnel];
    LooseSheet sheet = ground.bed.sheets[piece.sheet];
    float3 way = tunnel.to - tunnel.from;
    float length_ = max(length(way), 1e-4);
    way /= length_;
    float3 side = normalize(cross(way, abs(way.y) < 0.9 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0)));
    float3 up = cross(side, way);
    uint ring = index / tunnel_around;
    float angle = float(index % tunnel_around) * 2.0 * half_turn / float(tunnel_around);
    float3 out_ = cos(angle) * side + sin(angle) * up;
    const uint straight = tunnel_rings - tunnel_end_rings - 1;
    // Right at its ends, or there would be a crack to the next one.
    float along = ring == 0 ? piece.start : (ring >= straight ? piece.end : lerp(piece.start, piece.end, float(ring) / float(straight)));
    float3 middle = tunnel.from + way * along;
    if (ring > straight && tunnel.is_closed != 0 && piece.end >= length_ - 1e-3)
    {
        float turned = 0.5 * half_turn * float(ring - straight) / float(tunnel_end_rings);
        out_ = cos(turned) * out_ + sin(turned) * way;
    }
    WorldVertex surface;
    float wide = tunnelWidth(tunnel, middle, out_, worldCamera());
    surface.world = middle + out_ * (wide * (1.0 + tunnel_wider.x) + tunnel_wider.y);
    surface.normal = -out_;
    // Something of what lies there stays on the floor, if it does not go down to that.
    LooseSpot spot = untouchedAt(ground.bed, piece.sheet, clamp(surface.world.xz - sheet.corner, 0.0, ground.size), float2(0.0));
    float bottom = sheet.base + spot.floor + tunnelBed(tunnel, surface.world, sheet.base + spot.floor, spot.depth);
    if (surface.world.y < bottom)
    {
        surface.world.y = bottom;
        surface.normal = float3(0.0, 1.0, 0.0);
    }
    surface.position = worldPosition(surface.world);
    surface.tangent = float4(way, 1.0);
    surface.color = float4(0.0);
    surface.uv = surface.world.xz;
    surface.lightmap_uv = sheetPlace(ground.bed, piece.sheet, clamp(surface.world.xz - sheet.corner, 0.0, ground.size));
    LooseVertex output;
    output.surface = surface;
    output.place = { piece.sheet, no_slot, piece.tunnel };
    output.insides = { 1.0, 1.0 };
    return output;
}

// From this vertex on they are those of a patch's underside, numbered as its own. Must match
// src/renderer/vulkan/LooseGroundPass.zig.
static const uint under_first = tunnel_first + tunnel_around * tunnel_rings;
// How far over the floor that is, m: in front of the floor's own upper side, where one can see through it.
static const float under_lift = 0.001;

// What lies on the floor as it is seen through that, or where a floor has no lower side.
LooseVertex undersideAt(LooseGround* ground, LoosePatch patch, int2 corner)
{
    LooseSheet sheet = ground.bed.sheets[patch.sheet];
    float2 grid = float2(corner);
    float2 local = patch.corner + grid * patch.spacing;
    float3 before = float3(sheet.corner.x + local.x, sheet.base + untouchedAt(ground.bed, patch.sheet, local, float2(1.0)).floor, sheet.corner.y + local.y);
    float away = length(before - worldCamera());
    float moved = saturate((away - patch.morph_from) / (patch.morph_to - patch.morph_from));
    local -= frac(grid * 0.5 / float(patch.step)) * 2.0 * patch.spacing * float(patch.step) * moved;
    LooseSpot spot = untouchedAt(ground.bed, patch.sheet, local, unevenLeft(away));
    LooseCorner found;
    found.floor = sheet.base + spot.floor;
    found.world = float3(sheet.corner.x + local.x, found.floor + under_lift, sheet.corner.y + local.y);
    found.slope = float2(0.0);
    found.depth = spot.depth;
    found.light_place = sheetPlace(ground.bed, patch.sheet, local);
    found.insides = spot.insides;
    LooseVertex output = found.asVertex(patch);
    output.surface.normal = float3(0.0, -1.0, 0.0);
    output.place.tunnel = underside;
    return output;
}

[shader("vertex")]
LooseVertex looseVertex(uint vertex_index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    LooseGround* ground = worldLooseGround();
    if (vertex_index >= under_first)
    {
        uint own = vertex_index - under_first;
        return undersideAt(ground, ground.patches[instance], int2(own % corners_per_side, own / corners_per_side) - 1);
    }
    if (vertex_index >= tunnel_first)
        return tunnelVertex(ground, ground.tunnel_pieces[instance], vertex_index - tunnel_first);
    if (vertex_index >= rim_first)
        return rimVertex(ground, ground.rims[instance], vertex_index - rim_first);
    LoosePatch patch = ground.patches[instance];
    return cornerAt(ground, patch, int2(vertex_index % corners_per_side, vertex_index / corners_per_side) - 1).asVertex(patch);
}

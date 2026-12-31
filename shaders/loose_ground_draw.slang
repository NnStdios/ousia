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
// How far a side may go on past the other line that cuts the ground off, m, for both being the same to leave it.
static const float rim_past = 0.0005;
// How far each side goes on over the next, m, for no pixel between the two to be left out.
static const float rim_overlap = 0.0007;
// How far in under the edge the lip ends, m, which closes it where nothing is below that.
static const float rim_closes = 0.004;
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
        output.place = { patch.sheet, patch.slots, no_tunnel, 0.0 };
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

// Where the ground is cut off before a ledge, it wraps round that: a strip from where the cut goes through each triangle
// of its mesh, for one of the two lines and up to the other. Made of that triangle's own corners, so the two cannot come
// apart. So many corners along it, and down it, of which the last is back in under the edge. Must match
// src/renderer/vulkan/LooseGroundPass.zig.
static const uint rim_along = 5;
static const uint rim_down = 9;
static const uint rim_strip = rim_along * rim_down;
static const uint rim_corners = 2 * rim_strip;

LooseVertex rimVertex(LooseGround* ground, uint rim, uint index)
{
    LoosePatch patch = ground.patches[rim >> 7];
    uint line = (rim >> 6) & 1;
    int step = int(patch.step);
    int2 square = int2(rim & 7, (rim >> 3) & 7) * step;
    bool second = index >= rim_strip;
    index %= rim_strip;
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
    float2 others = float2(ends[0].insides[1 - line], ends[1].insides[1 - line]) + rim_past;
    if (count < 2 || all(others < 0.0))
    {
        LooseVertex none = corners[0].asVertex(patch);
        none.surface.position = float4(0.0);
        none.insides = { -1.0, -1.0 };
        return none;
    }
    // Only up to where the other line cuts it off, and there right at that, for both to end at the same corner.
    float2 reach = float2(0.0, 1.0);
    if (others.x < 0.0)
        reach.x = others.x / (others.x - others.y);
    if (others.y < 0.0)
        reach.y = others.x / (others.x - others.y);
    float overlap = rim_overlap / max(length(ends[1].world.xz - ends[0].world.xz), rim_overlap);
    reach += float2(-overlap, overlap);
    // Seen from outside its corners go to the left.
    float2 along = ends[1].world.xz - ends[0].world.xz;
    LooseCorner middle = ends[0].towards(ends[1], 0.5);
    float2 corner_of = ground.bed.sheets[patch.sheet].corner;
    float2 out_ = lipAt(ground.bed, patch.sheet, middle.world.xz - corner_of, middle.floor, 0.0).out_;
    if (dot(float2(along.y, -along.x), out_) < 0.0)
        reach = reach.yx;
    uint column = index / rim_down;
    uint row = index % rim_down;
    LooseCorner end = ends[0].towards(ends[1], lerp(reach.x, reach.y, float(column) / float(rim_along - 1)));
    float high = max(end.world.y - end.floor, 0.0);
    LooseLip there = lipAt(ground.bed, patch.sheet, end.world.xz - corner_of, end.floor, high);
    LooseVertex output = end.asVertex(patch);
    output.place.tunnel = lip;
    output.surface.color.x = high;
    output.insides = { 1.0, 1.0 };
    float3 world;
    float3 normal;
    if (row == rim_down - 1)
    {
        world = float3(end.world.x - there.out_.x * rim_closes, end.floor - 2.0 * under_lift, end.world.z - there.out_.y * rim_closes);
        normal = float3(-there.out_.x, -1.0, -there.out_.y);
    }
    else
    {
        // Closer together at its end, where it turns in under itself.
        float down = float(row) / float(rim_down - 2);
        float share = 1.0 - (1.0 - down) * (1.0 - down * 0.5);
        const float apart = 0.02;
        world = there.at(share);
        // A thin one has its top and its end at one place.
        float3 below = there.at(min(share + apart, 1.0)) - there.at(share - (share + apart > 1.0 ? apart : 0.0)) - float3(0.0, 1e-5, 0.0);
        float2 beside = float2(there.out_.y, -there.out_.x) * apart;
        LooseLip next = there;
        next.edge += float3(beside.x, 0.0, beside.y);
        normal = normalize(cross(next.at(share) - world, below));
        normal *= dot(normal.xz, there.out_) < 0.0 ? -1.0 : 1.0;
        float3 top = normalize(float3(-end.slope.x, 1.0, -end.slope.y));
        normal = normalize(lerp(top, normal, smoothstep(0.0, 0.3, share)));
    }
    output.surface.world = world;
    output.surface.position = worldPosition(world);
    output.surface.normal = normalize(normal);
    return output;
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
    output.place = { piece.sheet, no_slot, piece.tunnel, 0.0 };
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

// From these vertices on they are those of the meshes that sheets have of their own (`LooseGroundSkin`), by their number
// among all of them, and of the rows round the edges of those. Must match src/renderer/vulkan/LooseGroundPass.zig.
static const uint skin_top_first = 1 << 24;
static const uint skin_edge_first = 1 << 25;
static const uint skin_rows = 16;
// How far under the floor the last row lies, m.
static const float skin_under = 0.003;
// How far a sheet's border hangs down, m, to hide what rounding leaves open there.
static const float skin_seam_hangs = 0.08;

LooseVertex skinVertexAt(SkinVertex v, SkinTop top, float3 world, float3 normal, float2 light_at, uint kind)
{
    WorldVertex surface;
    surface.world = world;
    surface.position = worldPosition(world);
    surface.normal = normal;
    surface.tangent = float4(1.0, 0.0, 0.0, 1.0);
    surface.color = float4(top.height, top.share, top.full, top.depth);
    surface.uv = world.xz;
    // Of a triangle over two sheets each corner has its own, so it is only looked up per pixel.
    surface.lightmap_uv = light_at;
    LooseVertex output;
    output.surface = surface;
    output.place = { v.sheet(), top.slots, kind, 0.0 };
    output.insides = { 1.0, 1.0 };
    return output;
}

// One of its corners on its way onto another.
LooseVertex slid(LooseVertex from, LooseVertex to, float share)
{
    LooseVertex output = to;
    output.surface.world = lerp(from.surface.world, to.surface.world, share);
    output.surface.position = worldPosition(output.surface.world);
    output.surface.normal = lerp(normalize(from.surface.normal), normalize(to.surface.normal), share);
    output.surface.tangent = lerp(from.surface.tangent, to.surface.tangent, share);
    output.surface.color = lerp(from.surface.color, to.surface.color, share);
    output.surface.uv = lerp(from.surface.uv, to.surface.uv, share);
    output.surface.lightmap_uv = lerp(from.surface.lightmap_uv, to.surface.lightmap_uv, share);
    output.place = from.place;
    output.place.falls = lerp(from.place.falls, to.place.falls, share);
    return output;
}

LooseVertex skinTopVertex(LooseGround* ground, SkinVertex v)
{
    SkinTop top = skinTopAt(ground, v, worldCamera());
    return skinVertexAt(v, top, v.at + float3(0.0, top.height, 0.0), float3(-top.slope.x, 1.0, -top.slope.y), v.lightAt(), skin_top);
}

// The vertex `number` of a piece whose first is `instance`, but for `skin_pressed`.
LooseVertex slidingTopVertex(LooseGround* ground, uint instance, uint number)
{
    SkinVertex v = ground.skin_vertices[number];
    float share = v.slide(skinAway(instance, v.at, worldCamera()));
    if (share <= 0.0)
        return skinTopVertex(ground, v);
    LooseVertex to = skinTopVertex(ground, ground.skin_vertices[(instance & ~skin_pressed) + v.onto()]);
    return share < 1.0 ? slid(skinTopVertex(ground, v), to, share) : to;
}

// Which row round an edge a corner of `row` is on, of `skin_rows`: far off there are only half as many, and then a quarter.
// Must match `skin_rows_drawn` in src/renderer/vulkan/LooseGroundPass.zig.
float skinRowAt(uint row, float away)
{
    if (row >= skin_rows - 2 || row % 4 == 0)
        return float(row);
    float half_ = float(row - row % 2);
    return row % 2 == 1 ? lerp(float(row), half_, skinSlideAt(1, away)) : lerp(half_, half_ - 2.0, skinSlideAt(2, away));
}

LooseVertex skinEdgeVertex(LooseGround* ground, SkinRing ring, float row)
{
    SkinVertex v = ground.skin_vertices[ring.vertex];
    SkinTop top = skinTopAt(ground, v, worldCamera());
    float3 normal = float3(-top.slope.x, 1.0, -top.slope.y);
    float3 world = v.at + float3(0.0, top.height, 0.0);
    if (ring.isSeam())
    {
        float low = min(top.height, max(top.height - skin_seam_hangs, -skin_under));
        world.y = v.at.y + lerp(top.height, low, row / float(skin_rows - 1));
        return skinVertexAt(v, top, world, normal, v.lightAt(), skin_top);
    }
    SkinRound round_ = skinRoundAt(ground.bed, ring, v.at, top);
    float2 out_ = ring.out_();
    if (top.height > 0.0 && row > 0.0)
    {
        const float apart = 0.03;
        float share = row / float(skin_rows - 2);
        float2 past = share > 1.0 ? float2(-round_closes, -skin_under) : round_.at(share);
        world = v.at + float3(out_.x * past.x, past.y, out_.y * past.x);
        float2 way = round_.at(min(share + apart, 1.0)) - round_.at(max(min(share, 1.0) - apart, 0.0));
        // Turned a quarter from the way down.
        float3 side = float3(-out_.x * way.y, way.x, -out_.y * way.y);
        side = normalize(side + float3(0.0, 1e-5, 0.0));
        normal = normalize(lerp(normalize(normal), side, smoothstep(0.0, 0.2, share)));
    }
    LooseVertex output = skinVertexAt(v, top, world, normal, v.lightAt(), skin_edge);
    // What `SkinNear` needs.
    output.surface.color.y = v.at.y;
    output.surface.uv = v.at.xz;
    output.surface.tangent = float4(out_ * (1.0 - 0.99 * ring.gap()), round_.out_, round_.hangs);
    output.place.falls = round_.falls;
    return output;
}

// The corner `index` of the run `instance`, but for `skin_pressed`.
LooseVertex slidingEdgeVertex(LooseGround* ground, uint instance, uint index)
{
    SkinRun run = ground.skin_runs[instance & ~skin_pressed];
    uint number = run.first + min(index / skin_rows, run.count() - 1);
    SkinRing ring = ground.skin_rings[number];
    float away = skinAway(instance, ground.skin_vertices[ring.vertex].at, worldCamera());
    float row = skinRowAt(index % skin_rows, away);
    float share = ring.back() != 0 ? skinSlideAt(run.level(), away) : 0.0;
    if (share <= 0.0)
        return skinEdgeVertex(ground, ring, row);
    LooseVertex to = skinEdgeVertex(ground, ground.skin_rings[uint(int(number) + ring.back())], row);
    return share < 1.0 ? slid(skinEdgeVertex(ground, ring, row), to, share) : to;
}

[shader("vertex")]
LooseVertex looseVertex(uint vertex_index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    LooseGround* ground = worldLooseGround();
    if (vertex_index >= skin_edge_first)
        return slidingEdgeVertex(ground, instance, vertex_index - skin_edge_first);
    if (vertex_index >= skin_top_first)
        return slidingTopVertex(ground, instance, vertex_index - skin_top_first);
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

// What was pressed in is finer than the sheets' own mesh, so where that is off by more than so much of how far away it is,
// its triangles are divided into finer ones, whose sides are at least so long, m; looked for at so many places along a side.
static const float finer_off = 0.0007;
static const float finer_side = 0.01;
static const uint finer_looks = 3;
// From how far to how far off that ends, m. The last must match `finer_reach` in src/renderer/LooseGroundSkin.zig.
static const float2 finer_mesh = float2(8.0, 14.0);

struct LooseFinerVertex
{
    LooseVertex corner;
    nointerpolation uint is_on_ring : TEXCOORD6;
};

struct LooseFinerSides
{
    float sides[3] : SV_TessFactor;
    float inside : SV_InsideTessFactor;
};

[shader("vertex")]
LooseFinerVertex looseFinerVertex(uint vertex_index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    LooseGround* ground = worldLooseGround();
    uint number = vertex_index - skin_top_first;
    LooseFinerVertex output;
    output.corner = slidingTopVertex(ground, instance, number);
    output.is_on_ring = ground.skin_vertices[number].isOnRing() ? 1 : 0;
    return output;
}

// How far `at`, world x and z, is outside of a sheet, m.
float outsideOf(LooseGround* ground, uint sheet, float2 at)
{
    float2 local = at - ground.bed.sheets[sheet].corner;
    float2 past = max(max(-local, local - ground.size), 0.0);
    return max(past.x, past.y);
}

// What was pressed in at `at`, world x and z, of `place`'s sheet.
LooseTiles pressedTilesAt(LooseGround* ground, LoosePlace place, float2 at)
{
    return tilesAt(ground, place.sheet, place.slots, clamp(at - ground.bed.sheets[place.sheet].corner, 0.0, ground.size), worldCamera().xz);
}

// `evenedAt` for `at`, world x and z, of `place`'s sheet, `away` m off.
float evenedOn(LooseGround* ground, LoosePlace place, float2 at, float away)
{
    return evenedAt(ground, place.sheet, clamp(at - ground.bed.sheets[place.sheet].corner, 0.0, ground.size), away);
}

// How high it lies where `pressed` m are added, `color` being as `skinVertexAt` has it, blended.
float finerHeight(float4 color, float pressed)
{
    LooseSpot spot;
    spot.share = color.y;
    spot.full = color.z;
    spot.depth = color.w;
    return meshHeight(spot, max(color.w + pressed, 0.0));
}

// Which of the two sheets `at`, world x and z, is on.
LoosePlace placeOn(LooseGround* ground, LoosePlace a, LoosePlace b, float2 at)
{
    float off = outsideOf(ground, a.sheet, at) - outsideOf(ground, b.sheet, at);
    return off < 0.0 || (off == 0.0 && a.sheet <= b.sheet) ? a : b;
}

// Into how many the side between `a` and `b` is divided. By nothing but those two, and the same from either end, so that
// both its triangles agree on it.
float finerSide(LooseGround* ground, LooseFinerVertex a, LooseFinerVertex b)
{
    // What goes round the edge from there, or hangs down there, is not divided.
    if (a.is_on_ring != 0 && b.is_on_ring != 0)
        return 1.0;
    float3 a_at = a.corner.surface.world;
    float3 b_at = b.corner.surface.world;
    bool swapped = a_at.x != b_at.x ? a_at.x > b_at.x : a_at.z > b_at.z;
    LooseVertex from = swapped ? b.corner : a.corner;
    LooseVertex to = swapped ? a.corner : b.corner;
    float away = distance((from.surface.world + to.surface.world) * 0.5, worldCamera());
    if (away >= finer_mesh.y)
        return 1.0;
    // How far what lies there is off the straight line between the two, m.
    float off = 0.0;
    float ends[2] = { max(from.surface.color.x, 0.0), max(to.surface.color.x, 0.0) };
    for (uint i = 1; i <= finer_looks; i++)
    {
        float share = float(i) / float(finer_looks + 1);
        float2 at = lerp(from.surface.world.xz, to.surface.world.xz, share);
        LoosePlace place = placeOn(ground, from.place, to.place, at);
        LooseTiles tiles = pressedTilesAt(ground, place, at);
        if (!tiles.touched)
            continue;
        float4 color = lerp(from.surface.color, to.surface.color, share);
        float pressed = evenedOut(tiles.readDrawn(ground, color.w, false).x, evenedOn(ground, place, at, away));
        off = max(off, abs(max(finerHeight(color, pressed), 0.0) - lerp(ends[0], ends[1], share)));
    }
    // That gets less with the square of how many there are.
    float count = sqrt(off / (finer_off * max(away, 1.0)));
    count = clamp(count, 1.0, max(distance(from.surface.world.xz, to.surface.world.xz) / finer_side, 1.0));
    return lerp(count, 1.0, smoothstep(finer_mesh.x, finer_mesh.y, away));
}

// Whether all of a triangle is past the same side of the picture, with some room for what is divided.
bool isOutside(InputPatch<LooseFinerVertex, 3> corners)
{
    bool2 past_low = true;
    bool2 past_high = true;
    for (uint i = 0; i < 3; i++)
    {
        float4 at = corners[i].corner.surface.position;
        float room = 1.05 * at.w + 0.1;
        past_low = past_low && at.xy < -room;
        past_high = past_high && at.xy > room;
    }
    return any(past_low) || any(past_high);
}

LooseFinerSides finerSides(InputPatch<LooseFinerVertex, 3> corners)
{
    LooseGround* ground = worldLooseGround();
    LooseFinerSides found;
    if (isOutside(corners))
    {
        found.sides[0] = found.sides[1] = found.sides[2] = found.inside = 0.0;
        return found;
    }
    found.sides[0] = finerSide(ground, corners[1], corners[2]);
    found.sides[1] = finerSide(ground, corners[2], corners[0]);
    found.sides[2] = finerSide(ground, corners[0], corners[1]);
    found.inside = max(found.sides[0], max(found.sides[1], found.sides[2]));
    return found;
}

[shader("hull")]
[domain("tri")]
[partitioning("fractional_odd")]
[outputtopology("triangle_cw")]
[outputcontrolpoints(3)]
[patchconstantfunc("finerSides")]
LooseFinerVertex looseFinerSides(InputPatch<LooseFinerVertex, 3> corners, uint corner : SV_OutputControlPointID)
{
    return corners[corner];
}

[shader("domain")]
[domain("tri")]
[partitioning("fractional_odd")]
[outputtopology("triangle_cw")]
LooseVertex looseFinerCorner(LooseFinerSides sides, float3 shares : SV_DomainLocation, const OutputPatch<LooseFinerVertex, 3> corners)
{
    LooseGround* ground = worldLooseGround();
    LooseVertex output = corners[0].corner;
    // Without rounding that goes by the order of the corners, or cracks would open between two triangles.
    precise float3 world = corners[0].corner.surface.world * shares.x + corners[1].corner.surface.world * shares.y + corners[2].corner.surface.world * shares.z;
    precise float4 color = corners[0].corner.surface.color * shares.x + corners[1].corner.surface.color * shares.y + corners[2].corner.surface.color * shares.z;
    float3 normal = float3(0.0);
    float2 light_at = float2(0.0);
    LoosePlace place = corners[0].corner.place;
    float least = 1e9;
    for (uint i = 0; i < 3; i++)
    {
        // Where it goes on as the rows round the edge, which are not as smooth.
        if (shares[i] >= 1.0 && corners[i].is_on_ring != 0)
            return corners[i].corner;
        if (shares[i] <= 0.0)
            continue;
        LooseVertex own = corners[i].corner;
        normal += normalize(own.surface.normal) * shares[i];
        light_at += own.surface.lightmap_uv * shares[i];
        // Of a triangle over two sheets, the one that this is on.
        float outside = outsideOf(ground, own.place.sheet, world.xz);
        if (outside < least || (outside == least && own.place.sheet < place.sheet))
        {
            least = outside;
            place = own.place;
        }
    }
    LooseTiles tiles = pressedTilesAt(ground, place, world.xz);
    if (tiles.touched)
    {
        float away = distance(world, worldCamera());
        float plainly = smoothstep(finer_mesh.x, finer_mesh.y, away);
        // Smoothly, or lumps as small as the cells would have teeth.
        float pressed = plainly < 1.0 ? tiles.readDrawn(ground, color.w, true).x * (1.0 - plainly) : 0.0;
        if (plainly > 0.0)
            pressed += tiles.readDrawn(ground, color.w, false).x * plainly;
        float height = finerHeight(color, evenedOut(pressed, evenedOn(ground, place, world.xz, away)));
        world.y += height - color.x;
        color.x = height;
    }
    output.surface.world = world;
    output.surface.position = worldPosition(world);
    output.surface.normal = normal;
    output.surface.color = color;
    output.surface.uv = world.xz;
    output.surface.lightmap_uv = light_at;
    output.place = corners[0].corner.place;
    return output;
}

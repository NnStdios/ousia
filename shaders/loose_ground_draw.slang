// The corners of loose ground (`LooseGroundSkin`), and of the walls of tunnels through it; the fragment
// stage is `looseMain` of the game's surface shader.

import scene;
import loose_ground;
import world_pass;

struct LooseVertex
{
    WorldVertex surface;
    LoosePlace place;
};

// The first vertices are those of a tunnel's wall, `tunnel_around` for each ring of it, the last few of them for a
// round end. Must match src/renderer/vulkan/LooseGroundPass.zig.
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
    return output;
}

// From these vertices on they are those of the ground's mesh, by their number among all of them, and of the rows round the edges of those. Must match src/renderer/vulkan/LooseGroundPass.zig.
static const uint skin_top_first = 1 << 24;
static const uint skin_edge_first = 1 << 25;
static const uint skin_rows = 16;
// How far under the floor the last row lies, m.
static const float skin_under = 0.003;
// How far a sheet's border hangs down, m, to hide what rounding leaves open there.
static const float skin_seam_hangs = 0.08;
// How far over the floor its lower side is, m: in front of the floor's own upper side, where one can see through that.
static const float under_lift = 0.001;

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

LooseVertex skinTopVertex(LooseGround* ground, SkinVertex v, bool from_below)
{
    SkinTop top = skinTopAt(ground, v, worldCamera());
    if (from_below)
        return skinVertexAt(v, top, v.at + float3(0.0, under_lift, 0.0), float3(0.0, -1.0, 0.0), v.lightAt(), underside);
    return skinVertexAt(v, top, v.at + float3(0.0, top.height, 0.0), float3(-top.slope.x, 1.0, -top.slope.y), v.lightAt(), skin_top);
}

// The vertex `number` of a piece whose first is `instance`, but for `skin_flags`.
LooseVertex slidingTopVertex(LooseGround* ground, uint instance, uint number)
{
    bool from_below = (instance & skin_from_below) != 0;
    SkinVertex v = ground.skin_vertices[number];
    float share = v.slide(skinAway(instance, v.at, worldCamera()));
    if (share <= 0.0)
        return skinTopVertex(ground, v, from_below);
    LooseVertex to = skinTopVertex(ground, ground.skin_vertices[(instance & ~skin_flags) + v.onto()], from_below);
    return share < 1.0 ? slid(skinTopVertex(ground, v, from_below), to, share) : to;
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

// Where `ring` is `share` of the way round, world.
float3 skinRimAt(LooseGround* ground, SkinRing ring, float share)
{
    SkinVertex v = ground.skin_vertices[ring.vertex];
    SkinTop top = skinTopAt(ground, v, worldCamera());
    float2 past = skinRoundAt(ground.bed, ring, v.at, top).at(share);
    float2 out_ = ring.out_();
    return v.at + float3(out_.x * past.x, past.y, out_.y * past.x);
}

// How a row faces at `world`, `share` of the way round, that goes on round along `way`, where it changes from `before` to
// `after`, the rings beside: where a gap begins that it closes it goes down along the edge, too. `side` is how it would on
// an edge that is the same all along.
float3 skinRimFacing(LooseGround* ground, SkinRing before, SkinRing after, float share, float3 way, float3 side)
{
    float3 edge = ground.skin_vertices[after.vertex].at - ground.skin_vertices[before.vertex].at;
    float3 along = skinRimAt(ground, after, share) - skinRimAt(ground, before, share);
    float3 found = cross(along, way) * (dot(cross(edge, way), side) < 0.0 ? -1.0 : 1.0);
    float size = length(found);
    return size > 1e-9 ? found / size : side;
}

// `before` and `after` are the numbers of the rings beside it.
LooseVertex skinEdgeVertex(LooseGround* ground, SkinRing ring, float row, uint before, uint after)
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
        SkinRing from = ground.skin_rings[before];
        SkinRing to = ground.skin_rings[after];
        if (from.gap() != to.gap() && !from.isSeam() && !to.isSeam())
            side = skinRimFacing(ground, from, to, min(share, 1.0), float3(out_.x * way.x, way.y, out_.y * way.x), side);
        normal = normalize(lerp(normalize(normal), side, smoothstep(0.0, 0.2, share)));
    }
    LooseVertex output = skinVertexAt(v, top, world, normal, v.lightAt(), skin_edge);
    // What `SkinNear` needs.
    output.surface.color.y = v.at.y;
    output.surface.uv = v.at.xz;
    output.surface.tangent = float4(out_ * (1.0 - skin_gap_shorter * ring.gap()), round_.out_, round_.hangs);
    output.place.falls = round_.falls;
    return output;
}

// The corner `index` of the run `instance`, but for `skin_flags`.
LooseVertex slidingEdgeVertex(LooseGround* ground, uint instance, uint index)
{
    SkinRun run = ground.skin_runs[instance & ~skin_flags];
    uint number = run.first + min(index / skin_rows, run.count() - 1);
    SkinRing ring = ground.skin_rings[number];
    float away = skinAway(instance, ground.skin_vertices[ring.vertex].at, worldCamera());
    float row = skinRowAt(index % skin_rows, away);
    float share = ring.back() != 0 ? skinSlideAt(run.level(), away) : 0.0;
    uint last = run.first + run.count() - 1;
    uint before = max(number, run.first + 1) - 1;
    uint after = min(number + 1, last);
    if (share <= 0.0)
        return skinEdgeVertex(ground, ring, row, before, after);
    uint onto = uint(int(number) + ring.back());
    bool is_here = onto >= run.first && onto <= last;
    LooseVertex to = skinEdgeVertex(ground, ground.skin_rings[onto], row, is_here ? max(onto, run.first + 1) - 1 : onto, is_here ? min(onto + 1, last) : onto);
    return share < 1.0 ? slid(skinEdgeVertex(ground, ring, row, before, after), to, share) : to;
}

[shader("vertex")]
LooseVertex looseVertex(uint vertex_index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    LooseGround* ground = worldLooseGround();
    if (vertex_index >= skin_edge_first)
        return slidingEdgeVertex(ground, instance, vertex_index - skin_edge_first);
    if (vertex_index >= skin_top_first)
        return slidingTopVertex(ground, instance, vertex_index - skin_top_first);
    return tunnelVertex(ground, ground.tunnel_pieces[instance], vertex_index);
}

// What was pressed in is finer than the ground's mesh, so where that is off by more than so much of how far away it is,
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

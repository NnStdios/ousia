// The static world: one mesh in world space drawn surface by surface, each
// with a material and a lightmap (bindless, by slot) from push constants,
// and its answer to the sky (two more images) where the sky is live.
// Surfaces without a lightmap get the open sky, or a fixed sun and sky.
// Lightmaps hold no direction, so baked light ignores normal maps; only
// dynamic lights and the sky's answer show them.

import scene;
import glass;
import ground_fog;
import ground_fogs;
import loose_ground;
import ousia_noise;
__exported import ousia_surface;

// Must match `DrawConstants` in src/renderer/vulkan/WorldPass.zig.
struct DrawConstants
{
    Material material;
    Vertex* vertices;
    Scene* scene;
    // What the game's shader reads; see `surfaceInput`.
    uint* shader_data;
    // The material's sections, written for transparent and layered ones and those with a subsurface.
    Sections* sections;
    // Slot in `textures` of the lightmap; 0 means none.
    uint lightmap;
    // Slots in `textures` of the surface's answer to the sky: the share of
    // the sky each texel sees in the low 16 bits, its mean direction to it,
    // stored as 0.5 + 0.5 * xyz, in the high; 0 means none.
    uint sky_lightmaps;
};

[[vk::push_constant]]
ConstantBuffer<DrawConstants> draw;

public struct WorldVertex
{
    public float4 position : SV_Position;
    public float3 world : POSITION0;
    public float3 normal : NORMAL0;
    public float4 tangent : TANGENT0;
    public float4 color : COLOR0;
    public float2 uv : TEXCOORD0;
    public float2 lightmap_uv : TEXCOORD1;
};

public float4 worldPosition(float3 world)
{
    return mul(float4(world, 1.0), draw.scene.view_projection);
}

public float3 worldCamera()
{
    return draw.scene.camera.xyz;
}

// What `LooseGroundPass` draws has this in place of vertices.
public LooseGround* worldLooseGround()
{
    return (LooseGround*)draw.vertices;
}

public WorldVertex worldVertex(uint vertex_index)
{
    Vertex v = draw.vertices[vertex_index];
    WorldVertex output;
    output.position = worldPosition(v.position);
    output.world = v.position;
    output.normal = v.normal;
    output.tangent = v.tangent;
    float4 color = unpackColor(v.color);
    output.color = float4(srgbToLinear(color.rgb), color.a);
    output.uv = v.uv;
    output.lightmap_uv = v.lightmap_uv;
    return output;
}

// The lightmap image in `slot`. Up close, where its texels cover many pixels,
// it is read smoothly, so that shadows' edges have no steps.
float3 lightmapRead(uint slot, float2 uv)
{
    Texture2D image = textures[NonUniformResourceIndex(slot)];
    float2 size;
    image.GetDimensions(size.x, size.y);
    float2 texels = fwidth(uv) * size;
    float smooth = saturate(2.0 - 2.0 * max(texels.x, texels.y));
    float3 plain = smooth < 1.0 ? image.SampleLevel(clamp_sampler, uv, 0.0).rgb : float3(0.0);
    return smooth > 0.0 ? lerp(plain, cubicRead(slot, uv, 1.0 / size, 0.0), smooth) : plain;
}

// What a surface with this baked light, and answer to the sky, is lit by.
float3 bakedLight(float3 normal, float2 uv, uint lightmap, uint sky_color, uint sky_direction, bool plain)
{
    float3 light = lightmap == 0
        ? sceneLight(draw.scene, normal)
        : (plain ? textures[NonUniformResourceIndex(lightmap)].SampleLevel(clamp_sampler, uv, 0.0).rgb : lightmapRead(lightmap, uv));
    if (sky_color == 0)
        return light;
    float3 color = plain ? textures[NonUniformResourceIndex(sky_color)].SampleLevel(clamp_sampler, uv, 0.0).rgb : lightmapRead(sky_color, uv);
    float3 direction = textures[NonUniformResourceIndex(sky_direction)].SampleLevel(clamp_sampler, uv, 0.0).rgb * 2.0 - 1.0;
    return light + skyResponse(draw.scene, color, direction);
}

void worldLight(WorldVertex v, Surface surface, out float3 light, out float3 reflected)
{
    light = bakedLight(surface.normal, v.lightmap_uv, draw.lightmap, draw.sky_lightmaps & 0xffff, draw.sky_lightmaps >> 16, false);
    reflected = reflectedLight(draw.scene, surface, v.world, light, light);
}

float gridShade(WorldVertex v, Surface surface)
{
    return 1.0 - (hasGrid(draw.material) ? grid_strength * gridLine(v.world, surface.normal) : 0.0);
}

float4 worldColor<let detailed : bool>(WorldVertex v, Surface surface)
{
    float grid = gridShade(v, surface);
    float3 light;
    float3 reflected;
    worldLight(v, surface, light, reflected);
    return float4(shade<detailed>(draw.scene, surface, v.world, light, reflected) * grid, 1.0);
}

// For opaque and masked materials with a subsurface, not spreading its light over the screen.
float4 worldSubsurfaceColor(WorldVertex v, Surface surface)
{
    Bend bend = bendOf(normalize(v.normal), v.world, surfaceSpread(surface));
    return float4(joinedLight(worldSplitLight(v, surface, bend)) * gridShade(v, surface), 1.0);
}

// The same with its light to be spread over the screen.
SplitOutput worldSplitOutput(WorldVertex v, Surface surface)
{
    return splitOutput(draw.scene, worldSplitLight(v, surface, noBend()), surfaceSpread(surface), gridShade(v, surface), v.world);
}

SplitLight worldSplitLight(WorldVertex v, Surface surface, Bend bend)
{
    float3 light;
    float3 reflected;
    worldLight(v, surface, light, reflected);
    FarSide far = farSide(draw.scene, draw.sections, surface, v.world, v.position, v.normal);
    float3 entering;
    if (draw.lightmap == 0)
        entering = far.entering(light, far.shows() ? sceneLight(draw.scene, far.normal) : float3(0.0));
    else // which does not say what light is behind, so what is not a thin wall counts as solid
        entering = isThinWalled(draw.sections) ? far.kept * light : light;
    return splitLight(draw.scene, surface, v.world, light, reflected, entering, far, bend);
}

public float4 worldSubsurface(WorldVertex v, bool front_face)
{
    Surface surface = readSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    readSubsurface(draw.sections, v.uv, surface);
    return worldSubsurfaceColor(v, surface);
}

public SplitOutput worldSubsurfaceSplit(WorldVertex v, bool front_face)
{
    Surface surface = readSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    readSubsurface(draw.sections, v.uv, surface);
    return worldSplitOutput(v, surface);
}

float4 worldGlassColor(WorldVertex v, Surface surface)
{
    float3 light;
    float3 reflected;
    worldLight(v, surface, light, reflected);
    return glassColor<true>(draw.scene, draw.sections, surface, v.world, v.position, v.uv, light, reflected);
}

TintedGlass worldGlassTintedColor(WorldVertex v, Surface surface)
{
    float3 light;
    float3 reflected;
    worldLight(v, surface, light, reflected);
    return glassTinted<true>(draw.scene, draw.sections, surface, v.world, v.position, v.uv, light, reflected);
}

// For materials letting light through; see `Material.letsLightThrough`.
public float4 worldGlass(WorldVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return worldGlassColor(v, readBlendedSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// As `worldGlass`, with no copy of what is behind; see `glassTinted`.
public TintedGlass worldGlassTinted(WorldVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return worldGlassTintedColor(v, readBlendedSurface<true>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// The back faces of glass, into `GlassTargets.back_format`.
public float2 worldGlassBack(WorldVertex v)
{
    return glassBack(draw.sections, v.position, readOpaqueSurface<false>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, true).normal);
}

// The depth of a layer peeled from transparent things; see `GlassPass.beginPeel`.
public void worldPeel(WorldVertex v)
{
    peelOut(draw.sections, v.position);
}

public float4 worldOpaque<let detailed : bool>(WorldVertex v, bool front_face)
{
    return worldColor<detailed>(v, readOpaqueSurface<detailed>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

public float4 worldMasked<let detailed : bool>(WorldVertex v, bool front_face)
{
    return worldColor<detailed>(v, readSurface<detailed>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face));
}

// Premultiplied by its opacity, behind the ground fog in front of it.
float4 worldBlendedColor<let detailed : bool>(WorldVertex v, Surface surface)
{
    return groundFogOver(groundFogBefore(draw.scene, v.world, v.position), blended(worldColor<detailed>(v, surface).rgb, surface.opacity));
}

public float4 worldBlended<let detailed : bool>(WorldVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    Surface surface = readBlendedSurface<detailed>(draw.material, draw.sections, v.uv, v.color, v.normal, v.tangent, front_face);
    return worldBlendedColor<detailed>(v, surface);
}

// For `Frame.Format.mask` targets.
public float4 worldMask(WorldVertex v)
{
    return maskSurface(draw.material, v.uv, v.color);
}

public SurfaceInput worldInput<let detailed : bool>(WorldVertex v, bool front_face)
{
    return surfaceInput(draw.material, draw.sections, draw.scene, draw.shader_data, v.world, v.world, v.uv, v.lightmap_uv, float4(0.0), v.color, v.normal, v.tangent, front_face, detailed);
}

// The world as a game's shader draws it.
public float4 shadedWorld<S : ISurfaceShader, let detailed : bool, let masked : bool>(WorldVertex v, bool front_face)
{
    Surface surface = S.surface(worldInput<detailed>(v, front_face));
    if (masked)
        cutOut(draw.material, surface.opacity);
    return worldColor<detailed>(v, surface);
}

// Farther cells than this, in pixels each, show no slope of their own, or they would flicker.
static const float loose_cell_pixels_min = 0.3;
// The most spots that what was pressed in is looked at for one pixel, along how it is seen: far off a pixel is much longer
// than it is wide.
static const uint loose_looks = 4;
// What is seen flatter than this, as the sine, is looked at as if it were not.
static const float loose_flattest = 0.08;

// Whose patch a pixel of loose ground is of. Never blended, not even between equal corners: seen from the
// edge up close that divides by next to nothing, and what is read by such an index lies outside of all memory.
public struct LoosePlace
{
    public nointerpolation uint sheet : TEXCOORD2;
    // As `LoosePatch.slots`.
    public nointerpolation uint slots : TEXCOORD3;
    // Which tunnel's wall it is, `no_tunnel`, `underside`, or `lip`.
    public nointerpolation uint tunnel : TEXCOORD4;
    // `SkinRound.falls`, blended.
    public float falls : TEXCOORD5;
};

// How far a tunnel's wall goes on over the ground's surface, m, for no gap to be between the two, and how far that goes into it.
static const float tunnel_over = 0.003;
static const float tunnel_into = 0.0015;
// How fast light is lost on its way into the ground, for each width of a tunnel: red first, as in snow.
static const float3 tunnel_lost = float3(1.0, 0.72, 0.45);
static const float3 tunnel_light_least = float3(0.2, 0.26, 0.33);

// The wall of a tunnel: only where there is ground round it, and no other tunnel.
float4 shadedTunnel<S : ISurfaceShader>(WorldVertex v, LoosePlace place, LooseGround* ground)
{
    float3 eye = draw.scene.camera.xyz;
    float2 local = v.world.xz - ground.bed.sheets[place.sheet].corner;
    if (any(local < 0.0) || any(local >= ground.size))
        discard;
    SurfaceInput input = worldInput<false>(v, true);
    input.loose = looseInput(ground, place.sheet, eye.xz, 0.0, 0.0, 0.0, 0.01);
    LooseTop top = looseTopAt(input, v.world.xz);
    LooseSpot spot = untouchedAt(ground.bed, place.sheet, local, float2(0.0));
    float under = top.top - v.world.y;
    // Past the edge of the floor there is only what wraps round that, which has its own walls.
    if (any(spot.insides <= 0.0) || !top.is_there || v.world.y < top.floor - 0.01)
        discard;
    if (under < -tunnel_over || isTunnelledOut(ground, v.world, place.tunnel, tunnel_into, eye, top.floor, spot.depth))
        discard;
    LooseTunnel tunnel = ground.tunnels[place.tunnel];
    input.loose.depth = v.world.y - top.floor;
    // How it faces, with its lumps, as its corners are too far apart for them.
    float3 facing = normalize(cross(ddy(v.world), ddx(v.world)));
    facing *= dot(facing, v.normal) < 0.0 ? -1.0 : 1.0;
    input.normal = normalize(normalize(v.normal) + 0.6 * facing);
    Surface surface = S.surface(input);
    surface.relief = noRelief();
    float2 insides = spot.insides;
    float deep = max(min(under, min(insides.x, insides.y)), 0.0) / (2.0 * tunnel.half_width);
    float3 open = max(1.0 / (1.0 + tunnel_lost * deep), tunnel_light_least);
    // The baked light is that of the ground's top, by which way it faces there.
    float3 light = bakedLight(normalize(surface.normal + float3(0.0, 1.0, 0.0)), v.lightmap_uv, ground.light, ground.sky_color, ground.sky_direction, true);
    float3 reflected = reflectedLight(draw.scene, surface, v.world, light, light);
    return float4(shadeGround(draw.scene, surface, v.world, light * open, reflected * open, normalize(v.normal)), 1.0);
}

// How deep the ground is, m, that light comes down through as through a tunnel's wall one width thick.
static const float under_light_depth = 0.12;
// So far in from where the floor ends, m, that ends, or its side would be seen from beside the floor.
static const float under_in = 0.01;

// What lies on a floor, seen from below: flat, and lit by what comes down through it.
float4 shadedUnderside<S : ISurfaceShader>(WorldVertex v, LoosePlace place, LooseGround* ground)
{
    float3 eye = draw.scene.camera.xyz;
    float2 local = clamp(v.world.xz - ground.bed.sheets[place.sheet].corner, 0.0, ground.size);
    LooseSpot spot = untouchedAt(ground.bed, place.sheet, local, float2(1.0));
    if (any(spot.insides < under_in))
        discard;
    LooseTiles tiles = tilesAt(ground, place.sheet, place.slots, local, eye.xz);
    float pressed = tiles.touched ? tiles.readDrawn(ground, spot.depth, false).x : 0.0;
    float depth = spot.depth + pressed;
    if (spot.share <= 0.0 || depth < thinnestAt(spot.share))
        discard;
    if (isTunnelledOut(ground, v.world, no_tunnel, tunnel_into, eye, ground.bed.sheets[place.sheet].base + spot.floor, spot.depth))
        discard;
    SurfaceInput input = worldInput<false>(v, true);
    input.loose = looseInput(ground, place.sheet, eye.xz, depth, pressed, 0.0, cellSize(ground, tiles.share));
    Surface surface = S.surface(input);
    surface.normal = v.normal;
    surface.relief = noRelief();
    float3 open = max(exp(-tunnel_lost * depth / under_light_depth), tunnel_light_least);
    float3 light = bakedLight(float3(0.0, 1.0, 0.0), v.lightmap_uv, ground.light, ground.sky_color, ground.sky_direction, true) * open;
    return float4(shadeGround(draw.scene, surface, v.world, light, light, v.normal), 1.0);
}

// How far a ray is followed through a lip that a tunnel is in, m, and in how many steps of what length; so near what it
// meets, m, it is there.
static const float lip_through = 0.22;
static const float lip_march = 0.012;
static const uint lip_marches = 30;
static const float lip_met = 0.0008;
// The same for the rows round an edge of a sheet's own mesh.
static const float skin_through = 0.36;
static const uint skin_marches = 42;

// Follows a ray from `from` m past `start` on, up to `to`, until it meets what is solid there: `met` is how far past
// `start` that is, `normal` how the tunnel's wall it is in faces. False where it meets nothing, or what it begins in.
bool seenInside<N : INearEdge>(N near, float3 start, float3 along, float from, float to, uint marches, bool may_begin, out float met, inout float3 normal, inout EdgeSpot spot)
{
    met = 1e3;
    float next = from;
    float length_ = lip_march;
    EdgeSpot found = spot;
    for (uint i = 0; i < marches; i++)
    {
        EdgeSpot at = near.look(start + next * along);
        if (at.is_solid)
        {
            met = next;
            found = at;
            // What it begins in hides it.
            if (next == from && !may_begin)
                return false;
        }
        else
        {
            if (at.is_past)
                break;
            if (at.is_cut)
            {
                normal = at.inward;
                spot = at;
            }
        }
        if (met < 1e3)
            length_ *= 0.5;
        next += at.is_solid ? -length_ : length_;
        if (length_ < lip_met || next > to)
            break;
    }
    if (met == 1e3)
        return false;
    found.half_width = spot.half_width;
    spot = found;
    return true;
}

// The lip in which it wraps round the edge of a floor. It is a solid: where a tunnel opens it, what one sees through its
// outside is looked for in it. Drawn from behind, too, for that.
float4 shadedLip<S : ISurfaceShader>(WorldVertex v, LoosePlace place, LooseGround* ground)
{
    float3 eye = draw.scene.camera.xyz;
    float3 normal = normalize(v.normal);
    float3 facing = cross(ddy(v.world), ddx(v.world));
    bool is_front = dot(facing, eye - v.world) * dot(facing, normal) > 0.0;
    float away = max(distance(v.world, eye), 1e-3);
    float3 along = (v.world - eye) / away;
    float from = is_front ? 0.0 : -min(lip_through, away - 0.01);
    float open = 1.0;
    bool is_near = isTunnelNear(ground, v.world, 0.08, eye) || (!is_front && (isTunnelNear(ground, v.world + 0.5 * from * along, 0.08, eye) || isTunnelNear(ground, v.world + from * along, 0.08, eye)));
    if (!is_near && !is_front)
        discard;
    if (is_near)
    {
        LipNear near = lipNear(ground, place.sheet, v.world.xz - ground.bed.sheets[place.sheet].corner, v.color.x, eye);
        EdgeSpot spot = near.look(v.world);
        if (!is_front || spot.is_cut)
        {
            float met;
            if (!seenInside(near, v.world, along, from, is_front ? lip_through : 0.0, lip_marches, is_front, met, normal, spot))
                discard;
            v.world += met * along;
            open = 1.0 / (1.0 + 8.0 * spot.deep);
        }
    }
    float depth = v.color.a;
    v.color = float4(0.0, 0.0, 0.0, depth);
    SurfaceInput input = worldInput<false>(v, true);
    input.normal = normal;
    input.loose = looseInput(ground, place.sheet, eye.xz, depth, 0.0, 0.0, 0.01);
    Surface surface = S.surface(input);
    surface.relief = noRelief();
    float3 light = bakedLight(surface.normal, v.lightmap_uv, ground.light, ground.sky_color, ground.sky_direction, true) * open;
    float3 reflected = reflectedLight(draw.scene, surface, v.world, light, light);
    return float4(shadeGround(draw.scene, surface, v.world, light, reflected, normal), 1.0);
}

// The rows round an edge of a sheet's own mesh. Where a tunnel opens them, what one sees through the hole is looked for
// in the solid that they are the outside of. Drawn from behind, too, for holes that come from its top.
float4 shadedSkinEdge<S : ISurfaceShader>(WorldVertex v, LoosePlace place, LooseGround* ground)
{
    float3 eye = draw.scene.camera.xyz;
    if (v.color.x <= 0.0)
        discard;
    float3 normal = normalize(v.normal);
    float3 facing = cross(ddy(v.world), ddx(v.world));
    bool is_front = dot(facing, eye - v.world) * dot(facing, normal) > 0.0;
    float away = max(distance(v.world, eye), 1e-3);
    float3 along = (v.world - eye) / away;
    float from = is_front ? 0.0 : -min(skin_through, away - 0.01);
    bool is_near = isTunnelNear(ground, v.world, 0.08, eye) || (!is_front && (isTunnelNear(ground, v.world + 0.33 * from * along, 0.08, eye) || isTunnelNear(ground, v.world + 0.67 * from * along, 0.08, eye) || isTunnelNear(ground, v.world + from * along, 0.08, eye)));
    if (!is_near && !is_front)
        discard;
    float3 open = float3(1.0);
    bool is_inside = false;
    float2 below = skinLightBelow(ground.bed, v.uv, v.tangent.xy);
    SkinRound round_ = { v.color.x, v.tangent.z, v.tangent.w, place.falls };
    float lit_below = skinLitBelow(round_, v.world.y - v.color.y);
    if (is_near)
    {
        SkinNear near;
        near.ground = ground;
        near.edge = float3(v.uv.x, v.color.y, v.uv.y);
        near.out_ = v.tangent.xy / max(length(v.tangent.xy), 1e-3);
        near.round_ = round_;
        near.depth = v.color.w;
        near.full = v.color.z;
        near.eye = eye;
        EdgeSpot spot = near.look(v.world);
        if (!is_front || spot.is_cut)
        {
            float met;
            if (!seenInside(near, v.world, along, from, is_front ? skin_through : 0.0, skin_marches, is_front, met, normal, spot))
                discard;
            v.world += met * along;
            v.lightmap_uv = v.world.xz;
            // As `shadedTunnel`, which goes on from it over the floor.
            open = max(1.0 / (1.0 + tunnel_lost * spot.deep / (2.0 * spot.half_width)), tunnel_light_least);
            is_inside = true;
        }
    }
    v.lightmap_uv = skinLightPlace(ground.bed, place.sheet, v.lightmap_uv);
    float depth = v.color.a;
    v.color = float4(0.0, 0.0, 0.0, depth);
    v.uv = v.world.xz;
    v.tangent = float4(1.0, 0.0, 0.0, 1.0);
    SurfaceInput input = worldInput<false>(v, true);
    input.normal = normal;
    input.loose = looseInput(ground, place.sheet, eye.xz, depth, 0.0, 0.0, 0.01);
    Surface surface = S.surface(input);
    surface.relief = noRelief();
    float3 lit_from = is_inside ? normalize(surface.normal + float3(0.0, 1.0, 0.0)) : surface.normal;
    float3 light = bakedLight(lit_from, v.lightmap_uv, ground.light, ground.sky_color, ground.sky_direction, true) * open;
    // Mixed from both, not read between them: samples there would show as teeth along the edge.
    if (!is_inside)
        light = lerp(light, bakedLight(lit_from, skinLightPlace(ground.bed, place.sheet, below), ground.light, ground.sky_color, ground.sky_direction, true), lit_below);
    float3 reflected = reflectedLight(draw.scene, surface, v.world, light, light);
    return float4(shadeGround(draw.scene, surface, v.world, light, reflected, normal), 1.0);
}

// What was pressed in, as one pixel shows it.
struct LoosePressed
{
    float4 drawn;
    float4 even;
    float4 odd;

    [mutating] void add(LooseGround* ground, LooseTiles tiles, float depth, bool smoothly, float weight)
    {
        if (!tiles.touched)
            return;
        drawn += weight * tiles.readDrawn(ground, depth, smoothly);
        if (ground.shades == 0)
            return;
        even += weight * tiles.read(ground.even, smoothly);
        odd += weight * tiles.read(ground.odd, smoothly);
    }
};

// How far what was pressed in may be from a sheet's own mesh, m, for that to be right; how far it is looked for along the
// line of sight at most, m, in how many steps; and as how steep the line counts at least, as the sine.
static const float loose_met = 0.0015;
static const float loose_march = 0.35;
static const uint loose_marches = 7;
static const float loose_march_flattest = 0.15;

// The surface of loose ground along a line of sight, from what is drawn of a sheet's own mesh on.
struct PressedSight
{
    LooseGround* ground;
    LoosePlace place;
    float2 local;
    float3 along;
    // Of what is drawn: how high it is over the floor, how much lies there untouched, the share that is left by ledges, and
    // how what lies there untouched rises.
    float height;
    float depth;
    float share;
    float2 slope;
    // `evenedAt` there.
    float evened;

    // How high the line is over the surface so far on, m.
    float over(float t)
    {
        float2 moved = along.xz * t;
        LooseTiles tiles = tilesAt(ground, place.sheet, place.slots, clamp(local + moved, 0.0, ground.size), draw.scene.camera.xz);
        float pressed = tiles.touched ? evenedOut(tiles.readDrawn(ground, depth, false).x, evened) : 0.0;
        return height + along.y * t - raisedBy(max(depth + pressed, 0.0), share) - dot(slope, moved);
    }
};

// How far on along the line of sight, m, the ground's surface truly is: the mesh is too coarse for steep sides, and changes
// as one moves, which would show in their light.
float pressedAhead(PressedSight sight)
{
    float here = sight.over(0.0);
    if (abs(here) < loose_met)
        return 0.0;
    float reach = clamp(1.3 * here / max(abs(sight.along.y), loose_march_flattest), -loose_march, loose_march);
    float before = 0.0;
    float over_before = here;
    for (uint i = 1; i <= loose_marches; i++)
    {
        float next = reach * float(i) / float(loose_marches);
        float over_next = sight.over(next);
        if ((over_next > 0.0) != (here > 0.0))
        {
            float met = lerp(before, next, over_before / (over_before - over_next));
            float over_met = sight.over(met);
            if ((over_met > 0.0) != (here > 0.0))
                return lerp(before, met, over_before / (over_before - over_met));
            return lerp(met, next, over_met / (over_met - over_next));
        }
        before = next;
        over_before = over_next;
    }
    return 0.0;
}

// Loose ground as a game's shader draws it, which is given how it lies.
public float4 shadedLooseGround<S : ISurfaceShader>(WorldVertex v, LoosePlace place)
{
    LooseGround* ground = worldLooseGround();
    if (place.tunnel == lip)
        return shadedLip<S>(v, place, ground);
    if (place.tunnel == underside)
        return shadedUnderside<S>(v, place, ground);
    if (place.tunnel == skin_edge)
        return shadedSkinEdge<S>(v, place, ground);
    // Its own mesh ends where the floor does, so that needs no looking for.
    bool is_skin = place.tunnel == skin_top;
    if (place.tunnel != no_tunnel && !is_skin)
        return shadedTunnel<S>(v, place, ground);
    uint sheet = place.sheet;
    uint slots = place.slots;
    if (is_skin)
        v.lightmap_uv = skinLightPlace(ground.bed, sheet, v.lightmap_uv);
    float2 local = clamp(v.world.xz - ground.bed.sheets[sheet].corner, 0.0, ground.size);
    if (isTunnelled(ground, v.world, no_tunnel, tunnel_into, draw.scene.camera.xyz))
    {
        LooseSpot spot = untouchedAt(ground.bed, sheet, local, float2(0.0));
        if (isTunnelledOut(ground, v.world, no_tunnel, tunnel_into, draw.scene.camera.xyz, ground.bed.sheets[sheet].base + spot.floor, spot.depth))
            discard;
    }
    float3 along = v.world - draw.scene.camera.xyz;
    float away = max(length(along), 1e-3);
    along /= away;
    // How much of the ground a pixel covers, m: not by how the mesh lies in it, or the sides of a hole would change from one
    // triangle to the next as one moves.
    float across = max(length(ddx(along)), length(ddy(along))) * away;
    float lengthways = across / max(abs(along.y), loose_flattest);
    float apart = max(across, lengthways / float(loose_looks));
    LooseTiles tiles = tilesAt(ground, sheet, slots, local, draw.scene.camera.xz, apart);
    float evened = 1.0;
    if (is_skin && tiles.touched)
    {
        evened = evenedAt(ground, sheet, local, away);
        PressedSight sight = { ground, place, local, along, v.color.x, v.color.a, v.color.y, -v.normal.xz / max(v.normal.y, 0.1), evened };
        local = clamp(local + along.xz * pressedAhead(sight), 0.0, ground.size);
        tiles = tilesAt(ground, sheet, slots, local, draw.scene.camera.xz, apart);
    }
    float cell = cellSize(ground, tiles.share);
    // Mixed, not one or the other: the two are not as soft, which would show where one goes over into the other.
    float many = saturate(lengthways / cell - 1.0);
    // Most of it is untouched as a rule, and costs no more than a floor there.
    LoosePressed pressed = { float4(0.0), float4(0.0), float4(0.0) };
    if (tiles.touched && many < 1.0)
        pressed.add(ground, tiles, v.color.a, true, 1.0 - many);
    // Not in a way that has the number known beforehand, or drivers write it all out that often, which slows down the rest.
    uint looks = tiles.touched ? uint(ceil(many)) * loose_looks : 0;
    float2 reach = along.xz / max(length(along.xz), 1e-3) * lengthways;
    for (uint i = 0; i < looks; i++)
    {
        float2 there = clamp(local + reach * ((float(i) + 0.5) / float(looks) - 0.5), 0.0, ground.size);
        pressed.add(ground, tilesAt(ground, sheet, slots, there, draw.scene.camera.xz, apart), v.color.a, false, many / float(looks));
    }
    float4 drawn = pressed.drawn;
    float drawn_truly = drawn.x;
    drawn.x = evenedOut(drawn.x, evened);
    // Where it ends is found per pixel, not where the mesh does, so that it is round and stays in place.
    float depth = v.color.a + drawn.x;
    float share = 1.0;
    if (depth < loose_near_thin * loose_thin)
    {
        LooseSpot spot = untouchedAt(ground.bed, sheet, local, float2(1.0));
        share = is_skin ? v.color.y : spot.share;
        depth = (is_skin ? spot.full * share : spot.depth) + drawn_truly;
        if (share <= 0.0 || depth < thinnestAt(share))
            discard;
    }
    float seen = saturate(cell / (max(across, lengthways / lerp(1.0, float(loose_looks), many)) * loose_cell_pixels_min) - 0.5);
    WorldVertex own = v;
    float2 slope = v.normal.xz - float2(drawn.z, drawn.w) * seen * raisedSlope(depth, share);
    own.normal = normalize(float3(slope.x, 1.0, slope.y));
    own.color = float4(0.0, 0.0, 0.0, v.color.a);
    SurfaceInput input = worldInput<false>(own, true);
    input.loose = looseInput(ground, sheet, draw.scene.camera.xz, v.color.a + drawn.x, drawn.x, saturate(drawn.y), cell);
    Surface surface = S.surface(input);
    float open = 1.0;
    surface.relief = noRelief();
    if (tiles.touched && ground.shades != 0)
    {
        surface.relief = reliefOf(pressed.even * seen, pressed.odd * seen, float3(0.0, 1.0, 0.0), float4(1.0, 0.0, 0.0, -1.0));
        // The share of an even sky that is left over the horizons.
        open = 1.0 - (dot(pressed.even, pressed.even) + dot(pressed.odd, pressed.odd)) * seen / 8.0;
    }
    float3 light = bakedLight(surface.normal, v.lightmap_uv, ground.light, ground.sky_color, ground.sky_direction, true);
    float3 reflected = reflectedLight(draw.scene, surface, v.world, light, light);
    return float4(shadeGround(draw.scene, surface, v.world, light * open, reflected * open, normalize(v.normal)), 1.0);
}

public float4 shadedWorldSubsurface<S : ISurfaceShader>(WorldVertex v, bool front_face)
{
    Surface surface = S.surface(worldInput<true>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return worldSubsurfaceColor(v, surface);
}

public SplitOutput shadedWorldSubsurfaceSplit<S : ISurfaceShader>(WorldVertex v, bool front_face)
{
    Surface surface = S.surface(worldInput<true>(v, front_face));
    cutOut(draw.material, surface.opacity);
    return worldSplitOutput(v, surface);
}

public float4 shadedWorldBlended<S : ISurfaceShader, let detailed : bool>(WorldVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    Surface surface = S.surface(worldInput<detailed>(v, front_face));
    return worldBlendedColor<detailed>(v, surface);
}

public float4 shadedWorldGlass<S : ISurfaceShader>(WorldVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return worldGlassColor(v, S.surface(worldInput<true>(v, front_face)));
}

public TintedGlass shadedWorldGlassTinted<S : ISurfaceShader>(WorldVertex v, bool front_face)
{
    peelOut(draw.sections, v.position);
    return worldGlassTintedColor(v, S.surface(worldInput<true>(v, front_face)));
}

public float4 shadedWorldMask<S : ISurfaceShader>(WorldVertex v, bool front_face)
{
    cutOut(draw.material, S.surface(worldInput<true>(v, front_face)).opacity);
    return float4(1.0);
}

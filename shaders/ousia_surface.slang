// What a game's shader for 3D surfaces works with: `import ousia_surface;`
// in a file given to `ContentTools.addSurfaceShaders`, which defines
//
//     public Surface surface(SurfaceInput input)
//     {
//         Surface s = readMaterial(input, input.uv);
//         s.base_color *= noise(input.object_position * 4.0);
//         return s;
//     }
//
// The engine draws the world, meshes, and skinned meshes with it, lit as any
// other surface. `Surface` is OpenPBR's inputs, in `openpbr.slang`. The
// pixels whose opacity is below the material's alpha cutoff are cut out, so
// a material with no cutoff keeps them all. Subsurface is drawn only on
// materials that have one, whose `subsurface_*` the shader may change.

__exported import openpbr;
__exported import ousia_noise;
import scene;
import loose_ground;

// What a pixel of loose ground (`Renderer.setLooseGround`) shows; all 0 for other surfaces.
public struct LooseInput
{
    // How much lies there, and how much more than untouched, m.
    public float depth;
    public float raised;
    // 0 fresh, 1 pressed hard.
    public float packed;
    // How far apart the heights it was read from are, m.
    public float cell_size;
    // How deep it is in the open, m.
    public float open;

    // Null for other surfaces.
    LooseGround* ground;
    uint sheet;
    float2 eye;
};

// For the engine.
public LooseInput looseInput(LooseGround* ground, uint sheet, float2 eye, float depth, float raised, float packed, float cell_size)
{
    LooseInput loose;
    loose.depth = depth;
    loose.raised = raised;
    loose.packed = packed;
    loose.cell_size = cell_size;
    loose.open = ground.bed.depth;
    loose.ground = ground;
    loose.sheet = sheet;
    loose.eye = eye;
    return loose;
}

// How high loose ground is somewhere.
public struct LooseTop
{
    // World m, of its surface and of the floor under it.
    public float top;
    public float floor;
    // How much of what lies in the open gets there, 0 to `share_most` in src/renderer/LooseGround.zig.
    public float share;
    // Whether any lies there: not past the floor's end.
    public bool is_there;
};

// That near a pixel of it, at world x and z `at`, on what one gets to from there without a gap.
public LooseTop looseTopAt(SurfaceInput input, float2 at)
{
    LooseGround* ground = input.loose.ground;
    float2 eye = input.loose.eye;
    uint sheet = input.loose.sheet;
    float2 local = at - ground.bed.sheets[sheet].corner;
    for (uint i = 0; i < 4; i++)
    {
        uint beside = no_sheet;
        if (local.x < 0.0 || local.x > ground.size)
            beside = ground.bed.sheets[sheet].beside[local.x < 0.0 ? 0 : 1];
        if (beside == no_sheet && (local.y < 0.0 || local.y > ground.size))
            beside = ground.bed.sheets[sheet].beside[local.y < 0.0 ? 2 : 3];
        // Not left with `break`: the sheet was the wrong one after that.
        if (beside != no_sheet)
        {
            sheet = beside;
            local = at - ground.bed.sheets[sheet].corner;
        }
    }
    // Every sheet has the samples right beside it, too.
    float2 held = clamp(local, -ground.bed.spacing, ground.size + ground.bed.spacing);
    LooseSpot spot = untouchedAt(ground.bed, sheet, held, unevenLeft(length(input.position.xz - eye)));
    uint slots = no_slot;
    if (ground.slots_by_sheet != nullptr)
        slots = ground.slots_by_sheet[sheet];
    float2 on_tile = clamp(held, 0.0, ground.size);
    LooseTiles tiles = tilesAt(ground, sheet, slots, on_tile, eye);
    float depth = max(spot.depth + (tiles.touched ? tiles.readDrawn(ground, spot.depth, false).x : 0.0), 0.0);
    LooseTop found;
    found.floor = ground.bed.sheets[sheet].base + spot.floor;
    found.top = found.floor + (spot.share > 0.0 ? raisedBy(depth, spot.share) : 0.0);
    found.share = laidShare(ground.bed, spot.depth);
    found.is_there = all(held == local) && all(spot.insides > 0.0) && spot.share > 0.0 && depth > 0.0;
    return found;
}

// One pixel of a surface.
public struct SurfaceInput
{
    // World space, m.
    public float3 position;
    // Moves with the mesh, and is in its units; for a skinned one, in its
    // bind pose. The same as `position` for the world.
    public float3 object_position;
    public float2 uv;
    // Unique to each spot of the world, for images laid out like its baked light; 0 for meshes.
    public float2 lightmap_uv;
    // What the game says of the mesh (`MeshDraw.values`); 0 for the world.
    public float4 values;
    // Linear, and opacity.
    public float4 vertex_color;
    // The mesh's, with no normal map, on the side being seen. Unit length, world space.
    public float3 normal;
    // Unit length, toward the camera.
    public float3 view;
    // Seconds; see `DrawList.time_seconds`.
    public float time;
    public LooseInput loose;

    Material material;
    Sections* sections;
    // As interpolated, and whatever side is being seen.
    float3 mesh_normal;
    float4 tangent;
    bool front_face;
    // Whether it is lit with everything a material can have; known when compiling.
    bool detailed;
    uint* data;
    uint* overlays;
};

public interface ISurfaceShader
{
    public static Surface surface(SurfaceInput input);
}

// A layer over any surface, such as snow. A game's `shaders/overlays/wet_moss.slang`
// imports this module and defines `public struct WetMoss : IOverlay`, and
// `ContentTools.addOverlays` puts it on every surface shader. It changes `surface`,
// which the ones before it already did; `readParams` and `readImage` give what is its
// own (`Overlay` in src/renderer/Overlay.zig). It cannot cut holes. `overlay_names` has
// whether each of a game's overlays is on the surface too, such as `wet_moss_on`, known
// when compiling: so one can leave costly parts out where a second one does not ask for them.
public interface IOverlay
{
    public static void apply(SurfaceInput input, inout Surface surface);
}

// What a surface shader makes of an overlay on it: `before`, what it was without, and
// `after`, what the overlay made of it. This one leaves it at that. A shader that
// reacts in its own way, as lava melts snow, defines
// `public Surface covered(SurfaceInput input, uint overlay, Surface before, Surface after)`
// and compares `overlay` with the names in `overlay_names`, such as `overlay_wet_moss`.
public Surface covered<T>(SurfaceInput input, uint overlay, Surface before, T after) where T == Surface
{
    return after;
}

// For the engine: `covered` of the shader being drawn with.
public interface IReaction
{
    public static Surface covered(SurfaceInput input, uint overlay, Surface before, Surface after);
}

// For the engine: puts overlay `index`, which is `O`, on `surface`.
public void overlaid<O : IOverlay, R : IReaction>(SurfaceInput input, uint index, inout Surface surface)
{
    Surface before = surface;
    SurfaceInput own = input;
    own.data = input.overlays + input.overlays[index];
    O.apply(own, surface);
    surface = R.covered(input, index, before, surface);
}

// Must match `SurfaceData` in src/renderer/vulkan/SurfaceDrawing.zig, which `params` follow.
static const uint params_offset = 4;

// The material's values and images, read at `uv`. `input.uv` draws it as without a shader.
public Surface readMaterial(SurfaceInput input, float2 uv)
{
    if (!input.detailed)
        return readWholeSurface<false>(input.material, input.sections, uv, input.vertex_color, input.mesh_normal, input.tangent, input.front_face);
    return readWholeSurface<true>(input.material, input.sections, uv, input.vertex_color, input.mesh_normal, input.tangent, input.front_face);
}

// OpenPBR's defaults, reading no image of the material but its tangent's:
// cheaper than `readMaterial` for a shader that sets what it needs itself.
// Its layers are drawn only by detailed shaders (`Shader.Desc.detailed`).
public Surface defaultSurface(SurfaceInput input)
{
    Surface surface;
    surface.base_color = float3(0.8);
    surface.metalness = 0.0;
    surface.specular_color = float3(1.0);
    surface.specular_weight = 1.0;
    surface.diffuse_roughness = 0.0;
    surface.roughness = 0.3;
    surface.ior = 1.5;
    surface.anisotropy = 0.0;
    surface.tangent = turnedTangent(input.material, normalize(input.mesh_normal), input.tangent, input.uv);
    surface.normal = input.normal;
    surface.emission = float3(0.0);
    surface.opacity = 1.0;
    noLayers(surface);
    noSubsurface(surface);
    return surface;
}

// What `SurfaceShader.params` holds, as the struct it was made from.
public T readParams<T>(SurfaceInput input)
{
    return *(T*)(input.data + params_offset);
}

// Where those lie, to read only some of a large struct.
public T* pointToParams<T>(SurfaceInput input)
{
    return (T*)(input.data + params_offset);
}

// Image `index` (0 to 3) of `SurfaceShader.images`; white without one.
public float4 readImage(SurfaceInput input, uint index, float2 uv)
{
    return sampleImage((input.data[index >> 1] >> ((index & 1) * 16)) & 0xffff, uv);
}

// `readImage` at full size, for where there are no pixels to pick a smaller one by.
public float4 readImageAt(SurfaceInput input, uint index, float2 uv)
{
    return sampleImageAt((input.data[index >> 1] >> ((index & 1) * 16)) & 0xffff, uv);
}

// 0 where the surface faces the camera, 1 at its edges; a higher `power`
// keeps it nearer the edges.
public float fresnel(SurfaceInput input, float3 normal, float power)
{
    return pow(saturate(1.0 - dot(normal, input.view)), power);
}

// `uv` moving by `velocity` a second.
public float2 scroll(SurfaceInput input, float2 uv, float2 velocity)
{
    // Whole turns show nothing, and large UVs lose precision.
    return uv + frac(velocity * input.time);
}

// `uv` turned about `centre`, radians, from +U towards +V.
public float2 rotate(float2 uv, float2 centre, float angle)
{
    float2 d = uv - centre;
    float c = cos(angle);
    float s = sin(angle);
    return centre + float2(d.x * c - d.y * s, d.x * s + d.y * c);
}

// Cuts `surface` away where `pattern` (0 to 1) is low, all of it when
// `amount` is 1, with `glow` added within `edge` of the cut. The material
// needs an alpha cutoff.
public void dissolve(inout Surface surface, float pattern, float amount, float edge, float3 glow)
{
    float left = pattern + edge - amount * (1.0 + edge);
    if (amount <= 0.0)
        return;
    if (left <= 0.0 || amount >= 1.0)
        surface.opacity = 0.0;
    surface.emission += glow * (1.0 - smoothstep(0.0, max(edge, 1e-4), left));
}

// For the engine.
public SurfaceInput surfaceInput(Material material, Sections* sections, Scene* scene, uint* data, float3 world, float3 object_position, float2 uv, float2 lightmap_uv, float4 values, float4 vertex_color, float3 normal, float4 tangent, bool front_face, bool detailed)
{
    SurfaceInput input;
    input.position = world;
    input.object_position = object_position;
    input.uv = uv;
    input.lightmap_uv = lightmap_uv;
    input.values = values;
    input.vertex_color = vertex_color;
    input.normal = front_face ? normalize(normal) : -normalize(normal);
    input.view = normalize(scene.camera.xyz - world);
    input.time = scene.time;
    input.loose = {};
    input.material = material;
    input.sections = sections;
    input.mesh_normal = normal;
    input.tangent = tangent;
    input.front_face = front_face;
    input.detailed = detailed;
    input.data = data;
    input.overlays = scene.overlays;
    return input;
}

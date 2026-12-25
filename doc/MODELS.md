# Making models

Models are made in Blender and exported as GLB. An add-on is only needed for OpenPBR materials. Install the source with `ContentTools.installAsset` in `build.zig`; `zig build` converts it to `zig-out/data/<source path>.oum` and its images to a `<name>/` folder beside it.

## Turn on Backface Culling

**Tick Material Properties > Settings > Backface Culling on nearly every material.** Blender leaves it off, and the exporter writes that as double-sided, so a model made with the defaults has every material drawn from both sides. The build stays silent, because double-sided can be intended, and nothing looks wrong; the model just costs more. On a closed mesh, back faces are never seen, yet they can be shaded and then overdrawn, up to about twice the pixel work where the model covers the screen: first-person weapons, and players up close or clumped together.

Leave it off only for surfaces seen from both sides that have no thickness: alpha-masked fences and foliage, cloth, flat sheets.

Maps are exempt: only their alpha-masked surfaces draw both sides (`doc/MAPS.md`).

## Export settings

**File > Export > glTF 2.0**, format GLB. Under **Data > Mesh**, tick **Tangents** on anything normal mapped or anisotropic: Blender's own tangents match baked normal maps exactly. Without them `assetc` works out its own, which are fine for tiling textures.

## Materials

The engine's material is **OpenPBR** (v1.1). A material gets there in one of three ways. With the add-on, what an image and a few nodes cannot say, procedural node setups included, is baked as it is exported; the other two need it baked to an image first (**Render Properties > Bake**, with Cycles). Images are PNG or JPEG. Maps use the same materials (`doc/MAPS.md`).

| Way | What it carries |
|---|---|
| An **OpenPBR BSDF**, with the Ousia add-on | All of OpenPBR, in the GLB, baked where needed |
| A **Principled BSDF**, exported as usual | What glTF can say, converted to the nearest OpenPBR values |
| A `.mtlx` file beside the GLB | All of OpenPBR |

Without the add-on, Blender's glTF exporter writes nothing of an **OpenPBR BSDF** node, so such a material needs a `.mtlx`; the build stops rather than draw it blank. (A Principled BSDF left white, fully metallic, and fully rough is exported as nothing too. Make one of them slightly less.)

The packed model holds every input. Drawn so far are the base, specular, and metal (with anisotropy and diffuse roughness), emission, the normal map, opacity as a mask or blended, transmission, coat, fuzz, thin film, and subsurface.

### From an OpenPBR BSDF

Needs Blender 5.4 and the add-on in `tools/blender/ousia`. Build it once with `blender --command extension build --source-dir tools/blender/ousia`, then pick the `.zip` in **Edit > Preferences > Get Extensions > Install from Disk**. From then on an ordinary glTF export holds each material whole, its images included. Disabling the add-on turns it off.

These are exported as they are:

| Input | How to set it up |
|---|---|
| Any number or colour | Its value, or constant math. |
| Any colour | **Image Texture**'s Color, as sRGB, Non-Color, or Linear Rec.709. |
| Any number | A grey Non-Color image's Color, an image's Alpha, or one channel through **Separate Color**. Pack several into one image. |
| Normal, coat normal | **Normal Map** (tangent space, OpenGL) with a Non-Color image. A Strength other than 1 is close to Cycles, not the same. |
| Tangent, coat tangent | Unconnected: along the UVs, as in glTF and other engines. Cycles' own default turns about the object's Z axis instead, so to preview the game's in Cycles, connect a **Tangent** node set to UV Map. Either can be turned by **Vector Rotate** (Axis Angle) about a **Geometry** node's Normal. Read only where anisotropy is above 0. |
| Opacity as a mask | Through a **Math** node (Greater Than, the cutoff). |
| Placement | **Mapping** (Point, Texture, or Vector, turned about Z) and **Vector Math** with constants, on the first UV map; the same for all of a material's images. |
| Edges | Image Texture's Repeat, Extend, or Mirror. |

Groups, reroutes, and muted nodes are fine. Inputs of a part whose weight is 0 are skipped. Volume and displacement are left out with a warning. Any other input is baked (below), or stops the export with a list of what to change, so a material that exports is the one seen in Cycles.

#### Baking

Cycles bakes the inputs that are anything else, as part of the export, on the GPU if one is set up in the preferences. Nothing in the `.blend` changes. Bakes are kept in the add-on's user folder until what they are made from changes, or no export uses them for 90 days, so only the first export is slow. **Material Properties > Ousia** sets each material's:

| Bake | What it does |
|---|---|
| Auto (default) | Unique on models. A map stops and asks for one of the others. An export is a map if it goes to a folder named `maps`, or an object has a `class`. |
| Tile | One square that repeats, shared by every object. For what is made from UVs. |
| Unique | Images for each object, on new UVs. For what differs over or between objects: Generated, Object, and Geometry coordinates, vertex colours, Ambient Occlusion (with Only Local), Bevel. |
| Off | Never bakes; stops the export instead. |

**Resolution** is of each image. Normals, bumps included, bake to a normal map; tangents to a direction image, as glTF's anisotropy holds it; values over 1 to an image times a number; an input that comes out flat to a number; a Greater Than into opacity stays a mask.

- **Tile** bakes the square of UVs 0 to 1, at 1 m a side (which is what Bump goes by), and only the inputs that need it, plus images placed by a Mapping. It warns when the square does not repeat: make what it is made from repeat every 1 in UV, or tick **Blend Seams**, which fades each edge into the other side and softens the pattern there.
- **Unique** gives the material's faces new UVs in the exported copy's first UV map, taken from a UV map named `Bake` if there is one (within 0..1, not overlapping), and bakes every image of the material to them at Resolution. Copies of one mesh share theirs, unless the material tells them apart. Tangents, connected or not, bake to the direction they had on the old UVs, so anisotropy looks as before. Curves, text, linked objects, and geometry node instances are refused: convert, make local, or realize them. Shape keys bake as their basis, and armatures in rest pose. With **Apply Modifiers** the modified mesh is baked; without it, the mesh without modifiers.

A Tile follows the UVs, so it refuses tangents that do not (Radial, a Geometry node's): use Unique for those. What depends on the view or on time cannot be baked, nor can Geometry Thin Walled, or an OpenPBR BSDF mixed with other shaders.

`tools/blender/test_ousia.py` tests the add-on and makes the GLB `assetc`'s tests read; run it after changing the add-on.

### From a Principled BSDF

| Input | How to set it up | Notes |
|---|---|---|
| Base colour | **Image Texture** into Base Color, and/or its colour. | Multiplied with the vertex colours. A mesh with no material at all shows a 1 m grid. |
| Vertex colours | **Color Attribute** node into Base Color, joined to an image with a **Mix** node (Color, Multiply, factor 1). | |
| Normal map | **Image Texture** (Non-Color) into a **Normal Map** node, into Normal. | Tangent space, +Y up (OpenGL style). The Normal Map node's Strength is exported. |
| Metallic, roughness | The Metallic and Roughness values, or one Non-Color image through **Separate Color**: Green into Roughness, Blue into Metallic. | The exporter packs separate images into one. |
| Emission | **Image Texture** into Emission Color, and/or its colour, with Emission Strength. | Unaffected by light. It does not light other surfaces. |
| Alpha mask | Image's Alpha through a **Math** node (Greater Than, the cutoff) into Alpha. | For fences, grates, and foliage: each pixel is drawn or not. |
| Placement | **Mapping** node (Point) before the images, the same for all of a material's. | Moves the mesh's UVs. |
| Edges | Image Texture's Repeat, Extend, or Mirror. | |

Smooth alpha without a Math node exports as blending: the material is drawn see-through, after everything solid, sorted far to near. An image on any UV map but the first is refused.

Lost on the way, as Blender's glTF exporter or glTF itself leaves it out: diffuse roughness, subsurface, an IOR changed with nothing else of the specular, sheen's weight, and the coat's tint and IOR (1.5 is used). Metals ignore glTF's specular strength but not OpenPBR's, so a metal with it below 1 gets darker. glTF's occlusion images are ignored.

### From MaterialX

`<model>.mtlx` beside `<model>.glb` describes the materials it has a `surfacematerial` for, by name, with anything but letters, digits, and `_` made `_` (`Red paint.001` is `Red_paint_001`). Image files are relative to it. Backface culling still comes from the GLB. A material in both the `.mtlx` and the GLB's own MaterialX is refused. Editing the `.mtlx` reconverts the model; adding one later needs a clean rebuild of the model.

Version 1.38 and later, with an `open_pbr_surface` whose inputs are:

- **Values**, also through `constant`, and nodegraph inputs.
- **Images:** `image` and `tiledimage`, with `srgb_texture` or linear Rec. 709 colour, wrapping `periodic`, `clamp`, or `mirror`. `convert`, `extract`, `separate2` to `4`, and `swizzle` pick channels; `dot` is passed through. `multiply` by a constant, for numbers and colours.
- **Normal maps:** `normalmap` in tangent space. Tangents: `tangent`, or a direction image read through `normalmap` (red and green as glTF's anisotropy image, blue unused), turned about the normal by `rotate3d`.
- **Masks:** `geometry_opacity` from `ifgreater` or `ifgreatereq`, giving 1 above the cutoff and 0 below.
- **Placement**, one for the whole material: `texcoord` through `multiply`, `divide`, `add`, and `subtract` with constants, `rotate2d`, `rotate3d` about Z, and `place2d`. `rotate2d` and `rotate3d` turn clockwise, as MaterialX's own shaders do.

Anything else stops the build, naming the material, input, and node.

The add-on puts the same document in a material's `OUSIA_materials_materialx` extension: `{"version": 1, "document": "<materialx ...>", "images": [{"file": "a.png", "source": 0}]}`, where `file` is the name the document gives an image and `source` the glTF image's index.

### Textures

An image of one flat value becomes a number and costs nothing. Images of single values (roughness, metalness, weights) are packed up to four to a texture, smaller ones scaled up to the largest. Opacity goes in the base colour's alpha, so an image holding both stays one texture.

Anisotropy, diffuse roughness, tinted specular, a coat, fuzz, or thin film, and images on base weight, specular weight, IOR, or emission luminance take a slower shader, used only by the materials that have them. Materials without them cost nothing more.

**Compared with Cycles**, under one sun and an even sky, `assets/dev/openpbr_spheres.glb` in Agon is within about 1% on average on each sphere of the diffuse, specular, and metal rows, except:

- Anisotropy over about 0.7 is up to 7% brighter.
- Steep normal maps lack the dark rims Cycles shows around bumps on metal.
- Anisotropy stretches highlights only; reflections of baked light are the same either way.

**Glass compared with Cycles**, in the glass rows of the same file in front of a glowing checker: tinted glass of every depth, and thin-walled glass of every weight, look the same. The differences:

- Glass drawn earlier is in the screen copy that glass behind it reads, but not in its depth, so a ray bent behind a neighbouring glass shows that glass instead of what is behind it, as patches of colour near a sphere's rim.
- A ray bent far that leaves the screen, or goes behind something, reads the reflection probe, softened. Outside a map, where there is none, it is flat gray, as in the upper half of rough spheres.
- Inside a closed convex piece with at most 16 flat sides, such as a block or a prism, light is followed exactly. In any other, such as a ball or a ring, it is followed by what the screen shows of its back faces, which breaks up near its outline. Traced glass has no such limit.
- Traced glass (`render_ray_traced_glass`) has none of these three, up to a roughness of 0.1: rays find what the screen does not show. What only rays see lacks particles and ground fog, and other glass there tints without bending; rougher glass there shows the screen's picture of what is behind it, blurred, or the reflection probes where the screen has none, without what moves.
- Murky glass blurs what is behind it and lightens with the light scattered forward, by OpenPBR's medium; Cycles keeps what is behind it sharp and darkens instead.
- Traced reflections (`render_ray_traced_reflections`) tint what is seen through glass by its transmission colour, weight, depth, and opacity alone, less the light it scatters back; images on them, the light that scatter shows, and what its faces reflect are left out. Traced light shadows (`render_ray_traced_light_shadows`) colour light the same way.

**Coat, fuzz, and thin film** follow Adobe's OpenPBR reference (`openpbr-bsdf`, for OpenPBR 1.1.1), and `zig build test` checks them against it, both compiled from the same Slang, for many views and lights: the coat is within about 2% of its light, the fuzz within 4%, and thin film within 1% over metal and 7% over a dielectric, where the difference is the base's own (below). Where the spec leaves the choice to the renderer, the reference's is used: fuzz roughens the coat and the coat roughens the base (the IOR-aware form), and a coat denser than the base does not reflect it totally at grazing angles, as the coat does not bend rays. Two choices differ from the reference:

- Thin film is summed over the whole visible spectrum (Belcour and Barla 2017), so thick films keep their colours; the reference reads three wavelengths, and is checked against its own result averaged over the spectrum.
- Light from the probes reflects off the coat at its roughness, and the base under it is lit as the base alone; the reference has no baked light to compare.

Next to Cycles, in the coat, fuzz, and thin film rows of the same file, the rows change the same way: a coat glosses and darkens its base, rough fuzz brightens toward its colour, and films tint near-mirror metal. The game's lights are not Cycles' sun and sky there, so that comparison is by eye. In a 2531 x 1416 window, about 30 layered spheres added 0.21 ms on an RTX 3060.

The base itself differs from the reference most at grazing angles: a near-mirror dielectric reflects up to a fifth less there, and a metal of middling roughness lit and seen at grazing angles up to half less.

**Subsurface** spreads light inside skin, wax, marble, and the like, so shadows on them soften and redden while reflections stay sharp. `subsurface_radius` times its scale is how far light goes between two scatterings, in **metres** (OpenPBR's default of 1 means a centimetre elsewhere, so set it: skin is a few millimetres at most). What differs from the spec and Cycles:

- Light spreads over the screen (`render_subsurface_blur`), so none comes from what is hidden or off screen, and spreading much wider than the thing itself looks wrong. It reaches at most a third of the screen's height, so very close up it is narrower than it should be.
- Light from behind comes through thin parts, such as ears, by how thick they are straight through (`render_subsurface_transmission`), from the part's front to its own back, so model skin as one closed mesh: a nose or an ear that is a ball pushed into the head ends inside it, and glows as if it were loose. Light entering from the sides of a thick block is not added. Thin-walled materials (leaves, paper) let light through evenly, with no inside.
- The sun behind a thin part has its shadow; lamps have none, so one behind a wall still lights what is thin in front of it. Through a map's own geometry only live lights come, not baked light, as a lightmap does not say how bright the other side is.
- Transparent and transmissive materials are drawn without their subsurface, which is logged once.
- With the blur off, light is only softened around curves. Reflection captures and traced reflections of such things show no more than that.
- A game's own shader may change a material's subsurface, but only on materials that have some.

Next to Cycles, with the same lights and no light between objects:

- Balls 0.84 m across with a radius up to 0.02 m, of any colour and weight, are within about 2% of Cycles from the lit side to the dark one, of what a white surface facing the light shows. Wider spreads are too red past where the light ends: by about 5% at a radius of 0.1, and up to 10% with forward scattering (`subsurface_scatter_anisotropy` above 0).
- Across a hard edge of light on a block, the light is within 1% of full on average at radii of 0.01 and 0.02, and up to 6% off within a few centimetres of the edge; at 0.05, up to 9%.
- Lit and seen straight on, thick things show their `subsurface_color`, as the spec describes it; Cycles shows a little less (0.76 for 0.8, 0.44 for 0.5).
- Thin parts let through what Cycles' slabs do, and an ear with a lamp behind it glows alike. A block of wax lit from behind is redder toward its sides, where Cycles adds light from the side faces.
- A small bright spot in the dark spreads into a faint cross with fine stripes, as the blur goes across and then down and neighbouring rows read different samples. More samples (`render_subsurface_blur_samples`) take the stripes away, not the cross.

**Reflections:** metals mirror the baked light around them (the map's light probes), blurred, plus sharp highlights from dynamic lights. There are no mirror reflections yet.

### Glass far away

Glass gives up its costliest parts with distance as the `render_glass_*_drop` cvars say (`doc/CVARS.md`). A glass material can set its own with custom properties (Material tab, Custom Properties), named as those cvars are without `render_`, so glass never seen up close can take the cheaper ways sooner, or glass that must stay sharp never does:

| Property | Type | What it does |
|---|---|---|
| `glass_detail_distance_multiplier` | Float | Multiplies every distance of the material's; 0 gives every part up at any distance |
| `glass_<step>_drop` | String `never`, `at once`, or `fading` (or Int 0, 1, 2) | How the step gives its part up |
| `glass_<step>_drop_distance` | Float | Where it starts, m |
| `glass_<step>_drop_fade_distance` | Float | How far past it the fade takes, m |

The steps are `dispersion`, `trace`, `layers`, and `refraction`. A step with any of its properties set replaces the game's: it fades unless `_drop` says otherwise, from 0 m unless its distances say otherwise. Steps left alone follow the game's settings.

### Relief that shadows itself

A normal map turns light but casts nothing: grooves between bricks look equally deep from every side. Tick a Boolean custom property named `relief_shadows` on the material (Material tab, Custom Properties), and `assetc` works out how high its relief stands around each point, so it shades itself as lights move. It needs no height map: heights are rebuilt from the normal map, its Strength included, so check first that the normal map is OpenGL style (+Y up); one with green upside down gives wrong heights everywhere.

- **Use it on tiling materials.** On a **Unique** bake, or any atlas, neighbouring islands have nothing to do with each other, and heights rebuilt across their seams make cliffs that are not there. An image that repeats but does not really tile gets a step at its edge.
- It is ignored, with a warning, on materials without a normal map or with a flat one, on transparent ones, and on those with a subsurface.
- It adds two images a quarter of the normal map's size per side (no smaller than 128, unless the normal map is), about 4% on top of a material with colour, normal, and roughness images, and build time: some 5 seconds for a 2048 normal map, 20 for a 4096 one.
- Very steep steps in a normal map come out lower than they were, and so do their shadows.
- Only live lights cast these shadows, and a sky's sun while it casts shadows (`render_sun_shadows`): not baked light, a map's baked Sun, or reflections. They also darken the surface alone, never what lies on it or beside it, and its outline stays flat.
- Shadows are as long as the normal map's scale says, so UVs stretched one way stretch them too, and far away, where the images blur, they fade into a general darkening.
- `render_relief_shadows` turns them off. A game drawing its own meshes needs tangents on them, as for the normal map.

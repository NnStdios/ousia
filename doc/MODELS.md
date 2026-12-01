# Making models

Models are made in Blender with no add-ons and exported as GLB. Install the source with `ContentTools.installAsset` in `build.zig`; `zig build` converts it to `zig-out/data/<source path>.oum` and its images to a `<name>/` folder beside it.

## Turn on Backface Culling

**Tick Material Properties > Settings > Backface Culling on nearly every material.** Blender leaves it off, and the exporter writes that as double-sided, so a model made with the defaults has every material drawn from both sides. The build stays silent, because double-sided can be intended, and nothing looks wrong; the model just costs more. On a closed mesh, back faces are never seen, yet they can be shaded and then overdrawn, up to about twice the pixel work where the model covers the screen: first-person weapons, and players up close or clumped together.

Leave it off only for surfaces seen from both sides that have no thickness: alpha-masked fences and foliage, cloth, flat sheets.

Maps are exempt: only their alpha-masked surfaces draw both sides (`doc/MAPS.md`).

## Export settings

**File > Export > glTF 2.0**, format GLB. Under **Data > Mesh**, tick **Tangents** on anything normal mapped: Blender's own tangents match baked normal maps exactly. Without them `assetc` works out its own, which are fine for tiling textures.

## Materials

The engine's material is **OpenPBR** (v1.1). A material gets there in one of three ways; anything none of them can say, procedural node setups included, must be baked to an image first (**Render Properties > Bake**, with Cycles). Images are PNG or JPEG. Maps use the same materials (`doc/MAPS.md`).

| Way | What it carries |
|---|---|
| A **Principled BSDF**, exported as usual | What glTF can say, converted to the nearest OpenPBR values |
| A `.mtlx` file beside the GLB | All of OpenPBR |
| MaterialX in the GLB | All of OpenPBR, in the one file, written by an exporter add-on |

Blender's glTF exporter writes nothing of an **OpenPBR BSDF** node, so such a material needs one of the last two; the build stops rather than draw it blank. (A Principled BSDF left white, fully metallic, and fully rough is exported as nothing too. Make one of them slightly less.)

The packed model holds every input. Drawn so far are base colour and weight, metalness, roughness, the normal map, emission, and opacity as a mask, all with images repeating past their edges.

### From a Principled BSDF

| Input | How to set it up | Notes |
|---|---|---|
| Base colour | **Image Texture** into Base Color, and/or its colour. | Multiplied with the vertex colours. Untextured meshes show a 1 m grid. |
| Vertex colours | **Color Attribute** node into Base Color, joined to an image with a **Mix** node (Color, Multiply, factor 1). | |
| Normal map | **Image Texture** (Non-Color) into a **Normal Map** node, into Normal. | Tangent space, +Y up (OpenGL style). The Normal Map node's Strength is exported. |
| Metallic, roughness | The Metallic and Roughness values, or one Non-Color image through **Separate Color**: Green into Roughness, Blue into Metallic. | The exporter packs separate images into one. |
| Emission | **Image Texture** into Emission Color, and/or its colour, with Emission Strength. | Unaffected by light. It does not light other surfaces. |
| Alpha mask | Image's Alpha through a **Math** node (Greater Than, the cutoff) into Alpha. | For fences, grates, and foliage: each pixel is drawn or not. |
| Placement | **Mapping** node (Point) before the images, the same for all of a material's. | Moves the mesh's UVs. |
| Edges | Image Texture's Repeat, Extend, or Mirror. | Stored, not drawn yet. |

Smooth alpha without a Math node exports as blending, which the game does not have yet: the build warns and the material draws opaque. An image on any UV map but the first is refused.

Lost on the way, as Blender's glTF exporter or glTF itself leaves it out: diffuse roughness, subsurface, an IOR changed with nothing else of the specular, sheen's weight, the coat's tint and IOR (1.5 is used), and an anisotropy image's direction. Metals ignore glTF's specular strength but not OpenPBR's, so a metal with it below 1 gets darker. glTF's occlusion images are ignored.

### From MaterialX

`<model>.mtlx` beside `<model>.glb` describes the materials it has a `surfacematerial` for, by name, with anything but letters, digits, and `_` made `_` (`Red paint.001` is `Red_paint_001`). Image files are relative to it. Backface culling still comes from the GLB. A material in both the `.mtlx` and the GLB's own MaterialX is refused. Editing the `.mtlx` reconverts the model; adding one later needs a clean rebuild of the model.

Version 1.38 and later, with an `open_pbr_surface` whose inputs are:

- **Values**, also through `constant`, and nodegraph inputs.
- **Images:** `image` and `tiledimage`, with `srgb_texture` or linear Rec. 709 colour, wrapping `periodic`, `clamp`, or `mirror`. `convert`, `extract`, `separate2` to `4`, and `swizzle` pick channels; `dot` is passed through.
- **Normal maps:** `normalmap` in tangent space. Tangents: `tangent`, turned about the normal by `rotate3d`.
- **Masks:** `geometry_opacity` from `ifgreater` or `ifgreatereq`, giving 1 above the cutoff and 0 below.
- **Placement**, one for the whole material: `texcoord` through `multiply`, `divide`, `add`, and `subtract` with constants, `rotate2d`, `rotate3d` about Z, and `place2d`. `rotate2d` and `rotate3d` turn clockwise, as MaterialX's own shaders do.

Anything else stops the build, naming the material, input, and node.

An exporter puts the same document in a material's `OUSIA_materials_materialx` extension: `{"version": 1, "document": "<materialx ...>", "images": [{"file": "a.png", "source": 0}]}`, where `file` is the name the document gives an image and `source` the glTF image's index.

### Textures

An image of one flat value becomes a number and costs nothing, though a flat base colour then shows the grid like any untextured one. Images of single values (roughness, metalness, weights) are packed up to four to a texture, smaller ones scaled up to the largest. Opacity goes in the base colour's alpha, so an image holding both stays one texture.

**Reflections:** metals mirror the baked light around them (the map's light probes), blurred, plus sharp highlights from dynamic lights. There are no mirror reflections yet.

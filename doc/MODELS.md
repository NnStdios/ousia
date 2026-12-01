# Making models

Models are made in Blender with no add-ons and exported as GLB. Install the source with `ContentTools.installAsset` in `build.zig`; `zig build` converts it to `zig-out/data/<source path>.oum` and its images to a `<name>/` folder beside it.

## Turn on Backface Culling

**Tick Material Properties > Settings > Backface Culling on nearly every material.** Blender leaves it off, and the exporter writes that as double-sided, so a model made with the defaults has every material drawn from both sides. The build stays silent, because double-sided can be intended, and nothing looks wrong; the model just costs more. On a closed mesh, back faces are never seen, yet they can be shaded and then overdrawn, up to about twice the pixel work where the model covers the screen: first-person weapons, and players up close or clumped together.

Leave it off only for surfaces seen from both sides that have no thickness: alpha-masked fences and foliage, cloth, flat sheets.

Maps are exempt: only their alpha-masked surfaces draw both sides (`doc/MAPS.md`).

## Export settings

**File > Export > glTF 2.0**, format GLB. Under **Data > Mesh**, tick **Tangents** on anything normal mapped: Blender's own tangents match baked normal maps exactly. Without them `assetc` works out its own, which are fine for tiling textures.

## Materials

Only the inputs of a **Principled BSDF** survive the export. Anything else, procedural node setups included, must be baked to an image first (**Render Properties > Bake**, with Cycles). Images are PNG or JPEG. Maps use the same materials (`doc/MAPS.md`).

| Input | How to set it up | Notes |
|---|---|---|
| Base colour | **Image Texture** into Base Color, and/or its colour. | Multiplied with the vertex colours. Untextured meshes show a 1 m grid. |
| Vertex colours | **Color Attribute** node into Base Color, joined to an image with a **Mix** node (Color, Multiply, factor 1). | |
| Normal map | **Image Texture** (Non-Color) into a **Normal Map** node, into Normal. | Tangent space, +Y up (OpenGL style). The Normal Map node's Strength is exported. |
| Metallic, roughness | The Metallic and Roughness values, or one Non-Color image through **Separate Color**: Green into Roughness, Blue into Metallic. | The exporter packs separate images into one. |
| Emission | **Image Texture** into Emission Color, and/or its colour, with Emission Strength. | Unaffected by light. It does not light other surfaces. |
| Alpha mask | Image's Alpha through a **Math** node (Greater Than, the cutoff) into Alpha. | For fences, grates, and foliage: each pixel is drawn or not. |

An image cannot be both colour and data (a base colour also used as a normal map, say); the build refuses it. Smooth alpha without a Math node exports as blending, which the game does not have yet: the build warns and the material draws opaque.

**Reflections:** metals mirror the baked light around them (the map's light probes), blurred, plus sharp highlights from dynamic lights. There are no mirror reflections yet.

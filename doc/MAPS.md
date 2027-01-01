# Making maps

Maps are made in Blender with nothing but its built-in tools; only OpenPBR materials need an add-on (`doc/MODELS.md`). Everything the game needs is plain geometry, empties, and custom properties, which Blender's own glTF exporter writes out.

## Workflow

1. Build the map in Blender and save the `.blend` as `maps/<name>.blend`.
2. Export it with **File > Export > glTF 2.0** as `maps/<name>.glb`, beside the `.blend` (settings below).
3. List `maps/<name>.glb` in `map_sources` in `build.zig` once.
4. `zig build` converts it with `assetc_map` into `zig-out/data/maps/<name>.oumap`, and the textures it uses and its baked lightmap into `zig-out/data/maps/<name>/`, printing any warnings, and the game loads it as the map `<name>`. Editing the GLB, or an image file it uses, reconverts it.

Commit both the `.blend` (what you edit) and the `.glb` (what the build reads), so building never needs Blender. Re-export after every edit. To convert by hand: `assetc_map maps/<name>.glb <output folder>`.

### Export settings

Start from the exporter's defaults and check these:

| Setting | Value | Why |
|---|---|---|
| Format | glTF Binary (`.glb`) | One file. |
| Include > Data > Custom Properties | **on** (off by default) | Carries the properties below. |
| Include > Data > Punctual Lights | **on** (off by default) | Exports the lights the lightmap is baked from. |
| Data > Lighting > Lighting Mode | Standard (default) | The baker turns its units back into Blender's. |
| Transform > +Y Up | on (default) | The importer expects glTF's Y-up. |
| Data > Mesh > Apply Modifiers | on | The game sees what the viewport shows. |
| Data > Mesh > Normals | on (default) | Lighting and winding need them. |
| Data > Mesh > Vertex Colors > Use Vertex Color | Material (default) or Active | Exports the colour attribute. |
| Data > Mesh > UVs | on (default) | Textures need them. |
| Data > Compression, Data > Meshopt Compression | off (default) | Compressed meshes are not supported. |

## Axes and scale

One Blender unit is one metre, and players are 1.8 m tall. Blender's **Z** is up. A map's forward (the game's +Z, the way a yaw of 0 faces) is Blender's **-Y**, the side Blender's Front view looks at. The game's +X (right, facing forward) is Blender's **-X**. In short, Blender `(x, y, z)` is the game's `(-x, z, -y)`.

## Geometry

Every mesh object is drawn and is solid to players. Meshes can be any shape, concave or open; quads and n-gons are fine (the exporter triangulates them). Object transforms, parents, and mirroring (negative scale) are all baked in.

Faces are one-sided for both drawing and collision (alpha-masked materials are drawn from both sides), so normals must point out of the solid: turn on **Viewport Overlays > Face Orientation** and look for red.

### Colours and materials

A surface's colour is its material's base colour times its base colour image times its vertex colours, each optional.

- **Image:** add an **Image Texture** node (PNG or JPEG) and feed it into the Principled BSDF's Base Color. The GLB embeds the image; the build converts it to a texture in `<name>/`. Textures repeat, so UVs may run past 0..1; give every textured mesh a UV map.
- **Vertex colours:** add a **Color Attribute** to a mesh and feed it into Base Color through a **Color Attribute** node (what Blender's Vertex Paint mode shows). To use both, join them with a **Mix** node (Color, Multiply, factor 1): the exporter writes that as the image with vertex colours.
- **Everything else:** normal maps, metallic and roughness, emission, alpha masks, OpenPBR BSDF nodes, and MaterialX (`maps/<name>.mtlx`) work as on models; see `doc/MODELS.md`. Tick **Tangents** in the export settings when using normal maps. Lightmaps hold no direction, so normal maps only show under dynamic lights. What glows lights what is around it when the map is baked, as a lamp does, but nothing that is lit live, and an alpha mask's holes still cast a solid shadow in the bake.
- **Baked materials:** procedural OpenPBR materials are baked as they are exported. On a map, pick **Tile** or **Unique** in the material's Ousia panel. Tile suits most surfaces; Unique gives every object images of its own, which adds up.
- Surfaces with no material at all show a 1 m grid, so they are easy to spot.

### Substances

A material's String custom property **`substance`** (Material tab, Custom Properties) names what its surfaces are made of. A material without one is `generic`. Everything that cares reads it: sound today, and snow, footsteps, or bullets as a game adds them. Sound uses the collision mesh, so a `no_collision` surface does not block it.

Built in: `generic`, `brick`, `concrete`, `ceramic`, `gravel`, `carpet`, `glass`, `plaster`, `wood`, `metal`, `rock`, and `none`, which leaves a surface out of what sound can hit, for invisible walls.

A material's own number **`warmth`** makes it that many degrees Celsius warmer than the air around it, such as an air vent or the window of a heated room, on top of its substance's; below 0 for colder.

A material's checkbox **`no_overlays`** has a game lay nothing over it, such as snow, whatever the weather.

To make your own substance, or replace a built-in for your maps, add `substances/<name>.json` beside the map. Built-ins are the same files (`tools/assetc/substances/`), so copy one to start. An unknown name stops the build.

```json
{
  "version": 2,
  "sound": {
    "absorption": [0.11, 0.07, 0.06],
    "scattering": 0.05,
    "transmission": [0.07, 0.014, 0.005],
    "reference_thickness_m": 0.1
  },
  "heat": {
    "warmth": 0,
    "inertia": 0.6
  }
}
```

| Field | Meaning |
|---|---|
| `sound.absorption` | Fraction taken in as sound reflects off it, at 400 Hz, 2.5 kHz, and 15 kHz |
| `sound.scattering` | Fraction of reflected sound that goes off in random directions |
| `sound.transmission` | Fraction let through a wall `reference_thickness_m` thick, in the same three bands |
| `sound.blocks_sound` | `false` lets sound pass as if the surface were not there |
| `heat.warmth` | Degrees Celsius above the air |
| `heat.inertia` | How slowly it warms and cools with the air, times as slowly as `generic`: 0.3 for thin metal, 2 for rock |

Parts and fields left out take `generic`'s values. **Thickness comes from your geometry:** the build measures each collision triangle's distance to the far side of its solid, and what gets through halves each time a wall doubles, so one `wood` serves a thin partition and a thick beam. Walls must be closed solids to be measured; a lone plane uses `transmission` unchanged. These numbers change sound passing a surface; the sounds a surface makes, such as footsteps, are separate. The numbers go into the map, so changing a file means rebuilding the map, and adding a file with a built-in's name needs a clean rebuild of that map.

### Collision properties

To change how a mesh object behaves, give it a checkbox: **Object Properties > Custom Properties > New**, then the gear icon: set **Type** to Boolean, name it, and tick it.

| Property | Effect | Use for |
|---|---|---|
| (none) | Drawn and solid | Walls, floors, crates. |
| `no_collision` | Drawn, players pass through | Grass, wires, small trim. |
| `no_render` | Solid to everything, not drawn | Invisible walls; smoothing a staircase into a ramp. |
| `players_only` | Solid to players alone: shots, grenades, and sound pass through | With `no_render`, keeping players off a ledge or railing without stopping anything else. |

A new property starts as the number 1.0; a non-zero number counts as ticked, so forgetting to change the type still works. Other custom properties on a mesh are reported as warnings, since they are most likely misspelt.

## Entities

An entity is an **Empty** with a String custom property **`class`**. Its position, and its rotation about Blender's Z, are where and which way it faces: an entity faces its local **-Y**, so an unrotated empty faces the map's forward. Every custom property, `class` included, goes to the entity as JSON for modules to read. A mesh object given a `class` becomes an entity and its mesh is dropped, unless the class is a mover's (see Movers).

| Class | Meaning |
|---|---|
| the game's | What each class means is the game's; the importer keeps them all. |

## Movers

A mesh object with one of these `class` values moves in game. Its mesh stays with it, solid and drawn, and its object origin is what it moves and turns about, so put a door's origin on its hinge. Movers are not in the lightmap: they are lit by the light probes like models, and cast no baked shadow. Until models get materials (TODO 7.11) they show their material's colour, not its texture.

| Class | Behaviour |
|---|---|
| `door` | A player's use sends it to its far end; it comes back after `wait_seconds` |
| `elevator` | A player's use sends it to its other end, where it stays until used again; players can use it while standing on it |
| `platform` | Goes back and forth from the start of the map, waiting `wait_seconds` at each end |
| `breakable` | Stays put until broken |

| Property | Type | Default | Meaning |
|---|---|---|---|
| `move` | Float Array of 3 | 0, 0, 0 | From the object's place to its far end, m, in Blender's axes |
| `turn_degrees` | Float | 0 | Its turn at the far end about Blender's Z, degrees; positive is counter-clockwise from above |
| `travel_seconds` | Float | 1 | Time from one end to the other, s |
| `wait_seconds` | Float | door 3, elevator -1, platform 1 | Time waited at the far end, s; negative stays there |
| `blocked` | String | `reverse` | What it does when a player stops it: `reverse` goes back, `stop` keeps pressing |

A mover keeps every custom property it has, for the game to read, so it can add its own and the importer does not warn about unknown ones.

Players standing on a mover ride it; movers push players out of the way, and one that would crush a player against something is blocked instead. This is Agon's behaviour; another game may move them its own way.

## Lighting

The static world is lit by a lightmap: the light reaching every spot of every surface, baked once when the map is converted, with shadows and light bouncing between surfaces. A surface shows as its colour times that light. Players and models are not in it.

### Lights and sky

Add lights as usual in Blender (**Add > Light**): **Point**, **Spot**, and **Sun** are baked; **Area** lights are not exported. Their colour and power (W) or strength (W/m^2) mean what they mean in Cycles, so a map lit in Blender's viewport looks about the same in the game; a Sun of strength 3 to 5 is daylight. A light's **Custom Distance** (under Light > Custom Distance) becomes the range past which it fades out. Shadows are softened by the baker by a fixed amount, not by a light's radius or angle, which the exporter does not write out.

#### Dynamic lights

Lights are baked by default: free in the game, with soft shadows and bounced light, but fixed. To have the game draw a **Point** or **Spot** light live each frame instead, give the light object the checkbox `dynamic` (**Object Properties > Custom Properties**, as for meshes below). A dynamic light is left out of the lightmap; it lights the world and players with the same colour, power, and cone, with shadows of the map and of what moves (`render_light_shadows`), but it adds no bounced light. The nearest 8 are drawn at once (`render_light_shadows_max`), and others fade out. Without a Custom Distance it fades out where it gets too faint to see. Suns cannot be dynamic yet. Use them for lights that change, and sparingly: each costs more than any number of baked ones.

#### Light probes

Players and models are lit from the same baked light through **light probes**: the build places a grid of them over the whole map by itself (nothing to place in Blender), traces the light around each one, and the game blends the nearest probes for each model, so a player under cover or in a dark corridor is not lit by the sun. Probes that land inside walls are found and ignored. Set `light_probe_spacing` (below) for a finer or coarser grid; very large maps get a coarser one automatically, with a warning.

#### Reflection probes

Shiny surfaces mirror the map around them through **reflection probes**: the build places one at eye height in each open space (a hall, a room, a stretch of corridor) and fits a box to the walls around it; the game captures the map from each as it loads and projects the reflection onto that box, so it lines up with the room's walls. A surface in two boxes takes the smaller's reflection, blending over each box's last metre (but a mirror on the box's own wall takes all of it); outside every box it mirrors only its baked light. Players, models, and movers are not in the captures. A capture sees shiny surfaces without their own reflections, unless `render_reflection_probe_bounces` captures again from what the last capture saw.

To place one by hand, add an **Empty** of display type **Cube** at size 1, give it the String property `class` set to `reflection_probe`, and scale it to the room: the probe captures from the empty's origin and reflects inside its box (rotations are not followed: the box is the scaled cube's bounds along the map's axes). The optional Float property `blend_distance` (default 1 m) is how far inside the box its reflection fades in. The build places no probe of its own inside a hand-placed box, so hand-place one where an automatic probe sits badly, such as a hall whose middle is cluttered.

#### Sky

Outdoor maps are lit by a **live sky** by default: the game draws a physically based sky (or an image) behind the map, and the bake stores, per lightmap texel and per light probe, how much of the sky each spot sees and from where, bounces off coloured walls included, instead of the sky's light itself. The game then lights them by whatever sky it draws, so a game can change the sky's colours, haze, and sun while it runs and the world, players, and reflections follow, at almost no cost (see `Renderer.setSky`). The map's first **Sun** is the sky's sun at the start: its direction, colour, and strength. The sun's own light is still baked, with its shadows, so moving the sun moves the sky's light but not yet the sunlight and shadows on the world.

Set `sky_light` to `baked` (below) to bake a fixed `sky_color` into the lightmap instead, as before: a little cheaper to draw, for a sky that never changes. Indoor maps lose nothing either way. Blender's own World colour is not exported.

### Scene properties

All optional. Add them under **Scene Properties > Custom Properties > New**, then the gear icon to set the type.

| Property | Type | Default | Meaning |
|---|---|---|---|
| `sky_light` | String | `live` | `live`: the game's sky lights the map as it changes (above). `baked`: `sky_color` is baked in. With `lighting` `external` this does nothing: the image is taken to hold the light of sun and sky on a clear day, and what each spot sees of the sky is stored beside it, and the light that is from the scene's lamps and from what glows, so that in dark weather only that is left. How strong those were in the image is worked out from it. |
| `sky_color` | Float Array, 3, subtype Linear Color | black | With `sky_light` `baked`: light from the sky, where rays leave the map. About `0.2 0.3 0.45` for a clear day. |
| `sky_haze` | Float | 1 | How hazy the live sky starts: 1 is a clear day, more is whiter and hazier. |
| `sky_ground_color` | Float Array, 3, subtype Linear Color | `0.3 0.3 0.3` | Colour of the ground below the live sky's horizon, which also lights the sky from below. |
| `lighting` | String | `bake` | Where the lightmap comes from: `bake` (built in), `external` (another baker, below), or `none` (no lightmap; the game uses a fixed sun and sky). |
| `lightmap_image` | String | | For `external`: the baked image, a path beside the `.glb`. |
| `lightmap_texel_size` | Float | 0.25 | World size of one lightmap texel, m. Smaller is sharper and takes longer to bake. Up close it is read smoothly, so texels show as softer shadows, never as steps. |
| `lightmap_bounces` | Integer | 2 | Times light bounces between surfaces; 0 is direct light and sky only. |
| `light_probe_spacing` | Float | 1.5 | Distance between light probes, m. Smaller follows shadows on players more closely and takes longer to bake. |
| `sound_bake` | String | `bake` | `bake` works out how the map's rooms ring; `none` leaves the map with no reverb. |
| `sound_probe_spacing` | Float | 2 | Distance between sound probes, m. Smaller follows rooms more closely and takes much longer to bake. |
| `sound_probe_height` | Float | 1.5 | Height of sound probes above each floor, m: about a player's ears. |

Unknown scene properties are reported as warnings; groups of properties (add-ons' scene settings) are ignored.

### Baked sound

The build places sound probes over every floor by itself and writes `<map>/acoustics.ouac` beside the map. From it, the game gives each room its own reverb. A map with no such file, or one baked before its walls or substances last changed, has no reverb. Sounds behind a wall coming round its corners need no bake: the game finds those ways from the collision geometry as it loads a map. A shut door counts as a long way round, so sound takes any open way first. Steam Audio's own baker, in any tool, can write the probe data the file holds (`core/acoustics_format.zig`).

### Where the open air reaches

With a lightmap, its own or another tool's, the build also finds from which of 32 sides the open air reaches each of its texels, and writes `<map>/openness.ouop` (`core/openness_format.zig`). A game lets things come in with the wind by it: snow lies on open floors and blows in at doors. What is solid shuts it out, glass too; what can be walked through, such as a net, lets it in. Doors and lifts count as open, windows that break as shut. It adds seconds to a build, and nothing to the game while nothing reads it.

### Lightmap UVs

The baker unwraps the map for its lightmap itself. To lay out the lightmap by hand instead, give **every** mesh a second UV map (**Object Data Properties > UV Maps**, the second entry; Blender's **UV > Lightmap Pack** makes a good start): the baker then keeps those charts and only packs them. If only some meshes have one, all are unwrapped automatically, with a warning.

### Baking with another tool

Set `lighting` to `external` to use a lightmap baked elsewhere, such as Cycles:

1. Give every mesh a second UV map laid out for the lightmap (above).
2. Bake the light into one image on that UV map (in Cycles: **Bake Type** Diffuse, contributions **Direct** and **Indirect** only, not Color), and save it beside the `.glb` as Radiance HDR (`.hdr`), or as PNG or JPEG, which are read as sRGB.
3. Set the scene's `lightmap_image` to the image's file name, and re-export.

The image is used as the light reaching each surface, the same as a built-in bake, but where two faces of one floor or wall meet and their light differs, both are changed right there until they agree. It is stored uncompressed, and edits to it reconvert the map.

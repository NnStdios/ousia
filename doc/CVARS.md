# Cvars and commands

Every console variable (cvar) and command the engine itself has, and the naming
scheme games follow for theirs. When you add, rename, or remove one, update
this file in the same commit.

## Naming scheme

A name should tell a player what it does without looking it up.

- **Order:** `<prefix>_<mechanic>_<quantity>_<qualifier>_<unit>`, broad to
  narrow, so related names sort together and tab-complete as a group:
  `sv_air_acceleration`, `sv_crouch_down_seconds`, `sv_landing_slowdown_max`.
- **Prefix:** `sv_` for values the server owns, which connected clients
  follow and never set themselves (movement, tick rate, port, player
  slots); `net_` for connection settings each side has its own copy of;
  the rest are named after what they belong to (`audio_`, `mouse_`, `window_`,
  `content_`, `render_`, `console_`, `hud_`). Commands have no prefix.
- **Full words:** `acceleration`, not `accel`; `crouch`, not `ducktap`. The
  common short words `min`, `max`, and `sv` are fine.
- **Limits go last:** `move_speed_max`, `slope_degrees_max`, `edge_friction_drop_min`.
- **Units:** lengths are metres and speeds m/s, never written in the name.
  Other units are a suffix: `_seconds`, `_ticks`, `_degrees`. Values that
  scale another value end in `_multiplier`.
- **One word per idea:** crouch (never duck), bunnyhop (never bhop), walk.
- **On/off features** are named the way players say them: `sv_auto_bunnyhop`.
- **Buttons** are a `+name`/`-name` pair: `+move_forward` while held, `-move_forward` on release.

## Core (`core`)

| Cvar | Default | Meaning |
|---|---|---|
| `sv_tick_rate` | 128 | Simulation ticks per second, 1 to 1000; the dedicated server reads it at start-up |
| `sv_cheats` | off | Allow cheat cvars to leave their defaults; turning it off puts them back |

`sv_tick_rate` and `sv_cheats` are registered by `CvarRegistry.registerEngineCvars`; the game decides what they mean.

## Network (`net`)

| Cvar | Default | Meaning |
|---|---|---|
| `sv_connect_requests_per_second_max` | 128 | Most connect requests answered per second from everyone; each costs two X25519 operations |
| `net_timeout_seconds` | 10 | Silence from the other side before a connection times out |
| `net_send_interval_max_milliseconds` | 15 | Longest gap between sent packets; an empty one keeps acks fresh while idle. At most 20, the reliable resend floor |
| `net_disconnect_copies` | 4 | Copies of a disconnect sent, since any may be lost |
| `net_connect_request_interval_milliseconds` | 100 | Client: wait between connect requests until the server answers |
| `net_connect_timeout_seconds` | 5 | Client: longest wait for a server to let this client in |
| `net_fake_loss` | 0 | Share of outgoing packets dropped (0.05 = 5%) |
| `net_fake_duplicate` | 0 | Share of outgoing packets sent twice |
| `net_fake_latency_milliseconds` | 0 | Delay added to every outgoing packet |
| `net_fake_jitter_milliseconds` | 0 | Most random extra delay per packet; reorders them |

A connection keeps the values it started with. The `net_fake_` cvars test a bad network by hand (cheats: need `sv_cheats 1`), and each applies to its own side's outgoing packets.

## Window and rendering (`app`)

| Cvar | Default | Meaning |
|---|---|---|
| `window_mode` | 0 | 0 windowed, 1 borderless fullscreen, 2 exclusive fullscreen |
| `window_width` | 1280 | Windowed width, logical units |
| `window_height` | 720 | Windowed height, logical units |
| `content_width` | 0 | Width the game is laid out in, pixels; 0 follows the window |
| `content_height` | 0 | Height the game is laid out in, pixels; 0 follows the window |
| `content_scale_mode` | 1 | How content fits the window: 0 stretch, 1 fit with bars, 2 centre 1:1, 3 whole-number scale |
| `content_scale_resolution` | 0 | 0 draws sharp at window resolution, 1 draws at the content size and scales it |
| `content_scale_filter` | 1 | Filter for `content_scale_resolution 1`: 0 nearest, 1 linear |
| `render_vsync` | on | Wait for the display before showing each frame (no tearing); off shows frames at once (mailbox, else immediate) |
| `render_warm_up` | on | Compile shaders in the background while loading, so drawing something for the first time does not stutter; from the next start |
| `render_tone_mapping` | on | Ease very bright light to white, in place of cutting it off at the brightest the screen can show |
| `render_bloom` | off | Let very bright light glow over what is around it |
| `render_bloom_strength` | 0.5 | How bright that glow is, 0 to 4 |
| `render_reflection_probes` | on | Let shiny surfaces mirror the room around them, captured as a map loads; off mirrors only the light falling on them. Read by the game, which captures them (`renderer.ReflectionProbes`) |
| `render_reflection_probe_size` | 128 | Pixels along each side of a reflection probe's capture (16 to 512); larger is sharper and takes more memory (about 1 MB a probe at 128, 4 MB at 256) and loading; from the next capture: a new map, or when the game captures them again |
| `render_reflection_probe_bounces` | 1 | How many times reflection probes are captured as a map loads (1 to 8), each capture seeing the last one's reflections; 2 or more lets shiny things show each other's reflections, keeps a second cubemap per probe, and adds a capture of every probe per bounce. Read by the game (`ReflectionProbes.setBounces`) |
| `render_ray_traced_reflections` | off | Let shiny surfaces mirror moving meshes, which reflection probes do not hold, and the map, by tracing one ray a pixel; nothing on a GPU without ray tracing. The first time a kind of surface needs it, its shader compiles in the background for some seconds, and it mirrors nothing until that is done |
| `render_ray_traced_reflections_map` | on | Trace the map itself in reflections too, sharp and in its right place, in surfaces up to half as rough as `render_ray_traced_reflections_roughness_max`; off shows the probes' pictures of it behind what moves |
| `render_ray_traced_reflections_roughness_max` | 0.3 | Surfaces as rough as this or rougher (0 to 1) mirror only the probes' pictures; moving things fade out from half of it. Those under it, and all with a roughness image, are drawn with the shaders that trace, which cost more even where they mirror nothing |
| `render_ray_traced_reflections_bounces` | 2 | How many things a reflection may show one in another (1 to 4) |
| `render_ray_traced_reflections_distance_max` | 100 | How far away mirrored things are still shown, m (1 to 200); they fade out over the last fifth |
| `render_dynamic_lights_max` | 256 | Most dynamic lights drawn at once (0 to 1024), nearest the camera first |
| `render_sun_shadows` | on | Draw the shadows of suns that cast them (`Sky.Sun.Use.shadowed`); off lights the map softly by those suns, without shadows, and costs nothing |
| `render_sun_shadow_size` | 2048 | Pixels along each side of a sun's shadow maps (1024 to 4096); larger is sharper, and twice as large takes four times the memory: at 2048, 32 MiB a sun on a small map and up to 64 on a large one |
| `render_sun_shadow_filter` | 2 | How soft the edges of suns' shadows are: 0 the sharpest and cheapest, 3 the softest; a number of shadow map pixels, so farther shadows are softer |
| `render_light_shadows` | on | Let walls and things stop the light of lamps, torches, and flashes; off is cheaper, and they shine through everything |
| `render_light_shadows_max` | 8 | Lights that cast shadows at once (1 to 32), the nearest for their range first; past it lights fade out, so none shines through walls. Memory is set aside for all of them: at 8, 48 MiB |
| `render_ray_traced_light_shadows` | off | On a GPU with ray tracing, trace the shadows of lights on surfaces instead of reading maps: sharp everywhere, for every light, and coloured by glass. Slower, and fog still reads the maps, so `render_light_shadows` must be on |
| `render_light_shadow_size` | 512 | Pixels along each side of a light's shadow maps (128 to 2048); larger is sharper, and twice as large takes four times the memory |
| `render_light_shadow_filter` | 1 | How soft the edges of lights' shadows are: 0 the sharpest and cheapest, 3 the softest |
| `render_glass_refraction` | on | Let glass bend and blur what is behind it, from a copy of the screen made before each piece; off only tints what is behind (dual-source blending, no copies, no back faces), the cheapest with much glass in view |
| `render_ray_traced_glass` | off | On a GPU with ray tracing, follow light through clear glass with rays: through its own faces, then to what is behind it, on the screen or not, so blocks, balls, and prisms are right from every side. Glass frosted by a roughness of 0.1 or more still blurs the screen's picture. Costs most with thick glass filling the view (up to 5 ms at 2560x1440 on an RTX 3060). While on, traced reflections always show the map |
| `render_glass_spectrum_samples` | 8 | Colours light through dispersive glass is split into (1 to 32); more is a smoother rainbow and costs about that many reads of what is behind; 1 splits none |
| `render_relief_shadows` | on | Let the relief of materials that ask for it (`relief_shadows`, `doc/MODELS.md`) shade them as live lights and the sky's sun move; off draws them as any other and costs nothing. The first time one is seen, its shader compiles in the background, and it is drawn without until then |
| `render_subsurface_blur` | on | Spread light under skin, wax, and other materials with a subsurface over the screen, so shadows on them soften and redden; off only softens it around curves, which is cheaper and keeps no images (28 bytes a pixel, made when the first such material is seen) |
| `render_subsurface_blur_samples` | 23 | Pixels each way that light is gathered from (9 to 47, an even number counting as the next odd one), shared between neighbours where they are far apart; more is smoother close up |
| `render_subsurface_transmission` | on | Let light from behind glow through thin parts of such materials, such as ears, by how thick they are; off is cheaper and keeps two images less (12 bytes a pixel) |
| `render_ground_fog_steps` | 12 | Steps ground fog (`Renderer.setGroundFogs`) is added up in along each view ray (4 to 32); fewer is faster and blurs thin wisps far away |
| `render_ground_fog_half_resolution` | on | Work ground fog out at half the pixels each way, and again in full along edges, where a neighbour's fog does not fit; off works it out at every pixel, which costs more and keeps two images less (3 bytes a pixel, made when a scene first shows fog) |
| `render_glass_detail` | on | Let distant glass give up its costliest parts where the difference cannot be seen, each at its own distance (below); off keeps them all at any distance. Distances are for a piece 1 m across (its box's diagonal) seen 90 deg across a 16:9 screen: a piece twice as big keeps its detail twice as far, and zooming in pushes them away; a piece at distance D is about 1/D of the screen's height across. A material can set its own (`doc/MODELS.md`, "Glass far away") |
| `render_glass_detail_distance_multiplier` | 1 | Multiplies every glass detail distance (0 to 16); higher keeps full detail farther, lower is cheaper, 0 gives every part up |
| `render_glass_dispersion_drop` | 2 | How dispersive glass's split into colours is given up with distance: 0 never, 1 at once, 2 fading the split to nothing, after which one wavelength is followed |
| `render_glass_dispersion_drop_distance` | 30 | Where that starts, m |
| `render_glass_dispersion_drop_fade_distance` | 30 | How far past it the fade takes, m |
| `render_glass_trace_drop` | 1 | How following bent light to what it meets inside and behind glass in full detail is given up for a rough trace with a third of the steps: 0 never, 1 at once, 2 fading (which runs both while it fades) |
| `render_glass_trace_drop_distance` | 80 | Where that starts, m |
| `render_glass_trace_drop_fade_distance` | 0 | How far past it the fade takes, m |
| `render_glass_layers_drop` | 2 | How peeled layers of crossing or hollow glass are given up: 0 never, 1 all but one at once, 2 one at a time down to one |
| `render_glass_layers_drop_distance` | 80 | Where that starts, m |
| `render_glass_layers_drop_fade_distance` | 80 | How far past it the last layer but one goes, m |
| `render_glass_refraction_drop` | 2 | How bending what is behind glass is given up for only tinting it, with no copy or pause: 0 never, 1 at once, 2 fading into the tinted look first |
| `render_glass_refraction_drop_distance` | 200 | Where that starts, m |
| `render_glass_refraction_drop_fade_distance` | 100 | How far past it the fade takes, m |
| `render_transparent_layers_max` | 4 | Layers of hollow or crossing transparent things (and the sprites among them) sorted per pixel by depth peeling (0 to 16); each redraws the group once; 0 sorts only whole things, far to near, the cheapest |
| `console_log_level` | 1 | Lowest log level the console shows: 0 debug, 1 info, 2 warn, 3 error |

## Sound (`app_audio`)

| Cvar | Default | Meaning |
|---|---|---|
| `audio_volume` | 1 | Volume of everything, 0 to 1 |
| `audio_volume_effects` | 1 | Volume of sound effects, 0 to 1, before `audio_volume` |
| `audio_volume_music` | 1 | Volume of music, 0 to 1, before `audio_volume` |
| `audio_volume_voice` | 1 | Volume of speech, 0 to 1, before `audio_volume` |
| `audio_volume_ui` | 1 | Volume of menu sounds, 0 to 1, before `audio_volume` |
| `audio_limiter` | false | Catch peaks before they clip, adding 1 ms of delay; off, a mix past full scale clips |
| `audio_limiter_ceiling` | 0.97 | Highest level `audio_limiter` lets through, 0 to 1, before `audio_volume` |
| `audio_ducking_depth` | 0.5 | How far music and effects turn down for louder sounds, 0 (off) to 1 (silent) |
| `audio_output_mode` | 0 | What you listen on: 0 headphones place sounds all around you, 1 speakers only pan them; changes sounds already playing |
| `audio_hrtf` | empty | SOFA file shaping sound for your ears, path without extension such as `/assets/hrtf/sadie_h12`; empty for Steam Audio's built-in one |
| `audio_occlusion` | true | Walls and doors muffle and block sounds behind them |
| `audio_occlusion_rate_hz` | 60 | How often sounds check what covers them, per second, 15 to 240; higher costs CPU, not the audio thread |
| `audio_reverb` | true | Rooms ring with the sounds in them, each by its size and materials; needs a map with baked sound |
| `audio_reverb_volume` | 1 | How loud a room rings, 0 to 1 |
| `audio_reverb_covered_share` | 0.25 | How much a sound behind a wall still rings your room, 0 to 1 of the same sound in the open, with its highs cut as a wall would |
| `audio_pathing` | true | Sounds behind walls come round the corners they reach you by, up to two ways at once |
| `audio_period_frames` | 128 | Frames in each block of audio, 64 to 4096, lower for less delay; applies on restart |

## Virtual reality (`app_vr`)

| Cvar | Default | Meaning |
|---|---|---|
| `vr_resolution_scale` | 1 | Pixels drawn for the headset, across and down, as a share of what it asks for, 0.3 to 2 |
| `vr_lens_mask` | on | Draw nothing where the headset's lenses never show it, which is faster |
| `vr_coarse_shading` | 1 | How much of what the headset shows is shaded in blocks of pixels, from the edges inward, which is much faster: 0 none, 1 where its lenses blur, 3 all but the middle; needs a GPU with `VK_KHR_fragment_shading_rate` |
| `vr_refresh_rate` | 0 | Frames per second the headset should show; 0 leaves it to the headset |
| `vr_ui_distance` | 2 | How far in front of the player the UI stands |
| `vr_ui_width` | 2.4 | How wide the UI is |

## Commands

| Command | Meaning |
|---|---|
| `help [name]` | List commands, or show one |
| `cvar_list [prefix]` | List cvars and their values, optionally by prefix |
| `echo <text>` | Print the arguments |
| `exec <file>` | Run every line of a file as console input |
| `bind <key> [command]` | Bind a key to a command, or show its binding |
| `unbind <key>` | Remove a key's binding |
| `unbind_all` | Remove every key's binding |
| `clear` | Empty the console's scrollback |
| `audio_play <path> [pitch]` | Play a sound once; the path has no extension, so any format serves |
| `audio_play_music <path>` | Loop a sound on the music volume until `audio_stop` |
| `audio_play_here <path> [radius]` | Loop a sound at the camera's position until `audio_stop`, to walk around it; `radius` is how many metres from it the sound starts to centre in the head, default 0.5, 0 for never |
| `audio_play_orbit <path> [vertical]` | Loop a sound circling the camera until `audio_stop`, to hear it placed: around you, or with `vertical` ahead, above, behind, and below |
| `audio_stop` | Stop every sound playing |
| `audio_stats` | Log block size, voices heard and silent, mix cost, slowest block, late blocks, and what occlusion, paths, and the room cost per run since the last call |

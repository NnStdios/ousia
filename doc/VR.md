# Virtual reality

How the `vr` and `app_vr` layers show a game in a headset, how to try them, and the choices behind them that are still open to change.

## Trying it

The headset needs an OpenXR runtime on the PC. For a Quest that is WiVRn, with its app on the headset; the engine finds whichever runtime is active.

1. Install OpenXR's loader and headers, the only new dependency: `openxr` on Arch, `libopenxr-dev` on Debian and Ubuntu.
2. Start WiVRn and connect the headset.
3. `cd examples/vr && zig build run -Doptimize=fast`

You stand in a room with a table and a white stick 1 m high, to judge the scale by. Point at a cube and hold the trigger to carry it; the left stick walks, the right one turns; B or Y puts the UI in front of you again. With the controllers put down, the headset's hand tracking shows your hands. `zig build run -- --flat` leaves the headset alone, and `--profile` in its place logs what each GPU pass costs twice a second. Without a runtime or a headset the example runs in its window, and the log says what is missing.

`zig build test` builds every layer, `vr` among them, so it needs `openxr` installed too.

## How it works

- `vr.Headset` is found before the renderer starts, since a runtime makes the Vulkan instance and device itself (`XR_KHR_vulkan_enable2`). The renderer takes them from any `renderer.VulkanHost`, which passes plain numbers, so neither layer knows the other.
- `vr.Session` paces the game: `beginFrame` waits until the headset wants a frame and says where the eyes will be when it is seen, and `endFrame` shows what was drawn. `vr.Controllers` and `vr.Hands` are read for that same moment.
- Everything is in our axes and metres: `vr/openxr.zig` is the one place that mirrors OpenXR's right-handed frame. Play space has its origin on the floor where the player started, facing +Z; `AppVr.View.origin` puts it in the world.
- Each eye is a scene pass of the same `renderer.Frame` into a target of its own. `Frame.show` copies the finished picture into an image of the headset's. The second eye reuses the shadow maps, the sky, simulations, and the poses of the first.
- The UI is a layer of its own that the headset places in the room (an OpenXR quad layer), so its text is resampled once and stays sharp. It is laid out in 1280x960 pixels whatever the window (`App.content_size`), and stands still, or stays before the eyes with `AppVr.ui_follows`. `AppVr.uiPointer` says which pixel a controller points at, for `UiInput.pointer`. The window shows the left eye with the UI over it, with bars at its sides.
- Nothing is drawn where the lenses never show it (`vr.LensMask`): the runtime says what they hide (`XR_KHR_visibility_mask`), and those parts of the depth are set to the nearest there is before anything else is drawn (`Frame.ScenePass.unseen`). The window looks past them.
- Farther than 35 degrees from where a lens is clearest, blocks of 2x2 pixels are shaded as one, and of 4x4 farther than 50 (`Frame.ScenePass.coarse`, `vulkan/ShadingRates.zig`, `VK_KHR_fragment_shading_rate`). That leaves about 44% of the shading on a Quest 2, and edges of things stay sharp. `vr_coarse_shading` sets how much, 0 for none. Only a renderer on a `VulkanHost` builds its pipelines for it, so games in a window are as they were.
- The second eye also reuses what a scene writes about each thing drawn, and the poses of bodies that ray traced reflections show.
- `AppVr.narrowed` darkens the edges of sight (`passes.tunnel`), for a game to raise while the player moves and their body does not. It is off unless a game sets it.
- A frame shown elsewhere never waits for the window: vsync is off while it is, and when the window has no image ready or is minimised, only the headset's part is drawn.
- When the runtime or the headset goes away, the game plays on in the window.

## Choices to review

- **A camera turned to the middle of what each lens shows** (`vr.EyeView`), in place of an off-centre projection. Lenses show more to the outside and downward, but the renderer's culling, light clusters, and shaders assume a camera that sees as far to every side. Turning it by a few degrees keeps all of that as it is, and OpenXR takes the turned pose with the picture. It draws about 13% more pixels than the lens of a Quest 2 needs; leaving the camera straight would take 30%. An off-centre projection needs none, but touches the constants and shaders of every pass. Monado puts the picture right with it, seen in its window; WiVRn passes it on to the headset (read in its source at 2026-12-20), so nothing is resampled an extra time. The window shows the turned camera's own picture, so upright things lean a little there.
- **The system's OpenXR loader** rather than one built from source, as with SDL3 and fontconfig. It needs nothing in `build.zig.zon`. A game shipped to others, and Windows, want it built from Khronos' OpenXR-SDK like the other C++ libraries.
- **Copying each eye's picture into the headset's image** rather than drawing straight into it. It keeps the frame plan as it is and costs one image copy per eye.
- **One session thread:** the game's loop waits for the headset. A renderer thread of its own could start the next frame earlier.
- **Fixed controls** (`vr.Controllers.State`) rather than actions a game names. OpenXR suggests the latter so that its own settings can rebind them; here a game would rebind through `app.Bindings` as for keys.
- **Coarse shading is on, at its mildest.** WiVRn already squeezes the edges of the picture before sending it, so most of what this drops would not arrive.
- **Cvar names:** `vr_resolution_scale`, `vr_refresh_rate`, `vr_ui_distance`, `vr_ui_width`.

## Not tried yet

It was run against Monado 25 on a software renderer, with a headset, controllers, and hands that a script moved (its remote driver), never a real headset or GPU. So nobody has seen yet: a frame rate, WiVRn, a Quest 2's lenses and its Touch controllers' bindings, vibration, and refresh rates. That software renderer has no coarse shading either: Vulkan's validation layers accept every call for it, with a layer that claims the GPU can, but nobody has seen it.

## What would come next

- Drawing both eyes in one pass (multiview), which halves the draw calls but not the pixels. Every pipeline, and every shader that reads the scene's camera, would have to know of both eyes, so it waits until the drawing code rests.
- Giving the headset the scene's depth (`XR_KHR_composition_layer_depth`), so that moving the head stays smooth when a frame is late. WiVRn sends the headset no depth, so for a Quest it changes nothing yet.

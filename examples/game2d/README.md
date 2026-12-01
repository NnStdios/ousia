# Moth garden

A small 2D game to copy and start from. Run it with `zig build run`.

| File | What is in it |
|---|---|
| `build.zig` | the engine layers used, and the assets to convert |
| `src/main.zig` | window, keys, sound, text, and the loop |
| `src/Game.zig` | the rules, in fixed ticks, with tests (`zig build test`) |
| `src/Scene.zig` | camera, sprites, tiles, glow, and the pond |
| `src/garden.txt` | the map; its characters are in `Game.symbols` |
| `shaders/water.slang` | a shader of the game's own |
| `assets/` | art and sounds, made by `make_assets.py` |

## Starting a game from it

1. Copy this folder anywhere.
2. In `build.zig.zon`, change `.name`, and delete the `.ousia` entry and the `.fingerprint` line.
3. Run `zig fetch --save=ousia git+https://git.nnstdios.com/nnra6864/ousia`. It stops and suggests a fingerprint: add that line to `build.zig.zon` and run it again.
4. In `build.zig`, change the program's name, and in `src/main.zig` the window's title and `.user_data`, which names the folder settings are saved in.

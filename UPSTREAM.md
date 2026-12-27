# Upstream bugs

Bugs found in dependencies, to report to their projects. Tick an item once it is reported or fixed upstream.

## zclay (johan0A/clay-zig-bindings)

- [x] `Clay_SetCurrentContext` and `Clay_GetCurrentContext` are declared with non-optional pointers, but Clay uses NULL for "no context". Without a fix, creating a second `Ui` after freeing one crashes inside Clay's `minMemorySize` (reproduced in the tests). Workaround: a correctly typed `@extern` of both functions in `Ui.deinit` (see `doc/ZIG_NOTES.md`). The binding needs `?*Context` for both.

## Clay (nicbarker/clay)

- [ ] With culling on, an off-screen clip element skips its `scissor_start` but still emits its `scissor_end`, so nested clips come out unbalanced. Workaround: `Ui.init` turns Clay's culling off and `clay_render` culls against its own clip stack.
- [ ] `Clay__MeasureTextCached` loses the cache item of a text when `measuredWords` is full: it takes one, returns the default before linking it, and never frees it, so texts that change every frame use up all items for good (`elements_capacity_exceeded`, texts laid out on top of each other). Workaround: `Ui` resets the cache every 16384 frames and after any error.
- [ ] Room for scroll containers is hard-coded to 10 (`Clay__InitializePersistentMemory`), whatever the configured element count, so an 11th clip element a frame logs `internal_error: Clay attempted to make an out of bounds array access` and clipping breaks. Workaround: Clay clips only for scroll areas; text cut at its box edge is a `ui.ClippedText` custom element.

## zmesh (zig-gamedev/zmesh)

- [ ] `zcgltf.Extras.data` is declared `?[*]u8`, but cgltf always allocates it NUL-terminated (`cgltf_parse_json_extras` writes `data[size] = '\0'`), so it should be `?[*:0]u8`. Workaround: `extrasJson` in `tools/assetc/gltf_import.zig` casts it.
- [ ] `cgltf_decode_uri` (and `cgltf_decode_string`) are declared in `zcgltf.zig` but not exposed as public functions, so image URIs (`My%20Wall.png`) cannot be decoded through the binding. Workaround: `percentDecode` in `tools/assetc/map_textures.zig`.

## tinybvh (jbikker/tinybvh)

- [ ] `WATERTIGHT_TRITEST` (Woop et al.'s test in `BVHBase::TriHit`) is not watertight when the compiler fuses multiply-adds, which clang does by default (`-ffp-contract=on`, also `zig c++`): `U = Cx * By - Cy * Bx` becomes an FMA, so an edge shared by two triangles is not evaluated as the exact negation in each, and a ray through it misses both. Repro (1.9.1, `-O2 -march=native`): triangles `(-0.25,5,-0.25) (0.25,5,0.25) (-0.25,5,0.25)` and `(-0.25,5,-0.25) (0.25,5,-0.25) (0.25,5,0.25)`, ray from `(0.159, 0.005, 0.159)` along `+Y`: `IsOccluded` is false (V comes out as -1.3e-9 instead of 0). `#pragma STDC FP_CONTRACT OFF` around the test, or explicit rounding, would fix it. Workaround: `build.zig` builds tinybvh with `-ffp-contract=off`.
- [ ] The SIMD leaf tests of the wide CPU layouts (e.g. `BVH4_CPU`) are plain Moeller-Trumbore with no watertight option, so rays through shared edges can miss both triangles (the same repro misses with `BVH4_CPU`). Workaround: `tools/assetc/bvh_shim.cpp` uses the binary `BVH` with `WATERTIGHT_TRITEST`.

## zpool (zig-gamedev/zpool)

- [ ] A pool whose storage has reached `max_capacity` never hands out a handle again: `acquireAddressableHandle` returns `PoolIsFull` when `_storage.len == max_capacity`, before looking in the free queue. `Pool(4, 28, u8, T)` with 16 handles added and all 16 removed fails at the 17th `add` with 0 live. The check should come after the queue. Workaround: `src/renderer/vulkan/slot_pool.zig` makes pools one handle smaller.

## opus (allyourcodebase/opus)

- [ ] On `0.17-dev` (7fc2bef), setting a feature option to false breaks the build: `-Ddeep-plc=false`, `-Ddred=false`, or `-Dosce=false` each fail with `'plc_data.h' file not found` or `'lace_data.h' file not found`. `build.zig` passes the `?bool` straight to the config header, so false still defines `ENABLE_DEEP_PLC` and friends, and libopus tests them with `#ifdef`. It should pass `if (flag orelse false) true else null`, as `.OPUS_HAVE_RTCD` does. Workaround: leave these options unset.
- [ ] `build` always calls `setupCi`, whose configurations enable `deep_plc`, so `lazyDependency("plc_model")` runs on every build and a project that never uses the ML features still downloads the model archive (189 MB unpacked in `zig-pkg/`). It should run only behind a CI option or step.

## Zig (ziglang/zig)

- [ ] `std.compress.zstd.Decompress` (Zig 0.17.0) decodes Huffman-coded literals slowly. `decodeLiterals` walks the Huffman tree a few bits at a time per byte, while libzstd uses table lookups over four interleaved streams. On literal-heavy data it is about 60 times slower than libzstd: BC7 blocks run at 11-14 MB/s against 700-1100 MB/s for `zstd -b -d`, with 68% of the time in `decodeLiterals` under `perf`. On match-heavy text it is about 8 times slower (107-140 MB/s against about 950 MB/s). All numbers are ReleaseFast. Direct mode, indirect mode, and a fixed `Writer` all time the same.
- [ ] Zig 0.17.0's LLVM backend miscompiles some C calls on x86_64 System V (Linux; every release mode, and Debug with `-fllvm`; Zig's own Debug backend is right). A struct argument passed in memory loses its `byval` attribute, so it goes as a bare pointer in a register and the callee reads garbage. The `noundef` attributes land one parameter late, so the attribute indexes look shifted by the 12-byte vector structs that each lower to two LLVM parameters (`<2 x float>, float`). Windows x64 and AArch64 lower the same call correctly. Hit with Box3D's `b3Body_CastShape`: its query filter and body transform arrive as garbage and casts miss, breaking every box move in release builds. Workaround: `src/physics/body_cast.zig` redeclares the function with each vector as its two registers; remove it once Zig is fixed. Minimal repro (with `<stdint.h>` and `<stdio.h>`; prints `cat=1 mask=2` in Debug and garbage with `-O ReleaseSafe`; removing any one parameter hides it):
  ```c
  typedef struct { int32_t a; uint16_t b, c; } Id;
  typedef struct { float x, y, z; } V3;
  typedef struct { uint64_t cat, mask, id; const char *name; } Filter;
  typedef struct { uint64_t a, b, c; } Big;
  Big probe(Id id, V3 o, const void *p, V3 t, Filter f) { printf("cat=%llx mask=%llx\n", (unsigned long long)f.cat, (unsigned long long)f.mask); return (Big){0}; }
  ```
  ```zig
  const Id = extern struct { a: i32, b: u16, c: u16 };
  const V3 = extern struct { x: f32, y: f32, z: f32 };
  const Filter = extern struct { cat: u64, mask: u64, id: u64, name: ?[*:0]const u8 };
  const Big = extern struct { a: u64, b: u64, c: u64 };
  extern fn probe(id: Id, o: V3, p: ?*const anyopaque, t: V3, f: Filter) Big;
  pub fn main() void {
      _ = probe(.{ .a = 1, .b = 1, .c = 1 }, .{ .x = 0, .y = 3, .z = 0 }, null, .{ .x = 0, .y = 3, .z = 0 }, .{ .cat = 1, .mask = 2, .id = 3, .name = null });
  }
  ```
  `b3Body_OverlapShape` has the same argument shape; `src/physics/body_cast.zig` works around both.
  Zig's IR declares `probe(ptr sret(...), i64, <2 x float>, float, ptr readonly align 1, <2 x float> noundef, float noundef, ptr)`; clang's has `ptr noundef readonly byval(%struct.Filter) align 8` last.
- [ ] `zig fetch --save=<name> <url>` (Zig 0.17.1) over a dependency saved as `.path` writes the URL into `.path` and adds no `.hash`, so the build then looks for a folder of that name. Expected: `.url` and `.hash`. Workaround: delete the entry first.

## zaudio

- [ ] `DataSource.destroy` frees the handle, but `DataSource.create` allocates nothing: the handle is the caller's own `DataSourceBase`, so destroying a custom data source frees memory zaudio never allocated. We call `ma_data_source_uninit` directly in `src/audio/data_source.zig`.
- [ ] No binding for `ma_node_init`, so a custom node cannot be written in Zig alone. `src/audio/owned_node.c` is a small C shim for it.
- [ ] No bindings for `ma_sound_stop_with_fade_in_pcm_frames`, `ma_node_graph_get_processing_size_in_frames`, or `ma_engine_get_time_in_pcm_frames`. `src/audio/Mixer.zig` declares them as `extern`.

## Steam Audio (ValveSoftware/steam-audio)

Against 480dd64 (v4.8.1 plus 10 commits). The fork's `agon` branch, which `build.zig.zon` pins, carries every fix below but the last note and the two items marked as not in the fork. Each item was reproduced on an untouched checkout with system `clang++` 23 or `g++` 16, not `zig c++`, unless it says otherwise, and each fix was tested alone. Every sanitizer report and leak found in the sweep that is not listed here came from the test program itself.

- [ ] `ArrayMath::multiplyAccumulate` in `array_math.cpp` line 260 does an aligned `float4::load` of `outData` in its unaligned branch, so x86 builds without IPP segfault in multi-channel convolution: the wet spectrum's row 1 sits 8 bytes off 16-byte alignment. IPP builds compile this file out, which is why official binaries never hit it. Repro: reflections with `IPL_REFLECTIONEFFECTTYPE_CONVOLUTION` and 4 channels; gdb stops at `addps (%rcx,%r9,4),%xmm2` on line 260. Fix: `float4::loadu`. Needed by 8B.5.
- [ ] `ReflectionSimulationState::impulseResponseUpdated` (`simulation_data.h` line 76) is never initialized, and `SimulationManager::simulateIndirect` reads it on line 246 (UBSan: "load of value 194"). Fix: `{false}`. Needed by 8B.5, as the first read decides whether a result counts as new.
- [ ] `iir.h` line 275 puts `IPL_FLOAT8_ATTR` on the member function pointer `m_applyFloat8`. With `IPL_ENABLE_FLOAT8`, Clang stops with "'target' attribute only applies to functions"; GCC accepts it. Fix: drop the attribute there. Not needed here, as `build.zig` leaves the AVX paths out.
- [ ] `Array::zero` (`array.h` lines 148 and 235) calls `memset` on a null pointer for an empty array, through `Delay::reset`, as `Allpass` starts with an empty delay. UBSan only; harmless in practice. Fix: skip when `totalSize()` is 0.
- [ ] `sofa_hrtf_map.cpp` line 66 formats `hrtfSettings.sofaFileName` with `%s` when a SOFA file has non-zero `Data.Delay`, and it is null when the file came through `sofaData`. glibc prints "(null)", but the behaviour is undefined. Repro: libmysofa's `tests/CIPIC_subject_003_hrir_final_itdInDelayField.sofa` from memory. Fix: fall back to a fixed string.
- [ ] MinGW does not build. Tested through Zig's MinGW headers only, as no other MinGW toolchain is installed; each hunk was reverted alone to prove it is needed. `<Windows.h>` in `pch.h`, `library.h`, `log.cpp`, and `opencl_device.cpp` must be lowercase on a case-sensitive disk (MSVC does not mind). `pch.h` must include `<delayimp.h>` only under `_MSC_VER`, as MinGW's has no include guard and `library.cpp` includes it too. In `library.cpp`, `__pfnDliNotifyHook2`, `__pfnDliFailureHook2`, and the body of `delayLoadHook` need `_MSC_VER`, and `getFunction` needs `reinterpret_cast<void*>`. The `float4` operators at `float4.h` line 44 need `_MSC_VER`, as `__m128` is no class type outside MSVC. Build with `UNICODE` defined, which `build.zig` does. Needed by every Windows build.
- [ ] `DirectSimulator::transmission` (`direct_simulator.cpp` lines 219 to 269) means to halve each wall's two sides with the square root, but alternating rays only stop after they cross, so one closed wall gets 3 hits and `t ^ 1.5` rather than `t`. Reproduced in `src/audio/SteamAudioSimulation.zig` with a two-faced wall and `numTransmissionRays` 4: 0.25 gives 0.125, 0.015 gives 0.0018. Fix: stop as soon as `minDistances[0] + minDistances[1]` passes `maxDistance` before counting the hit. Worked around in `SteamAudioScene.phononMaterial` rather than patched.
- [ ] `IPLProbeGenerationParams.transform` in `phonon.h` describes a unit cube from (0, 0, 0) to (1, 1, 1), but `ProbeGenerator::generateUniformFloorProbes` works from -0.5 to 0.5. Fix: correct the comment. Worked around in `SteamAudioProbes.probeVolume`.
- [ ] `PathSimulator::findPaths` returns false when a source or listener has no probes near, and `SimulationManager::simulatePathing` ignores that and copies the previous `pathingState` to the outputs, so a source off the probes keeps its last path. Fix: clear the state on false. Worked around in `SteamAudioPaths.find`.
- [ ] Not in the fork. `BinauralEffect::apply` (`binaural_effect.cpp` lines 63 and 71) only uses the blended HRTF when the input has 2 channels, so with nearest interpolation and a mono input `spatialBlend` does nothing, while bilinear honours it. `phonon.h` mentions no such limit. Found through the pinned fork, not an untouched checkout: with a mono input at `spatialBlend` 0, both ears still differ. Fix: apply the blend for mono too. Worked around in `SteamAudioVoice.process`, which passes the sound as 2 channels.
- [ ] Not in the fork. `PanningEffect::apply` (`panning_effect.cpp`, the `alpha` line in its inner loop) divides the channel index `i` rather than the sample index `j`, so the crossfade between blocks never happens: panning hard left to hard right on a constant 0.5 input gives left 0.5 and right 0.004 for the whole block, then steps to left 0 and right 0.5. Found through the pinned fork, not an untouched checkout. Fix: use `j`. Not worked around: the steps are small when a sound moves at walking speed.
- [ ] Not a bug, low value: `Context` sets the SIMD level only under `IPL_ENABLE_IPP`, so without IPP the AVX paths in `iir.cpp` and `reverb_effect.cpp` never run. Enabling them gained about 1 percent in 8B.1.

## libmysofa (hoene/libmysofa)

- [ ] Its `tests` folder makes a fetch 251 MB, and a package with no `build.zig.zon` cannot leave it out with `paths`. Only `src` and `LICENSE` are used.

## SPIRV-Tools (KhronosGroup/SPIRV-Tools), in Slang 2026.14

- [ ] The optimizer crashes in `ReassociateNestedMulDivFloat` (`folding_rules.cpp`, `Reciprocal` of a null constant) on a vector divided by a constant and then by 1 over what is only known at run time, such as `(data[2] / 65535.0) / (1.0 / size)` for two `float2`; without the first division it does not. Workaround: `lay` in `shaders/loose_ground_sim.slang` unpacks with `unpackUnorm2x16ToFloat` in place of dividing.

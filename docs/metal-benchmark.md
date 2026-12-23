# Metal renderer benchmarks

Run `bash tests/metal_bindings.sh 56bf4ee` from the repository root on an Apple Silicon Mac with the command-line tools installed. With a revision, the script builds the baseline from that revision’s Metal sources, runs both builds once, then runs 11 pairs in alternating order. Without a revision it runs the working tree once. Both executables use the current test harness, Clang with `-O3 -mcpu=native`, and the same GPU. Run `MTL_DEBUG_LAYER=1 build/metal_bindings` separately to check validation errors. Validation affects timing.

## Apple M5 measurements

Each process runs two warm-up trials and 21 measured trials of 4,096 calls per case. The table gives the median of 11 process medians per build, alternating launch order between pairs. The test binds eight 2D textures and eight samplers to a Metal render encoder. Timings include changing the first texture at the indicated frequency and exclude command buffer completion. No draws are issued.

| Pixel-stage binding workload | 56bf4ee | Optimized | CPU time saved |
| --- | ---: | ---: | ---: |
| All bindings unchanged | 167.33 ns | 3.69 ns | 97.8% |
| One texture changes every eighth call | 172.44 ns | 7.60 ns | 95.6% |
| One texture changes every call | 201.60 ns | 38.05 ns | 81.1% |

The layered clear test reads every pixel of four 256 × 256 array slices starting at slice 1, separately for RGBA8 color and Depth32Float depth. Mixed values follow the pattern A, A, B, A. Each row reports one four-slice operation. Logical traffic excludes hardware compression and physical memory bus effects.

| Clear path | Passes at 56bf4ee | Passes now | Logical traffic before → after |
| --- | ---: | ---: | ---: |
| Uniform, followed by render pass | 5 | 1 | 3 → 1 MiB |
| Mixed, followed by render pass | 5 | 4 | 3 → 3 MiB |
| Uniform, flushed directly | 4 | 1 | 1 → 1 MiB |
| Mixed, flushed directly | 4 | 3 | 1 → 1 MiB |
| Mixed, slice 3 flushed first | 4 | 3 | 1 → 1 MiB |

The pipeline test checks all 19 fixed presentation, copy and clear pipelines. Median creation time including the wait was 23.74 ms sequentially and 7.37 ms with background compilation. An earlier run gave 1.89 and 1.07 ms. Isolated runs varied from about 1 ms to over a second on first use, so the difference does not establish a speedup. Overlap with game loading and first-use stalls depend on the workload.

## Offscreen draws and target switches

Run `bash tests/metal_draws.sh 56bf4ee` to compare against the original renderer. The argument can also be a directory containing another copy of the Metal sources. Omit it for a single working-tree run. Run `MTL_DEBUG_LAYER=1 build/metal_draws` separately for API validation. The warning about SRV slot 126 is the expected result of deliberately binding a conflicting input.

The draw test submits 4,096 triangles through the D3D11 context. Each covers a different pixel of a 64 × 64 offscreen RGBA8 texture. Every batch starts with a clear and ends with a check of all 4,096 pixels. The fixed-state workload reads one texture. The texture and target modes alternate red and green textures every eight draws, varying how often the application repeats input and output setters. The separate target-switch test alternates between two different outputs with eight unrelated pixel inputs. It measures 4,096 setter calls without drawing.

CPU time covers context calls through encoder finalization. It excludes the initial clear request, commit, wait and readback. GPU time comes from the completed command buffer. The first draw mode warms up for 128 batches because two warm-ups left the first GPU measurement unstable. Other modes use two warm-up batches each. Each value is the median of 11 process medians, with 21 measured batches per process and alternating launch order.

| Apple M5 workload, ms per batch | CPU 56bf4ee | CPU now | CPU speedup | GPU 56bf4ee | GPU now |
| --- | ---: | ---: | ---: | ---: | ---: |
| Fixed state | 0.3099 | 0.2145 | 1.44× | 0.3064 | 0.2449 |
| Change texture every eighth draw | 0.3544 | 0.2538 | 1.40× | 0.1344 | 0.0972 |
| Set texture every draw | 0.4507 | 0.2749 | 1.64× | 0.1344 | 0.0972 |
| Set texture and target every draw | 1.0754 | 0.3234 | 3.33× | 0.1346 | 0.0910 |
| Switch pixel shader every draw | 1.0894 | 0.5446 | 2.00× | 0.6146 | 0.4059 |
| Indexed, changes only | 0.3916 | 0.2788 | 1.40× | 0.2561 | 0.1871 |
| Indexed, repeat setters | 0.5319 | 0.3239 | 1.64× | 0.3991 | 0.1870 |
| Switch targets without drawing | 0.5744 | 0.0898 | 6.40× | n/a | n/a |

As a separate check, 33 alternating pairs against the local renderer immediately before the hazard and stable-stage changes measured 0.2858 → 0.2384 ms for fixed state, 1.1239 → 0.3471 ms for repeated texture and target setters, and 0.6342 → 0.0978 ms for switching targets alone. Absolute GPU times varied between sessions. Within that comparison the fixed-state GPU median was 0.1239 ms for both builds. These tests show reduced CPU work. They do not establish a GPU or gameplay speedup.

### Pipeline switches

`pipeline-switch` alternates two pixel shaders every draw. They read different texels of one texture. The test verifies the alternating colors and checks that the cache contains exactly two pipelines. The in-memory pipeline table now hashes the full 136-byte key with the standard library's string-view hash, replacing a serial multiply per byte. Equality still compares the entire key. A compile-time check guards against padding. Disk archives and reflection keys are unchanged.

In 11 alternating pairs against the immediately preceding local renderer, CPU submission for 4,096 pipeline switches fell from 0.9856 to 0.5186 ms. GPU time stayed at 0.2708 ms. This measures repeated lookup after compilation. [First-use stalls](#shader-compilation-stutter) are measured separately.

### Indexed draws

Both indexed workloads draw the same pattern. Each row changes the viewport origin, scissor, stencil reference and index format and offset within one buffer. A sampler alternates between repeat and clamp every eight pixels, selecting red or green from the same texture. `indexed-change` sends setters only on changes. `indexed-rebind` repeats all five setters on every draw. The same 11-pair protocol compared the local renderer immediately before and after this pass on the M5.

| Indexed workload, ms per batch | CPU before | CPU after | GPU before | GPU after |
| --- | ---: | ---: | ---: | ---: |
| Send changes only | 0.3054 | 0.3021 | 0.4725 | 0.4725 |
| Repeat setters every draw | 0.4992 | 0.3500 | 0.9075 | 0.4727 |

Repeated setters took 29.9% less CPU time and 47.9% less GPU time in this run. Changes-only timing stayed close to the baseline. The four non-indexed CPU medians ranged from 1.7% lower to 0.9% higher. Compare within a run because GPU timing varies between sessions. The frequency of redundant setters during gameplay is unknown.

## Implementation and regression checks

### Binding and vertex input state

- Rebinding the same [index buffer](https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11devicecontext-iasetindexbuffer) or depth-stencil state keeps its existing reference. Byte offset, format and stencil reference still update independently. The indexed tests check pixel output, final stencil reference and reference counts after unbinding.
- Repeating an identical [sampler binding](https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11devicecontext-pssetsamplers) leaves the stage cache intact. Changing or clearing any slot invalidates the stage. Tests change the second sampler of a vertex pair and verify the pixel sampler stays bound.

- The context caches stable texture and sampler bindings separately for vertex and pixel stages. A new encoder, shader or binding map resets reuse. Explicit slot changes and output conflicts invalidate individual texture slots.
- After processing constant buffers, the renderer skips the remaining stage work when all texture slots are clean and samplers are current. UAVs, buffer metadata, counter tables and immediate constant buffers always take the full path. The test replaces only a sampler with the fallback and restores it while keeping all textures unchanged.
- [Output setters remove overlapping inputs](https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11devicecontext-omsetrendertargets) under the same context lock as input setters. An unchanged input therefore needs no second scan. A changed [input that overlaps a bound output still becomes null](https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11devicecontext-pssetshaderresources). Repeated output views keep their references. Target count changes and removal of output-merger UAVs still trigger pass validation.
- Occupancy masks limit hazard scans to bound inputs across all three stages and bound compute UAVs. They persist across encoders, even for slots the current shader ignores. Input replacement, conflict eviction and `ClearState` must keep the masks synchronized with the retained views. Tests cover sparse and full 128-slot tables, disjoint mips, read-only and writable depth, compute slot 63, UAV removal, reference counts and reuse after reset.
- Dynamic buffers can change backing storage without a setter. They remain on the normal binding path, as do backbuffer views, compute bindings and texture bindings for shaders using UAVs.
- Input layouts compute attribute and slot masks when resolving shader semantics. Only matched attributes 0–30 with slots 0–15 contribute, preserving the previous draw-time bounds. Pipeline keys and zero-buffer selection reuse those masks. The benchmark excludes vertex layout processing.
- The sRGB presentation view is reused while its parent backbuffer is unchanged and released on resize. The intermediate MetalFX copy remains when the drawable lacks the required usage or [private output storage](https://developer.apple.com/documentation/metalfx/mtlfxspatialscalerbase/outputtexture). Neither allocation savings nor presentation throughput were measured.

### Render passes and rasterization

- [Metal load actions](https://developer.apple.com/documentation/metal/setting-load-and-store-actions/) can replace separate clears when the entire [attached layer range](https://developer.apple.com/documentation/metal/mtlrenderpassdescriptor/rendertargetarraylength) has the same pending value and aspects. Color views must also match the clear format. The context consumes folded clears only after encoder creation.
- When a read or flush requires immediate clears, the renderer partitions the pending list in place. For 2D arrays it sorts selected entries by mip and slice, then clears each contiguous run with the same format, aspects and values in one pass. This is safe because the list has at most one entry per mip and slice. Other texture types still clear individually. The filtered test flushes slice 3 first, then checks that flushing slices 1, 2 and 4 leaves slice 3 untouched. Telemetry counts four cleared subresources even when Metal encodes one pass.
- With only unordered access views (UAVs) bound, the previous reuse check ignored the [render target width](https://developer.apple.com/documentation/metal/mtlrenderpassdescriptor/rendertargetwidth) and height. A changed viewport or replacement UAV could leave an encoder using stale dimensions. Creation and reuse now share one extent calculation. The regression test checks viewport changes, fractional edges, restoring the texture size, rebinding a larger texture, keeping an unchanged pass and removing the final output.
- The renderer compares the count and complete [viewport](https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11devicecontext-rssetviewports) and [scissor](https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11devicecontext-rssetscissorrects) arrays before sending Metal state. Tests change only the second slot, shrink the array and clear it. A fresh encoder always reapplies the stored settings.
- Previously an enabled scissor with zero rectangles fell through to the full target. [D3D11 defines the default rectangle as empty](https://learn.microsoft.com/en-us/windows/win32/direct3d11/d3d10-graphics-programming-guide-rasterizer-stage-getting-started). The renderer records whether the clipped rectangle is empty when creating a pass or changing the rectangle or rasterizer state. Draws consult that result. Pixel readback checks clipping across a pass restart, disabling and restoring scissoring, and returning to a visible rectangle.

### Pipeline scheduling and measurement

- Two independent jobs build the fixed presentation and compute pipelines. Each consumer synchronizes only with its own job. Context destruction joins both before releasing the device. [Game shaders](#shader-compilation-stutter) have their own workers.
- A pending presentation job previously forced even a nonblocking conversion to wait. [DXGI_PRESENT_DO_NOT_WAIT](https://learn.microsoft.com/en-us/windows/desktop/direct3ddxgi/dxgi-present) now polls that job and uses the existing busy rollback to restore frame permits. A deliberately held dispatch group verifies pending and completed polls. This test covers the synchronization helper, not the full window system.
- The timing harness runs the percentile self-test outside the pipeline timer. A synthetic window with ten known slow intervals checks the calculation. CPU timing excludes GPU completion for binding tests. The layered tests wait for completion before checking readback.

## Shader compilation stutter

BO3 creates its shaders while a level loads but uses most of them only when a material first appears on screen. Two things then blocked the render thread: preparing the shader (reflection, or a translation for Workshop shaders) and building the Metal pipeline for that draw. Background workers now do both ahead of time.

### In the game

Three hidden, offline Zombies sessions on an Apple M5 with 16 GB visited the same maps with the same scripted input, 41 seconds of play each. The first two began with empty caches and a new bundle identifier, so Metal had nothing cached either. "Before" is the previous build, which prepared everything on demand. The last column repeats the new build with the caches of its first session.

| Time game threads waited for shaders and pipelines | Before | Now, first session | Now, second session |
| --- | ---: | ---: | ---: |
| Shadows of Evil, from launch until play | 27,457 ms | 21 ms | 12 ms |
| Shadows of Evil, play | 869 ms | 2 ms | 2 ms |
| Der Eisendrache, loading | 6,877 ms | 7 ms | 6 ms |
| Der Eisendrache, play | 2,531 ms | 3 ms | 7 ms |
| Leviathan (Workshop), loading | 408 ms | 5 ms | 5 ms |
| Leviathan (Workshop), play | 3,968 ms | 14 ms | 7 ms |
| Longest wait within one frame | 14,180 ms | 9 ms | 4 ms |
| Shaders prepared by a game thread | 1,214 | 0 | 0 |

This removes stops, not frame time. The median frame of Shadows of Evil took 8.9 ms before and 8.7 ms after. Peak memory was 11.2 GB before and 11.1 GB in the second session. Each column is one session. In an earlier run on a Mac busy with other work, one pipeline still blocked for 1.4 seconds, because the game waited for a background worker that got no processor time. Workers now borrow the priority of a waiting game thread.

The freezes left on Leviathan came from the game's texture streamer, not from shaders. The two stock maps had none during play.

### How it works

A Metal pipeline is compiled for one exact combination of shaders, render state and vertex layout, and D3D11 reveals that combination only at the draw. BO3 makes it predictable. Its shader names carry a family, such as `gbuffer_lit`, and a family is nearly always drawn in the same state. The vertex layout follows from the inputs the vertex shader reads. `metal/pipeline_recipes.mm` remembers both. In a test, the recipes learned on one map covered 317 of the 329 pipelines of another.

Two to four workers prepare shaders in this order:

1. **Created shaders that `Generic.metallib` contains.** One build per vertex and pixel shader pair, in the predicted state, yields the binding maps and the compiled pipeline.
2. **Created shaders that need a translation**, as on Workshop maps, newest first and at most two at a time. Only families that have been drawn count. The others wait until their family is drawn, because the game creates many shaders for debug views it never shows.
3. **The rest of `Generic.metallib`**, so that later levels find their shaders compiled. This took 142 seconds of background time in the first session and 0.3 seconds in the second.

The last two are guesses. They run at utility priority, leave one worker free and pause while a game thread builds something itself, and for 100 ms after.

Draws never use a predicted pipeline. They build their own as before and find Metal's compiler cache warm, so the image cannot change and a wrong prediction costs background time only. A shader needed before a worker reaches it is still prepared on demand. What a worker fails to build is tried again by the draw, because a crash of Metal's compiler process fails every build in progress.

New recipes are saved to `pipeline_recipes_v1.txt` in the cache directory. New installations start with the recipes in `metal/pipeline_recipes.inc`. To add what you have learned to that file, run `python3 tools/update_pipeline_recipes.py ~/Library/Caches/bo3mac/pipeline_recipes_v1.txt`. It holds Metal state numbers and shader family names only.

Workers stop when the game quits, after finishing the job in progress. The queue's hold on a shader is counted separately from the COM reference count, so the game sees the same `AddRef` and `Release` results as before. Shaders the game has released are dropped from the queue.

### Tests

Run `bash tests/shader_prewarm.sh` for the checks and benchmarks. The checks cover identical shaders with and without the workers, predicted pipelines, saved and damaged recipe files, GPU readback, shader lifetime, queue order, reference counts, retries after a failure and quitting while workers are busy, under AddressSanitizer, UndefinedBehaviorSanitizer and ThreadSanitizer. Tests that need library shaders use Apple's Metal compiler and are skipped without it. Every run uses new shaders, because Metal caches earlier ones. Medians of three alternating pairs on an M5:

| Test | On demand | Background |
| --- | ---: | ---: |
| 24 translated materials, first drawn after loading | 1,530 ms | 0.2 ms |
| 100 of 200 new library materials at once, no loading time | 4,598 ms | 1,129 ms |
| Longest single wait in that burst | 54 ms | 27 ms |
| Urgent material with 600 translations queued, median | 66 ms | 64 ms |
| Urgent material with 600 translations queued, longest | 75 ms | 69 ms |

The longest wait in the last row varies: an earlier run gave 62 ms on demand and 130 ms in the background. This is the least favorable case: the render thread needs a shader no worker has started while the workers are busy, and both share Metal's compiler.

### Measuring it yourself

With `--perf`, `[m5-stall]` lines report the time game threads spent blocked on shaders and on pipelines, the longest block, the worst frame and the number of frames over 25 and 50 ms in each window. Set `BO3MAC_SHADER_PREWARM=0` to compare against on-demand preparation, or `BO3MAC_SHADER_PREWARM_THREADS=N` (1 to 16) to change the worker count.

## Installed-game benchmark

On the Apple M5, both release builds completed an unattended offline run and exited at frame 3,120. The measured range was the 3D front end with display sync enabled. MetalFX scaled 1,402 × 788 to 1,920 × 1,080 at 73% scale, with lossy render targets enabled, latency 1 and the HUD off.

| Frames 1,681–3,120 | 56bf4ee | Updated |
| --- | ---: | ---: |
| Median reported FPS | 61.7 | 61.8 |
| CPU encode time (ms) | 1.674 | 1.676 |
| GPU time (ms) | 5.445 | 5.500 |
| Draws per frame | 694.30 | 692.45 |
| Passes per frame | 51 | 51 |
| New pipelines in range | 0 | 0 |

This single pair showed no meaningful change in front-end FPS. The scene was paced, the draw counts differed slightly and both GPU timings were well below the frame interval. An uncapped gameplay comparison still requires a repeatable scene in a map.

Startup behaved differently. An earlier run averaged 23.135 ms of CPU encoding in the window ending at frame 1,320 with 131 pipeline builds. A subsequent instrumented launch recorded 1.785 ms for that window with the same build count, and 8.63 ms total across 121 generic render pipeline creations. The initial stall did not reproduce with warm caches. Pipeline count alone cannot explain that stall.

After building each revision, save its runtime library separately for comparison. The following example uses the same installed assets and existing shader caches for both runs. Each command opens the game offline and exits after 3,120 successful presentations. Leave the controls untouched and keep display and game settings fixed.

```sh
for variant in original release; do
    BO3ARM_DYLIB="$PWD/build/$variant/libbo3_recomp.dylib" BO3ARM_EXIT_AFTER_FRAMES=3120 \
        bash tools/run_bo3.sh --offline --perf --scale 73 --lossy-rt --latency 1 --hud 0 \
        >"build/$variant-game.log" 2>&1 || exit 1
done
python3 tests/metal_perf.py build/original-game.log build/release-game.log
```

The reader defaults to frames 1,681–3,120 to exclude intro playback and first-use compilation on this Mac. It reports the medians of twelve 120-frame windows and the total pipeline builds. The FPS median uses only complete reporting intervals inside that range. Reject comparisons that cover different scenes or include loading. Check draw counts, passes and build counts. Adjust `--after` and `--through` in multiples of 120 for longer loads. Run `python3 -B tests/test_metal_perf.py` to check the reader.

## Gameplay measurement

### Offline Zombies on Apple M5

An early-round sample on Gorod Krovi (`zm_stalingrad`) used a disposable player profile with `MaxFPS = 0`, `Vsync = 0` and smoothing off. The test used 73% MetalFX scale (1,402 × 788 to 1,920 × 1,080), lossy render targets and latency 1. A local test harness kept the game window hidden and silenced output after audio mixing. The installed build uses normal presentation and sound.

With the player stationary at spawn, frames 18,241–21,000 covered about 24 seconds after loading. Median reported FPS was 115.9 with sync off. The 23 complete measurement windows had median CPU encode time of 4.966 ms, GPU time of 7.454 ms and 4,775.5 draws per frame. Seven pipelines were built during the sample. Run `python3 tests/metal_perf.py --after 18240 --through 21000 game.log` for that specific log. Determine the gameplay boundaries again on any other run.

This was a single updated-build measurement. It does not establish a speedup over the original revision or sustained performance in later rounds. During loading the console reported fallback to `vision/default.vision` and dropped animation events. Their impact on gameplay has not been established.

### Comparing gameplay runs

The standalone tests cannot predict gameplay FPS. With a built game, run `bash tools/run_bo3.sh --offline --perf --scale 80 --lossy-rt --latency 2 --hud 0` on each build. Keep the map, camera path, resolution, frame cap, display sync and cache state consistent. Separate map loading from steady-state runs. Compare GPU time, CPU encode time, pass counts and logical attachment traffic over the same sequence.

Every 1,000 successful Present intervals, `--perf` reports `one_percent_low_fps` as the reciprocal of the mean duration of the slowest ten intervals. These CPU intervals include frame pacing and can differ from actual display intervals.

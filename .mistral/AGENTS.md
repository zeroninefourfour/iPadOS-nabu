# Working plan — GPU performance (UBWC render targets) + session state

Living document for the performance work on the Xiaomi Pad 5 (nabu) HakiOS port.
Full evidence and log analysis: `logs/diagnostics-18.6.2-2026-12-24.md` (gitignored, local only).
Last updated: 2026-12-25 (late — M1 result + no-LLCC artifact).

## Current state

- Branch `18.6.2`. Remotes: `origin` = `zeroninefourfour/iPadOS-nabu` (fork, pushed),
  `upstream` = `hxfuxyy/iPadOS-nabu` (author). Local 18.6.2 = upstream 7749306f + the fork's
  9 commits (faceunlock, passcode, Low Power Mode, installer redesign, …) + 3 of ours:
  - `b461fdc0` input: five-finger loader-return gesture gated behind boot-arg `touch_exit=1`, off by default
  - `1e6c51bb` mesa: `-D_DARWIN_C_SOURCE` for darwin hosts (flex lexer vs SDK dlfcn.h)
  - `03c0c85d` mk-twrp-zip: force_zip64 vs `zipfile.ZIP64_LIMIT`
- Tablet: daily image flashed to `boot_a`, **auto-boot verified** (fresh-log md5 check, epoch match).
  Daily image = gesture-fixed kernel + metal-cache seed baked into the root image + `fb_hz=60` +
  `adreno_llcc=1`, default rc.jobs, no profiling args. Built as `build/hakios.img` — do not overwrite
  until a replacement is validated.
- Seed: 549 stages / 170 kernels / 1 keys (3.9 MB) pulled via `darwin/tools/metal-cache-pull.sh --usb`
  from a `pull=1` boot; lives in `.hakios/ios/obj/metal-cache-seed`, installed into
  `/hakios/share/hakios-metal-cache` by `darwin/userland/root26-darwin.sh` on every root rebuild.

## Measured baseline (why the plan looks like this)

- Home-screen frame: 3 passes, **8.7 ms GPU**, 96 draws; the full-screen 1600x2560 pass (82 draws)
  alone is **7.96 ms** → ~33 MB read+write per pass at ~4 GB/s effective: **CPU-shared DRAM bandwidth wall**.
- Transitions stack full-screen passes → single command buffers of **32–38 ms GPU** → one visible
  50–75 ms hitch per page swipe. Blur-heavy vertical transitions run at **20 fps**.
- Large passes **already choose GMEM** ("0 large passes chose sysmem") — depth/stencil GMEM would not
  touch the dominant cost; explicitly deprioritized.
- `adreno_llcc=1` (GPU system cache) helps only marginally: 53.2→54.9 fps, gaps 10→7 per 12-swipe burst
  (working set 33 MB >> cache). Kept in the daily image anyway.
- SoC hits **83.7 °C** under load with `thermal=2` throttling active; cool boots (55–57 °C) benchmark
  much better. Thermal limit evaluation is a later, safety-careful item.
- Benchmark harness baseline @60 Hz, 12-swipe burst: **53.2 fps, 91% within one refresh, 10 gaps >50 ms**
  (run 1) / 54.9 fps, 93%, 7 gaps (run 2, +llcc). Input path is fast (touch→window server ~0.2 ms).
- CoreAnimation compute kernels are refused (tile shaders/imageblock): `VarianceSharpening` ×16,
  `relightFullsizeInput`, `stationaryFusion` — fallback cost not yet measured.

## SMOKING GUN (2026-12-25, diagnostic patch + profile3 boot — commit "metal: log the UBWC verdict…")

A boot-arg-gated print in `-newTextureWithDescriptor:` (HakiosMetalCA.m, after the `memoryless`
line, fires under any `metal_fps` arg, ≥500k px, cap 60) logs size/format/usage/storage/verdict.
Profile3 boot (`logs/profile3.log`) showed, 57 times:

```
fps: a texture of 1600x2560, format 80, usage 0x5, storage 3 memoryless: linear
fps: a texture of 1600x2560, format 105, usage 0x5, storage 3 memoryless: linear
```

Format numbers are Metal raw values (plugin enum mirrors them): **80 = BGRA8Unorm (4 B/px),
105 = RG32Float (8 B/px)**, 115 = RGBA16Float, 70 = RGBA8Unorm. usage 0x5 = ShaderRead|RenderTarget
(exactly what the RT branch of `hm_compress` requires), storage 3 = Memoryless. **The window
server's main-pass full-screen attachment fails `hm_compress` ONLY on the `storageMode == Private`
requirement** — format, size and usage all pass. It is served linear from the memoryless pool
(`hm_memoryless_take`/`hm_memoryless_give`, CA.m:4467+, keyed by {type,format,width,height,levels,
usage}, linear-sized via `hm_memoryless_size`, handed out uncleared). ~16.4 MB written per frame
(BGRA8) plus blend reads — the per-frame bandwidth floor.

Other verdicts seen: 960x540/1280x720/1920x1080 format 10 usage 0x3 (ShaderRead|ShaderWrite)
storage 2 (Private) → linear, correctly (compute writes to compressed are refused);
1600x2560 format 204 usage 0x1 storage 0 (Shared) → linear (format not in the ShaderRead+Shared list).

## M1 scope (final, derived from the smoking gun)

1. `hm_compress` (CA.m:4402-4421): allow `MTLStorageModeMemoryless` in the RT branch, behind a new
   boot arg (e.g. `metal_ubwc_memoryless=1`, default off) for A/B and revert. Rationale: the Private
   requirement exists because the CPU must never read a compressed texture; memoryless textures are
   never CPU-read either (contents undefined), so the rationale carries over.
2. **The memoryless pool must learn UBWC** — required, not optional: if hm_compress passes for a
   memoryless descriptor, the branch chain reaches `hakios_metal_texture_new_compressed` = a FRESH
   allocation every frame, recreating the 350 MB/2 s churn the pool exists to prevent (author's
   comment CA.m:4425+). So: pool key gains the compressed bit; `hm_memoryless_size` gains a UBWC
   variant (fdl6_layout size); on take of a kept UBWC texture, CPU-zero the flag region
   ([0, fdl_surface_offset) — same as texture.cpp:426-431 at creation) because pool memory is handed
   out dirty; the kept `hakios_metal_texture*` carries its ubwc_ metadata across recycling already.
3. Draw path needs NO change (already honors `Texture::compressed()` incl. `RB_RENDER_CNTL.FLAG_MRTS`).
4. Validate: boot with the new arg + `metal_fps=draws gpu_log=1 touch_lat=1` + rc.jobs.fps root;
   check the verdict lines flip to "compressed (UBWC)", benchmark vs baseline (53-55 fps / 7-10 gaps
   @12-swipe burst), and eyeball correctness (user) — screenshots are broken (loader bug).

## Research update 2026-12-25 (4 explore sub-agents + own reading): THE PLUMBING ALREADY EXISTS

The UBWC render-target path is **already implemented end-to-end** in the plugin — M1 is not
"build plumbing" but "find which big passes still render into linear targets, why, and widen the
policy safely":

- **Policy gate**: `hm_compress()` in `components/metal/plugin/plugin/HakiosMetalCA.m:4402-4421`
  (boot arg `metal_noubwc` disables all; `metal_ubwc_view=0` disables PixelFormatView). Gates:
  2D/1-level/1-sample, format list (RGBA8/BGRA8 ±sRGB, BGRA10_XR/BGR10_XR ±sRGB, RGBA16Float),
  ≥65536 px (≥32768 for 16F), and for render targets usage must be **exactly**
  `ShaderRead|RenderTarget` + `storageMode == Private`. RT-alone, RT|ShaderWrite, shared-storage
  and small RTs fall through to linear. Memoryless window-server attachments and drawables/
  IOSurfaces are structurally linear. YCbCr camera copies ARE made compressed (CA.m:4816-4839).
  `-isCompressed` SPI always returns NO (CA.m:6003). The author's comments (CA.m:4360-4403) say
  compression is deliberate: "compressed they read in half the time", offscreen backdrop/blur
  targets (832x1792, 896x1856, 448x960) already go through it, "~14 GB/s at the memory's ceiling".
- **Entry point**: `hakios_metal_texture_new_compressed` (`c_api.cpp:740-748`) — the ONLY setter of
  `desc.compressed`; called from CA.m:4659-4661 when `hm_compress` passes.
- **Layout**: `texture.cpp:391-444` — `l.ubwc=true; TILE6_3; fdl6_layout` (Mesa fdl, present at
  `.hakios/xnu-deps/build/mesa/mesa-25.0.7`), ONE buffer of `l.size` (metadata at offset 0, CPU-
  zeroed at :431, pixels after), flag geometry stored on Texture (`ubwcOffset_/Pitch_/LayerSize_/
  LogW_/LogH_`). Non-compressed color RTs get **linear rows** (`plan()` :333-338, `texturePitch`
  :182-185) — that is the 33 MB/pass cost.
- **Draw path already honors `Texture::compressed()`**: `mrtWords()` `render.cpp:103-122`
  (TILE6_3/WZYX + flag addr/pitch), MRT flag buffer regs `:1428`, **`RB_RENDER_CNTL.FLAG_MRTS`
  bitmask `:1447-1454`** (the A6XX UBWC-write enable; LOSSLESSCOMPEN is A7XX-only), 2D clears
  `:814-817`, blit dsts `:2354-2358` and `:2669-2676`, gmem blit flag dst, A640 window-size
  exemption `:1885`. Depth flag buffer deliberately zeroed `:1414`.
- **Sampling**: `buildSampledDescriptor` ubwc branch `texture.cpp:753-763` (TEX_CONST flag dwords).
- **Kernel needs NOTHING**: all UBWC intelligence is userspace; kernel provides gemNew/VA-alloc/
  SMMU-map/CPU-mapping/GET_PARAMs (swizzle 6, macrotile 0, HBB 15 — `drivers/board/adreno.c:3861-3899`,
  ABI in `drivers/iokit/BoardGPU.cpp`). No flag-buffer API exists or is needed (single-BO design).
- **Tests exist**: `components/metal/plugin/tests/ubwc_test.cpp` (FakeGpu-validated).
- **Mesa reference** (for any register question): `.hakios/xnu-deps/build/mesa/mesa-25.0.7`,
  a6xx UBWC write enable = `RB_RENDER_CNTL @0x8801 FLAG_DEPTH(bit14)|FLAG_MRTS(bits16-23)`
  (`fd6_gmem.cc:488-545`); metadata at BO start, `needs_ubwc_clear` before first write
  (`fd6_blitter.cc:483-555`); full register sequence in the mesa-ref agent report.

**Multi-faceted cost data from existing "frame sampled" logs** (the problem is not one thing):
- backboardd home screen: full-screen 1600x2560 GMEM pass with **82–106 draws = 7.3–8.0 ms**,
  scaling with draw count (a 13-draw full-screen GMEM pass is 0.76 ms; 40–55-draw full-screen
  SYSMEM passes are 0.3–0.5 ms) — overdraw/blending + draw overhead, target compressed-ness unknown.
- MercuryPosterExtension (wallpaper): tiny **400x640 pass = 13.54 ms** — ALU-bound shader
  ("fluidity" SDF), not bandwidth.
- Sonolus game: full-screen **2560x1600 SYSMEM pass = 9.71 ms** (game targets don't get GMEM).
- Existing diagnostics already available: `metal_fps=draws` prints per-draw program name + time
  for buffers of 20+ passes (app open/close) as `timeline: buffer N pass M: X us over WxH: name`;
  `hakios_metal_cb_pass_sysmem_why()` captures per-pass sysmem refusal reasons (stored in
  `slowest[].why` but NOT printed in the "frame sampled" line — small print-side gap).

## M1 RESULT 2026-12-25 late (implemented, tested — PERFORMANCE-NEUTRAL, patch reverted)

The M1 scope above was implemented as an uncommitted patch (3 files: `hakios_metal.h`,
`c_api.cpp` +3 helpers `hakios_metal_texture_is_compressed/bytes/zero_flags`, `HakiosMetalCA.m`:
`hm_compress_memoryless_ok()` behind boot arg `metal_ubwc_memoryless=1`, pool key/bytes gain the
compressed bit, flag region zeroed on pool take). It **worked mechanically**: verdicts flipped
(56× `1600x2560 format 80 usage 0x5 storage 3 memoryless: compressed (UBWC)`), zero crashes, zero
"compressed texture was not made" fallbacks, across five boots.

**But it gained nothing.** Clean A/B with `adreno_llcc=1` + `metal_fps=1` (burst analyzer, biggest
burst, rc.jobs.fps harness): p5b (arg off) **33.7 fps** vs p7 (arg on) **33.8 fps** — within noise.
Conclusion: the A640's CCU almost certainly already absorbs the main-pass write bandwidth; UBWC
pays off on repeated tile read-modify-write (blend overdraw), not on a write-once/present-once
full-screen stream. **The patch was reverted** (`git checkout 68428f5c -- <3 files>`); the
diagnostic verdict print (commit `68428f5c`) is kept — proven safe in every configuration.

### The 20-fps mystery (solve before any future A/B): the no-LLCC artifact

Mid-testing, new-plugin boots benchmarked at 20.0–20.1 fps vs 33.5–34.0 for all old-plugin boots
and the plugin binary looked guilty. It was **the boot cmdline**: the p4/m1 test images had dropped
`adreno_llcc=1` to fit `metal_ubwc_memoryless=1` under the 607-byte kernel-cmdline limit. With
`metal_fps` instrumentation active (CB profiling on every command buffer) and **no LLCC**, fps
tanks to ~20 regardless of plugin binary. Evidence (burst analyzer, biggest burst):

| boot | plugin | adreno_llcc | metal_fps | fps |
|---|---|---|---|---|
| bench | old | ✗ | ✗ | 33.5 |
| bench2 | old | ✓ | ✗ | 33.9 |
| profile2/3, p3b | old+diag | ✓ | draws | 33.6–34.0 |
| p4, m1 | new (M1) | **✗** | draws | **20.0 / 20.1** |
| p5 | new (M1) | ✓ | draws | 33.6 |
| p6 | new (M1) | ✓ | ✗ | 33.8 |
| p5b / p7 | new (M1) | ✓ | 1 | 33.7 / 33.8 (UBWC off/on) |

**Trap: never drop `adreno_llcc=1` from benchmark images.** If cmdline space runs out, drop a
profiling arg instead, or shorten `metal_fps=draws` to `metal_fps=1` (any `metal_fps` value keeps
`hm_fps_on()` true — strstr — so the verdict print still fires; `=draws` only adds per-draw timing).
Logs: `logs/p5.log`, `p6.log`, `p5b.log`, `p7.log` (all with `.live.*` snapshots).

## The plan (revised 2026-12-25 late; M1 tested NEUTRAL and reverted — pivot to the cost centers below)

~~Step 1 (instrumented profile boot)~~ **DONE** — three autonomous profile boots ran
(`logs/profile.log`, `logs/profile2.log`, `logs/profile3.log`; the diagnostic patch went in before
the third). frames.py numbers stayed consistent with baseline (54.6 fps / 9 gaps @12-swipe burst,
20 fps vertical swipes); per-draw program timings still only print for 20+ pass buffers (app
open/close) which the automated gestures never triggered, and GMEM passes list per-draw as 0 us.
The texture-verdict print is what cracked the case (see SMOKING GUN).

~~Step 2 (M1: UBWC for the memoryless main-pass attachment)~~ **DONE, NEGATIVE** — implemented,
verified working (verdict flip, pool recycles UBWC shapes, zero crashes in 5 boots), measured
**performance-neutral** in a clean A/B (33.7 vs 33.8 fps), reverted. See M1 RESULT above.

**Next targets, by expected value:**
1. **Wallpaper ALU shader** — MercuryPosterExtension's 400x640 "fluidity" SDF pass costs
   **13.54 ms** (ALU-bound, not bandwidth). The author already has `hm_poster_half` /
   `hm_poster_divisor` downscaling machinery for multisample poster targets (CA.m:4666-4674) —
   extend the same idea to this pass (render at 1/2 or 1/4 and upscale), or simplify the SDF.
   Biggest single identified cost center.
2. **Draw-count scaling in the full-screen GMEM pass** — 82–106 draws = 7.3–8.0 ms while a
   13-draw full-screen GMEM pass is 0.76 ms; 40–55-draw full-screen SYSMEM passes are 0.3–0.5 ms.
   Find what the 82–106 draws are (per-draw program timings need a 20+-pass buffer — trigger an
   app open/close during a `metal_fps=draws` boot, or use `metal_gmem=0` so sysmem per-draw
   timing works, CA.m:7068 comment) and batch/cull them.
3. **Game sysmem passes** — Sonolus full-screen 2560x1600 SYSMEM pass = 9.71 ms (game targets
   don't get GMEM; find out why via `hakios_metal_cb_pass_sysmem_why()` and print the `why`).
4. Async pipeline compilation; thermal limit evaluation (83.7 °C under load, safety-careful);
   seed coverage expansion via rc.jobs.fps + pull=1; purgeable textures.
Depth/stencil GMEM stays deprioritized.

## Build / test loop (cheap iteration — root image only, no reinstall, no data wipe)

The Metal plugin lives in the **root image** (`darwin/userland/root26-darwin.sh:221` installs
`$OBJ/HakiosMetal` as `lib/HakiosMetal.bundle`), and the root image is embedded in the **boot image**.
So driver iterations never touch the system partition:

```sh
export THEOS=$PWD/.hakios/theos IOS=$PWD/.hakios/ios XNU_SRC=$PWD/.hakios/xnu \
  TOUCH_FW=$PWD/firmware/nabu/novatek_nt36523_k82_fw01.bin \
  XNU_CLANG_DIR=$(ls -d /usr/lib/llvm-19/bin 2>/dev/null || dirname "$(command -v clang)")
export PATH=$PWD/.hakios/bin:$XNU_CLANG_DIR:$PATH
export TOOLCHAIN=cctools HAKIOS_LOCAL_BUILD=1 JB=1

# rebuild plugin + root image (seconds with HAKIOS_STAGE=assemble), then repack a TEST boot image:
# (plugin build step per components/metal build docs; root rebuild:)
HAKIOS_STAGE=assemble bash darwin/userland/root26-darwin.sh
python3 darwin/tools/mk-hakios-img.py --identity "$(cat build/nabu-identity)" \
  --kernel .hakios/xnu/BUILD/obj/mach.development.bcm2837 --root .hakios/ios/root26-dsu.apfs \
  --boot-arg venus=2 --boot-arg fb_hz=60 --boot-arg adreno_llcc=1 \
  [--boot-arg metal_fps=draws for the first UBWC test boot] \
  -o build/hakios-ubwc-test.img
# tablet: fastboot reboot bootloader (from xnuloader) -> wait for serial 1e23747a -> fastboot boot <test img>
```

Benchmark harness (automated gestures, no human needed):
- Bake `RC_JOBS=$PWD/darwin/userland/rc.jobs.fps` into the root image (env of root26-darwin.sh), boot
  with `gpu_log=1 touch_lat=1`, capture `logs/bench.log.live.*` snapshots every ~6 s during the first
  ~3 min (the log keeps only its last minute or two of `tl:` lines), then
  `python3 darwin/tools/frames.py logs/bench.log` for the per-phase report (fps, % within refresh,
  gaps >50 ms, GPU median/p90, heat throttling).
- The tablet swipes itself for ~1 min after boot — tell the user not to touch the screen.

## Traps and learnings (do not relearn the hard way)

- **Stale-log trap**: after a loader return, the loader serves the previous boot's RAM log. Always
  verify freshness: md5 never seen before, no `== END OF LOG ==`, uptime small and growing, epoch
  matches the image you think is running.
- **No-LLCC benchmark artifact (2026-12-25)**: `metal_fps` instrumentation without `adreno_llcc=1`
  tanks the benchmark to ~20 fps (vs ~34) regardless of plugin binary — cost ~40% and looked like
  a source regression for hours. Never drop `adreno_llcc=1` from test images to fit the 607-byte
  cmdline; drop/shorten a profiling arg instead (`metal_fps=1` keeps the verdict print).
- **Long fastboot commands wedge the device** (2026-12-25): `fastboot getvar all` wedged the Xiaomi
  ABL, repeated `oem log` pulls wedged xnuloader — both single-threaded command loops, both needed
  a physical power-cycle. Keep commands short; never let a timeout kill a transfer mid-stream.
- **Charging (2026-12-25)**: ABL `off-mode-charge:0` (never charges while off); PC port = SDP =
  500 mA hard limit; the system's GPU never sleeps, so booting at low battery with a charger
  connected drains. Fixed in the loader (commits `5772e8ad` + `f5dbe35d`): ≤15% + charger →
  loader's own charging screen first (Vol+ starts the system); boot-menu key window 3 s with a
  visible on-screen "VOL+ FOR MENU" hint.
- **Dual-boot layout (final, 2026-12-25 night)**: slot **a = EvolutionX 17.0 Android** (user
  re-flashed via `Auto-Installer_EvolutionX-17.0-..._FASTBOOT_RECOVERY/install_Evolution_X_linux.sh`;
  that script wipes userdata + flashes super but never repartitions, so the HakiOS partitions
  survive ROM flashes). Slot **b = HakiOS** (`build/hakios-loader2.img`). Default active slot = a.
  Switching: `fastboot --set-active=a|b` from a host in ABL fastboot (xnuloader fastboot does NOT
  support slots — "Device does not support slots"); from HakiOS, the loader menu (press Vol+ when
  the "VOL+ FOR MENU" hint shows) → ANDROID switches to slot a and reboots. HakiOS system/data
  live on hakios_system (sda32) + hakios_data (sda33), untouched by ROM flashes. The old
  EvolutionX install had hung at the Mi logo (custom "-dirty" kernel 4.14.357 built 2026-11-16);
  super's _b logical partitions were all empty (num_extents=0) — the re-flash fixed both.
- `fastboot boot` does not work from the xnuloader state (`unknown command`): `fastboot reboot
  bootloader` first, wait for serial `1e23747a`, then `fastboot boot`.
- TWRP recovery image: `~/Downloads/V4-MODDED-TWRP-WINDOWS.img`; adb shell is root.
- On system-update dd: zero BOTH ends of `hakios_data` (first and last 16 MiB) or the alternate HFS+
  header survives and the volume stays read-only.
- `oem screenshot` currently returns all-zero buffers (loader stages `SCREEN.base`, stale under
  fb_flip multi-buffering) — tooling bug, the panel itself is fine (user-confirmed). Fix = publish the
  current front-buffer PA to the loader.
- The five-finger gesture is now off by default (`touch_exit=1` re-enables); USB `logs.sh --stop` /
  `--reboot` is the always-available way out.
- `logs/` is gitignored — evidence and docs live there.

## Open issues backlog (unrelated to the GPU plan)

- Text-renders-as-squares glitch (transient, self-recovers) — capture log+screenshot during an episode.
- Deterministic `icloudmailagent` Swift assertionFailure (same PC twice).
- uicache execute-bit loss (mode 644) on installed apps; `locationd` MAC-policy exec refusal.
- Screenshot channel zero-buffer bug (above).

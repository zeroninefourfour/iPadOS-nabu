# Working plan — GPU performance (UBWC render targets) + session state

Living document for the performance work on the Xiaomi Pad 5 (nabu) HakiOS port.
Full evidence and log analysis: `logs/diagnostics-18.6.2-2026-12-24.md` (gitignored, local only).
Last updated: 2026-12-25.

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

## The plan (agreed 2026-12-25: skip a dedicated profiling boot; fold `metal_fps=draws` into the first UBWC test boot)

**Milestone 1 (1–2 days): one offscreen color render target on UBWC.**
1. Extend the UBWC layout allocation (`components/metal/plugin/src/texture.cpp`, the `desc.compressed`
   path at ~line 391: `l.ubwc = true`, `TILE6_3`, `fdl6_layout`) to render-target usage; formats
   limited to RGBA8/BGRA8 like the existing compressed path. Texture already carries UBWC flag
   geometry (`ubwcOffset_`, `ubwcPitch_`, `ubwcLayerSize_`, `ubwcLogW_/H_`).
2. Draw-pass write path: program the UBWC flag buffer + dst registers when rendering into a UBWC
   target (`components/metal/plugin/src/fake_gpu.cpp:967` has the `A6XX_RB_2D_DST_INFO_FLAGS` UBWC-dst
   detection to learn from). Note the existing refusal: "a kernel stores through linear rows alone on
   this GPU" — compute writes stay uncompressed for now.
3. Sample-side resolve (hardware decompresses inline; driver must emit matching descriptors).
4. Kernel side: confirm flag-buffer memory allocation in `drivers/board/adreno.c`.
Exit criterion: drawn-into + sampled-back correctness AND a benchmark A/B number vs the baseline above.

**Milestone 2: CoreAnimation compose targets** (the 1600x2560 full-screen passes) on UBWC — the real
win: pass time roughly proportional to bytes if bandwidth-bound (8 ms → 2–4 ms expected), plus lower
DRAM power → less heat → less thermal throttling.

**Milestone 3: coverage and fallbacks** — formats beyond RGBA8, compute-write targets, multisample,
correct fallback to linear when UBWC layout is unavailable; corruption testing.

**Later stages (not started):**
- Async pipeline compilation (architecture change in the plugin); consulting Apple's binary archives
  ("none is consulted, the AIR is compiled here"); expanding seed coverage by driving wallpapers and
  transitions through their ranges on a `pull=1` boot with `RC_JOBS=darwin/userland/rc.jobs.fps`, then
  re-pulling.
- Honor purgeable textures (memory pressure → jetsam kills). Thermal limit evaluation (safety-careful).
- Depth/stencil GMEM: deprioritized (see baseline).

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

#!/usr/bin/env python3
"""burst.py RUN.log: touch-burst fps, from a run with boot-args gpu_log=1 touch_lat=1 (rc.jobs.fps drives the gestures).

Reads RUN.log.live.* snapshots first, then RUN.log (a run's log keeps only its last minute or two of tl:
lines). Touch posts (tl: i <slot> posted <us>) are deduplicated by (slot, timestamp) -- the slot is a finger
slot and repeats -- and clustered into bursts (gaps over 2 s). For each burst, the panel's frames
(tl: v <n> ready <us>) in [first post, last post + 0.7 s] are counted and divided by that window:
the fps the user sees while the gesture runs. The biggest burst is the benchmark number to compare
across boots; compare only boots with the same boot args (notably adreno_llcc=1 -- without it,
metal_fps instrumentation tanks the number to ~20 fps; see .mistral/AGENTS.md).
"""
import re, glob, sys, bisect
base = sys.argv[1]
files = sorted(glob.glob(base + '.live.*'), key=lambda p: int(p.rsplit('.',1)[1])) + [base]
posts = set(); frames = {}
for f in files:
    data = open(f,'rb').read().decode('utf-8','replace')
    for m in re.finditer(r'tl: i (\d+) posted (\d+)', data):
        posts.add((int(m.group(1)), int(m.group(2))))
    for m in re.finditer(r'tl: v (\d+) ready (\d+)', data):
        frames[(int(m.group(1)), int(m.group(2)))] = 1
ts = sorted(t for _, t in posts)
ft = sorted(t for _, t in frames)
print(f"{base}: {len(posts)} posts, {len(ft)} frames")
bursts = []; cur = [ts[0]] if ts else []
for t in ts[1:]:
    if t - cur[-1] > 2_000_000: bursts.append(cur); cur = [t]
    else: cur.append(t)
if cur: bursts.append(cur)
for i, b in enumerate(bursts):
    lo, hi = b[0], b[-1] + 700_000
    n = bisect.bisect_right(ft, hi) - bisect.bisect_left(ft, lo)
    dur = (b[-1]-b[0])/1e6 + 0.7
    print(f"  burst {i}: {len(b)} posts, span {(b[-1]-b[0])/1e6:.2f}s, {n} frames -> {n/dur:.1f} fps")
if bursts:
    big = max(bursts, key=len)
    lo, hi = big[0], big[-1] + 700_000
    n = bisect.bisect_right(ft, hi) - bisect.bisect_left(ft, lo)
    dur = (big[-1]-big[0])/1e6 + 0.7
    print(f"  BIGGEST: {len(big)} posts -> {n} frames / {dur:.2f}s = {n/dur:.1f} fps")

# Dials render speed: experiment plan

Status (2026-12-12, branch `feature/dials-benchmark`): phase 0 done; **E4
adopted**. Dials render as 4 concurrent chunk movies: A496 in 90 s instead of
218 s on the internal SSD (2.42×), bit-identical frames. David keeps the
current journey on the internal SSD, so that's the drive to optimise for
(the external QLC drive wasn't tested). Confirmed on a real journey by David: A354's dials
took 5:57 on main (external drive), 2:47 with 4 writers on the external
drive, and 1:41 on the internal SSD. Still worth a glance: final export
time reading chunks vs a single dials.mov. See "E4 results"
and "E4 as built".

Running the benchmark (release build; artwork takes ~40 s for A496, built
once per invocation):

    swift build -c release
    .build/release/DriveBuilder dials-benchmark -j 3 --frames 10000 --repeats 3
    .build/release/DriveBuilder dials-benchmark -j 3 --frames all --modes full

Other options: `--start`, `--modes draw encode full`, `--draw-concurrency`,
`--window`, `--ring-stride`, `--label`, `--keep`, `--output`. Results go to
`~/Library/Caches/DriveBuilder/DialsBenchmark/benchmarks.csv`.

Goal: make `dials.mov` render faster, changing only what measurements show is
worth it. Each experiment below says what it tests, how to measure it, and
what result would mean adopting it.

## What we already know

From earlier sessions (2026-08 to 2026-10, M1 Ultra):

- **The ProRes encoder limits a full render; drawing doesn't.** Dials at
  roughly 700×2120: drawing alone ~1707 fps; drawing plus encoding ~431–524
  fps; encoding alone ~466 fps. The writer keeps about 3.5 cores busy.
- **VideoToolbox picks the hardware encoder** ("AppleProResHW 4444"). The
  M1 Ultra has 4 ProRes engines, and one `AVAssetWriter` uses one.
- **More writers scale well in short benchmarks:** encode-only ~466 fps
  with 1 writer, ~900 with 2, ~1185 with 4, ~1733 with 6.
- **The chunk-and-join attempt was reverted** (branch
  `feature/parallel-prores-writers`, commit c8c1570). Five-minute benchmarks
  showed 1.9×, but the real full-length render got slower (5m56s → 7m15s)
  and slowed down as it ran. The suspected causes were writing every frame
  twice (temp chunks, then the joined copy) and the QLC external drive
  running out of its fast write cache.
- **A real dials frame is ~1.05 MB**, so a 48-minute journey is about 95 GB.
  The external drive ("Driving Videos", Crucial P3 QLC) slows down sharply
  once its fast write cache fills. Disk I/O is a bottleneck in its own right.
- **Timings drift:** running benchmarks back to back slows the machine by up
  to about 50% (heat), and background processes can swing single runs by 2×.
- **Current baseline:** A496 (110k frames) renders in 4m15s at ~524 fps,
  after the progress-map track-caching fix on 2026-10-25.

The main unknown is **what the ~3.5 cores are doing during encoding.** If
it's a CPU step inside VideoToolbox (for example converting BGRA to
YUV 4:4:4 + alpha before the hardware encodes it), a single writer is limited
by a CPU thread, not the engine. That changes which fix is best.

## Phase 0: measurement setup

Build this before any optimisation, so every experiment is measured the same
way.

### 0.1 Instrument `AlphaMovieWriter`

Add an optional stats record, cheap enough to leave switched on:

| Measure | Tells us |
|---|---|
| Time the append loop spends waiting for `isReadyForMoreMediaData` | Encoder is the bottleneck |
| Time the append loop spends waiting for the next drawn batch (`await next`) | Drawing is the bottleneck |
| Total drawing time across all workers | Drawing cost per frame |
| `finishWriting` time | Time spent flushing at the end |
| fps for each 10k-frame window | Whether it slows down over the run (the failure mode last time) |
| Output bytes per frame | Disk load |
| Process CPU time ÷ wall time (`getrusage`) | Cores in use |

### 0.2 A hidden `dials-benchmark` CLI command

Modelled on `scrub-benchmark` (`shouldDisplay: false`). Options:

- `--journey`, `--frames N` (default 10 000 for quick comparisons; `all` for
  full-length runs)
- `--output DIR`: defaults to a scratch folder on the **internal SSD**, never
  the Driving Videos drive, unless a run is specifically about that drive
- `--mode draw | encode | full`:
  - `draw`: draw into buffers and discard them (no writer)
  - `encode`: draw a ring of ~64 real frames once, then encode them over and
    over (no drawing cost)
  - `full`: the real pipeline
- Experiment switches added as each experiment needs them: `--writers`,
  `--draw-concurrency`, `--feed poll|callback`, `--pixel-format`, `--codec`
- Prints a one-line summary per run (config, fps, wall time, the stats
  above) and appends it as CSV to `benchmarks.csv` in the output folder, so
  results build up over a session

The artwork setup (map tiles from Mapnik) takes a while. Cache the tiles for
the benchmark, or report setup time separately, so it doesn't swamp a
10k-frame run.

### 0.3 How to run comparisons

- Screening runs: 10k frames, internal SSD, configurations **alternated**
  (A B A B A B), three of each. Report the median.
- Start each session by re-running the baseline configuration, to catch
  heat or background-load drift.
- Before adopting anything: one **full-length** run of the longest journey
  (A496), on the internal SSD and then on the Driving Videos drive after it
  has had time to recover. Check the per-window fps for slowdown during the
  run.
- **Correctness:** the decoded frames must match the baseline. For a ProRes
  experiment, decode a sample of frames (including every chunk boundary) from
  old and new outputs and compare pixels; they should be identical or within
  ProRes rounding. For a codec change, compare quality numerically and by eye
  (see E7).

### 0.4 Baselines and profiling

1. Run `draw`, `encode` and `full` modes at 1 writer: today's numbers on
   today's code and OS.
2. Profile an `encode` run with xctrace (Time Profiler, all threads) and find
   where the ~3.5 cores go: VideoToolbox pixel conversion, ProRes HW driver
   threads, AVAssetWriter's file writing, or our append loop.
3. Check which input pixel formats the ProRes hardware encoder accepts
   without converting (the encoder's supported formats, or what the writer
   input's pixel buffer pool prefers when given no format).

**The 0.4 results decide the order of phase 1 and 2.**

### Phase 0 findings (2026-12-12, A496 = journey 3, 116 659 frames)

1. **Drawing is far from the limit.** Draw-only: ~2200 fps on ~15 cores.
   In a full render, drawing uses ~4–5 cores and the append loop spends
   ~97% of the wall time waiting for the encoder.
2. **The encoder is hardware-bound, not CPU-bound.** Encode-only
   (blitting pre-drawn frames) uses ~1.1 cores in-process plus ~0.2 in
   `VTEncoderXPCService`. A Metal System Trace showed no GPU work from
   DriveBuilder or the encoder service. VideoToolbox uses
   "AppleProResHW 4444", whose native input format is `s4as` (16-bit
   4:4:4 YCbCr + 16-bit alpha, tri-planar); our BGRA is converted
   somewhere inside the media hardware path, not on the CPU or GPU.
   → **E2 is deprioritised**: there's no CPU conversion to move, and
   `s4as` is twice the bytes per pixel of BGRA.
3. **Encoder speed depends on CPU load.** Encode-only went from ~470 to
   ~580 fps (+24%) with four busy-looping CPU threads running alongside,
   repeated twice, alternated. Apple silicon seems to raise memory/media
   clocks with CPU load. That's why a full render (~4 cores drawing) beats
   encode-only, and **CPU load must be matched when comparing
   configurations.**
4. **The system flips between a slow and a fast state.** The same 10k-frame
   window ran at ~770 fps one time and ~520 the next (encode-only: ~820 vs
   ~475). The full-length run did ~535 fps for 50k frames, then ~780 for
   the rest. Frame content isn't the cause: early and late windows run the
   same speed in the same state. Suspect: other media work on the machine.
   Chrome was running and had started a `VTDecoderXPCService` that was
   using CPU (video playback), which may hold the media block in a
   lower-power state. **Before more measurements: quit video playback (and
   ideally Chrome), then check the 10k screen gives consistent numbers.**
   If both states still appear, consider `powermetrics` (needs sudo) to
   watch the media engine's power state during a run.
   **Follow-up with Chrome quit (same day):** runs are now steady but at
   the *slow* level: full 527–536 fps, encode-only 517–526 fps, over many
   repeats. So the ~780 fps fast state only ever appeared *while Chrome
   was playing video*. Tried to reproduce it without Chrome, each A/B
   alternated twice: simulated 4K HEVC playback at 30 fps
   (`AVAssetReader` on the A496 front footage) gave +3% (543 vs 528);
   a light or moderate Metal compute load (~1% or ~12% GPU busy) made no
   difference. **The trigger is still unknown.** It could be worth ~45%,
   so it's worth one test with real Chrome playback again, plus
   `powermetrics` if it reappears.
   **CPU load, rechecked cleanly:** four busy loops lift encode-only to
   ~596 fps (+15%) but *not* the full render (515 vs 527), which already
   keeps ~4 cores busy drawing. → Busy-looping the CPU isn't a usable trick.
   The single-writer encode ceiling is ~600 fps; a full render gets ~530.
5. **Full-length baseline (internal SSD):** 183 s, 637 fps average
   (mixture of both states), 1.21 MB/frame (~141 GB), no slowdown from the
   internal SSD.
6. Ring layout for encode mode (consecutive vs spread frames) made no
   difference; consecutive is the default.

## Phase 1: single-writer improvements (cheap, low risk)

### E1: How frames are fed to the writer
The append loop checks `isReadyForMoreMediaData` and sleeps 2 ms in between.
At ~524 fps that's about one frame's worth of time, so the encoder may sit
idle. Compare with `requestMediaDataWhenReady(on:)`, or a shorter sleep.
**Measure:** fps, and time spent waiting for the encoder. **Adopt if** fps
improves at least 3% across repeated runs.

### E2: Input pixel format (only if 0.4 finds conversion on the CPU)
Draw in BGRA as now, then convert each frame in the drawing workers (vImage,
running in parallel) to the encoder's native 4:4:4 + alpha format, and hand
that to the writer. This moves the conversion out of one VideoToolbox thread
and onto all the cores. **Measure:** encode-mode and full-mode fps, CPU
time; decoded-frame comparison (colour matrix, premultiplied alpha
handling). **Adopt if** full-mode fps improves at least 15%.

### E3: Drawing concurrency
At encoder-limited speed, 20 drawing threads per batch may compete with
VideoToolbox's own threads. Try `--draw-concurrency` 4, 8, 12, 20.
**Measure:** fps and CPU time. **Adopt** the smallest setting that's within
2% of the best.

## Phase 2: multiple writers, without the join (the main lever)

### E4: N chunk files, written once
Split the frame range into N contiguous chunks, each with its own
`AVAssetWriter` (on its own ProRes engine), all writing at once:
`dials.0.mov` … `dials.N-1.mov`. **No join step:** the final composition
inserts each chunk's time range directly (`FinalVideoComposer` already
inserts dials piece by piece per segment, so taking a list of assets is a
small change). Every frame is written to disk exactly once, which removes
the doubled writes that seemed to sink the last attempt.

Drawing layout: one shared drawing pool feeding N writers, frames handed out
in index order so that all chunks advance together (which also spreads disk
writes evenly), rather than N independent pipelines each grabbing every core.

- **Screening:** N = 1, 2, 3, 4 (4 = one writer per ProRes engine), 10k
  frames, internal SSD.
- **Full length:** best N, A496, internal SSD, then the Driving Videos drive
  after it has recovered. Per-window fps must stay flat.
- **Disk check:** compare the drive's write speed with what N writers produce
  (~31 MB/s of output per 30 fps of throughput; ~1185 fps would be about
  1.2 GB/s). If the QLC drive can't keep up for a 95 GB file, render dials to
  the internal SSD and either keep them there or move them afterwards (and
  time the move).

**Adopt if** the full-length render on the real output location is at least
1.4× faster and per-window fps stays flat.

**Wiring needed if adopted** (not part of the experiment):

- `RenderInputs` / `RenderRecords` treat dials as a set of chunk files
  (version bump, so old single-file renders count as out of date)
- The Studio's output status and the output-folder watcher
- `JourneyPlacement`'s `dials.mov` clock
- Clean up old chunk files when the chunk count changes

**Also check the final export:** time the full final export from chunks
against a single `dials.mov`. Reading from several files must not slow it
down. Frame-check the chunk boundaries in `final.mov`. Last time, trimmed
lead-ins made ffmpeg read one frame off; here there's no trimming, but check
anyway.

### E4 results (2026-12-12)

`ChunkedAlphaMovieWriter` (in `Renderers/`) runs N `AlphaMovieWriter`s
in a task group, each on a contiguous chunk with 1/N of the drawing
concurrency. Benchmark: `--writers 1 2 3 4` alternates them in one run.

Screening, 10k frames, internal SSD, 3 repeats, medians:

| Writers | Full | Encode-only | Per-chunk fps (full) |
|---|---|---|---|
| 1 | 520 | 511 | 520 |
| 2 | 989 (1.90×) | 1003 | ~495 each |
| 3 | 1133 (2.18×) | 1133 | ~378 each |
| 4 | 1297 (2.49×) | 1334 | ~325 each |

Two writers each get a full engine. A third and fourth share capacity: the
total levels off around 1300 fps. Drawing still isn't the limit (7.6
cores at 4 writers; draw waits ~0).

Full length, A496 (116 659 frames, ~141 GB), internal SSD, one run each,
per-10k-frame fps all flat (no slowdown over the run, unlike 2026-10's
chunk-and-join attempt):

| Writers | Time | fps | Speed-up |
|---|---|---|---|
| 1 | 218 s | 534 | — |
| 2 | 117 s | 995 | 1.86× |
| 4 | 90 s | 1295 | 2.42× |

**Correctness:** 10k frames rendered with 1 writer and with 4; all 10 000
decoded frames (BGRA, chunks played in order) are **bit-identical**,
including every chunk boundary.

**Open questions before adopting:**
- **Output drive.** 4 writers produce ~1.5 GB/s. The Driving Videos QLC
  drive probably can't sustain that once its SLC cache fills (and a
  141 GB render will fill it). Needs a full-length run there, rested drive,
  watching the per-window fps, or rendering dials to the internal SSD.
- **Final export from chunks.** `FinalVideoComposer` must insert time ranges
  from N chunk assets; time the export against single-file dials and
  frame-check `final.mov` at the chunk boundaries.
- **Writer count:** 2 gives most of the gain with half the disk rate; 4
  is best on the internal SSD. Choose after the drive test.

### E4 as built (2026-12-12)

- `DialsMovie` (Renderers/DialsMovie.swift): dials.mov is a few-KB
  QuickTime **reference movie** playing `dials-chunks/dials.0.mov` …
  `dials.3.mov`, written last, so its presence means the chunks are
  complete. Render records, staleness checks, the status grid, Studio's
  player and QuickTime Player all keep working with the dials.mov name.
- AVFoundation stores the references as **absolute** file URLs (tried
  storage and relative-URL variants: always absolute), so a moved journey
  breaks them. `DialsMovie.asset(at:)` builds the sequence (an
  `AVMutableComposition`; an in-memory `AVMutableMovie` fails as a
  composition source with -12780) from the chunks beside dials.mov, and
  rewrites a stale reference movie, keeping its modification date.
  `FinalVideoComposer` and Studio's player read dials through it.
- `JourneyRenderer.dialsWriterCount` (default 4) and `Dials --writers`
  (1 = the old single file). A render first removes the previous dials
  (single file or chunks) and cleans up after a failure. Old single-file
  renders still work as before.
- Tests: chunk ranges, chunk ordering, playback across chunk boundaries
  via the reference movie and via `asset(at:)`, a moved folder (plays,
  reference repaired, date kept), and a real final-video composition with
  red/green chunks either side of the boundary.

## Phase 3: a different codec (separate experiment, quality risk)

### E5: HEVC with alpha
`AVVideoCodecType.hevcWithAlpha` runs on the separate HEVC engines and should
make the file 10× or more smaller, so the disk problem mostly goes away.
The cost is quality: it's lossy, and the final export encodes it to HEVC a
second time.

- **Measure:** fps (1 and N writers), bytes per frame, at quality settings of
  0.8, 0.9 and 1.0.
- **Quality:** PSNR/SSIM against the ProRes render; also crops of dial text,
  the speedo needle and map labels, composited over a contrasting background
  (not just viewed as black-on-transparent), compared at 100% and 200%.
- **Final export:** HEVC dials compete with the front footage for HEVC
  decoding, so time a full final export too.

**Adopt only if** you can't tell the difference in `final.mov` and the
end-to-end time (dials plus final export) beats phase 2's result.

## Phase 4: drawing speed (only if phase 1–3 make drawing the limit)

If multiple writers push encoding past ~1700 fps, drawing becomes the
bottleneck. Measure with `--mode draw`, then:

- Replace the batch-at-a-time drawing (each batch waits for its slowest
  frame) with workers that pull frame numbers continuously, plus a reorder
  buffer before appending
- Merge each dial's solid background and face into one image
- Create the altitude dial's font once instead of every frame
  (`AltitudeRenderer.swift:288`)
- Cache pre-rotated needle images at ~0.25° steps (RAM for speed)

## Order of work

1. Phase 0 (instruments, benchmark command, baselines, profile). Commit
   the tools on their own branch; they're worth keeping.
2. E1 and E3: quick switches, minutes each.
3. E2 if profiling points at CPU conversion.
4. E4 screening, then the full-length runs that decide it.
5. E5 as a separate branch, if disk use remains a concern after E4.
6. Phase 4 only if the per-run stats show drawing is now the limit.

Record each result (date, configuration, median fps, notes) in a results
table at the end of this file as we go.

## Results

| Date | Experiment | Config | Frames | Output | Median fps | Notes |
|---|---|---|---|---|---|---|
| 2026-12-12 | baseline | draw, 20-way | 10k from 0 | — | 2222 | ~15 cores |
| 2026-12-12 | baseline | encode | 10k from 0 | internal | 487 | slow state |
| 2026-12-12 | baseline | full | 10k from 0 | internal | 541 | slow state |
| 2026-12-12 | CPU load | encode, idle vs 4 busy loops | 10k from 0 | internal | 468 vs 584 | 2 alternated pairs |
| 2026-12-12 | state flip | full, from 0 / from 70k | 10k | internal | 767 / 778, then 765 / 524 | fast then slow, same windows |
| 2026-12-12 | baseline | full | all 116 659 | internal | 637 | 535 for 50k frames, then 780 (Chrome playing video) |
| 2026-12-12 | clean baseline | full / encode, Chrome quit | 10k from 0 | internal | 533 / 521 | 4 repeats, steady |
| 2026-12-12 | playback | full, with simulated 4K HEVC playback | 10k from 0 | internal | 528 vs 543 | +3% |
| 2026-12-12 | GPU load | full / encode, none vs ~1% vs ~12% GPU | 10k from 0 | internal | ~527 all | no effect |
| 2026-12-12 | CPU load | 4 busy loops, full / encode | 10k from 0 | internal | 527→515 / 521→596 | helps encode-only, not full |
| 2026-12-12 | E4 screen | full, 1/2/3/4 writers | 10k from 0 | internal | 520 / 989 / 1133 / 1297 | 3 repeats |
| 2026-12-12 | E4 full length | full, 1/2/4 writers | all 116 659 | internal | 534 / 995 / 1295 | 218 / 117 / 90 s; flat windows |
| 2026-12-12 | E4 correctness | 1 vs 4 writers | 10k from 0 | internal | — | all frames bit-identical |
| 2026-12-12 | E4 real render (David, Studio) | A354 dials: main vs 4 writers | all | external QLC / internal | — | 5:57 (main, external) → 2:47 (external, 2.1×) → 1:41 (internal, 3.5×) |

## Final export after E4

Measured with the hidden `final-benchmark` command on A354, internal SSD.
Each run exported a 120 s stretch of the drive (drive seconds 300–420).

| Variant | fps | Notes |
|---|---|---|
| chunked dials (as built) | 192 | |
| dials.mov opened as one movie | 192 | chunking costs nothing |
| chunked, no Core Animation overlay | 193 | the shadow/labels cost nothing |
| 2 / 3 exports at once | 100 + 100 / 3 × 67 | shared ~200 fps cap |
| plain HEVC transcode of front.mov | 187 | same cap with no composition at all |
| front.mov decode only, native 10-bit | 735 | 8-bit output conversion: ~180 |
| raw HEVC 4K encode: default / speed priority | 190 / 310 | 2 writers add nothing |
| H.264 / ProRes 422 / HEVC 1080p presets | 171 / 77 / 147 | |
| composite only (reader output), 10-bit / 8-bit | 139 / 68 | slower than the export session |

The final export is limited by the 4K HEVC encoder at its default speed,
not by the dials, the overlay, decoding, or the disk. The only lever is
`kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality`, which is
about 1.6× faster as raw encoding speed. It costs ~1.3 dB PSNR (SSIM
0.941 → 0.924) at the same bitrate. AVAssetExportSession can't set it,
and a reader-composition pull loop is slower than the export session, so
using it would mean parallel readers feeding one writer. That's not
pursued for now.

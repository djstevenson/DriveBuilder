# Timeline editor: implementation plan

Status: proposal, not started (captured 2026-12-03).

Goal: replace typing lat/long into dialogs with a timeline view of the
journey's video in Studio, with a lane per kind of location-based item.
Items can be added, removed, edited, and moved directly on their lane. The
video can be scrubbed quickly, with per-frame resolution where an edit needs
it. The first version covers **annotations** and **route-map labels**;
camera overrides and chapters follow later.

## How the existing code shapes the design

- **The timeline runs on drive seconds.** `JourneyTimeline` already converts
  every clock through drive seconds, and `dials.mov` uses the same clock.
  Final.mov's clock depends on the intro and route map having been rendered,
  and the camera clocks change with each segment. Drive seconds are always
  available.
- **Items stay stored by location.** Placing things by lat/long keeps them
  right when sync offsets change, and the timeline must not undo that. It
  only converts in both directions:
  - **Location to time** for display, using `JourneyPlacement.place(_:)`,
    which is already cached.
  - **Time to location** when an item is dropped or added, using
    `DriveTrack.location(atDriveSeconds:)`.

  Dragging an item just writes a new location. The database and renderers
  don't change, and nothing needs a render-version bump.
- **Each type has a natural lane shape:**
  - **Annotation:** a bar from `end − bannerDuration` to `end`. The length
    comes from `AnnotationRenderer(text:).durationSeconds`, so it can be
    shown without rendering anything.
  - **Route-map label:** a point marker at its reveal location. The animated
    route map only shows a squashed version of the drive, but where the car
    passes the spot is the real fact, and that belongs on the drive timeline.
  - **Later:** camera overrides become bars with two handles (start and end
    locations), and chapters become point markers. The lane code should
    support both point and span items from the start.

## A limit on frame-accurate editing

Because the time→location→time round trip goes through the track, it isn't
always exact:

1. **When the car is stopped** (lights, queues), many frames map to the same
   spot. `TrackLocator` snaps to the arrival, so a frame-accurate drop while
   stationary jumps back to the moment the car arrived.
2. **Near places passed twice within 200 m**
   (`TrackLocator.distinctPassMetres`), a drop gives an `.ambiguous` location
   and can't be saved.
3. **Moving between 10 Hz telemetry samples is fine.** Locations are stored
   as doubles and interpolated, and at 30 fps a frame is about 0.5 m at
   30 mph.

Plan for the first version: while dragging, show a ghost at the time the
item will actually land after the round trip, and turn it red for ambiguous
or off-track spots. That keeps the location model intact. If stopped-car
snapping matters in practice (say, a banner ending exactly as the lights
change), add an optional per-item seconds nudge later. That's a schema
change, so decide it deliberately rather than by accident.

## Architecture

### Package (`DriveBuilder`), all testable without UI

1. **`JourneyLibrary.drivePreview(journeyID:) -> AVComposition`**
   - Front footage for each segment, trimmed by its start offset and length,
     joined end to end so the composition's time equals drive seconds.
   - Optionally `dials.mov` as a second video track (see open question 1).
   - Reuses the segment logic in `FinalVideoComposer.SegmentFootage` and
     `placeSegments`. Pull that out into a shared helper rather than copying
     it.
2. **Additions to `JourneyPlacement`:**
   - `location(atDriveSeconds:)`, a direct pass-through. (Today it's only
     reachable through the `.dials` clock.)
   - `roundTrip(driveSeconds:) -> Result<Placement, TrackLocatorError>`,
     which places the location found at a time. This drives the drag ghost.
   - `driveDuration` and the segment start times, for the ruler.
   - `annotationSpan(text:end:) -> ClosedRange<Double>`, which also checks
     the banner doesn't start before the drive (`AnnotationTooEarlyError`)
     and flags overlapping banners.
3. **`TimelineScale`**, a pure value type:
   - Converts between drive seconds and x position given zoom and scroll.
   - Picks tick spacing for the ruler.
   - Snaps times to frames (using the front track's `nominalFrameRate`).
   - Snaps a dragged item to the playhead within a few pixels.

### Studio

4. **A new `JourneySection.timeline`.** It reuses the item lists and
   `placement` that `JourneyDetailView` already loads and reloads, and it
   presents sheets and deletions through `JourneyPresenter` (sheets inside
   sections appear late or never).
5. **`TimelineModel`** (`@Observable @MainActor`). It owns:
   - The `AVPlayer` and the current drive seconds (from a periodic time
     observer).
   - Zoom, selection, and drag state.
   - Seeking:
     - **During scrubs:** `seek(to:toleranceBefore:toleranceAfter:)` with a
       loose tolerance, coalescing seeks so a new one only starts once the
       last finishes. This keeps 4K HEVC scrubbing smooth.
     - **On release:** an exact seek.
   - Frame stepping with `AVPlayerItem.step(byCount:)`.
6. **Views:**
   - **`TimelineView`:** the player on top, then a transport bar, a ruler,
     the lanes, and a playhead line across all of them.
   - **Transport bar:** play/pause, back/forward one frame, back/forward one
     second, and the current time on the drive clock and on final.mov's
     clock when it's known.
   - **Ruler:** drawn with a `Canvas`, with segment joins marked.
   - **`TimelineLane`:** generic over a small `TimelineItem` (id, label, a
     point or a span, and its state: OK, warning, or unplaceable).
   - **Item views:** real views, so they get hit-testing, drag gestures,
     context menus, and accessibility identifiers.
   - **Scrolling and zoom:** horizontal scrolling, with zoom from pinch,
     ⌘+ and ⌘−, and "fit". Fully zoomed in shows about 10 px per frame.
     Fully zoomed out fits the whole drive.
   - **Unplaceable items:** listed in a strip at the end of the lane, so they
     never disappear without notice.
7. **Interactions:**

   | Action | Result |
   |---|---|
   | Click the ruler or empty lane space | Moves the playhead |
   | Drag the playhead | Scrubs (loose seeks), then an exact seek on release |
   | Space, ←/→, ⇧←/⇧→ | Play/pause, step one frame, step one second |
   | Click an item | Selects it and moves the playhead to its key time (the annotation's end, the label's reveal) |
   | Drag an item | Shows a ghost at the round-tripped time; on release, writes the location with `update…` |
   | Double-click an item, or ⏎ | Opens the existing edit sheet |
   | ⌫, or Delete in the context menu | Goes through the existing `confirmDeletion` |
   | "Add here" (lane context menu or toolbar) | Opens the existing add sheet with the location filled in from the playhead |

   `AnnotationForm` and `RouteMapLabelForm` only need an `initialLocation`
   parameter. The `JourneySheet` add cases become
   `.addAnnotation(at: TrackLocation?)` and the route-map-label equivalent.
8. **Undo.** Dragging makes accidental edits much more likely, and Undo is
   already wanted, so this is the place to start. Register add, move, and
   delete with the window's `UndoManager`:
   - **Move:** the undo action restores the previous location.
   - **Delete:** the undo action re-inserts the same fields. The row gets a
     new id, which is fine because rendered movies are named by `video`,
     not id.

## Phases

| Phase | Scope | Done when |
|---|---|---|
| 0. Spike | Build `drivePreview` for a multi-segment journey and measure loose seeks, exact seeks, and `step(byCount:)` on the 4K footage, across a segment join | Exact seeks are fast enough by feel, or we decide to use proxies (see risks) |
| 1. Package | `drivePreview`, the placement helpers, `TimelineScale`, `annotationSpan` | Swift Testing tests against the A338 fixture: time→location→time round trips, ambiguity and stopped-car snapping, scale and tick maths |
| 2. Read-only timeline | Section, player, transport, ruler, both lanes, playhead, zoom, click to select or seek | Screenshot check of a real journey; items line up with the existing list captions |
| 3. Editing | Drag to move with ghost and validation, add at the playhead, edit/delete via the existing sheets, keyboard shortcuts | Moving an annotation updates the Annotations list caption and marks final.mov out of date |
| 4. Undo | Add, move, and delete in the timeline | Undo and redo round-trip in the database |
| 5. Polish (optional) | Thumbnail filmstrip lane (`AVAssetImageGenerator`), a preview of the banner or sign over the player at the playhead, a "jump to next/previous item" command | — |

After that, camera overrides (span with two handles) and chapters (point)
should mostly be new `TimelineItem` adapters.

## Risks

- **Scrub performance on long HEVC footage.** If phase 0 is disappointing,
  the fallback is a low-resolution proxy of the front footage, generated
  once and stored in `output/`. Phase 0 exists to find this out early.
- **The QLC video drive.** It slows down after heavy writes, so measure
  phase 0 with the drive rested, or the numbers will mislead.
- **Annotation lengths depend on font metrics.** `AnnotationRenderer`
  measures the text with CoreText, so the bar lengths are exact. It does
  mean re-measuring when text changes, which is cheap.

## Open questions

1. **What should the preview show?** Front footage only is simplest. Front
   footage with `dials.mov` composited in its corner gives more context, but
   only works once dials has been rendered and is up to date.
   *Leaning: front footage only to start.*
2. **Timeline section or separate window?** A section in the journey window
   reuses everything that's already loaded. A separate window gives more
   room for the player. *Leaning: section to start.*
3. **Is snapping when the car is stopped acceptable** (with the ghost showing
   where the item will land), at least until a per-item nudge proves
   necessary?

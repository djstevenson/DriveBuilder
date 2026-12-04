# Timeline editor: implementation plan

Status: phases 0–5 done, plus camera, speed-limit (see `speed-limit-lane-plan.md`), and chapter lanes (notes below).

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
   - Built in phase 0 as `DrivePreview.swift`. It lays segments out from
     `JourneyTimeline.spans`, the same source as every other drive-clock
     conversion, rather than sharing `FinalVideoComposer.placeSegments`:
     that function is mostly about the rear footage, dials.mov, and speed-up,
     none of which the preview has.
2. **Additions to `JourneyPlacement`:**
   - `location(atDriveSeconds:)`, a direct pass-through. (Today it's only
     reachable through the `.dials` clock.)
   - `drop(atDriveSeconds:) -> Result<Drop, TrackLocatorError>?`, which
     places the location found at a time: where a dropped item will land.
     This drives the drag ghost.
   - `driveDuration` and the segment start times, for the ruler.
   - `annotationSpan(text:end:) -> ClosedRange<Double>`, which also checks
     the banner doesn't start before the drive (`AnnotationTooEarlyError`)
     and flags overlapping banners.
3. **`TimelineViewport`** (named `TimelineScale` in the first draft), a
   pure value type:
   - Converts between drive seconds and x position given zoom and scroll.
   - Picks tick spacing for the ruler, down to frame ticks.
   - Zooms about an anchor, scrolls, pages to reveal the playhead, and
     follows the view's width, all clamped to the drive and the zoom limits.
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
   - Seeking: always exact (zero tolerance), coalesced so a new seek only
     starts once the last has finished, with the latest target replacing
     any pending one. Phase 0 showed exact seeks are fast enough to scrub
     with, and show three times as many distinct frames as loose ones.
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
| 1. Package | `drivePreview`, the placement helpers, `TimelineViewport`, `annotationSpan` | Swift Testing tests against the A338 fixture: time→location→time round trips, ambiguity and stopped-car snapping, scale and tick maths |
| 2. Read-only timeline | Section, player, transport, ruler, both lanes, playhead, zoom, click to select or seek | Screenshot check of a real journey; items line up with the existing list captions |
| 3. Editing | Drag to move with ghost and validation, add at the playhead, edit/delete via the existing sheets, keyboard shortcuts | Moving an annotation updates the Annotations list caption and marks final.mov out of date |
| 4. Undo | Add, move, and delete in the timeline | Undo and redo round-trip in the database |
| 5. Polish (optional) | Thumbnail filmstrip lane (`AVAssetImageGenerator`), a preview of the banner or sign over the player at the playhead, a "jump to next/previous item" command | — |

After that, camera overrides (span with two handles) and chapters (point)
should mostly be new `TimelineItem` adapters.

## Risks

- **Scrub performance on long HEVC footage.** Resolved by phase 0: no
  proxy needed. One caveat: it was measured with nothing else using the
  video drive, and a render running at the same time will compete for it.
- **Annotation lengths depend on font metrics.** `AnnotationRenderer`
  measures the text with CoreText, so the bar lengths are exact. It does
  mean re-measuring when text changes, which is cheap.

## Phase 0 results (2026-12-03)

Measured with the hidden `DriveBuilder scrub-benchmark --journey <id>`
command, which plays the drive preview through an `AVPlayer` and times each
operation until its decoded frame is available (via
`AVPlayerItemVideoOutput`), not just until the seek returns. The footage is
the iPhone front camera: 4K HEVC with B-frames, about 30 Mbit/s, 29.997 fps
average (slightly variable frame rate).

| Test | Journey 3, A496 (3 segments, 62 min) median / p90 | Journey 6, A354 (1 segment, 79 min, cold cache) median / p90 |
|---|---|---|
| Ready to play | 173 ms | 188 ms |
| Exact seek, anywhere | 24 / 34 ms | 27 / 42 ms |
| Loose seek, anywhere | 10 / 12 ms | 11 / 13 ms |
| Exact seek, within ±5 s | 20 / 34 ms | 22 / 30 ms |
| Step +1 frame | 10 / 19 ms | 10 / 19 ms |
| Step −1 frame | 15 / 33 ms | 15 / 33 ms |
| Steps across a segment join | 11–24 / 24–42 ms | — |
| Exact seeks either side of a join | 27–41 ms | — |
| Scrub, exact seeks, coalesced | 63 distinct frames/s | 57 distinct frames/s |
| Scrub, loose seeks | 19 distinct frames/s | 19 distinct frames/s |

What this means for the design:

- **No proxy.** The original footage scrubs at close to display rate on the
  M1 Ultra.
- **Exact seeks everywhere.** Loose seeks are quicker each, but they snap
  to keyframes, so a drag shows only about 19 distinct frames a second
  against about 60 for exact ones.
- **Frame stepping uses `AVPlayerItem.step(byCount:)`.** The footage's
  frame rate varies slightly, so frames don't sit on an exact 1/30 s grid;
  stepping follows the real frames. Item times don't need frame snapping
  anyway, as they're stored as locations.
- **Segment joins need no special handling.** Seeks and steps across them
  behave like anywhere else.

## Phase 1 notes (2026-12-03)

Built as planned, in `JourneyPlacement.swift`, `TimelineViewport.swift`, and
`DrivePreview.swift`, with tests in `TimelineTests.swift`. Changes from the
first draft:

- **No frame snapping in the viewport.** Phase 0 found the footage's frame
  rate varies slightly, and items are stored as locations anyway, so only
  the ruler's frame ticks use the frame rate (rounded to a whole 30 fps).
- **`roundTrip` became `drop(atDriveSeconds:)`.** It returns the location
  to store as well as where it lands, and bypasses the placement cache so a
  drag doesn't fill it with one-off locations.
- **Overlapping banners are flagged.** `overlappingSpans(_:)` finds them.
  The final composer draws overlapping annotations on top of each other
  without any warning, so the annotation lane should show it.
- **A drop costs about 10 ms in a debug build** (2.4 ms in release) on the
  fixture's 38,000 samples, as it scans the whole track. Phase 3 should
  coalesce drops like seeks, computing only the latest pointer position,
  off the main thread.
- **On the fixture journey,** drops made while moving land within 0.05 s
  of where they were made, and none lands later than it was made.

## Phase 2 notes (2026-12-03)

A Timeline section in the journey window (after Sources): the front-footage
player, a transport bar, a ruler, and lanes for annotations and route-map
labels, with a red playhead across them. In `TimelineModel.swift`,
`TimelineSection.swift`, `TimelineLanes.swift`, and
`TimelinePlayerView.swift`.

- **The model lives with the window,** not the section, so switching to
  another section and back keeps the playhead and zoom. Playback pauses on
  leaving.
- **Controls:** click or drag the ruler to scrub; click a lane to move the
  playhead; click an item to select it and jump to its key time; space,
  ←/→, and ⇧←/⇧→ to play and step; sideways scroll to move along the drive;
  pinch, ⌘-scroll, or ⌘−/⌘0/⌘= to zoom.
- **Scrolling and pinching** use an AppKit local event monitor limited to
  the lanes' area, as SwiftUI has no scroll-wheel modifier on macOS.
- **Timecode is always `h:mm:ss:ff`,** as `0:41:20` read as minutes rather
  than seconds and frames.
- **Warnings on annotation bars:** starting before the drive, finishing
  after it, or overlapping another banner. Unplaceable items are listed in
  a tooltip on the lane's name.
- **Segment joins** show as purple markers on the ruler and faint lines
  down the lanes.
- **Checked by in-app snapshots,** as screen capture wasn't available. Those
  can't show the video layer, so the picture itself still needs checking
  in Studio.

## Phase 3 notes (2026-12-03)

Items can now be moved, added, edited, and deleted from the timeline.

- **Dragging an item** moves the video with it: the player seeks to where
  the item would go, so it can be dropped where the sign actually is. The
  original dims, a dashed ghost shows where it will land (red where it
  can't), and the transport bar says when it lands, or why it can't. A drop
  where the car was stopped says it snaps back to where the car arrived.
  Dropping somewhere it can't be placed leaves the item where it was.
- **No snapping to the playhead while dragging,** as first planned: the
  playhead follows the drag, so there's nothing to snap to. Instead,
  **Move to Playhead** (in an item's context menu) puts it exactly at the
  playhead, for frame-accurate placing after stepping with the arrow keys.
- **Landings are worked out off the main actor and coalesced,** as phase 1
  recommended.
- **Adding:** Add Annotation and Add Label buttons, each lane's context
  menu, and double-clicking an empty part of a lane (added after phase 4)
  open the usual sheet with the location at the playhead filled in; a
  double-click moves the playhead there first.
- **Editing and deleting:** double-click an item or press ⏎ to edit it in
  the usual sheet; ⌫ or the context menu to delete it, with the usual
  confirmation.
- **Items are positioned by alignment guides,** not offsets, so their click,
  drag, and tooltip areas are where they're drawn. That made lanes grow to
  enclose items past their edges, which fed back into the measured width
  and looped; the lanes are now measured by a `GeometryReader` and pinned to
  that width.
- **Checked by a scripted drag, drop, and add** against a copy of the
  database, with in-app snapshots. Real mouse drags, double-clicks, context
  menus, and the keyboard shortcuts haven't been tried yet.

## Phase 4 notes (2026-12-03)

Edit > Undo (⌘Z) and Redo (⇧⌘Z) in a journey window step through its
changes to annotations and route-map labels, in `JourneyEditor.swift`.

- **Wider than the timeline:** every add, edit, move, and delete of an
  annotation or label goes through the editor, from the timeline, the
  forms, or the Annotations and Route Map Labels lists. Chapters, camera
  overrides, and segments aren't covered yet.
- **Each change is one item moving between two states,** either of which
  may be "not there", so undo is the same move in reverse.
- **A deleted item comes back under its old id,** so earlier steps that name
  it still find it. The store's inserts take an optional id for this, and
  report a clash as `rowExists` rather than as a duplicate video name.
- **Redo is registered synchronously inside each undo,** as `UndoManager`
  only files it as the redo then; the database work follows in a queue, so
  a quick run of undos reaches the database in order.
- **Checked by a scripted run** against a copy of the database: delete,
  move, and add each undone, redone, and undone again, ending identical to
  the start, with the Edit menu names right.
- **Open question:** in those runs, a write in the first second or so after
  a journey window opened failed with `SQLITE_IOERR_LOCK` (errno `EBADF`);
  five seconds later the same write worked. A busy timeout didn't help, so
  it isn't plain lock contention. The runs were launched from a sandboxed
  shell, which may be involved; worth watching for "disk I/O error" alerts
  in normal use.

## Phase 5 notes (2026-12-04)

- **Jump between items:** ⌥← and ⌥→, and buttons at either end of the
  transport, select the nearest item before or after the playhead on any
  lane and move the playhead to it.
- **Front Footage row:** thumbnails under the ruler, made as they scroll
  into view (`Filmstrip.swift`). They sit on a power-of-two grid of times
  (`TimelineViewport.thumbnailTiles`), so zooming reuses most of them; they
  are taken loosely (nearest keyframe within half a tile) zoomed out, and
  exactly once tiles are under a second. On journey 3 the first screen
  filled in about 1.6 s, and quarter-second tiles at a join in about 3 s.
  Dragging across the row scrubs, like the ruler.
- **Banner preview:** while the playhead is inside an annotation's span,
  the player shows its banner as the final video will, drawn by the real
  renderer (`AnnotationBannerPreview`) and placed by the final video's
  layout. A Banner Preview button in the header turns it off; it's hidden
  while dragging, as the playhead is then at the banner's end, where it has
  closed.
- **No sign preview:** route-map signs appear on the animated route map,
  not over the drive footage, so drawing them over the video would show
  something the final video never does.

## Camera lane notes (2026-12-04)

A Secondary Cameras lane between Annotations and Route Map Labels shows each
camera window as a span from where the drive reaches its start to where it
reaches its end.

- **Shared rules:** `JourneyPlacement.cameraWindowProblem` (tested) now
  holds the checks the camera form made: the camera must exist (in the
  segment where the window opens), the window can't cross a segment join,
  end before it starts, last under `CameraOverride.minimumDuration`, or
  overlap another. The form and the lane share the messages
  (`cameraWindowMessage`).
- **Dragging:** the bar moves the whole window (both stored locations, by
  the same shift); a handle at each end, with the resize pointer, moves
  just that end. Drags now move a list of stored locations, so annotations
  and labels (one location) and windows (one or two) share one path. A
  landing that breaks the rules shows a red ghost and the reason, and is
  refused on drop.
- **Context menu:** Start at Playhead and End at Playhead instead of Move to
  Playhead, for frame-accurate switches.
- **Adding:** Add Camera, the lane's menu, or double-clicking it opens the
  camera form with the start at the playhead and the end 10 s later.
- **Undo:** camera windows go through `JourneyEditor` too, from the
  timeline, the form, and the list ("Move/Resize/Edit/Add/Delete Camera
  Selection").
- **Checked by a scripted run** against a copy of the database on journey
  3: moving the window and its end, each undone back to the original, and a
  drag across a join refused with the reason.

## Chapters lane notes (2026-12-04)

A Chapters lane, last on the timeline, shows each chapter as a point where
the drive reaches its location, titled. It works like the route-map label
lane: drag to move, Move to Playhead, double-click to edit, ⌫ to delete,
and Add Chapter (header, lane menu, or double-click the lane) opens the
chapter form with the playhead's location filled in. Moves go through
`JourneyEditor` ("Move Chapter"), so they're undoable like the form's edits.

Warnings on a chapter:
- it starts after the drive ends (the final video leaves it out);
- it starts at the same moment as another (the final render throws);
- it's under `YouTubeChapterList.minimumLength` (10 s) from a neighbour, so
  YouTube wouldn't show the chapters.

Checked by a scripted drag and undo on journey 5 against a copy of the
database.

## Decisions

1. **Preview shows front footage only.** `drivePreview` builds a single
   video track from each segment's front footage; no `dials.mov` overlay.
2. **The timeline is a section in the journey window** (`JourneySection
   .timeline`), not a separate window.
3. **Snapping when the car is stopped is acceptable.** Items stay stored by
   location only; the drag ghost shows where an item will land. No per-item
   seconds nudge, and no schema change.

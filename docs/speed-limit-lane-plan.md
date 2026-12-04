# Speed-limit lane: implementation plan

Status: phases 1–3 built (2026-12-04, notes below); phase 4, a real dials render, left for David.

Goal: a lane on the Studio timeline for correcting the speed limits in a
journey's telemetry. The limits are filled in automatically, but sometimes a
change is in the wrong place, missing, or spurious. The lane shows where the
limit changes, and lets those change points be moved, added, removed, and
given a different limit. Today this is done by hand in SQL.

## The data today

- **Source:** looked up once, when telemetry is extracted
  (`NextBaseExtractor` with `SpeedLimitLookup`, against the local OSM
  PostGIS `gb` database), then smoothed to remove blips a sample or two
  long.
- **Storage:** `telemetry.speed_limit` (integer mph, nullable) on every
  10 Hz row. Extraction refuses a journey that already has telemetry, so
  stored limits are never recalculated unless the telemetry is deleted and
  extracted again.
- **Units:** limits are mph, but `telemetry.speed` (the car's actual speed)
  is **km/h**; everywhere else, DriveBuilder works in mph. The speedo
  converts with `SpeedoRenderer.mphPerKPH` before comparing speed with the
  limit.
- **Amount:** 9–43 changes per journey (2026-12-04). Missing values are rare;
  journey 6 has one 57-second stretch.
- **Use:** only the speedo (`SpeedoRenderer`, via `DialRenderer.speedLimit`,
  which assumes 60 when missing). It draws the limit marker and **caps the
  needle at the limit** (`indicatedMPH`), so a misplaced change point also
  shows the wrong speed.
- **Render staleness:** the dials' render fingerprint (`RenderInputs`)
  covers the telemetry only by its extent (sample count, start, end), so
  editing limits today doesn't mark dials.mov out of date.

## Decisions (David, 2026-12-04)

1. **Edit the telemetry rows in place,** as the manual SQL edits do. No
   separate table: the rows stay the one source of truth, so manual fixes and
   the lane always agree, and the renderers don't change.
2. **Allowed limits:** 20, 30, 40, 50, 60, 70 mph, and "unknown" (NULL).
   Others aren't legal on public roads.
3. **No Revert to Automatic:** editing in place overwrites the automatic
   values, and every edit can be undone. (Re-running the OSM lookup for a
   journey, behind a confirmation, is a possible later extra.)
4. **Show the car's speed** as a faint trace behind the lane, to help place
   changes where the car visibly slows or speeds up for the sign.

## Design

### Change points are derived, edits are range writes

- **Reading:** a journey's limits are read as runs of equal `speed_limit`,
  in timestamp order. A change point is the first row of each run after the
  first.
- **Writing:** every edit sets one stretch of rows to one limit:
  - **Move** a change point from `t` to `t'`, between its neighbours. Moving
    it earlier sets `[t', t)` to the later run's limit; moving it later sets
    `[t, t')` to the earlier run's.
  - **Delete** a change point at `t`: sets `[t, next)` to the earlier run's
    limit, merging the two runs.
  - **Add** a change at `t` with limit `L`: sets `[t, next)` to `L`.
  - **Set the limit** of the run starting at `t`: sets `[t, next)` to `L`.
- **Every edit touches rows that all had one limit before.** Moves can't
  pass a neighbour, so the undo is always "set the same stretch back to the
  old limit". That fits `JourneyEditor`: add a range-write change alongside
  its item changes, with the same synchronous redo registration and ordered
  database queue. Edit menu names: "Move/Add/Delete Speed Limit Change",
  "Set Speed Limit".
- **Store:** `TelemetryStore.setSpeedLimit(journeyID:from:to:limit:)`, a
  single `UPDATE telemetry SET speed_limit = ? WHERE journey_id = ? AND
  timestamp >= ? AND timestamp < ?`, plus a query for the runs.
- **Resolution:** change points sit on telemetry samples, so they move in
  0.1 s steps rather than video frames. That's the data's own resolution.

### Timing

- Rows are telemetry time; the lane is drive time. Convert with
  `JourneyTimeline`'s telemetry clock per segment. No locations are
  involved, so there's no "passed here twice" ambiguity and no snapping back
  to where the car stopped.
- **Cut-out stretches:** a change that falls between segments still sets the
  limit at the start of the next segment. The bands show the effective
  limit; the lane header notes any change points hidden in cut-out
  stretches.

### Package API

A `SpeedLimitProfile` (name to settle), loaded per journey alongside the
placement and reloaded after edits:
- the runs, with drive-time spans and the telemetry timestamps needed to
  write them;
- a speed trace in drive seconds, **converted from the telemetry's km/h to
  mph** with `SpeedoRenderer.mphPerKPH` (so it lines up with the limit
  bands), decimated to a few thousand points for drawing;
- the snapping and range logic for each edit above, testable against the
  A338 fixture.

`RenderInputs`' dials fingerprint gains the journey's change list (timestamp
and limit of each run), so edits mark dials.mov, and so the final videos,
out of date.

### The lane

- **Speed Limits** lane: each run as a band labelled with its limit ("30",
  "?"), coloured by limit, with the speed trace faintly behind.
- **Change points** as markers on the band boundaries:
  - drag to move, constrained between neighbours, with the video following;
  - right-click: Set Limit (the allowed list), Move to Playhead, Delete;
  - ⌥←/⌥→ jumping includes them.
- **Adding:** double-click the lane, or its context menu, to add a change at
  that point, choosing the limit from the allowed list.
- **Playhead readout:** the transport bar shows the limit at the playhead
  ("Limit 30 mph").
- **Selection after a move:** change points have no stable id (the first row
  of a run changes when it moves), so the lane reselects the moved point by
  its new time after reloading.

## Phases

| Phase | Scope | Done when |
|---|---|---|
| 1. Package | Run query, range write, the profile (runs, trace, edit maths), telemetry↔drive time mapping, dials fingerprint | Tests on the A338 fixture: runs read back, the speed trace is in mph, each edit writes the expected range and its inverse restores it, cut-out stretches, fingerprint changes with limits |
| 2. Read-only lane | Bands, markers, speed trace, playhead readout, jumping | Snapshot of journey 3 matches its 43 changes |
| 3. Editing | Drag, set limit, add, delete, move to playhead, undo/redo | Scripted run against a database copy: each edit and its undo checked in the rows |
| 4. Rendering check | Dials flagged out of date after an edit; quick-preview render shows the corrected limit | Verified on one journey |

## Implementation notes (2026-12-04)

Built on branch `feature/speed-limit-lane`, from `feature/timeline-camera-lanes`.

- **Package:** `SpeedLimitProfile` and `SpeedLimitEdit`
  (`Model/SpeedLimitProfile.swift`), and `TelemetryStore.apply(_:)` and
  `speedLimitChanges(journeyID:)` (`Model/TelemetryStore+SpeedLimits.swift`).
  An edit is applied in one transaction, and only if all its rows still have
  the limit it expects; otherwise it throws `speedLimitsChanged` and changes
  nothing. That's how a stale undo is refused after a hand edit in SQL.
- **Moves clamp:** a move is kept at least one sample from its neighbours,
  and a target off either end of the recording clamps rather than failing.
  The fixture has real blips (a 30 lasting 0.3 s) that show why.
- **Render staleness:** `RenderRecord` gains an optional `speedLimits`
  fingerprint, written for dials.mov. A record without one (any render
  before this) counts as matching, so existing dials didn't all go stale
  at once. A limit edit made through `JourneyLibrary.apply(_:)` (every Studio
  edit, undo, and redo) marks such a record "edited since rendered", so that
  journey's dials.mov shows out of date. **Edits made by hand in SQL to a
  journey rendered before this aren't noticed;** re-render its dials.
- **Lane:** bands, speed trace, and change markers. Drag a marker, or
  right-click it for Set Limit, Move to Playhead, and Delete (no
  confirmation: it's undoable). Right-click the lane to add a change or set
  the stretch's limit at the playhead; double-click it for the add sheet
  (`SpeedLimitChangeForm`).
- **Drags generalised:** a landing now carries the times it lands at plus
  either locations to store or a `SpeedLimitEdit`, so this lane shares the
  others' ghost and status line.
- **Lane layout fix (affects every lane):** items are placed by a small
  `Layout` (`LaneLayout`) instead of a ZStack with alignment guides. The
  ZStack slid every item in a lane along whenever one ran off the leading
  edge.
- **Checked** by unit tests (each edit and its reverse on the A338 fixture,
  stale edits, cut-out stretches, mph trace, render states) and a scripted
  run against a copy of the database on journey 3: drag, set, add, and
  delete, each undone back to the original, and delete redone.
- **Phase 4 not done here:** the dials renderer is unchanged (it already
  reads the rows the lane edits), and a render from Studio would overwrite
  the journey's real dials.mov, so the end-to-end check is a real render
  when David next wants one.


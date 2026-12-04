# Speed-limit lane: implementation plan

Status: agreed, not started (2026-12-04).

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

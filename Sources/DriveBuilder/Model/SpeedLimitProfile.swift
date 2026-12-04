import Foundation

/// A change to a journey's speed limits: setting the stretch of telemetry
/// from `firstRow` up to (not including) `endRow` - nil for to the end - to
/// `to`, where all `rowCount` rows had `from`. Rows are taken in timestamp
/// order. Every edit the speed-limit lane makes is one of these, so undoing
/// it is just `reversed`.
package struct SpeedLimitEdit: Sendable, Equatable {
    package let journeyID: Int64
    package let firstRow: Int64
    package let endRow: Int64?
    package let rowCount: Int
    package let from: Int?
    package let to: Int?

    package var reversed: SpeedLimitEdit {
        SpeedLimitEdit(
            journeyID: journeyID, firstRow: firstRow, endRow: endRow, rowCount: rowCount,
            from: to, to: from)
    }
}

/// A journey's speed limits as its telemetry records them, laid out on the
/// drive: the runs of one limit, the points where it changes, and the car's
/// speed to judge them against. Works out the `SpeedLimitEdit` for each
/// change the speed-limit lane can make.
///
/// The limits live on the telemetry rows, which are on the telemetry's own
/// clock, so changes are placed by telemetry time rather than by location:
/// sync offsets don't move them, and nothing is ambiguous. They fall on
/// samples, 0.1 s apart.
package struct SpeedLimitProfile: Sendable {
    /// The limits that can be set: the UK's for public roads. Nil (no limit
    /// known) can be set too.
    package static let allowedLimits = [20, 30, 40, 50, 60, 70]

    /// A point where the limit changes.
    package struct Change: Identifiable, Sendable, Equatable {
        /// The row the new limit starts at: identifies the change until it
        /// moves.
        package let id: Int64
        /// When it happens on the drive; nil in a stretch cut out between
        /// segments (where it still sets the limit the next one starts at).
        package let driveSeconds: Double?
        package let limit: Int?
        package let previousLimit: Int?
    }

    /// A stretch of the drive with one limit.
    package struct Band: Sendable, Equatable {
        package let start: Double
        package let end: Double
        package let limit: Int?
    }

    /// Why an edit can't be made where asked.
    package enum EditProblem: Error, Equatable, CustomStringConvertible {
        /// The time isn't on the recorded drive.
        case offTheDrive
        /// There's already a change there.
        case alreadyAChange
        /// The limit's already that.
        case noChange

        package var description: String {
            switch self {
            case .offTheDrive: "That\u{2019}s off the recorded drive."
            case .alreadyAChange: "The limit already changes there."
            case .noChange: "The limit\u{2019}s already that."
            }
        }
    }

    private struct Sample: Sendable {
        let row: Int64
        /// Since the first sample.
        let seconds: Double
        let limit: Int?
        let mph: Double
    }

    package let journeyID: Int64
    private let samples: [Sample]
    private let timeline: JourneyTimeline
    /// The index of each run's first sample, in order; the first is 0.
    private let runStarts: [Int]

    /// `records` are the journey's whole telemetry and `segments` its
    /// segments in playback order.
    init(journeyID: Int64, records: [TelemetryRecord], segments: [JourneySegment]) {
        self.journeyID = journeyID
        let origin = records.first?.timestamp ?? Date()
        let samples = records.map { record in
            Sample(
                row: record.id, seconds: record.timestamp.timeIntervalSince(origin),
                limit: record.speedLimit,
                // The telemetry's speed is km/h; everything else is mph.
                mph: record.speed * SpeedoRenderer.mphPerKPH)
        }
        self.samples = samples
        timeline = JourneyTimeline(segments: segments)
        runStarts = samples.indices.filter { $0 == 0 || samples[$0].limit != samples[$0 - 1].limit }
    }

    // MARK: - Reading

    /// Every change after the first sample's limit, in order.
    package var changes: [Change] {
        runStarts.dropFirst().map(change(startingAt:))
    }

    /// How many changes fall in stretches cut out between segments.
    package var hiddenChangeCount: Int {
        changes.count { $0.driveSeconds == nil }
    }

    /// The limit across the drive, from `0` to `duration`, as consecutive
    /// bands; a change cut out between segments shows as the limit the next
    /// segment starts at.
    package func bands(duration: Double) -> [Band] {
        var bands: [Band] = []
        for (index, span) in timeline.spans.enumerated() {
            let offset = span.segment.startOffsets.telemetry
            let isLast = index == timeline.spans.count - 1
            let spanEnd =
                isLast ? duration : timeline.spans[index + 1].driveStart
            guard spanEnd > span.driveStart else { continue }
            var start = max(span.driveStart, 0)
            // The limit in force as the segment starts, then at each change
            // within it.
            var limit = limitAt(telemetrySeconds: offset + (start - span.driveStart))
            for run in runStarts.dropFirst() {
                let drive = samples[run].seconds - offset + span.driveStart
                guard drive > start else { continue }
                guard drive < spanEnd else { break }
                Self.append(Band(start: start, end: drive, limit: limit), to: &bands)
                start = drive
                limit = samples[run].limit
            }
            Self.append(Band(start: start, end: spanEnd, limit: limit), to: &bands)
        }
        return bands
    }

    /// The limit `driveSeconds` into the drive; nil where none's known.
    package func limit(atDriveSeconds driveSeconds: Double) -> Int? {
        timeline.seconds(driveSeconds, on: .telemetry).flatMap(limitAt(telemetrySeconds:))
    }

    /// The car's speed in mph along the drive, at most `maxPoints` of it,
    /// for drawing behind the limits.
    package func speedTrace(maxPoints: Int = 4000) -> [(driveSeconds: Double, mph: Double)] {
        let stride = max(1, samples.count / max(maxPoints, 1))
        return Swift.stride(from: 0, to: samples.count, by: stride).compactMap { index in
            driveTime(atTelemetrySeconds: samples[index].seconds).map {
                ($0, samples[index].mph)
            }
        }
    }

    // MARK: - Editing

    /// Moving `change` to `driveSeconds`, kept between its neighbours (each
    /// run keeps at least one sample): the edit, if it moves at all, and the
    /// drive time it lands at.
    package func moving(_ change: Change, toDriveSeconds driveSeconds: Double)
        -> Result<(edit: SpeedLimitEdit?, landsAt: Double), EditProblem>
    {
        guard let run = runStarts.firstIndex(where: { samples[$0].row == change.id }),
            run > 0, let target = sampleIndex(atDriveSeconds: driveSeconds, clamped: true)
        else { return .failure(.offTheDrive) }
        let current = runStarts[run]
        let lowest = runStarts[run - 1] + 1
        let highest = (run + 1 < runStarts.count ? runStarts[run + 1] : samples.count) - 1
        let landing = min(max(target, lowest), highest)
        guard let landsAt = driveTime(atTelemetrySeconds: samples[landing].seconds) else {
            return .failure(.offTheDrive)
        }
        let edit: SpeedLimitEdit? =
            if landing < current {
                // Earlier: the stretch it crosses takes the new limit.
                self.edit(landing..<current, from: change.previousLimit, to: change.limit)
            } else if landing > current {
                // Later: the stretch it crosses keeps the old limit.
                self.edit(current..<landing, from: change.limit, to: change.previousLimit)
            } else {
                nil
            }
        return .success((edit, landsAt))
    }

    /// Removing `change`: its run takes the limit before it.
    package func deleting(_ change: Change) -> SpeedLimitEdit? {
        guard let run = runStarts.firstIndex(where: { samples[$0].row == change.id }), run > 0
        else { return nil }
        return edit(runStarts[run]..<runEnd(run), from: change.limit, to: change.previousLimit)
    }

    /// Changing the limit to `limit` at `driveSeconds`, until the next
    /// change.
    package func adding(_ limit: Int?, atDriveSeconds driveSeconds: Double)
        -> Result<SpeedLimitEdit, EditProblem>
    {
        guard let index = sampleIndex(atDriveSeconds: driveSeconds) else {
            return .failure(.offTheDrive)
        }
        guard !runStarts.contains(index) else { return .failure(.alreadyAChange) }
        let run = runStarts.lastIndex { $0 <= index } ?? 0
        guard samples[index].limit != limit else { return .failure(.noChange) }
        return .success(edit(index..<runEnd(run), from: samples[index].limit, to: limit))
    }

    /// Setting the whole run in force at `driveSeconds` to `limit`.
    package func setting(_ limit: Int?, forRunAtDriveSeconds driveSeconds: Double)
        -> Result<SpeedLimitEdit, EditProblem>
    {
        guard let index = sampleIndex(atDriveSeconds: driveSeconds) else {
            return .failure(.offTheDrive)
        }
        let run = runStarts.lastIndex { $0 <= index } ?? 0
        guard samples[index].limit != limit else { return .failure(.noChange) }
        return .success(
            edit(runStarts[run]..<runEnd(run), from: samples[index].limit, to: limit))
    }

    /// Setting the run `change` starts to `limit`.
    package func setting(_ limit: Int?, for change: Change) -> SpeedLimitEdit? {
        guard let run = runStarts.firstIndex(where: { samples[$0].row == change.id }),
            change.limit != limit
        else { return nil }
        return edit(runStarts[run]..<runEnd(run), from: change.limit, to: limit)
    }

    // MARK: - Helpers

    private func change(startingAt index: Int) -> Change {
        Change(
            id: samples[index].row,
            driveSeconds: driveTime(atTelemetrySeconds: samples[index].seconds),
            limit: samples[index].limit, previousLimit: samples[index - 1].limit)
    }

    private func runEnd(_ run: Int) -> Int {
        run + 1 < runStarts.count ? runStarts[run + 1] : samples.count
    }

    private func edit(_ indices: Range<Int>, from: Int?, to: Int?) -> SpeedLimitEdit {
        SpeedLimitEdit(
            journeyID: journeyID, firstRow: samples[indices.lowerBound].row,
            endRow: indices.upperBound < samples.count ? samples[indices.upperBound].row : nil,
            rowCount: indices.count, from: from, to: to)
    }

    /// Drive seconds at telemetry `seconds`; nil in a stretch cut out
    /// between segments. Before the first segment and after the last, the
    /// lead-in and run-out map on either side of the drive.
    private func driveTime(atTelemetrySeconds seconds: Double) -> Double? {
        let spans = timeline.spans
        let index = spans.lastIndex { $0.segment.startOffsets.telemetry <= seconds } ?? 0
        let span = spans[index]
        let offset = span.segment.startOffsets.telemetry
        if index < spans.count - 1, let length = span.segment.length,
            seconds >= offset + length
        {
            return nil
        }
        return seconds - offset + span.driveStart
    }

    /// The first sample at or after the telemetry time `driveSeconds` maps
    /// to; nil off the recording, unless `clamped`, when it's the first or
    /// last sample (a drag past the ends stops at them).
    private func sampleIndex(atDriveSeconds driveSeconds: Double, clamped: Bool = false) -> Int? {
        guard let seconds = timeline.seconds(driveSeconds, on: .telemetry),
            let first = samples.first, let last = samples.last,
            clamped || (seconds >= first.seconds - 0.05 && seconds <= last.seconds + 0.05)
        else { return nil }
        let index = samples.partitioningIndex { $0.seconds >= seconds - 0.001 }
        return min(index, samples.count - 1)
    }

    /// The limit of the last sample at or before `seconds`.
    private func limitAt(telemetrySeconds seconds: Double) -> Int? {
        guard !samples.isEmpty else { return nil }
        let index = samples.partitioningIndex { $0.seconds > seconds + 0.001 }
        return samples[max(index - 1, 0)].limit
    }

    /// Adds `band`, merged into the last if it has the same limit.
    private static func append(_ band: Band, to bands: inout [Band]) {
        guard band.end > band.start else { return }
        if let last = bands.last, last.limit == band.limit, abs(last.end - band.start) < 1e-9 {
            bands[bands.count - 1] = Band(start: last.start, end: band.end, limit: band.limit)
        } else {
            bands.append(band)
        }
    }
}

extension Array {
    /// The first index whose element satisfies `predicate`, which must be
    /// false then true along the array; `count` if none does.
    fileprivate func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

extension JourneyLibrary {
    /// A journey's speed limits as its telemetry now records them.
    @concurrent
    package func speedLimitProfile(journeyID: Int64) async throws -> SpeedLimitProfile {
        let store = TelemetryStore(path: databasePath)
        return SpeedLimitProfile(
            journeyID: journeyID, records: try store.records(journeyID: journeyID),
            segments: try store.journeySegments(journeyID: journeyID))
    }

    /// Makes `edit`, or throws `TelemetryStoreError.speedLimitsChanged`
    /// (changing nothing) if its rows have been edited since. Marks the
    /// journey's dials out of date even if they were rendered before
    /// render records noted the limits drawn.
    @concurrent
    package func apply(_ edit: SpeedLimitEdit) async throws {
        let store = TelemetryStore(path: databasePath)
        try store.apply(edit)
        if let journey = try store.journeySummary(journeyID: edit.journeyID) {
            try RenderInputs(store: store, journey: journey).noteSpeedLimitsEdited()
        }
    }
}

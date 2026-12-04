import Foundation
import Testing

@testable import DriveBuilder

/// A journey directory containing a real telemetry.sqlite3, checked into the
/// repo so these tests don't depend on anything outside it.
private let fixtureDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appending(path: "Fixtures/A338 Northbound")

/// A copy of the fixture database in its own temporary directory, for the
/// caller to remove.
private func fixtureStore() throws -> (store: TelemetryStore, directory: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "speed-limit-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let database = directory.appending(path: "telemetry.sqlite3")
    try FileManager.default.copyItem(
        at: fixtureDirectory.appending(path: "telemetry.sqlite3"), to: database)
    return (TelemetryStore(path: database.path(percentEncoded: false)), directory)
}

private func loadProfile(_ store: TelemetryStore) throws -> SpeedLimitProfile {
    SpeedLimitProfile(
        journeyID: 1, records: try store.records(journeyID: 1),
        segments: try store.journeySegments(journeyID: 1))
}

private func limits(_ store: TelemetryStore) throws -> [Int?] {
    try store.records(journeyID: 1).map(\.speedLimit)
}

/// The drive's length: the fixture's one segment runs to the end.
private func duration(_ store: TelemetryStore) throws -> Double {
    let records = try store.records(journeyID: 1)
    return try #require(records.last).timestamp.timeIntervalSince(try #require(records.first).timestamp)
}

// MARK: - Reading

@Test func theFixturesChangesAreWhereItsLimitChanges() throws {
    let (store, directory) = try fixtureStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let records = try store.records(journeyID: 1)
    let profile = try loadProfile(store)

    let expected = records.indices.dropFirst().filter {
        records[$0].speedLimit != records[$0 - 1].speedLimit
    }
    #expect(profile.changes.map(\.id) == expected.map { records[$0].id })
    #expect(profile.changes.allSatisfy { $0.limit != $0.previousLimit })
    #expect(profile.hiddenChangeCount == 0)
    // One segment from the first sample: drive time is telemetry time.
    let first = try #require(expected.first)
    let change = try #require(profile.changes.first)
    let seconds = records[first].timestamp.timeIntervalSince(records[0].timestamp)
    #expect(abs(try #require(change.driveSeconds) - seconds) < 1e-6)
}

@Test func bandsCoverTheDriveAndAgreeWithTheLimitAtEachPoint() throws {
    let (store, directory) = try fixtureStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let profile = try loadProfile(store)
    let duration = try duration(store)
    let bands = profile.bands(duration: duration)

    #expect(bands.first?.start == 0)
    #expect(abs((bands.last?.end ?? 0) - duration) < 1e-6)
    for (a, b) in zip(bands, bands.dropFirst()) {
        #expect(abs(a.end - b.start) < 1e-9)
        #expect(a.limit != b.limit)
    }
    for band in bands {
        #expect(profile.limit(atDriveSeconds: (band.start + band.end) / 2) == band.limit)
    }
    #expect(bands.count == profile.changes.count + 1)
}

@Test func theSpeedTraceIsInMilesPerHour() throws {
    let (store, directory) = try fixtureStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let records = try store.records(journeyID: 1)
    let trace = try loadProfile(store).speedTrace(maxPoints: 2000)

    #expect(trace.count <= 2 * 2000)
    let fastestKPH = try #require(records.map(\.speed).max())
    let fastestTraced = try #require(trace.map(\.mph).max())
    // Telemetry is km/h; the trace (sampled) tops out near the mph figure.
    #expect(fastestTraced <= fastestKPH * 0.6213712 + 1e-9)
    #expect(fastestTraced > fastestKPH * 0.6213712 * 0.9)
    #expect(zip(trace, trace.dropFirst()).allSatisfy { $0.driveSeconds < $1.driveSeconds })
}

/// 100 s of samples: 30 mph to 30 s, 60 to 70 s, then 40, with the drive
/// cut from 20 s to 50 s, so the change to 60 falls in the cut.
private func cutDrive() -> SpeedLimitProfile {
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let records: [TelemetryRecord] = (0..<1000).map { (index: Int) -> TelemetryRecord in
        let limit: Int = index < 300 ? 30 : (index < 700 ? 60 : 40)
        let timestamp = start.addingTimeInterval(Double(index) / 10)
        return TelemetryRecord(
            id: Int64(index + 1), journeyID: 1, timestamp: timestamp, latitude: 51,
            longitude: -1.8, altitude: 0, speed: 50, heading: 0, accelForward: nil,
            accelLateral: nil, speedLimit: limit, file: nil, source: "test", odometer: 0)
    }
    func segment(_ position: Int, telemetry: Double, length: Double?) -> JourneySegment {
        JourneySegment(
            id: Int64(position + 1), journeyID: 1, position: position, frontFile: "front.mov",
            rearFile: "rear.mov", leftFile: "left.mov", rightFile: "right.mov",
            startOffsets: StartOffsets(telemetry: telemetry), length: length)
    }
    return SpeedLimitProfile(
        journeyID: 1, records: records,
        segments: [segment(0, telemetry: 0, length: 20), segment(1, telemetry: 50, length: nil)])
}

@Test func aChangeCutOutBetweenSegmentsStillSetsTheNextSegmentsLimit() {
    let profile = cutDrive()
    #expect(profile.changes.map(\.driveSeconds) == [nil, 40])
    #expect(profile.hiddenChangeCount == 1)
    // The second segment starts 20 s into the drive, at telemetry 50 s.
    #expect(
        profile.bands(duration: 69.9) == [
            .init(start: 0, end: 20, limit: 30),
            .init(start: 20, end: 40, limit: 60),
            .init(start: 40, end: 69.9, limit: 40),
        ])
    #expect(profile.limit(atDriveSeconds: 25) == 60)
}

// MARK: - Editing

/// The index of the first change with at least five seconds before and
/// after it to its neighbours. (The fixture has blips: change 10 is a 30
/// lasting 0.3 s.)
private func roomyChange(in profile: SpeedLimitProfile) throws -> Int {
    let times = profile.changes.map { $0.driveSeconds ?? -1000 }
    return try #require(
        times.indices.dropFirst().dropLast().first {
            times[$0] - times[$0 - 1] >= 5 && times[$0 + 1] - times[$0] >= 5
        })
}

/// Applies `edit` to `store`, checks only the rows it covers changed, then
/// undoes it and checks everything's back.
private func checkRoundTrip(_ edit: SpeedLimitEdit, in store: TelemetryStore) throws {
    let before = try limits(store)
    let rows = try store.records(journeyID: 1).map(\.id)
    try store.apply(edit)
    let after = try limits(store)
    let first = try #require(rows.firstIndex(of: edit.firstRow))
    let end = edit.endRow.flatMap { rows.firstIndex(of: $0) } ?? rows.count
    #expect(end - first == edit.rowCount)
    for index in before.indices {
        if (first..<end).contains(index) {
            #expect(before[index] == edit.from && after[index] == edit.to)
        } else {
            #expect(after[index] == before[index])
        }
    }
    try store.apply(edit.reversed)
    #expect(try limits(store) == before)
}

@Test func movingAChangeEarlierOrLaterRewritesTheStretchItCrosses() throws {
    let (store, directory) = try fixtureStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let profile = try loadProfile(store)
    let change = profile.changes[try roomyChange(in: profile)]
    let at = try #require(change.driveSeconds)

    for shift in [-0.5, 0.5] {
        let (edit, landsAt) = try profile.moving(change, toDriveSeconds: at + shift).get()
        #expect(abs(landsAt - (at + shift)) < 0.051)
        try checkRoundTrip(try #require(edit), in: store)
    }
    // Moving later: the moved change lands where asked.
    let (edit, landsAt) = try profile.moving(change, toDriveSeconds: at + 0.5).get()
    try store.apply(try #require(edit))
    let moved = try #require(try loadProfile(store).changes.first { $0.limit == change.limit && abs(($0.driveSeconds ?? 0) - landsAt) < 1e-6 })
    #expect(moved.previousLimit == change.previousLimit)
}

@Test func aMovedChangeStopsShortOfItsNeighbours() throws {
    let (store, directory) = try fixtureStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let profile = try loadProfile(store)
    let index = try roomyChange(in: profile)
    let change = profile.changes[index]
    let next = try #require(profile.changes[index + 1].driveSeconds)
    let previous = try #require(profile.changes[index - 1].driveSeconds)

    let (_, latest) = try profile.moving(change, toDriveSeconds: next + 100).get()
    #expect(abs(latest - (next - 0.1)) < 0.011)
    let (_, earliest) = try profile.moving(change, toDriveSeconds: previous - 100).get()
    #expect(abs(earliest - (previous + 0.1)) < 0.011)
    // Not moving at all is no edit.
    let (none, _) = try profile.moving(change, toDriveSeconds: try #require(change.driveSeconds)).get()
    #expect(none == nil)
}

@Test func deletingAddingAndSettingLimitsRoundTrip() throws {
    let (store, directory) = try fixtureStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let profile = try loadProfile(store)
    let index = try roomyChange(in: profile)
    let change = profile.changes[index]
    let at = try #require(change.driveSeconds)
    let next = try #require(profile.changes[index + 1].driveSeconds)
    let middle = (at + next) / 2

    try checkRoundTrip(try #require(profile.deleting(change)), in: store)
    let other = try #require(SpeedLimitProfile.allowedLimits.first { $0 != change.limit })
    try checkRoundTrip(try profile.adding(other, atDriveSeconds: middle).get(), in: store)
    try checkRoundTrip(try #require(profile.setting(other, for: change)), in: store)
    try checkRoundTrip(try profile.setting(nil, forRunAtDriveSeconds: middle).get(), in: store)

    #expect(profile.adding(change.limit, atDriveSeconds: middle) == .failure(.noChange))
    #expect(profile.adding(other, atDriveSeconds: at) == .failure(.alreadyAChange))
    #expect(profile.adding(other, atDriveSeconds: -100) == .failure(.offTheDrive))
}

@Test func aStaleEditIsRefusedAndChangesNothing() throws {
    let (store, directory) = try fixtureStore()
    defer { try? FileManager.default.removeItem(at: directory) }
    let edit = try #require(try loadProfile(store).deleting(try loadProfile(store).changes[10]))
    try store.apply(edit)
    let after = try limits(store)
    #expect {
        try store.apply(edit)
    } throws: { error in
        guard case TelemetryStoreError.speedLimitsChanged = error else { return false }
        return true
    }
    #expect(try limits(store) == after)
}

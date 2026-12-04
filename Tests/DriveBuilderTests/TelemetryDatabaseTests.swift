import Foundation
import Testing

@testable import DriveBuilder

/// The checked-in test database, copied into each test's own directory:
/// these tests never touch the real database or Application Support.
private let fixtureDatabase = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appending(path: "Fixtures/A338 Northbound/telemetry.sqlite3")

/// A temporary stand-in for the source tree and Application Support.
private struct Places {
    let root: URL
    var oldPath: String { root.appending(path: "source/telemetry.sqlite3").path(percentEncoded: false) }
    var newPath: String { root.appending(path: "support/telemetry.sqlite3").path(percentEncoded: false) }
    var backups: URL { root.appending(path: "support/Backups") }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "telemetry-database-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appending(path: "source"), withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func backupNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: backups.path(percentEncoded: false))
            .sorted()
    }
}

// MARK: - Moving out of the source tree

@Test func preparingMovesTheSourceTreeCopyAndKeepsTheOriginalAsABackup() throws {
    let places = try Places()
    defer { places.remove() }
    try FileManager.default.copyItem(at: fixtureDatabase, to: URL(filePath: places.oldPath))

    let note = try TelemetryDatabase.prepare(
        path: places.newPath, oldPath: places.oldPath, backups: places.backups)

    #expect(note?.contains(places.newPath) == true)
    #expect(!FileManager.default.fileExists(atPath: places.oldPath))
    #expect(!FileManager.default.fileExists(atPath: places.newPath + ".moving"))
    let backups = try places.backupNames()
    #expect(backups.count == 1)
    #expect(backups.first?.hasPrefix("telemetry-from-source-tree-") == true)

    // The moved database has everything the original had.
    let moved = TelemetryStore(path: places.newPath)
    let original = TelemetryStore(path: fixtureDatabase.path(percentEncoded: false))
    #expect(try moved.records(journeyID: 1).count == original.records(journeyID: 1).count)
    #expect(try moved.allJourneys().map(\.id) == original.allJourneys().map(\.id))
    #expect(try moved.journeySegments(journeyID: 1) == original.journeySegments(journeyID: 1))
}

@Test func preparingLeavesThingsAloneOnceMoved() throws {
    let places = try Places()
    defer { places.remove() }
    try FileManager.default.createDirectory(
        at: URL(filePath: places.newPath).deletingLastPathComponent(),
        withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixtureDatabase, to: URL(filePath: places.newPath))
    // An old copy reappearing in the source tree isn't moved over the
    // database in use.
    try FileManager.default.copyItem(at: fixtureDatabase, to: URL(filePath: places.oldPath))

    #expect(
        try TelemetryDatabase.prepare(
            path: places.newPath, oldPath: places.oldPath, backups: places.backups) == nil)
    #expect(FileManager.default.fileExists(atPath: places.oldPath))
    #expect(!FileManager.default.fileExists(atPath: places.backups.path(percentEncoded: false)))
}

@Test func aFailedMoveLeavesTheOriginalWhereItWas() throws {
    let places = try Places()
    defer { places.remove() }
    let garbage = Data("not a database".utf8)
    try garbage.write(to: URL(filePath: places.oldPath))

    #expect(throws: TelemetryDatabaseError.self) {
        try TelemetryDatabase.prepare(
            path: places.newPath, oldPath: places.oldPath, backups: places.backups)
    }
    #expect(try Data(contentsOf: URL(filePath: places.oldPath)) == garbage)
    #expect(!FileManager.default.fileExists(atPath: places.newPath))
    #expect(!FileManager.default.fileExists(atPath: places.newPath + ".moving"))
}

// MARK: - Rolling snapshots

@Test func snapshotsAreTakenAtMostHourlyAndTheNewestTenKept() throws {
    let places = try Places()
    defer { places.remove() }
    try FileManager.default.copyItem(at: fixtureDatabase, to: URL(filePath: places.oldPath))
    // The source-tree copy, moved aside: never pruned.
    try FileManager.default.createDirectory(at: places.backups, withIntermediateDirectories: true)
    try FileManager.default.copyItem(
        at: fixtureDatabase,
        to: places.backups.appending(path: "telemetry-from-source-tree-2026-12-04-120000.sqlite3"))

    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    for hour in 0..<12 {
        let snapshot = try TelemetryDatabase.backUp(
            places.oldPath, to: places.backups,
            now: start.addingTimeInterval(Double(hour) * 2 * 3600))
        #expect(snapshot != nil)
    }
    let names = try places.backupNames()
    let snapshots = names.filter { $0.hasPrefix(TelemetryDatabase.snapshotPrefix) }
    #expect(snapshots.count == 10)
    #expect(names.contains("telemetry-from-source-tree-2026-12-04-120000.sqlite3"))

    // Within the hour of the last one: nothing new.
    let soon = start.addingTimeInterval(11 * 2 * 3600 + 30 * 60)
    #expect(try TelemetryDatabase.backUp(places.oldPath, to: places.backups, now: soon) == nil)

    // A snapshot is a working copy.
    let newest = try #require(try TelemetryDatabase.snapshots(in: places.backups).last)
    #expect(
        try TelemetryStore(path: newest.path(percentEncoded: false)).records(journeyID: 1).count
            == TelemetryStore(path: places.oldPath).records(journeyID: 1).count)
}

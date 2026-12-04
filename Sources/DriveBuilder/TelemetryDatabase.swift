import Foundation
import SQLite3

/// Where the telemetry database lives, moving it there from the source tree
/// once, and keeping rolling snapshots of it.
///
/// It lives in `~/Library/Application Support/DriveBuilder/`, beside the
/// YouTube credentials, where Time Machine backs it up and git can't touch
/// it. It used to live in the source tree (`Resources/telemetry.sqlite3`),
/// gitignored, where checking out a commit from before it was ignored
/// replaced it with an old copy and checking back out deleted it, and where
/// every build copied it into the build products.
package enum TelemetryDatabase {
    /// `~/Library/Application Support/DriveBuilder`.
    package static var directory: URL {
        let support =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(
                path: "Library/Application Support")
        return support.appending(path: "DriveBuilder")
    }

    /// The database Studio and the CLI use.
    package static var defaultPath: String {
        directory.appending(path: "telemetry.sqlite3").path(percentEncoded: false)
    }

    /// Where `backUp` keeps its snapshots, and where the source-tree copy is
    /// put once moved.
    package static var backupsDirectory: URL {
        directory.appending(path: "Backups")
    }

    /// Where the database used to live. Only read, to move it out - or, if
    /// that fails, used where it is until it can be.
    package static let sourceTreePath = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "Resources/telemetry.sqlite3")
        .path(percentEncoded: false)

    // MARK: - Moving out of the source tree

    /// Makes sure there's a database at `path`: if there isn't, but there's
    /// one at `oldPath` (the source tree), copies it across consistently,
    /// checks the copy (integrity, and every table's row count against the
    /// original), and only then moves the original into `backups`. Returns a
    /// note of what it did, for the front ends to show, or nil if nothing
    /// needed doing.
    ///
    /// Throws if the copy can't be made or doesn't check out, leaving the
    /// original exactly where it was and no copy behind.
    @discardableResult
    package static func prepare(
        path: String = defaultPath, oldPath: String = sourceTreePath,
        backups: URL = backupsDirectory
    ) throws -> String? {
        let files = FileManager.default
        guard !files.fileExists(atPath: path), files.fileExists(atPath: oldPath) else {
            return nil
        }
        let destination = URL(filePath: path)
        try files.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Copied to a temporary name and renamed once checked, so a failed
        // move never leaves a half-made database where one is expected.
        let copy = destination.deletingLastPathComponent()
            .appending(path: destination.lastPathComponent + ".moving")
        try? files.removeItem(at: copy)
        do {
            try snapshot(oldPath, to: copy.path(percentEncoded: false))
            try verify(copy.path(percentEncoded: false), matches: oldPath)
            try files.moveItem(at: copy, to: destination)
        } catch {
            try? files.removeItem(at: copy)
            throw TelemetryDatabaseError(
                message: "Couldn\u{2019}t move the telemetry database from \(oldPath) to "
                    + "\(path), so it\u{2019}s still in use where it was: \(error)")
        }

        try files.createDirectory(at: backups, withIntermediateDirectories: true)
        let kept = backups.appending(
            path: "telemetry-from-source-tree-\(Self.stamp(Date())).sqlite3")
        try files.moveItem(at: URL(filePath: oldPath), to: kept)
        return "Moved the telemetry database to \(path). The old copy from the source tree "
            + "is now \(kept.path(percentEncoded: false)); delete it once you\u{2019}re happy."
    }

    // MARK: - Rolling snapshots

    /// Snapshots the database at `path` into `backups`, unless the newest
    /// snapshot there is under `minimumInterval` old (so relaunching
    /// doesn't churn them), then keeps only the newest `keep`. Safe while
    /// the database is open: `VACUUM INTO` copies a consistent state.
    /// Returns the new snapshot, or nil if none was needed.
    @discardableResult
    package static func backUp(
        _ path: String = defaultPath, to backups: URL = backupsDirectory, keep: Int = 10,
        minimumInterval: TimeInterval = 60 * 60, now: Date = Date()
    ) throws -> URL? {
        let files = FileManager.default
        guard files.fileExists(atPath: path) else { return nil }
        try files.createDirectory(at: backups, withIntermediateDirectories: true)

        // Judged by the time in the newest snapshot's name, the clock it was
        // made by.
        if let newest = try snapshots(in: backups).last,
            let made = date(ofSnapshot: newest),
            now.timeIntervalSince(made) < minimumInterval
        {
            return nil
        }
        let snapshot = backups.appending(path: "\(snapshotPrefix)\(Self.stamp(now)).sqlite3")
        try Self.snapshot(path, to: snapshot.path(percentEncoded: false))
        for old in try snapshots(in: backups).dropLast(keep) {
            try files.removeItem(at: old)
        }
        return snapshot
    }

    static let snapshotPrefix = "telemetry-snapshot-"

    /// The rolling snapshots in `backups`, oldest first (their names sort by
    /// date). The moved source-tree copy isn't one, so is never pruned.
    static func snapshots(in backups: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: backups, includingPropertiesForKeys: nil
        )
        .filter {
            $0.lastPathComponent.hasPrefix(snapshotPrefix) && $0.pathExtension == "sqlite3"
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - SQLite

    /// A consistent copy of the database at `path`, made with `VACUUM INTO`
    /// (which also compacts it).
    private static func snapshot(_ path: String, to destination: String) throws {
        let escaped = destination.replacingOccurrences(of: "'", with: "''")
        try withDatabase(path) { database in
            try run(database, "VACUUM INTO '\(escaped)'")
        }
    }

    /// Throws unless the database at `path` passes SQLite's integrity check
    /// and has the same tables, with the same row counts, as `original`.
    private static func verify(_ path: String, matches original: String) throws {
        let copied = try withDatabase(path) { database in
            guard try strings(database, "PRAGMA integrity_check") == ["ok"] else {
                throw TelemetryDatabaseError(message: "the copy fails SQLite's integrity check")
            }
            return try rowCounts(database)
        }
        let originals = try withDatabase(original) { try rowCounts($0) }
        guard copied == originals else {
            throw TelemetryDatabaseError(
                message: "the copy's tables don't match the original's: \(copied) vs \(originals)")
        }
    }

    private static func rowCounts(_ database: OpaquePointer?) throws -> [String: String] {
        var counts: [String: String] = [:]
        for table in try strings(
            database,
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
        {
            let quoted = table.replacingOccurrences(of: "\"", with: "\"\"")
            counts[table] = try strings(database, "SELECT COUNT(*) FROM \"\(quoted)\"").first
        }
        return counts
    }

    private static func withDatabase<T>(_ path: String, _ body: (OpaquePointer?) throws -> T)
        throws -> T
    {
        var database: OpaquePointer?
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(database)
            throw TelemetryDatabaseError(message: "can\u{2019}t open \(path): \(message)")
        }
        defer { sqlite3_close(database) }
        return try body(database)
    }

    private static func run(_ database: OpaquePointer?, _ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw TelemetryDatabaseError(message: String(cString: sqlite3_errmsg(database)))
        }
    }

    /// The first column of every row `sql` returns, as text.
    private static func strings(_ database: OpaquePointer?, _ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw TelemetryDatabaseError(message: String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            values.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
        }
        return values
    }

    /// "2026-12-04-213600": sorts by date, safe in a file name.
    private static func stamp(_ date: Date) -> String {
        stampFormatter.string(from: date)
    }

    /// When `snapshot` was made, from its name.
    private static func date(ofSnapshot snapshot: URL) -> Date? {
        let name = snapshot.deletingPathExtension().lastPathComponent
        return stampFormatter.date(from: String(name.dropFirst(snapshotPrefix.count)))
    }

    private static var stampFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }
}

package struct TelemetryDatabaseError: Error, CustomStringConvertible {
    package let message: String
    package var description: String { message }
}

import Foundation
import SQLite3

extension TelemetryStore {
    /// Sets the speed limit on the stretch of a journey's telemetry `edit`
    /// covers, provided every row there still has the limit it expects;
    /// otherwise changes nothing and throws `speedLimitsChanged`. All or
    /// nothing, in one transaction.
    func apply(_ edit: SpeedLimitEdit) throws {
        let database = try open(flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(database) }
        try execute(database, "BEGIN IMMEDIATE")
        do {
            // Rows are taken in timestamp order, from the first row's
            // timestamp up to (not including) the end row's.
            var statement: OpaquePointer?
            guard
                sqlite3_prepare_v2(
                    database,
                    """
                    UPDATE telemetry SET speed_limit = ?1
                    WHERE journey_id = ?2
                        AND timestamp >= (SELECT timestamp FROM telemetry WHERE id = ?3)
                        AND (?4 IS NULL
                            OR timestamp < (SELECT timestamp FROM telemetry WHERE id = ?4))
                        AND speed_limit IS ?5
                    """,
                    -1, &statement, nil)
                    == SQLITE_OK
            else {
                throw TelemetryStoreError.queryFailed(message: Self.lastErrorMessage(database))
            }
            defer { sqlite3_finalize(statement) }
            Self.bindLimit(edit.to, to: statement, at: 1)
            sqlite3_bind_int64(statement, 2, edit.journeyID)
            sqlite3_bind_int64(statement, 3, edit.firstRow)
            if let endRow = edit.endRow {
                sqlite3_bind_int64(statement, 4, endRow)
            } else {
                sqlite3_bind_null(statement, 4)
            }
            Self.bindLimit(edit.from, to: statement, at: 5)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw TelemetryStoreError.queryFailed(message: Self.lastErrorMessage(database))
            }
            // Fewer rows than expected had the old limit: something else
            // has edited them since.
            guard sqlite3_changes(database) == Int32(edit.rowCount) else {
                throw TelemetryStoreError.speedLimitsChanged
            }
            try execute(database, "COMMIT")
        } catch {
            try? execute(database, "ROLLBACK")
            throw error
        }
    }

    /// Where a journey's speed limit changes, as "timestamp limit" lines in
    /// order, starting with the first sample's: what the dials' render
    /// fingerprint needs to notice limit edits, without reading every row
    /// into memory.
    func speedLimitChanges(journeyID: Int64) throws -> [String] {
        let database = try open(flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard
            sqlite3_prepare_v2(
                database,
                """
                SELECT timestamp, speed_limit FROM (
                    SELECT timestamp, speed_limit,
                        LAG(speed_limit, 1, -1) OVER (ORDER BY timestamp) AS previous
                    FROM telemetry WHERE journey_id = ?
                )
                WHERE speed_limit IS NOT previous
                ORDER BY timestamp
                """,
                -1, &statement, nil)
                == SQLITE_OK
        else {
            throw TelemetryStoreError.queryFailed(message: Self.lastErrorMessage(database))
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, journeyID)
        var changes: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let limit =
                sqlite3_column_type(statement, 1) == SQLITE_NULL
                ? "none" : "\(sqlite3_column_int64(statement, 1))"
            changes.append("\(Self.string(statement, column: 0) ?? "") \(limit)")
        }
        return changes
    }

    private static func bindLimit(_ limit: Int?, to statement: OpaquePointer?, at index: Int32) {
        if let limit {
            sqlite3_bind_int64(statement, index, Int64(limit))
        } else {
            sqlite3_bind_null(statement, index)
        }
    }
}

import DriveBuilder
import Foundation

/// Makes a journey window's changes to its annotations, route-map labels,
/// camera windows, and chapters - adding, editing, moving, deleting - and
/// registers each with the
/// window's undo manager, so Edit > Undo (⌘Z) and Redo (⇧⌘Z) step back and
/// forth through them.
///
/// Every change is a move of one item between two states, either of which
/// may be "not there", so undoing one is just making the reverse move: an
/// add's undo deletes, a delete's undo puts the item back under its old id
/// (so earlier steps that name it still find it), and an edit's undo writes
/// the old fields back.
@MainActor
final class JourneyEditor {
    var databasePath = ""
    var undoManager: UndoManager?
    /// Re-reads a section after an undo or redo changes it.
    var reload: (JourneySection) async -> Void = { _ in }
    /// Reports an undo or redo that couldn't be made.
    var showFailure: (JourneyFailure) -> Void = { _ in }
    /// Re-reads the journey's speed limits (and what's out of date) after
    /// an undo or redo changes them.
    var reloadSpeedLimits: () async -> Void = {}

    /// Each change waits for the one before it, so a quick run of undos
    /// reaches the database in order.
    private var last: Task<Void, Never>?

    /// One item's contents, everything but its id.
    enum Record: Equatable {
        case annotation(journeyID: Int64, video: String, text: String, endLocation: TrackLocation)
        case routeMapLabel(
            journeyID: Int64, revealLocation: TrackLocation, title: String, subtitle: String,
            location: RouteMapLabel.Location, distance: Double?)
        case cameraOverride(
            journeyID: Int64, camera: CameraOverride.Camera, start: TrackLocation,
            end: TrackLocation, label: String?)
        case chapter(journeyID: Int64, title: String, location: TrackLocation)

        init(_ annotation: Annotation) {
            self = .annotation(
                journeyID: annotation.journeyID, video: annotation.video, text: annotation.text,
                endLocation: annotation.endLocation)
        }

        init(_ label: RouteMapLabel) {
            self = .routeMapLabel(
                journeyID: label.journeyID, revealLocation: label.revealLocation,
                title: label.title, subtitle: label.subtitle, location: label.location,
                distance: label.distance)
        }

        init(_ cameraOverride: CameraOverride) {
            self = .cameraOverride(
                journeyID: cameraOverride.journeyID, camera: cameraOverride.camera,
                start: cameraOverride.startLocation, end: cameraOverride.endLocation,
                label: cameraOverride.label)
        }

        init(_ chapter: Chapter) {
            self = .chapter(
                journeyID: chapter.journeyID, title: chapter.title, location: chapter.location)
        }

        /// The section listing items like this one.
        var section: JourneySection {
            switch self {
            case .annotation: .annotations
            case .routeMapLabel: .routeMapLabels
            case .cameraOverride: .cameraOverrides
            case .chapter: .chapters
            }
        }
    }

    /// One item moving from `before` to `after`; nil is "not there".
    private struct Change {
        let id: Int64
        let before: Record?
        let after: Record?
        /// For the Edit menu: "Move Annotation".
        let name: String

        var reversed: Change { Change(id: id, before: after, after: before, name: name) }
        var section: JourneySection { (after ?? before)?.section ?? .annotations }
    }

    // MARK: - Changes

    /// Adds `record` as a new item, returning its id.
    @discardableResult
    func add(_ record: Record, named name: String) async throws -> Int64 {
        let id = try await enqueue { [databasePath] in
            try await Self.insert(record, id: nil, databasePath: databasePath)
        }
        register(Change(id: id, before: nil, after: record, name: name))
        return id
    }

    /// Rewrites item `id` from `before` to `after`.
    func update(id: Int64, from before: Record, to after: Record, named name: String) async throws
    {
        guard before != after else { return }
        let change = Change(id: id, before: before, after: after, name: name)
        try await enqueue { [databasePath] in
            try await Self.apply(change, databasePath: databasePath)
        }
        register(change)
    }

    /// Deletes item `id`, whose contents are `record`.
    func delete(id: Int64, _ record: Record, named name: String) async throws {
        let change = Change(id: id, before: record, after: nil, name: name)
        try await enqueue { [databasePath] in
            try await Self.apply(change, databasePath: databasePath)
        }
        register(change)
    }

    /// Makes `edit` to the journey's speed limits (see `SpeedLimitEdit`),
    /// undoably: its undo is the same stretch set back.
    func apply(_ edit: SpeedLimitEdit, named name: String) async throws {
        try await enqueue { [databasePath] in
            try await JourneyLibrary(databasePath: databasePath).apply(edit)
        }
        register(edit, named: name)
    }

    // MARK: - Undo and redo

    /// Lets the undo manager take speed-limit `edit` back.
    private func register(_ edit: SpeedLimitEdit, named name: String) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { editor in
            MainActor.assumeIsolated {
                editor.revert(edit, named: name)
            }
        }
        undoManager.setActionName(name)
    }

    /// Makes speed-limit `edit` in reverse, as `revert(_:)` does for items:
    /// the way back registered at once, the database in turn.
    private func revert(_ edit: SpeedLimitEdit, named name: String) {
        let reverse = edit.reversed
        register(reverse, named: name)
        Task {
            do {
                try await enqueue { [databasePath] in
                    try await JourneyLibrary(databasePath: databasePath).apply(reverse)
                }
            } catch {
                showFailure(
                    JourneyFailure(
                        title: "Could not undo \u{201C}\(name)\u{201D}",
                        message: String(describing: error)))
            }
            await reloadSpeedLimits()
        }
    }

    /// Lets the undo manager take `change` back.
    private func register(_ change: Change) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { editor in
            MainActor.assumeIsolated {
                editor.revert(change)
            }
        }
        undoManager.setActionName(change.name)
    }

    /// Makes `change` in reverse, for an undo (or, for a reversed change, a
    /// redo). The way back is registered at once - the undo manager only
    /// files it as the redo if it's registered while undoing - and the
    /// database follows in turn.
    private func revert(_ change: Change) {
        let reverse = change.reversed
        register(reverse)
        Task {
            do {
                try await enqueue { [databasePath] in
                    try await Self.apply(reverse, databasePath: databasePath)
                }
            } catch {
                showFailure(
                    JourneyFailure(
                        title: "Could not undo \u{201C}\(change.name)\u{201D}",
                        message: String(describing: error)))
            }
            await reload(change.section)
        }
    }

    /// Runs `work` once everything queued before it has finished.
    private func enqueue<T: Sendable>(_ work: @escaping @Sendable () async throws -> T)
        async throws -> T
    {
        let previous = last
        let task = Task {
            await previous?.value
            return try await work()
        }
        last = Task { _ = try? await task.value }
        return try await task.value
    }

    // MARK: - The database

    /// Writes the item's state after `change`, from its state before.
    private static func apply(_ change: Change, databasePath: String) async throws {
        let library = JourneyLibrary(databasePath: databasePath)
        switch (change.before, change.after) {
        case (_, nil):
            switch change.before {
            case .annotation: try await library.deleteAnnotation(id: change.id)
            case .routeMapLabel: try await library.deleteRouteMapLabel(id: change.id)
            case .cameraOverride: try await library.deleteCameraOverride(id: change.id)
            case .chapter: try await library.deleteChapter(id: change.id)
            case nil: break
            }
        case (nil, let record?):
            try await insert(record, id: change.id, databasePath: databasePath)
        case (_?, let record?):
            switch record {
            case .annotation(_, let video, let text, let endLocation):
                try await library.updateAnnotation(
                    id: change.id, video: video, text: text, endLocation: endLocation)
            case .routeMapLabel(_, let revealLocation, let title, let subtitle, let location, let distance):
                try await library.updateRouteMapLabel(
                    id: change.id, revealLocation: revealLocation, title: title,
                    subtitle: subtitle, location: location, distance: distance)
            case .cameraOverride(_, let camera, let start, let end, let label):
                try await library.updateCameraOverride(
                    id: change.id, camera: camera, start: start, end: end, label: label)
            case .chapter(_, let title, let location):
                try await library.updateChapter(id: change.id, title: title, location: location)
            }
        }
    }

    /// Inserts `record` - under `id` when putting a deleted item back, or a
    /// new id when nil - and returns its id.
    @discardableResult
    private static func insert(_ record: Record, id: Int64?, databasePath: String) async throws
        -> Int64
    {
        let library = JourneyLibrary(databasePath: databasePath)
        switch record {
        case .annotation(let journeyID, let video, let text, let endLocation):
            if let id {
                try await library.restoreAnnotation(
                    id: id, journeyID: journeyID, video: video, text: text,
                    endLocation: endLocation)
                return id
            }
            return try await library.addAnnotation(
                journeyID: journeyID, video: video, text: text, endLocation: endLocation)
        case .routeMapLabel(
            let journeyID, let revealLocation, let title, let subtitle, let location,
            let distance):
            if let id {
                try await library.restoreRouteMapLabel(
                    id: id, journeyID: journeyID, revealLocation: revealLocation, title: title,
                    subtitle: subtitle, location: location, distance: distance)
                return id
            }
            return try await library.addRouteMapLabel(
                journeyID: journeyID, revealLocation: revealLocation, title: title,
                subtitle: subtitle, location: location, distance: distance)
        case .cameraOverride(let journeyID, let camera, let start, let end, let label):
            if let id {
                try await library.restoreCameraOverride(
                    id: id, journeyID: journeyID, camera: camera, start: start, end: end,
                    label: label)
                return id
            }
            return try await library.addCameraOverride(
                journeyID: journeyID, camera: camera, start: start, end: end, label: label)
        case .chapter(let journeyID, let title, let location):
            if let id {
                try await library.restoreChapter(
                    id: id, journeyID: journeyID, title: title, location: location)
                return id
            }
            return try await library.addChapter(
                journeyID: journeyID, title: title, location: location)
        }
    }
}

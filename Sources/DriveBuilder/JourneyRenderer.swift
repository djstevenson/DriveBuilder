import Foundation

/// How far through a render we are, for a front end to display.
package enum RenderProgress: Sendable {
    /// Setup with no measurable fraction yet: loading telemetry, rasterizing
    /// artwork, rendering map tiles.
    case preparing
    /// Frames written (or export completed), as a 0...1 fraction.
    case fraction(Double)
}

package typealias RenderProgressHandler = @Sendable (RenderProgress) -> Void

/// The stages of `JourneyRenderer.renderProject`, in order.
package enum ProjectStep: Sendable, CaseIterable {
    case intro
    case routeMap
    case dials
    /// Every annotation banner, as one stage.
    case annotations
    case outro
    case final
}

/// Progress of the stage a whole-project render is on: the stage, and
/// its own 0...1 progress (not its slice of the whole, which goes to the
/// render's `RenderProgressHandler`).
package typealias ProjectStepProgressHandler = @Sendable (ProjectStep, RenderProgress) -> Void

/// One journey's row for the Studio sidebar: the journeys table columns
/// plus cheap aggregates over its telemetry.
package struct JourneySummary: Identifiable, Sendable {
    package let id: Int64
    package let title: String
    package let roadType: String
    package let roadNumber: Int
    /// The journey's directory, where its source footage and output live
    /// (its annotations live in the database's `annotations` table).
    package let directory: String
    package let sampleCount: Int
    package let start: Date?
    package let end: Date?
    package let distanceMetres: Double

    package var roadName: String { "\(roadType)\(roadNumber)" }
}

/// Read access to the journeys a front end can list.
package struct JourneyLibrary: Sendable {
    package var databasePath: String

    /// The canonical checked-in database. The Studio GUI reads this rather
    /// than the bundled copy, which is only recreated from it at build time
    /// and so wouldn't show journeys added since.
    package static var defaultDatabasePath: String { TelemetryDatabase.defaultPath }

    package init(databasePath: String) {
        self.databasePath = databasePath
    }

    /// `@concurrent` for the same reason as the `JourneyRenderer` methods:
    /// keep the database read off the caller's (GUI main) actor.
    @concurrent
    package func journeys() async throws -> [JourneySummary] {
        try TelemetryStore(path: databasePath).allJourneys()
    }

    /// A journey's annotation banners, in the order they were added. No
    /// rows just means none have been authored yet, not an error.
    ///
    /// `@concurrent` for the same reason as `journeys()`: keep the database
    /// read off the caller's (GUI main) actor.
    @concurrent
    package func annotations(journeyID: Int64) async throws -> [Annotation] {
        try TelemetryStore(path: databasePath).annotations(journeyID: journeyID)
    }

    /// Adds one annotation banner for `journeyID`. Throws
    /// `TelemetryStoreError.duplicateAnnotation` if `video` already names
    /// an annotation on that journey.
    @concurrent
    @discardableResult
    package func addAnnotation(
        journeyID: Int64, video: String, text: String, endLocation: TrackLocation
    ) async throws -> Int64 {
        try TelemetryStore(path: databasePath).insertAnnotation(
            journeyID: journeyID, video: video, text: text, endLocation: endLocation)
    }

    /// Puts back a deleted annotation under its old id, as undoing the
    /// delete. Throws `TelemetryStoreError.rowExists` if the id's been
    /// taken since.
    @concurrent
    package func restoreAnnotation(
        id: Int64, journeyID: Int64, video: String, text: String, endLocation: TrackLocation
    ) async throws {
        try TelemetryStore(path: databasePath).insertAnnotation(
            journeyID: journeyID, video: video, text: text, endLocation: endLocation, id: id)
    }

    /// Rewrites one annotation's fields. Throws
    /// `TelemetryStoreError.duplicateAnnotation` if the new `video` clashes
    /// with another annotation on the same journey.
    @concurrent
    package func updateAnnotation(
        id: Int64, video: String, text: String, endLocation: TrackLocation
    ) async throws {
        try TelemetryStore(path: databasePath).updateAnnotation(
            id: id, video: video, text: text, endLocation: endLocation)
    }

    /// Removes one annotation. The rendered movie, if any, stays on disk.
    @concurrent
    package func deleteAnnotation(id: Int64) async throws {
        try TelemetryStore(path: databasePath).deleteAnnotation(id: id)
    }

    /// A journey's segments, in playback order (see `JourneySegment`).
    @concurrent
    package func segments(journeyID: Int64) async throws -> [JourneySegment] {
        try TelemetryStore(path: databasePath).journeySegments(journeyID: journeyID)
    }

    /// Adds a segment after the journey's last, its sources guessed to
    /// follow on from it; returns the new segment.
    @concurrent
    package func addSegment(journeyID: Int64) async throws -> JourneySegment {
        try TelemetryStore(path: databasePath).insertSegment(journeyID: journeyID)
    }

    /// Rewrites a segment's files, offsets, and length.
    @concurrent
    package func updateSegment(_ segment: JourneySegment) async throws {
        try TelemetryStore(path: databasePath).updateSegment(segment)
    }

    /// Removes a segment; a journey's only segment can't go.
    @concurrent
    package func deleteSegment(_ segment: JourneySegment) async throws {
        try TelemetryStore(path: databasePath).deleteSegment(segment)
    }

    /// Swaps a segment with its neighbour before (`earlier`) or after it.
    @concurrent
    package func moveSegment(_ segment: JourneySegment, earlier: Bool) async throws {
        try TelemetryStore(path: databasePath).moveSegment(segment, earlier: earlier)
    }

    /// A journey's camera-slot overrides, in the order they were added. No
    /// rows just means the slot shows the rear view throughout.
    @concurrent
    package func cameraOverrides(journeyID: Int64) async throws -> [CameraOverride] {
        try TelemetryStore(path: databasePath).cameraOverrides(journeyID: journeyID)
    }

    /// Adds one camera-slot override for `journeyID`; a nil `label` means
    /// the camera's default.
    @concurrent
    @discardableResult
    package func addCameraOverride(
        journeyID: Int64, camera: CameraOverride.Camera, start: TrackLocation,
        end: TrackLocation, label: String?
    ) async throws -> Int64 {
        try TelemetryStore(path: databasePath).insertCameraOverride(
            journeyID: journeyID, camera: camera, start: start, end: end, label: label)
    }

    /// Puts back a deleted camera-slot override under its old id, as
    /// undoing the delete. Throws `TelemetryStoreError.rowExists` if the id's
    /// been taken since.
    @concurrent
    package func restoreCameraOverride(
        id: Int64, journeyID: Int64, camera: CameraOverride.Camera, start: TrackLocation,
        end: TrackLocation, label: String?
    ) async throws {
        try TelemetryStore(path: databasePath).insertCameraOverride(
            journeyID: journeyID, camera: camera, start: start, end: end, label: label, id: id)
    }

    /// Rewrites one camera-slot override's fields.
    @concurrent
    package func updateCameraOverride(
        id: Int64, camera: CameraOverride.Camera, start: TrackLocation, end: TrackLocation,
        label: String?
    ) async throws {
        try TelemetryStore(path: databasePath).updateCameraOverride(
            id: id, camera: camera, start: start, end: end, label: label)
    }

    /// Removes one camera-slot override.
    @concurrent
    package func deleteCameraOverride(id: Int64) async throws {
        try TelemetryStore(path: databasePath).deleteCameraOverride(id: id)
    }

    /// A journey's route-map labels, in the order they were added. No rows
    /// just means none have been authored yet.
    @concurrent
    package func routeMapLabels(journeyID: Int64) async throws -> [RouteMapLabel] {
        try TelemetryStore(path: databasePath).routeMapLabels(journeyID: journeyID)
    }

    /// Adds one route-map label for `journeyID`. A nil `distance` means
    /// the renderer's default gap.
    @concurrent
    @discardableResult
    package func addRouteMapLabel(
        journeyID: Int64, revealLocation: TrackLocation, title: String, subtitle: String,
        location: RouteMapLabel.Location, distance: Double?
    ) async throws -> Int64 {
        try TelemetryStore(path: databasePath).insertRouteMapLabel(
            journeyID: journeyID, revealLocation: revealLocation, title: title,
            subtitle: subtitle,
            location: location, distance: distance)
    }

    /// Puts back a deleted route-map label under its old id, as undoing the
    /// delete. Throws `TelemetryStoreError.rowExists` if the id's been
    /// taken since.
    @concurrent
    package func restoreRouteMapLabel(
        id: Int64, journeyID: Int64, revealLocation: TrackLocation, title: String,
        subtitle: String, location: RouteMapLabel.Location, distance: Double?
    ) async throws {
        try TelemetryStore(path: databasePath).insertRouteMapLabel(
            journeyID: journeyID, revealLocation: revealLocation, title: title,
            subtitle: subtitle, location: location, distance: distance, id: id)
    }

    /// Rewrites one route-map label's fields.
    @concurrent
    package func updateRouteMapLabel(
        id: Int64, revealLocation: TrackLocation, title: String, subtitle: String,
        location: RouteMapLabel.Location, distance: Double?
    ) async throws {
        try TelemetryStore(path: databasePath).updateRouteMapLabel(
            id: id, revealLocation: revealLocation, title: title, subtitle: subtitle,
            location: location, distance: distance)
    }

    /// Removes one route-map label.
    @concurrent
    package func deleteRouteMapLabel(id: Int64) async throws {
        try TelemetryStore(path: databasePath).deleteRouteMapLabel(id: id)
    }

    /// A journey's chapter markers, in the order they were added. No rows
    /// just means none have been authored yet; the intro and outro always
    /// get markers of their own.
    @concurrent
    package func chapters(journeyID: Int64) async throws -> [Chapter] {
        try TelemetryStore(path: databasePath).chapters(journeyID: journeyID)
    }

    /// Adds one chapter marker for `journeyID`, starting where the drive
    /// passes `location`.
    @concurrent
    @discardableResult
    package func addChapter(
        journeyID: Int64, title: String, location: TrackLocation
    ) async throws -> Int64 {
        try TelemetryStore(path: databasePath).insertChapter(
            journeyID: journeyID, title: title, location: location)
    }

    /// Puts back a deleted chapter marker under its old id, as undoing the
    /// delete. Throws `TelemetryStoreError.rowExists` if the id's been
    /// taken since.
    @concurrent
    package func restoreChapter(
        id: Int64, journeyID: Int64, title: String, location: TrackLocation
    ) async throws {
        try TelemetryStore(path: databasePath).insertChapter(
            journeyID: journeyID, title: title, location: location, id: id)
    }

    /// Rewrites one chapter marker's fields.
    @concurrent
    package func updateChapter(id: Int64, title: String, location: TrackLocation) async throws {
        try TelemetryStore(path: databasePath).updateChapter(
            id: id, title: title, location: location)
    }

    /// Removes one chapter marker.
    @concurrent
    package func deleteChapter(id: Int64) async throws {
        try TelemetryStore(path: databasePath).deleteChapter(id: id)
    }

    /// Adds a journey row with no telemetry yet, returning its id. The
    /// synchronisation offsets keep their 0.0 defaults. Throws
    /// `TelemetryStoreError.duplicateJourney` if `source` already names a
    /// journey.
    @concurrent
    package func addJourney(
        source: String, roadType: String, roadNumber: Int, title: String
    ) async throws -> Int64 {
        try TelemetryStore(path: databasePath).insertJourney(
            source: source, roadType: roadType, roadNumber: roadNumber, title: title)
    }

    /// Extracts a journey's telemetry from the NextBase front-camera clips
    /// beneath its directory (exiftool, speed limits, odometer) and stores
    /// it, returning the number of samples. Only for a journey with no
    /// telemetry yet: throws `TelemetryStoreError.telemetryAlreadyStored`
    /// otherwise. Takes minutes for a long drive.
    @concurrent
    package func extractTelemetry(journeyID: Int64) async throws -> Int {
        let store = TelemetryStore(path: databasePath)
        guard let directory = try store.journeyDirectory(journeyID: journeyID) else {
            throw TelemetryStoreError.journeyNotFound(journeyID: journeyID)
        }
        let samples = try NextBaseExtractor.journeySamples(directory: directory)
        try store.insertTelemetry(journeyID: journeyID, samples: samples)
        return samples.count
    }

    /// Rewrites a journey's descriptive fields, leaving the
    /// synchronisation offsets alone. Throws
    /// `TelemetryStoreError.duplicateJourney` if the new `source` clashes
    /// with another journey.
    @concurrent
    package func updateJourney(
        id: Int64, source: String, roadType: String, roadNumber: Int, title: String
    ) async throws {
        try TelemetryStore(path: databasePath).updateJourney(
            id: id, source: source, roadType: roadType, roadNumber: roadNumber, title: title)
    }

    /// Removes a journey and its telemetry, annotations, route-map labels,
    /// camera overrides, and chapters in one transaction. Rendered output
    /// and source videos on disk stay put.
    @concurrent
    package func deleteJourney(id: Int64) async throws {
        try TelemetryStore(path: databasePath).deleteJourney(id: id)
    }
}

/// Something needed by a render is missing or malformed (e.g. a journey
/// column); the render never started.
package struct RenderSetupError: Error, CustomStringConvertible {
    package let message: String
    package var description: String { message }
}

/// Renders a journey's video components: the one recipe per component,
/// shared by the CLI subcommands and the Studio GUI. Each method returns
/// the URL of the movie it wrote.
package struct JourneyRenderer: Sendable {
    /// Frame size for the telemetry dials (speedo, compass, altitude, g-force).
    package static let defaultDialPixelSize = TelemetryVideoRenderer.defaultDialPixelSize
    /// Frame size for the progress maps: the footprint of a 2x2 dial grid,
    /// two 340px dials plus a 16px gap.
    package static let defaultMapPixelSize = TelemetryVideoRenderer.defaultMapPixelSize
    /// Directory containing maprender.py, map.xml, and the OSM data: the
    /// package's `Maps` folder, found from this file so it works wherever
    /// the repository is cloned (see MapOptions).
    package static let defaultMapDirectory = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "../../Maps")
        .standardized
        .path(percentEncoded: false)

    package var journeyID: Int64
    package var databasePath: String
    package var mapDirectory = Self.defaultMapDirectory
    /// Render only the first N frames, for a quick check.
    package var frameLimit: Int?
    /// Render only the first N seconds of the drive's dials, for a quick
    /// check of the final video's first N seconds; overrides `frameLimit`
    /// for dials.mov, whose frame rate the caller needn't know.
    package var dialsSecondsLimit: Double?
    /// How many chunk movies dials.mov is written as at once, each on its
    /// own hardware encoder (see `DialsMovie`); 1 writes a single file.
    package var dialsWriterCount = DialsMovie.defaultWriterCount

    package init(journeyID: Int64, databasePath: String) {
        self.journeyID = journeyID
        self.databasePath = databasePath
    }

    // MARK: - Components

    // The render methods are `@concurrent`: under ApproachableConcurrency a
    // plain nonisolated async function runs on the *caller's* actor, so the
    // Studio GUI (main-actor by default isolation) would do all the slow
    // setup — telemetry loads, map tile subprocesses — on the main thread
    // and beachball until the first progress callback.

    /// The road-number intro badge: `output/intro.mov`.
    @concurrent
    package func renderIntro(progress: RenderProgressHandler? = nil) async throws -> URL {
        progress?(.preparing)
        let road = try journeyRoad()
        let title = try journeyTitle()
        let outputDirectory = try makeOutputDirectory()

        // Other real roads to cycle through during the spin, so its
        // title animates in step with the spinning number; the real
        // target is excluded so the spin never coincidentally shows it
        // early.
        let targetRoadName = "\(road.type)\(road.number)"
        let spinEntries = try store.allCachedRoads()
            .filter { $0.roadName != targetRoadName }
            .map {
                IntroRenderer.SpinEntry(
                    roadText: $0.roadName, title: "\($0.startName) to \($0.endName)")
            }

        // Rendered as a full 4K frame, so the background image isn't
        // cropped or pillarboxed, with the sign at 80% of its width.
        let size = IntroRenderer.wideScreenSize
        let renderer = IntroRenderer(
            roadType: road.type, roadNumber: road.number, title: title,
            spinEntries: spinEntries, width: size.width, height: size.height,
            signWidth: size.signWidth)
        let url = outputDirectory.appending(path: "intro.mov")
        // Only a preview if the limit actually cut the movie short.
        let preview = frameLimit.map { $0 < renderer.frameCount } ?? false
        return try await write(url, preview: preview) {
            try await renderer.writeMovie(to: url, frameLimit: frameLimit, progress: progress)
        }
    }

    /// The road-number outro badge: `output/outro.mov`.
    @concurrent
    package func renderOutro(progress: RenderProgressHandler? = nil) async throws -> URL {
        progress?(.preparing)
        let road = try journeyRoad()
        let title = try journeyTitle()
        let outputDirectory = try makeOutputDirectory()

        // Rendered nearly full-screen, matching the intro's size so the
        // two clips line up when cross-faded.
        let size = IntroRenderer.wideScreenSize
        let renderer = OutroRenderer(
            roadType: road.type, roadNumber: road.number, title: title,
            width: size.width, height: size.height, signWidth: size.signWidth)
        let url = outputDirectory.appending(path: "outro.mov")
        // Only a preview if the limit actually cut the movie short.
        let preview = frameLimit.map { $0 < renderer.frameCount } ?? false
        return try await write(url, preview: preview) {
            try await renderer.writeMovie(to: url, frameLimit: frameLimit, progress: progress)
        }
    }

    /// The combined telemetry video: `output/dials.mov`.
    @concurrent
    package func renderDials(progress: RenderProgressHandler? = nil) async throws -> URL {
        progress?(.preparing)
        let outputDirectory = try makeOutputDirectory()
        let renderer = try dialsRenderer()
        let url = outputDirectory.appending(path: "dials.mov")
        let limit =
            dialsSecondsLimit.map {
                Int(($0 * Double(ProgressMapZoomedRenderer.framesPerSecond)).rounded(.up))
            } ?? frameLimit
        // Clear out the previous render, single file or chunks, so a failed
        // render can't leave new chunks beside an old dials.mov.
        try DialsMovie.removeOutputs(at: url)
        do {
            return try await write(url, preview: limit != nil) {
                try await renderer.writeMovie(
                    to: url, frameLimit: limit, writers: dialsWriterCount, progress: progress)
            }
        } catch {
            try? DialsMovie.removeOutputs(at: url)
            throw error
        }
    }

    /// The renderer behind dials.mov, also used by the dials benchmark.
    func dialsRenderer() throws -> TelemetryVideoRenderer {
        var tileRenderer = MaprenderTileRenderer(directory: URL(filePath: mapDirectory))
        tileRenderer.scaleFactor =
            Double(Self.defaultMapPixelSize) / ProgressMapRenderer.designPixelSize

        // dials.mov runs on the drive's clock: it starts where the drive
        // starts and cuts straight from each segment to the next, so the
        // final composition lays it under the footage as is. Elapsed time
        // and distance count from its start.
        let drive = try driveFrames(from: try records())
        return TelemetryVideoRenderer(
            records: drive,
            syncedRecords: drive,
            dialPixelSize: Self.defaultDialPixelSize,
            mapPixelSize: Self.defaultMapPixelSize,
            tileRenderer: tileRenderer)
    }

    /// The route overview map: `output/route_map.mov`. The labels popping
    /// in along the track come from the database's `route_map_labels`
    /// table.
    @concurrent
    package func renderRouteMap(progress: RenderProgressHandler? = nil) async throws -> URL {
        progress?(.preparing)
        let outputDirectory = try makeOutputDirectory()

        // Only the drive the final video shows. Each label pops in when the
        // drive passes its reveal location.
        let allRecords = try self.records()
        let records = try driveFrames(from: allRecords)
        let placer = try ItemPlacer(store: store, journeyID: journeyID, records: allRecords)

        var config = RouteMapConfig()
        config.labels = try store.routeMapLabels(journeyID: journeyID).map { label in
            RouteMapConfig.Label(
                offset: try placer.driveSeconds(
                    at: label.revealLocation, for: "Route-map label \"\(label.title)\""),
                title: label.title, subtitle: label.subtitle, location: label.location,
                distance: label.distance)
        }

        var tileRenderer = MaprenderTileRenderer(directory: URL(filePath: mapDirectory))
        tileRenderer.scaleFactor =
            Double(config.width) / RouteMapRenderer.mapXMLDesignWidth

        var nationalTileRenderer = MaprenderTileRenderer(directory: URL(filePath: mapDirectory))
        nationalTileRenderer.stylesheet = "map-national.xml"
        nationalTileRenderer.scaleFactor =
            Double(config.width) / RouteMapRenderer.mapXMLDesignWidth

        let renderer = RouteMapRenderer(
            records: records,
            tileRenderer: tileRenderer,
            config: config)
        let url = outputDirectory.appending(path: "route_map.mov")
        return try await write(url, preview: frameLimit != nil) {
            try await renderer.writeMovie(
                nationalTileRenderer: nationalTileRenderer,
                to: url, frameLimit: frameLimit, progress: progress)
        }
    }

    /// Every scrolling annotation banner in the database's `annotations`
    /// table, in order: `output/<video>.mov` each. No rows is a no-op.
    @concurrent
    package func renderAnnotations(
        progress: RenderProgressHandler? = nil
    ) async throws -> [URL] {
        progress?(.preparing)
        let annotations = try store.annotations(journeyID: journeyID)
        let outputDirectory = try makeOutputDirectory()

        var urls: [URL] = []
        for (index, annotation) in annotations.enumerated() {
            // Scale each banner's own fraction into its slice of the whole.
            var slice: RenderProgressHandler?
            if let progress {
                slice = { update in
                    if case .fraction(let f) = update {
                        progress(.fraction((Double(index) + f) / Double(annotations.count)))
                    }
                }
            }
            urls.append(
                try await render(annotation, to: outputDirectory, progress: slice))
        }
        return urls
    }

    /// One annotation banner, picked out of the `annotations` table by its
    /// output name.
    @concurrent
    package func renderAnnotation(
        video: String, progress: RenderProgressHandler? = nil
    ) async throws -> URL {
        progress?(.preparing)
        let annotations = try store.annotations(journeyID: journeyID)
        guard let annotation = annotations.first(where: { $0.video == video }) else {
            throw RenderSetupError(
                message: "No annotation named \"\(video)\" for journey \(journeyID).")
        }
        return try await render(annotation, to: try makeOutputDirectory(), progress: progress)
    }

    private func render(
        _ annotation: Annotation, to outputDirectory: URL,
        progress: RenderProgressHandler?
    ) async throws -> URL {
        let text = DriveBuilder.Annotations.normalizedText(annotation.text)
        guard !text.isEmpty else {
            throw RenderSetupError(
                message: "Annotation \"\(annotation.video)\" has empty text.")
        }
        let renderer = AnnotationRenderer(text: text)
        let url = outputDirectory.appending(path: "\(annotation.video).mov")
        // Only a preview if the limit actually cut the movie short.
        let preview = frameLimit.map { $0 < renderer.frameCount } ?? false
        return try await write(url, preview: preview) {
            try await renderer.writeMovie(to: url, frameLimit: frameLimit, progress: progress)
        }
    }

    /// The assembled final video: `output/final.mov`, with chapter markers
    /// for the intro and the database's `chapters` table.
    /// Requires intro.mov, route_map.mov, dials.mov, outro.mov, and every
    /// annotation banner to have been rendered already.
    ///
    /// `driveSegmentSeconds` caps the drive segment for a quick sync check,
    /// like the CLI's --length; the intro and outro still play in full.
    @concurrent
    package func renderFinal(
        driveSegmentSeconds: Double? = nil, progress: RenderProgressHandler? = nil
    ) async throws -> URL {
        try await assembleFinal(
            named: "final", driveSpeed: 1, driveSegmentSeconds: driveSegmentSeconds,
            progress: progress)
    }

    /// The fast final video's default drive speed, as a multiple of real time.
    package static let defaultFastDriveSpeed = 5.0

    /// The fast final video's route map speed, as a multiple of real time.
    package static let fastRouteMapSpeed = 2.0

    /// A sped-up version of the final video: `output/final_fast.mov`. The
    /// intro and outro play at real time, the route map at
    /// `fastRouteMapSpeed`, and the drive at `driveSpeed`, silently and
    /// without annotation banners, which would scroll past too fast to
    /// read, but with the same chapter markers at their sped-up times.
    /// Requires intro.mov, route_map.mov, dials.mov, and outro.mov to have
    /// been rendered already.
    ///
    /// `driveSegmentSeconds` caps the drive for a quick check, as for
    /// `renderFinal`; it counts seconds of the drive, before speeding up.
    @concurrent
    package func renderFastFinal(
        driveSpeed: Double = defaultFastDriveSpeed, driveSegmentSeconds: Double? = nil,
        progress: RenderProgressHandler? = nil
    ) async throws -> URL {
        guard driveSpeed > 0 else {
            throw RenderSetupError(message: "The drive speed must be a positive multiple.")
        }
        return try await assembleFinal(
            named: "final_fast", driveSpeed: driveSpeed, routeMapSpeed: Self.fastRouteMapSpeed,
            annotations: false, driveSegmentSeconds: driveSegmentSeconds, progress: progress)
    }

    /// Assembles the rendered clips into `output/<name>.mov`, the route map
    /// and drive sped up by the given multiples, with or without the
    /// annotation banners.
    private func assembleFinal(
        named name: String, driveSpeed: Double, routeMapSpeed: Double = 1,
        annotations: Bool = true, driveSegmentSeconds: Double?,
        progress: RenderProgressHandler?
    ) async throws -> URL {
        progress?(.preparing)
        var composer = try finalComposer(
            driveSpeed: driveSpeed, routeMapSpeed: routeMapSpeed, annotations: annotations,
            driveSegmentSeconds: driveSegmentSeconds)
        if let progress {
            composer.progressHandler = { fraction in progress(.fraction(fraction)) }
        }
        let url = try makeOutputDirectory().appending(path: "\(name).mov")
        return try await write(url, preview: driveSegmentSeconds != nil) {
            try await composer.writeMovie(to: url)
        }
    }

    /// The composer for the final video (or a sped-up version), set up
    /// with the journey's clips, segments, overrides, chapters, and
    /// (optionally) annotations, ready to write.
    func finalComposer(
        driveSpeed: Double = 1, routeMapSpeed: Double = 1, annotations: Bool = true,
        driveSegmentSeconds: Double? = nil
    ) throws -> FinalVideoComposer {
        let journeyDirectory = try journeyDirectory()
        let outputDirectory = try makeOutputDirectory()

        // Each segment's footage, beneath the journey's video directory; a
        // side camera is available only in a segment with its offset, and
        // an override that uses it then needs its video, like front.mov.
        let videoDirectory = URL(filePath: journeyDirectory).appending(path: "video")
        let segments = try store.journeySegments(journeyID: journeyID).map { segment in
            var footage = FinalVideoComposer.SegmentFootage(
                frontURL: videoDirectory.appending(path: segment.frontFile),
                rearURL: videoDirectory.appending(path: segment.rearFile))
            if segment.startOffsets.left != nil {
                footage.leftURL = videoDirectory.appending(path: segment.leftFile)
            }
            if segment.startOffsets.right != nil {
                footage.rightURL = videoDirectory.appending(path: segment.rightFile)
            }
            footage.startOffsets = segment.startOffsets
            footage.length = segment.length
            return footage
        }
        var composer = FinalVideoComposer(
            introURL: outputDirectory.appending(path: "intro.mov"),
            routeMapURL: outputDirectory.appending(path: "route_map.mov"),
            dialsURL: outputDirectory.appending(path: "dials.mov"),
            outroURL: outputDirectory.appending(path: "outro.mov"),
            segments: segments)
        // Overrides and annotations happen where the drive passes their
        // locations, found here as drive seconds.
        let placer = try ItemPlacer(store: store, journeyID: journeyID, records: try records())
        composer.cameraOverrides = try store.cameraOverrides(journeyID: journeyID).map { override in
            let item = "The \(override.camera.rawValue) camera override"
            return FinalVideoComposer.PlacedCameraOverride(
                camera: override.camera,
                start: try placer.driveSeconds(at: override.startLocation, for: "\(item)'s start"),
                end: try placer.driveSeconds(at: override.endLocation, for: "\(item)'s end"),
                label: override.displayLabel)
        }
        // Chapters likewise start where the drive passes their locations;
        // the composer adds the intro marker itself.
        composer.chapters = try store.chapters(journeyID: journeyID).map { chapter in
            FinalVideoComposer.ChapterMark(
                title: chapter.title,
                driveSeconds: try placer.driveSeconds(
                    at: chapter.location, for: "Chapter \"\(chapter.title)\""))
        }
        composer.maxDriveSegmentSeconds = driveSegmentSeconds
        composer.driveSpeed = driveSpeed
        composer.routeMapSpeed = routeMapSpeed
        if annotations {
            composer.annotationClips = try store.annotations(journeyID: journeyID).map {
                annotation in
                FinalVideoComposer.AnnotationClip(
                    name: annotation.video,
                    url: outputDirectory.appending(path: "\(annotation.video).mov"),
                    endSeconds: try placer.driveSeconds(
                        at: annotation.endLocation, for: "Annotation \"\(annotation.video)\""))
            }
        }
        return composer
    }

    /// The whole programme in order — intro, route map, dials, every
    /// annotation, outro — then the final assembly. Each component gets an
    /// equal slice of the progress fraction. Returns the final video's URL.
    @concurrent
    package func renderProject(
        driveSegmentSeconds: Double? = nil, progress: RenderProgressHandler? = nil,
        stepProgress: ProjectStepProgressHandler? = nil
    ) async throws -> URL {
        progress?(.preparing)
        let steps: [(ProjectStep, (RenderProgressHandler?) async throws -> Void)] = [
            (.intro, { _ = try await self.renderIntro(progress: $0) }),
            (.routeMap, { _ = try await self.renderRouteMap(progress: $0) }),
            (.dials, { _ = try await self.renderDials(progress: $0) }),
            (.annotations, { _ = try await self.renderAnnotations(progress: $0) }),
            (.outro, { _ = try await self.renderOutro(progress: $0) }),
        ]
        let count = steps.count + 1
        for (phase, (step, run)) in steps.enumerated() {
            try await run(
                Self.stepHandler(
                    step, phase: phase, of: count, progress: progress, stepProgress: stepProgress))
        }
        return try await renderFinal(
            driveSegmentSeconds: driveSegmentSeconds,
            progress: Self.stepHandler(
                .final, phase: steps.count, of: count, progress: progress,
                stepProgress: stepProgress))
    }

    /// One step's progress handler: feeds the step's own progress to
    /// `stepProgress`, and its slice of the whole to `progress`.
    private static func stepHandler(
        _ step: ProjectStep, phase: Int, of count: Int,
        progress: RenderProgressHandler?, stepProgress: ProjectStepProgressHandler?
    ) -> RenderProgressHandler? {
        let slice = slice(progress, phase: phase, of: count)
        guard let stepProgress else { return slice }
        // Announce the step even before its renderer reports anything.
        stepProgress(step, .preparing)
        return { update in
            slice?(update)
            stepProgress(step, update)
        }
    }

    /// Maps one phase's progress into its 1/count slice of the whole; a
    /// phase's `.preparing` shows as the fraction reached so far rather
    /// than dropping the bar back to indeterminate.
    private static func slice(
        _ progress: RenderProgressHandler?, phase: Int, of count: Int
    ) -> RenderProgressHandler? {
        guard let progress else { return nil }
        return { update in
            switch update {
            case .preparing:
                progress(.fraction(Double(phase) / Double(count)))
            case .fraction(let fraction):
                progress(.fraction((Double(phase) + fraction) / Double(count)))
            }
        }
    }

    // MARK: - Shared paths

    /// Destination for a named clip under the journey's plain `output`
    /// directory. Creates that directory if it doesn't exist yet, and
    /// removes any existing movie of the same name so the render always
    /// starts from a clean slate.
    static func namedOutputURL(named name: String, journeyDirectory: String) throws -> URL {
        let outputDirectory = URL(filePath: journeyDirectory).appending(path: "output")
        try FileManager.default.createDirectory(
            at: outputDirectory, withIntermediateDirectories: true)
        try FileManager.default.excludeFromBackup(outputDirectory)

        let url = outputDirectory.appending(path: "\(name).mov")
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: url)
        }
        return url
    }

    // MARK: - Journey lookups

    private var store: TelemetryStore { TelemetryStore(path: databasePath) }

    private func records() throws -> [TelemetryRecord] {
        try store.records(journeyID: journeyID)
    }

    /// The part of `records` the final video shows: the journey's segments'
    /// stretches of telemetry as one continuous drive, on a 10 Hz grid from
    /// its start (see `TelemetryRecord.driveFrames(from:segments:)`).
    private func driveFrames(from records: [TelemetryRecord]) throws -> [TelemetryRecord] {
        try TelemetryRecord.driveFrames(
            from: records, segments: try store.journeySegments(journeyID: journeyID))
    }

    private func journeyDirectory() throws -> String {
        guard let directory = try store.journeyDirectory(journeyID: journeyID) else {
            throw RenderSetupError(message: "Journey \(journeyID) has no directory recorded.")
        }
        return directory
    }

    private func journeyTitle() throws -> String {
        guard let title = try store.journeyTitle(journeyID: journeyID) else {
            throw RenderSetupError(message: "Journey \(journeyID) has no title recorded.")
        }
        return title
    }

    private func journeyRoad() throws -> (type: String, number: Int) {
        guard let road = try store.journeyRoad(journeyID: journeyID) else {
            throw RenderSetupError(message: "Journey \(journeyID) has no road recorded.")
        }
        return road
    }

    /// The journey's plain `output` directory, created (and excluded from
    /// backup) if needed.
    private func makeOutputDirectory() throws -> URL {
        let outputDirectory = URL(filePath: try journeyDirectory()).appending(path: "output")
        try FileManager.default.createDirectory(
            at: outputDirectory, withIntermediateDirectories: true)
        try FileManager.default.excludeFromBackup(outputDirectory)
        return outputDirectory
    }

    /// Runs one movie write, deleting the partial output if it's cancelled
    /// so a half-written .mov never masquerades as a finished component.
    /// A finished movie is recorded in the output directory's render
    /// records (see `RenderInputs`), with whether it's a quick `preview`.
    private func write(
        _ url: URL, preview: Bool, _ body: () async throws -> Void
    ) async throws -> URL {
        do {
            try await body()
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: url)
            throw CancellationError()
        }
        // Best effort: a movie without a record just can't be checked for
        // changes later, which isn't worth failing the render over.
        if let journey = try? store.journeySummary(journeyID: journeyID) {
            try? RenderInputs(store: store, journey: journey)
                .record(url.lastPathComponent, preview: preview)
        }
        return url
    }
}

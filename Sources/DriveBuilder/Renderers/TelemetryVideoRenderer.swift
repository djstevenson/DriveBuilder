import AppKit
import CoreGraphics
import Foundation
import Synchronization

/// Composites every telemetry dial into a single movie, frame by frame,
/// replacing the ffmpeg overlay pass that used to stitch the individual dial
/// movies together.
///
/// The layout matches that ffmpeg filter graph: a 2x2 grid of dials up top
/// (speedo, g-force / compass, altitude), the zoomed progress map below it,
/// and the overview progress map at the bottom, all over a transparent
/// background. At the default sizes that is a 696x2120 canvas: once
/// composited, the column sits `FinalVideoComposer.defaultEdgeInset` (20 px)
/// in from the top, bottom, and right of the 2160 px frame, matching the
/// rear-view inset's gap at the top-left.
///
/// Everything renders at the zoomed map's 30 fps rate, sharing one clock:
/// telemetry sampled at 10 Hz is expanded to 30 fps by interpolating two
/// subframes between each pair of records (see `TelemetryRecord.subframeSequence`),
/// and every dial draws from that same interpolated sequence rather than
/// holding each telemetry sample for three frames.
struct TelemetryVideoRenderer {
    static let dialName = "Telemetry"

    let records: [TelemetryRecord]

    /// `records` expanded to 30 fps; every dial draws from this sequence so
    /// they all move smoothly rather than just the zoomed map.
    let expandedRecords: [TelemetryRecord]

    /// Edge length of each dial in the 2x2 grid, in pixels.
    let dialPixelSize: Int

    /// Edge length of the two progress maps, in pixels. Also the canvas
    /// width, since the maps span the full width.
    let mapPixelSize: Int

    let speedo: SpeedoRenderer
    let gforce: GForceRenderer
    let compass: CompassRenderer
    let altitude: AltitudeRenderer
    let progressMap: ProgressMapRenderer

    /// Only its tile geometry and car artwork are used here — the composite
    /// computes its own 30 fps frame sequence up front rather than calling
    /// this renderer's own (equivalent) interpolation, so it's constructed
    /// with the un-expanded records.
    var progressMapZoomed: ProgressMapZoomedRenderer

    /// 6 dials + 5 gaps make the column's height (see `height`), so 340 px
    /// dials and 16 px gaps fill 2160 - 2 x 20 = 2120 px exactly.
    static let defaultDialPixelSize = 340
    static let defaultMapPixelSize = 696

    /// `gap` at the default sizes, for layouts elsewhere (the annotation
    /// banners) that line up with the dial column's grid.
    static let defaultGap = defaultMapPixelSize - 2 * defaultDialPixelSize

    /// `syncedRecords` is the stretch of `records` the final video shows
    /// (after the journey's telemetry offset, up to its length): it limits
    /// the overview progress map's route (bounding box and track), and the
    /// altitude dial's elapsed-time and distance rows count from its first
    /// record. `nil` uses the whole of `records`.
    init(
        records: [TelemetryRecord],
        syncedRecords: [TelemetryRecord]? = nil,
        dialPixelSize: Int = defaultDialPixelSize,
        mapPixelSize: Int = defaultMapPixelSize,
        tileRenderer: any MapTileRenderer
    ) {
        self.records = records
        expandedRecords = TelemetryRecord.subframeSequence(
            records, subframesPerRecord: ProgressMapZoomedRenderer.subframesPerRecord)
        self.dialPixelSize = dialPixelSize
        self.mapPixelSize = mapPixelSize
        speedo = SpeedoRenderer(records: expandedRecords, pixelSize: dialPixelSize)
        gforce = GForceRenderer(records: expandedRecords, pixelSize: dialPixelSize)
        compass = CompassRenderer(records: expandedRecords, pixelSize: dialPixelSize)
        var altitude = AltitudeRenderer(records: expandedRecords, pixelSize: dialPixelSize)
        altitude.origin = syncedRecords?.first
        self.altitude = altitude
        // The map's travelled track is looked up by timestamp, so frames
        // before the stretch draw no track and frames after it the whole
        // stretch.
        let progressMapRecords =
            syncedRecords.map {
                TelemetryRecord.subframeSequence(
                    $0, subframesPerRecord: ProgressMapZoomedRenderer.subframesPerRecord)
            } ?? expandedRecords
        progressMap = ProgressMapRenderer(
            records: progressMapRecords, pixelSize: mapPixelSize, tileRenderer: tileRenderer)
        progressMapZoomed = ProgressMapZoomedRenderer(
            records: records, pixelSize: mapPixelSize, tileRenderer: tileRenderer)
    }

    // MARK: - Layout

    /// Space between cells: the maps are sized as two dials plus this gap,
    /// so it falls out of the two edge lengths. 18 px at the default sizes.
    var gap: Int { mapPixelSize - 2 * dialPixelSize }

    /// Distance from one grid cell's origin to the next: a dial plus a gap.
    private var gridStep: Int { dialPixelSize + gap }

    var width: Int { mapPixelSize }

    /// Dial grid, zoomed map, overview map, with a gap between each. 2120
    /// at the default sizes: a native-4K frame height less the 20 px edge
    /// inset above and below.
    var height: Int { 2 * gridStep + 2 * mapPixelSize + gap }

    /// Top-left corners of each cell, in top-left-origin canvas coordinates,
    /// mirroring the ffmpeg overlay positions.
    private var speedoOrigin: CGPoint { CGPoint(x: 0, y: 0) }
    private var gforceOrigin: CGPoint { CGPoint(x: gridStep, y: 0) }
    private var compassOrigin: CGPoint { CGPoint(x: 0, y: gridStep) }
    private var altitudeOrigin: CGPoint { CGPoint(x: gridStep, y: gridStep) }
    private var zoomedMapOrigin: CGPoint { CGPoint(x: 0, y: 2 * gridStep) }
    private var progressMapOrigin: CGPoint {
        CGPoint(x: 0, y: 2 * gridStep + mapPixelSize + gap)
    }

    // MARK: - Artwork

    /// Everything rasterized once and reused for every frame: each dial's
    /// own artwork, the interpolated records being rendered, and the zoomed
    /// map's tile schedule and rendered tiles.
    struct Artwork {
        let speedo: SpeedoRenderer.Artwork
        let gforce: GForceRenderer.Artwork
        let compass: CompassRenderer.Artwork
        let altitude: AltitudeRenderer.Artwork
        let progressMap: ProgressMapRenderer.Artwork

        /// The interpolated 30 fps records actually being rendered — a
        /// prefix of `expandedRecords` once a frame limit is applied.
        let records: [TelemetryRecord]
        let zoomedTileBoxes: [MapBBox]
        let zoomedFrameTile: [Int]
        let zoomedTiles: [CGImage]
        let car: CGImage
    }

    /// Builds the artwork for exactly `frames`, which must be a (possibly
    /// limited) prefix of `expandedRecords`. Map tiles are rendered up front
    /// by the external renderer — only the ones this frame range needs.
    func makeArtwork(frames: [TelemetryRecord]) throws -> Artwork {
        let zoomedFrames = frames.map(ProgressMapZoomedRenderer.frame(for:))
        let (tileBoxes, frameTile) = progressMapZoomed.tileSchedule(for: zoomedFrames)

        // Each tile is a separate Mapnik process taking several seconds, so
        // render them all at once, alongside the overview map. The tile
        // renderer isn't Sendable, but each call only reads its settings
        // and runs its own child process.
        nonisolated(unsafe) let tileRenderer = progressMapZoomed.tileRenderer
        let notRendered = Result<CGImage, any Error>.failure(MapTileError.notRendered)
        let results = Mutex([Result<CGImage, any Error>](
            repeating: notRendered, count: tileBoxes.count))
        let remaining = Atomic(tileBoxes.count)
        nonisolated(unsafe) var progressMapArtwork =
            Result<ProgressMapRenderer.Artwork, any Error>.failure(MapTileError.notRendered)
        nonisolated(unsafe) let progressMap = progressMap
        DispatchQueue.concurrentPerform(iterations: tileBoxes.count + 1) { index in
            // The last iteration is the overview map, which also strokes
            // its cached track layers.
            guard index < tileBoxes.count else {
                progressMapArtwork = Result { try progressMap.makeArtwork() }
                return
            }
            let tile = Result { try tileRenderer.renderMap(tileBoxes[index]) }
            results.withLock { $0[index] = tile }
            let left = remaining.subtract(1, ordering: .relaxed).newValue
            FileHandle.standardError.write(
                Data("  rendered tile \(tileBoxes.count - left)/\(tileBoxes.count)\n".utf8))
        }
        let tiles = try results.withLock { try $0.map { try $0.get() } }

        return Artwork(
            speedo: try speedo.makeArtwork(),
            gforce: try gforce.makeArtwork(),
            compass: try compass.makeArtwork(),
            altitude: try altitude.makeArtwork(),
            progressMap: try progressMapArtwork.get(),
            records: frames,
            zoomedTileBoxes: tileBoxes,
            zoomedFrameTile: frameTile,
            zoomedTiles: tiles,
            car: try progressMapZoomed.carImage())
    }

    // MARK: - Drawing

    /// Draws one composited frame into `context`.
    ///
    /// Called concurrently with a distinct context per thread, so it must
    /// not touch shared mutable state.
    func draw(frameIndex: Int, into context: CGContext, artwork: Artwork) {
        // Contexts are reused across frames; without the clear the previous
        // frame shows through the gaps between cells.
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))

        let record = artwork.records[frameIndex]
        inCell(at: speedoOrigin, size: dialPixelSize, in: context) {
            speedo.draw(record, into: $0, artwork: artwork.speedo)
        }
        inCell(at: gforceOrigin, size: dialPixelSize, in: context) {
            gforce.draw(record, into: $0, artwork: artwork.gforce)
        }
        inCell(at: compassOrigin, size: dialPixelSize, in: context) {
            compass.draw(record, into: $0, artwork: artwork.compass)
        }
        inCell(at: altitudeOrigin, size: dialPixelSize, in: context) {
            altitude.draw(record, into: $0, artwork: artwork.altitude)
        }
        inCell(at: zoomedMapOrigin, size: mapPixelSize, in: context) {
            let tileIndex = artwork.zoomedFrameTile[frameIndex]
            progressMapZoomed.draw(
                ProgressMapZoomedRenderer.frame(for: record),
                tile: artwork.zoomedTiles[tileIndex],
                bbox: artwork.zoomedTileBoxes[tileIndex],
                car: artwork.car,
                into: $0)
        }
        inCell(at: progressMapOrigin, size: mapPixelSize, in: context) {
            progressMap.draw(record, into: $0, artwork: artwork.progressMap)
        }
    }

    /// Runs `body` with the context translated so the cell's bottom-left
    /// corner is the origin, and clipped to the cell.
    ///
    /// The dial renderers all draw relative to the origin of a context they
    /// expect to own, so translation is all the compositing takes. The clip
    /// matters for the zoomed map, whose tile is far larger than its window
    /// and relied on the frame edge to crop it.
    private func inCell(
        at origin: CGPoint, size: Int, in context: CGContext, _ body: (CGContext) -> Void
    ) {
        context.saveGState()
        // Cell origins are top-left of a top-left-origin canvas; the context
        // origin is bottom-left.
        context.translateBy(x: origin.x, y: Double(height) - origin.y - Double(size))
        context.clip(to: CGRect(x: 0, y: 0, width: size, height: size))
        body(context)
        context.restoreGState()
    }

    // MARK: - Movie

    /// Renders the movie at 30 fps: three frames per telemetry record.
    ///
    /// `frameLimit` counts output frames, matching how the zoomed map's own
    /// standalone command interprets it.
    ///
    /// With `writers` above 1, the frames go to that many chunk movies
    /// written at once, each on its own hardware encoder, and `url` becomes
    /// a reference movie playing them in order (see `DialsMovie`).
    func writeMovie(
        to url: URL,
        frameLimit: Int? = nil,
        concurrency: Int = ProcessInfo.processInfo.activeProcessorCount,
        writers: Int = 1,
        progress: RenderProgressHandler? = nil
    ) async throws {
        var frames = expandedRecords
        if let frameLimit, frameLimit < frames.count {
            frames = Array(frames.prefix(frameLimit))
        }
        let frameCount = frames.count
        // No more writers than frames, so no chunk is empty.
        let writers = max(1, min(writers, frameCount))

        print(
            "\(Self.dialName): \(records.count) telemetry records, rendering \(frameCount) "
                + "composited \(width)x\(height) frames at \(ProgressMapZoomedRenderer.framesPerSecond) fps.")

        let artwork = try makeArtwork(frames: frames)
        print(
            String(
                format: "  %d zoomed-map tiles at %.2f m/px, %d-way compositing, %d writer(s)",
                artwork.zoomedTiles.count, progressMapZoomed.metresPerPixel, concurrency,
                writers))

        @Sendable func report(_ done: Int) {
            progress?(.fraction(Double(done) / Double(max(frameCount, 1))))
            guard done % 1000 == 0 || done == frameCount else { return }
            FileHandle.standardError.write(Data("  \(done)/\(frameCount) frames\n".utf8))
        }

        let started = ContinuousClock.now
        let stats: AlphaMovieWriterStats
        if writers == 1 {
            var writer = AlphaMovieWriter(
                url: url, width: width, height: height,
                framesPerSecond: ProgressMapZoomedRenderer.framesPerSecond)
            writer.concurrency = concurrency
            stats = try await writer.write(
                frameCount: frameCount,
                progress: report,
                drawFrame: { index, context in
                    draw(frameIndex: index, into: context, artwork: artwork)
                })
        } else {
            let chunks = DialsMovie.chunkURLs(beside: url, count: writers)
            try FileManager.default.createDirectory(
                at: DialsMovie.chunkDirectory(beside: url), withIntermediateDirectories: true)
            var writer = ChunkedAlphaMovieWriter(
                urls: chunks, width: width, height: height,
                framesPerSecond: ProgressMapZoomedRenderer.framesPerSecond)
            writer.concurrency = concurrency
            (stats, _) = try await writer.write(
                frameCount: frameCount,
                progress: report,
                drawFrame: { index, context in
                    draw(frameIndex: index, into: context, artwork: artwork)
                })
            // Last, so a dials.mov on disk means every chunk is complete.
            try await DialsMovie.writeReference(to: url, chunks: chunks)
        }

        let elapsed = started.duration(to: .now)
        let seconds = elapsed / .seconds(1)
        print(
            String(
                format: "  wrote %.1fs of %dx%d ProRes 4444 in %.1fs (%.3f ms/frame) to %@",
                Double(frameCount) / Double(ProgressMapZoomedRenderer.framesPerSecond),
                width, height, seconds, seconds * 1000 / Double(max(frameCount, 1)),
                url.path(percentEncoded: false)))
        // Which side limited the render: see `AlphaMovieWriterStats`.
        print(
            String(
                format: "  waits (summed over writers): encoder %.1fs, drawing %.1fs; drawing used %.1f cores; "
                    + "finish %.1fs",
                stats.encoderWait.seconds, stats.drawWait.seconds,
                stats.drawTime.seconds / max(seconds, .leastNonzeroMagnitude),
                stats.finishTime.seconds))
        if stats.windowSeconds.count >= 3 {
            let rates = stats.windowSeconds.map {
                String(format: "%.0f", Double(stats.windowSize) / $0)
            }
            print("  fps per \(stats.windowSize) frames: \(rates.joined(separator: " "))")
        }
    }
}

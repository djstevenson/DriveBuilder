import AVFoundation
import CoreGraphics
import Foundation
import Testing

@testable import DriveBuilder

/// A journey directory containing a real telemetry.sqlite3, checked into the
/// repo so these tests don't depend on anything outside it.
private let fixtureDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appending(path: "Fixtures/A338 Northbound")

private let metresPerDegree = 6_371_000.0 * .pi / 180
private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

/// A location `north` metres up the synthetic tracks' meridian.
private func location(north: Double) -> TrackLocation {
    TrackLocation(latitude: 51 + north / metresPerDegree, longitude: -1.8)
}

/// A 10 Hz track through each of `norths` (metres up the meridian), with
/// the odometer accumulated along it.
private func track(_ norths: [Double]) -> [TelemetryRecord] {
    var odometer = 0.0
    return norths.enumerated().map { index, north in
        if index > 0 { odometer += abs(north - norths[index - 1]) }
        let here = location(north: north)
        return TelemetryRecord(
            id: Int64(index), journeyID: 1,
            timestamp: start.addingTimeInterval(Double(index) * TelemetryRecord.sampleInterval),
            latitude: here.latitude, longitude: here.longitude, altitude: 0, speed: 0,
            heading: 0, accelForward: nil, accelLateral: nil, speedLimit: nil, file: nil,
            source: "test", odometer: odometer)
    }
}

/// 100 s due north at 70 mph (about 3.13 m per 10 Hz sample).
private let northbound = track((0..<1000).map { Double($0) * 3.13 })

private func segment(
    _ position: Int, telemetry offset: Double = 0, length: Double? = nil
) -> JourneySegment {
    JourneySegment(
        id: Int64(position + 1), journeyID: 1, position: position, frontFile: "front.mov",
        rearFile: "rear.mov", leftFile: "left.mov", rightFile: "right.mov",
        startOffsets: StartOffsets(telemetry: offset), length: length)
}

private func placement(
    _ records: [TelemetryRecord], segments: [JourneySegment] = [segment(0)]
) throws -> JourneyPlacement {
    JourneyPlacement(track: try DriveTrack(records: records, segments: segments))
}

// MARK: - The drive's extent

@Test func driveRunsForItsSegmentsLengths() throws {
    let placement = try placement(
        northbound, segments: [segment(0, telemetry: 5, length: 20), segment(1, telemetry: 50, length: 30)])
    #expect(placement.segmentStarts == [0, 20])
    #expect(placement.driveDuration == 50)
}

@Test func aLengthlessLastSegmentRunsToTheEndOfTheRecording() throws {
    // The recording ends 99.9 s in; the second segment starts 50 s into it,
    // and 20 s into the drive.
    let placement = try placement(
        northbound, segments: [segment(0, length: 20), segment(1, telemetry: 50)])
    #expect(placement.segmentStarts == [0, 20])
    #expect(abs(placement.driveDuration - 69.9) < 1e-6)

}

@Test func aSingleLengthlessSegmentRunsFromItsOffsetToTheEnd() throws {
    let placement = try placement(northbound, segments: [segment(0, telemetry: 3)])
    #expect(abs(placement.driveDuration - 96.9) < 1e-6)
}

// MARK: - Dropping items

@Test func aDropWhileMovingLandsWhereItWasDropped() throws {
    let placement = try placement(northbound)
    for seconds in [0.0, 12.34, 47, 99.9] {
        let drop = try #require(placement.drop(atDriveSeconds: seconds)).get()
        #expect(abs(drop.placement.driveSeconds - seconds) < 1e-6)
        #expect(drop.placement.distanceMetres < 0.01)
        #expect(drop.location == placement.location(atDriveSeconds: seconds))
    }
}

@Test func aDropWhileStoppedSnapsBackToArriving() throws {
    // Up to sample 100, ten seconds stopped there, then on again.
    let approach = (0..<100).map { Double($0) * 3.13 }
    let queue = Array(repeating: 100 * 3.13, count: 100)
    let onwards = (100..<300).map { Double($0) * 3.13 }
    let placement = try placement(track(approach + queue + onwards))

    let drop = try #require(placement.drop(atDriveSeconds: 15)).get()
    // Arriving at the queue: sample 99's segment ends there, at 9.9 s.
    #expect(drop.placement.driveSeconds <= 10.01)
    #expect(drop.placement.driveSeconds >= 9.89)
}

@Test func aDropWhereTheDriveDoublesBackIsAmbiguous() throws {
    // 300 samples north, then straight back: every point is passed twice,
    // far enough apart by odometer to be separate passes.
    let out = (0..<300).map { Double($0) * 3.13 }
    let placement = try placement(track(out + out.reversed()))
    let result = try #require(placement.drop(atDriveSeconds: 10))
    guard case .failure(.ambiguous(let seconds)) = result else {
        Issue.record("expected an ambiguous drop, got \(result)")
        return
    }
    #expect(seconds.count == 2)
}

@Test func aDropOutsideTheRecordingHasNoLocation() throws {
    let placement = try placement(northbound, segments: [segment(0, telemetry: 3)])
    #expect(placement.drop(atDriveSeconds: -3.5) == nil)
    #expect(placement.drop(atDriveSeconds: 97) == nil)
    // The lead-in before the drive is still recorded.
    #expect(placement.drop(atDriveSeconds: -2) != nil)
}

@Test func dropsOnTheFixtureJourneyLandWhereDroppedWhileMoving() throws {
    let store = TelemetryStore(path: fixtureDirectory.appending(path: "telemetry.sqlite3").path)
    let records = try store.records(journeyID: 1)
    let placement = JourneyPlacement(
        track: try DriveTrack(records: records, segments: try store.journeySegments(journeyID: 1)))

    var landed = 0
    var ambiguous = 0
    for index in stride(from: 50, to: records.count - 50, by: records.count / 60) {
        let seconds = records[index].timestamp.timeIntervalSince(records[0].timestamp)
        switch placement.drop(atDriveSeconds: seconds) {
        case .success(let drop):
            landed += 1
            // A drop never lands later than it was made; moving, it lands
            // where it was made.
            #expect(drop.placement.driveSeconds <= seconds + 1e-6)
            if records[index].speed > 20 {
                #expect(abs(drop.placement.driveSeconds - seconds) < 0.05)
            }
        case .failure(.ambiguous):
            ambiguous += 1
        case let other:
            Issue.record("drop at \(seconds) s: \(String(describing: other))")
        }
    }
    #expect(landed > 50)
    #expect(ambiguous < 10)
}

// MARK: - Camera windows

/// Two segments of the northbound track: 20 s from the start, with a left
/// camera, then from 50 s in, without one.
private func twoSegmentsWithLeftCameraFirst() throws -> JourneyPlacement {
    var first = segment(0, length: 20)
    first.startOffsets.left = 5
    return try placement(northbound, segments: [first, segment(1, telemetry: 50)])
}

@Test func cameraWindowsMustFitTheirSegmentAndCamera() throws {
    let twoSegments = try twoSegmentsWithLeftCameraFirst()
    func problem(_ camera: CameraOverride.Camera, _ start: Double, _ end: Double)
        -> JourneyPlacement.CameraWindowProblem?
    {
        twoSegments.cameraWindowProblem(camera: camera, from: start, to: end, others: [])
    }
    #expect(problem(.rear, 2, 10) == nil)
    #expect(problem(.left, 2, 10) == nil)
    // Ending exactly at the join belongs to the first segment.
    #expect(problem(.rear, 12, 20) == nil)
    #expect(problem(.rear, 15, 25) == .crossesJoin(segment: 0))
    #expect(problem(.left, 22, 30) == .segmentLacksCamera(segment: 1))
    #expect(problem(.rear, 10, 5) == .endsBeforeStart)
    #expect(problem(.rear, 2, 2 + CameraOverride.minimumDuration - 0.1) == .tooShort)

    let single = try placement(northbound)
    #expect(
        single.cameraWindowProblem(camera: .right, from: 2, to: 10, others: [])
            == .noSuchCamera)
}

@Test func cameraWindowsMayTouchButNotOverlap() throws {
    let placement = try twoSegmentsWithLeftCameraFirst()
    let others = [0.0...3, 9.0...15]
    #expect(
        placement.cameraWindowProblem(camera: .rear, from: 3, to: 9, others: others) == nil)
    #expect(
        placement.cameraWindowProblem(camera: .rear, from: 3, to: 9.5, others: others)
            == .overlaps(index: 1))
}

// MARK: - Annotation spans

@Test func anAnnotationsSpanEndsAtItsPlacementAndRunsForItsBanner() throws {
    let placement = try placement(northbound)
    let placed = try placement.place(location(north: 600 * 3.13)).get()
    let span = try #require(placement.annotationSpan(text: "Into Fordingbridge", finishingAt: placed))
    #expect(span.upperBound == placed.driveSeconds)
    #expect(
        abs(span.upperBound - span.lowerBound
            - AnnotationRenderer(text: "Into Fordingbridge").durationSeconds) < 1e-9)
    // Line breaks become spaces, as in the rendered banner.
    #expect(placement.annotationSpan(text: " Into\nFordingbridge ", finishingAt: placed) == span)
    #expect(placement.annotationSpan(text: " \n ", finishingAt: placed) == nil)
}

@Test func anAnnotationFinishingTooEarlyStartsBeforeTheDrive() throws {
    let placement = try placement(northbound)
    let placed = try placement.place(location(north: 10 * 3.13)).get()
    let span = try #require(placement.annotationSpan(text: "Too early", finishingAt: placed))
    #expect(span.lowerBound < 0)
    #expect(placement.annotationTimingProblem(name: nil, text: "Too early", finishingAt: placed) != nil)
}

@Test func overlappingSpansAreFlaggedButTouchingOnesAreNot() {
    #expect(overlappingSpans([(1, 0.0...10), (2, 10.0...20), (3, 25.0...30)]).isEmpty)
    #expect(overlappingSpans([(1, 0.0...10), (2, 5.0...20), (3, 25.0...30)]) == [1, 2])
    // A long span overlaps later ones that miss the span just before them.
    #expect(overlappingSpans([(1, 0.0...100), (2, 10.0...20), (3, 30.0...40)]) == [1, 2, 3])
    #expect(overlappingSpans([(3, 25.0...30), (2, 28.0...29)]) == [2, 3])
    #expect(overlappingSpans([(String, ClosedRange<Double>)]()).isEmpty)
}

// MARK: - TimelineViewport

/// A 62-minute drive across a 1000-point view.
private func viewport() -> TimelineViewport {
    TimelineViewport(duration: 3740, width: 1000, framesPerSecond: 29.997)
}

@Test func aViewportStartsShowingTheWholeDrive() {
    let viewport = viewport()
    #expect(viewport.isZoomedToFit)
    #expect(viewport.start == 0)
    #expect(abs(viewport.end - 3740) < 1e-9)
    #expect(abs(viewport.x(atSeconds: 1870) - 500) < 1e-9)
    #expect(abs(viewport.seconds(atX: 250) - 935) < 1e-9)
}

@Test func zoomingKeepsTheAnchorStillWithinTheLimits() {
    var viewport = viewport()
    viewport.zoom(by: 8, anchorX: 400)
    #expect(abs(viewport.seconds(atX: 400) - 1496) < 1e-6)
    let anchored = viewport.seconds(atX: 700)
    viewport.zoom(by: 3, anchorX: 700)
    #expect(abs(viewport.seconds(atX: 700) - anchored) < 1e-6)

    viewport.zoom(by: 1e9, anchorX: 500)
    #expect(viewport.pointsPerSecond == 29.997 * TimelineViewport.maximumPointsPerFrame)
    viewport.zoom(by: 1e-9, anchorX: 500)
    #expect(viewport.isZoomedToFit)
    #expect(viewport.start == 0)
}

@Test func zoomingAtAnEdgeStopsAtTheDrivesEnds() {
    var viewport = viewport()
    // The anchor's time can't stay put if that would scroll past the start.
    viewport.zoom(by: 10, anchorX: 0)
    #expect(viewport.start == 0)
    viewport.zoom(by: 10, anchorX: 1000)
    #expect(viewport.end <= 3740 + 1e-9)
}

@Test func scrollingStopsAtTheDrivesEnds() {
    var viewport = viewport()
    viewport.zoom(by: 10, anchorX: 0)
    viewport.scroll(by: -50)
    #expect(viewport.start == 0)
    viewport.scroll(by: 1e7)
    #expect(abs(viewport.end - 3740) < 1e-6)
    viewport.scroll(by: -100)
    #expect(abs(viewport.end - (3740 - 100 / viewport.pointsPerSecond)) < 1e-6)
}

@Test func revealingPagesTheViewOnlyWhenNeeded() {
    var viewport = viewport()
    viewport.zoom(by: 20, anchorX: 0)
    let before = viewport
    viewport.reveal(viewport.seconds(atX: 500), margin: 40)
    #expect(viewport == before)

    viewport.reveal(viewport.seconds(atX: 1200), margin: 40)
    #expect(abs(viewport.x(atSeconds: before.seconds(atX: 1200)) - 960) < 1e-6)
    // Later than the view: it pages forward to the trailing margin.
    viewport.reveal(1000, margin: 40)
    #expect(abs(viewport.x(atSeconds: 1000) - 960) < 1e-6)
    // Earlier: back to the leading margin.
    viewport.reveal(500, margin: 40)
    #expect(abs(viewport.x(atSeconds: 500) - 40) < 1e-6)

    viewport.centre(on: 2000)
    #expect(abs(viewport.x(atSeconds: 2000) - 500) < 1e-6)
}

@Test func resizingKeepsAFittedViewFittedAndAZoomedOneZoomed() {
    var fitted = viewport()
    fitted.resize(width: 1500)
    #expect(fitted.isZoomedToFit)
    #expect(abs(fitted.end - 3740) < 1e-9)

    var zoomed = viewport()
    zoomed.zoom(by: 10, anchorX: 500)
    let (pointsPerSecond, start) = (zoomed.pointsPerSecond, zoomed.start)
    zoomed.resize(width: 1200)
    #expect(zoomed.pointsPerSecond == pointsPerSecond)
    #expect(zoomed.start == start)
}

@Test func rulerTicksAreEvenlySpacedAndReadable() {
    var viewport = viewport()
    for factor in [1.0, 4, 30, 200, 1e9] {
        viewport.zoom(by: factor, anchorX: 300)
        let (major, minor) = viewport.tickSpacing
        #expect(major * viewport.pointsPerSecond >= TimelineViewport.minimumMajorTickPoints)
        #expect(minor == major || minor * viewport.pointsPerSecond >= TimelineViewport.minimumMinorTickPoints)

        let ticks = viewport.ticks
        #expect(!ticks.isEmpty)
        #expect(ticks.allSatisfy { $0.seconds >= viewport.start - 1e-9 && $0.seconds <= viewport.end + 1e-9 })
        for (a, b) in zip(ticks, ticks.dropFirst()) {
            #expect(abs(b.seconds - a.seconds - minor) < 1e-6)
        }
        for tick in ticks where tick.isMajor {
            let ratio = tick.seconds / major
            #expect(abs(ratio - ratio.rounded()) < 1e-6)
        }
    }
}

@Test func zoomedRightInTheRulerMarksFramesAndSeconds() {
    var viewport = viewport()
    viewport.zoom(by: 1e9, anchorX: 0)
    let (major, minor) = viewport.tickSpacing
    #expect(major == 1)
    #expect(abs(minor - 1.0 / 30) < 1e-12)
    #expect(viewport.ticks.filter(\.isMajor).count >= 2)
}

@Test func thumbnailTilesCoverTheViewOnAPowerOfTwoGrid() throws {
    var viewport = viewport()
    for factor in [1.0, 7, 60, 1e9] {
        viewport.zoom(by: factor, anchorX: 400)
        let (spacing, times) = viewport.thumbnailTiles(tileWidth: 80)
        // Wide enough, but no more than twice as wide as asked.
        #expect(spacing * viewport.pointsPerSecond >= 80 - 1e-9 || spacing >= 1 / 29.997)
        #expect(spacing * viewport.pointsPerSecond < 160 + 1e-9 || spacing <= 1 / 29.997 * 2)
        #expect(abs(log2(spacing) - log2(spacing).rounded()) < 1e-9)
        // From the tile covering the leading edge to the one covering the
        // trailing edge, a spacing apart, all within the drive.
        let first = try #require(times.first)
        let last = try #require(times.last)
        #expect(first <= viewport.start && first + spacing > viewport.start)
        #expect(last + spacing >= min(viewport.end, 3740) - 1e-9)
        #expect(times.allSatisfy { $0 >= 0 && $0 < 3740 })
        for (a, b) in zip(times, times.dropFirst()) {
            #expect(abs(b - a - spacing) < 1e-9)
        }
    }
}

@Test func zoomingInKeepsEveryOtherThumbnail() {
    var viewport = viewport()
    viewport.zoom(by: 8, anchorX: 0)
    let (spacing, times) = viewport.thumbnailTiles(tileWidth: 80)
    viewport.zoom(by: 2, anchorX: 0)
    let (finer, finerTimes) = viewport.thumbnailTiles(tileWidth: 80)
    #expect(finer == spacing / 2)
    // Every tile at the finer zoom that starts on the coarser grid is one
    // already made.
    let reused = finerTimes.filter { Set(times).contains($0) }
    #expect(reused.count >= finerTimes.count / 2)
}

@Test func snappingPullsToANearbyTargetOnScreen() {
    var viewport = viewport()
    viewport.zoom(by: 100, anchorX: 0)
    // 100x the fitted zoom is about 26.7 points per second.
    let pps = viewport.pointsPerSecond
    #expect(viewport.snap(10, to: [10 + 5 / pps, 50]) == 10 + 5 / pps)
    #expect(viewport.snap(10, to: [10 + 7 / pps]) == 10)
    #expect(viewport.snap(10, to: []) == 10)
}

// MARK: - DrivePreview

/// Writes a `frames`-frame, 30 fps movie whose frame N has `channel` set to
/// 2N/255, so a frame read back says which it was.
private func writeNumberedClip(_ url: URL, frames: Int, channel: Int) async throws {
    let writer = AlphaMovieWriter(url: url, width: 64, height: 36, framesPerSecond: 30)
    try await writer.write(frameCount: frames) { index, context in
        var components = [0.0, 0.0, 0.0]
        components[channel] = Double(2 * index) / 255
        context.setFillColor(
            CGColor(srgbRed: components[0], green: components[1], blue: components[2], alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
    }
}

/// The 0...255 RGB at the middle of the frame `seconds` into `asset`.
private func rgb(of asset: sending AVAsset, at seconds: Double) async throws -> [Int] {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    let image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
        .image
    let context = try LayerCompositor.bitmapContext(width: 1, height: 1)
    context.draw(
        image, in: CGRect(x: -32, y: -18, width: image.width, height: image.height))
    let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    return [Int(pixel[2]), Int(pixel[1]), Int(pixel[0])]
}

/// Whether `a` and `b` match to within 1 on every channel.
private func isSame(_ a: [Int], _ b: [Int]) -> Bool {
    zip(a, b).allSatisfy { abs($0 - $1) <= 1 }
}

/// A copy of the fixture database with a journey whose directory is a
/// fresh temporary one, for the caller to remove.
private func journeyWithFootage() throws -> (store: TelemetryStore, path: String, journeyID: Int64, directory: URL) {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "drive-preview-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: directory.appending(path: "video"), withIntermediateDirectories: true)
    let path = directory.appending(path: "telemetry.sqlite3").path
    try FileManager.default.copyItem(
        atPath: fixtureDirectory.appending(path: "telemetry.sqlite3").path, toPath: path)
    let store = TelemetryStore(path: path)
    let journeyID = try store.insertJourney(
        source: directory.path, roadType: "A", roadNumber: 1, title: "Preview test")
    return (store, path, journeyID, directory)
}

@Test func aDrivePreviewPlaysEachSegmentsFrontFootageBackToBack() async throws {
    let (store, path, journeyID, directory) = try journeyWithFootage()
    defer { try? FileManager.default.removeItem(at: directory) }
    // 4 s and 3 s clips, numbered in red and blue.
    let a = directory.appending(path: "video/A.mov")
    let b = directory.appending(path: "video/B.mov")
    try await writeNumberedClip(a, frames: 120, channel: 0)
    try await writeNumberedClip(b, frames: 90, channel: 2)

    var first = try #require(try store.journeySegments(journeyID: journeyID).first)
    first.frontFile = "A.mov"
    first.startOffsets.front = 1
    first.length = 2
    try store.updateSegment(first)
    var second = try store.insertSegment(journeyID: journeyID)
    second.frontFile = "B.mov"
    second.startOffsets.front = 0.5
    try store.updateSegment(second)

    let preview = try await JourneyLibrary(databasePath: path).drivePreview(journeyID: journeyID)
    // 2 s of A.mov, then the rest of B.mov after its first half second.
    #expect(abs(preview.duration - 4.5) < 0.01)
    #expect(preview.segmentStarts == [0, 2])
    #expect(preview.framesPerSecond == 30)

    // Each drive time shows its segment's source frame (read halfway into
    // the frame, clear of rounding at its edges): drive 1 s is A.mov 2 s,
    // and drive 3 s is B.mov 1.5 s; either side of the join at 2 s are
    // A.mov's last frame before 3 s and B.mov's at 0.5 s. Neighbouring
    // frames differ by more than the comparison's tolerance, so an
    // off-by-one would show.
    let halfFrame = 1.0 / 60
    let lastFrame = 2 - 2 * halfFrame
    for (drive, source, sourceSeconds) in [
        (1.0, a, 2.0), (3.0, b, 1.5), (lastFrame, a, 1 + lastFrame), (2.0, b, 0.5),
    ] {
        let shown = try await rgb(of: preview.asset, at: drive + halfFrame)
        let expected = try await rgb(of: AVURLAsset(url: source), at: sourceSeconds + halfFrame)
        let nextFrame = try await rgb(
            of: AVURLAsset(url: source), at: sourceSeconds + 3 * halfFrame)
        #expect(isSame(shown, expected), "drive \(drive) s: \(shown), expected \(expected)")
        #expect(!isSame(nextFrame, expected))
    }
}

@Test func aDrivePreviewNamesMissingOrShortFootage() async throws {
    let (store, path, journeyID, directory) = try journeyWithFootage()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = JourneyLibrary(databasePath: path)

    await #expect {
        try await library.drivePreview(journeyID: journeyID)
    } throws: { error in
        String(describing: error).contains("front footage is missing")
    }

    try await writeNumberedClip(directory.appending(path: "video/front.mov"), frames: 60, channel: 0)
    var segment = try #require(try store.journeySegments(journeyID: journeyID).first)
    segment.length = 5
    try store.updateSegment(segment)
    await #expect {
        try await library.drivePreview(journeyID: journeyID)
    } throws: { error in
        String(describing: error).contains("only has 2.0s after its start offset")
    }
}

// MARK: - Annotation banner preview

@Test func aBannerPreviewShowsTheBannerOnlyDuringItsRun() throws {
    let preview = try #require(AnnotationBannerPreview(text: "Into\nFordingbridge"))
    #expect(
        preview.durationSeconds
            == AnnotationRenderer(text: "Into Fordingbridge").durationSeconds)

    let middle = try #require(preview.image(atSeconds: preview.durationSeconds / 2))
    #expect(middle.width == AnnotationRenderer.defaultWidth)
    #expect(middle.height == AnnotationRenderer.defaultHeight)
    #expect(preview.image(atSeconds: -0.1) == nil)
    #expect(preview.image(atSeconds: preview.durationSeconds + 0.1) == nil)
    #expect(AnnotationBannerPreview(text: " \n ") == nil)

    // Mid-run, the band is open across the whole banner: its bottom-left
    // pixel is the translucent band, not transparent.
    let context = try LayerCompositor.bitmapContext(width: 1, height: 1)
    context.draw(middle, in: CGRect(x: 0, y: 0, width: middle.width, height: middle.height))
    let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    // Stored blue, green, red, alpha (see `rgb(of:at:)`): a translucent
    // black band (alpha 0.6), not a transparent pixel.
    #expect(pixel[3] > 100)
    #expect(pixel[0] < 10 && pixel[1] < 10 && pixel[2] < 10)
}

@Test func aBannerPreviewSitsInTheFinalFramesBottomLeftCorner() {
    let placement = AnnotationBannerPreview.placementInFrame
    let inset = FinalVideoComposer.defaultEdgeInset
    #expect(abs(placement.minX * 3840 - inset) < 1e-9)
    #expect(abs(placement.maxY * 2160 - (2160 - inset)) < 1e-9)
    #expect(abs(placement.width * 3840 - Double(AnnotationRenderer.defaultWidth)) < 1e-9)
    #expect(placement.maxX < 1)
}

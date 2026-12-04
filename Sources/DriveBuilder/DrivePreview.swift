import AVFoundation
import Foundation

/// A journey's drive as one movie, for scrubbing through in Studio: each
/// segment's front footage from its synced start, played back to back. Its
/// time is drive seconds - dials.mov's clock - so items placed on the drive
/// line up with it, without rendering anything first. Video only.
///
/// Segments run for their lengths, as `JourneyTimeline` lays them out; a
/// length-less last segment runs to the end of its front footage, which
/// can be a little longer than final.mov (that also stops at the shortest
/// of the rear footage and dials.mov).
package struct DrivePreview: @unchecked Sendable {
    /// Immutable once built, so safe to hand between tasks.
    package let asset: AVComposition
    /// Drive seconds at which each segment starts, in playback order; the
    /// first is 0.
    package let segmentStarts: [Double]
    /// The first segment's front footage frame rate, for stepping and
    /// snapping to frames.
    package let framesPerSecond: Double

    package var duration: Double { asset.duration.seconds }
}

extension JourneyLibrary {
    /// The journey's drive preview (see `DrivePreview`). Throws if the
    /// journey has no directory, a segment's front footage is missing, or
    /// it's too short for the segment's offset and length.
    @concurrent
    package func drivePreview(journeyID: Int64) async throws -> DrivePreview {
        let store = TelemetryStore(path: databasePath)
        guard let directory = try store.journeyDirectory(journeyID: journeyID) else {
            throw RenderSetupError(message: "Journey \(journeyID) has no directory.")
        }
        let videoDirectory = URL(filePath: directory).appending(path: "video")
        let timeline = JourneyTimeline(segments: try store.journeySegments(journeyID: journeyID))

        let composition = AVMutableComposition()
        guard
            let track = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else {
            throw RenderSetupError(message: "Could not add a video track to the preview.")
        }
        var framesPerSecond = 30.0
        for (index, span) in timeline.spans.enumerated() {
            let segment = span.segment
            let name = timeline.spans.count > 1 ? "Segment \(index + 1)'s" : "The journey's"
            let url = videoDirectory.appending(path: segment.frontFile)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
                throw RenderSetupError(message: "\(name) front footage is missing: \(url.path).")
            }
            // Held until the track is inserted: an AVAssetTrack doesn't
            // retain its asset, and inserting from a freed one fails with
            // -11800.
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else {
                throw RenderSetupError(message: "No video track in \(segment.frontFile).")
            }
            let (timeRange, frameRate, transform, timescale) = try await source.load(
                .timeRange, .nominalFrameRate, .preferredTransform, .naturalTimeScale)
            func time(_ seconds: Double) -> CMTime {
                CMTime(seconds: seconds, preferredTimescale: timescale)
            }

            let start = time(segment.startOffsets.front)
            let available = timeRange.end - start
            guard available > .zero else {
                throw RenderSetupError(
                    message: String(
                        format: "%@ front start offset is %.1fs, but %@ is only %.1fs long.",
                        name, segment.startOffsets.front, segment.frontFile,
                        timeRange.end.seconds))
            }
            let length = segment.length.map(time) ?? available
            guard length <= available else {
                throw RenderSetupError(
                    message: String(
                        format: "%@ length is %.1fs, but %@ only has %.1fs after its start "
                            + "offset.",
                        name, length.seconds, segment.frontFile, available.seconds))
            }
            // Appended rather than inserted at `span.driveStart`: inserting
            // into a track pushes anything after it along, so a rounding
            // overlap would shift every later segment.
            try track.insertTimeRange(
                CMTimeRange(start: start, duration: length), of: source,
                at: composition.duration)
            withExtendedLifetime(asset) {}
            if index == 0 {
                track.preferredTransform = transform
                if frameRate > 0 { framesPerSecond = Double(frameRate) }
            }
        }
        return DrivePreview(
            asset: composition, segmentStarts: timeline.spans.map(\.driveStart),
            framesPerSecond: framesPerSecond)
    }
}

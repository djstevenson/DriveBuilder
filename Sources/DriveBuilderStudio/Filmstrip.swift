import AVFoundation
import Observation

/// Thumbnails of a drive preview's footage for the timeline's footage row,
/// made on request and kept for reuse. Each remembers how far from its
/// requested time it was allowed to land, so a loose one made zoomed out
/// (quick: the nearest keyframe will do) is made again exactly when zoomed
/// in far enough to tell.
@Observable
@MainActor
final class Filmstrip {
    /// A thumbnail, and how far either side of its time it may have been
    /// taken from.
    struct Thumbnail {
        let image: CGImage
        let tolerance: Double
    }

    /// By drive time.
    private(set) var thumbnails: [Double: Thumbnail] = [:]
    @ObservationIgnored private var asset: AVAsset?

    /// Room for a few screens' worth, at well under 100 KB each.
    private static let capacity = 600

    /// Starts afresh on `asset`'s footage, or none.
    func reset(asset: AVAsset?) {
        self.asset = asset
        thumbnails = [:]
    }

    /// Makes whichever of the thumbnails at `times` are missing, or were
    /// taken more loosely than `tolerance` allows. Returns when they're all
    /// made, or as soon as the task's cancelled (the view's moved on).
    func load(_ times: [Double], tolerance: Double) async {
        guard let asset else { return }
        let missing = times.filter { time in
            thumbnails[time].map { $0.tolerance > tolerance } ?? true
        }
        guard !missing.isEmpty else { return }
        evict(keeping: Set(times))

        // A generator of its own, so cancelling a superseded load can't
        // cancel the requests of the one that replaced it.
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // Twice the footage row's height, for Retina screens.
        generator.maximumSize = CGSize(width: 256, height: 144)
        let window = CMTime(seconds: tolerance, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = window
        generator.requestedTimeToleranceAfter = window
        // Results are matched back to the times asked for, which a CMTime's
        // seconds don't always reproduce exactly.
        let requests = Dictionary(
            missing.map { (CMTime(seconds: $0, preferredTimescale: 600), $0) },
            uniquingKeysWith: { first, _ in first })
        let ordered = requests.keys.sorted { $0.seconds < $1.seconds }
        for await result in generator.images(for: ordered) {
            // Checked as each arrives (a few tens of milliseconds apart),
            // rather than in a cancellation handler, which would touch the
            // generator off the main actor.
            if Task.isCancelled {
                generator.cancelAllCGImageGeneration()
                break
            }
            guard case .success(let requested, let image, _) = result,
                let time = requests[requested]
            else { continue }
            thumbnails[time] = Thumbnail(image: image, tolerance: tolerance)
        }
    }

    /// Drops thumbnails not in `times` once there are too many.
    private func evict(keeping times: Set<Double>) {
        guard thumbnails.count > Self.capacity else { return }
        thumbnails = thumbnails.filter { times.contains($0.key) }
    }
}

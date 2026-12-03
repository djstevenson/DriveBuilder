import AVFoundation
import DriveBuilder
import Observation

/// Something on one of the timeline's lanes.
enum TimelineItemID: Hashable {
    case annotation(Int64)
    case routeMapLabel(Int64)
}

/// The journey window's timeline: its drive preview's player, the
/// playhead, the visible stretch, and what's selected. Lives as long as the
/// window, so leaving the Timeline section and coming back keeps the
/// playhead and zoom.
@Observable
@MainActor
final class TimelineModel {
    enum Load {
        case idle
        case loading
        case loaded(DrivePreview)
        case failed(String)
    }

    private(set) var load = Load.idle
    let player = AVPlayer()
    /// Drive seconds at the playhead. Follows a seek at once, rather than
    /// when the player catches up, so the playhead tracks the pointer.
    private(set) var playheadSeconds = 0.0
    private(set) var isPlaying = false
    /// Nil until the preview's loaded and the lanes have been laid out.
    var viewport: TimelineViewport?
    var selection: TimelineItemID?

    /// What the preview was built from: reloads only when that changes.
    private var loadedKey: PreviewKey?
    /// The latest seek asked for while one is under way; it replaces any
    /// earlier one still waiting, so a drag only ever chases the pointer.
    private var pendingSeek: Double?
    private var isSeeking = false
    private var timeObserver: Any?

    struct PreviewKey: Equatable {
        let journeyID: Int64
        let segments: [JourneySegment]
    }

    init() {
        player.actionAtItemEnd = .pause
    }

    var preview: DrivePreview? {
        if case .loaded(let preview) = load { preview }
        else { nil }
    }

    // MARK: - Loading

    /// Builds the drive preview, unless it's already built from the same
    /// segments.
    func loadPreview(journeyID: Int64, segments: [JourneySegment], databasePath: String) async {
        let key = PreviewKey(journeyID: journeyID, segments: segments)
        guard key != loadedKey else { return }
        loadedKey = key
        pause()
        load = .loading
        do {
            let preview = try await JourneyLibrary(databasePath: databasePath)
                .drivePreview(journeyID: journeyID)
            guard loadedKey == key else { return }
            player.replaceCurrentItem(with: AVPlayerItem(asset: preview.asset))
            load = .loaded(preview)
            observeTime()
            // A rebuilt preview keeps the playhead where it was, if the
            // drive still reaches it.
            let playhead = min(playheadSeconds, preview.duration)
            if var viewport {
                viewport = TimelineViewport(
                    duration: preview.duration, width: viewport.width,
                    framesPerSecond: preview.framesPerSecond)
                self.viewport = viewport
            }
            seek(to: playhead)
        } catch {
            guard loadedKey == key else { return }
            player.replaceCurrentItem(with: nil)
            load = .failed(String(describing: error))
        }
    }

    /// Sets up the viewport for the lanes' width once known, and follows it
    /// as the window resizes.
    func layOut(width: Double) {
        guard let preview, width > 0 else { return }
        if var viewport {
            viewport.resize(width: width)
            self.viewport = viewport
        } else {
            viewport = TimelineViewport(
                duration: preview.duration, width: width,
                framesPerSecond: preview.framesPerSecond)
        }
    }

    // MARK: - Transport

    func togglePlayback() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard let preview else { return }
        if playheadSeconds >= preview.duration - 1 / preview.framesPerSecond {
            seek(to: 0)
        }
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
        // Lands the playhead on the frame actually showing.
        playheadSeconds = player.currentTime().seconds.isFinite
            ? player.currentTime().seconds : playheadSeconds
    }

    /// Moves the playhead to `seconds` and shows that frame, exactly.
    /// Seeks coalesce: while one runs, only the latest request waits, so
    /// dragging the playhead stays with the pointer (phase 0 of the plan
    /// measured ~60 distinct frames a second like this).
    func seek(to seconds: Double) {
        guard let preview else { return }
        let target = min(max(seconds, 0), preview.duration)
        playheadSeconds = target
        revealPlayhead()
        pendingSeek = target
        guard !isSeeking else { return }
        isSeeking = true
        Task {
            while let target = pendingSeek {
                pendingSeek = nil
                await player.seek(
                    to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
            }
            isSeeking = false
        }
    }

    /// Steps `frames` frames (negative steps back), pausing first. Uses
    /// the player's own stepping, which follows the footage's real frames
    /// rather than a fixed 1/30 s.
    func step(frames: Int) {
        guard preview != nil, !isSeeking else { return }
        pause()
        player.currentItem?.step(byCount: frames)
        // The step lands a moment later; the time observer catches most,
        // but not when it lands on the same time it left.
        Task {
            try? await Task.sleep(for: .milliseconds(40))
            syncPlayhead()
        }
    }

    /// Moves `seconds` along the drive (negative goes back), pausing first.
    func skip(seconds: Double) {
        pause()
        seek(to: playheadSeconds + seconds)
    }

    // MARK: - Zoom

    func zoom(by factor: Double, anchorX: Double? = nil) {
        guard var viewport else { return }
        // Zooming from the buttons or keyboard keeps the playhead still
        // when it's in view, else the middle.
        let playheadX = viewport.x(atSeconds: playheadSeconds)
        let anchor =
            anchorX ?? ((0...viewport.width).contains(playheadX) ? playheadX : viewport.width / 2)
        viewport.zoom(by: factor, anchorX: anchor)
        self.viewport = viewport
    }

    func zoomToFit() {
        viewport?.zoomToFit()
    }

    func scroll(by points: Double) {
        viewport?.scroll(by: points)
    }

    // MARK: - Following the player

    private func observeTime() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncPlayhead()
            }
        }
    }

    /// Takes the playhead from the player, unless a seek is still chasing
    /// a newer target (whose time the playhead already shows).
    private func syncPlayhead() {
        guard !isSeeking else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite else { return }
        playheadSeconds = seconds
        if isPlaying, player.rate == 0 {
            // Reached the end.
            isPlaying = false
        }
        revealPlayhead()
    }

    /// Pages the lanes along when the playhead runs off either edge.
    private func revealPlayhead() {
        viewport?.reveal(playheadSeconds, margin: 24)
    }
}

import AVFoundation
import DriveBuilder
import Observation

/// Something on one of the timeline's lanes.
enum TimelineItemID: Hashable {
    case annotation(Int64)
    case routeMapLabel(Int64)
    case cameraOverride(Int64)
    case chapter(Int64)
    /// A speed-limit change, by the telemetry row the new limit starts at.
    case speedLimitChange(Int64)
}

/// Which part of an item a drag moves: the whole of it, or just the start
/// or end of a window (an item whose ends are both stored).
enum TimelineDragPart: Sendable {
    case whole, start, end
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
    /// Thumbnails of the preview's footage, for the footage row.
    let filmstrip = Filmstrip()
    /// The journey's speed limits as its telemetry records them, and the
    /// speed trace drawn behind them; nil until loaded.
    private(set) var speedLimits: SpeedLimitProfile?
    private(set) var speedTrace: [(driveSeconds: Double, mph: Double)] = []
    let player = AVPlayer()
    /// Drive seconds at the playhead. Follows a seek at once, rather than
    /// when the player catches up, so the playhead tracks the pointer.
    private(set) var playheadSeconds = 0.0
    private(set) var isPlaying = false
    /// Nil until the preview's loaded and the lanes have been laid out.
    var viewport: TimelineViewport?
    var selection: TimelineItemID?
    /// The item being dragged along its lane, if any.
    private(set) var drag: Drag?

    /// What the preview was built from: reloads only when that changes.
    private var loadedKey: PreviewKey?
    /// The latest seek asked for while one is under way; it replaces any
    /// earlier one still waiting, so a drag only ever chases the pointer.
    private var pendingSeek: Double?
    private var isSeeking = false
    private var timeObserver: Any?
    /// The latest shift a drag needs a landing worked out for, while
    /// one is being worked out (as with seeks, only the latest waits).
    private var pendingLanding: Double?
    private var isLanding = false

    /// An item being dragged along its lane.
    struct Drag {
        let id: TimelineItemID
        let part: TimelineDragPart
        /// The drive times of the item's stored locations that the drag
        /// moves, before it: one for most items (an annotation's end, a
        /// label's reveal, a window's dragged edge), both ends of a window
        /// moved whole.
        let originals: [Double]
        /// How far the pointer has moved them, in seconds.
        var shift: Double
        /// Where the moved locations would land, worked out for `shift` or,
        /// while that's under way, a recent one; nil until the first.
        var landing: Landing?

        /// Where the first moved location is now: what the player shows.
        var proposedKeyTime: Double { originals[0] + shift }
    }

    /// Where a dragged item would land if dropped after `shift`, or why it
    /// can't be dropped there.
    struct Landing {
        let shift: Double
        let result: Result<Landed, DropFailure>
    }

    /// Where a dragged item lands, and what to save to put it there.
    struct Landed {
        /// Drive seconds each moved part lands at, in `Drag.originals` order.
        let times: [Double]
        /// For items stored by location: the locations to store, in the same
        /// order. Each lands when the drive passes it (see
        /// `JourneyPlacement.drop(atDriveSeconds:)`).
        var locations: [TrackLocation] = []
        /// For a speed-limit change: the edit that moves it there; nil if it
        /// doesn't move.
        var speedLimitEdit: SpeedLimitEdit?
        /// Why it lands somewhere other than the pointer, if it does.
        var note: String?
    }

    struct DropFailure: Error {
        let reason: String
    }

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
            filmstrip.reset(asset: preview.asset)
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

    /// Re-reads the journey's speed limits: on opening, and after each edit
    /// (in Studio or, between reloads, by hand).
    func loadSpeedLimits(journeyID: Int64, databasePath: String) async {
        guard
            let profile = try? await JourneyLibrary(databasePath: databasePath)
                .speedLimitProfile(journeyID: journeyID)
        else { return }
        speedLimits = profile
        speedTrace = profile.speedTrace()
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
        // Lands the playhead on the frame actually showing, unless a seek's
        // still on its way to where the playhead already is.
        let current = player.currentTime().seconds
        if !isSeeking, current.isFinite { playheadSeconds = current }
    }

    /// Moves the playhead to `seconds` and shows that frame, exactly.
    /// Seeks coalesce: while one runs, only the latest request waits, so
    /// dragging the playhead stays with the pointer (phase 0 of the plan
    /// measured ~60 distinct frames a second like this).
    func seek(to seconds: Double, reveal: Bool = true) {
        guard let preview else { return }
        let target = min(max(seconds, 0), preview.duration)
        playheadSeconds = target
        if reveal { revealPlayhead() }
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

    /// Selects the next item after the playhead (or, going back, the one
    /// before it), of those whose key times are given, and moves the
    /// playhead to it. An item already at the playhead (within half a
    /// frame) is skipped, so repeated jumps step through them in turn.
    func jump(forward: Bool, among items: [(id: TimelineItemID, keyTime: Double)]) {
        let halfFrame = 0.5 / (preview?.framesPerSecond ?? 30)
        let target =
            forward
            ? items.filter { $0.keyTime > playheadSeconds + halfFrame }
                .min { $0.keyTime < $1.keyTime }
            : items.filter { $0.keyTime < playheadSeconds - halfFrame }
                .max { $0.keyTime < $1.keyTime }
        guard let target else { return }
        pause()
        selection = target.id
        seek(to: target.keyTime)
    }

    // MARK: - Dragging items

    /// Follows a drag of `part` of `id`, whose moved locations were at
    /// `originals` (drive seconds), by `shift` seconds: the player shows
    /// where the first now is, and where they'd all land is worked out in
    /// the background - by location for most items, on the telemetry's own
    /// samples for a speed-limit change.
    func drag(
        _ id: TimelineItemID, part: TimelineDragPart, from originals: [Double],
        by shift: Double, on placement: JourneyPlacement
    ) {
        guard let preview, let first = originals.first, let target = dragTarget(id, placement)
        else { return }
        if drag?.id != id || drag?.part != part {
            pause()
            drag = Drag(id: id, part: part, originals: originals, shift: shift)
        }
        drag?.shift = shift
        selection = id
        // Not paging the lanes: they'd slide under the pointer.
        seek(to: min(max(first + shift, 0), preview.duration), reveal: false)
        pendingLanding = shift
        guard !isLanding else { return }
        isLanding = true
        Task {
            while let shift = pendingLanding, let drag {
                pendingLanding = nil
                let landing = await Self.landing(
                    of: drag.originals, by: shift, on: target, duration: preview.duration)
                self.drag?.landing = landing
            }
            pendingLanding = nil
            isLanding = false
        }
    }

    /// Where the dragged item lands at the drag's final position, or why it
    /// can't; nil if nothing's being dragged. The drag stays shown (as the
    /// ghost) until `endDrag()`, so the item doesn't jump back while the
    /// move is saved.
    func dropLanding(on placement: JourneyPlacement) async -> Landing? {
        guard let drag, let preview, let target = dragTarget(drag.id, placement) else {
            return nil
        }
        let landing = await Self.landing(
            of: drag.originals, by: drag.shift, on: target, duration: preview.duration)
        self.drag?.landing = landing
        return landing
    }

    /// What a drag of `id` lands on.
    private enum DragTarget: Sendable {
        /// Items stored by location: placed on the drive.
        case located(JourneyPlacement)
        /// A speed-limit change: kept on the telemetry's samples, between
        /// its neighbours.
        case speedLimit(SpeedLimitProfile, SpeedLimitProfile.Change)
    }

    private func dragTarget(_ id: TimelineItemID, _ placement: JourneyPlacement) -> DragTarget? {
        guard case .speedLimitChange(let row) = id else { return .located(placement) }
        guard let speedLimits, let change = speedLimits.changes.first(where: { $0.id == row })
        else { return nil }
        return .speedLimit(speedLimits, change)
    }

    func endDrag() {
        drag = nil
        pendingLanding = nil
    }

    /// Off the main actor: placing scans the whole track, ~10 ms in a debug
    /// build, too long to do on every pointer move.
    @concurrent
    private static func landing(
        of originals: [Double], by shift: Double, on target: DragTarget, duration: Double
    ) async -> Landing {
        switch target {
        case .located(let placement):
            var times: [Double] = []
            var locations: [TrackLocation] = []
            for original in originals {
                let seconds = min(max(original + shift, 0), duration)
                switch placement.drop(atDriveSeconds: seconds) {
                case .success(let drop):
                    times.append(drop.placement.driveSeconds)
                    locations.append(drop.location)
                case .failure(.ambiguous):
                    return Landing(
                        shift: shift,
                        result: .failure(
                            DropFailure(
                                reason: "The drive passes here more than once, so it "
                                    + "can\u{2019}t be pinned down. Drop it a little further "
                                    + "along.")))
                case .failure(let error):
                    return Landing(
                        shift: shift, result: .failure(DropFailure(reason: error.description)))
                case nil:
                    return Landing(
                        shift: shift,
                        result: .failure(DropFailure(reason: "That\u{2019}s off the recorded track.")))
                }
            }
            // More than a frame short of the pointer: the car was stopped.
            let snapsBack = (originals[0] + shift) - times[0] > 1 / 30.0
            return Landing(
                shift: shift,
                result: .success(
                    Landed(
                        times: times, locations: locations,
                        note: snapsBack ? "where the car arrived, as it was stopped here" : nil)))
        case .speedLimit(let profile, let change):
            let asked = originals[0] + shift
            switch profile.moving(change, toDriveSeconds: asked) {
            case .success(let moved):
                // More than a sample from the pointer: kept from passing a
                // neighbouring change.
                let kept = abs(moved.landsAt - asked) > 0.15
                return Landing(
                    shift: shift,
                    result: .success(
                        Landed(
                            times: [moved.landsAt], speedLimitEdit: moved.edit,
                            note: kept ? "kept between its neighbouring changes" : nil)))
            case .failure(let problem):
                return Landing(
                    shift: shift, result: .failure(DropFailure(reason: problem.description)))
            }
        }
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

    // MARK: - Banner previews

    /// Annotation banners by their text, kept because making one draws the
    /// text. Not observed: it's filled while the view's body is evaluated.
    @ObservationIgnored private var bannerPreviews: [String: AnnotationBannerPreview] = [:]

    /// The banner for an annotation with `text`, made on first use; nil for
    /// text with nothing to scroll.
    func bannerPreview(for text: String) -> AnnotationBannerPreview? {
        if let preview = bannerPreviews[text] { return preview }
        let preview = AnnotationBannerPreview(text: text)
        bannerPreviews[text] = preview
        return preview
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

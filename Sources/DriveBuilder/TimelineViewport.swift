import Foundation

/// The stretch of a journey's timeline a view shows: which drive seconds
/// fit across its `width` at the current zoom, where its ruler's ticks go,
/// and what a drag snaps to. Kept apart from the view so it can be tested.
///
/// Times are drive seconds (see `JourneyTimeline`), from 0 to `duration`;
/// x is points from the view's leading edge.
package struct TimelineViewport: Sendable, Equatable {
    /// How long the timeline runs.
    package let duration: Double
    /// The footage's frame rate, which sets the deepest zoom and the
    /// ruler's frame ticks.
    package let framesPerSecond: Double
    /// The view's width, in points.
    package private(set) var width: Double
    /// The zoom: points per second of drive.
    package private(set) var pointsPerSecond: Double
    /// Drive seconds at the view's leading edge.
    package private(set) var start: Double

    /// The deepest zoom shows each frame this wide.
    package static let maximumPointsPerFrame = 12.0
    /// The ruler's labelled ticks are at least this far apart, and its
    /// unlabelled ones at least `minimumMinorTickPoints`.
    package static let minimumMajorTickPoints = 90.0
    package static let minimumMinorTickPoints = 8.0

    /// Starts zoomed out to show the whole timeline.
    package init(duration: Double, width: Double, framesPerSecond: Double) {
        self.duration = max(duration, 0)
        self.framesPerSecond = framesPerSecond > 0 ? framesPerSecond : 30
        self.width = max(width, 1)
        pointsPerSecond = 0
        start = 0
        zoomToFit()
    }

    /// The shallowest zoom: the whole timeline across the view.
    package var minimumPointsPerSecond: Double { width / max(duration, 1 / framesPerSecond) }
    /// The deepest zoom (see `maximumPointsPerFrame`), or the shallowest if
    /// the timeline's so short that's deeper still.
    package var maximumPointsPerSecond: Double {
        max(framesPerSecond * Self.maximumPointsPerFrame, minimumPointsPerSecond)
    }
    package var isZoomedToFit: Bool { pointsPerSecond <= minimumPointsPerSecond }

    package var visibleSeconds: Double { width / pointsPerSecond }
    package var end: Double { start + visibleSeconds }

    package func x(atSeconds seconds: Double) -> Double { (seconds - start) * pointsPerSecond }
    package func seconds(atX x: Double) -> Double { start + x / pointsPerSecond }

    // MARK: - Zooming and scrolling

    package mutating func zoomToFit() {
        pointsPerSecond = minimumPointsPerSecond
        start = 0
    }

    /// Zooms by `factor` (above 1 zooms in), keeping the time at `anchorX`
    /// - under the pointer, or the playhead - where it is on screen, as far
    /// as the zoom limits and the timeline's ends allow.
    package mutating func zoom(by factor: Double, anchorX: Double) {
        guard factor > 0 else { return }
        let anchor = seconds(atX: anchorX)
        pointsPerSecond = min(
            max(pointsPerSecond * factor, minimumPointsPerSecond), maximumPointsPerSecond)
        start = anchor - anchorX / pointsPerSecond
        clampStart()
    }

    /// Scrolls by `points`; positive moves later in the drive.
    package mutating func scroll(by points: Double) {
        start += points / pointsPerSecond
        clampStart()
    }

    /// Scrolls the least distance that brings `seconds` at least `margin`
    /// points inside the view, so a playhead running off the edge pages
    /// rather than dragging the view along a frame at a time.
    package mutating func reveal(_ seconds: Double, margin: Double = 0) {
        let margin = min(margin, width / 2)
        let x = x(atSeconds: seconds)
        if x < margin {
            start = seconds - margin / pointsPerSecond
        } else if x > width - margin {
            start = seconds - (width - margin) / pointsPerSecond
        }
        clampStart()
    }

    /// Scrolls `seconds` to the middle of the view.
    package mutating func centre(on seconds: Double) {
        start = seconds - visibleSeconds / 2
        clampStart()
    }

    /// Follows the view's new width: a view zoomed to fit stays fitted,
    /// otherwise the zoom holds and the leading edge stays put.
    package mutating func resize(width newWidth: Double) {
        let wasFitted = isZoomedToFit
        width = max(newWidth, 1)
        if wasFitted {
            zoomToFit()
        } else {
            pointsPerSecond = max(pointsPerSecond, minimumPointsPerSecond)
            clampStart()
        }
    }

    private mutating func clampStart() {
        start = min(max(start, 0), max(duration - visibleSeconds, 0))
    }

    // MARK: - Ruler

    package struct Tick: Sendable, Equatable {
        package let seconds: Double
        /// Labelled, and drawn taller.
        package let isMajor: Bool
    }

    /// Gaps between labelled ticks, in seconds; the first that's at least
    /// `minimumMajorTickPoints` wide on screen is used.
    private static let majorSpacings: [Double] = [
        1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200,
    ]

    /// Labelled ticks' spacing, and the unlabelled ticks' between them,
    /// which divide it evenly: frames when zoomed right in. The two are
    /// equal when there's no room for unlabelled ticks.
    package var tickSpacing: (major: Double, minor: Double) {
        let major =
            Self.majorSpacings.first { $0 * pointsPerSecond >= Self.minimumMajorTickPoints }
            ?? Self.majorSpacings.last!
        // Frame ticks use the whole frame rate, as 1/30 s divides a second
        // evenly where 1/29.997 s doesn't; footage this slightly variable
        // never strays far from them.
        let frame = 1 / framesPerSecond.rounded()
        let candidates = [frame, 0.1, 0.2, 0.5] + Self.majorSpacings
        let minor =
            candidates.first { minor in
                minor < major && minor * pointsPerSecond >= Self.minimumMinorTickPoints
                    && Self.divides(minor, major)
            } ?? major
        return (major, minor)
    }

    /// The ruler's ticks across the view, earliest first.
    package var ticks: [Tick] {
        let (major, minor) = tickSpacing
        let perMajor = Int((major / minor).rounded())
        let first = Int((start / minor).rounded(.up))
        let last = Int((min(end, duration) / minor + 1e-9).rounded(.down))
        guard first <= last else { return [] }
        return (first...last).map { index in
            Tick(seconds: Double(index) * minor, isMajor: index % perMajor == 0)
        }
    }

    private static func divides(_ minor: Double, _ major: Double) -> Bool {
        let ratio = major / minor
        return abs(ratio - ratio.rounded()) < 1e-6
    }

    // MARK: - Thumbnails

    /// Where a strip of thumbnails at least `tileWidth` points wide goes
    /// across the view: `spacing` seconds apart (each tile is that wide in
    /// time), and the drive times the visible tiles start at.
    ///
    /// The spacing is a power of two seconds, down to about a frame, so the
    /// tiles at one zoom are mostly also tiles at the next: zooming reuses
    /// the thumbnails already made rather than asking for a fresh set.
    package func thumbnailTiles(tileWidth: Double) -> (spacing: Double, times: [Double]) {
        let needed = max(tileWidth / pointsPerSecond, 1 / framesPerSecond)
        let spacing = pow(2, (log2(needed)).rounded(.up))
        guard duration > 0 else { return (spacing, []) }
        let first = Int((start / spacing).rounded(.down))
        let last = Int((min(end, duration) / spacing).rounded(.down))
        let times = (first...max(first, last))
            .map { Double($0) * spacing }
            .filter { $0 < duration }
        return (spacing, times)
    }

    // MARK: - Snapping

    /// `seconds`, or the nearest of `targets` (the playhead, say) if one is
    /// within `points` of it on screen.
    package func snap(_ seconds: Double, to targets: [Double], within points: Double = 6)
        -> Double
    {
        guard
            let nearest = targets.min(by: { abs($0 - seconds) < abs($1 - seconds) }),
            abs(nearest - seconds) * pointsPerSecond <= points
        else { return seconds }
        return nearest
    }
}

/// Which of `spans` overlap another, for flagging them on a timeline lane:
/// two annotation banners on screen at once draw over each other.
package func overlappingSpans<ID: Hashable>(
    _ spans: [(id: ID, range: ClosedRange<Double>)]
) -> Set<ID> {
    let sorted = spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
    var overlapping = Set<ID>()
    // The span reaching furthest so far: anything starting before it ends
    // overlaps it.
    var reaching: (id: ID, end: Double)?
    for span in sorted {
        if let current = reaching, span.range.lowerBound < current.end {
            overlapping.insert(current.id)
            overlapping.insert(span.id)
        }
        if reaching.map({ span.range.upperBound > $0.end }) ?? true {
            reaching = (span.id, span.range.upperBound)
        }
    }
    return overlapping
}

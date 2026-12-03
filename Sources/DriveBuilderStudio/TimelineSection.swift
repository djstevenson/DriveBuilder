import DriveBuilder
import SwiftUI

/// The journey window's Timeline section: the drive's front footage in a
/// player, with a lane each for annotations and route-map labels below,
/// laid out on the drive's clock. Read-only for now: click to move the
/// playhead or select an item, scroll and pinch to move and zoom.
struct TimelineSection: View {
    @Environment(StudioModel.self) private var studio
    @Bindable var model: TimelineModel
    let journey: JourneySummary
    let segments: [JourneySegment]
    let annotations: [Annotation]
    let routeMapLabels: [RouteMapLabel]
    /// The journey's track, for when items happen; nil while loading.
    let placement: JourneyPlacement?

    @FocusState private var isFocused: Bool

    var body: some View {
        SectionPage(title: "Timeline") {
            zoomControls
        } content: {
            VStack(spacing: 0) {
                player
                Divider()
                TimelineTransportBar(model: model, placement: placement)
                Divider()
                if let preview = model.preview {
                    TimelineLanes(model: model, lanes: lanes, segmentStarts: preview.segmentStarts)
                }
            }
        }
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled()
        .onKeyPress(.space) {
            model.togglePlayback()
            return .handled
        }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            let direction = press.key == .leftArrow ? -1 : 1
            if press.modifiers.contains(.shift) {
                model.skip(seconds: Double(direction))
            } else {
                model.step(frames: direction)
            }
            return .handled
        }
        .onAppear { isFocused = true }
        .onDisappear { model.pause() }
        .task(id: TimelineModel.PreviewKey(journeyID: journey.id, segments: segments)) {
            await model.loadPreview(
                journeyID: journey.id, segments: segments, databasePath: studio.databasePath)
        }
    }

    private var player: some View {
        TimelinePlayerView(player: model.player)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .frame(minHeight: 200)
            .background(.black)
            .overlay {
                switch model.load {
                case .idle, .loading:
                    ProgressView("Loading the drive\u{2019}s front footage\u{2026}")
                        .controlSize(.small)
                        .foregroundStyle(.white)
                case .failed(let message):
                    ContentUnavailableView {
                        Label("No preview", systemImage: "film")
                    } description: {
                        Text(message)
                            .textSelection(.enabled)
                    }
                    .foregroundStyle(.white)
                case .loaded:
                    EmptyView()
                }
            }
            .accessibilityIdentifier("timeline-player")
    }

    private var zoomControls: some View {
        ControlGroup {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") {
                model.zoom(by: 1 / 2)
            }
            .keyboardShortcut("-", modifiers: .command)
            Button("Zoom to Fit", systemImage: "arrow.left.and.right.square") {
                model.zoomToFit()
            }
            .keyboardShortcut("0", modifiers: .command)
            Button("Zoom In", systemImage: "plus.magnifyingglass") {
                model.zoom(by: 2)
            }
            .keyboardShortcut("=", modifiers: .command)
        }
        .disabled(model.viewport == nil)
        .help("Zoom the timeline (or pinch, or \u{2318}-scroll, over it)")
    }

    // MARK: - Lanes

    private var lanes: [TimelineLane] {
        [
            TimelineLane(
                id: "annotations", title: "Annotations", colour: .yellow,
                content: annotationContent),
            TimelineLane(
                id: "route-map-labels", title: "Route Map Labels", colour: .teal,
                content: routeMapLabelContent),
        ]
    }

    /// Each annotation as the span its banner's on screen, with a warning
    /// if it starts before the drive, finishes after it, or overlaps
    /// another banner.
    private var annotationContent: TimelineLaneContent {
        guard let placement else { return TimelineLaneContent() }
        var content = TimelineLaneContent()
        var spans: [(annotation: Annotation, placed: JourneyPlacement.Placement, range: ClosedRange<Double>)] = []
        for annotation in annotations {
            switch placement.place(annotation.endLocation) {
            case .success(let placed):
                let range =
                    placement.annotationSpan(text: annotation.text, finishingAt: placed)
                    ?? placed.driveSeconds...placed.driveSeconds
                spans.append((annotation, placed, range))
            case .failure(let error):
                content.unplaceable.append((annotation.video, error.description))
            }
        }
        let overlapping = overlappingSpans(spans.map { (id: $0.annotation.id, range: $0.range) })
        let driveEnd = model.preview?.duration ?? placement.driveDuration
        content.placed = spans.map { annotation, placed, range in
            var warning: String?
            if let problem = placement.annotationTimingProblem(
                name: nil, text: annotation.text, finishingAt: placed)
            {
                warning = problem.description
            } else if range.upperBound > driveEnd {
                warning = "It finishes after the drive ends, so the final video leaves it out."
            } else if overlapping.contains(annotation.id) {
                warning = "It's on screen at the same time as another banner, which draws over it."
            }
            return TimelineLaneItem(
                id: .annotation(annotation.id), title: annotation.video,
                detail: "\(annotation.video): \u{201C}\(annotation.text)\u{201D}\n"
                    + "Finishes at \(placement.timeText(placed))",
                start: range.lowerBound, end: range.upperBound, keyTime: range.upperBound,
                warning: warning)
        }
        return content
    }

    /// Each route-map label as a point where the drive reaches it.
    private var routeMapLabelContent: TimelineLaneContent {
        guard let placement else { return TimelineLaneContent() }
        var content = TimelineLaneContent()
        for label in routeMapLabels {
            switch placement.place(label.revealLocation) {
            case .success(let placed):
                // One placed in the lead-in or run-out pops in at that end
                // of the route map, so it shows at that end of the drive.
                let seconds = min(max(placed.driveSeconds, 0), placement.driveDuration)
                let subtitle = label.subtitle.isEmpty ? "" : " \u{2013} \(label.subtitle)"
                content.placed.append(
                    TimelineLaneItem(
                        id: .routeMapLabel(label.id), title: label.title,
                        detail: "\(label.title)\(subtitle)\n"
                            + "Appears at \(placement.timeText(placed))",
                        start: seconds, end: seconds, keyTime: seconds, warning: nil))
            case .failure(let error):
                content.unplaceable.append((label.title, error.description))
            }
        }
        return content
    }
}

/// Play/pause, frame and second steps, and the playhead's time on the
/// drive's clock and final.mov's.
private struct TimelineTransportBar: View {
    let model: TimelineModel
    let placement: JourneyPlacement?

    var body: some View {
        HStack(spacing: 12) {
            ControlGroup {
                Button("Back 1 Second", systemImage: "gobackward") {
                    model.skip(seconds: -1)
                }
                .help("Back one second (\u{21E7}\u{2190})")
                Button("Back 1 Frame", systemImage: "backward.frame") {
                    model.step(frames: -1)
                }
                .help("Back one frame (\u{2190})")
                Button(
                    model.isPlaying ? "Pause" : "Play",
                    systemImage: model.isPlaying ? "pause.fill" : "play.fill"
                ) {
                    model.togglePlayback()
                }
                .help("Play or pause (space)")
                Button("Forward 1 Frame", systemImage: "forward.frame") {
                    model.step(frames: 1)
                }
                .help("Forward one frame (\u{2192})")
                Button("Forward 1 Second", systemImage: "goforward") {
                    model.skip(seconds: 1)
                }
                .help("Forward one second (\u{21E7}\u{2192})")
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            .disabled(model.preview == nil)

            Text(timecode(model.playheadSeconds))
                .font(.appBody.monospacedDigit())
                .help("Drive time, hours:minutes:seconds:frames")
                .accessibilityIdentifier("timeline-time")
            if let finalSeconds = placement?.finalSeconds(atDriveSeconds: model.playheadSeconds) {
                Text("\(timecode(finalSeconds)) in final.mov")
                    .font(.appCaption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let preview = model.preview, preview.segmentStarts.count > 1 {
                let index = preview.segmentStarts.lastIndex { $0 <= model.playheadSeconds } ?? 0
                Text("Segment \(index + 1) of \(preview.segmentStarts.count)")
                    .font(.appCaption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    /// "1:02:03:17": hours, minutes, seconds, and frames into the second,
    /// counting whole 30 fps frames. Always with hours, as video editors
    /// show it: "2:03:17" would read as minutes rather than frames.
    private func timecode(_ seconds: Double) -> String {
        let framesPerSecond = Int((model.preview?.framesPerSecond ?? 30).rounded())
        let frames = Int((max(seconds, 0) * Double(framesPerSecond) + 0.001).rounded(.down))
        let (whole, frame) = (frames / framesPerSecond, frames % framesPerSecond)
        let (hours, minutes, secs) = (whole / 3600, (whole % 3600) / 60, whole % 60)
        return String(format: "%d:%02d:%02d:%02d", hours, minutes, secs, frame)
    }
}

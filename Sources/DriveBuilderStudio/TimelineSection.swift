import DriveBuilder
import SwiftUI

/// The journey window's Timeline section: the drive's front footage in a
/// player, with a lane each for annotations and route-map labels below,
/// laid out on the drive's clock. Click to move the playhead or select an
/// item, double-click an empty part of a lane to add an item there, drag an
/// item to move it, double-click (or ⏎) to edit it, ⌫ to
/// delete it; scroll and pinch to move and zoom.
struct TimelineSection: View {
    @Environment(StudioModel.self) private var studio
    @Environment(\.journeyPresenter) private var presenter
    @Bindable var model: TimelineModel
    let journey: JourneySummary
    let segments: [JourneySegment]
    let annotations: [Annotation]
    let routeMapLabels: [RouteMapLabel]
    /// The journey's track, for when items happen; nil while loading.
    let placement: JourneyPlacement?
    /// Moves items undoably, and re-reads their section after undo or
    /// redo.
    let editor: JourneyEditor

    @FocusState private var isFocused: Bool
    /// Whether the player shows the annotation banner on screen at the
    /// playhead, as the final video will.
    @AppStorage("timelineShowsBannerPreview") private var showsBannerPreview = true

    var body: some View {
        SectionPage(title: "Timeline") {
            Button("Add Annotation", systemImage: "plus") {
                add(toLane: "annotations")
            }
            .help("Add an annotation finishing at the playhead")
            .disabled(placement == nil)
            Button("Add Label", systemImage: "plus") {
                add(toLane: "route-map-labels")
            }
            .help("Add a route map label appearing at the playhead")
            .disabled(placement == nil)
            Toggle("Banner Preview", systemImage: "text.bubble", isOn: $showsBannerPreview)
                .toggleStyle(.button)
                .help("Show the annotation banner over the video, as the final video will")
            zoomControls
        } content: {
            VStack(spacing: 0) {
                player
                Divider()
                TimelineTransportBar(model: model, placement: placement, jump: jump(forward:))
                Divider()
                if let preview = model.preview {
                    TimelineLanes(
                        model: model, lanes: lanes, segmentStarts: preview.segmentStarts,
                        placement: placement, actions: actions)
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
            if press.modifiers.contains(.option) {
                jump(forward: direction > 0)
            } else if press.modifiers.contains(.shift) {
                model.skip(seconds: Double(direction))
            } else {
                model.step(frames: direction)
            }
            return .handled
        }
        .onKeyPress(.return) {
            guard let selection = model.selection else { return .ignored }
            edit(selection)
            return .handled
        }
        // The Mac's delete (backspace) key sends U+007F, not the U+0008 of
        // `.delete`; forward delete is `.deleteForward`.
        .onKeyPress(keys: [.delete, .deleteForward, KeyEquivalent("\u{7F}")]) { _ in
            guard let selection = model.selection else { return .ignored }
            delete(selection)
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
            .overlay {
                if let banner = bannerAtPlayhead {
                    bannerOverlay(banner)
                }
            }
            // Kept to the player's own frame: by default a background
            // extends into the safe areas, which includes under the
            // floating sidebar, darkening its glass.
            .background(.black, ignoresSafeAreaEdges: [])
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

    /// The annotation banner on screen at the playhead, as the final video
    /// shows it; nil when there's none, previews are off, or an item's
    /// being dragged (the playhead's then at the banner's end, where it's
    /// already closed). Where banners overlap, the later one's shown.
    private var bannerAtPlayhead: CGImage? {
        guard showsBannerPreview, model.drag == nil else { return nil }
        let seconds = model.playheadSeconds
        guard
            let item = annotationContent.placed
                .filter({ $0.start <= seconds && seconds < $0.end })
                .max(by: { $0.start < $1.start }),
            case .annotation(let id) = item.id,
            let annotation = annotations.first(where: { $0.id == id }),
            let preview = model.bannerPreview(for: annotation.text)
        else { return nil }
        return preview.image(atSeconds: seconds - item.start)
    }

    /// `banner` where the final video puts it, over the footage as the
    /// player fits it: the final video fills its frame with the same 16:9
    /// footage, so the banner's place in that frame maps straight across.
    private func bannerOverlay(_ banner: CGImage) -> some View {
        GeometryReader { proxy in
            let scale = min(proxy.size.width / 16, proxy.size.height / 9)
            let video = CGRect(
                x: (proxy.size.width - 16 * scale) / 2, y: (proxy.size.height - 9 * scale) / 2,
                width: 16 * scale, height: 9 * scale)
            let placement = AnnotationBannerPreview.placementInFrame
            Image(decorative: banner, scale: 1)
                .resizable()
                .frame(
                    width: placement.width * video.width,
                    height: placement.height * video.height)
                .position(
                    x: video.minX + placement.midX * video.width,
                    y: video.minY + placement.midY * video.height)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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

    /// Jumps to the next (or previous) item on any lane.
    private func jump(forward: Bool) {
        let items = lanes.flatMap(\.content.placed).map { (id: $0.id, keyTime: $0.keyTime) }
        model.jump(forward: forward, among: items)
    }

    private var lanes: [TimelineLane] {
        [
            TimelineLane(
                id: "annotations", title: "Annotations", itemName: "Annotation",
                colour: .yellow,
                content: annotationContent),
            TimelineLane(
                id: "route-map-labels", title: "Route Map Labels", itemName: "Label",
                colour: .teal,
                content: routeMapLabelContent),
        ]
    }

    // MARK: - Editing

    private var actions: TimelineActions {
        TimelineActions(
            edit: edit, delete: delete, moveToPlayhead: moveToPlayhead, drop: drop,
            addAtPlayhead: add(toLane:))
    }

    private func edit(_ id: TimelineItemID) {
        switch id {
        case .annotation(let id):
            if let annotation = annotations.first(where: { $0.id == id }) {
                presenter.showSheet(.editAnnotation(annotation))
            }
        case .routeMapLabel(let id):
            if let label = routeMapLabels.first(where: { $0.id == id }) {
                presenter.showSheet(.editRouteMapLabel(label))
            }
        }
    }

    private func delete(_ id: TimelineItemID) {
        switch id {
        case .annotation(let id):
            if let annotation = annotations.first(where: { $0.id == id }) {
                presenter.confirmDeletion(.annotation(annotation))
            }
        case .routeMapLabel(let id):
            if let label = routeMapLabels.first(where: { $0.id == id }) {
                presenter.confirmDeletion(.routeMapLabel(label))
            }
        }
    }

    /// Opens the lane's add sheet with the location at the playhead filled
    /// in; the sheet shows if that's somewhere it can't be placed.
    private func add(toLane lane: String) {
        let location = placement?.location(atDriveSeconds: model.playheadSeconds)
        presenter.showSheet(
            lane == "annotations"
                ? .addAnnotation(at: location) : .addRouteMapLabel(at: location))
    }

    /// Moves the item to wherever the drive is at the playhead: for putting
    /// it on an exact frame, stepped to first.
    private func moveToPlayhead(_ id: TimelineItemID) {
        guard let placement else { return }
        switch placement.drop(atDriveSeconds: model.playheadSeconds) {
        case .success(let drop):
            Task {
                await move(id, to: drop.location)
                model.seek(to: drop.placement.driveSeconds)
            }
        case .failure(let error):
            presenter.showFailure(
                JourneyFailure(title: "Can\u{2019}t move it here", message: error.description))
        case nil:
            presenter.showFailure(
                JourneyFailure(
                    title: "Can\u{2019}t move it here",
                    message: "The playhead is off the recorded track."))
        }
    }

    /// Saves a dragged item where it lands, then lets the drag go once the
    /// lanes show it there. One dropped where it can't be placed goes back.
    private func drop() {
        guard let placement else {
            model.endDrag()
            return
        }
        Task {
            defer { model.endDrag() }
            guard let drag = model.drag, let landing = await model.dropLanding(on: placement),
                case .success(let drop) = landing.result
            else { return }
            await move(drag.id, to: drop.location)
            model.seek(to: drop.placement.driveSeconds)
        }
    }

    /// Stores `location` as the item's (an annotation's end, a label's
    /// reveal), keeping everything else about it, undoably, and re-reads
    /// its section.
    private func move(_ id: TimelineItemID, to location: TrackLocation) async {
        do {
            switch id {
            case .annotation(let id):
                guard let annotation = annotations.first(where: { $0.id == id }) else { return }
                try await editor.update(
                    id: id, from: .init(annotation),
                    to: .annotation(
                        journeyID: annotation.journeyID, video: annotation.video,
                        text: annotation.text, endLocation: location),
                    named: "Move Annotation")
                await editor.reload(.annotations)
            case .routeMapLabel(let id):
                guard let label = routeMapLabels.first(where: { $0.id == id }) else { return }
                try await editor.update(
                    id: id, from: .init(label),
                    to: .routeMapLabel(
                        journeyID: label.journeyID, revealLocation: location, title: label.title,
                        subtitle: label.subtitle, location: label.location,
                        distance: label.distance),
                    named: "Move Route Map Label")
                await editor.reload(.routeMapLabels)
            }
        } catch {
            presenter.showFailure(
                JourneyFailure(title: "Could not move it", message: String(describing: error)))
        }
    }

    // MARK: - Lane contents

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
    /// Jumps to the next (true) or previous item.
    let jump: (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            ControlGroup {
                Button("Previous Item", systemImage: "backward.end") {
                    jump(false)
                }
                .help("Previous annotation or label (\u{2325}\u{2190})")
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
                Button("Next Item", systemImage: "forward.end") {
                    jump(true)
                }
                .help("Next annotation or label (\u{2325}\u{2192})")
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
            if let drag = model.drag {
                dragStatus(drag)
            } else if let preview = model.preview, preview.segmentStarts.count > 1 {
                let index = preview.segmentStarts.lastIndex { $0 <= model.playheadSeconds } ?? 0
                Text("Segment \(index + 1) of \(preview.segmentStarts.count)")
                    .font(.appCaption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
    }

    /// Where the item being dragged would land, or why it can't go there.
    @ViewBuilder private func dragStatus(_ drag: TimelineModel.Drag) -> some View {
        switch drag.landing?.result {
        case .success(let drop):
            let lands = drop.placement.driveSeconds
            // More than a frame short of the pointer: the car was stopped.
            let snapsBack = drag.proposedKeyTime - lands > 1 / 30.0
            Text(
                "Lands at \(timecode(lands))"
                    + (snapsBack ? " \u{2013} where the car arrived, as it was stopped here" : ""))
                .font(.appCaption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("timeline-drag-status")
        case .failure(let failure):
            Label(failure.reason, systemImage: "xmark.octagon.fill")
                .font(.appCaption)
                .foregroundStyle(.red)
                .lineLimit(2)
                .accessibilityIdentifier("timeline-drag-status")
        case nil:
            EmptyView()
        }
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

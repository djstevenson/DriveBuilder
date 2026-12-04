import DriveBuilder
import SwiftUI

/// The journey window's Timeline section: the drive's front footage in a
/// player, with a lane each for annotations, secondary camera windows, speed
/// limits, route-map labels, and chapters below,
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
    let cameraOverrides: [CameraOverride]
    let chapters: [Chapter]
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
            Button("Add Camera", systemImage: "plus") {
                add(toLane: "camera-overrides")
            }
            .help("Add a secondary camera window starting at the playhead")
            .disabled(placement == nil)
            Button("Add Label", systemImage: "plus") {
                add(toLane: "route-map-labels")
            }
            .help("Add a route map label appearing at the playhead")
            .disabled(placement == nil)
            Button("Add Chapter", systemImage: "plus") {
                add(toLane: "chapters")
            }
            .help("Add a chapter starting at the playhead")
            .disabled(placement == nil)
            Toggle("Banner Preview", systemImage: "text.bubble", isOn: $showsBannerPreview)
                .toggleStyle(.button)
                .help("Show the annotation banner over the video, as the final video will")
            zoomControls
        } content: {
            VStack(spacing: 0) {
                player
                Divider()
                TimelineTransportBar(
                    model: model, placement: placement, dragProblem: dragProblem,
                    jump: jump(forward:))
                Divider()
                if let preview = model.preview {
                    TimelineLanes(
                        model: model, lanes: lanes, segmentStarts: preview.segmentStarts,
                        placement: placement, actions: actions, dragProblem: dragProblem)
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
            await model.loadSpeedLimits(journeyID: journey.id, databasePath: studio.databasePath)
        }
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
                id: "camera-overrides", title: "Secondary Cameras",
                itemName: "Camera Selection", colour: .indigo, content: cameraContent),
            TimelineLane(
                id: "speed-limits", title: "Speed Limits", itemName: "Speed Limit Change",
                colour: .red, content: speedLimitContent,
                speedLimits: model.speedLimits.map { profile in
                    SpeedLimitBackground(
                        bands: profile.bands(
                            duration: model.preview?.duration ?? placement?.driveDuration ?? 0),
                        trace: model.speedTrace)
                }),
            TimelineLane(
                id: "route-map-labels", title: "Route Map Labels", itemName: "Label",
                colour: .teal,
                content: routeMapLabelContent),
            TimelineLane(
                id: "chapters", title: "Chapters", itemName: "Chapter", colour: .pink,
                content: chapterContent),
        ]
    }

    // MARK: - Editing

    private var actions: TimelineActions {
        TimelineActions(
            edit: edit, delete: delete, moveToPlayhead: moveToPlayhead, drop: drop,
            addAtPlayhead: add(toLane:), setLimit: setLimit, addLimitChange: addLimitChange,
            setStretchLimit: setStretchLimit)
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
        case .cameraOverride(let id):
            if let cameraOverride = cameraOverrides.first(where: { $0.id == id }) {
                presenter.showSheet(.editCameraOverride(cameraOverride))
            }
        case .chapter(let id):
            if let chapter = chapters.first(where: { $0.id == id }) {
                presenter.showSheet(.editChapter(chapter))
            }
        case .speedLimitChange:
            // Its limit is set from its context menu instead.
            break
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
        case .cameraOverride(let id):
            if let cameraOverride = cameraOverrides.first(where: { $0.id == id }) {
                presenter.confirmDeletion(.cameraOverride(cameraOverride))
            }
        case .chapter(let id):
            if let chapter = chapters.first(where: { $0.id == id }) {
                presenter.confirmDeletion(.chapter(chapter))
            }
        case .speedLimitChange:
            // No confirmation: it's one undo away, as a drag would be.
            guard let profile = model.speedLimits, let change = speedLimitChange(id),
                let edit = profile.deleting(change)
            else { return }
            Task { await apply(edit, named: "Delete Speed Limit Change", selecting: nil) }
        }
    }

    /// How long a camera window added from the timeline starts out: long
    /// enough to adjust by dragging its end.
    private static let newCameraWindowSeconds = 10.0

    /// Opens the lane's add sheet with the location at the playhead filled
    /// in (and for a camera window, its end a little later); the sheet
    /// shows if that's somewhere it can't be placed.
    private func add(toLane lane: String) {
        let here = placement?.location(atDriveSeconds: model.playheadSeconds)
        switch lane {
        case "annotations":
            presenter.showSheet(.addAnnotation(at: here))
        case "camera-overrides":
            let later = placement?.location(
                atDriveSeconds: model.playheadSeconds + Self.newCameraWindowSeconds)
            presenter.showSheet(.addCameraOverride(start: here, end: later))
        case "chapters":
            presenter.showSheet(.addChapter(at: here))
        case "speed-limits":
            presenter.showSheet(.addSpeedLimitChange(atDriveSeconds: model.playheadSeconds))
        default:
            presenter.showSheet(.addRouteMapLabel(at: here))
        }
    }

    /// Moves the item - or for a camera window, its start or end - to
    /// wherever the drive is at the playhead: for putting it on an exact
    /// frame, stepped to first.
    private func moveToPlayhead(_ id: TimelineItemID, part: TimelineDragPart) {
        if case .speedLimitChange = id {
            guard let profile = model.speedLimits, let change = speedLimitChange(id) else {
                return
            }
            switch profile.moving(change, toDriveSeconds: model.playheadSeconds) {
            case .success(let moved):
                guard let edit = moved.edit else { return }
                Task {
                    await apply(edit, named: "Move Speed Limit Change", selecting: moved.landsAt)
                }
            case .failure(let problem):
                presenter.showFailure(
                    JourneyFailure(
                        title: "Can\u{2019}t move it here", message: problem.description))
            }
            return
        }
        guard let placement else { return }
        let failure: String
        switch placement.drop(atDriveSeconds: model.playheadSeconds) {
        case .success(let drop):
            if let problem = windowProblem(
                id, part: part, landingAt: [drop.placement.driveSeconds])
            {
                failure = problem
            } else {
                Task {
                    await move(id, part: part, to: [drop.location])
                    model.seek(to: drop.placement.driveSeconds)
                }
                return
            }
        case .failure(let error):
            failure = error.description
        case nil:
            failure = "The playhead is off the recorded track."
        }
        presenter.showFailure(JourneyFailure(title: "Can\u{2019}t move it here", message: failure))
    }

    /// Saves a dragged item where it lands, then lets the drag go once the
    /// lanes show it there. One dropped where it can't be placed, or where
    /// it would break its lane's rules, goes back.
    private func drop() {
        guard let placement else {
            model.endDrag()
            return
        }
        Task {
            defer { model.endDrag() }
            guard let drag = model.drag, let landing = await model.dropLanding(on: placement),
                case .success(let landed) = landing.result,
                windowProblem(drag.id, part: drag.part, landingAt: landed.times) == nil
            else { return }
            if case .speedLimitChange = drag.id {
                if let edit = landed.speedLimitEdit {
                    await apply(edit, named: "Move Speed Limit Change", selecting: landed.times[0])
                }
                return
            }
            await move(drag.id, part: drag.part, to: landed.locations)
            model.seek(to: landed.times[0])
        }
    }

    /// Why the drag under way would break its lane's rules where it's
    /// landing, if it would: only camera windows have rules to break.
    private var dragProblem: String? {
        guard let drag = model.drag, case .success(let landed)? = drag.landing?.result else {
            return nil
        }
        return windowProblem(drag.id, part: drag.part, landingAt: landed.times)
    }

    /// Why moving `part` of camera window `id` so its moved ends land at
    /// `times` (drive seconds, in `TimelineLaneItem.anchors(for:)` order)
    /// would make a window the final video can't render; nil if it
    /// wouldn't, or the item isn't a camera window.
    private func windowProblem(
        _ id: TimelineItemID, part: TimelineDragPart, landingAt times: [Double]
    ) -> String? {
        guard case .cameraOverride(let id) = id, let placement,
            let cameraOverride = cameraOverrides.first(where: { $0.id == id }),
            let window = placement.cameraWindow(
                from: cameraOverride.startLocation, to: cameraOverride.endLocation)
        else { return nil }
        let (start, end) =
            switch part {
            case .whole: (times[0], times[1])
            case .start: (times[0], window.end)
            case .end: (window.start, times[0])
            }
        return placement.cameraWindowMessage(
            camera: cameraOverride.camera, from: start, to: end,
            others: cameraOverrides.filter { $0.id != id })
    }

    /// Stores `locations` as the item's moved ones (see
    /// `TimelineLaneItem.anchors(for:)`) - an annotation's end, a label's
    /// reveal, a window's ends - keeping everything else about it,
    /// undoably, and re-reads its section.
    private func move(
        _ id: TimelineItemID, part: TimelineDragPart, to locations: [TrackLocation]
    ) async {
        do {
            switch id {
            case .annotation(let id):
                guard let annotation = annotations.first(where: { $0.id == id }) else { return }
                try await editor.update(
                    id: id, from: .init(annotation),
                    to: .annotation(
                        journeyID: annotation.journeyID, video: annotation.video,
                        text: annotation.text, endLocation: locations[0]),
                    named: "Move Annotation")
                await editor.reload(.annotations)
            case .routeMapLabel(let id):
                guard let label = routeMapLabels.first(where: { $0.id == id }) else { return }
                try await editor.update(
                    id: id, from: .init(label),
                    to: .routeMapLabel(
                        journeyID: label.journeyID, revealLocation: locations[0],
                        title: label.title, subtitle: label.subtitle, location: label.location,
                        distance: label.distance),
                    named: "Move Route Map Label")
                await editor.reload(.routeMapLabels)
            case .cameraOverride(let id):
                guard let cameraOverride = cameraOverrides.first(where: { $0.id == id }) else {
                    return
                }
                let (start, end) =
                    switch part {
                    case .whole: (locations[0], locations[1])
                    case .start: (locations[0], cameraOverride.endLocation)
                    case .end: (cameraOverride.startLocation, locations[0])
                    }
                try await editor.update(
                    id: id, from: .init(cameraOverride),
                    to: .cameraOverride(
                        journeyID: cameraOverride.journeyID, camera: cameraOverride.camera,
                        start: start, end: end, label: cameraOverride.label),
                    named: part == .whole ? "Move Camera Selection" : "Resize Camera Selection")
                await editor.reload(.cameraOverrides)
            case .chapter(let id):
                guard let chapter = chapters.first(where: { $0.id == id }) else { return }
                try await editor.update(
                    id: id, from: .init(chapter),
                    to: .chapter(
                        journeyID: chapter.journeyID, title: chapter.title,
                        location: locations[0]),
                    named: "Move Chapter")
                await editor.reload(.chapters)
            case .speedLimitChange:
                break
            }
        } catch {
            presenter.showFailure(
                JourneyFailure(title: "Could not move it", message: String(describing: error)))
        }
    }

    // MARK: - Speed limits

    /// The speed-limit change `id` names, as the lane last read it.
    private func speedLimitChange(_ id: TimelineItemID) -> SpeedLimitProfile.Change? {
        guard case .speedLimitChange(let row) = id else { return nil }
        return model.speedLimits?.changes.first { $0.id == row }
    }

    private func setLimit(_ id: TimelineItemID, to limit: Int?) {
        guard let profile = model.speedLimits, let change = speedLimitChange(id),
            let edit = profile.setting(limit, for: change)
        else { return }
        Task { await apply(edit, named: "Set Speed Limit", selecting: change.driveSeconds) }
    }

    private func addLimitChange(_ limit: Int?) {
        guard let profile = model.speedLimits else { return }
        let seconds = model.playheadSeconds
        report(profile.adding(limit, atDriveSeconds: seconds), named: "Add Speed Limit Change") {
            edit in
            await apply(edit, named: "Add Speed Limit Change", selecting: seconds)
        }
    }

    private func setStretchLimit(_ limit: Int?) {
        guard let profile = model.speedLimits else { return }
        report(
            profile.setting(limit, forRunAtDriveSeconds: model.playheadSeconds),
            named: "Set Speed Limit"
        ) { edit in
            await apply(edit, named: "Set Speed Limit", selecting: nil)
        }
    }

    /// Makes the edit `result` holds, or says why there isn't one.
    private func report(
        _ result: Result<SpeedLimitEdit, SpeedLimitProfile.EditProblem>, named name: String,
        _ make: @escaping (SpeedLimitEdit) async -> Void
    ) {
        switch result {
        case .success(let edit):
            Task { await make(edit) }
        case .failure(let problem):
            presenter.showFailure(
                JourneyFailure(title: "Can\u{2019}t \(name.lowercased())", message: problem.description))
        }
    }

    /// Makes speed-limit `edit` undoably, re-reads the limits, and selects
    /// the change now at `seconds`, if there is one there (a moved change
    /// starts at a different row, so has a new id).
    private func apply(_ edit: SpeedLimitEdit, named name: String, selecting seconds: Double?)
        async
    {
        do {
            try await editor.apply(edit, named: name)
        } catch {
            presenter.showFailure(
                JourneyFailure(
                    title: "Could not change the speed limit",
                    message: String(describing: error)))
        }
        await editor.reloadSpeedLimits()
        guard let seconds,
            let change = model.speedLimits?.changes.first(where: {
                abs(($0.driveSeconds ?? .infinity) - seconds) < 0.11
            })
        else { return }
        model.selection = .speedLimitChange(change.id)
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

    /// Each camera window as a span from where the drive reaches its start
    /// to where it reaches its end, both draggable, with a warning if the
    /// final video couldn't render it (see `cameraWindowMessage`).
    private var cameraContent: TimelineLaneContent {
        guard let placement else { return TimelineLaneContent() }
        var content = TimelineLaneContent()
        for cameraOverride in cameraOverrides {
            guard
                let window = placement.cameraWindow(
                    from: cameraOverride.startLocation, to: cameraOverride.endLocation)
            else {
                let unplaced = [cameraOverride.startLocation, cameraOverride.endLocation]
                    .first { (try? placement.place($0).get()) == nil }
                content.unplaceable.append(
                    (
                        cameraOverride.displayLabel,
                        unplaced.map { placement.caption(for: $0) } ?? "Not placeable"
                    ))
                continue
            }
            content.placed.append(
                TimelineLaneItem(
                    id: .cameraOverride(cameraOverride.id), title: cameraOverride.displayLabel,
                    detail: "\(cameraOverride.camera.displayName) camera\n"
                        + "\(placement.caption(for: cameraOverride.startLocation)) \u{2192} "
                        + placement.caption(for: cameraOverride.endLocation),
                    start: min(window.start, window.end), end: max(window.start, window.end),
                    keyTime: window.start,
                    warning: placement.cameraWindowMessage(
                        camera: cameraOverride.camera, from: window.start, to: window.end,
                        others: cameraOverrides.filter { $0.id != cameraOverride.id }),
                    isWindow: true))
        }
        return content
    }

    /// Each speed-limit change as a point where it happens, over bands
    /// showing the limit; changes cut out between segments are listed as
    /// hidden, though they still set the limit the next segment starts at.
    private var speedLimitContent: TimelineLaneContent {
        guard let profile = model.speedLimits else { return TimelineLaneContent() }
        var content = TimelineLaneContent()
        for change in profile.changes {
            let description =
                "\(Self.limitText(change.previousLimit)) \u{2192} \(Self.limitText(change.limit))"
            guard let seconds = change.driveSeconds else {
                content.unplaceable.append(
                    (
                        description,
                        "In a stretch cut out between segments; it still sets the limit the "
                            + "next segment starts at"
                    ))
                continue
            }
            content.placed.append(
                TimelineLaneItem(
                    id: .speedLimitChange(change.id), title: "",
                    detail: "Speed limit \(description)", start: seconds, end: seconds,
                    keyTime: seconds, warning: nil))
        }
        return content
    }

    /// "30 mph", or "no limit known".
    static func limitText(_ limit: Int?) -> String {
        limit.map { "\($0) mph" } ?? "no limit known"
    }

    /// Each chapter as a point where the drive reaches it, with a warning
    /// if the final video would skip it (after the drive), fail on it (at
    /// the same moment as another), or YouTube wouldn't show the chapters
    /// (less than `YouTubeChapterList.minimumLength` from a neighbour).
    private var chapterContent: TimelineLaneContent {
        guard let placement else { return TimelineLaneContent() }
        var content = TimelineLaneContent()
        var placed: [(chapter: Chapter, seconds: Double, caption: String)] = []
        for chapter in chapters {
            switch placement.place(chapter.location) {
            case .success(let reached):
                placed.append((chapter, reached.driveSeconds, placement.timeText(reached)))
            case .failure(let error):
                content.unplaceable.append((chapter.title, error.description))
            }
        }
        placed.sort { $0.seconds < $1.seconds }
        let driveEnd = model.preview?.duration ?? placement.driveDuration
        let minimum = YouTubeChapterList.minimumLength
        for (index, entry) in placed.enumerated() {
            let gaps = [
                index > 0 ? entry.seconds - placed[index - 1].seconds : nil,
                index + 1 < placed.count ? placed[index + 1].seconds - entry.seconds : nil,
            ].compactMap { $0 }
            let warning: String? =
                if entry.seconds > driveEnd {
                    "It starts after the drive ends, so the final video leaves it out."
                } else if gaps.contains(where: { $0 < 0.05 }) {
                    "It starts at the same moment as another chapter, so the final video "
                        + "can\u{2019}t be rendered until one moves."
                } else if gaps.contains(where: { $0 < minimum }) {
                    "It\u{2019}s under \(Int(minimum)) s from the next or previous chapter, "
                        + "and YouTube only shows chapters at least that long."
                } else {
                    nil
                }
            content.placed.append(
                TimelineLaneItem(
                    id: .chapter(entry.chapter.id), title: entry.chapter.title,
                    detail: "Chapter \u{201C}\(entry.chapter.title)\u{201D}\nStarts at \(entry.caption)",
                    start: entry.seconds, end: entry.seconds, keyTime: entry.seconds,
                    warning: warning))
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
    /// Why the drag under way would break its lane's rules, if it would.
    let dragProblem: String?
    /// Jumps to the next (true) or previous item.
    let jump: (Bool) -> Void

    var body: some View {
        HStack(spacing: 12) {
            ControlGroup {
                Button("Previous Item", systemImage: "backward.end") {
                    jump(false)
                }
                .help("Previous item on any lane (\u{2325}\u{2190})")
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
                .help("Next item on any lane (\u{2325}\u{2192})")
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
            if let speedLimits = model.speedLimits {
                Text(
                    "Limit \(TimelineSection.limitText(speedLimits.limit(atDriveSeconds: model.playheadSeconds)))"
                )
                .font(.appCaption)
                .foregroundStyle(.secondary)
                .help("The speed limit at the playhead, as the speedo will show it")
                .accessibilityIdentifier("timeline-speed-limit")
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
        case .success where dragProblem != nil:
            Label(dragProblem ?? "", systemImage: "xmark.octagon.fill")
                .font(.appCaption)
                .foregroundStyle(.red)
                .lineLimit(2)
                .accessibilityIdentifier("timeline-drag-status")
        case .success(let landed):
            Text(
                "Lands at \(timecode(landed.times[0]))"
                    + (landed.note.map { " \u{2013} \($0)" } ?? ""))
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

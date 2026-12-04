import AppKit
import DriveBuilder
import SwiftUI

/// One item on a timeline lane: a span (an annotation's banner) or a point
/// (a route-map label's reveal), in drive seconds.
struct TimelineLaneItem: Identifiable {
    let id: TimelineItemID
    let title: String
    /// The tooltip: what the item is and when it happens.
    let detail: String
    let start: Double
    /// The same as `start` for a point.
    let end: Double
    /// Where selecting the item moves the playhead: when the banner
    /// finishes, or the sign appears.
    let keyTime: Double
    /// Why it won't come out as intended in the final video, if it won't.
    let warning: String?
    /// Whether both its ends are stored locations, each of which can be
    /// dragged on its own (a camera window), rather than one location the
    /// whole item hangs off (an annotation's end, a label's reveal).
    var isWindow = false

    var isPoint: Bool { start == end }

    /// The drive times of the stored locations a drag of `part` moves.
    func anchors(for part: TimelineDragPart) -> [Double] {
        guard isWindow else { return [keyTime] }
        return switch part {
        case .whole: [start, end]
        case .start: [start]
        case .end: [end]
        }
    }

    /// The item after a drag of `part` puts its moved locations (see
    /// `anchors(for:)`) at `times`, for showing where it would land.
    func dragged(_ part: TimelineDragPart, to times: [Double]) -> TimelineLaneItem {
        var start = start
        var end = end
        var keyTime = keyTime
        if isWindow {
            switch part {
            case .whole:
                (start, end) = (times[0], times[1])
            case .start:
                start = times[0]
            case .end:
                end = times[0]
            }
            keyTime = start
        } else {
            let shift = times[0] - keyTime
            (start, end, keyTime) = (start + shift, end + shift, times[0])
        }
        return TimelineLaneItem(
            id: id, title: title, detail: detail, start: min(start, end), end: max(start, end),
            keyTime: keyTime, warning: warning, isWindow: isWindow)
    }
}

/// What the lanes ask the Timeline section to do.
struct TimelineActions {
    var edit: (TimelineItemID) -> Void = { _ in }
    var delete: (TimelineItemID) -> Void = { _ in }
    /// Moves the item (or, for a window, the given end) to the playhead.
    var moveToPlayhead: (TimelineItemID, TimelineDragPart) -> Void = { _, _ in }
    /// The drag under way (see `TimelineModel.drag`) has been let go.
    var drop: () -> Void = {}
    /// Adds an item to the lane with this id, at the playhead.
    var addAtPlayhead: (String) -> Void = { _ in }
    /// Sets a speed-limit change's new limit.
    var setLimit: (TimelineItemID, Int?) -> Void = { _, _ in }
    /// Adds a speed-limit change to this limit at the playhead.
    var addLimitChange: (Int?) -> Void = { _ in }
    /// Sets the whole stretch of one limit at the playhead to this limit.
    var setStretchLimit: (Int?) -> Void = { _ in }
}

/// A lane's items, and the ones it can't show because they can't be placed
/// on the drive.
struct TimelineLaneContent {
    var placed: [TimelineLaneItem] = []
    /// Each unplaceable item's title and why.
    var unplaceable: [(title: String, reason: String)] = []
}

/// A lane: its name, colour, and items.
struct TimelineLane: Identifiable {
    let id: String
    let title: String
    /// What it holds, for menus: "Annotation".
    let itemName: String
    let colour: Color
    let content: TimelineLaneContent
    /// For the speed-limit lane: the limits and the car's speed, drawn
    /// behind its change points.
    var speedLimits: SpeedLimitBackground?
}

/// What the speed-limit lane draws behind its change points: a band per
/// stretch of one limit, labelled and coloured by it, with a line at the
/// limit and the car's speed traced across, on one mph scale.
struct SpeedLimitBackground {
    let bands: [SpeedLimitProfile.Band]
    /// In drive order.
    let trace: [(driveSeconds: Double, mph: Double)]

    /// The top of the lane's mph scale: above the national limit, with room
    /// for the trace to show going over it.
    static let topMPH = 80.0

    /// A limit's band colour: hotter for slower limits, grey where none's
    /// known.
    static func colour(for limit: Int?) -> Color {
        switch limit {
        case 20: .red
        case 30: .orange
        case 40: .yellow
        case 50: .green
        case 60: .teal
        case 70: .blue
        default: .gray
        }
    }

    func draw(in context: GraphicsContext, size: CGSize, viewport: TimelineViewport) {
        func y(_ mph: Double) -> Double {
            size.height - min(mph / Self.topMPH, 1) * (size.height - 2) - 1
        }
        for band in bands where band.end >= viewport.start && band.start <= viewport.end {
            let left = viewport.x(atSeconds: band.start)
            let right = viewport.x(atSeconds: band.end)
            let colour = Self.colour(for: band.limit)
            context.fill(
                Path(CGRect(x: left, y: 0, width: right - left, height: size.height)),
                with: .color(colour.opacity(0.18)))
            if let limit = band.limit {
                context.fill(
                    Path(CGRect(x: left, y: y(Double(limit)) - 0.5, width: right - left, height: 1)),
                    with: .color(colour.opacity(0.8)))
            }
            // Labelled at its start, kept in view while it runs on.
            if right - max(left, 0) > 26 {
                context.draw(
                    Text(band.limit.map { "\($0)" } ?? "?")
                        .font(.appCaption.bold()).foregroundStyle(.secondary),
                    at: CGPoint(x: max(left, 0) + 4, y: 2), anchor: .topLeading)
            }
        }
        // The speed, as a line through the samples in view.
        let first = trace.partitioningIndex { $0.driveSeconds >= viewport.start }
        let last = trace.partitioningIndex { $0.driveSeconds > viewport.end }
        let visible = trace[max(first - 1, 0)..<min(last + 1, trace.count)]
        guard visible.count > 1 else { return }
        var line = Path()
        for (index, sample) in visible.enumerated() {
            let point = CGPoint(x: viewport.x(atSeconds: sample.driveSeconds), y: y(sample.mph))
            if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
        }
        context.stroke(line, with: .color(.primary.opacity(0.45)), lineWidth: 1)
    }
}

extension RandomAccessCollection where Index == Int {
    /// The first index whose element satisfies `predicate`, which must be
    /// false then true along the collection; `endIndex` if none does.
    fileprivate func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var low = startIndex
        var high = endIndex
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}

/// The timeline below the player: a ruler and a row per lane, each with its
/// name alongside, and the playhead across them all. Click or drag the
/// ruler to move the playhead; click a lane to move it there, double-click
/// one to add an item there; click an item to select it, double-click to
/// edit it, or drag it along; scroll sideways to
/// move along the drive, and pinch (or ⌘-scroll) to zoom.
struct TimelineLanes: View {
    @Bindable var model: TimelineModel
    let lanes: [TimelineLane]
    let segmentStarts: [Double]
    /// For working out where a dragged item lands; nil while loading, which
    /// leaves items where they are.
    let placement: JourneyPlacement?
    let actions: TimelineActions
    /// Why the drag under way would break its lane's rules where it's
    /// landing (a camera window overlapping another, say), if it would.
    let dragProblem: String?

    static let headerWidth = 180.0
    static let rulerHeight = 26.0
    static let laneHeight = 40.0
    static let footageHeight = 48.0
    /// The narrowest a footage thumbnail is drawn: about 16:9 at the row's
    /// height.
    static let thumbnailWidth = 80.0

    var body: some View {
        HStack(spacing: 0) {
            headers
                .frame(width: Self.headerWidth)
            Divider()
            tracks
        }
        .frame(
            height: Self.rulerHeight + Self.footageHeight + 1
                + Double(lanes.count) * (Self.laneHeight + 1))
    }

    // MARK: - Lane names

    private var headers: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: Self.rulerHeight)
            Divider()
            Text("Front Footage")
                .font(.appCallout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: Self.footageHeight)
            ForEach(lanes) { lane in
                Divider()
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(lane.colour)
                        .frame(width: 4, height: 18)
                    Text(lane.title)
                        .font(.appCallout)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if !lane.content.unplaceable.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .help(unplaceableHelp(lane))
                            .accessibilityLabel(
                                "\(lane.content.unplaceable.count) not placeable")
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: Self.laneHeight)
            }
        }
    }

    private func unplaceableHelp(_ lane: TimelineLane) -> String {
        "Not on the timeline, as they can't be placed on the drive:\n"
            + lane.content.unplaceable.map { "\u{2022} \($0.title): \($0.reason)" }
            .joined(separator: "\n")
    }

    // MARK: - Ruler, lanes, and playhead

    private var tracks: some View {
        // Measured by a GeometryReader, which is only ever the size it's
        // offered: items placed by alignment guides would otherwise widen
        // the lanes, re-zooming the viewport, moving the items, and so on.
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if let viewport = model.viewport {
                    VStack(spacing: 0) {
                        ruler(viewport)
                        Divider()
                        footage(viewport)
                        ForEach(lanes) { lane in
                            Divider()
                            laneRow(lane, viewport: viewport)
                        }
                    }
                    playhead(viewport)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .onChange(of: proxy.size.width, initial: true) { _, width in
                model.layOut(width: width)
            }
        }
        .clipped()
        .background {
            ScrollEventCatcher { event in
                handle(event)
            }
        }
    }

    private func ruler(_ viewport: TimelineViewport) -> some View {
        Canvas { context, size in
            for tick in viewport.ticks {
                let x = viewport.x(atSeconds: tick.seconds)
                let height = tick.isMajor ? 10.0 : 4.0
                context.fill(
                    Path(CGRect(x: x, y: size.height - height, width: 1, height: height)),
                    with: .color(.secondary))
                if tick.isMajor {
                    context.draw(
                        Text(ClockTime.text(for: tick.seconds))
                            .font(.appCaption).foregroundStyle(.secondary),
                        at: CGPoint(x: x + 3, y: 2), anchor: .topLeading)
                }
            }
            for start in segmentStarts.dropFirst() {
                let x = viewport.x(atSeconds: start)
                var marker = Path()
                marker.move(to: CGPoint(x: x - 5, y: size.height - 8))
                marker.addLine(to: CGPoint(x: x + 5, y: size.height - 8))
                marker.addLine(to: CGPoint(x: x, y: size.height))
                marker.closeSubpath()
                context.fill(marker, with: .color(.purple))
            }
        }
        .frame(height: Self.rulerHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    model.seek(to: viewport.seconds(atX: value.location.x))
                }
        )
        .help("Click or drag to move the playhead")
        .accessibilityIdentifier("timeline-ruler")
    }

    /// The footage as a strip of thumbnails, made as they come into view.
    /// Drags across it scrub, like the ruler.
    private func footage(_ viewport: TimelineViewport) -> some View {
        let (spacing, times) = viewport.thumbnailTiles(tileWidth: Self.thumbnailWidth)
        // Zoomed out, the nearest keyframe within half a tile will do and
        // is far quicker; zoomed in to a few frames a tile, only the exact
        // frame looks right.
        let tolerance = spacing >= 1 ? spacing / 2 : 0
        let thumbnails = model.filmstrip.thumbnails
        return Canvas { context, size in
            let width = spacing * viewport.pointsPerSecond
            for time in times {
                let tile = CGRect(
                    x: viewport.x(atSeconds: time), y: 0, width: width - 1, height: size.height)
                guard let image = thumbnails[time]?.image else {
                    context.fill(Path(tile), with: .color(.secondary.opacity(0.15)))
                    continue
                }
                // Fills the tile, cropping whichever dimension overflows.
                let scale = max(
                    tile.width / Double(image.width), tile.height / Double(image.height))
                let drawn = CGSize(
                    width: Double(image.width) * scale, height: Double(image.height) * scale)
                var tileContext = context
                tileContext.clip(to: Path(tile))
                tileContext.draw(
                    Image(decorative: image, scale: 1),
                    in: CGRect(
                        x: tile.midX - drawn.width / 2, y: tile.midY - drawn.height / 2,
                        width: drawn.width, height: drawn.height))
            }
        }
        .frame(width: viewport.width, height: Self.footageHeight)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    model.seek(to: viewport.seconds(atX: value.location.x))
                }
        )
        .task(id: FootageRequest(times: times, tolerance: tolerance)) {
            await model.filmstrip.load(times, tolerance: tolerance)
        }
        .accessibilityIdentifier("timeline-footage")
    }

    /// What the footage row needs made: changes as tiles scroll into view
    /// or the zoom changes, restarting the work for the new set.
    private struct FootageRequest: Equatable {
        let times: [Double]
        let tolerance: Double
    }

    private func laneRow(_ lane: TimelineLane, viewport: TimelineViewport) -> some View {
        // Items a little beyond the edges still draw, so a label's text can
        // run in from offscreen.
        let margin = 300 / viewport.pointsPerSecond
        let visible = lane.content.placed.filter {
            $0.end >= viewport.start - margin && $0.start <= viewport.end + margin
        }
        return LaneLayout {
            Canvas { context, size in
                lane.speedLimits?.draw(in: context, size: size, viewport: viewport)
                // Segment joins, faintly, down every lane.
                for start in segmentStarts.dropFirst() {
                    let x = viewport.x(atSeconds: start)
                    context.fill(
                        Path(CGRect(x: x, y: 0, width: 1, height: size.height)),
                        with: .color(.purple.opacity(0.35)))
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                model.selection = nil
                model.seek(to: viewport.seconds(atX: location.x))
            }
            // Alongside the single click rather than instead of it, so a
            // click moves the playhead without waiting to see if another
            // follows; by the second click, the playhead's already there.
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { value in
                    guard placement != nil else { return }
                    model.seek(to: viewport.seconds(atX: value.location.x))
                    actions.addAtPlayhead(lane.id)
                }
            )
            .contextMenu {
                if lane.speedLimits != nil {
                    Menu("Add Change at Playhead") {
                        limitButtons { actions.addLimitChange($0) }
                    }
                    Menu("Set Limit at Playhead") {
                        limitButtons { actions.setStretchLimit($0) }
                    }
                } else {
                    Button("Add \(lane.itemName) at Playhead", systemImage: "plus") {
                        actions.addAtPlayhead(lane.id)
                    }
                    .disabled(placement == nil)
                }
            }
            .layoutValue(key: LaneLayout.FillsLane.self, value: true)
            ForEach(visible) { item in
                itemView(item, lane: lane, viewport: viewport)
            }
            if let ghost = ghost(in: lane) {
                TimelineItemView(
                    item: ghost.item, colour: lane.colour, viewport: viewport,
                    style: ghost.isValid ? .ghost : .invalid)
                    .allowsHitTesting(false)
                    .positioned(at: TimelineItemView.origin(of: ghost.item, in: viewport))
            }
        }
        .coordinateSpace(.named(laneSpace(lane)))
        .frame(width: viewport.width, height: Self.laneHeight)
        .accessibilityIdentifier("timeline-lane-\(lane.id)")
    }

    private func laneSpace(_ lane: TimelineLane) -> String { "timeline-lane-\(lane.id)" }

    private func itemView(
        _ item: TimelineLaneItem, lane: TimelineLane, viewport: TimelineViewport
    ) -> some View {
        let isDragged = model.drag?.id == item.id
        return TimelineItemView(
            item: item, colour: lane.colour, viewport: viewport,
            style: isDragged ? .dimmed : model.selection == item.id ? .selected : .normal
        )
        .onTapGesture {
            model.selection = item.id
            model.seek(to: item.keyTime)
        }
        .simultaneousGesture(
            TapGesture(count: 2).onEnded { actions.edit(item.id) })
        .gesture(dragGesture(item, part: .whole, lane: lane))
        .overlay {
            if item.isWindow, !item.isPoint {
                HStack(spacing: 0) {
                    resizeHandle(item, part: .start, lane: lane)
                    Spacer(minLength: 0)
                    resizeHandle(item, part: .end, lane: lane)
                }
            }
        }
        .contextMenu {
            if lane.speedLimits != nil {
                Menu("Set Limit") {
                    limitButtons { actions.setLimit(item.id, $0) }
                }
                Button("Move to Playhead", systemImage: "arrow.right.to.line") {
                    actions.moveToPlayhead(item.id, .whole)
                }
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) {
                    actions.delete(item.id)
                }
            } else {
                itemMenu(item)
            }
        }
        .positioned(at: TimelineItemView.origin(of: item, in: viewport))
    }

    /// A button per limit that can be set, and one for none known.
    @ViewBuilder private func limitButtons(_ choose: @escaping (Int?) -> Void) -> some View {
        ForEach(SpeedLimitProfile.allowedLimits, id: \.self) { limit in
            Button("\(limit) mph") { choose(limit) }
        }
        Button("No Limit Known") { choose(nil) }
    }

    /// The context menu of an item on any lane but speed limits.
    @ViewBuilder private func itemMenu(_ item: TimelineLaneItem) -> some View {
        Button("Edit\u{2026}", systemImage: "pencil") { actions.edit(item.id) }
        if item.isWindow {
            Button("Start at Playhead", systemImage: "arrow.right.to.line") {
                actions.moveToPlayhead(item.id, .start)
            }
            .disabled(placement == nil)
            Button("End at Playhead", systemImage: "arrow.left.to.line") {
                actions.moveToPlayhead(item.id, .end)
            }
            .disabled(placement == nil)
        } else {
            Button("Move to Playhead", systemImage: "arrow.right.to.line") {
                actions.moveToPlayhead(item.id, .whole)
            }
            .disabled(placement == nil)
        }
        Divider()
        Button("Delete\u{2026}", systemImage: "trash", role: .destructive) {
            actions.delete(item.id)
        }
    }

    /// A strip at one end of a window, for dragging just that end.
    private func resizeHandle(
        _ item: TimelineLaneItem, part: TimelineDragPart, lane: TimelineLane
    ) -> some View {
        Color.clear
            .frame(width: 7)
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: part == .start ? .leading : .trailing))
            .gesture(dragGesture(item, part: part, lane: lane))
            .help(part == .start ? "Drag to move the start" : "Drag to move the end")
    }

    /// Drags `part` of `item` along its lane, by however far the pointer
    /// has moved since the drag began.
    private func dragGesture(
        _ item: TimelineLaneItem, part: TimelineDragPart, lane: TimelineLane
    ) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(laneSpace(lane)))
            .onChanged { value in
                guard let placement, let viewport = model.viewport else { return }
                let shift =
                    viewport.seconds(atX: value.location.x)
                    - viewport.seconds(atX: value.startLocation.x)
                model.drag(
                    item.id, part: part, from: item.anchors(for: part), by: shift,
                    on: placement)
            }
            .onEnded { _ in actions.drop() }
    }

    /// Where the item being dragged in `lane` would land: valid, or in red
    /// where it can't be dropped (off the track, ambiguous, or breaking the
    /// lane's rules - see `dragProblem`). Until the first landing's worked
    /// out, it follows the pointer.
    private func ghost(in lane: TimelineLane) -> (item: TimelineLaneItem, isValid: Bool)? {
        guard let drag = model.drag,
            let item = lane.content.placed.first(where: { $0.id == drag.id })
        else { return nil }
        switch drag.landing?.result {
        case .success(let landed):
            return (item.dragged(drag.part, to: landed.times), dragProblem == nil)
        case .failure:
            let shift = drag.landing?.shift ?? drag.shift
            return (item.dragged(drag.part, to: drag.originals.map { $0 + shift }), false)
        case nil:
            return (item.dragged(drag.part, to: drag.originals.map { $0 + drag.shift }), true)
        }
    }

    private func playhead(_ viewport: TimelineViewport) -> some View {
        let x = viewport.x(atSeconds: model.playheadSeconds)
        return ZStack(alignment: .top) {
            Rectangle()
                .fill(.red)
                .frame(width: 1.5)
            Path { path in
                path.move(to: CGPoint(x: 0, y: 0))
                path.addLine(to: CGPoint(x: 11, y: 0))
                path.addLine(to: CGPoint(x: 5.5, y: 8))
                path.closeSubpath()
            }
            .fill(.red)
            .frame(width: 11, height: 8)
        }
        .frame(width: 11)
        .offset(x: x - 5.5)
        .allowsHitTesting(false)
        .opacity((-6...viewport.width + 6).contains(x) ? 1 : 0)
        .accessibilityIdentifier("timeline-playhead")
    }

    // MARK: - Scrolling and zooming

    private func handle(_ event: ScrollEventCatcher.Event) {
        switch event {
        case .scroll(let deltaX, let deltaY, let isPrecise, let zooms, let x):
            if zooms {
                model.zoom(by: exp((isPrecise ? deltaY : deltaY * 8) * 0.01), anchorX: x)
            } else {
                // Sideways swipes move along the drive with the fingers; a
                // mouse wheel's up and down does too.
                let delta = abs(deltaX) >= abs(deltaY) ? deltaX : deltaY
                model.scroll(by: -delta * (isPrecise ? 1 : 8))
            }
        case .magnify(let magnification, let x):
            model.zoom(by: 1 + magnification, anchorX: x)
        }
    }
}

/// One item on a lane: a bar for a span, a diamond with its title beside
/// it for a point.
struct TimelineItemView: View {
    enum Style {
        case normal, selected
        /// Being dragged: its old place, faintly.
        case dimmed
        /// Where a drag would land it, or (`invalid`) where it can't go.
        case ghost, invalid
    }

    let item: TimelineLaneItem
    let colour: Color
    let viewport: TimelineViewport
    let style: Style

    private var isSelected: Bool { style == .selected }

    var body: some View {
        Group {
            if item.isPoint { point } else { span }
        }
        .contentShape(Rectangle())
        .opacity(style == .dimmed ? 0.35 : 1)
        .help(item.warning.map { "\(item.detail)\n\u{26A0}\u{FE0E} \($0)" } ?? item.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(identifier)
    }

    /// Where `item`'s top-leading corner sits in its lane, for
    /// `positioned(at:)`, applied by the lane outside its gestures.
    static func origin(of item: TimelineLaneItem, in viewport: TimelineViewport) -> CGPoint {
        if item.isPoint {
            CGPoint(
                x: viewport.x(atSeconds: item.start) - 6.5,
                y: (TimelineLanes.laneHeight - 13) / 2)
        } else {
            CGPoint(x: viewport.x(atSeconds: item.start), y: 6)
        }
    }

    private var identifier: String {
        switch item.id {
        case .annotation(let id): "timeline-item-annotation-\(id)"
        case .routeMapLabel(let id): "timeline-item-route-map-label-\(id)"
        case .cameraOverride(let id): "timeline-item-camera-override-\(id)"
        case .chapter(let id): "timeline-item-chapter-\(id)"
        case .speedLimitChange(let id): "timeline-item-speed-limit-change-\(id)"
        }
    }

    private var tint: Color {
        switch style {
        case .invalid: .red
        case .ghost: colour
        default: item.warning == nil ? colour : .orange
        }
    }

    /// The outline: the accent colour when selected, dashed for a ghost.
    private var outline: (colour: Color, style: StrokeStyle) {
        switch style {
        case .selected: (.accentColor, StrokeStyle(lineWidth: 2))
        case .ghost, .invalid: (tint, StrokeStyle(lineWidth: 2, dash: [4, 3]))
        default: (tint, StrokeStyle(lineWidth: 1))
        }
    }

    private var title: some View {
        HStack(spacing: 3) {
            if item.warning != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            Text(item.title)
        }
        .font(.appCaption)
        .lineLimit(1)
    }

    private var span: some View {
        let startX = viewport.x(atSeconds: item.start)
        let width = max(viewport.x(atSeconds: item.end) - startX, 6)
        return RoundedRectangle(cornerRadius: 4)
            .fill(tint.opacity(style == .ghost || style == .invalid ? 0.15 : 0.3))
            .strokeBorder(outline.colour, style: outline.style)
            .overlay(alignment: .leading) {
                if width > 30 {
                    title
                        .padding(.horizontal, 5)
                }
            }
            .frame(width: width, height: TimelineLanes.laneHeight - 12)
    }

    private var point: some View {
        HStack(spacing: 4) {
            Rectangle()
                .fill(tint)
                .frame(width: 9, height: 9)
                .rotationEffect(.degrees(45))
                .overlay {
                    if style != .normal, style != .dimmed {
                        Rectangle()
                            .strokeBorder(outline.colour, style: outline.style)
                            .frame(width: 13, height: 13)
                            .rotationEffect(.degrees(45))
                    }
                }
                .frame(width: 13, height: 13)
            title
                .padding(.horizontal, 3)
                .background(
                    isSelected ? Color.accentColor.opacity(0.2) : .clear,
                    in: RoundedRectangle(cornerRadius: 3))
        }
        .fixedSize()
    }
}

extension View {
    /// Puts the view's top-leading corner at `origin` in a `LaneLayout`.
    fileprivate func positioned(at origin: CGPoint) -> some View {
        layoutValue(key: LaneLayout.Origin.self, value: origin)
    }
}

/// A lane's contents: each item placed with its top-leading corner at its
/// own `Origin`, at its own size, and the background (`FillsLane`) across
/// the whole lane. The lane is always exactly the size it's offered.
///
/// Items are laid out, not offset, so they're clicked, dragged, and hovered
/// where they're drawn. A ZStack placed by alignment guides did that too,
/// but sized itself to enclose items running off the leading edge, which
/// then slid every item in the lane along by however far that one ran off.
private struct LaneLayout: Layout {
    struct Origin: LayoutValueKey {
        static let defaultValue = CGPoint.zero
    }

    struct FillsLane: LayoutValueKey {
        static let defaultValue = false
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize
    {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        for subview in subviews {
            if subview[FillsLane.self] {
                subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
            } else {
                let origin = subview[Origin.self]
                subview.place(
                    at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                    anchor: .topLeading, proposal: .unspecified)
            }
        }
    }
}

/// Catches scroll-wheel and pinch events over the view it's behind - which
/// SwiftUI has no modifier for on macOS - without taking its clicks.
private struct ScrollEventCatcher: NSViewRepresentable {
    enum Event {
        /// `zooms` when ⌘ or ⌥ is held; `x` is where the pointer is, in the
        /// view.
        case scroll(deltaX: Double, deltaY: Double, isPrecise: Bool, zooms: Bool, x: Double)
        case magnify(Double, x: Double)
    }

    let handler: (Event) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.handler = handler
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.handler = handler
    }

    final class CatcherView: NSView {
        var handler: ((Event) -> Void)?
        private var monitor: Any?

        // Clicks go to the views in front.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) {
                [weak self] event in
                // Local monitors run on the main thread, as the event is
                // dispatched, so the event never actually crosses threads.
                nonisolated(unsafe) let event = event
                let handled = MainActor.assumeIsolated {
                    self?.handle(event) ?? false
                }
                return handled ? nil : event
            }
        }

        /// Handles `event` if it's over this view; whether it did.
        private func handle(_ event: NSEvent) -> Bool {
            guard event.window === window, let handler else { return false }
            let point = convert(event.locationInWindow, from: nil)
            guard bounds.contains(point) else { return false }
            switch event.type {
            case .scrollWheel:
                handler(
                    .scroll(
                        deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                        isPrecise: event.hasPreciseScrollingDeltas,
                        zooms: !event.modifierFlags.intersection([.command, .option]).isEmpty,
                        x: point.x))
            case .magnify:
                handler(.magnify(event.magnification, x: point.x))
            default:
                return false
            }
            return true
        }
    }
}

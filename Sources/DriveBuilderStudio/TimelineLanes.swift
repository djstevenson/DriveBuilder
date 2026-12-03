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

    var isPoint: Bool { start == end }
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
    let colour: Color
    let content: TimelineLaneContent
}

/// The timeline below the player: a ruler and a row per lane, each with its
/// name alongside, and the playhead across them all. Click or drag the
/// ruler to move the playhead; click a lane to move it there, or an item to
/// select it; scroll sideways to move along the drive, and pinch (or
/// ⌘-scroll) to zoom.
struct TimelineLanes: View {
    @Bindable var model: TimelineModel
    let lanes: [TimelineLane]
    let segmentStarts: [Double]

    static let headerWidth = 180.0
    static let rulerHeight = 26.0
    static let laneHeight = 40.0

    var body: some View {
        HStack(spacing: 0) {
            headers
                .frame(width: Self.headerWidth)
            Divider()
            tracks
        }
        .frame(height: Self.rulerHeight + Double(lanes.count) * (Self.laneHeight + 1))
    }

    // MARK: - Lane names

    private var headers: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: Self.rulerHeight)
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
        ZStack(alignment: .topLeading) {
            if let viewport = model.viewport {
                VStack(spacing: 0) {
                    ruler(viewport)
                    ForEach(lanes) { lane in
                        Divider()
                        laneRow(lane, viewport: viewport)
                    }
                }
                playhead(viewport)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .background {
            ScrollEventCatcher { event in
                handle(event)
            }
        }
        .onGeometryChange(for: Double.self) { $0.size.width } action: { width in
            model.layOut(width: width)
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

    private func laneRow(_ lane: TimelineLane, viewport: TimelineViewport) -> some View {
        // Items a little beyond the edges still draw, so a label's text can
        // run in from offscreen.
        let margin = 300 / viewport.pointsPerSecond
        let visible = lane.content.placed.filter {
            $0.end >= viewport.start - margin && $0.start <= viewport.end + margin
        }
        return ZStack(alignment: .topLeading) {
            Canvas { context, size in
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
            ForEach(visible) { item in
                TimelineItemView(
                    item: item, colour: lane.colour, viewport: viewport,
                    isSelected: model.selection == item.id
                ) {
                    model.selection = item.id
                    model.seek(to: item.keyTime)
                }
            }
        }
        .frame(height: Self.laneHeight)
        .accessibilityIdentifier("timeline-lane-\(lane.id)")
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
private struct TimelineItemView: View {
    let item: TimelineLaneItem
    let colour: Color
    let viewport: TimelineViewport
    let isSelected: Bool
    let select: () -> Void

    var body: some View {
        Group {
            if item.isPoint { point } else { span }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .help(item.warning.map { "\(item.detail)\n\u{26A0}\u{FE0E} \($0)" } ?? item.detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(identifier)
    }

    private var identifier: String {
        switch item.id {
        case .annotation(let id): "timeline-item-annotation-\(id)"
        case .routeMapLabel(let id): "timeline-item-route-map-label-\(id)"
        }
    }

    private var tint: Color { item.warning == nil ? colour : .orange }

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
            .fill(tint.opacity(0.3))
            .strokeBorder(isSelected ? Color.accentColor : tint, lineWidth: isSelected ? 2 : 1)
            .overlay(alignment: .leading) {
                if width > 30 {
                    title
                        .padding(.horizontal, 5)
                }
            }
            .frame(width: width, height: TimelineLanes.laneHeight - 12)
            .offset(x: startX, y: 6)
    }

    private var point: some View {
        let x = viewport.x(atSeconds: item.start)
        return HStack(spacing: 4) {
            Rectangle()
                .fill(tint)
                .frame(width: 9, height: 9)
                .rotationEffect(.degrees(45))
                .overlay {
                    if isSelected {
                        Rectangle()
                            .strokeBorder(Color.accentColor, lineWidth: 2)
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
        .offset(x: x - 6.5, y: (TimelineLanes.laneHeight - 13) / 2)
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

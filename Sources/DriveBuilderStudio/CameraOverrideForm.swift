import DriveBuilder
import SwiftUI

extension CameraOverride.Camera {
    /// The picker and list name.
    var displayName: String {
        switch self {
        case .rear: "Rear"
        case .left: "Left"
        case .right: "Right"
        }
    }
}

extension JourneyPlacement {
    /// When the track passes `start` and `end`, in drive seconds; nil if
    /// either can't be placed.
    func cameraWindow(from start: TrackLocation, to end: TrackLocation)
        -> (start: Double, end: Double)?
    {
        guard case .success(let opens) = place(start), case .success(let closes) = place(end)
        else { return nil }
        return (opens.driveSeconds, closes.driveSeconds)
    }

    /// Why a `camera` window from `start` to `end` drive seconds can't be
    /// rendered alongside the journey's `others`, as a message; nil if it
    /// can. Shared by the form and the timeline's camera lane.
    func cameraWindowMessage(
        camera: CameraOverride.Camera, from start: Double, to end: Double,
        others: [CameraOverride]
    ) -> String? {
        let placed = others.compactMap { other in
            cameraWindow(from: other.startLocation, to: other.endLocation).map { (other, $0) }
        }
        guard
            let problem = cameraWindowProblem(
                camera: camera, from: start, to: end,
                others: placed.map { window in
                    window.1.start...max(window.1.start, window.1.end)
                })
        else { return nil }
        let name = camera.displayName.lowercased()
        switch problem {
        case .noSuchCamera:
            return "This journey has no \(name) camera: set its offset in a segment first."
        case .crossesJoin(let segment):
            return "Runs across the join between segments \(segment + 1) and \(segment + 2): "
                + "split it into a view for each segment."
        case .segmentLacksCamera(let segment):
            return "Segment \(segment + 1) has no \(name) camera: set its offset in that "
                + "segment first."
        case .endsBeforeStart:
            return "The track reaches the end location before the start location."
        case .tooShort:
            return "Too short: a secondary camera selection needs at least "
                + "\(CameraOverride.minimumDuration.formatted()) s for the camera to push "
                + "in, its label to appear, and the camera to push back out."
        case .overlaps(let index):
            let other = placed[index].0
            return "Overlaps the \(other.camera.displayName.lowercased()) view from "
                + "\(caption(for: other.startLocation)); only one camera can fill the slot "
                + "at a time."
        }
    }
}

/// The sheet for authoring a camera-slot override: a window during which
/// the slot shows another camera (or the rear view with its own label).
/// Creates a new override, or edits `cameraOverride` when one is passed.
struct CameraOverrideForm: View {
    @Environment(\.dismiss) private var dismiss

    let journey: JourneySummary
    /// Saves the window, undoably.
    let editor: JourneyEditor
    /// The override being edited; nil means the form creates a new one.
    let cameraOverride: CameraOverride?
    /// The journey's other overrides, to catch overlaps before saving.
    let otherOverrides: [CameraOverride]
    /// The journey's track, to show when the window opens and closes and
    /// check its length and overlaps; nil while loading.
    let placement: JourneyPlacement?
    /// Runs after a successful save, so the list re-reads the database.
    let onSave: () -> Void

    @State private var camera: CameraOverride.Camera
    @State private var startText: String
    @State private var endText: String
    @State private var labelText: String
    @State private var isSaving = false
    @State private var saveError: String?

    /// `initialStart` and `initialEnd` fill in a new window's locations
    /// (from the timeline, say).
    init(
        journey: JourneySummary, editor: JourneyEditor, cameraOverride: CameraOverride? = nil,
        initialStart: TrackLocation? = nil, initialEnd: TrackLocation? = nil,
        otherOverrides: [CameraOverride], placement: JourneyPlacement?,
        onSave: @escaping () -> Void
    ) {
        self.journey = journey
        self.editor = editor
        self.cameraOverride = cameraOverride
        self.otherOverrides = otherOverrides.filter { $0.id != cameraOverride?.id }
        self.placement = placement
        self.onSave = onSave
        _camera = State(initialValue: cameraOverride?.camera ?? .left)
        _startText = State(
            initialValue: (cameraOverride?.startLocation ?? initialStart)?.text ?? "")
        _endText = State(initialValue: (cameraOverride?.endLocation ?? initialEnd)?.text ?? "")
        _labelText = State(initialValue: cameraOverride?.label ?? "")
    }

    private var start: TrackLocation? { TrackLocation(parsing: startText) }
    private var end: TrackLocation? { TrackLocation(parsing: endText) }

    /// Blank means the camera's default label, stored as NULL.
    private var label: String? {
        let trimmed = labelText.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Why the current values can't be saved, if they can't; nil when valid.
    /// A location that doesn't parse or place just disables Add/Save, its
    /// field saying why. Order, length, and overlaps go by when the track
    /// passes the locations, so they wait for the track to load.
    private var problem: String? {
        guard let placement else { return nil }
        guard let start, let end, let window = placement.cameraWindow(from: start, to: end)
        else {
            return placement.hasCamera(camera)
                ? nil
                : placement.cameraWindowMessage(
                    camera: camera, from: 0, to: 0, others: [])
        }
        return placement.cameraWindowMessage(
            camera: camera, from: window.start, to: window.end, others: otherOverrides)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(
                cameraOverride == nil
                    ? "New secondary camera selection" : "Edit secondary camera selection")
                .font(.appHeadline)
            Form {
                Picker("Camera", selection: $camera) {
                    ForEach(CameraOverride.Camera.allCases, id: \.self) { camera in
                        Text(camera.displayName).tag(camera)
                    }
                }
                .pickerStyle(.menu)
                .help("Which camera fills the slot during this window")
                LocationField(
                    title: "Start location", text: $startText,
                    help: "Where the journey is as this camera pushes in: latitude, longitude, "
                        + "as copied from a map",
                    placement: placement, identifier: "camera-view-start")
                LocationField(
                    title: "End location", text: $endText,
                    help: "Where the journey is as the slot returns to the rear view",
                    placement: placement, identifier: "camera-view-end")
                TextField("Label", text: $labelText, prompt: Text(camera.defaultLabel))
                    .help("The slot's label during this window; blank for \u{201C}\(camera.defaultLabel)\u{201D}")
            }
            if let message = problem ?? saveError {
                Text(message)
                    .font(.appCallout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button(cameraOverride == nil ? "Add" : "Save") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    !isPlaceable(startText, on: placement) || !isPlaceable(endText, on: placement)
                        || problem != nil || isSaving)
            }
        }
        .padding()
        .frame(width: 520)
    }

    private func save() {
        guard let start, let end, problem == nil else { return }
        isSaving = true
        saveError = nil
        Task {
            do {
                let record = JourneyEditor.Record.cameraOverride(
                    journeyID: journey.id, camera: camera, start: start, end: end, label: label)
                if let cameraOverride {
                    try await editor.update(
                        id: cameraOverride.id, from: .init(cameraOverride), to: record,
                        named: "Edit Camera Selection")
                } else {
                    try await editor.add(record, named: "Add Camera Selection")
                }
                onSave()
                dismiss()
            } catch {
                saveError = String(describing: error)
                isSaving = false
            }
        }
    }
}

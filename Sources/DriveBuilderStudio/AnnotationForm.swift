import DriveBuilder
import SwiftUI

/// The sheet for authoring an annotation banner: the output movie's name,
/// the text that scrolls across it, and the location the journey should
/// reach as the banner finishes. Creates a new annotation, or edits
/// `annotation` when one is passed.
struct AnnotationForm: View {
    @Environment(\.dismiss) private var dismiss

    let journey: JourneySummary
    let databasePath: String
    /// The annotation being edited; nil means the form creates a new one.
    let annotation: Annotation?
    /// The journey's track, to show when the banner finishes; nil while
    /// loading.
    let placement: JourneyPlacement?
    /// Runs after a successful save, so the annotations list re-reads the
    /// database.
    let onSave: () -> Void

    @State private var video: String
    @State private var text: String
    @State private var locationText: String
    @State private var isSaving = false
    @State private var saveError: String?

    /// `initialLocation` fills in a new annotation's end location (the
    /// timeline's playhead, say).
    init(
        journey: JourneySummary, databasePath: String, annotation: Annotation? = nil,
        initialLocation: TrackLocation? = nil, placement: JourneyPlacement?,
        onSave: @escaping () -> Void
    ) {
        self.journey = journey
        self.databasePath = databasePath
        self.annotation = annotation
        self.placement = placement
        self.onSave = onSave
        _video = State(initialValue: annotation?.video ?? "")
        _text = State(initialValue: annotation?.text ?? "")
        _locationText = State(
            initialValue: (annotation?.endLocation ?? initialLocation)?.text ?? "")
    }

    /// The end location, pasted ("51.0712, -1.7983") or as displayed.
    private var endLocation: TrackLocation? {
        TrackLocation(parsing: locationText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(annotation == nil ? "New Annotation" : "Edit Annotation")
                .font(.appHeadline)
            Form {
                TextField("Video name", text: $video, prompt: Text("e.g. A27 On"))
                    .help("Names the output movie: output/<name>.mov")
                TextField("Text", text: $text, axis: .vertical)
                    .lineLimit(3...6)
                    .help("What scrolls across the banner; line breaks become spaces")
                LocationField(
                    title: "End location", text: $locationText,
                    help: "Where the journey should be as the banner finishes: latitude, "
                        + "longitude, as copied from a map",
                    placement: placement, identifier: "annotation-end")
            }
            if let timingProblem {
                Label(timingProblem, systemImage: "exclamationmark.triangle")
                    .font(.appCallout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("annotation-timing-problem")
            }
            if let saveError {
                Text(saveError)
                    .font(.appCallout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                Button(annotation == nil ? "Add" : "Save") {
                    save()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid || isSaving)
            }
        }
        .padding()
        .frame(width: 520)
    }

    /// A warning, not a block on saving: the banner would start before the
    /// drive, so the final render will refuse it until it's moved or
    /// shortened.
    private var timingProblem: String? {
        guard let placement, let endLocation,
            case .success(let placed) = placement.place(endLocation)
        else { return nil }
        return placement.annotationTimingProblem(
            name: nil, text: text, finishingAt: placed)?.description
    }

    /// The video name becomes a file name, so it can't be empty or contain
    /// a path separator; the text must have something to scroll; the track
    /// must pass the end location exactly once.
    private var isValid: Bool {
        let name = video.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains("/") else { return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return isPlaceable(locationText, on: placement)
    }

    private func save() {
        guard let endLocation else { return }
        isSaving = true
        saveError = nil
        let name = video.trimmingCharacters(in: .whitespaces)
        Task {
            do {
                let library = JourneyLibrary(databasePath: databasePath)
                if let annotation {
                    try await library.updateAnnotation(
                        id: annotation.id, video: name, text: text, endLocation: endLocation)
                } else {
                    try await library.addAnnotation(
                        journeyID: journey.id, video: name, text: text, endLocation: endLocation)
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

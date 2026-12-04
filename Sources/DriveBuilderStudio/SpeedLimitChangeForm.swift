import DriveBuilder
import SwiftUI

/// The sheet for adding a speed-limit change at a point on the timeline:
/// which limit applies from there until the next change.
struct SpeedLimitChangeForm: View {
    @Environment(\.dismiss) private var dismiss

    /// The limit in force there now.
    let current: Int?
    /// When the change would be, as the transport shows it.
    let when: String
    /// Makes the change; returns why it couldn't, if it couldn't.
    let add: (Int?) async -> String?

    @State private var limit: Int?
    @State private var error: String?
    @State private var isSaving = false

    init(current: Int?, when: String, add: @escaping (Int?) async -> String?) {
        self.current = current
        self.when = when
        self.add = add
        // Offers the first limit that would change anything.
        _limit = State(
            initialValue: SpeedLimitProfile.allowedLimits.first { $0 != current } ?? 30)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Speed Limit Change")
                .font(.appHeadline)
            Text("At \(when), the limit is \(TimelineSection.limitText(current)). From there until the next change:")
                .font(.appCallout)
                .foregroundStyle(.secondary)
            Picker("Limit", selection: $limit) {
                ForEach(SpeedLimitProfile.allowedLimits, id: \.self) { limit in
                    Text("\(limit)").tag(Optional(limit))
                }
                Text("?").tag(Int?.none)
                    .help("No limit known")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("speed-limit-change-limit")
            if let error {
                Text(error)
                    .font(.appCallout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Add") {
                    isSaving = true
                    Task {
                        error = await add(limit)
                        isSaving = false
                        if error == nil { dismiss() }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(limit == current || isSaving)
            }
        }
        .padding()
        .frame(width: 420)
    }
}

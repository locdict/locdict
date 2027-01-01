import LocDictCore
import SwiftUI

/// The frame of one settings area: grouped form in the common width, as high as its contents, up
/// to a height that fits every Mac. Beyond that it scrolls.
struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HeightLimit(maximum: 700) {
            Form { content }.formStyle(.grouped)
        }
        .frame(width: 560)
    }
}

/// Gives a view the height it wants, but not more than `maximum`.
private struct HeightLimit: Layout {
    var maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? size.width, height: min(size.height, maximum))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// First row of every settings area while a change is not on disk.
struct UnsavedWarning: View {
    let model: AppModel

    var body: some View {
        if model.hasUnsavedChanges {
            Section {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Your last change could not be saved.")
                        Text("It stays in effect until the app quits. A removed access would work again after the next start.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Button("Try Again") { model.actions.retrySaving() }
                }
            }
        }
    }
}

/// Label of a setting with one line of explanation below it.
struct ExplainedLabel: View {
    let title: LocalizedStringKey
    let explanation: LocalizedStringKey

    init(_ title: LocalizedStringKey, _ explanation: LocalizedStringKey) {
        self.title = title
        self.explanation = explanation
    }

    var body: some View {
        // Two texts in the label of a form control: the form shows the second one small and grey.
        Text(title)
        Text(explanation)
    }
}

extension AppModel {
    /// A setting for a control. Changes are stored and take effect at once.
    func binding<Value>(_ setting: WritableKeyPath<AppSettings, Value> & Sendable) -> Binding<Value> {
        Binding(
            get: { self.settings[keyPath: setting] },
            set: { value in self.change { $0[keyPath: setting] = value } }
        )
    }

    /// The model in use, by the same rule as the workflow: see `selectedModel`.
    var modelInUse: EngineID { selectedModel }
}

/// Said while the previous app is running as well, wherever the dictation key is chosen or tried.
/// Nothing is broken, so this is a note, not a warning.
struct PreviousAppNote: View {
    var body: some View {
        Section {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Another app named LocDict is running.")
                    Text("If both use the same dictation key, both record.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

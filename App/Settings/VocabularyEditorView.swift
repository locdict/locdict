import AppKit
import LocDictCore
import SwiftUI

/// The whole word list as text, to read and to edit inside the app.
///
/// It shows what the file holds at this moment and writes it back itself. Another program, with
/// its own and possibly older copy of the list, is not involved.
struct VocabularyEditorView: View {
    /// The stored list, or `nil` when it cannot be read at the moment.
    let load: @MainActor () async -> String?
    /// Stores the edited list. `false` when that failed.
    let save: @MainActor (String) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var text: String
    @State private var state: ListState
    @State private var isSaving = false
    @State private var saveFailed = false

    private enum ListState { case loading, ready, unreadable }

    /// - Parameter text: The list, where it is known already and need not be loaded.
    init(
        text: String? = nil,
        load: @escaping @MainActor () async -> String? = { "" },
        save: @escaping @MainActor (String) async -> Bool = { _ in true }
    ) {
        self.load = load
        self.save = save
        _text = State(initialValue: text ?? "")
        _state = State(initialValue: text == nil ? .loading : .ready)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Word list").font(.headline)
                Text("One entry per line: wrong => right. A line that starts with # is a note.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            // Not while it is being saved: what was typed then would be gone with the window.
            PlainTextEditor(
                text: $text,
                isEditable: state == .ready && !isSaving,
                name: String(localized: LocalizedStringResource("Word list", locale: locale)))
                .frame(height: 320)
            status
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button("Save") {
                    isSaving = true
                    Task {
                        if await save(text) {
                            dismiss()
                        } else {
                            saveFailed = true
                            isSaving = false
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(state != .ready || isSaving)
            }
        }
        .padding(20)
        .frame(width: 540)
        .fixedSize()
        // The message about a failed save belongs to that attempt, not to what is typed after it.
        .onChange(of: text) { saveFailed = false }
        .task {
            guard state == .loading else { return }
            if let stored = await load() {
                text = stored
                state = .ready
            } else {
                // Never shown as an empty list: saving that would write over the real one.
                state = .unreadable
            }
        }
    }

    @ViewBuilder private var status: some View {
        let problems = Vocabulary.malformedLines(in: text).count
        switch state {
        case .loading:
            Text(verbatim: " ")
        case .unreadable:
            StateLabel("The list cannot be read at the moment.", isGood: false)
        case .ready where saveFailed:
            StateLabel("The list could not be changed.", isGood: false)
        case .ready where problems > 0:
            StateLabel(
                "\(problems) lines of the list are not understood. Every line needs the form WRONG => RIGHT.",
                isGood: false)
        case .ready:
            Text("Entries: \(Vocabulary(parsing: text).rules.count)").foregroundStyle(.secondary)
        }
    }
}

/// A plain text field of several lines that leaves every character as it was typed.
///
/// The list holds deliberately wrong spellings. So nothing here corrects, completes or replaces
/// text, and quotes and dashes stay plain. SwiftUI's own editor cannot switch all of that off.
private struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    let isEditable: Bool
    /// What VoiceOver calls the field. Set on the text itself: a name given to this view would
    /// land on the scroll area around it.
    let name: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textContainerInset = NSSize(width: 4, height: 6)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        // The gray suggestion while typing has a switch of its own.
        view.inlinePredictionType = .no
        view.isAutomaticDataDetectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        view.isEditable = isEditable
        view.setAccessibilityLabel(name)
        // Only what came from outside: setting the text again would move the cursor to the end.
        // And never in the middle of a character that is still being typed (dead keys).
        if view.string != text, !view.hasMarkedText() { view.string = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }

        // The Escape key would offer word completions here. It does nothing instead: it must
        // not close the window and throw the edits away either.
        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            selector == #selector(NSResponder.cancelOperation(_:))
        }
    }
}

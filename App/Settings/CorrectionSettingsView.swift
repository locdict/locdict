import AppKit
import LocDictCore
import SwiftUI
import UniformTypeIdentifiers

/// What happens to the recognized text before it is inserted.
struct CorrectionSettingsView: View {
    let model: AppModel

    @State private var addsEntry = false
    @State private var editsList = false

    var body: some View {
        SettingsForm {
            UnsavedWarning(model: model)
            Section {
                Toggle(isOn: model.binding(\.useVocabulary)) {
                    ExplainedLabel("Correct technical terms", "Replaces misheard words using your own list.")
                }
                LabeledContent("Word list") {
                    HStack(spacing: 12) {
                        Button("Add Entry…") { addsEntry = true }
                        Button("Edit List…") { editsList = true }
                    }
                }
                LabeledContent {
                    Button("Import List…") { chooseList() }
                } label: {
                    ExplainedLabel(
                        "Entries from a file",
                        "Only adds what is missing; your own entries stay as they are.\nOne entry per line: wrong => right")
                }
                if let change = model.vocabularyChange {
                    VocabularyChangeRow(change: change)
                }
                if model.vocabularyProblems > 0 {
                    StateLabel(
                        "\(model.vocabularyProblems) lines of the list are not understood. Every line needs the form WRONG => RIGHT.",
                        isGood: false)
                }
            }

            Section {
                Picker(selection: model.binding(\.correction)) {
                    Text("Off").tag(CorrectionLevel.off)
                    Text("Light").tag(CorrectionLevel.corrected)
                    Text("Thorough").tag(CorrectionLevel.tidy)
                } label: {
                    // Not "correction": that word made people expect an AI that rewrites the text.
                    ExplainedLabel("Clean up text", levelExplanation)
                }
                Toggle(isOn: model.binding(\.adaptToContext)) {
                    ExplainedLabel(
                        "Adapt text to its surroundings",
                        "Matches capitalization and spaces to the text at the cursor.")
                }
            }
        }
        // The result belongs to what was just done, not to the next visit.
        .onDisappear { model.vocabularyChange = nil }
        // The file can also be changed outside the app: looked at when the user comes back.
        .onAppear { model.actions.checkVocabulary() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.actions.checkVocabulary()
        }
        .onChange(of: model.vocabularyChange) { model.actions.checkVocabulary() }
        .sheet(isPresented: $addsEntry) {
            AddEntryView { heard, written in
                model.vocabularyChange = nil
                model.actions.addVocabularyRule(heard, written)
            }
        }
        .sheet(isPresented: $editsList) {
            VocabularyEditorView(load: model.actions.vocabularyText) { text in
                guard await model.actions.saveVocabulary(text) else { return false }
                // What an earlier change reported is no longer about this list.
                model.vocabularyChange = nil
                model.actions.checkVocabulary()
                return true
            }
        }
    }

    /// Lets the user choose one text file and adds its entries to the list.
    private func chooseList() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let read = { (response: NSApplication.ModalResponse) in
            guard response == .OK, let file = panel.url else { return }
            model.vocabularyChange = nil
            model.actions.importVocabulary(file)
        }
        if let window = NSApplication.shared.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: read)
        } else {
            panel.begin(completionHandler: read)
        }
    }

    private var levelExplanation: LocalizedStringKey {
        switch model.settings.correction {
        case .off: "The text stays as it was recognized."
        case .corrected: "Fixed rules, no AI: spaces, capital letter at the start, final period. The words stay as they are."
        case .tidy:
            "Fixed rules, no AI: like “Light”, plus a capital letter after each sentence. A spoken “new line” or “new paragraph” becomes a line break."
        }
    }
}

/// What the last change of the word list did.
private struct VocabularyChangeRow: View {
    let change: VocabularyChange

    var body: some View {
        switch change {
        case .added(0): Text("The list already has these entries.").foregroundStyle(.secondary)
        case .added(let count): Text("\(count) entries added").foregroundStyle(.secondary)
        case .exists(let word):
            StateLabel("There is an entry for “\(word)” already. Change it with “Edit List…”.", isGood: false)
        case .nothingFound: StateLabel("No entries were found in the file.", isGood: false)
        case .failed: StateLabel("The list could not be changed.", isGood: false)
        }
    }
}

/// Asks for one entry of the word list.
struct AddEntryView: View {
    let add: (_ heard: String, _ written: String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var heard: String
    @State private var written: String

    init(heard: String = "", written: String = "", add: @escaping (_ heard: String, _ written: String) -> Void) {
        self.add = add
        _heard = State(initialValue: heard)
        _written = State(initialValue: written)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(text: $heard, prompt: Text("for example git hup")) {
                        ExplainedLabel("Heard", "What the recognition gets wrong.")
                    }
                    TextField(text: $written, prompt: Text("for example GitHub")) {
                        ExplainedLabel("Written", "How it should be.")
                    }
                } header: {
                    Text("New Entry")
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    add(trimmed(heard), trimmed(written))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed(heard).isEmpty || trimmed(written).isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 460)
        .fixedSize()
    }

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

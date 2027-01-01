import LocDictAgent
import SwiftUI

/// Creates an access for a program, then shows its key. The key can be seen only here.
struct NewAccessView: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var mayTranscribe = false
    @State private var copied = false

    /// The helper tool a program starts to reach this app.
    private let helperTool: String

    init(model: AppModel, name: String = "", helperTool: String = NewAccessView.helperToolInThisApp) {
        self.model = model
        self.helperTool = helperTool
        _name = State(initialValue: name)
    }

    /// The helper tool is the one file in the app's folder for helpers, whatever its name.
    static var helperToolInThisApp: String {
        let folder = Bundle.main.bundleURL.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
        let tools = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return tools.first?.path(percentEncoded: false) ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            if let key = model.newAccessKey {
                keyForm(key)
            } else {
                nameForm
            }
        }
        .frame(width: 460)
        .fixedSize()
    }

    private var nameForm: some View {
        Group {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("Name of the program"))
                    Toggle(isOn: $mayTranscribe) {
                        ExplainedLabel(
                            "Transcribe audio files",
                            "Status and the list of models are always included.")
                    }
                } header: {
                    Text("New Access")
                } footer: {
                    footnote("The text goes to this program and can get onto the internet from there.")
                }
            }
            .formStyle(.grouped)
            HStack {
                if model.newAccessFailed {
                    Label("The access could not be created. Please try again.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") { model.actions.createAccess(trimmedName, mayTranscribe) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmedName.isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
    }

    private func keyForm(_ key: String) -> some View {
        Group {
            Form {
                Section {
                    Text(verbatim: key)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    LabeledContent("Environment variable") {
                        Text(verbatim: AccessKey.environmentVariable)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("Access Key")
                } footer: {
                    footnote("Shown only this once. Enter the key in the program’s setup as this environment variable.")
                }
                Section {
                    LabeledContent("Command") {
                        Text(verbatim: helperTool)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Argument") {
                        Text(verbatim: "mcp")
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("For an AI Program (MCP)")
                } footer: {
                    footnote("Enter both where the program asks for an MCP server.")
                }
            }
            .formStyle(.grouped)
            HStack {
                Button(copied ? "Copied" : "Copy Key") {
                    model.actions.copyAccessKey(key)
                    copied = true
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
    }

    private func footnote(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
}

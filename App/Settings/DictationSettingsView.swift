import LocDictCore
import SwiftUI

/// Model, language and microphone.
struct DictationSettingsView: View {
    let model: AppModel

    @State private var managesModels = false

    var body: some View {
        SettingsForm {
            UnsavedWarning(model: model)
            Section {
                Picker("Model", selection: chosenModel) {
                    ForEach(selectableModels) { row in
                        Text(verbatim: row.descriptor.name).tag(row.id)
                    }
                }
                LabeledContent {
                    Button("Manage Models…") { managesModels = true }
                } label: {
                    Text("More models")
                }
            }

            Section {
                LanguagePicker(model: model)
            }

            Section {
                Picker(selection: model.binding(\.microphone)) {
                    Text("Prefer built-in microphone").tag(MicrophoneChoice.preferBuiltIn)
                    Text("System default").tag(MicrophoneChoice.systemDefault)
                    Divider()
                    ForEach(model.microphones) { device in
                        Text(verbatim: device.name).tag(MicrophoneChoice.device(uid: device.id))
                    }
                    if let missingMicrophone {
                        Text("Not connected").tag(missingMicrophone)
                    }
                } label: {
                    ExplainedLabel("Microphone", "Wireless headphones often start with a delay.")
                }
            }
        }
        .sheet(isPresented: $managesModels) {
            ManageModelsView(model: model)
        }
    }

    // MARK: Model

    private var chosenModel: Binding<EngineID> {
        Binding(get: { model.modelInUse }, set: { id in model.change { $0.engine = id } })
    }

    /// What is on this Mac, and in any case the chosen one: it may have been damaged since.
    private var selectableModels: [ModelRow] {
        model.models.filter { $0.state == .installed || $0.id == model.modelInUse }
    }

    // MARK: Microphone

    /// The chosen microphone if it is not connected at the moment.
    private var missingMicrophone: MicrophoneChoice? {
        guard case .device(let uid) = model.settings.microphone,
              !model.microphones.contains(where: { $0.id == uid }) else { return nil }
        return model.settings.microphone
    }
}

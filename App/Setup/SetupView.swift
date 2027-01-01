import LocDictCore
import LocDictDesktop
import SwiftUI

enum SetupStep: Int, CaseIterable {
    case microphone = 1, insertion, testDictation
}

/// The setup: one step at a time, with the way back and forward below.
struct SetupView: View {
    let model: AppModel
    let list: InsertionList
    let stepChanged: (SetupStep) -> Void
    let finish: () -> Void

    @State private var step: SetupStep

    init(
        model: AppModel, step: SetupStep = .microphone, list: InsertionList = .current,
        stepChanged: @escaping (SetupStep) -> Void = { _ in },
        finish: @escaping () -> Void = {}
    ) {
        self.model = model
        self.list = list
        self.stepChanged = stepChanged
        self.finish = finish
        _step = State(initialValue: step)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                switch step {
                case .microphone: MicrophoneStep(model: model)
                case .insertion: InsertionStep(model: model, list: list)
                case .testDictation: TestDictationStep(model: model)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            Divider()
            navigation
        }
        // The same size for every step: the buttons stay where they are.
        .frame(width: 520, height: 566)
        .onChange(of: step) { stepChanged(step) }
    }

    private var navigation: some View {
        ZStack {
            Text("Step \(step.rawValue) of \(SetupStep.allCases.count)")
                .foregroundStyle(.secondary)
            HStack {
                if let previous = SetupStep(rawValue: step.rawValue - 1) {
                    Button("Back") { step = previous }
                }
                Spacer()
                forward
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    /// The highlighted button is the next thing to do. While a permission is open, that is the
    /// button in the step itself, and going on without it is a choice of its own.
    @ViewBuilder
    private var forward: some View {
        switch step {
        case .microphone:
            if model.permissions.microphone == .granted {
                Button("Continue") { step = .insertion }.keyboardShortcut(.defaultAction)
            } else {
                Button("Continue") { step = .insertion }
            }
        case .insertion:
            if model.permissions.insertion.isGiven {
                Button("Continue") { step = .testDictation }.keyboardShortcut(.defaultAction)
            } else {
                Button("Later") { step = .testDictation }
            }
        case .testDictation:
            // Not on the return key: that belongs to the text field in this step.
            Button("Finish", action: finish).buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - Steps

private struct MicrophoneStep: View {
    let model: AppModel

    var body: some View {
        StepHeader(
            symbol: "mic", title: "Microphone",
            text: "\(Bundle.main.appName) listens only while you dictate. Your words are turned into text on this Mac and are not sent over the internet.")
        SetupForm {
            Section {
                LabeledContent {
                    switch model.permissions.microphone {
                    case .granted, .grantedForSomeApps:
                        StateLabel("Allowed", isGood: true)
                    case .notAsked:
                        Button("Allow…") { model.actions.askForPermission(.microphone) }
                            .buttonStyle(.borderedProminent)
                    case .denied, .notGranted:
                        HStack(spacing: 12) {
                            StateLabel("Not allowed", isGood: false)
                            Button("Open System Settings") { model.actions.openSystemSettings(.microphone) }
                        }
                    }
                } label: {
                    ExplainedLabel("Microphone", "Records your dictation.")
                }
            } footer: {
                if isRefused {
                    SetupFootnote("Without the microphone you cannot dictate. Turn on \(Bundle.main.appName) in the list in System Settings.")
                }
            }
        }
    }

    private var isRefused: Bool {
        model.permissions.microphone == .denied || model.permissions.microphone == .notGranted
    }
}

private struct InsertionStep: View {
    let model: AppModel
    let list: InsertionList

    /// The system's own question comes only once. After that the way leads to System Settings.
    @State private var hasAsked = false

    var body: some View {
        StepHeader(
            symbol: "text.cursor", title: "Insert Text",
            text: "With this permission, \(Bundle.main.appName) types your text into the app where your cursor is. Without it, the text goes to the clipboard and you press **⌘V** (Command + V).")
        SetupForm {
            Section {
                LabeledContent {
                    if model.permissions.insertion.isGiven {
                        StateLabel(isPartial ? "Allowed for some apps" : "Allowed", isGood: true)
                    } else if list == .accessibility, !hasAsked {
                        Button("Allow…") {
                            hasAsked = true
                            model.actions.askForPermission(.insertion)
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Open System Settings") { model.openInsertionSettings(list) }
                            .buttonStyle(.borderedProminent)
                    }
                } label: {
                    ExplainedLabel(list.name, "Inserts the text into other apps.")
                }
                if !model.permissions.insertion.isGiven {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("In System Settings:")
                        InsertionInstructions(list: list, startsWithButton: false)
                    }
                    .padding(.vertical, 2)
                }
            } footer: {
                if !model.permissions.insertion.isGiven {
                    SetupFootnote(list.explanation)
                }
            }
            Section {
                LabeledContent {
                    switch model.permissions.inputMonitoring {
                    case .granted, .grantedForSomeApps:
                        StateLabel("Allowed", isGood: true)
                    case .notAsked:
                        Button("Allow…") { model.actions.askForPermission(.inputMonitoring) }
                    case .denied, .notGranted:
                        Button("System Settings…") { model.actions.openSystemSettings(.inputMonitoring) }
                    }
                } label: {
                    ExplainedLabel(
                        "Input Monitoring",
                        "Lets the app notice the dictation key while another app is in front. Only needed if the key does not respond there.")
                }
            }
        }
    }

    private var isPartial: Bool { model.permissions.insertion == .grantedForSomeApps }
}

private struct TestDictationStep: View {
    let model: AppModel

    @State private var text = ""
    @FocusState private var isWriting: Bool

    var body: some View {
        StepHeader(symbol: "waveform", title: "Try It Out", text: instruction)
        SetupForm {
            Section {
                LabeledContent("Dictation key") {
                    HStack(spacing: 6) {
                        ForEach(TriggerKey.allCases.filter(model.settings.triggerKeys.contains), id: \.self) { key in
                            KeyCap(key.label)
                        }
                    }
                }
                LanguagePicker(model: model, showsNote: false)
                // The language pack is a row about the model in use. One of them is enough.
                if let languagePack {
                    ModelOffer(row: languagePack, model: model)
                } else {
                    LabeledContent("Model in use") {
                        if isPreparing {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Preparing model…")
                            }
                        } else {
                            Text(verbatim: model.modelName(model.selectedModel))
                        }
                    }
                }
                if let offer {
                    ModelOffer(row: offer, model: model)
                }
            } footer: {
                // Always there: after the test dictation nobody should think that this was all.
                SetupFootnote("A model turns speech into text. You can choose another one later in the settings under “Dictation”.")
            }
        }
        // This step has the most to show: the form comes with more space below it than it needs.
        // Not above it as well: there its background would cover the text.
        .padding(.bottom, -10)
        VStack(spacing: 8) {
            TextEditor(text: $text)
                .font(.body)
                .focused($isWriting)
                .padding(.vertical, 8)
                .padding(.horizontal, 5)
                .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color(nsColor: .separatorColor)) }
                // Gives way when there is more to show above.
                .frame(minHeight: 48, maxHeight: 92)
                .accessibilityLabel("Text of the test dictation")
            if model.permissions.microphone != .granted {
                SetupFootnote("The microphone is not allowed yet. Go back to step 1 to allow it.", isWarning: true)
            } else if languagePack != nil {
                SetupFootnote("The language pack is needed before you can dictate.", isWarning: true)
            } else if isPreparing {
                SetupFootnote("The first time this can take half a minute.")
            } else if !model.permissions.insertion.isGiven {
                SetupFootnote("The text goes to the clipboard. After speaking, press **⌘V** here.")
            } else if model.previousAppIsRunning {
                // The other app would write into this field as well.
                SetupFootnote("Another app named LocDict is running. If both use the same dictation key, both record.")
            } else {
                SetupFootnote("Your text appears here.")
            }
        }
        .padding(.horizontal, 20)
        .onAppear {
            model.actions.listenForTestDictation()
            isWriting = true
        }
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Open at login", isOn: Binding(
                get: { model.startsAtLogin },
                set: { model.actions.setStartsAtLogin($0) }
            ))
            .toggleStyle(.checkbox)
            SetupFootnote("After the setup you find \(Bundle.main.appName) in the menu bar at the top of the screen.")
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var instruction: LocalizedStringKey {
        switch model.settings.mode {
        case .hold: "Hold the dictation key, say a sentence, and let go of the key."
        case .toggle: "Press the dictation key, say a sentence, and press the key again."
        }
    }

    /// A model that was just downloaded is prepared once for this Mac. A dictation started
    /// meanwhile waits for it, so the step says what is going on.
    private var isPreparing: Bool {
        model.preparation == .loading(model.selectedModel)
    }

    /// Apple's recognition while it is in use and macOS does not have its language pack yet.
    private var languagePack: ModelRow? {
        guard model.selectedModel == .apple else { return nil }
        return model.models.first {
            guard $0.id == .apple else { return false }
            switch $0.state {
            case .notInstalled, .downloading, .verifying: return true
            case .removing, .installed, .damaged, .unavailable: return false
            }
        }
    }

    /// The recommended model, unless it is in use already or does not run on this Mac.
    private var offer: ModelRow? {
        model.models.first {
            if case .unavailable = $0.state { return false }
            return $0.isRecommended && ($0.id != model.selectedModel || $0.state != .installed)
        }
    }
}

/// A model that can be loaded here, and the way to load it: the recommended one with its size, which
/// nobody has to load, or the language pack of Apple's recognition.
private struct ModelOffer: View {
    let row: ModelRow
    let model: AppModel

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) { trailing }
        } label: {
            Text(verbatim: row.descriptor.name)
            details
        }
    }

    private var details: Text {
        switch model.downloadFailures[row.id] {
        case .notEnoughSpace: return Text("Not enough free space for the download.")
        case .other: return Text("The download did not work. Please check the internet connection.")
        case nil: break
        }
        switch row.state {
        case .downloading, .verifying:
            return Text("Continues after “Finish”.")
        default:
            // Apple's recognition is part of macOS: what is missing is its language pack.
            guard row.id != .apple else { return Text("Language pack missing") }
            return Text("Recommended · \(row.descriptor.downloadBytes ?? 0, format: .byteCount(style: .file)) from the internet")
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch row.state {
        case .notInstalled, .damaged:
            Button("Download") { model.actions.installModel(row.id) }
        case .downloading(let fraction):
            ProgressView(value: fraction)
                .frame(width: 80)
                .accessibilityLabel("Downloading")
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
            Button("Cancel") { model.actions.cancelInstall(row.id) }
        case .verifying:
            ProgressView().controlSize(.small)
            Text("Checking files")
        case .removing:
            ProgressView().controlSize(.small)
            Text("Removing…")
        case .installed:
            Button("Use") { model.change { $0.engine = row.id } }
        case .unavailable:
            EmptyView()
        }
    }
}

// MARK: - Parts

private struct StepHeader: View {
    let symbol: String
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 36))
                .foregroundStyle(.tint)
                .frame(height: 44)
                .accessibilityHidden(true)
            Text(title)
                .font(.title.bold())
                .accessibilityAddTraits(.isHeader)
            Text(text)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 40)
        .padding(.top, 8)
    }
}

/// A grouped form as in the settings, as high as its contents.
private struct SetupForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SetupFootnote: View {
    let text: LocalizedStringKey
    var isWarning = false

    init(_ text: LocalizedStringKey, isWarning: Bool = false) {
        self.text = text
        self.isWarning = isWarning
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if isWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct KeyCap: View {
    let label: LocalizedStringKey

    init(_ label: LocalizedStringKey) {
        self.label = label
    }

    var body: some View {
        Text(label)
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(.quaternary, in: .rect(cornerRadius: 5))
    }
}

extension PermissionState {
    /// For all apps or for some.
    var isGiven: Bool { self == .granted || self == .grantedForSomeApps }
}

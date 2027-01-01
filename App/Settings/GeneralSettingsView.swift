import LocDictAgent
import LocDictCore
import LocDictDesktop
import SwiftUI

/// Login item, interface language, models, permissions and the interface for programs.
struct GeneralSettingsView: View {
    let model: AppModel

    @State private var managesModels = false
    @State private var createsAccess = false
    @State private var accessToRemove: AccessGrant?
    @State private var asksForReset = false

    var body: some View {
        SettingsForm {
            UnsavedWarning(model: model)
            if model.previousAppIsRunning { PreviousAppNote() }
            Section {
                Toggle("Open at login", isOn: Binding(
                    get: { model.startsAtLogin },
                    set: { model.actions.setStartsAtLogin($0) }
                ))
                Picker("Interface language", selection: model.binding(\.interfaceLanguage)) {
                    Text("System").tag(InterfaceLanguage.system)
                    Divider()
                    // Each language in its own words, so it can always be found.
                    Text(verbatim: "Deutsch").tag(InterfaceLanguage.german)
                    Text(verbatim: "English").tag(InterfaceLanguage.english)
                }
                LabeledContent("Models") {
                    Button("Manage Models…") { managesModels = true }
                }
            }

            Section("Permissions") {
                ForEach(Permission.allCases, id: \.self) { permission in
                    PermissionRow(permission: permission, state: model.permissions[permission], actions: model.actions)
                }
                HStack {
                    Spacer()
                    Button("Reset Permissions…") { asksForReset = true }
                }
            }

            Section {
                Toggle(isOn: model.binding(\.agentInterfaceEnabled)) {
                    ExplainedLabel(
                        "Interface for programs",
                        "Only programs with an access key can use the app.")
                }
                if model.settings.agentInterfaceEnabled {
                    ForEach(model.accesses) { access in
                        AccessRow(access: access) { accessToRemove = access }
                    }
                    HStack {
                        Spacer()
                        Button("Add Access…") { createsAccess = true }
                    }
                }
            }
        }
        .onAppear { model.actions.refreshPermissions() }
        .sheet(isPresented: $managesModels) {
            ManageModelsView(model: model)
        }
        .sheet(isPresented: $createsAccess, onDismiss: { model.newAccessKey = nil; model.accessRequest = nil; model.newAccessFailed = false }) {
            NewAccessView(model: model)
        }
        .confirmationDialog(
            "Remove the access “\(accessToRemove?.name ?? "")”?",
            isPresented: Binding(get: { accessToRemove != nil }, set: { if !$0 { accessToRemove = nil } }),
            presenting: accessToRemove
        ) { access in
            Button("Remove", role: .destructive) { model.actions.revokeAccess(access.id) }
        } message: { _ in
            Text("The program can no longer use this app.")
        }
        .confirmationDialog("Reset the permissions of \(Bundle.main.appName)?", isPresented: $asksForReset) {
            Button("Reset and Restart", role: .destructive) { model.actions.resetPermissions() }
        } message: {
            Text("macOS forgets what you allowed \(Bundle.main.appName). The app then starts again, and you allow everything anew.")
        }
    }
}

/// What a permission is for, whether it is given, and the way to change it.
struct PermissionRow: View {
    let permission: Permission
    let state: PermissionState
    let actions: AppActions

    var body: some View {
        LabeledContent {
            HStack(spacing: 12) {
                // Input Monitoring is a reserve: that it is missing is no fault, so there is no warning.
                StateLabel(stateText, isGood: isGranted, isOptional: permission == .inputMonitoring)
                if state == .notAsked {
                    Button("Allow…") { actions.askForPermission(permission) }
                } else {
                    Button("System Settings…") { actions.openSystemSettings(permission) }
                }
            }
        } label: {
            ExplainedLabel(title, purpose)
        }
    }

    private var isGranted: Bool { state == .granted || state == .grantedForSomeApps }

    private var stateText: LocalizedStringKey {
        switch state {
        case .granted: "Allowed"
        case .grantedForSomeApps: "Allowed for some apps"
        case .denied, .notAsked, .notGranted: "Not allowed"
        }
    }

    /// The name of the list in System Settings, so the user finds it there.
    private var title: LocalizedStringKey {
        switch permission {
        case .microphone: return "Microphone"
        case .insertion:
            if #available(macOS 27.3, *) { return "System & App Protection Override" }
            return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        }
    }

    private var purpose: LocalizedStringKey {
        switch permission {
        case .microphone: "Records your dictation."
        case .insertion: "Inserts the text into other apps."
        case .inputMonitoring:
            "Lets the app notice the dictation key while another app is in front. Only needed if the key does not respond there."
        }
    }
}

/// A state with its symbol. The symbols differ in shape as well as in color.
struct StateLabel: View {
    let text: LocalizedStringKey
    let isGood: Bool
    /// What is missing is not needed: no warning, only the state.
    let isOptional: Bool

    init(_ text: LocalizedStringKey, isGood: Bool, isOptional: Bool = false) {
        self.text = text
        self.isGood = isGood
        self.isOptional = isOptional
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
        }
    }

    private var symbol: String {
        if isGood { return "checkmark.circle.fill" }
        return isOptional ? "minus.circle" : "exclamationmark.triangle.fill"
    }

    private var color: Color {
        if isGood { return .green }
        return isOptional ? .secondary : .orange
    }
}

private struct AccessRow: View {
    let access: AccessGrant
    let remove: () -> Void

    var body: some View {
        LabeledContent {
            Button("Remove…", action: remove)
        } label: {
            Text(verbatim: access.name)
            Text("\(rights) · created \(Text(access.created, format: .dateTime.day().month().year()))")
        }
    }

    /// Status and models belong to every access.
    private var rights: Text {
        access.allows(.transcribe) ? Text("Status, models, audio files") : Text("Status, models")
    }
}

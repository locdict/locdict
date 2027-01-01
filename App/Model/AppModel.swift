import Foundation
import LocDictAgent
import LocDictAudio
import LocDictCore
import LocDictDesktop
import Observation

/// What the windows show and what they can ask for.
///
/// The windows read this model and call `actions`. They know nothing about the services behind
/// it, so every window can be shown with sample data (`AppModel.sample()`): no microphone, no
/// models and no permissions are needed for that.
@MainActor
@Observable
final class AppModel {
    // MARK: Dictation

    var phase: DictationPhase = .idle
    /// The hint on screen, or `nil`.
    var notice: ShownNotice?
    /// `true` as soon as a dictation has produced text. That text can be copied again from the menu.
    var hasLastDictation = false
    /// What the latest change of the word list did, for the window that asked for it.
    var vocabularyChange: VocabularyChange?
    /// How many lines of the word list are no rule: a typing mistake that would go unnoticed.
    var vocabularyProblems = 0
    /// Models whose last download did not work, and why. Gone with the next try.
    var downloadFailures: [EngineID: DownloadFailure] = [:]
    /// Another app with the name of the previous LocDict is running. If both listen to the same
    /// key, both write.
    var previousAppIsRunning = false
    /// What the app is doing to have the selected model ready, if anything. Shown clearly: the
    /// user should see at the start of the app that a model is on its way, not at the first dictation.
    var preparation: ModelPreparation?
    /// The text of the running dictation so far, for the preview. Gone when the dictation is over.
    var previewText: LivePreviewText?
    /// The user has opened the preview in the settings, to give it its place and size.
    var showsPreviewSample = false

    // MARK: Settings

    /// Change them with `change(_:)`: then they are stored and take effect at once.
    private(set) var settings: AppSettings

    // MARK: What this Mac has

    var models: [ModelRow] = []
    var microphones: [InputDevice] = []
    var permissions: PermissionStatus
    var startsAtLogin = false

    // MARK: Interface for agents

    var accesses: [AccessGrant] = []
    /// The key of the access that was just created. It is shown once and never stored.
    var newAccessKey: String?
    /// `true` while a change of the accesses could not be written to disk. The user has to know:
    /// a removed access would be back after the next start of the app.
    var accessesUnsaved = false
    /// The same for the settings: a switch would be back in its old position after the next start.
    var settingsUnsaved = false
    var hasUnsavedChanges: Bool { accessesUnsaved || settingsUnsaved }
    /// Set while the window for a new access waits for its key. A key that arrives for another
    /// window is not shown.
    var accessRequest: UUID?
    /// The access that was asked for last could not be created.
    var newAccessFailed = false
    /// How many audio files are being transcribed for programs at this moment.
    var transcriptionsForPrograms = 0

    // MARK: Setup

    var setupFinished: Bool

    var actions: AppActions

    init(
        settings: AppSettings,
        permissions: PermissionStatus,
        setupFinished: Bool,
        actions: AppActions = AppActions()
    ) {
        self.settings = settings
        self.permissions = permissions
        self.setupFinished = setupFinished
        self.actions = actions
    }

    /// Changes the settings. Nothing happens when the edit changes nothing.
    func change(_ edit: (inout AppSettings) -> Void) {
        var changed = settings
        edit(&changed)
        guard changed != settings else { return }
        settings = changed
        // Switched on again later, the preview should not open by itself.
        if !changed.showsLivePreview { showsPreviewSample = false }
        actions.settingsChanged(changed)
    }

    /// For the services: the stored settings were read. Does not store them again.
    func load(_ settings: AppSettings) {
        self.settings = settings
    }

    /// What the preview shows: the dictation, otherwise the sample. `nil`: it is not on screen.
    var previewWindowText: LivePreviewText? {
        // Switched off in the middle of a dictation, the window goes at once.
        guard settings.showsLivePreview else { return nil }
        if let previewText, !previewText.whole.isEmpty { return previewText }
        guard showsPreviewSample else { return nil }
        return LivePreviewText(finished: settings.interfaceLanguage.string(
            "Your text appears here while you speak. Move the window to its place and drag an edge to resize it."))
    }

    /// The model the next dictation uses: the one the user chose, otherwise Apple's recognition,
    /// which needs no download. The workflow uses the same rule (`AppServices`), and a model the
    /// user loads while none is chosen becomes the chosen one.
    var selectedModel: EngineID {
        settings.engine ?? .apple
    }
}

/// A hint with an identity, so the same hint shown twice counts as two.
struct ShownNotice: Identifiable, Equatable {
    let id: UUID
    let notice: Notice

    init(_ notice: Notice, id: UUID = UUID()) {
        self.id = id
        self.notice = notice
    }
}

/// Why a model could not be downloaded, as far as the user can do something about it.
enum DownloadFailure: Equatable {
    case notEnoughSpace
    case other
}

/// The result of adding to the word list.
enum VocabularyChange: Equatable {
    /// So many rules were added; none when the list had them all.
    case added(Int)
    /// The list has a rule for this word already, and it was left as it is.
    case exists(String)
    /// The file the user chose has no entry the app can read.
    case nothingFound
    case failed
}

/// A step on the way to a model that is ready for the next dictation.
enum ModelPreparation: Equatable {
    /// `fraction` runs from 0 to 1.
    case downloading(EngineID, fraction: Double)
    /// The files are there and are being loaded into memory. Takes seconds, up to half a minute
    /// the first time after a download.
    case loading(EngineID)
    /// Neither worked. Stays until the user chooses another model or tries again.
    case failed(EngineID)
}

/// One model in the list of models.
struct ModelRow: Identifiable, Equatable {
    enum State: Equatable {
        case notInstalled
        /// Waiting for a load to end, then the files go.
        case removing
        /// `fraction` runs from 0 to 1.
        case downloading(fraction: Double)
        /// Downloaded; the files are being checked.
        case verifying
        case installed
        /// Files are missing or changed; the model has to be downloaded again.
        case damaged
        case unavailable(EngineUnavailableReason)
    }

    var descriptor: ModelDescriptor
    var state: State
    var isRecommended: Bool

    var id: EngineID { descriptor.id }
}

/// What the windows can ask the app to do. Every action returns at once; results arrive as
/// changes of the model.
@MainActor
struct AppActions {
    var settingsChanged: (AppSettings) -> Void = { _ in }

    var installModel: (EngineID) -> Void = { _ in }
    var cancelInstall: (EngineID) -> Void = { _ in }
    var removeModel: (EngineID) -> Void = { _ in }

    /// Shows the system's question for a permission, where the system has one.
    var askForPermission: (Permission) -> Void = { _ in }
    var openSystemSettings: (Permission) -> Void = { _ in }
    var refreshPermissions: () -> Void = {}

    var setStartsAtLogin: (Bool) -> Void = { _ in }
    /// The user's word list as text, for editing. `nil` when it cannot be read at the moment.
    var vocabularyText: @MainActor () async -> String? = { "" }
    /// Stores the edited word list. `false` when that failed.
    var saveVocabulary: @MainActor (String) async -> Bool = { _ in true }
    /// Looks at the word list again: its file can also be changed outside the app.
    var checkVocabulary: () -> Void = {}
    /// Puts the text of the latest dictation on the clipboard again.
    var copyLastDictation: () -> Void = {}
    /// Adds a rule to the user's word list: what was heard, and what should be written.
    var addVocabularyRule: (String, String) -> Void = { _, _ in }
    /// Adds the rules of a file the user chose that the word list does not have yet.
    var importVocabulary: (URL) -> Void = { _ in }
    /// Takes the permissions of this app back in the system settings and starts the app again.
    var resetPermissions: () -> Void = {}

    /// Creates an access for a program: its name, and whether it may have audio files transcribed.
    var createAccess: (String, Bool) -> Void = { _, _ in }
    var revokeAccess: (UUID) -> Void = { _ in }
    /// Tries again to write what could not be written (`hasUnsavedChanges`).
    var retrySaving: () -> Void = {}

    /// Puts the key of a new access on the clipboard, marked as confidential.
    var copyAccessKey: (String) -> Void = { _ in }

    /// Plays the start sound at the volume that is set.
    var playSampleSound: () -> Void = {}
    /// Shows the status indicator for a moment, at the size that is set.
    var showSampleStatus: () -> Void = {}

    /// Lets the dictation key work before the setup is finished, for the test dictation in its
    /// last step. Until then nothing listens for keys.
    var listenForTestDictation: () -> Void = {}
    var finishSetup: () -> Void = {}
    var dismissNotice: () -> Void = {}
    var showSettings: () -> Void = {}
    var showSetup: () -> Void = {}
    var quit: () -> Void = {}
}

// MARK: - Sample data

extension AppModel {
    /// A model with invented contents, for previews and for the pictures of the windows.
    static func sample(setupFinished: Bool = true) -> AppModel {
        let settings = AppSettings.defaults(for: .release, systemLanguage: .german)
        let model = AppModel(
            settings: settings,
            permissions: PermissionStatus(
                microphone: setupFinished ? .granted : .notAsked,
                insertion: setupFinished ? .granted : .notAsked,
                inputMonitoring: .notAsked
            ),
            setupFinished: setupFinished
        )
        let machine = Machine(memoryGB: 16, chipGeneration: 4)
        model.models = ModelCatalog.standard.offered(on: machine).map { descriptor in
            let installed = descriptor.downloadBytes == nil || (setupFinished && descriptor.id == .cohereNano)
            return ModelRow(
                descriptor: descriptor,
                state: installed ? .installed : .notInstalled,
                isRecommended: descriptor.id == ModelCatalog.standard.recommended
            )
        }
        model.microphones = [
            InputDevice(id: "built-in", name: "MacBook Pro Microphone", isBuiltIn: true),
            InputDevice(id: "usb", name: "USB Microphone"),
        ]
        return model
    }
}

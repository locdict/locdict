#if DEBUG
import AppKit
import Foundation
import LocDictAgent
import LocDictCore
import LocDictDesktop
import SwiftUI

/// One picture made by `ScreenRenderer`. To add a window, add an entry to `all`.
@MainActor
struct Screen {
    /// Start of the file name, for example `settings-dictation`.
    var name: String
    var content: @MainActor (AppModel) -> NSViewController
    /// Gives the window its style, exactly as the app does.
    var prepare: @MainActor (NSWindow) -> Void

    static let all: [Screen] = [
        settings(.dictation),
        settings(.correction),
        settings(.correction, variant: "added") { $0.vocabularyChange = .added(3) },
        settings(.correction, variant: "added-one") { $0.vocabularyChange = .added(1) },
        settings(.correction, variant: "nothing-new") { $0.vocabularyChange = .added(0) },
        settings(.correction, variant: "failed") { $0.vocabularyChange = .failed },
        settings(.correction, variant: "exists") { $0.vocabularyChange = .exists("lock dikt") },
        settings(.correction, variant: "lines-not-understood") { $0.vocabularyProblems = 2 },
        settings(.correction, variant: "thorough") { $0.change { $0.correction = .tidy } },
        settings(.controls) { $0.change { $0.soundsEnabled = true } },
        settings(.controls, variant: "switches-off") {
            $0.change {
                $0.soundsEnabled = false
                $0.showStatusIndicator = false
            }
        },
        settings(.general),
        settings(.general, variant: "programs", set: addAccesses),
        settings(.general, variant: "unsaved") { $0.accessesUnsaved = true },
        settings(.general, variant: "previous-app") { $0.previousAppIsRunning = true },
        settings(.controls, variant: "previous-app") { $0.previousAppIsRunning = true },
        settings(.controls, variant: "preview") { $0.change { $0.showsLivePreview = true } },
        sheet("manage-models", set: showEveryModelState) { ManageModelsView(model: $0) },
        sheet("add-entry") { _ in AddEntryView { _, _ in } },
        sheet("add-entry-filled") { _ in AddEntryView(heard: "lock dict", written: "LocDict") { _, _ in } },
        sheet("edit-list") { _ in VocabularyEditorView(text: sampleList) },
        sheet("edit-list-problem") { _ in VocabularyEditorView(text: sampleList + "\nmoin 0> Moin\n") },
        sheet("edit-list-unreadable") { _ in VocabularyEditorView(load: { nil }) },
        sheet("new-access") { NewAccessView(model: $0, name: "Notes Assistant") },
        sheet("new-access-key", set: { $0.newAccessKey = sampleKey }) {
            NewAccessView(model: $0, helperTool: "/Applications/LocDict.app/Contents/Helpers/locdict")
        },
        status("recording") { $0.phase = .recording },
        status("recording-largest") {
            $0.phase = .recording
            $0.change { $0.statusIndicatorScale = AppSettings.statusIndicatorScaleRange.upperBound }
        },
        status("recording-model-loading") {
            $0.phase = .recording
            $0.preparation = .loading(.cohereNano)
        },
        status("processing") { $0.phase = .recognizing },
        status("processing-busy") {
            $0.phase = .recognizing
            $0.notice = ShownNotice(.busy)
        },
        status("model-downloading") { $0.preparation = .downloading(.cohereNano, fraction: 0.42) },
        status("model-loading") { $0.preparation = .loading(.cohereNano) },
        status("model-failed") { $0.preparation = .failed(.cohereNano) },
        status("model-failed-program") {
            $0.preparation = .failed(.cohereNano)
            $0.transcriptionsForPrograms = 1
        },
        status("text-ready") { $0.notice = ShownNotice(.textOnClipboard(.fieldChanged)) },
        status("text-lost") { $0.notice = ShownNotice(.textLost) },
        status("microphone") { $0.notice = ShownNotice(.microphoneUnavailable(.notPermitted)) },
        status("program") { $0.transcriptionsForPrograms = 1 },
        preview("sample") {
            $0.change { $0.showsLivePreview = true }
            $0.showsPreviewSample = true
        },
        preview("large") {
            $0.change {
                $0.showsLivePreview = true
                $0.previewTextSize = 22
            }
            $0.showsPreviewSample = true
        },
        preview("long") {
            $0.change { $0.showsLivePreview = true }
            // What somebody dictates is in the language they speak, so the invented text follows
            // the language of the picture.
            $0.previewText = $0.settings.interfaceLanguage == .german
                ? LivePreviewText(
                    finished: "Der Garten braucht abends Wasser. Die Tomaten setzen wir an die Mauer, dort ist "
                        + "es warm. Die alte Bank kann unter dem Apfelbaum stehen bleiben. ",
                    running: "Und für den Weg könnten wir die flachen Steine nehmen, die")
                : LivePreviewText(
                    finished: "The garden needs water in the evening. We should plant the tomatoes next to the "
                        + "wall, where it is warm. The old bench can stay under the apple tree. ",
                    running: "And for the path we could take the flat stones that")
        },
        setup(.microphone, "open"),
        setup(.microphone, "denied") { $0.permissions.microphone = .denied },
        setup(.microphone, "allowed") { $0.permissions.microphone = .granted },
        setup(.insertion, "open") { $0.permissions.insertion = .notGranted },
        setup(.insertion, "open-before-27.3", list: .accessibility) { $0.permissions.insertion = .notGranted },
        setup(.insertion, "allowed") { $0.permissions.insertion = .granted },
        setup(.testDictation, "open", set: allowEverything),
        setup(.testDictation, "downloading") {
            allowEverything(in: $0)
            setRecommended(.downloading(fraction: 0.42), in: $0)
        },
        setup(.testDictation, "model-in-use") {
            allowEverything(in: $0)
            setRecommended(.installed, in: $0)
            $0.change { $0.engine = .cohereNano }
        },
        setup(.testDictation, "previous-app") {
            allowEverything(in: $0)
            setRecommended(.installed, in: $0)
            $0.change { $0.engine = .cohereNano }
            $0.previousAppIsRunning = true
        },
        setup(.testDictation, "preparing") {
            allowEverything(in: $0)
            setRecommended(.installed, in: $0)
            $0.change { $0.engine = .cohereNano }
            $0.preparation = .loading(.cohereNano)
        },
        setup(.testDictation, "language-pack-missing") {
            allowEverything(in: $0)
            setModel(.apple, .notInstalled, in: $0)
        },
        // The most this step ever has to show at once.
        setup(.testDictation, "language-pack-missing-no-microphone") {
            $0.change { $0.mode = .toggle }
            setModel(.apple, .notInstalled, in: $0)
        },
        setup(.testDictation, "language-pack-downloading") {
            allowEverything(in: $0)
            setModel(.apple, .downloading(fraction: 0.42), in: $0)
        },
        setup(.testDictation, "download-failed") {
            $0.change { $0.mode = .toggle }
            setModel(.apple, .notInstalled, in: $0)
            $0.downloadFailures[.cohereNano] = .other
        },
        setup(.testDictation, "clipboard") { $0.permissions.microphone = .granted },
        setup(.testDictation, "no-microphone"),
        permissionHint("permission", list: .protectionOverride),
        permissionHint("permission-before-27.3", list: .accessibility),
        sheet("every-hint") { EveryHint(model: $0) },
        about(.privacy),
        about(.license),
        about(.notices),
    ]

    private static let sampleList = """
        # Names
        lock dikt => LocDict
        git hup => GitHub
        example corp => Example Corp

        # Streets
        mueller strasse => Müllerstraße
        """

    private static func settings(
        _ page: SettingsPage, variant: String? = nil, set: @escaping @MainActor (AppModel) -> Void = { _ in }
    ) -> Screen {
        var shown: AppModel?
        return Screen(
            name: (["settings", page.rawValue] + [variant].compactMap(\.self)).joined(separator: "-"),
            content: { model in
                set(model)
                shown = model
                return SettingsTabViewController(model: model, page: page)
            },
            prepare: { window in
                if let shown { SettingsWindowController.style(window, model: shown) }
            }
        )
    }

    /// The setup as a new user sees it: nothing allowed, no model loaded.
    private static func setup(
        _ step: SetupStep, _ variant: String, list: InsertionList = .protectionOverride,
        set: @escaping @MainActor (AppModel) -> Void = { _ in }
    ) -> Screen {
        Screen(
            name: "setup-\(step.rawValue)-\(variant)",
            content: { model in
                model.permissions = AppModel.sample(setupFinished: false).permissions
                model.models = AppModel.sample(setupFinished: false).models
                model.setupFinished = false
                set(model)
                let view = SetupView(model: model, step: step, list: list).interfaceLanguage(of: model)
                let controller = NSHostingController(rootView: view)
                controller.sizingOptions = .preferredContentSize
                controller.title = Bundle.main.appName
                return controller
            },
            prepare: SetupWindowController.style
        )
    }

    private static func permissionHint(_ name: String, list: InsertionList) -> Screen {
        var language = InterfaceLanguage.english
        return Screen(
            name: "hint-\(name)",
            content: { model in
                language = model.settings.interfaceLanguage
                return NSHostingController(rootView: PermissionHintView(list: list).interfaceLanguage(of: model))
            },
            prepare: {
                $0.styleMask = PermissionHintController.styleMask
                PermissionHintController.style($0, language: language)
            }
        )
    }

    private static func about(_ page: AboutPage) -> Screen {
        var language = InterfaceLanguage.english
        return Screen(
            name: "about-\(page.rawValue)",
            content: { model in
                language = model.settings.interfaceLanguage
                return AboutWindowController.content(model, page: page)
            },
            prepare: { AboutWindowController.style($0, language: language) }
        )
    }

    /// The contents of a sheet, in a window without a title bar.
    private static func sheet(
        _ name: String, set: @escaping @MainActor (AppModel) -> Void = { _ in }, view: @escaping @MainActor (AppModel) -> some View
    ) -> Screen {
        Screen(
            name: "sheet-\(name)",
            content: { model in
                set(model)
                return NSHostingController(rootView: view(model).background(.windowBackground).interfaceLanguage(of: model))
            },
            prepare: { $0.styleMask = [.borderless] }
        )
    }

    /// The status indicator as the app shows it, on a plain background.
    private static func status(_ name: String, set: @escaping @MainActor (AppModel) -> Void) -> Screen {
        Screen(
            name: "status-\(name)",
            content: { model in
                set(model)
                let status = StatusViewController()
                if let line = model.statusLine { status.show(line, scale: model.settings.statusIndicatorScale) }
                return BackdropViewController(status)
            },
            prepare: { $0.styleMask = [.borderless] }
        )
    }

    /// The preview at its first size, on a plain background.
    private static func preview(_ name: String, set: @escaping @MainActor (AppModel) -> Void) -> Screen {
        Screen(
            name: "preview-\(name)",
            content: { model in
                set(model)
                let preview = PreviewViewController()
                if let text = model.previewWindowText {
                    preview.show(text, textSize: model.settings.previewTextSize)
                }
                NSLayoutConstraint.activate([
                    preview.view.widthAnchor.constraint(equalToConstant: PreviewPanelController.firstSize.width),
                    preview.view.heightAnchor.constraint(equalToConstant: PreviewPanelController.firstSize.height),
                ])
                return BackdropViewController(preview)
            },
            prepare: { $0.styleMask = [.borderless] }
        )
    }

    // MARK: Invented contents

    private static let sampleKey = "ldk1_" + String(repeating: "Example-", count: 5) + "Key"

    private static func addAccesses(to model: AppModel) {
        model.change { $0.agentInterfaceEnabled = true }
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        model.accesses = [
            AccessGrant(
                id: UUID(), name: "Notes Assistant", rights: [.status, .models, .transcribe],
                keyDigest: Data(), created: day),
            AccessGrant(
                id: UUID(), name: "Status Display", rights: [.status, .models],
                keyDigest: Data(), created: day.addingTimeInterval(86_400 * 9)),
        ]
    }

    private static func allowEverything(in model: AppModel) {
        model.permissions = PermissionStatus(microphone: .granted, insertion: .granted, inputMonitoring: .granted)
    }

    private static func setRecommended(_ state: ModelRow.State, in model: AppModel) {
        for index in model.models.indices where model.models[index].isRecommended {
            model.models[index].state = state
        }
    }

    private static func setModel(_ id: EngineID, _ state: ModelRow.State, in model: AppModel) {
        for index in model.models.indices where model.models[index].id == id {
            model.models[index].state = state
        }
    }

    private static func showEveryModelState(in model: AppModel) {
        let states: [EngineID: ModelRow.State] = [
            .parakeetUltra: .downloading(fraction: 0.42),
            .cohereLarge: .notInstalled,
        ]
        for index in model.models.indices {
            if let state = states[model.models[index].id] { model.models[index].state = state }
        }
    }
}

/// Surrounds a view with a plain background, so its edge can be seen.
private final class BackdropViewController: NSViewController {
    private let content: NSViewController

    init(_ content: NSViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
        addChild(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 0
        box.fillColor = .underPageBackgroundColor
        box.contentViewMargins = .zero
        let inner = content.view
        inner.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 24),
            inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -24),
            inner.topAnchor.constraint(equalTo: box.topAnchor, constant: 24),
            inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -24),
        ])
        view = box
    }
}

/// Every hint of the workflow below each other, to check the texts.
private struct EveryHint: View {
    let model: AppModel

    private static let notices: [Notice] = [
        .busy, .noEngineInstalled,
        .microphoneUnavailable(.noMicrophone), .microphoneUnavailable(.notPermitted),
        .microphoneUnavailable(.noAnswer), .microphoneUnavailable(.failed),
        .stoppedBeforeRecording, .recordingEndedEarly(.deviceLost), .recordingEndedEarly(.limitReached),
        .noTextRecognized, .incomplete,
        .usedOtherEngine(used: .apple, insteadOf: .cohereNano, reason: .engineNotInstalled),
        .usedOtherEngine(used: .apple, insteadOf: .cohereNano, reason: .languageUnsupported),
        .usedOtherEngine(used: .parakeetUltra, insteadOf: .cohereNano, reason: .loadFailed),
        .usedOtherEngine(used: .cohereNano, insteadOf: .cohereLarge, reason: .recognitionTimedOut),
        .dictationFailed(.engineNotInstalled), .dictationFailed(.languageUnsupported),
        .dictationFailed(.loadFailed), .dictationFailed(.recognitionFailed),
        .textOnClipboard(.permissionMissing), .textOnClipboard(.targetGone),
        .textOnClipboard(.targetNotReachable), .textOnClipboard(.fieldChanged),
        .textOnClipboard(.insertionRejected), .textLost, .lastTextCopied, .clipboardUnavailable,
    ]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(400), alignment: .leading), count: 2), spacing: 10) {
            ForEach(Self.notices.indices, id: \.self) { index in
                StatusView(line: StatusLine(Self.notices[index], id: UUID(), in: model))
                    .background(.background, in: .rect(cornerRadius: StatusView.cornerRadius))
            }
        }
        .padding(20)
    }
}
#endif

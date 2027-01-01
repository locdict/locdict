import Foundation
import LocDictCore

/// What the app says about its state at this moment, in the language of the interface.
///
/// The indicator on screen, the symbol in the menu bar and the line in the menu all show this one
/// value, so they can never contradict each other. There is none while the app is ready.
struct StatusLine: Equatable {
    enum Tone: Equatable {
        case neutral, recording, warning
    }

    enum Activity: Equatable {
        case none
        /// Something is going on and nobody knows how long it takes.
        case running
        /// `fraction` runs from 0 to 1.
        case progress(fraction: Double, text: String)
    }

    /// The hint that is part of the line, and how long it stays.
    struct Hint: Equatable {
        var id: UUID
        var duration: Duration
    }

    /// Name of an SF symbol.
    var symbol: String
    var title: String
    /// A second, smaller line.
    var detail: String?
    var tone = Tone.neutral
    var activity = Activity.none
    var hint: Hint?
    /// For a line that can hold for hours: after this time it leaves the indicator on the screen.
    /// The menu bar keeps saying it. `nil`: shown as long as it holds.
    var timeInIndicator: Duration?

    /// The symbol in the menu bar while the app is ready.
    static let readySymbol = "mic"

    /// Title and progress in one line, for the menu.
    var summary: String {
        if case .progress(_, let text) = activity { "\(title) \(text)" } else { title }
    }
}

extension AppModel {
    /// What there is to say now, the most important first. `nil` while the app is ready.
    var statusLine: StatusLine? {
        dictationLine
            ?? notice.map { StatusLine($0.notice, id: $0.id, in: self) }
            ?? preparationLine
            ?? programLine
    }

    /// The name of a model as the settings show it.
    func modelName(_ id: EngineID) -> String {
        // The list is still empty in the first moments after the start.
        let descriptor = models.first { $0.id == id }?.descriptor ?? ModelCatalog.standard.descriptor(for: id)
        return descriptor?.name ?? id.rawValue
    }

    private var language: InterfaceLanguage { settings.interfaceLanguage }

    private var dictationLine: StatusLine? {
        switch phase {
        case .idle:
            return nil
        case .opening, .recording:
            return StatusLine(
                symbol: "mic.fill", title: language.string("Recording…"),
                detail: isPreparing ? language.string("Model is still loading…") : nil,
                tone: .recording)
        case .loadingEngine:
            return StatusLine(symbol: "hourglass", title: language.string("Preparing model…"), activity: .running)
                .refusing(notice, in: self)
        case .finishing, .recognizing, .processing, .inserting:
            return StatusLine(symbol: "waveform", title: language.string("Processing…"), activity: .running)
                .refusing(notice, in: self)
        }
    }

    private var isPreparing: Bool {
        switch preparation {
        case .downloading, .loading: true
        case .failed, nil: false
        }
    }

    private var preparationLine: StatusLine? {
        // The setup has its own window and says there that a model is being loaded.
        guard setupFinished, let preparation else { return nil }
        var line: StatusLine
        switch preparation {
        case .downloading(let id, let fraction):
            let fraction = min(max(fraction, 0), 1)
            let percent = fraction.formatted(
                .percent.precision(.fractionLength(0)).rounded(rule: .down).locale(language.locale))
            line = StatusLine(
                symbol: "arrow.down.circle", title: language.string("Downloading \(modelName(id))…"),
                activity: .progress(fraction: fraction, text: percent))
        case .loading(let id):
            line = StatusLine(
                symbol: "hourglass", title: language.string("Loading \(modelName(id))…"), activity: .running)
        case .failed(let id):
            line = StatusLine(
                symbol: "exclamationmark.triangle", title: language.string("\(modelName(id)) is not ready"),
                tone: .warning, timeInIndicator: .seconds(6))
        }
        // A failure can stand for hours. It must not hide that a program uses the app: then the
        // line says so and stays in the indicator as long as the program is at work.
        if let program = programLine {
            line.detail = program.title
            line.timeInIndicator = nil
        }
        return line
    }

    /// Always shown: nobody should be able to use the app without the user seeing it.
    private var programLine: StatusLine? {
        guard transcriptionsForPrograms > 0 else { return nil }
        return StatusLine(
            symbol: "waveform.badge.magnifyingglass",
            title: language.string("A program is having an audio file transcribed"))
    }
}

// MARK: - Hints

extension StatusLine {
    /// The line for a hint of the workflow.
    @MainActor
    init(_ notice: Notice, id: UUID, in model: AppModel) {
        let text = notice.text(in: model)
        self.init(
            symbol: notice.symbol, title: text.title, detail: text.detail,
            tone: notice.isWarning ? .warning : .neutral,
            hint: Hint(id: id, duration: notice.duration))
    }

    /// The key was pressed again while the previous dictation is still being processed. This is
    /// the moment the hint is about, so it does not wait until the processing is over.
    @MainActor
    fileprivate func refusing(_ shown: ShownNotice?, in model: AppModel) -> StatusLine {
        guard let shown, shown.notice == .busy else { return self }
        var line = self
        line.detail = shown.notice.text(in: model).title
        line.hint = Hint(id: shown.id, duration: shown.notice.duration)
        return line
    }
}

extension Notice {
    fileprivate var isWarning: Bool {
        switch self {
        case .noTextRecognized, .textOnClipboard, .stoppedBeforeRecording, .lastTextCopied: false
        case .busy, .noEngineInstalled, .microphoneUnavailable, .recordingEndedEarly, .usedOtherEngine,
             .incomplete, .dictationFailed, .textLost, .clipboardUnavailable: true
        }
    }

    fileprivate var duration: Duration {
        // The way out of a lost text takes a moment to read and to follow.
        if self == .textLost { return .seconds(10) }
        return isWarning ? .seconds(6) : .seconds(3)
    }

    fileprivate var symbol: String {
        switch self {
        case .microphoneUnavailable, .recordingEndedEarly(.deviceLost): "mic.slash"
        case .noTextRecognized, .stoppedBeforeRecording: "waveform.slash"
        case .textOnClipboard, .lastTextCopied: "document.on.clipboard"
        case .busy, .noEngineInstalled, .recordingEndedEarly(.limitReached), .usedOtherEngine, .incomplete,
             .dictationFailed, .textLost, .clipboardUnavailable: "exclamationmark.triangle"
        }
    }

    @MainActor
    fileprivate func text(in model: AppModel) -> (title: String, detail: String?) {
        let language = model.settings.interfaceLanguage
        func text(_ title: LocalizedStringResource, _ detail: LocalizedStringResource? = nil) -> (String, String?) {
            (language.string(title), detail.map(language.string))
        }

        switch self {
        case .busy:
            return text("New dictation was not recorded", "The previous one was still being processed.")
        case .noEngineInstalled:
            return text("No model is installed", "Settings: Dictation, Manage Models…")

        case .microphoneUnavailable(.noMicrophone):
            return text("No microphone found", "Please connect a microphone.")
        case .microphoneUnavailable(.notPermitted):
            return text("Microphone is not allowed", "Settings: General, Permissions")
        case .microphoneUnavailable(.noAnswer):
            return text("Microphone does not respond", "Please try again.")
        case .microphoneUnavailable(.failed):
            return text("Microphone could not be started", "Please try again.")

        case .stoppedBeforeRecording:
            return text("Nothing was recorded", "The microphone was not ready yet.")
        case .recordingEndedEarly(.deviceLost):
            return text("Microphone was disconnected", "The recording ended early.")
        case .recordingEndedEarly(.limitReached):
            return text("Recording was stopped", "The maximum length was reached.")

        case .noTextRecognized:
            return text("No text recognized")
        case .usedOtherEngine(let used, let insteadOf, let reason):
            let name = model.modelName(insteadOf)
            let detail: LocalizedStringResource = switch reason {
            case .engineNotInstalled: "\(name) is not installed."
            case .languageUnsupported: "\(name) does not support this language."
            case .loadFailed, .loadTimedOut: "\(name) could not be loaded."
            case .recognitionFailed, .recognitionTimedOut, .cancelled: "\(name) gave no result."
            }
            return text("Recognized with \(model.modelName(used))", detail)
        case .incomplete:
            return text("Dictation is incomplete", "Missing parts are marked with ***.")
        case .dictationFailed(let reason):
            let detail: LocalizedStringResource = switch reason {
            case .engineNotInstalled: "The model is not installed."
            case .languageUnsupported: "The model does not support this language."
            case .loadFailed, .loadTimedOut: "The model could not be loaded."
            case .recognitionFailed, .recognitionTimedOut, .cancelled: "The recognition gave no result."
            }
            return text("Dictation failed", detail)

        case .textOnClipboard(let reason):
            let detail: LocalizedStringResource = switch reason {
            case .permissionMissing: "The permission to insert text is missing."
            case .targetGone: "The app is no longer open."
            case .targetNotReachable: "The app did not come to the front."
            case .fieldChanged: "The cursor is in a different field."
            case .insertionRejected: "The app did not accept the text."
            }
            return text("Text is ready (⌘V)", detail)
        case .textLost:
            return text("Text could not be inserted", "Menu: Copy Last Dictation")
        case .lastTextCopied:
            return text("Text is ready (⌘V)")
        case .clipboardUnavailable:
            return text("Clipboard is not available", "Please try again.")
        }
    }
}

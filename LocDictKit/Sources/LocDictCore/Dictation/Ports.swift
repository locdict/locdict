import Foundation

// The dictation workflow reaches every device and every system service through one of these
// protocols. Tests replace them with doubles, so a whole dictation runs with an audio clip
// instead of a microphone.

/// The microphone.
///
/// The workflow calls `start`, `stop` and `abort` one after the other, never at the same time.
/// `snapshot` may come at any time in between. Every call must return within a few seconds even
/// when the audio system does not answer; an implementation that may block does so off the main
/// thread and gives up on its own.
public protocol AudioCapture: Sendable {
    /// Opens the microphone and starts recording. Returns once audio is arriving.
    /// Throws a `CaptureError`; the microphone is closed then, and nothing needs to be aborted.
    ///
    /// `onEnd` is called at most once, and only if this recording stops by itself, for example
    /// because the microphone was unplugged. It belongs to this recording: a later recording
    /// gets its own.
    func start(onEnd: @escaping @Sendable (CaptureEndReason) -> Void) async throws

    /// Records for `tail` more seconds, closes the microphone and returns everything recorded.
    /// The workflow waits for this answer without a limit of its own.
    func stop(tail: TimeInterval) async -> AudioClip

    /// Closes the microphone and throws the recording away. Safe to call when nothing is open.
    func abort() async

    /// What the running recording holds from `sample` on, without ending it. May come at any
    /// time, also while `stop` waits for the tail. Empty when no recording is running.
    func snapshot(from sample: Int) async -> AudioClip
}

/// The engine a dictation uses, and whether it stands in for the selected one.
public struct EngineChoice: Sendable {
    public struct Replaced: Sendable, Equatable {
        /// The engine the user selected.
        public var engine: EngineID
        /// Why it cannot start a dictation.
        public var reason: RecognitionFailure

        public init(engine: EngineID, reason: RecognitionFailure) {
            self.engine = engine
            self.reason = reason
        }
    }

    public var candidate: EngineCandidate
    /// Set when the selected engine cannot start a dictation and `candidate` takes its place.
    /// The user is told so with every dictation.
    public var replaces: Replaced?

    public init(_ candidate: EngineCandidate, replaces: Replaced? = nil) {
        self.candidate = candidate
        self.replaces = replaces
    }
}

/// Knows which speech engines exist and which one the user selected.
public protocol EngineDirectory: Sendable {
    /// The engine a dictation would use right now: the selected one if it can start a dictation,
    /// otherwise another one that can. `nil` when there is none.
    func current(for language: LanguageChoice) async -> EngineChoice?

    /// Another engine that can take over right now when `engine` fails, or `nil`.
    func substitute(for engine: EngineID, language: LanguageChoice) async -> EngineCandidate?
}

/// How finished text gets into the target app.
public enum InsertionStyle: String, Sendable, Codable, CaseIterable {
    /// Typed as keyboard input; the clipboard stays untouched.
    case typing
    /// Put on the clipboard, pasted with ⌘V, then the previous clipboard content is restored.
    case paste
}

/// The settings a dictation needs. Read when it starts and kept unchanged until it ends.
public struct DictationSettings: Sendable, Equatable {
    public var mode: TriggerMode
    public var language: LanguageChoice
    /// Apply the user's word list.
    public var useVocabulary: Bool
    public var correction: CorrectionLevel
    /// Fit capitalization and spaces to the text around the cursor.
    public var adaptToContext: Bool
    public var insertion: InsertionStyle
    /// Show the text in a window of its own while the user is still speaking.
    public var preview: Bool

    public init(
        mode: TriggerMode = .hold,
        language: LanguageChoice = .automatic,
        useVocabulary: Bool = true,
        correction: CorrectionLevel = .corrected,
        adaptToContext: Bool = true,
        insertion: InsertionStyle = .typing,
        preview: Bool = false
    ) {
        self.mode = mode
        self.language = language
        self.useVocabulary = useVocabulary
        self.correction = correction
        self.adaptToContext = adaptToContext
        self.insertion = insertion
        self.preview = preview
    }
}

public protocol DictationSettingsSource: Sendable {
    func dictationSettings() async -> DictationSettings
}

/// Supplies the user's word list. It is read again for every dictation, so a change to the
/// file takes effect at once.
public protocol VocabularySource: Sendable {
    func vocabulary() async -> Vocabulary
}

/// A step on the way from speech to the finished text.
public enum TextStep: String, Sendable, CaseIterable {
    /// What the speech engine recognized, before any processing.
    case recognized
    /// After the user's word list was applied.
    case vocabulary
    /// After the correction rules were applied.
    case corrected
}

/// Receives the text of a dictation after every step, to see whether a step improved it.
///
/// Besides `TextDelivery` and `LivePreviewDisplay`, this is the only port that is given dictated
/// text, and the only one that keeps it. Only development
/// builds connect one; the package itself contains no implementation. Calls arrive one after the
/// other, and nothing waits for them.
public protocol TextTrace: Sendable {
    func step(_ step: TextStep, text: String, run: RunID) async
}

/// Applies the user's word list and the correction rules to recognized text.
public protocol TextProcessor: Sendable {
    /// `onStep` receives the text after every step that was carried out. Steps that are switched
    /// off in the settings are not reported.
    func process(
        _ text: String, language: SpeechLanguage?, settings: DictationSettings,
        onStep: (@Sendable (TextStep, String) async -> Void)?
    ) async -> String
}

/// The text processing of the app: word list first, then the correction rules.
public struct StandardTextProcessor: TextProcessor {
    private let vocabulary: any VocabularySource

    public init(vocabulary: any VocabularySource) {
        self.vocabulary = vocabulary
    }

    public func process(
        _ text: String, language: SpeechLanguage?, settings: DictationSettings,
        onStep: (@Sendable (TextStep, String) async -> Void)?
    ) async -> String {
        var result = text
        if settings.useVocabulary {
            result = await vocabulary.vocabulary().apply(to: result)
            await onStep?(.vocabulary, result)
        }
        if settings.correction != .off {
            result = RuleCorrector(level: settings.correction, language: language).correct(result)
            await onStep?(.corrected, result)
        }
        return result
    }
}

/// Puts the finished text where the user wants it.
///
/// The workflow calls these one after the other, in this order, for every dictation.
public protocol TextDelivery: Sendable {
    /// The dictation starts: remember which app is in front.
    func rememberTarget(for run: RunID) async
    /// The dictation ends: remember which field has the cursor.
    func rememberField(for run: RunID) async
    /// Insert the text at the remembered place. If that is not possible or not allowed, put it
    /// on the clipboard and say so. Text is never lost here. Returns within a few seconds even
    /// when the target app does not answer; the workflow waits without a limit of its own.
    func deliver(_ text: String, language: SpeechLanguage?, settings: DictationSettings, for run: RunID) async -> DeliveryOutcome
    /// The run is over: forget what was remembered for it.
    func forget(_ run: RunID) async
}

/// Shows the text of a running dictation while the user is still speaking.
///
/// A port of its own, because `DictationFeedback` is never given text. Calls arrive one after the
/// other; `nil` takes the text off the screen. An implementation keeps the text no longer than it
/// shows it, and writes it nowhere.
public protocol LivePreviewDisplay: Sendable {
    func show(_ text: LivePreviewText?) async
}

/// Shows the user what is going on. Receives no dictated text.
public protocol DictationFeedback: Sendable {
    func phaseChanged(_ phase: DictationPhase) async
    func show(_ notice: Notice) async
    func runFinished(_ summary: RunSummary, timing: RunTiming) async
}

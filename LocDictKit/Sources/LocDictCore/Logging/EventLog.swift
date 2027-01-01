import Foundation

/// The app's log. By construction it cannot contain dictated text.
///
/// An entry consists of a name and of values. Names are fixed at compile time, and values are
/// numbers, flags or fixed words. There is no way to pass a `String` that was built at run time,
/// so neither recognized text nor the content of other apps can end up in a log file.
public protocol EventLog: Sendable {
    func record(_ event: LogEvent)
}

public struct LogEvent: Sendable {
    public var name: StaticString
    public var values: [LogField]

    public init(_ name: StaticString, _ values: LogField...) {
        self.name = name
        self.values = values
    }

    /// One line without a timestamp, for example `run.finished ending=inserted audio=3.204`.
    public var line: String {
        ([name.description] + values.map(\.text)).joined(separator: " ")
    }
}

public struct LogField: Sendable {
    public var key: StaticString
    public var value: LogValue

    public init(_ key: StaticString, _ value: LogValue) {
        self.key = key
        self.value = value
    }

    var text: String { "\(key)=\(value.text)" }
}

public enum LogValue: Sendable {
    case count(Int)
    /// A duration in seconds, written with millisecond precision.
    case seconds(TimeInterval)
    case flag(Bool)
    /// A loudness between 0 and 1, written with four decimals.
    case level(Float)
    /// A word that is fixed at compile time.
    case word(StaticString)
    /// The identifier of a speech engine from the catalog.
    case engine(EngineID?)

    var text: String {
        switch self {
        case .count(let count): String(count)
        case .seconds(let seconds): String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), seconds)
        case .flag(let flag): flag ? "yes" : "no"
        case .level(let level): String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), Double(level))
        case .word(let word): word.description
        case .engine(let engine): engine.map(Self.safe) ?? "none"
        }
    }

    /// Engine identifiers are short catalog names. Anything else is cut down to what such a name
    /// may contain, so even a wrongly built identifier cannot carry a sentence into the log.
    private static func safe(_ engine: EngineID) -> String {
        String(engine.rawValue.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }.prefix(40))
    }
}

/// Throws every entry away. For tests and previews.
public struct NoLog: EventLog {
    public init() {}
    public func record(_ event: LogEvent) {}
}

/// How long the parts of a dictation took, and how loud the recording was. Figures only.
public struct RunTiming: Sendable, Equatable {
    /// From the trigger until the microphone was recording.
    public var triggerToRecording: TimeInterval?
    /// From the end of the recording until the text was delivered.
    public var releaseToText: TimeInterval?
    /// How often the preview was renewed while the user spoke. `nil`: the preview was off.
    public var previewPasses: Int?
    /// The loudest sample of the recording, and the loudest one of its quietest half second.
    /// A pause is whatever stays below a share of the first; the second tells whether the room
    /// does. It is an estimate from fixed half seconds, and `nil` for less than a second of audio.
    public var peakLevel: Float?
    public var floorLevel: Float?

    public init(triggerToRecording: TimeInterval? = nil, releaseToText: TimeInterval? = nil, previewPasses: Int? = nil) {
        self.triggerToRecording = triggerToRecording
        self.releaseToText = releaseToText
        self.previewPasses = previewPasses
    }
}

extension LogEvent {
    /// The log entry for a finished dictation.
    public static func runFinished(_ summary: RunSummary, timing: RunTiming) -> LogEvent {
        var event = LogEvent(
            "run.finished",
            LogField("run", .count(summary.run.number)),
            LogField("ending", .word(summary.ending.word)),
            LogField("audio", .seconds(summary.audioDuration)),
            LogField("engine", .engine(summary.engine)),
            LogField("fallback", .flag(summary.usedFallback)),
            LogField("gaps", .flag(summary.hasGaps)))
        if let start = timing.triggerToRecording { event.values.append(LogField("start", .seconds(start))) }
        if let text = timing.releaseToText { event.values.append(LogField("text", .seconds(text))) }
        if let passes = timing.previewPasses { event.values.append(LogField("preview", .count(passes))) }
        if let peak = timing.peakLevel { event.values.append(LogField("peak", .level(peak))) }
        if let floor = timing.floorLevel { event.values.append(LogField("floor", .level(floor))) }
        return event
    }
}

extension RunSummary.Ending {
    var word: StaticString {
        switch self {
        case .inserted: "inserted"
        case .onClipboard(.permissionMissing): "clipboard-permission"
        case .onClipboard(.targetGone): "clipboard-target-gone"
        case .onClipboard(.targetNotReachable): "clipboard-target-not-reachable"
        case .onClipboard(.fieldChanged): "clipboard-field-changed"
        case .onClipboard(.insertionRejected): "clipboard-rejected"
        case .textLost: "text-lost"
        case .noText: "no-text"
        case .failed(.engineNotInstalled): "failed-not-installed"
        case .failed(.languageUnsupported): "failed-language"
        case .failed(.loadFailed): "failed-load"
        case .failed(.loadTimedOut): "failed-load-timeout"
        case .failed(.recognitionFailed): "failed-recognition"
        case .failed(.recognitionTimedOut): "failed-recognition-timeout"
        case .failed(.cancelled): "failed-cancelled"
        case .microphoneUnavailable(.noMicrophone): "microphone-none"
        case .microphoneUnavailable(.notPermitted): "microphone-not-permitted"
        case .microphoneUnavailable(.noAnswer): "microphone-no-answer"
        case .microphoneUnavailable(.failed): "microphone-failed"
        case .stoppedBeforeRecording: "stopped-early"
        }
    }
}

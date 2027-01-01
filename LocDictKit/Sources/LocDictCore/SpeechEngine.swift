import Foundation

/// A spoken language, identified by its ISO 639-1 code ("de", "en").
public struct SpeechLanguage: Hashable, Sendable, Codable, RawRepresentable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
    }

    public static let german = SpeechLanguage(rawValue: "de")
    public static let english = SpeechLanguage(rawValue: "en")

    public var description: String { rawValue }
}

/// Which language a dictation is expected in.
public enum LanguageChoice: Hashable, Sendable, Codable {
    /// Let the engine detect the language, if it can.
    case automatic
    case fixed(SpeechLanguage)
}

/// Stable identifier of a speech engine, for example "apple" or "cohere-nano".
public struct EngineID: Hashable, Sendable, Codable, RawRepresentable, CustomStringConvertible {
    public var rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// Whether an engine can be used right now.
public enum EngineReadiness: Sendable, Equatable {
    /// Loaded into memory; recognition starts at once.
    case ready
    /// Present on this Mac but not in memory yet; `load()` makes it ready without any download.
    case installed
    /// The model or language pack is not on this Mac. Getting it needs a download the user confirms.
    case notInstalled
    /// The engine cannot work in the requested language.
    case languageUnsupported
    /// The engine cannot run on this Mac at all (system too old, not enough memory, damaged model).
    case unavailable(EngineUnavailableReason)

    /// `true` when a dictation may start with this engine without asking the user for anything.
    public var canStartDictation: Bool {
        self == .ready || self == .installed
    }
}

public enum EngineUnavailableReason: Sendable, Equatable {
    case systemTooOld
    case insufficientMemory
    case modelDamaged
    case other
}

/// What can go wrong while loading an engine or recognizing audio.
///
/// Errors never carry recognized text or audio, so they are safe to log.
public enum EngineError: Error, Sendable, Equatable {
    case notInstalled
    case languageUnsupported
    case loadFailed(reason: String)
    case recognitionFailed(reason: String)
    case cancelled
}

/// Settings for one recognition request.
public struct TranscriptionOptions: Sendable, Equatable {
    public var language: LanguageChoice
    /// Words the user expects to dictate. Engines that support hints may use them; others ignore them.
    public var vocabulary: [String]

    public init(language: LanguageChoice = .automatic, vocabulary: [String] = []) {
        self.language = language
        self.vocabulary = vocabulary
    }
}

/// One way to turn speech into text. Apple's recognizer and each additional model implement this.
///
/// Rules every implementation follows:
/// - It works on this Mac only. It never opens a network connection; downloads are a separate,
///   user-confirmed operation of the model store.
/// - It never writes audio or recognized text to a log or to disk.
/// - It recognizes one request at a time. The caller waits for one answer before it asks again,
///   with one exception: after a time limit it stops waiting, and its next request may arrive
///   while the engine is still busy with the abandoned one. The engine lets that request wait
///   its turn; it never runs two recognitions at once.
public protocol SpeechEngine: Sendable {
    var id: EngineID { get }

    /// The current state for the given language choice. Cheap; may be asked before every
    /// dictation. Answers at once, also while the engine is loading or recognizing.
    func readiness(for language: LanguageChoice) async -> EngineReadiness

    /// Loads the engine into memory. Does nothing when it is already loaded. Calls that arrive
    /// while a load is in progress wait for that load instead of starting a second one.
    /// Throws `EngineError.notInstalled` instead of downloading anything.
    func load() async throws

    /// Frees the memory the engine holds. Safe to call when nothing is loaded.
    func unload() async

    /// Takes the engine out of use for good: when this returns, it reads none of its files any
    /// more and never loads again. Called before the files of a model are deleted. An engine
    /// that has no files of its own just unloads.
    func retire() async

    /// Recognizes the speech in `clip`. Loads the engine first if necessary.
    /// Honors task cancellation by throwing `EngineError.cancelled`.
    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript
}

extension SpeechEngine {
    public func retire() async {
        await unload()
    }
}

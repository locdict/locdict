import Foundation
import LocDictCore
import Speech
import Synchronization

/// Speech recognition that comes with macOS. Works entirely on this Mac.
///
/// It is the engine that works without a model download, and the one that takes over when an
/// additional model fails. macOS may still need a language pack; this engine never fetches one
/// on its own. `installLanguagePack` does that, after the user agreed.
public actor AppleSpeechEngine: SpeechEngine {
    public nonisolated let id = EngineID.apple

    private let system: any AppleSpeechSystem
    /// How long the answer of macOS about its languages is reused.
    private let inventoryLifetime: Duration
    private var inventory: (value: [AppleTranscriberInventory], taken: ContinuousClock.Instant)?
    /// The language asked about last. `load()` has no language of its own.
    private var lastLanguage = LanguageChoice.automatic
    private var loaded: AppleRecognizerChoice?
    private let gate = SerialGate()

    public init() {
        self.init(system: MacSpeechSystem())
    }

    init(system: any AppleSpeechSystem, inventoryLifetime: Duration = .seconds(5)) {
        self.system = system
        self.inventoryLifetime = inventoryLifetime
    }

    public func readiness(for language: LanguageChoice) async -> EngineReadiness {
        lastLanguage = language
        return await decision(for: language).readiness
    }

    /// Prepares the recognizer for the language that was asked about last (at first: the
    /// language of the system). Never downloads a language pack.
    public func load() async throws {
        let choice = try await decision(for: lastLanguage).installedChoice()
        do {
            try await gate.enter()
            defer { gate.leave() }
            guard loaded != choice else { return }
            try await system.prepare(choice)
            loaded = choice
        } catch {
            throw engineError(for: error) { .loadFailed(reason: $0) }
        }
    }

    public func unload() async {
        // A cancelled caller leaves the models where they are.
        guard (try? await gate.enter()) != nil else { return }
        defer { gate.leave() }
        loaded = nil
        await system.releaseModels()
    }

    public func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        lastLanguage = options.language
        let choice = try await decision(for: options.language).installedChoice()
        guard !clip.isEmpty else { return Transcript(language: choice.language) }
        do {
            try await gate.enter()
            defer { gate.leave() }
            let text = try await system.recognize(
                clip, with: choice, hints: AppleSpeechDecision.hints(from: options.vocabulary))
            try Task.checkCancellation()
            return Transcript(text: text, duration: clip.duration, language: choice.language)
        } catch {
            throw engineError(for: error) { .recognitionFailed(reason: $0) }
        }
    }

    /// Downloads the language pack macOS needs for `language`. Call this only after the user
    /// agreed to the download. Returns at once when the pack is already there.
    ///
    /// - Parameter onProgress: Receives values from 0 to 1, on any thread.
    public func installLanguagePack(
        for language: LanguageChoice, onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let choice: AppleRecognizerChoice
        switch await decision(for: language) {
        case .installed: return
        case .notInstalled(let missing): choice = missing
        case .languageUnsupported: throw EngineError.languageUnsupported
        case .unavailable: throw EngineError.loadFailed(reason: AppleSpeechDecision.unavailableReason)
        }
        do {
            try await system.install(choice, onProgress: onProgress)
            try Task.checkCancellation()
        } catch {
            throw engineError(for: error) { .loadFailed(reason: $0) }
        }
        // macOS may return without the pack and try again later by itself.
        inventory = nil
        guard case .installed = await decision(for: language) else { throw EngineError.notInstalled }
    }

    // MARK: - Internals

    private func decision(for language: LanguageChoice) async -> AppleSpeechDecision {
        AppleSpeechDecision(
            language: language, inventory: await currentInventory(),
            preferredLanguages: system.preferredLanguages)
    }

    private func currentInventory() async -> [AppleTranscriberInventory] {
        if let inventory, inventory.taken.duration(to: .now) < inventoryLifetime { return inventory.value }
        let value = await system.inventory()
        inventory = (value, .now)
        return value
    }

    /// Translates any error into one that is safe to log: only the error's domain and number are
    /// kept, never its message.
    private func engineError(for error: any Error, otherwise: (String) -> EngineError) -> EngineError {
        if Task.isCancelled { return .cancelled }
        if let error = error as? EngineError { return error }
        // The analysis was ended from the inside. Reporting that as "cancelled" would make the
        // caller drop the dictation as if the user had cancelled it.
        if error is CancellationError { return otherwise("ended early") }
        let details = error as NSError
        if details.domain == SFSpeechErrorDomain, details.code == SFSpeechError.Code.noModel.rawValue {
            inventory = nil
            return .notInstalled
        }
        return otherwise("\(details.domain) \(details.code)")
    }
}

// MARK: - Decision

/// Apple's two recognizers, in order of preference.
enum AppleTranscriber: Sendable, Equatable {
    /// The more accurate one. It ignores vocabulary hints and does not run on every Mac.
    case speech
    /// The recognizer behind the system's own dictation: runs on older Macs, knows more
    /// languages, takes vocabulary hints.
    case dictation
}

/// What macOS says about one of its recognizers.
struct AppleTranscriberInventory: Sendable, Equatable {
    var transcriber: AppleTranscriber
    /// Everything it can work in, including languages that need a download first.
    /// Empty when the recognizer does not run on this Mac.
    var supported: [Locale]
    var installed: [Locale]
}

/// The recognizer and the regional variant of the language to use.
struct AppleRecognizerChoice: Sendable, Equatable {
    var transcriber: AppleTranscriber
    var locale: Locale

    var language: SpeechLanguage? {
        locale.language.languageCode.map { SpeechLanguage(rawValue: $0.identifier) }
    }
}

/// Which recognizer to use for a language, and whether it can start right now. Pure logic.
enum AppleSpeechDecision: Sendable, Equatable {
    case installed(AppleRecognizerChoice)
    case notInstalled(AppleRecognizerChoice)
    case languageUnsupported
    case unavailable

    static let unavailableReason = "not available on this Mac"

    /// - Parameters:
    ///   - inventory: The recognizers in order of preference; the first that knows the language is used.
    ///   - preferredLanguages: The user's languages as set in macOS ("de-DE", "en-GB"), most
    ///     important first. The first one counts for "automatic": Apple does not detect languages.
    init(language: LanguageChoice, inventory: [AppleTranscriberInventory], preferredLanguages: [String]) {
        guard inventory.contains(where: { !$0.supported.isEmpty }) else {
            self = .unavailable
            return
        }
        let tag = switch language {
        case .automatic: preferredLanguages.first ?? "en"
        case .fixed(let language): language.rawValue
        }
        let wanted = Locale.Language(identifier: tag)
        guard let code = wanted.languageCode else {
            self = .languageUnsupported
            return
        }

        // Regions to try: the one asked for, the user's own for this language, the usual one.
        let regions = [wanted.region]
            + preferredLanguages.map { Locale.Language(identifier: $0) }
                .filter { $0.languageCode == code }
                .map { Self.region(of: $0) }
            + [Self.region(of: Locale.Language(languageCode: code))]

        for entry in inventory {
            let variants = entry.supported
                .filter { $0.language.languageCode == code }
                .sorted { $0.identifier < $1.identifier }
            guard !variants.isEmpty else { continue }
            let installedIDs = Set(entry.installed.map { $0.identifier(.bcp47) })
            let present = variants.filter { installedIDs.contains($0.identifier(.bcp47)) }
            // A variant that is already here beats a better matching one that needs a download.
            if let locale = Self.best(of: present, regions: regions) {
                self = .installed(AppleRecognizerChoice(transcriber: entry.transcriber, locale: locale))
                return
            }
            if let locale = Self.best(of: variants, regions: regions) {
                self = .notInstalled(AppleRecognizerChoice(transcriber: entry.transcriber, locale: locale))
                return
            }
        }
        self = .languageUnsupported
    }

    var readiness: EngineReadiness {
        switch self {
        case .installed: .ready
        case .notInstalled: .notInstalled
        case .languageUnsupported: .languageUnsupported
        case .unavailable: .unavailable(.other)
        }
    }

    func installedChoice() throws(EngineError) -> AppleRecognizerChoice {
        switch self {
        case .installed(let choice): return choice
        case .notInstalled: throw .notInstalled
        case .languageUnsupported: throw .languageUnsupported
        case .unavailable: throw .loadFailed(reason: Self.unavailableReason)
        }
    }

    /// Apple asks for at most 100 short phrases.
    static func hints(from vocabulary: [String]) -> [String] {
        var seen = Set<String>()
        let phrases = vocabulary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return Array(phrases.prefix(100))
    }

    private static func best(of variants: [Locale], regions: [Locale.Region?]) -> Locale? {
        for case let region? in regions {
            if let match = variants.first(where: { $0.language.region == region }) { return match }
        }
        return variants.first
    }

    /// The region of a language, or the usual one if it names none ("de" → DE, "zh-Hant" → TW).
    private static func region(of language: Locale.Language) -> Locale.Region? {
        language.region ?? Locale.Language(identifier: language.maximalIdentifier).region
    }
}

// MARK: - One at a time

/// Lets one caller in at a time, the others wait in order. Waiting ends when the task is cancelled.
final class SerialGate: Sendable {
    private struct State {
        var occupied = false
        var waiting: [(ticket: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    }

    private let state = Mutex(State())

    /// Every successful `enter` needs exactly one `leave`.
    func enter() async throws {
        let ticket = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let answer: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if state.occupied {
                        state.waiting.append((ticket, continuation))
                        return nil
                    }
                    state.occupied = true
                    return .success(())
                }
                if let answer { continuation.resume(with: answer) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiting.firstIndex { $0.ticket == ticket }.map { state.waiting.remove(at: $0).continuation }
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func leave() {
        let next = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            if state.waiting.isEmpty {
                state.occupied = false
                return nil
            }
            // The place is handed on; `occupied` stays true.
            return state.waiting.removeFirst().continuation
        }
        next?.resume()
    }
}

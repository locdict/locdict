import Foundation
import LocDictCore

/// Holds one model in memory and gives access to it: loads it once, lets one recognition run at
/// a time and maps every failure to `EngineError`.
///
/// Loading and recognizing run outside this actor, so `readiness(for:)` answers at once even
/// while they are going on.
actor ModelHost<Model: Sendable> {
    /// Loads the model from the folder that directly contains its files.
    typealias Loader = @concurrent @Sendable (URL) async throws -> Model
    /// Returns the recognized text. The language is `nil` when the model is to decide itself.
    typealias Recognizer = @concurrent @Sendable (Model, [Float], SpeechLanguage?) async throws -> String

    /// Shorter clips are extended with silence: the models refuse them.
    static var shortestClip: TimeInterval { 0.3 }

    private let store: ModelStore
    private let manifest: ModelManifest
    private let languages: LanguageSupport
    private let loader: Loader
    private let recognizer: Recognizer

    private var loaded: Model?
    private var loading: Task<Model, any Error>?
    /// Set when `unload()` arrives during a load; cleared when somebody asks for the model again.
    private var discardWhenLoaded = false
    /// Set by `retire()`: this host never loads again.
    private var retired = false
    /// Ends when the most recently requested recognition has ended.
    private var lastTurn: Task<Void, Never>?
    /// How many loads were started. Lets tests see that simultaneous requests share one.
    private(set) var loadCount = 0

    init(
        store: ModelStore, manifest: ModelManifest, languages: LanguageSupport,
        loader: @escaping Loader, recognizer: @escaping Recognizer
    ) {
        self.store = store
        self.manifest = manifest
        self.languages = languages
        self.loader = loader
        self.recognizer = recognizer
    }

    func readiness(for language: LanguageChoice) -> EngineReadiness {
        guard !retired else { return .notInstalled }
        // The files come first: a list of models must never show a model as installed that is
        // not, only because the language does not fit.
        switch store.state(of: manifest) {
        case .notInstalled: return .notInstalled
        // Not the same as "not installed": files that are there but wrong are never replaced
        // unasked. The user is told and decides.
        case .damaged: return .unavailable(.modelDamaged)
        case .installed: break
        }
        guard supports(language) else { return .languageUnsupported }
        return loaded == nil ? .installed : .ready
    }

    func load() async throws {
        _ = try await model()
    }

    /// Lets go of the model. A load in progress is waited for, so that afterwards nothing reads
    /// the model files any more. A running recognition keeps the model until it has ended.
    func unload() async {
        loaded = nil
        guard let loading else { return }
        discardWhenLoaded = true
        _ = await loading.result
    }

    /// Lets go of the model for good. When this returns, no load is under way and none starts
    /// again, so the model files can be deleted. A request that was waiting for the model fails
    /// with "not installed": it neither loads the model a second time nor gets the one that was
    /// just loaded. Only a recognition that is already running goes on with what is in memory.
    /// When the model is installed again, a new host is made for it.
    func retire() async {
        retired = true
        await unload()
    }

    func transcribe(_ clip: AudioClip, language: LanguageChoice) async throws -> Transcript {
        guard supports(language) else { throw EngineError.languageUnsupported }
        guard !clip.isEmpty else { return Transcript() }
        let hint: SpeechLanguage? = if case .fixed(let fixed) = language { fixed } else { nil }

        // Each request waits for the one before it, also when that one was cancelled and is
        // still coming to its end.
        let previous = lastTurn
        let recognizer = recognizer
        let turn = Task {
            await previous?.value
            try Task.checkCancellation()
            let model = try await model()
            try Task.checkCancellation()
            let padding = max(0, Self.shortestClip - clip.duration)
            let text = try await recognizer(model, clip.padded(trailing: padding).samples, hint)
            try Task.checkCancellation()
            return Transcript(text: text, duration: clip.duration)
        }
        lastTurn = Task { _ = await turn.result }

        do {
            return try await withTaskCancellationHandler {
                try await turn.value
            } onCancel: {
                turn.cancel()
            }
        } catch {
            // The library may report a cancellation as one of its own errors.
            if turn.isCancelled || error is CancellationError { throw EngineError.cancelled }
            if let error = error as? EngineError { throw error }
            // The library's message is left out: it can contain paths.
            throw EngineError.recognitionFailed(reason: "the model reported an error")
        }
    }

    private func supports(_ language: LanguageChoice) -> Bool {
        if case .fixed(let fixed) = language { languages.includes(fixed) } else { true }
    }

    private func model() async throws -> Model {
        guard !retired else { throw EngineError.notInstalled }
        if let loaded { return loaded }
        discardWhenLoaded = false
        if let loading { return try await usable(loading.value) }

        // Checked before every load: with a missing weight or program file the library crashes
        // instead of throwing.
        guard store.state(of: manifest) == .installed else { throw EngineError.notInstalled }
        loadCount += 1
        let folder = store.folder(for: manifest)
        let loader = loader
        // A task of its own: a caller that gives up must not end the load for the others.
        let task = Task { () async throws -> Model in
            defer { loading = nil }
            do {
                let model = try await loader(folder)
                if !discardWhenLoaded { loaded = model }
                return model
            } catch {
                throw EngineError.loadFailed(reason: "the model files could not be loaded")
            }
        }
        loading = task
        return try await usable(task.value)
    }

    /// A model that arrives after `retire()` is not handed out any more.
    private func usable(_ model: Model) throws -> Model {
        guard !retired else { throw EngineError.notInstalled }
        return model
    }
}

extension ModelManifest {
    /// The given list, or the one that ships with the app.
    static func resolve(_ manifest: ModelManifest?, for engine: EngineID) throws -> ModelManifest {
        if let manifest { return manifest }
        guard let bundled = try bundled(for: engine) else { throw ModelStoreError.invalidManifest("id") }
        return bundled
    }
}

extension ModelCatalog {
    /// The languages the standard catalog lists for a model.
    static func languages(of engine: EngineID) -> LanguageSupport {
        standard.descriptor(for: engine)?.languages ?? .listed([])
    }
}

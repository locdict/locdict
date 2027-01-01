import LocDictCore

/// Knows the engines of this Mac and decides which one a dictation gets.
///
/// There is exactly one instance per model, so a model is in memory at most once and never
/// recognizes two requests at the same time.
///
/// When the selected model cannot start a dictation, or fails on the way, another one steps in:
/// Apple's recognition first, then the other installed models in the order of the list. Only an
/// engine that says it can start is ever chosen, and the user is told which one and why.
public actor EngineRegistry: EngineDirectory {
    private let catalog: ModelCatalog
    private let offered: [ModelDescriptor]
    private let make: @Sendable (EngineID) -> (any SpeechEngine)?
    private let selection: @Sendable () async -> EngineID
    private var engines: [EngineID: any SpeechEngine] = [:]
    private var removing: Set<EngineID> = []

    /// - Parameters:
    ///   - selection: The model selected in the settings, asked for every dictation.
    ///   - make: Creates the engine of a model. Called at most once per model.
    public init(
        catalog: ModelCatalog = .standard,
        machine: Machine,
        selection: @escaping @Sendable () async -> EngineID,
        make: @escaping @Sendable (EngineID) -> (any SpeechEngine)?
    ) {
        self.catalog = catalog
        self.offered = catalog.offered(on: machine)
        self.selection = selection
        self.make = make
    }

    /// The engine of a model offered on this Mac, or `nil`.
    public func engine(_ id: EngineID) -> (any SpeechEngine)? {
        guard offered.contains(where: { $0.id == id }), !removing.contains(id) else { return nil }
        if let engine = engines[id] { return engine }
        let engine = make(id)
        engines[id] = engine
        return engine
    }

    /// The model selected in the settings with its engine and its name, whatever state it is in:
    /// for callers that use exactly this model or none. `nil` when it is not offered on this Mac.
    public func selected() async -> (candidate: EngineCandidate, name: String)? {
        let id = await selection()
        guard let descriptor = offered.first(where: { $0.id == id }), let engine = engine(id) else { return nil }
        return (EngineCandidate(engine: engine, profile: descriptor.profile), descriptor.name)
    }

    /// Every model offered on this Mac with its state, in the order of the list.
    public func overview(
        for language: LanguageChoice
    ) async -> [(descriptor: ModelDescriptor, readiness: EngineReadiness, isSelected: Bool)] {
        let selectedID = await selection()
        var rows: [(descriptor: ModelDescriptor, readiness: EngineReadiness, isSelected: Bool)] = []
        for descriptor in offered {
            let readiness = await engine(descriptor.id)?.readiness(for: language) ?? .notInstalled
            rows.append((descriptor, readiness, descriptor.id == selectedID))
        }
        return rows
    }

    /// Frees the memory of every engine but one. For the moment the user's choice changes: a model
    /// that is no longer chosen must not keep gigabytes. A recognition that is still running with
    /// one of them keeps its model until it has ended.
    public func unloadAll(except kept: EngineID) async {
        for (id, engine) in engines where id != kept {
            await engine.unload()
        }
    }

    /// Takes a model out of use and then runs `delete`.
    ///
    /// While its files are deleted, nothing reads them: the engine is retired first, a request
    /// that was waiting for it fails instead of loading it again, and no new engine is made until
    /// the files are gone. The next use of the model makes a new engine.
    ///
    /// A second request for a model that is already being removed does nothing and returns
    /// `false`: the first one may still be waiting for a load to end, and deleting now would take
    /// the files away from under it.
    @discardableResult
    public func remove(_ id: EngineID, delete: @Sendable () throws -> Void) async rethrows -> Bool {
        guard removing.insert(id).inserted else { return false }
        defer { removing.remove(id) }
        let engine = engines.removeValue(forKey: id)
        await engine?.retire()
        try delete()
        return true
    }

    public func current(for language: LanguageChoice) async -> EngineChoice? {
        let selected = await selection()
        let (candidate, state) = await candidate(selected, language)
        if let candidate { return EngineChoice(candidate) }
        guard let other = await substitute(for: selected, language: language) else { return nil }
        return EngineChoice(other, replaces: .init(engine: selected, reason: Self.reason(for: state)))
    }

    public func substitute(for engine: EngineID, language: LanguageChoice) async -> EngineCandidate? {
        // Apple first: it needs no download and nothing else in memory.
        let order = offered.map(\.id).filter { $0 == .apple } + offered.map(\.id).filter { $0 != .apple }
        for id in order where id != engine {
            if let candidate = await candidate(id, language).candidate { return candidate }
        }
        return nil
    }

    /// The engine with its profile if it can start a dictation right now, and its state.
    private func candidate(
        _ id: EngineID, _ language: LanguageChoice
    ) async -> (candidate: EngineCandidate?, state: EngineReadiness) {
        guard let descriptor = offered.first(where: { $0.id == id }), let engine = engine(id) else {
            return (nil, .notInstalled)
        }
        let state = await engine.readiness(for: language)
        guard state.canStartDictation else { return (nil, state) }
        return (EngineCandidate(engine: engine, profile: descriptor.profile), state)
    }

    private static func reason(for state: EngineReadiness) -> RecognitionFailure {
        switch state {
        case .languageUnsupported: .languageUnsupported
        case .unavailable: .loadFailed
        case .notInstalled, .installed, .ready: .engineNotInstalled
        }
    }
}

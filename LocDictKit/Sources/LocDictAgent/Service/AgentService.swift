import Foundation
import LocDictCore

/// The interface for agents as the app uses it: switch it on and off, create and remove accesses.
///
/// While it is off, nothing exists on disk that a program could connect to.
public actor AgentService {
    private let directory: URL
    private let store: FileAccessStore
    private let sessions: AgentSessions
    private let limits: AgentLimits
    private var listener: AgentListener?

    public init(
        directory: URL = AgentEndpoint.directory(),
        store: FileAccessStore,
        host: any AgentHost,
        observer: any AgentActivityObserver,
        limits: AgentLimits = .standard
    ) {
        self.directory = directory
        self.store = store
        self.limits = limits
        sessions = AgentSessions(host: host, access: store, observer: observer, limits: limits)
    }

    public var isRunning: Bool { listener != nil }

    /// Switches the interface on. Does nothing when it is on already.
    public func start() throws {
        guard listener == nil else { return }
        let listener = AgentListener(directory: directory, limits: limits) { [sessions] channel in
            await sessions.serve(channel)
        }
        try listener.start()
        self.listener = listener
    }

    /// Switches the interface off: nobody can connect any more, and every connection ends.
    /// Wait for it to return before switching the interface on again.
    public func stop() async {
        guard let listener else { return }
        await listener.stop()
        await sessions.disconnectAll()
        self.listener = nil
    }

    public func accesses() async -> [AccessGrant] {
        await store.grants()
    }

    /// `true` while a change of the accesses is not on disk, because writing failed. A removed
    /// access would be back after the next start of the app then.
    public func hasUnsavedAccesses() async -> Bool {
        await store.hasUnsavedChanges
    }

    /// Tries again to write a change that could not be written. `true` when nothing is left.
    @discardableResult
    public func saveAccesses() async -> Bool {
        try? await store.saveIfNeeded()
        return await !store.hasUnsavedChanges
    }

    /// Creates an access for a program and returns its key.
    ///
    /// The key exists only in the return value. Show it once; it cannot be shown again.
    public func createAccess(name: String, mayTranscribe: Bool) async throws -> (grant: AccessGrant, key: AccessKey) {
        let created = AccessGrant.create(name: Self.cleaned(name), mayTranscribe: mayTranscribe)
        try await store.add(created.grant)
        return created
    }

    /// Removes an access. Its key is worthless from now on, and its connections end at once.
    public func removeAccess(_ id: UUID) async throws {
        // First the access, in memory: from here on the key is worthless and nothing more is sent
        // for it. Then the connections; the other way round, the program could connect again in
        // between. The file comes last, so that a slow disk keeps nothing open.
        await store.revoke(id)
        await sessions.disconnect(access: id)
        try await store.saveIfNeeded()
    }

    /// One line of at most 60 characters, so a name cannot disturb a list or a log.
    static func cleaned(_ name: String) -> String {
        let line = name.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return line.isEmpty ? "Program" : String(line.prefix(60))
    }
}

/// Answers the questions of the interface with what the app knows.
public struct AgentHostAdapter: AgentHost {
    public typealias Selected = @Sendable (LanguageChoice) async -> (candidate: EngineCandidate, name: String)?

    private let selected: Selected
    private let chosenLanguage: @Sendable () async -> LanguageChoice
    private let listed: @Sendable () async -> [AgentModel]
    private let activity: DictationActivity

    /// - Parameters:
    ///   - engine: The model selected in the app with its engine, whatever state it is in.
    ///   - language: The language set in the app.
    ///   - models: The models of this Mac.
    public init(
        engine: @escaping Selected,
        language: @escaping @Sendable () async -> LanguageChoice,
        models: @escaping @Sendable () async -> [AgentModel],
        activity: DictationActivity
    ) {
        selected = engine
        chosenLanguage = language
        listed = models
        self.activity = activity
    }

    public func engine(for language: LanguageChoice) async -> (candidate: EngineCandidate, name: String)? {
        await selected(language)
    }

    public func language() async -> LanguageChoice { await chosenLanguage() }
    public func models() async -> [AgentModel] { await listed() }
    public func isDictating() async -> Bool { await activity.isActive }
    public func waitWhileDictating() async { await activity.waitUntilIdle() }
}

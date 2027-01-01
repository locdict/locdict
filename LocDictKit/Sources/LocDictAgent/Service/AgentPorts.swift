import Foundation
import LocDictCore

// What the agent interface needs from the rest of the app, and what it reports back.
// Tests replace all of it with doubles.

/// One connection to a helper tool, as the session sees it. The real one is a Unix socket.
public protocol AgentChannel: Sendable {
    /// The next frame, or `nil` when the other side has closed the connection.
    /// Throws when nothing arrives within `timeout` seconds (`nil`: wait without limit).
    /// Cancelling the task does not end the wait; only `close()`, the time limit or the other
    /// side do. So read in one continuous loop and call `close()` to end a session.
    func receive(timeout: TimeInterval?) async throws -> AgentFrame?
    /// Sends one frame. Throws when the other side is gone.
    func send(_ payload: Data) async throws
    /// Closes the connection. A `receive` that is waiting returns `nil`. Safe to call twice.
    func close() async
}

/// One frame from the helper tool: the bytes of a message and at most one open file.
public struct AgentFrame: Sendable {
    public var payload: Data
    public var descriptor: OwnedDescriptor?

    public init(payload: Data, descriptor: OwnedDescriptor? = nil) {
        self.payload = payload
        self.descriptor = descriptor
    }
}

/// The app as the agent interface sees it.
public protocol AgentHost: Sendable {
    /// The engine a transcription would use right now — the one selected in the app, never
    /// another one — with its display name. `nil` when it cannot work at the moment.
    func engine(for language: LanguageChoice) async -> (candidate: EngineCandidate, name: String)?
    /// The language set in the app, used when a request names none.
    func language() async -> LanguageChoice
    func models() async -> [AgentModel]
    /// `true` while a dictation is under way.
    func isDictating() async -> Bool
    /// Returns as soon as no dictation is under way. A transcription calls it before every
    /// section, so a dictation never waits longer than one section.
    func waitWhileDictating() async
}

/// Things the user is shown and the log records. No text of any audio, ever.
public enum AgentEvent: Sendable, Equatable {
    case connected(access: UUID)
    /// A connection or a request was turned away.
    case refused(AgentErrorCode)
    case served(access: UUID, right: AgentRight)
    case transcriptionStarted(access: UUID)
    case transcriptionEnded(access: UUID, sections: Int, gaps: Int, error: AgentErrorCode?)
    case disconnected(access: UUID)
}

public protocol AgentActivityObserver: Sendable {
    func note(_ event: AgentEvent) async
}

/// Where the app listens and the helper tool connects.
public enum AgentEndpoint {
    /// The helper tool connects to this path instead when the variable is set. For tests.
    public static let socketVariable = "LOCDICT_AGENT_SOCKET"

    /// The app's folder below Application Support. The app and the helper tool both use it.
    public static let defaultAppFolder = AppPaths.folderName

    /// The private folder of the socket: `<Application Support>/<appFolder>/agent`.
    public static func directory(appFolder: String = defaultAppFolder) -> URL {
        URL.applicationSupportDirectory
            .appending(path: appFolder, directoryHint: .isDirectory)
            .appending(path: "agent", directoryHint: .isDirectory)
    }

    public static func socketPath(appFolder: String = defaultAppFolder, environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let override = environment[socketVariable], !override.isEmpty { return override }
        return directory(appFolder: appFolder).appending(path: UnixSocketServer.defaultSocketName).path(percentEncoded: false)
    }
}

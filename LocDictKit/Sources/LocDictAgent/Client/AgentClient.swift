import Darwin
import Foundation
import Synchronization

/// Why the helper tool could not get an answer. The descriptions are shown to people and agents;
/// they never contain text from the audio, a path or the key.
public enum AgentClientError: Error, Equatable, Sendable {
    /// Nothing listens: the app is not running, or its interface is switched off.
    case appUnavailable
    /// The app refused the request.
    case refused(AgentErrorCode)
    /// The connection could not be opened, or it ended before the answer was complete.
    case connectionLost
    /// The app is connected but did not answer in time.
    case noAnswer
    /// The app sent something that does not belong here.
    case unexpectedReply
    /// The helper tool itself could not open the audio file. `code` is an `errno` value.
    case cannotOpenFile(code: Int32)
}

/// Asks the app. Every call uses its own connection, so calls can run side by side, a restarted
/// app is found again, and a removed access is noticed at once.
///
/// Cancelling the calling task closes the connection, which ends a running transcription.
public struct AgentClient: Sendable {
    private let key: AccessKey
    private let socketPath: String
    private let replyTimeout: Duration

    public init(key: AccessKey, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.init(key: key, socketPath: AgentEndpoint.socketPath(environment: environment))
    }

    init(key: AccessKey, socketPath: String, replyTimeout: Duration = .seconds(30)) {
        self.key = key
        self.socketPath = socketPath
        self.replyTimeout = replyTimeout
    }

    /// What this access may do.
    public func rights() async throws -> [AgentRight] {
        try await withSession { $0.rights }
    }

    public func status() async throws -> AgentStatus {
        try await withSession { session in
            try session.send(.status)
            guard case .status(let status) = try session.reply() else { throw AgentClientError.unexpectedReply }
            return status
        }
    }

    public func models() async throws -> [AgentModel] {
        try await withSession { session in
            try session.send(.models)
            guard case .models(let models) = try session.reply() else { throw AgentClientError.unexpectedReply }
            return models
        }
    }

    /// Hands the open file to the app. `onText` is called for every section, in order, and always
    /// before this returns.
    public func transcribe(
        file: OwnedDescriptor, language: String?, onText: @escaping @Sendable (AgentText) -> Void
    ) async throws -> AgentSummary {
        // The app ends a transcription itself after its time limit; this only covers an app that hangs.
        let sectionTimeout = Duration.seconds(AgentLimits.standard.maximumRunSeconds) + replyTimeout
        return try await withSession { session in
            try session.send(.transcribe(language: language), file: file)
            guard case .started = try session.reply() else { throw AgentClientError.unexpectedReply }
            while true {
                switch try session.reply(within: sectionTimeout) {
                case .text(let text): onText(text)
                case .done(let summary): return summary
                default: throw AgentClientError.unexpectedReply
                }
            }
        }
    }

    /// Opens an audio file with the rights of the helper tool, not with those of the app.
    public static func openFile(path: String) throws -> OwnedDescriptor {
        do {
            return try OwnedDescriptor.openForReading(path: path)
        } catch TransportError.system(_, let code) {
            throw AgentClientError.cannotOpenFile(code: code)
        }
    }

    // MARK: - Connection

    /// Connects, signs in and runs `body` on a thread of its own, because the socket calls block.
    private func withSession<Result: Sendable>(
        _ body: @escaping @Sendable (Session) throws -> Result
    ) async throws -> Result {
        let line = CancellableConnection()
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    Thread.detachNewThread {
                        continuation.resume(with: Swift.Result {
                            try Self.translatingErrors {
                                let connection = try SocketConnection.connect(to: socketPath)
                                line.use(connection)
                                return try body(try Session(connection, key: key, replyTimeout: replyTimeout))
                            }
                        })
                    }
                }
            } onCancel: {
                line.cancel()
            }
        } catch {
            // Closing the connection makes the call fail in some way; the reason is the cancellation.
            try Task.checkCancellation()
            throw error
        }
    }

    private static func translatingErrors<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch TransportError.serverUnavailable {
            throw AgentClientError.appUnavailable
        } catch TransportError.timedOut {
            throw AgentClientError.noAnswer
        } catch is TransportError {
            throw AgentClientError.connectionLost
        } catch is AgentMessageError {
            throw AgentClientError.unexpectedReply
        }
    }
}

/// A connection after the greeting. Used by one thread.
private struct Session {
    let rights: [AgentRight]
    private let connection: SocketConnection
    private let replyTimeout: Duration

    init(_ connection: SocketConnection, key: AccessKey, replyTimeout: Duration) throws {
        self.connection = connection
        self.replyTimeout = replyTimeout
        try Self.send(.hello(version: AgentProtocol.version, key: key.text), on: connection)
        guard case .welcome(let version, let rights) = try Self.reply(on: connection, within: replyTimeout),
            version == AgentProtocol.version
        else { throw AgentClientError.unexpectedReply }
        self.rights = rights
    }

    func send(_ request: AgentRequest, file: OwnedDescriptor? = nil) throws {
        try Self.send(request, file: file, on: connection)
    }

    func reply(within timeout: Duration? = nil) throws -> AgentReply {
        try Self.reply(on: connection, within: timeout ?? replyTimeout)
    }

    private static func send(_ request: AgentRequest, file: OwnedDescriptor? = nil, on connection: SocketConnection) throws {
        try connection.send(try AgentProtocol.encode(request), descriptor: file)
    }

    private static func reply(on connection: SocketConnection, within timeout: Duration) throws -> AgentReply {
        guard let frame = try connection.receive(idleTimeout: timeout) else { throw AgentClientError.connectionLost }
        let reply = try AgentProtocol.decode(AgentReply.self, from: frame.payload)
        if case .error(let code) = reply { throw AgentClientError.refused(code) }
        return reply
    }
}

/// Lets a cancelled task close the connection that another thread is waiting on.
private final class CancellableConnection: Sendable {
    private let state = Mutex<(connection: SocketConnection?, cancelled: Bool)>((nil, false))

    func use(_ connection: SocketConnection) {
        let cancelled = state.withLock { state in
            state.connection = connection
            return state.cancelled
        }
        if cancelled { connection.shutdown() }
    }

    func cancel() {
        let connection = state.withLock { state in
            state.cancelled = true
            return state.connection
        }
        connection?.shutdown()
    }
}

// MARK: - Messages

extension AgentClientError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .appUnavailable:
            "LocDict is not reachable. Either the app is not running, or its interface for programs is switched off in the settings."
        case .refused(let code): code.explanation
        case .connectionLost: "The connection to LocDict was lost before the answer was complete."
        case .noAnswer: "LocDict did not answer in time."
        case .unexpectedReply: "LocDict sent an unexpected answer. The app and this tool may come from different versions."
        case .cannotOpenFile(let code): "The file could not be opened: \(String(cString: strerror(code)))."
        }
    }
}

extension AgentErrorCode {
    var explanation: String {
        switch self {
        case .versionMismatch: "The app and this tool come from different versions of LocDict."
        case .accessDenied: "LocDict did not accept the access key. The access may have been removed in the app."
        case .rightMissing: "This access does not include the right to do that. Create a new access with that right in the settings of LocDict."
        case .badRequest: "LocDict could not process the request."
        case .tooManyConnections: "Too many connections to LocDict are open at the moment."
        case .fileMissing: "No audio file reached LocDict."
        case .fileNotReadable: "The path does not lead to a readable regular file."
        case .fileTooLarge: "The audio file is too large."
        case .audioTooLong: "The recording is too long."
        case .audioUnsupported: "The file is not in a supported audio format."
        case .busy: "LocDict is already transcribing another file."
        case .noEngine: "No speech model is ready in LocDict."
        case .languageUnsupported: "The selected speech model does not support this language."
        case .timeLimit: "The transcription took too long and was stopped."
        case .recognitionFailed: "The speech recognition failed."
        case .cancelled: "The transcription was cancelled."
        case .disconnected: "The access was removed in LocDict while the transcription was running."
        }
    }
}

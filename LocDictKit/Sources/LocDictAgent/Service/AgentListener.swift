import Dispatch
import Foundation
import Synchronization

/// The place where helper tools connect: accepts connections, limits their number and hands each
/// one to `handler`.
///
/// Nothing exists on disk and nobody can connect until `start()` is called, and again after
/// `stop()`.
public final class AgentListener: Sendable {
    public typealias Handler = @Sendable (any AgentChannel) async -> Void

    private let directory: URL
    private let limits: AgentLimits
    private let handler: Handler
    private let run = Mutex<Run?>(nil)

    /// - Parameters:
    ///   - directory: The private folder of the socket, see `AgentEndpoint.directory`.
    ///   - handler: Serves one connection, in a task of its own. When it returns, the connection
    ///     is closed. It must return soon after its channel is closed, because `stop()` waits for
    ///     it; for the same reason it must not call `stop()` itself.
    public init(directory: URL, limits: AgentLimits = .standard, handler: @escaping Handler) {
        self.directory = directory
        self.limits = limits
        self.handler = handler
    }

    deinit {
        run.withLock { $0 }?.close()
    }

    public var isRunning: Bool { socketPath != nil }

    /// Where helper tools connect; `nil` while not running.
    public var socketPath: String? {
        run.withLock { $0 }.flatMap { $0.isClosed ? nil : $0.server.socketPath }
    }

    /// Creates the socket and starts accepting connections.
    ///
    /// Throws `TransportError.alreadyRunning` if this or another listener uses the folder.
    public func start() throws {
        try run.withLock { run in
            // The socket folder itself is created by the server, with narrow permissions.
            try FileManager.default.createDirectory(
                at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            let started = Run(
                server: try UnixSocketServer(directory: directory), limits: limits, handler: handler)
            started.acceptInBackground()
            run = started
        }
    }

    /// Removes the socket, closes all connections and returns when every handler has ended.
    /// Does nothing if not running.
    public func stop() async {
        guard let stopping = run.withLock({ $0 }) else { return }
        stopping.close()
        await stopping.waitUntilEnded()
        run.withLock { run in
            // `start()` may have been called in the meantime.
            if run === stopping { run = nil }
        }
    }
}

/// Everything between one `start()` and the `stop()` that belongs to it.
private final class Run: Sendable {
    private struct Connection {
        let channel: SocketChannel
        let isRefused: Bool
        let task: Task<Void, Never>
    }

    private struct State {
        var isClosed = false
        var nextNumber = 0
        var connections: [Int: Connection] = [:]
    }

    /// So many surplus connections are told why they are refused; more are dropped silently.
    private static let maximumRefusals = 8

    let server: UnixSocketServer
    private let limits: AgentLimits
    private let handler: AgentListener.Handler
    private let state = Mutex(State())
    /// Entered by the accepting thread and by every connection.
    private let activity = DispatchGroup()

    init(server: UnixSocketServer, limits: AgentLimits, handler: @escaping AgentListener.Handler) {
        self.server = server
        self.limits = limits
        self.handler = handler
    }

    var isClosed: Bool { state.withLock { $0.isClosed } }

    func acceptInBackground() {
        activity.enter()
        let thread = Thread { [self] in
            acceptConnections(from: { try server.accept() }, admit: admit)
            activity.leave()
        }
        thread.name = "Agent listener"
        thread.start()
    }

    /// Ends everything without waiting for it.
    func close() {
        server.close()
        let connections = state.withLock { state in
            state.isClosed = true
            return Array(state.connections.values)
        }
        for connection in connections {
            connection.channel.close()
            // For a handler that is busy with something other than its channel.
            connection.task.cancel()
        }
    }

    func waitUntilEnded() async {
        await withCheckedContinuation { continuation in
            activity.notify(queue: .global()) { continuation.resume() }
        }
    }

    private func admit(_ connection: SocketConnection) {
        state.withLock { state in
            let refused = state.connections.values.count { $0.isRefused }
            let isRefused = state.connections.count - refused >= limits.maximumConnections
            // Letting go of the connection closes it.
            guard !state.isClosed, !isRefused || refused < Self.maximumRefusals else { return }

            let number = state.nextNumber
            state.nextNumber += 1
            let channel = SocketChannel(connection)
            activity.enter()
            let task = Task { [self] in
                if isRefused {
                    await Self.refuse(channel)
                } else {
                    await handler(channel)
                }
                // First the place, then the connection: a client that sees the end of its
                // connection may connect again at once.
                _ = self.state.withLock { $0.connections.removeValue(forKey: number) }
                channel.close()
                activity.leave()
            }
            state.connections[number] = Connection(
                channel: channel, isRefused: isRefused, task: task)
        }
    }

    private static func refuse(_ channel: SocketChannel) async {
        guard let reply = try? AgentProtocol.encode(AgentReply.error(.tooManyConnections)) else {
            return
        }
        try? await channel.send(reply)
        // The client is about to send its `hello`. If the connection were closed already, that
        // would fail and the client would never read the reason.
        _ = try? await channel.receive(timeout: 1)
    }
}

/// Accepts connections until the server is closed. After any other error, for example when the
/// process has no descriptors left, it waits a moment before it tries again.
func acceptConnections(
    from accept: () throws -> SocketConnection, retryPause: TimeInterval = 0.2,
    admit: (SocketConnection) -> Void
) {
    while true {
        do {
            admit(try accept())
        } catch TransportError.serverClosed {
            return
        } catch {
            Thread.sleep(forTimeInterval: retryPause)
        }
    }
}

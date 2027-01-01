import Dispatch
import Foundation
import Synchronization

/// A socket connection as an `AgentChannel`.
///
/// The calls of `SocketConnection` block, so they run on two queues of their own, one for each
/// direction, and never on the threads of Swift concurrency. The queues are serial, which also
/// keeps the rule that at most one thread sends and one receives.
///
/// Cancelling the task that waits in `receive` or `send` has no effect; `close()` ends the wait.
public final class SocketChannel: AgentChannel {
    /// `nil` once closed. The other side notices the end reliably only when the last reference
    /// to the connection is gone, so nothing here holds on to it for longer than one call.
    private let connection: Mutex<SocketConnection?>
    private let sendTimeout: Duration
    private let receiving = DispatchQueue(label: "agent.channel.receive")
    private let sending = DispatchQueue(label: "agent.channel.send")

    /// - Parameter sendTimeout: How long one `send` may take. If the other side does not read
    ///   for that long, the connection ends.
    public init(_ connection: SocketConnection, sendTimeout: Duration = .seconds(10)) {
        self.connection = Mutex(connection)
        self.sendTimeout = sendTimeout
    }

    /// `timeout` is the time until a frame begins; `TransportError.timedOut` leaves the channel
    /// usable then. A frame that has begun must be complete within the limit of
    /// `SocketConnection.receive`, otherwise the connection ends.
    public func receive(timeout: TimeInterval?) async throws -> AgentFrame? {
        // `Duration` cannot hold every `Double`. Anything beyond 30 years is "without limit".
        let idleTimeout = timeout.flatMap { $0 < 1e9 ? Duration.seconds(max(0, $0)) : nil }
        return try await run(on: receiving) { [self] in
            guard let connection = current else { return nil }
            do {
                let frame = try connection.receive(idleTimeout: idleTimeout)
                // Closed in the meantime: whatever still arrived is not wanted any more.
                guard let frame, current != nil else { return nil }
                return AgentFrame(payload: frame.payload, descriptor: frame.descriptor)
            } catch {
                // Gone is gone, even if it happened in the middle of a frame.
                if current == nil || error as? TransportError == .connectionClosed { return nil }
                throw error
            }
        }
    }

    public func send(_ payload: Data) async throws {
        try await run(on: sending) { [self] in
            guard let connection = current else { throw TransportError.connectionClosed }
            try connection.send(payload, timeout: sendTimeout)
        }
    }

    /// Does not block. When this returns, nothing more goes out, also when another thread is
    /// closing the channel at the same time; that is why the shutdown happens under the lock.
    public func close() {
        connection.withLock { connection in
            connection?.shutdown()
            connection = nil
        }
    }

    private var current: SocketConnection? { connection.withLock { $0 } }

    private func run<Value: Sendable>(
        on queue: DispatchQueue, _ body: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                // `body` has let go of the connection before the caller continues.
                let result = Result { try body() }
                continuation.resume(with: result)
            }
        }
    }
}

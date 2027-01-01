import Foundation
import LocDictCore
import Synchronization

/// Everything a session works with.
struct AgentServices: Sendable {
    let host: any AgentHost
    let access: any AccessStore
    let observer: any AgentActivityObserver
    let limits: AgentLimits
    let recognizer: Recognizer
    let sleep: Sleeper
    let slot = TranscriptionSlot()
}

/// The one place for a running transcription in the whole app.
///
/// A transcription that is cancelled ends at once, but the model or a slow file may be busy with
/// it a little longer. The place stays taken until that work has ended too. Otherwise a program
/// that starts and cancels again and again could pile up work, and a dictation would have to
/// wait for more than one section.
final class TranscriptionSlot: Sendable {
    /// The transcription itself and the work under way for it.
    private let holders = Mutex(0)

    var isTaken: Bool { holders.withLock { $0 > 0 } }

    /// `false` when a transcription is already running.
    func take() -> Bool {
        holders.withLock { holders in
            guard holders == 0 else { return false }
            holders = 1
            return true
        }
    }

    /// Ends what `take` began.
    func release() {
        holders.withLock { $0 -= 1 }
    }

    /// Runs work of the current transcription that may outlive it.
    func holding<Result>(_ work: () async throws -> Result) async throws -> Result {
        // Nobody waits for it any more: do not even begin.
        try Task.checkCancellation()
        holders.withLock { $0 += 1 }
        defer { release() }
        return try await work()
    }
}

/// Serves the connections of all helper tools.
///
/// Every connection is an actor of its own, so a slow one does not hold up the others.
public actor AgentSessions {
    private let services: AgentServices
    private var sessions: [UUID: AgentSession] = [:]

    public init(
        host: any AgentHost,
        access: any AccessStore,
        observer: any AgentActivityObserver,
        limits: AgentLimits = .standard,
        recognizer: Recognizer = Recognizer(),
        sleep: @escaping Sleeper = realSleep
    ) {
        services = AgentServices(
            host: host, access: access, observer: observer, limits: limits,
            recognizer: recognizer, sleep: sleep)
    }

    /// Serves one connection. Returns when it has ended and its transcription has stopped.
    public func serve(_ channel: any AgentChannel) async {
        guard sessions.count < services.limits.maximumConnections else {
            await services.observer.note(.refused(.tooManyConnections))
            if let payload = try? AgentProtocol.encode(AgentReply.error(.tooManyConnections)) {
                try? await channel.send(payload)
            }
            await channel.close()
            return
        }
        let id = UUID()
        let session = AgentSession(channel: channel, services: services)
        sessions[id] = session
        await session.run()
        sessions[id] = nil
    }

    /// Ends all connections of this access and its running transcription. When this returns, no
    /// more text goes out to them. Change the store first; otherwise the program can simply
    /// connect again.
    ///
    /// Call this whenever an access is removed, gets another key, or loses a right. The store is
    /// asked before every message, but a message that has passed this check and waits for the
    /// other side to read is stopped only by closing the connection.
    public func disconnect(access: UUID) async {
        await forEachSession { await $0.disconnect(access: access) }
    }

    /// Ends all connections, including those that have not signed in yet.
    public func disconnectAll() async {
        await forEachSession { await $0.disconnect() }
    }

    /// All at once, so that a connection that is slow to close does not keep the others open.
    private func forEachSession(_ body: @escaping @Sendable (AgentSession) async -> Void) async {
        let current = Array(sessions.values)
        await withTaskGroup { group in
            for session in current {
                group.addTask { await body(session) }
            }
        }
    }
}

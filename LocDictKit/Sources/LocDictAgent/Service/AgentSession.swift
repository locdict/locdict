import Foundation
import LocDictCore

/// One connection, from signing in to its end.
///
/// The session keeps reading while a transcription runs in a task of its own; that is how
/// `cancel` and the end of the connection are noticed. Whatever ends the connection or the
/// transcription first sets a flag on this actor (`ended`, `Job.stop`). Text leaves only through
/// `deliver`, which looks at these flags and at the access directly before sending.
actor AgentSession {
    private struct Job {
        var task: Task<Void, Never>?
        /// Why the transcription has to stop, set from outside of it. The first reason counts.
        var stop: AgentErrorCode?
        var started = false
        /// Its result is decided; it can no longer be stopped.
        var isOver = false
        var sections = 0
        var gaps = 0
    }

    private let channel: any AgentChannel
    private let services: AgentServices
    /// The access as it was when the program signed in.
    private var grant: AccessGrant?
    private var job: Job?
    private var isClosing = false
    private var ended = false

    private var isSending = false
    private var waitingToSend: [CheckedContinuation<Void, Never>] = []

    init(channel: any AgentChannel, services: AgentServices) {
        self.channel = channel
        self.services = services
    }

    func run() async {
        let access = await signIn()
        if access != nil {
            while !ended, let frame = try? await channel.receive(timeout: nil) {
                await handle(frame)
            }
        }
        await end(.cancelled)
        await job?.task?.value
        if let access { await services.observer.note(.disconnected(access: access)) }
    }

    /// Ends this connection if it belongs to `access`.
    func disconnect(access: UUID) async {
        guard grant?.id == access else { return }
        await end(.disconnected)
    }

    func disconnect() async {
        await end(.disconnected)
    }

    // MARK: - Signing in

    /// The access that signed in, or `nil` if the connection was turned away.
    private func signIn() async -> UUID? {
        let frame: AgentFrame?
        do {
            frame = try await channel.receive(timeout: services.limits.helloSeconds)
        } catch {
            await services.observer.note(.refused(.accessDenied))
            return nil
        }
        // Gone without a word, for example a program that only checked whether the app is there.
        guard let frame else { return nil }

        guard case .hello(let version, let key)? = try? AgentProtocol.decode(AgentRequest.self, from: frame.payload)
        else {
            await refuse(.accessDenied)
            return nil
        }
        guard version == AgentProtocol.version else {
            await refuse(.versionMismatch)
            return nil
        }
        grant = AccessCheck.grant(for: key, among: await services.access.grants())
        // Checked once more now that `disconnect(access:)` finds this session: an access removed
        // while the first check was under way would otherwise slip through.
        guard let current = await currentGrant() else {
            await refuse(.accessDenied)
            return nil
        }
        guard !ended else { return nil }
        await services.observer.note(.connected(access: current.id))
        await send(.welcome(version: AgentProtocol.version, rights: AgentRight.allCases.filter(current.allows)))
        return current.id
    }

    /// The access of this connection as it is now; `nil` when it was removed or got another key.
    private func currentGrant() async -> AccessGrant? {
        guard let grant else { return nil }
        return await services.access.grants().first { $0.id == grant.id && $0.keyDigest == grant.keyDigest }
    }

    // MARK: - Requests

    private func handle(_ frame: AgentFrame) async {
        guard let current = await currentGrant() else { return await closeForRemovedAccess() }
        guard !ended else { return }
        guard let request = try? AgentProtocol.decode(AgentRequest.self, from: frame.payload) else {
            return await refuse(.badRequest)
        }
        switch request {
        case .hello:
            await refuse(.badRequest)
        case .status:
            guard current.allows(.status) else { return await refuse(.rightMissing) }
            await services.observer.note(.served(access: current.id, right: .status))
            await answer(.status(await status()), right: .status)
        case .models:
            guard current.allows(.models) else { return await refuse(.rightMissing) }
            await services.observer.note(.served(access: current.id, right: .models))
            await answer(.models(await services.host.models()), right: .models)
        case .transcribe(let language):
            guard current.allows(.transcribe) else { return await refuse(.rightMissing) }
            guard let descriptor = frame.descriptor else { return await refuse(.fileMissing) }
            guard services.slot.take() else { return await refuse(.busy) }
            job = Job()
            job?.task = Task { await transcribe(descriptor, language: language, access: current.id) }
        case .cancel:
            // Without a running transcription there is nothing to do: it may have finished while
            // this message was on its way.
            stopJob(.cancelled)
        }
    }

    /// Sends what a request asked for, unless the right to it was taken away in the meantime.
    private func answer(_ reply: AgentReply, right: AgentRight) async {
        await takeTurn()
        let current = await currentGrant()
        if let current, current.allows(right) {
            try? await sendNow(reply)
            return passTurn()
        }
        passTurn()
        if current == nil { await closeForRemovedAccess() } else { await refuse(.rightMissing) }
    }

    private func status() async -> AgentStatus {
        let host = services.host
        let engine = await host.engine(for: await host.language())
        let isDictating = await host.isDictating()
        return AgentStatus(
            engine: engine?.candidate.id.rawValue, engineName: engine?.name,
            busy: isDictating || services.slot.isTaken)
    }

    // MARK: - Transcription

    private func transcribe(_ descriptor: OwnedDescriptor, language: String?, access: UUID) async {
        let timer = Task {
            // Throws when the timer is cancelled because the transcription is over.
            try await services.sleep(services.limits.maximumRunSeconds)
            if !Task.isCancelled { stopJob(.timeLimit) }
        }
        let transcription = AgentTranscription(
            host: services.host, recognizer: services.recognizer, limits: services.limits, slot: services.slot)
        var summary: AgentSummary?
        var failure: AgentErrorCode?
        do {
            summary = try await transcription.run(
                descriptor, language: language,
                begin: { try await self.begin(access: access) },
                deliver: { try await self.deliver($0) })
        } catch let refusal as AgentRefusal {
            failure = refusal.code
        } catch {
            failure = .cancelled
        }

        // Before the place is free, so that the answers go out in order.
        await takeTurn()
        let current = await currentGrant()
        // From here to `isOver` without a pause: exactly one reason ends the transcription.
        timer.cancel()
        var error: AgentErrorCode? =
            if let current { job?.stop ?? failure ?? (current.allows(.transcribe) ? nil : .rightMissing) } else { .disconnected }
        job?.isOver = true

        if let job, job.started {
            await services.observer.note(
                .transcriptionEnded(access: access, sections: job.sections, gaps: job.gaps, error: error))
        } else if let error, error != .disconnected {
            await services.observer.note(.refused(error))
        }

        // The place is free before the program hears of the end, so it can ask for the next file
        // at once.
        services.slot.release()
        // The helper tool may have kept the text until `done`, so the right is checked directly
        // before it, as for every text.
        if error == nil, await currentGrant()?.allows(.transcribe) != true { error = .disconnected }
        if let error {
            if error != .disconnected { try? await sendNow(.error(error)) }
        } else if let summary {
            try? await sendNow(.done(summary))
        }
        passTurn()
        if error == .disconnected { await closeForRemovedAccess() }
    }

    private func begin(access: UUID) async throws {
        guard !ended, job?.stop == nil else { throw CancellationError() }
        job?.started = true
        await services.observer.note(.transcriptionStarted(access: access))
        await takeTurn()
        defer { passTurn() }
        try await sendNow(.started)
    }

    /// The only way out for recognized text.
    private func deliver(_ text: AgentText) async throws {
        await takeTurn()
        defer { passTurn() }
        let current = await currentGrant()
        // No pause between these checks and handing the text to the channel. If the connection is
        // closed after that, the channel refuses it.
        guard !ended, job?.stop == nil else { throw CancellationError() }
        guard let current else { throw AgentRefusal(.disconnected) }
        guard current.allows(.transcribe) else { throw AgentRefusal(.rightMissing) }
        try await sendNow(.text(text))
        job?.sections += 1
        if text.gap { job?.gaps += 1 }
    }

    private func stopJob(_ reason: AgentErrorCode) {
        guard let current = job, !current.isOver, current.stop == nil else { return }
        job?.stop = reason
        current.task?.cancel()
    }

    // MARK: - Sending and closing

    private func refuse(_ code: AgentErrorCode) async {
        await services.observer.note(.refused(code))
        await send(.error(code))
    }

    private func send(_ reply: AgentReply) async {
        await takeTurn()
        defer { passTurn() }
        try? await sendNow(reply)
    }

    /// Call only while holding the turn. Failing to send ends the connection.
    private func sendNow(_ reply: AgentReply) async throws {
        guard !ended else { throw CancellationError() }
        do {
            try await channel.send(try AgentProtocol.encode(reply))
        } catch {
            await end(.cancelled)
            throw error
        }
    }

    /// One message at a time: answers to requests and the text of a transcription may meet.
    private func takeTurn() async {
        guard isSending else {
            isSending = true
            return
        }
        await withCheckedContinuation { waitingToSend.append($0) }
    }

    private func passTurn() {
        if waitingToSend.isEmpty {
            isSending = false
        } else {
            waitingToSend.removeFirst().resume()
        }
    }

    /// The access is gone: say so once and close.
    private func closeForRemovedAccess() async {
        stopJob(.disconnected)
        // The next request and the running transcription may both notice it.
        guard !ended, !isClosing else { return }
        isClosing = true
        await refuse(.disconnected)
        await end(.disconnected)
    }

    /// Returns when the channel is closed, also when several callers end the session at once.
    private func end(_ reason: AgentErrorCode) async {
        ended = true
        stopJob(reason)
        await channel.close()
    }
}

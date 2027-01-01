import Darwin
import Foundation
import LocDictCore
import Testing

@testable import LocDictAgent

/// Something a test waits for. Opens once and stays open.
struct Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func open() { continuation.finish() }
    func wait() async { for await _ in stream {} }
}

/// Values on their way from one side to the other.
actor Mailbox<Value: Sendable> {
    struct TimedOut: Error {}

    private var values: [Value] = []
    private var isFinished = false
    private var waiting: (id: UUID, continuation: CheckedContinuation<Value?, any Error>)?

    func put(_ value: Value) {
        guard !isFinished else { return }
        if let waiting {
            self.waiting = nil
            waiting.continuation.resume(returning: value)
        } else {
            values.append(value)
        }
    }

    func finish() {
        isFinished = true
        waiting?.continuation.resume(returning: nil)
        waiting = nil
    }

    func take(timeout: TimeInterval?) async throws -> Value? {
        if !values.isEmpty { return values.removeFirst() }
        if isFinished { return nil }
        let id = UUID()
        let timer = timeout.map { seconds in
            Task {
                try await Task.sleep(for: .seconds(seconds))
                giveUp(id)
            }
        }
        defer { timer?.cancel() }
        return try await withCheckedThrowingContinuation { waiting = (id, $0) }
    }

    private func giveUp(_ id: UUID) {
        guard let waiting, waiting.id == id else { return }
        self.waiting = nil
        waiting.continuation.resume(throwing: TimedOut())
    }
}

/// A call of `serve` under way. Waiting for its end fails after a while instead of hanging.
struct ServedConnection: Sendable {
    private let end = Mailbox<Void>()

    init(_ serve: @escaping @Sendable () async -> Void) {
        let end = end
        Task {
            await serve()
            await end.finish()
        }
    }

    var value: Void {
        get async {
            do { _ = try await end.take(timeout: 20) } catch { Issue.record("The connection did not end.") }
        }
    }
}

/// A connection in memory. The test plays the helper tool.
///
/// Like the real one, a waiting `receive` ends only with a message, the time limit, or the end of
/// the connection; cancelling the task does not wake it.
actor MemoryChannel: AgentChannel {
    struct Closed: Error {}

    private let requests = Mailbox<AgentFrame>()
    private let replies = Mailbox<AgentReply>()
    private var isSending = false
    private var beforeSending: (@Sendable (AgentReply) async -> Void)?
    private(set) var isClosed = false
    /// Two messages were sent at the same time. The real connection does not allow that.
    private(set) var sendsOverlapped = false

    // The side of the app.

    func receive(timeout: TimeInterval?) async throws -> AgentFrame? {
        try await requests.take(timeout: timeout)
    }

    func send(_ payload: Data) async throws {
        if isSending { sendsOverlapped = true }
        isSending = true
        defer { isSending = false }
        let reply = try AgentProtocol.decode(AgentReply.self, from: payload)
        await beforeSending?(reply)
        await Task.yield()
        guard !isClosed else { throw Closed() }
        await replies.put(reply)
    }

    func close() async {
        isClosed = true
        await requests.finish()
        await replies.finish()
    }

    // The side of the helper tool.

    func request(_ request: AgentRequest, file: OwnedDescriptor? = nil) async throws {
        await requests.put(AgentFrame(payload: try AgentProtocol.encode(request), descriptor: file))
    }

    func requestRaw(_ payload: String, file: OwnedDescriptor? = nil) async {
        await requests.put(AgentFrame(payload: Data(payload.utf8), descriptor: file))
    }

    /// The next reply, or `nil` once the connection is closed and everything was read.
    func reply() async throws -> AgentReply? {
        try await replies.take(timeout: 20)
    }

    /// All replies up to the end of the connection.
    func remainingReplies() async throws -> [AgentReply] {
        var all: [AgentReply] = []
        while let next = try await reply() { all.append(next) }
        return all
    }

    /// All replies up to and including the end of a transcription.
    func repliesUntilEnd() async throws -> [AgentReply] {
        var all: [AgentReply] = []
        while let next = try await reply() {
            all.append(next)
            switch next {
            case .done, .error: return all
            default: break
            }
        }
        return all
    }

    /// The helper tool goes away.
    func hangUp() async { await requests.finish() }

    func onSend(_ action: @escaping @Sendable (AgentReply) async -> Void) { beforeSending = action }
}

actor MemoryAccessStore: AccessStore {
    private var stored: [AccessGrant]
    private var hold: (reached: Gate, release: Gate)?

    init(_ grants: [AccessGrant]) { stored = grants }

    func grants() async -> [AccessGrant] {
        let answer = stored
        if let hold {
            self.hold = nil
            hold.reached.open()
            await hold.release.wait()
        }
        return answer
    }

    func remove(_ id: UUID) { stored.removeAll { $0.id == id } }

    func replace(_ grant: AccessGrant) {
        stored.removeAll { $0.id == grant.id }
        stored.append(grant)
    }

    /// The next question gets the answer of now, but only after `release` was opened.
    func holdNextAnswer(reached: Gate, release: Gate) { hold = (reached, release) }
}

actor FakeHost: AgentHost {
    private let candidate: EngineCandidate?
    private let choice: LanguageChoice
    private var dictationOver: Gate?
    private(set) var askedLanguages: [LanguageChoice] = []
    private(set) var dictationChecks = 0
    private var waitingReached: Gate?
    private var beforeListingModels: (@Sendable () async -> Void)?

    init(
        _ engine: FakeEngine?, language: LanguageChoice = .fixed(.german), limit: TimeInterval = 35,
        maximumPause: TimeInterval? = nil
    ) {
        candidate = engine.map {
            EngineCandidate(
                engine: $0, profile: EngineProfile(id: $0.id, singleShotLimit: limit, maximumPause: maximumPause))
        }
        choice = language
    }

    func engine(for language: LanguageChoice) -> (candidate: EngineCandidate, name: String)? {
        askedLanguages.append(language)
        return candidate.map { ($0, "Test Model") }
    }

    func language() -> LanguageChoice { choice }

    func onListingModels(_ action: @escaping @Sendable () async -> Void) { beforeListingModels = action }

    func models() async -> [AgentModel] {
        await beforeListingModels?()
        return [AgentModel(id: "test", name: "Test Model", installed: true, selected: true)]
    }

    func isDictating() -> Bool { dictationOver != nil }

    func waitWhileDictating() async {
        dictationChecks += 1
        guard let dictationOver else { return }
        waitingReached?.open()
        await dictationOver.wait()
    }

    /// - Parameter reached: Opens when a transcription starts to wait for the dictation.
    func startDictation(reached: Gate) {
        dictationOver = Gate()
        waitingReached = reached
    }

    func endDictation() {
        dictationOver?.open()
        dictationOver = nil
    }
}

/// An engine that answers "part 1", "part 2", … unless told otherwise.
actor FakeEngine: SpeechEngine {
    typealias Answer = @Sendable (_ call: Int, _ clip: AudioClip) async throws -> String

    nonisolated let id = EngineID(rawValue: "test")
    private let state: EngineReadiness
    private let answer: Answer
    private(set) var durations: [TimeInterval] = []
    private(set) var languages: [LanguageChoice] = []

    init(readiness: EngineReadiness = .ready, answer: @escaping Answer = { call, _ in "part \(call)" }) {
        state = readiness
        self.answer = answer
    }

    var calls: Int { durations.count }

    func readiness(for language: LanguageChoice) -> EngineReadiness { state }
    func load() throws { throw EngineError.loadFailed(reason: "test") }
    func unload() {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        durations.append(clip.duration)
        languages.append(options.language)
        return Transcript(text: try await answer(calls, clip), duration: clip.duration)
    }
}

actor EventRecorder: AgentActivityObserver {
    private(set) var events: [AgentEvent] = []
    func note(_ event: AgentEvent) { events.append(event) }
}

/// Asks again and again until the answer is yes, for at most ten seconds.
func eventually(_ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return false
}

/// A sleeper whose time runs out when the test says so.
func manualSleep(_ over: Gate) -> Sleeper {
    { _ in
        await over.wait()
        try Task.checkCancellation()
    }
}

/// 16-bit mono WAV data: a tone of the given loudness with half a second of silence around each
/// of the `pauses` (in seconds), and with silence throughout `longPause`.
func speechLikeWave(
    seconds: Double, pauses: [Double] = [], longPause: Range<Double>? = nil, amplitude: Double = 0.5,
    noise: Double = 0
) -> Data {
    let rate = 16_000
    let count = Int(seconds * Double(rate))
    var data = Data()
    func append(_ value: some FixedWidthInteger) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    data.append(contentsOf: "RIFF".utf8)
    append(UInt32(36 + count * 2))
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16))
    append(UInt16(1))
    append(UInt16(1))
    append(UInt32(rate))
    append(UInt32(rate * 2))
    append(UInt16(2))
    append(UInt16(16))
    data.append(contentsOf: "data".utf8)
    append(UInt32(count * 2))
    var samples = (0..<count).map { Int16(amplitude * sin(Double($0) * 0.17) * 32_767).littleEndian }
    for pause in pauses.map({ ($0 - 0.25)..<($0 + 0.25) }) + [longPause].compactMap(\.self) {
        let range = Int(pause.lowerBound * Double(rate))..<Int(pause.upperBound * Double(rate))
        for index in range.clamped(to: 0..<count) { samples[index] = Int16(noise * 32_767).littleEndian }
    }
    samples.withUnsafeBytes { data.append(contentsOf: $0) }
    return data
}

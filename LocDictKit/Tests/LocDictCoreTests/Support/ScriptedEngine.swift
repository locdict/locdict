import Foundation
import LocDictCore

/// Test double for `SpeechEngine`: answers with prepared results and records what it was asked.
actor ScriptedEngine: SpeechEngine {
    enum Step: Sendable {
        case text(String)
        case fail(EngineError)
        /// Does not return until the task is cancelled.
        case hang
    }

    enum Loading: Sendable {
        case works
        case fails
        case hangs
    }

    nonisolated let id: EngineID
    private var state: EngineReadiness
    private var script: [Step]
    private let loading: Loading
    /// The language the engine claims to have heard.
    private let hears: SpeechLanguage?
    private(set) var loadCount = 0
    private(set) var requests: [(duration: TimeInterval, options: TranscriptionOptions)] = []

    init(
        id: String = "scripted", state: EngineReadiness = .installed,
        loading: Loading = .works, script: [Step] = [], hears: SpeechLanguage? = nil
    ) {
        self.id = EngineID(rawValue: id)
        self.state = state
        self.loading = loading
        self.hears = hears
        self.script = script
    }

    func readiness(for language: LanguageChoice) async -> EngineReadiness { state }

    func load() async throws {
        switch state {
        case .ready: return
        case .installed:
            loadCount += 1
            switch loading {
            case .works: state = .ready
            case .fails: throw EngineError.loadFailed(reason: "scripted")
            case .hangs: try await Self.waitForCancellation()
            }
        case .notInstalled: throw EngineError.notInstalled
        case .languageUnsupported: throw EngineError.languageUnsupported
        case .unavailable: throw EngineError.loadFailed(reason: "unavailable")
        }
    }

    func unload() async {
        if state == .ready { state = .installed }
    }

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        try await load()
        if Task.isCancelled { throw EngineError.cancelled }
        requests.append((clip.duration, options))
        guard !script.isEmpty else { return Transcript() }
        switch script.removeFirst() {
        case .text(let text):
            var transcript = Transcript(text: text, duration: clip.duration)
            transcript.language = hears
            return transcript
        case .fail(let error): throw error
        case .hang:
            try await Self.waitForCancellation()
            return Transcript()
        }
    }

    private static func waitForCancellation() async throws {
        do {
            try await Task.sleep(for: .seconds(3_600))
        } catch {
            throw EngineError.cancelled
        }
    }
}

extension EngineCandidate {
    /// A candidate with a plain profile: no padding, no tail, 35 s in one piece.
    static func scripted(_ engine: ScriptedEngine, longAudio: EngineProfile.LongAudio = .split) -> EngineCandidate {
        EngineCandidate(engine: engine, profile: EngineProfile(id: engine.id, longAudio: longAudio))
    }
}

/// Time limits expire after a moment of real time instead of after minutes. Engines in tests
/// answer at once, so only a hanging engine ever runs into a limit.
let shortLimits: Sleeper = { _ in
    try await Task.sleep(for: .milliseconds(150))
}

/// Time limits never expire.
let noLimits: Sleeper = { _ in
    try await Task.sleep(for: .seconds(3_600))
}

/// Writes down which time limits were asked for. They never expire.
actor LimitLog {
    private(set) var seconds: [TimeInterval] = []
    func note(_ limit: TimeInterval) { seconds.append(limit) }

    nonisolated var sleeper: Sleeper {
        { limit in
            await self.note(limit)
            try await Task.sleep(for: .seconds(3_600))
        }
    }
}

extension AudioClip {
    /// A steady tone, loud enough to count as speech.
    static func tone(seconds: TimeInterval, level: Float = 0.3) -> AudioClip {
        let count = sampleCount(for: seconds)
        return AudioClip(samples: (0..<count).map { level * sin(Float($0) * 0.2) })
    }
}

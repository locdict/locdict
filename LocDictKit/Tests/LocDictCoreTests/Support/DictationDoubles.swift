import Foundation
import LocDictCore

/// Stands in for the microphone: hands out a prepared clip.
actor FakeCapture: AudioCapture {
    enum Start: Sendable {
        case works
        case fails(CaptureError)
        /// Does not answer until `answer()` is called.
        case silent
    }

    var clip: AudioClip
    var startBehavior: Start
    private(set) var calls: [String] = []
    private var waiting: CheckedContinuation<Void, Never>?
    private var onEnd: (@Sendable (CaptureEndReason) -> Void)?

    init(clip: AudioClip = .tone(seconds: 3), start: Start = .works) {
        self.clip = clip
        self.startBehavior = start
    }

    func start(onEnd: @escaping @Sendable (CaptureEndReason) -> Void) async throws {
        calls.append("start")
        self.onEnd = onEnd
        switch startBehavior {
        case .works: return
        case .fails(let error): throw error
        case .silent: await withCheckedContinuation { waiting = $0 }
        }
    }

    func answer() {
        waiting?.resume()
        waiting = nil
    }

    /// The device of the current recording goes away.
    func loseDevice() {
        onEnd?(.deviceLost)
    }

    func reachLimit() {
        onEnd?(.limitReached)
    }

    /// The closure of the current recording, to call it later as a stale report.
    var endReporter: (@Sendable (CaptureEndReason) -> Void)? { onEnd }

    func stop(tail: TimeInterval) async -> AudioClip {
        calls.append("stop \(tail)")
        return clip
    }

    func abort() async {
        calls.append("abort")
    }

    /// How much of the clip a snapshot sees. `nil`: all of it.
    var heard: TimeInterval?
    private(set) var snapshots = 0

    func hear(_ seconds: TimeInterval?) { heard = seconds }

    func snapshot(from sample: Int) async -> AudioClip {
        snapshots += 1
        let end = min(heard.map { AudioClip.sampleCount(for: $0) } ?? clip.samples.count, clip.samples.count)
        return sample < end ? AudioClip(samples: Array(clip.samples[max(sample, 0)..<end])) : AudioClip()
    }
}

actor FakeDirectory: EngineDirectory {
    var selected: EngineCandidate?
    var spare: EngineCandidate?
    /// Set when `selected` only stands in for the engine the user chose.
    var replaces: EngineChoice.Replaced?

    init(selected: EngineCandidate?, spare: EngineCandidate? = nil, replaces: EngineChoice.Replaced? = nil) {
        self.selected = selected
        self.spare = spare
        self.replaces = replaces
    }

    func select(_ candidate: EngineCandidate?) { selected = candidate }
    func current(for language: LanguageChoice) async -> EngineChoice? {
        selected.map { EngineChoice($0, replaces: replaces) }
    }
    func substitute(for engine: EngineID, language: LanguageChoice) async -> EngineCandidate? { spare }
}

actor FakeSettings: DictationSettingsSource {
    var value: DictationSettings

    init(_ value: DictationSettings = DictationSettings()) { self.value = value }
    func set(_ value: DictationSettings) { self.value = value }
    func dictationSettings() async -> DictationSettings { value }
}

struct FakeVocabulary: VocabularySource {
    var contents = ""
    func vocabulary() async -> Vocabulary { Vocabulary(parsing: contents) }
}

/// Stands in for the desktop: records what it was asked to do.
actor FakeDelivery: TextDelivery {
    var outcome: DeliveryOutcome
    private(set) var calls: [String] = []
    private(set) var delivered: [String] = []
    private(set) var settings: [DictationSettings] = []
    private(set) var languages: [SpeechLanguage?] = []

    init(outcome: DeliveryOutcome = .inserted) { self.outcome = outcome }

    func rememberTarget(for run: RunID) async { calls.append("target \(run)") }
    func rememberField(for run: RunID) async { calls.append("field \(run)") }
    func deliver(_ text: String, language: SpeechLanguage?, settings: DictationSettings, for run: RunID) async -> DeliveryOutcome {
        calls.append("deliver \(run)")
        delivered.append(text)
        self.settings.append(settings)
        languages.append(language)
        return outcome
    }
    func forget(_ run: RunID) async { calls.append("forget \(run)") }
}

actor FakeFeedback: DictationFeedback {
    private(set) var phases: [DictationPhase] = []
    private(set) var notices: [Notice] = []
    private(set) var summaries: [RunSummary] = []
    private(set) var timings: [RunTiming] = []

    func phaseChanged(_ phase: DictationPhase) async { phases.append(phase) }
    func show(_ notice: Notice) async { notices.append(notice) }
    func runFinished(_ summary: RunSummary, timing: RunTiming) async {
        summaries.append(summary)
        timings.append(timing)
    }
}

/// Remembers the text after every step.
actor FakeTrace: TextTrace {
    struct Entry: Equatable {
        var run: RunID
        var step: TextStep
        var text: String
    }

    private(set) var steps: [Entry] = []
    private var hangs: Bool
    private var waiting: CheckedContinuation<Void, Never>?

    /// With `hangs`, the first call does not return until `answer()` is called.
    init(hangs: Bool = false) { self.hangs = hangs }

    func step(_ step: TextStep, text: String, run: RunID) async {
        if hangs { await withCheckedContinuation { waiting = $0 } }
        steps.append(Entry(run: run, step: step, text: text))
    }

    func answer() {
        hangs = false
        waiting?.resume()
        waiting = nil
    }
}

/// Changes nothing and remembers whether it was asked to report its steps.
actor ProbingProcessor: TextProcessor {
    private(set) var askedForSteps: [Bool] = []

    func process(
        _ text: String, language: SpeechLanguage?, settings: DictationSettings,
        onStep: (@Sendable (TextStep, String) async -> Void)?
    ) async -> String {
        askedForSteps.append(onStep != nil)
        return text
    }
}

/// Collects what the preview shows.
actor FakePreview: LivePreviewDisplay {
    private(set) var shown: [LivePreviewText?] = []
    private var hangs: Bool
    private var waiting: CheckedContinuation<Void, Never>?

    /// With `hangs`, the first call does not return until `answer()` is called.
    init(hangs: Bool = false) { self.hangs = hangs }

    func show(_ text: LivePreviewText?) async {
        if hangs { await withCheckedContinuation { waiting = $0 } }
        shown.append(text)
    }

    func answer() {
        hangs = false
        waiting?.resume()
        waiting = nil
    }
}

/// Stands in for the time between two passes of the preview: each wait lasts until the test
/// lets it end. The time limit for the microphone never expires.
actor Pace {
    private var due = 0
    /// Waits that were begun. A second wait shows that the pass between them is over.
    private(set) var waits = 0
    /// Whether a wait is under way that was neither let go nor cancelled.
    private(set) var isWaiting = false

    /// The seconds every wait was asked for.
    private(set) var requested: [TimeInterval] = []

    /// Lets one wait end, the current one or the next.
    func tick() { due += 1 }

    /// Forgets the waits that were let go in advance.
    func reset() { due = 0 }

    private func begin(_ seconds: TimeInterval) {
        waits += 1
        isWaiting = true
        requested.append(seconds)
    }

    private func end() { isWaiting = false }

    private func take() -> Bool {
        guard due > 0 else { return false }
        due -= 1
        return true
    }

    nonisolated var sleeper: Sleeper {
        { seconds in
            guard seconds != DictationMachine.microphoneOpeningLimit else { return try await noLimits(seconds) }
            await self.begin(seconds)
            while await !self.take() {
                do {
                    try await Task.sleep(for: .milliseconds(1))
                } catch {
                    await self.end()
                    throw error
                }
            }
            await self.end()
        }
    }
}

/// An engine that really takes its time, for what is measured with the real clock.
actor SlowEngine: SpeechEngine {
    nonisolated let id = EngineID(rawValue: "slow")
    let seconds: TimeInterval

    init(seconds: TimeInterval) { self.seconds = seconds }

    func readiness(for language: LanguageChoice) async -> EngineReadiness { .ready }
    func load() async throws {}
    func unload() async {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        try? await Task.sleep(for: .seconds(seconds))
        return Transcript(text: "slow text", duration: clip.duration)
    }
}

/// An engine that keeps recognizing until the test lets it finish.
actor HeldEngine: SpeechEngine {
    nonisolated let id = EngineID(rawValue: "held")
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    /// Length of the audio of every recognition that was begun.
    private(set) var durations: [TimeInterval] = []
    var started: Bool { !durations.isEmpty }

    func readiness(for language: LanguageChoice) async -> EngineReadiness { .ready }
    func load() async throws {}
    func unload() async {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        durations.append(clip.duration)
        if !released {
            await withCheckedContinuation { waiting.append($0) }
        }
        return Transcript(text: "held text", duration: clip.duration)
    }

    /// Lets the running recognition finish, and every later one at once.
    func finish() {
        released = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// Waits until the condition holds, for two seconds at most.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<400 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

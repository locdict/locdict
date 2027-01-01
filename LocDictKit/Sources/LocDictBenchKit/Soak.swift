import Foundation
import LocDictCore
import Synchronization

// An endurance test of the whole dictation workflow: the real `DictationCoordinator` with real
// engines and the real text processing. Only the two ends are replaced: recordings come from
// files instead of the microphone, and the finished text is counted instead of inserted.
//
// The result holds figures only, never recognized text.

/// What happens in one dictation of the endurance test.
public enum SoakKind: String, Sendable, CaseIterable {
    /// A whole sentence, key pressed and released.
    case sentence
    /// A whole sentence. While it is being recognized the key is pressed again, which must be
    /// refused, and the next dictation starts the moment this one is over.
    case rushed
    /// Less than half a second, cut out of a sentence.
    case short
    /// Silence or noise without speech.
    case silence
    /// A recording of several minutes, recognized section by section.
    case long
    /// The key is released before the microphone is running.
    case releasedEarly
    /// The microphone goes away halfway through; what was recorded until then must be kept.
    case microphoneLost

    /// Twenty dictations in a fixed order, repeated for the whole test.
    static let pattern: [SoakKind] = [
        .sentence, .sentence, .short, .rushed, .sentence, .silence, .sentence, .releasedEarly, .sentence, .long,
        .sentence, .short, .microphoneLost, .sentence, .rushed, .silence, .sentence, .short, .sentence, .sentence,
    ]

    /// Whether speech goes in, so that text must come out.
    var mustGiveText: Bool {
        switch self {
        case .sentence, .rushed, .long, .microphoneLost: true
        case .short, .silence, .releasedEarly: false
        }
    }

    /// Whether the test waits until the recording was played, when it runs at the speed of speech.
    var isPlayed: Bool {
        switch self {
        case .sentence, .rushed, .microphoneLost: true
        case .short, .silence, .long, .releasedEarly: false
        }
    }
}

/// The recordings of an endurance test. Each group is used in turn, again and again.
public struct SoakMaterial: Sendable {
    public var sentences: [BenchItem]
    public var long: [BenchItem]
    public var silence: [BenchItem]

    public init(sentences: [BenchItem], long: [BenchItem], silence: [BenchItem]) {
        self.sentences = sentences
        self.long = long
        self.silence = silence
    }
}

/// Everything that must not happen.
public enum SoakProblem: String, Sendable, CaseIterable {
    /// Speech went in, and the dictation ended without text.
    case textMissing = "speech without text"
    /// Less than half as long as what was said.
    case textTooShort = "text less than half as long as spoken"
    /// More than twice as long as what was said.
    case textTooLong = "text more than twice as long as spoken"
    /// Nothing was said, and text came out all the same: the model invented it.
    case textForSilence = "text for a recording without speech"
    case gaps = "part of the text missing (***)"
    case otherEngine = "selected engine failed, another one stepped in"
    case engineFailure = "recognition failed"
    case wrongEnding = "ended in a way that does not fit"
    case deliveredTwice = "text delivered more than once"
    /// Counted as finished, but the receiver never got the text; or the other way round.
    case deliveryMismatch = "delivery and ending do not agree"
    case notStarted = "key press started nothing"
    case notRefused = "second key press was not refused"
    case hung = "not over within the time limit"
    case noPreview = "3 s of speech or more without a text in the preview"
    case textAfterHiding = "preview text after the preview was hidden"
    case previewNotHidden = "preview not hidden at the end"

    /// Can only happen with the live preview.
    var concernsPreview: Bool { [.noPreview, .textAfterHiding, .previewNotHidden].contains(self) }
}

/// One dictation of the endurance test.
public struct SoakRun: Sendable, Equatable {
    public var number: Int
    public var kind: SoakKind
    public var engine: EngineID
    /// The model was changed right before this dictation, so it waits for the new one to load.
    public var afterSwitch: Bool
    public var audioSeconds: Double
    /// From pressing the key until the workflow is idle again. The recording itself takes no time,
    /// unless it is played at the speed of speech.
    public var seconds: Double
    /// Length of the delivered text. `nil` when nothing was delivered.
    public var characters: Int?
    /// From releasing the key until the text was delivered, as the app measures it.
    public var releaseToText: Double?
    /// `nil`: this dictation had no live preview.
    public var preview: SoakPreview?
    public var problems: [SoakProblem]
}

public struct SoakReport: Sendable {
    public struct Memory: Sendable, Equatable {
        public var afterRuns: Int
        public var bytes: UInt64
    }

    public var planned: Int
    public var pace: SoakPace
    public var runs: [SoakRun]
    public var memory: [Memory]
    /// Dictations the workflow started although nobody asked for them.
    public var strayRuns: Int
    /// At the end: no dictation in progress and the recording source closed.
    public var endedIdle: Bool
    /// Loading the first model, before the first dictation.
    public var loadSeconds: Double
    /// From the first key press to the end.
    public var seconds: Double

    public func count(_ problem: SoakProblem) -> Int { runs.count { $0.problems.contains(problem) } }

    /// The one question the test answers.
    public var passed: Bool {
        runs.count == planned && endedIdle && strayRuns == 0 && runs.allSatisfy(\.problems.isEmpty)
    }
}

/// Runs the endurance test.
public struct SoakRunner: Sendable {
    /// Changes the selected model. Called while no dictation is in progress.
    public typealias Select = @Sendable (EngineID) async -> Void
    /// Makes the selected model ready, as the app does after a change, while dictations go on.
    public typealias Prepare = @Sendable (EngineID) async -> Void

    private let engines: any EngineDirectory
    private let language: LanguageChoice
    private let vocabulary: Vocabulary
    private let pace: SoakPace
    private let select: Select
    private let prepare: Prepare
    private let memory: @Sendable () -> UInt64?
    private let limit: TimeInterval
    private let switchLimit: TimeInterval

    /// - Parameters:
    ///   - limit: A dictation that is not over after this many seconds counts as hung. The time a
    ///     recording is played is not part of it.
    ///   - switchLimit: The same for the dictation right after a model change, which waits for the
    ///     model to load.
    public init(
        engines: any EngineDirectory, language: LanguageChoice, vocabulary: Vocabulary = Vocabulary(),
        pace: SoakPace = .atOnce, limit: TimeInterval = 60, switchLimit: TimeInterval = 360,
        memory: @escaping @Sendable () -> UInt64? = { nil },
        select: @escaping Select = { _ in }, prepare: @escaping Prepare = { _ in }
    ) {
        self.engines = engines
        self.language = language
        self.vocabulary = vocabulary
        self.pace = pace
        self.limit = limit
        self.switchLimit = switchLimit
        self.memory = memory
        self.select = select
        self.prepare = prepare
    }

    /// - Parameters:
    ///   - switches: The model to change to before the dictation with this number (from 1).
    ///   - progress: Called after every dictation with the number of dictations done.
    public func run(
        _ count: Int, material: SoakMaterial, startingWith first: EngineID, switches: [Int: EngineID] = [:],
        progress: (Int) -> Void = { _ in }
    ) async throws -> SoakReport {
        let capture = FileCapture(inRealtime: pace.isRealtime)
        let delivery = CountingDelivery()
        let feedback = CollectingFeedback()
        let display = pace.hasPreview ? CountingDisplay() : nil
        let source = FixedInput(
            settings: DictationSettings(language: language, preview: pace.hasPreview), list: vocabulary)
        let coordinator = DictationCoordinator(
            capture: capture, engines: engines, settings: source, vocabulary: source,
            processor: StandardTextProcessor(vocabulary: source), delivery: delivery, feedback: feedback,
            preview: display)

        let clock = ContinuousClock()
        var engine = first
        await select(engine)
        await coordinator.refresh()
        let loadBegin = clock.now
        await prepare(engine)
        let loadSeconds = Self.seconds(clock.now - loadBegin)

        var plan = Plan(material: material)
        var steps: [Step] = []
        var released = 0
        var samples: [SoakReport.Memory] = []
        var preparations: [Task<Void, Never>] = []
        func sampleMemory(_ done: Int) {
            if let bytes = memory() { samples.append(.init(afterRuns: done, bytes: bytes)) }
        }
        sampleMemory(0)
        let begin = clock.now

        for number in 1...max(1, count) {
            let next = switches[number]
            if let next {
                engine = next
                await select(next)
                await coordinator.refresh()
                // Not waited for: the next dictation arrives while the model is still loading.
                preparations.append(Task { [prepare] in await prepare(next) })
            }

            let step = try plan.next()
            let gate = step.kind == .releasedEarly ? Gate() : nil
            await capture.enqueue(step.clip, gate: gate)
            let limit = next == nil ? limit : switchLimit
            let started = clock.now
            var hung = false
            var refused = true
            var held: TimeInterval = 0

            /// Waits until the microphone is running and, at the speed of speech, until the key is
            /// to be released.
            func record(_ run: RunID, early: Bool = false) async {
                hung = await !wait(limit) { await coordinator.state == .recording(run) }
                guard !hung, pace.isRealtime, step.kind.isPlayed else { return }
                held = step.clip.duration
                // Half of a very short sentence is still recorded.
                if early { held = max(held - SoakPace.earlyRelease, held / 2) }
                await capture.play(until: held)
            }

            await coordinator.triggerDown()
            let run = await coordinator.state.run
            if let run {
                switch step.kind {
                case .releasedEarly:
                    // The microphone opens only after the key was released.
                    await coordinator.triggerUp()
                    gate?.open()
                case .microphoneLost:
                    await record(run)
                    await capture.loseMicrophone()
                case .rushed:
                    released += 1
                    await record(run, early: released.isMultiple(of: 2))
                    await coordinator.triggerUp()
                    let before = await feedback.refusals
                    await coordinator.triggerDown()
                    await coordinator.triggerUp()
                    refused = await wait(limit) { await feedback.refusals > before }
                case .sentence:
                    released += 1
                    await record(run, early: released.isMultiple(of: 2))
                    await coordinator.triggerUp()
                case .short, .silence, .long:
                    await record(run)
                    await coordinator.triggerUp()
                }
                if step.kind == .rushed {
                    // The next dictation starts at once; what is left of this one may still be under way.
                    hung = await !wait(limit) { await coordinator.state == .idle } || hung
                } else {
                    hung = await !wait(limit) {
                        guard await coordinator.state == .idle else { return false }
                        return await feedback.summaries[run] != nil
                    } || hung
                }
                if step.kind == .microphoneLost { await coordinator.triggerUp() }
            }
            steps.append(Step(
                expected: step.expected, audioSeconds: step.clip.duration, run: run, engine: engine,
                switched: next != nil, started: started, seconds: Self.seconds(clock.now - started), held: held,
                hung: hung, refused: refused))
            if number.isMultiple(of: 25) || number == count { sampleMemory(number) }
            progress(number)
            // Without a return to idle every further key press would only be refused.
            if hung, await !wait(limit, until: { await coordinator.state == .idle }) { break }
        }

        let elapsed = Self.seconds(clock.now - begin)
        let known = Set(steps.compactMap(\.run))
        // The last answers may still be on their way.
        _ = await wait(5) { await known.isSubset(of: Set(feedback.summaries.keys)) }
        if let display { _ = await wait(5) { await display.hides >= known.count } }
        var endedIdle = await wait(5) { await !capture.isOpen }
        endedIdle = await coordinator.state == .idle && endedIdle
        for preparation in preparations where endedIdle { await preparation.value }

        let summaries = await feedback.summaries
        let deliveries = await delivery.lengths
        let timings = await feedback.timings
        var previews: [RunID: SoakPreview] = [:]
        if let display {
            let accepted = steps.compactMap { step in step.run.map { (run: $0, started: step.started) } }
            let counts = CountingDisplay.byDictation(await display.entries, starts: accepted.map(\.started))
            for (entry, count) in zip(accepted, counts) {
                previews[entry.run] = count
                previews[entry.run]?.passes = timings[entry.run]?.previewPasses ?? 0
            }
        }
        return SoakReport(
            planned: count, pace: pace,
            runs: steps.enumerated().map { index, entry in
                let lengths = entry.run.flatMap { deliveries[$0] } ?? []
                var problems = Self.problems(
                    of: entry.expected, engine: entry.engine, summary: entry.run.flatMap { summaries[$0] }, delivered: lengths)
                if entry.run == nil { problems = [.notStarted] }
                // A dictation that never reported its end counts as not over, also when the
                // workflow went back to idle (the rushed ones are not waited for one by one).
                let ended = entry.run.map { summaries[$0] != nil } ?? true
                if entry.hung || !ended { problems.append(.hung) }
                if !entry.refused { problems.append(.notRefused) }
                let preview = entry.run.flatMap { previews[$0] }
                if let preview {
                    // The preview loads nothing: while a new model is loading, there is none.
                    problems += Self.problems(of: preview, held: entry.switched ? 0 : entry.held, ended: ended)
                }
                return SoakRun(
                    number: index + 1, kind: entry.expected.kind, engine: entry.engine, afterSwitch: entry.switched,
                    audioSeconds: entry.audioSeconds, seconds: entry.seconds, characters: lengths.first,
                    releaseToText: pace.isRealtime ? entry.run.flatMap { timings[$0]?.releaseToText } : nil,
                    preview: preview, problems: problems)
            },
            memory: samples, strayRuns: Set(summaries.keys).subtracting(known).count, endedIdle: endedIdle,
            loadSeconds: loadSeconds, seconds: elapsed)
    }

    /// Compares how a dictation ended with how it had to end.
    static func problems(
        of expected: Expectation, engine: EngineID, summary: RunSummary?, delivered: [Int]
    ) -> [SoakProblem] {
        // Without an ending the dictation is still in progress; the time limit reports that.
        guard let summary else { return delivered.count > 1 ? [.deliveredTwice] : [] }
        var problems: [SoakProblem] = []
        if delivered.count > 1 { problems.append(.deliveredTwice) }
        if (summary.ending == .inserted) != !delivered.isEmpty { problems.append(.deliveryMismatch) }
        if summary.usedFallback || (summary.engine ?? engine) != engine { problems.append(.otherEngine) }
        if summary.hasGaps { problems.append(.gaps) }

        switch summary.ending {
        case .inserted:
            if expected.kind == .releasedEarly { problems.append(.wrongEnding) }
            let length = delivered.first ?? 0
            if expected.kind.mustGiveText, length == 0 { problems.append(.textMissing) }
            if expected.kind == .silence, length > 0 { problems.append(.textForSilence) }
            if expected.spokenCharacters > 0, length > 0 {
                let ratio = Double(length) / Double(expected.spokenCharacters)
                if ratio < 0.5 { problems.append(.textTooShort) }
                if ratio > 2 { problems.append(.textTooLong) }
            }
        case .noText:
            if expected.kind.mustGiveText { problems.append(.textMissing) }
            if expected.kind == .releasedEarly { problems.append(.wrongEnding) }
        case .stoppedBeforeRecording:
            if expected.kind != .releasedEarly { problems.append(.wrongEnding) }
        case .failed:
            problems.append(.engineFailure)
        case .onClipboard, .textLost, .microphoneUnavailable:
            problems.append(.wrongEnding)
        }
        return problems
    }

    /// - Parameters:
    ///   - held: How long a sentence was played while the key was held.
    ///   - ended: Whether the dictation reported its end. Before that nothing has to be hidden.
    static func problems(of preview: SoakPreview, held: TimeInterval, ended: Bool) -> [SoakProblem] {
        var problems: [SoakProblem] = []
        // Passes alone prove nothing: every one of them may have failed.
        if held >= SoakPace.previewDue, preview.texts == 0 { problems.append(.noPreview) }
        if preview.lateTexts > 0 { problems.append(.textAfterHiding) }
        if ended, !preview.wasHidden { problems.append(.previewNotHidden) }
        return problems
    }

    private static func seconds(_ duration: Duration) -> Double { duration / .seconds(1) }

    /// Asks again and again until `condition` holds. `false` when the time is up.
    private func wait(_ seconds: TimeInterval, until condition: () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while await !condition() {
            guard ContinuousClock.now < end else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    /// What is noted about a dictation until the end of the test. Not the audio: it would look like
    /// a leak of the workflow.
    private struct Step {
        var expected: Expectation
        var audioSeconds: Double
        var run: RunID?
        var engine: EngineID
        var switched: Bool
        var started: ContinuousClock.Instant
        var seconds: Double
        /// How much of a sentence was played while the key was held. 0 when it was not waited for.
        var held: TimeInterval
        var hung: Bool
        var refused: Bool
    }

    /// What a dictation is judged by.
    struct Expectation {
        var kind: SoakKind
        /// Length of what is said in the recording. 0 when that is not known or nothing is said.
        var spokenCharacters = 0
    }

    /// Hands out the kinds and recordings of the test, always in the same order.
    struct Plan {
        struct Step {
            var kind: SoakKind
            var clip: AudioClip
            var spokenCharacters = 0

            var expected: Expectation { Expectation(kind: kind, spokenCharacters: spokenCharacters) }
        }

        /// Below and above the shortest length that is recognized at all (0.3 s).
        private static let shortLengths: [TimeInterval] = [0.1, 0.2, 0.31, 0.4, 0.48]

        let material: SoakMaterial
        private var position = 0
        private var used: [String: Int] = [:]

        init(material: SoakMaterial) { self.material = material }

        mutating func next() throws -> Step {
            let kind = SoakKind.pattern[position % SoakKind.pattern.count]
            position += 1
            switch kind {
            case .sentence, .rushed, .releasedEarly:
                let item = take(material.sentences, "sentence")
                return Step(kind: kind, clip: try item.audio(), spokenCharacters: item.reference.count)
            case .long:
                let item = take(material.long, "long")
                return Step(kind: kind, clip: try item.audio(), spokenCharacters: item.reference.count)
            case .silence:
                return Step(kind: kind, clip: try take(material.silence, "silence").audio())
            case .short:
                let clip = try take(material.sentences, "sentence").audio()
                let length = Self.shortLengths[used["short", default: 0] % Self.shortLengths.count]
                used["short", default: 0] += 1
                let start = clip.duration / 2
                return Step(kind: kind, clip: clip.slice(from: start, to: start + length))
            case .microphoneLost:
                let clip = try take(material.sentences, "sentence").audio()
                return Step(kind: kind, clip: clip.slice(from: 0, to: clip.duration / 2))
            }
        }

        private mutating func take(_ items: [BenchItem], _ group: String) -> BenchItem {
            let index = used[group, default: 0]
            used[group] = index + 1
            return items[index % items.count]
        }
    }
}

// MARK: - The two ends

/// Holds back the opening of a recording until it is allowed.
private final class Gate: Sendable {
    private let isOpen = Mutex(false)
    func open() { isOpen.withLock { $0 = true } }
    func pass() async {
        while !isOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

/// Plays the microphone: every recording is the next clip in line, complete at once or, for the
/// preview, as far as it would have been spoken by now.
private actor FileCapture: AudioCapture {
    private let inRealtime: Bool
    private var waiting: [(clip: AudioClip, gate: Gate?)] = []
    private var current: (clip: AudioClip, began: ContinuousClock.Instant, onEnd: @Sendable (CaptureEndReason) -> Void)?

    init(inRealtime: Bool) { self.inRealtime = inRealtime }

    var isOpen: Bool { current != nil }

    func enqueue(_ clip: AudioClip, gate: Gate?) { waiting.append((clip, gate)) }

    func loseMicrophone() { current?.onEnd(.deviceLost) }

    /// Returns when the running recording has lasted this long.
    func play(until seconds: TimeInterval) async {
        guard let current else { return }
        try? await Task.sleep(until: current.began + .seconds(seconds), clock: .continuous)
    }

    func start(onEnd: @escaping @Sendable (CaptureEndReason) -> Void) async throws {
        guard current == nil, !waiting.isEmpty else { throw CaptureError.failed }
        let next = waiting.removeFirst()
        await next.gate?.pass()
        current = (next.clip, .now, onEnd)
    }

    /// Always the whole file, also when the key was released before its end: how much text must
    /// come out stays known. The tail is waited for only at the speed of speech, where it is part
    /// of the time from releasing the key to the text.
    func stop(tail: TimeInterval) async -> AudioClip {
        if inRealtime { try? await Task.sleep(for: .seconds(tail)) }
        defer { current = nil }
        return current?.clip ?? AudioClip()
    }

    func abort() { current = nil }

    func snapshot(from sample: Int) -> AudioClip {
        guard let current else { return AudioClip() }
        var recorded = current.clip.samples[...]
        if inRealtime {
            recorded = recorded.prefix(AudioClip.sampleCount(for: (.now - current.began) / .seconds(1)))
        }
        return AudioClip(samples: Array(recorded.dropFirst(max(sample, 0))))
    }
}

/// Receives the finished text and keeps nothing but its length.
private actor CountingDelivery: TextDelivery {
    private(set) var lengths: [RunID: [Int]] = [:]

    func rememberTarget(for run: RunID) {}
    func rememberField(for run: RunID) {}
    func deliver(
        _ text: String, language: SpeechLanguage?, settings: DictationSettings, for run: RunID
    ) -> DeliveryOutcome {
        lengths[run, default: []].append(text.trimmingCharacters(in: .whitespacesAndNewlines).count)
        return .inserted
    }
    func forget(_ run: RunID) {}
}

private actor CollectingFeedback: DictationFeedback {
    private(set) var summaries: [RunID: RunSummary] = [:]
    private(set) var timings: [RunID: RunTiming] = [:]
    /// How often a key press was refused because a dictation was in progress.
    private(set) var refusals = 0

    func phaseChanged(_ phase: DictationPhase) {}
    func show(_ notice: Notice) { if notice == .busy { refusals += 1 } }
    func runFinished(_ summary: RunSummary, timing: RunTiming) {
        summaries[summary.run] = summary
        timings[summary.run] = timing
    }
}

private struct FixedInput: DictationSettingsSource, VocabularySource {
    let settings: DictationSettings
    let list: Vocabulary
    func dictationSettings() -> DictationSettings { settings }
    func vocabulary() -> Vocabulary { list }
}

// MARK: - Result as text

extension SoakReport {
    /// The figures as plain text, one line each.
    public var text: String {
        var lines: [String] = []
        func line(_ label: String, _ value: String) {
            lines.append(label.padding(toLength: max(34, label.count + 1), withPad: " ", startingAt: 0) + value)
        }
        func seconds(_ value: Double?) -> String { value.map { String(format: "%.2f s", $0) } ?? "-" }
        let withText = runs.count { $0.characters != nil }
        let bad = runs.count { !$0.problems.isEmpty }

        line("Result", passed ? "PASSED" : "FAILED")
        line("Dictations", "\(runs.count) of \(planned)")
        line("With text", "\(withText)")
        line("Without text, as expected", "\(runs.count { $0.characters == nil && $0.problems.isEmpty })")
        line("With a problem", "\(bad)")
        for problem in SoakProblem.allCases where pace.hasPreview || !problem.concernsPreview {
            line("  " + problem.rawValue, "\(count(problem))")
        }
        line("Started by nobody", "\(strayRuns)")
        line("Idle at the end", endedIdle ? "yes" : "NO")
        line("Audio altogether", String(format: "%.0f s", runs.reduce(0) { $0 + $1.audioSeconds }))
        line("Loading the first model", seconds(loadSeconds))
        line("Duration of the test", String(format: "%.0f s", self.seconds))
        let usual = runs.filter { !$0.afterSwitch }.map(\.seconds)
        line("Per dictation, median", seconds(Statistics.median(usual)))
        line("Per dictation, longest", seconds(usual.max()))
        if pace.hasPreview {
            let previews = runs.compactMap(\.preview)
            line("Preview, passes", "\(previews.reduce(0) { $0 + $1.passes })")
            line("Preview, texts shown", "\(previews.reduce(0) { $0 + $1.texts + $1.lateTexts })")
            line("Preview, hidden", "\(previews.count(where: \.wasHidden))")
        }
        for run in runs where run.afterSwitch {
            line("Dictation \(run.number), new model loading", "\(seconds(run.seconds)) (\(run.engine))")
        }

        lines.append("\nKind: dictations · with text · with a problem · median · longest (without the model changes)")
        for kind in SoakKind.allCases {
            let part = runs.filter { $0.kind == kind }
            let times = part.filter { !$0.afterSwitch }.map(\.seconds)
            line(
                "  " + kind.rawValue,
                "\(part.count) · \(part.count { $0.characters != nil }) · \(part.count { !$0.problems.isEmpty })"
                    + " · \(seconds(Statistics.median(times))) · \(seconds(times.max()))")
        }
        if pace.isRealtime {
            lines.append("\nFrom releasing the key to the text: dictations · mean · 90 % within · longest (without the model changes)")
            // A recording of minutes takes the model much longer than any sentence.
            let groups = [("all", runs), ("all but \(SoakKind.long.rawValue)", runs.filter { $0.kind != .long })]
            for (name, group) in groups {
                let times = group.filter { !$0.afterSwitch }.compactMap(\.releaseToText)
                line(
                    "  " + name,
                    "\(times.count) · \(seconds(Statistics.mean(times))) · \(seconds(Statistics.percentile(times, 0.9)))"
                        + " · \(seconds(times.max()))")
            }
        }
        lines.append("\nModel: dictations")
        for engine in Set(runs.map(\.engine)).sorted(by: { $0.rawValue < $1.rawValue }) {
            line("  \(engine)", "\(runs.count { $0.engine == engine })")
        }
        lines.append("\nMemory of the process after so many dictations")
        for sample in memory { line("  \(sample.afterRuns)", "\(sample.bytes / 1_000_000) MB") }
        if bad > 0 {
            lines.append("\nDictations with a problem: number · kind · model · audio · time · characters · problem")
            for run in runs where !run.problems.isEmpty {
                lines.append(
                    "  \(run.number) · \(run.kind.rawValue) · \(run.engine) · \(seconds(run.audioSeconds))"
                        + " · \(seconds(run.seconds)) · \(run.characters.map(String.init) ?? "-")"
                        + " · " + run.problems.map(\.rawValue).joined(separator: ", "))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

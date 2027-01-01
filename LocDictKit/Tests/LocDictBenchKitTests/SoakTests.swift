import Foundation
import LocDictCore
import Testing

@testable import LocDictBenchKit

/// Answers after a moment. Clips without any signal give no text, like silence.
private actor TalkingEngine: SpeechEngine {
    enum Fault { case empty, fails, hangs, shortened }

    nonisolated let id: EngineID
    private let faults: [Int: Fault]
    private(set) var requests = 0

    /// - Parameter faults: What goes wrong at the recognition with this number (from 1).
    init(_ id: String = "talking", faults: [Int: Fault] = [:]) {
        self.id = EngineID(rawValue: id)
        self.faults = faults
    }

    func readiness(for language: LanguageChoice) -> EngineReadiness { .ready }
    func load() {}
    func unload() {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        requests += 1
        let fault = faults[requests]
        try await Task.sleep(for: .milliseconds(20))
        switch fault {
        case .empty: return Transcript()
        case .fails: throw EngineError.recognitionFailed(reason: "test")
        case .hangs: try await Task.sleep(for: .seconds(3600))
        case .shortened: return Transcript(text: "Hm", duration: clip.duration)
        case nil: break
        }
        guard clip.samples.contains(where: { $0 != 0 }) else { return Transcript() }
        return Transcript(text: "Ein erfundener Satz", duration: clip.duration)
    }
}

/// Offers the engine selected last; no other engine ever steps in.
private actor Engines: EngineDirectory {
    private let engines: [any SpeechEngine]
    private var selected: EngineID

    init(_ engines: [any SpeechEngine]) {
        self.engines = engines
        self.selected = engines[0].id
    }

    func select(_ id: EngineID) { selected = id }
    func current(for language: LanguageChoice) -> EngineChoice? {
        engines.first { $0.id == selected }.map { EngineChoice(.init(engine: $0, profile: EngineProfile(id: $0.id))) }
    }
    func substitute(for engine: EngineID, language: LanguageChoice) -> EngineCandidate? { nil }
}

@Suite struct SoakTests {
    private func item(_ value: Float, seconds: Double, reference: String = "") -> BenchItem {
        BenchItem(name: "invented", reference: reference) {
            AudioClip(samples: [Float](repeating: value, count: AudioClip.sampleCount(for: seconds)))
        }
    }

    private func soak(
        _ count: Int, _ engines: [TalkingEngine], switches: [Int: EngineID] = [:], limit: TimeInterval = 20,
        pace: SoakPace = .atOnce, sentences: [BenchItem]? = nil
    ) async throws -> SoakReport {
        let directory = Engines(engines)
        let sentence = "ein erfundener satz"
        return try await SoakRunner(
            engines: directory, language: .fixed(.german), pace: pace, limit: limit, memory: { 1_000_000 },
            select: { await directory.select($0) }
        ).run(
            count,
            material: SoakMaterial(
                sentences: sentences ?? [item(0.1, seconds: 2, reference: sentence)],
                long: [item(0.1, seconds: 3, reference: sentence)], silence: [item(0, seconds: 1)]),
            startingWith: engines[0].id, switches: switches)
    }

    @Test func aFaultlessWorkflowPassesWithEveryKind() async throws {
        let report = try await soak(40, [TalkingEngine()])
        #expect(report.runs.filter { !$0.problems.isEmpty } == [])
        #expect(report.passed)
        #expect(report.runs.count == 40)
        #expect(Set(report.runs.map(\.kind)) == Set(SoakKind.allCases))
        #expect(report.memory.map(\.afterRuns) == [0, 25, 40])
        // Silence, keys released too early, and recordings below 0.3 s end without text.
        let silent = report.runs.filter { $0.characters == nil }
        #expect(silent.count { $0.kind == .silence } == 4)
        #expect(silent.count { $0.kind == .releasedEarly } == 2)
        #expect(silent.allSatisfy { [.silence, .releasedEarly, .short].contains($0.kind) })
        #expect(report.text.hasPrefix("Result"))
        #expect(!report.text.lowercased().contains("erfunden"))
        // Nothing about the speed of speech and the preview, which were not tested.
        #expect(report.runs.allSatisfy { $0.releaseToText == nil && $0.preview == nil })
        #expect(!report.text.lowercased().contains("preview") && !report.text.contains("releasing"))
    }

    @Test func everyLossIsFoundAndNamed() async throws {
        // The first two dictations are sentences, the third is too short to be recognized.
        let report = try await soak(
            5, [TalkingEngine(faults: [1: .empty, 2: .fails, 3: .shortened])])
        #expect(!report.passed)
        #expect(report.runs.map(\.problems) == [[.textMissing], [.engineFailure], [], [.textTooShort], []])
        #expect(report.endedIdle)
    }

    @Test func aHangingDictationEndsTheTest() async throws {
        let report = try await soak(5, [TalkingEngine(faults: [2: .hangs])], limit: 0.5)
        #expect(!report.passed)
        #expect(report.runs.count == 2)
        #expect(report.count(.hung) == 1)
        #expect(!report.endedIdle)
    }

    @Test func theModelIsChangedOnTheWay() async throws {
        let (first, second) = (TalkingEngine("first"), TalkingEngine("second"))
        let report = try await soak(6, [first, second], switches: [2: second.id, 5: first.id])
        #expect(report.passed)
        #expect(report.runs.map(\.engine.rawValue) == ["first", "second", "second", "second", "first", "first"])
        #expect(report.runs.map(\.afterSwitch) == [false, true, false, false, true, false])
        #expect(await second.requests == 2)
    }

    @Test func atTheSpeedOfSpeechThePreviewIsCounted() async throws {
        // Sentence, sentence, a short one, and a rushed one; the second and the fourth are released early.
        let report = try await soak(
            4, [TalkingEngine()], pace: .realtime(preview: true),
            sentences: [item(0.1, seconds: 3.2), item(0.1, seconds: 1)])
        #expect(report.runs.filter { !$0.problems.isEmpty } == [])
        #expect(report.passed)
        #expect(report.seconds > 3.2 + 0.5 + 0.5)
        #expect(report.runs[0].seconds >= 3.2 && report.runs[1].seconds < 3)

        let previews = report.runs.compactMap(\.preview)
        #expect(previews.count == 4 && previews.allSatisfy(\.wasHidden))
        #expect(previews[0].passes >= 2 && previews[0].texts == previews[0].passes)
        // Over before the preview begins.
        #expect(previews.dropFirst().allSatisfy { $0.passes == 0 && $0.texts == 0 })

        #expect(report.runs.map { $0.releaseToText != nil } == [true, true, false, true])
        #expect(report.text.contains("From releasing the key") && report.text.contains("Preview, passes"))
        #expect(!report.text.lowercased().contains("erfunden"))
    }

    @Test func textForARecordingWithoutSpeechIsAProblem() {
        let engine = EngineID(rawValue: "talking")
        func problems(_ kind: SoakKind, delivered: [Int]) -> [SoakProblem] {
            SoakRunner.problems(
                of: .init(kind: kind), engine: engine,
                summary: RunSummary(
                    run: RunID(1), ending: delivered.isEmpty ? .noText : .inserted, audioDuration: 5, engine: engine),
                delivered: delivered)
        }
        #expect(problems(.silence, delivered: [36]) == [.textForSilence])
        #expect(problems(.silence, delivered: []) == [])
        #expect(problems(.sentence, delivered: [36]) == [])
    }

    @Test func aSentenceWithoutPreviewIsFound() async throws {
        // Too quiet for the preview, but recognized in the end.
        let report = try await soak(
            1, [TalkingEngine()], pace: .realtime(preview: true), sentences: [item(0.01, seconds: 3.1)])
        #expect(report.runs.map(\.problems) == [[.noPreview]])
    }

    @Test func atTheSpeedOfSpeechWithoutPreview() async throws {
        let report = try await soak(1, [TalkingEngine()], pace: .realtime(preview: false), sentences: [item(0.1, seconds: 1.2)])
        #expect(report.passed)
        #expect(report.runs[0].seconds >= 1.2)
        #expect(report.runs[0].releaseToText != nil && report.runs[0].preview == nil)
        #expect(!report.text.lowercased().contains("preview"))
    }
}

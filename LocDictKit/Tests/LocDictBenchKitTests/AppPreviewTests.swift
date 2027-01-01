import Foundation
import LocDictCore
import Testing

@testable import LocDictBenchKit

/// Hears one word per second that is not silent, and notes how long the clips were.
private actor ListeningEngine: SpeechEngine {
    nonisolated let id = EngineID(rawValue: "listening")
    private let failing: Set<Int>
    private(set) var lengths: [TimeInterval] = []

    /// - Parameter failing: The recognitions (from 1) that end with an error.
    init(failing: Set<Int> = []) { self.failing = failing }

    func readiness(for language: LanguageChoice) -> EngineReadiness { .ready }
    func load() {}
    func unload() {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) throws -> Transcript {
        lengths.append(clip.duration)
        if failing.contains(lengths.count) { throw EngineError.recognitionFailed(reason: "test") }
        let heard = (0..<Int(clip.duration.rounded(.up))).count {
            clip.slice(from: Double($0), to: Double($0 + 1)).peak > 0
        }
        let words = ["eins", "zwei", "drei", "vier"]
        return Transcript(text: words.prefix(heard).joined(separator: " "), duration: clip.duration)
    }
}

@Suite struct AppPreviewTests {
    /// Two seconds of speech, a pause of three, one and a half of speech.
    private let item = BenchItem(name: "a", reference: "") {
        func speech(_ seconds: Double) -> [Float] {
            [Float](repeating: 0.1, count: AudioClip.sampleCount(for: seconds))
        }
        return AudioClip(samples: speech(2) + AudioClip.silence(seconds: 3).samples + speech(1.5))
    }

    private func run(_ engine: ListeningEngine) async throws -> PreviewReport {
        try await AppPreviewRunner(engine: engine, profile: EngineProfile(id: engine.id), language: .fixed(.german))
            .run([item])
    }

    @Test func theModelIsAskedOnlyForNewSpeech() async throws {
        let engine = ListeningEngine()
        let report = try await run(engine)
        let states = report.pieces[0].states
        #expect(states.map(\.audioSeconds) == [1, 2, 3, 4, 5, 6])
        // Once more after the speech has ended, then not until it goes on.
        #expect(states.map(\.askedEngine) == [true, true, true, false, false, true])
        #expect(states.map(\.isAtRest) == [false, false, true, false, false, false])
        #expect(states.map(\.isNewText) == [true, true, true, false, false, true])
        #expect(states.map(\.text) == ["eins", "eins zwei", "eins zwei", "eins zwei", "eins zwei", "eins zwei drei"])
        #expect(report.pieces[0].final.text == "eins zwei drei vier")
        // The first one warms the model up, the last one is the finished text.
        #expect(await engine.lengths == [1, 1, 2, 3, 6, 6.5])

        let figures = try #require(AppPreviewFigures(report.pieces[0]))
        #expect((figures.steps, figures.asked, figures.atRest) == (6, 4, 1))
        #expect((figures.lastWords, figures.finalWords) == (3, 4))
        #expect(figures.medianSeconds != nil && figures.longestSeconds != nil)
        #expect(PreviewScore(report).agreements()[0].changedWords == 0)
    }

    @Test func anErrorIsNotedAndTheTextStaysOnDisplay() async throws {
        let report = try await run(ListeningEngine(failing: [3]))
        let states = report.pieces[0].states
        #expect(states.map { $0.failure != nil } == [false, true, false, false, false, false])
        #expect(states[1].text == "eins" && states[1].isNewText == false && states[1].askedEngine == true)
        #expect(PreviewScore(report).failures == 1)
    }

    @Test func resultFilesWithoutTheNewFieldsStayReadable() throws {
        let old = #"{"audioSeconds": 1, "recognitionSeconds": 0.5, "text": "eins"}"#
        let state = try JSONDecoder().decode(PreviewState.self, from: Data(old.utf8))
        #expect(state == PreviewState(audioSeconds: 1, recognitionSeconds: 0.5, text: "eins"))
        #expect(AppPreviewFigures(PreviewPiece(name: "a", states: [state], final: state)) == nil)
        // And the usual measurement writes none of them.
        #expect(try !String(decoding: JSONEncoder().encode(state), as: UTF8.self).contains("askedEngine"))
    }
}

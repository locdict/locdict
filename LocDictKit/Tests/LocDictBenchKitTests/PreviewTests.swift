import LocDictCore
import Testing

@testable import LocDictBenchKit

/// Answers with a fixed text per clip length (in samples).
private struct InventedEngine: SpeechEngine {
    let id = EngineID(rawValue: "invented")
    let answers: [Int: String]

    func readiness(for language: LanguageChoice) async -> EngineReadiness { .ready }
    func load() async throws {}
    func unload() async {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        guard let text = answers[clip.samples.count] else { throw EngineError.recognitionFailed(reason: "no answer") }
        return Transcript(text: text, duration: clip.duration)
    }
}

@Suite struct PreviewAgreementTests {
    @Test func growingTextIsStable() {
        let result = PreviewAgreement(shown: ["Der", "der Zug", "Der Zug fährt,"], final: "Der Zug fährt heute.")
        #expect((result.shownWords, result.stableWords, result.samePositionWords) == (6, 6, 6))
        #expect((result.distinctWords, result.changedWords) == (3, 0))
    }

    @Test func halfSpokenLastWordCountsUnlessItIsHeldBack() {
        let texts = ["der zu", "der zug fahr", "der zug fährt"]
        let all = PreviewAgreement(shown: texts, final: "der zug fährt heute")
        #expect((all.shownWords, all.stableWords) == (8, 6))
        #expect((all.distinctWords, all.changedWords) == (3, 2))

        let held = PreviewAgreement(shown: texts, final: "der zug fährt heute", hiddenWords: 1)
        #expect((held.shownWords, held.stableWords) == (5, 5))
        #expect((held.distinctWords, held.changedWords) == (2, 0))
    }

    @Test func insertedWordDoesNotShiftTheRest() {
        let result = PreviewAgreement(shown: ["wir gehen morgen los"], final: "wir gehen schon morgen los ja")
        #expect((result.stableWords, result.samePositionWords) == (4, 2))
        #expect(result.changedWords == 0)
    }

    @Test func wordThatChangesTwiceIsCountedOnce() {
        let result = PreviewAgreement(shown: ["ein haus", "ein hase", "ein haus"], final: "ein haus")
        #expect((result.shownWords, result.stableWords) == (6, 5))
        #expect((result.distinctWords, result.changedWords) == (2, 1))
        #expect(result.flicker == 0.5)
    }

    @Test func vanishedWordsCountAsChanged() {
        let result = PreviewAgreement(shown: ["vielen dank", ""], final: "guten morgen")
        #expect((result.shownWords, result.stableWords) == (2, 0))
        #expect((result.distinctWords, result.changedWords) == (2, 2))
    }

    @Test func nothingShownHasNoShares() {
        let result = PreviewAgreement(shown: ["", ""], final: "hallo")
        #expect(result.stability == nil && result.flicker == nil && result.strictStability == nil)
    }
}

@Suite struct PreviewRunnerTests {
    @Test func recognizesGrowingBeginnings() async throws {
        let engine = InventedEngine(answers: [16_000: "der", 32_000: "der zug", 40_000: "der zug fährt"])
        let item = BenchItem(name: "a", reference: "") { .silence(seconds: 9) }
        let report = try await PreviewRunner(engine: engine, language: .fixed(.german), maximumSeconds: 2.5).run([item])
        #expect(report.pieces[0].states.map(\.audioSeconds) == [1, 2])
        #expect(report.pieces[0].states.map(\.text) == ["der", "der zug"])
        #expect(report.pieces[0].final.text == "der zug fährt")

        let score = PreviewScore(report)
        #expect(score.failures == 0 && score.emptyStates == 0)
        #expect(score.recognitionSeconds(atSeconds: 2).count == 1)
        #expect(score.agreement(atSeconds: 2).shownWords == 2)
        #expect(score.load != nil)
    }

    @Test func failureIsNotedAndTheRunGoesOn() async throws {
        let engine = InventedEngine(answers: [16_000: "der", 48_000: "der zug"])
        let item = BenchItem(name: "a", reference: "") { .silence(seconds: 3) }
        let report = try await PreviewRunner(engine: engine, language: .fixed(.german)).run([item])
        #expect(report.pieces[0].states.map(\.text) == ["der", ""])
        #expect(PreviewScore(report).failures == 1)
    }

    @Test func fullLengthIsNotAPreview() {
        #expect(PreviewRunner.lengths(duration: 3, step: 1) == [1, 2])
        #expect(PreviewRunner.lengths(duration: 5, step: 2) == [2, 4])
        #expect(PreviewRunner.lengths(duration: 0.8, step: 1).isEmpty)
    }
}

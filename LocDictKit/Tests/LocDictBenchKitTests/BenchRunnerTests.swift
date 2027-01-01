import Foundation
import LocDictCore
import Testing

@testable import LocDictBenchKit

/// Answers with a fixed text per clip length (in samples).
private actor InventedEngine: SpeechEngine {
    nonisolated let id = EngineID(rawValue: "invented")
    private let answers: [Int: Result<String, EngineError>]
    private let loadError: EngineError?
    private(set) var loads = 0
    private(set) var receivedLengths: [Int] = []
    private(set) var receivedLanguages: Set<LanguageChoice> = []

    init(answers: [Int: Result<String, EngineError>] = [:], loadError: EngineError? = nil) {
        self.answers = answers
        self.loadError = loadError
    }

    func readiness(for language: LanguageChoice) -> EngineReadiness { .ready }

    func load() throws {
        loads += 1
        if let loadError { throw loadError }
    }

    func unload() {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) throws -> Transcript {
        receivedLengths.append(clip.samples.count)
        receivedLanguages.insert(options.language)
        let text = try answers[clip.samples.count, default: .success("")].get()
        return Transcript(text: text, duration: clip.duration)
    }
}

private func item(_ name: String, _ reference: String, samples: Int) -> BenchItem {
    BenchItem(name: name, reference: reference) { AudioClip(samples: [Float](repeating: 0, count: samples)) }
}

@Suite struct BenchRunnerTests {
    @Test func collectsTextLengthAndTime() async throws {
        let engine = InventedEngine(answers: [16_000: .success("Guten Tag."), 8_000: .success("Ja.")])
        var progress: [Int] = []
        let report = try await BenchRunner(engine: engine, language: .fixed(.german)).run(
            [item("a", "guten tag", samples: 16_000), item("b", "ja", samples: 8_000)], modelRevision: "abc"
        ) { progress.append($0) }

        #expect((report.engine, report.modelRevision, report.language) == ("invented", "abc", "de"))
        #expect(report.pieces.map(\.name) == ["a", "b"])
        #expect(report.pieces.map(\.text) == ["Guten Tag.", "Ja."])
        #expect(report.pieces.map(\.audioSeconds) == [1, 0.5])
        #expect(report.pieces.allSatisfy { $0.recognitionSeconds > 0 && $0.failure == nil })
        #expect(report.loadSeconds > 0)
        #expect(progress == [1, 2])
        #expect(await engine.loads == 1)
        #expect(await engine.receivedLanguages == [.fixed(.german)])
        #expect(BenchScore(report).errors == 0)
    }

    @Test func addsPaddingOnBothSidesButReportsTheRealLength() async throws {
        let engine = InventedEngine()
        let report = try await BenchRunner(engine: engine, language: .automatic, padding: 0.5)
            .run([item("a", "", samples: 16_000)])
        #expect(await engine.receivedLengths == [32_000])
        #expect(report.pieces[0].audioSeconds == 1)
        #expect((report.padding, report.language) == (0.5, "auto"))
    }

    @Test func goesOnAfterAnErrorOnOneRecording() async throws {
        let engine = InventedEngine(answers: [1: .failure(.recognitionFailed(reason: "test")), 2: .success("ja")])
        let report = try await BenchRunner(engine: engine, language: .automatic)
            .run([item("a", "nein", samples: 1), item("b", "ja", samples: 2)])
        #expect(report.pieces[0].failure != nil)
        #expect(report.pieces.map(\.text) == ["", "ja"])
    }

    @Test func endsWhenLoadingFailsOrTheRunIsCancelled() async {
        await #expect(throws: EngineError.notInstalled) {
            try await BenchRunner(engine: InventedEngine(loadError: .notInstalled), language: .automatic)
                .run([item("a", "", samples: 1)])
        }
        await #expect(throws: EngineError.cancelled) {
            try await BenchRunner(engine: InventedEngine(answers: [1: .failure(.cancelled)]), language: .automatic)
                .run([item("a", "", samples: 1)])
        }
    }

    @Test func measuresLatency() async throws {
        let engine = InventedEngine()
        let result = try await BenchRunner(engine: engine, language: .automatic)
            .measureLatency(of: .silence(seconds: 1), warmRuns: 4)
        #expect(result.warmSeconds.count == 4)
        #expect(result.medianWarmSeconds != nil)
        #expect(await engine.receivedLengths.count == 5)
    }

    @Test func survivesTheResultFile() throws {
        let report = BenchReport(
            engine: "invented", language: "de", padding: 0.3, loadSeconds: 1.5,
            pieces: [
                BenchPiece(name: "a", reference: "schön", text: "„Schön“", audioSeconds: 1, recognitionSeconds: 0.1),
                BenchPiece(
                    name: "b", reference: "", text: "", audioSeconds: 1, recognitionSeconds: 0.1, failure: "failed"),
            ])
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try report.write(to: file)
        #expect(try BenchReport(contentsOf: file) == report)
    }
}

@Suite struct BenchListTests {
    @Test func readsNamesAndTexts() throws {
        let entries = try BenchList.parse("a_1 guten tag \r\n\nb\tzwei  wörter\nstille\n")
        #expect(
            entries == [
                .init(name: "a_1", reference: "guten tag"), .init(name: "b", reference: "zwei  wörter"),
                .init(name: "stille", reference: ""),
            ])
    }

    @Test func refusesEmptyListsAndDuplicates() {
        #expect(throws: BenchListError.empty) { try BenchList.parse("\n \n") }
        #expect(throws: BenchListError.duplicateName("a")) { try BenchList.parse("a eins\na zwei") }
    }
}

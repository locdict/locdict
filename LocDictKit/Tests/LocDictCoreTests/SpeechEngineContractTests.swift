import Testing
@testable import LocDictCore

/// Pins down what the rest of the app may rely on from any `SpeechEngine`.
@Suite struct SpeechEngineContractTests {
    @Test func readinessDecidesWhetherADictationMayStart() {
        #expect(EngineReadiness.ready.canStartDictation)
        #expect(EngineReadiness.installed.canStartDictation)
        #expect(!EngineReadiness.notInstalled.canStartDictation)
        #expect(!EngineReadiness.languageUnsupported.canStartDictation)
        #expect(!EngineReadiness.unavailable(.insufficientMemory).canStartDictation)
    }

    @Test func transcribeLoadsAnInstalledEngineOnce() async throws {
        let engine = ScriptedEngine(state: .installed, script: [.text("First."), .text("Second.")])
        let clip = AudioClip.silence(seconds: 2)
        let first = try await engine.transcribe(clip, options: TranscriptionOptions(language: .fixed(.german)))
        let second = try await engine.transcribe(clip, options: TranscriptionOptions())
        #expect(first.text == "First." && second.text == "Second.")
        #expect(await engine.loadCount == 1)
        #expect(await engine.readiness(for: .automatic) == .ready)
        #expect(await engine.requests.map(\.options.language) == [.fixed(.german), .automatic])
    }

    @Test func aMissingModelIsReportedInsteadOfDownloaded() async {
        let engine = ScriptedEngine(state: .notInstalled)
        await #expect(throws: EngineError.notInstalled) {
            try await engine.transcribe(.silence(seconds: 1), options: TranscriptionOptions())
        }
        #expect(await engine.requests.isEmpty)
    }

    @Test func unloadReturnsToInstalled() async throws {
        let engine = ScriptedEngine(state: .installed)
        try await engine.load()
        await engine.unload()
        #expect(await engine.readiness(for: .automatic) == .installed)
    }
}

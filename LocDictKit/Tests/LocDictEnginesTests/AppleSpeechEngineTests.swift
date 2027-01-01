import AVFoundation
import Foundation
import LocDictCore
import Speech
import Synchronization
import Testing
@testable import LocDictEngines

/// Stands in for macOS. Nothing in these tests reaches the real speech recognition.
private final class FakeSpeechSystem: AppleSpeechSystem {
    struct State {
        var inventory: [AppleTranscriberInventory] = []
        var inventoryQueries = 0
        var prepared: [AppleRecognizerChoice] = []
        var releases = 0
        var requests: [(choice: AppleRecognizerChoice, hints: [String])] = []
        var running = 0
        var mostRunning = 0
        /// Recognition blocks until this is false or the task is cancelled.
        var held = false
        var failure: (any Error)?
        var installAddsPack = true
    }

    let preferredLanguages: [String]
    let state: Mutex<State>

    init(
        languages: [String] = ["de-DE"], speech: [String] = ["de_DE", "en_US", "en_GB"], installed: [String] = ["de_DE"],
        dictation: [String] = [], dictationInstalled: [String] = []
    ) {
        preferredLanguages = languages
        var initial = State()
        initial.inventory = [
            .init(transcriber: .speech, supported: speech.map(Locale.init), installed: installed.map(Locale.init)),
            .init(transcriber: .dictation, supported: dictation.map(Locale.init), installed: dictationInstalled.map(Locale.init)),
        ]
        state = Mutex(initial)
    }

    func change(_ body: (inout State) -> Void) { state.withLock { body(&$0) } }
    func read<T: Sendable>(_ body: (State) -> T) -> T { state.withLock { body($0) } }

    func inventory() async -> [AppleTranscriberInventory] {
        state.withLock { $0.inventoryQueries += 1; return $0.inventory }
    }

    func prepare(_ choice: AppleRecognizerChoice) async throws {
        try state.withLock {
            if let failure = $0.failure { throw failure }
            $0.prepared.append(choice)
        }
    }

    func recognize(_ clip: AudioClip, with choice: AppleRecognizerChoice, hints: [String]) async throws -> String {
        state.withLock {
            $0.requests.append((choice, hints))
            $0.running += 1
            $0.mostRunning = max($0.mostRunning, $0.running)
        }
        defer { state.withLock { $0.running -= 1 } }
        while read(\.held) { try await Task.sleep(for: .milliseconds(1)) }
        if let failure = state.withLock({ $0.failure }) { throw failure }
        return " made-up text "
    }

    func releaseModels() async { change { $0.releases += 1 } }

    func install(_ choice: AppleRecognizerChoice, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        onProgress(0.5)
        state.withLock {
            guard $0.installAddsPack else { return }
            $0.inventory[0].installed.append(choice.locale)
        }
        onProgress(1)
    }

    /// Waits until `condition` holds; gives up after a few seconds.
    func waitUntil(_ condition: (State) -> Bool) async throws {
        for _ in 0..<5_000 {
            if read(condition) { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("The expected state was not reached.")
    }
}

private let clip = AudioClip.silence(seconds: 1)

private func locale(chosenFor language: LanguageChoice, _ system: FakeSpeechSystem) -> String? {
    let decision = AppleSpeechDecision(
        language: language, inventory: system.read(\.inventory), preferredLanguages: system.preferredLanguages)
    switch decision {
    case .installed(let choice), .notInstalled(let choice): return choice.locale.identifier(.bcp47)
    case .languageUnsupported, .unavailable: return nil
    }
}

@Suite struct AppleSpeechReadinessTests {
    @Test func theFourStatesOfTheSystem() async {
        let engine = AppleSpeechEngine(system: FakeSpeechSystem())
        #expect(engine.id == .apple)
        #expect(await engine.readiness(for: .fixed(.german)) == .ready)
        #expect(await engine.readiness(for: .fixed(.english)) == .notInstalled)
        #expect(await engine.readiness(for: .fixed(SpeechLanguage(rawValue: "eo"))) == .languageUnsupported)

        let none = AppleSpeechEngine(system: FakeSpeechSystem(speech: [], installed: []))
        #expect(await none.readiness(for: .fixed(.german)) == .unavailable(.other))
    }

    @Test func automaticMeansTheLanguageOfTheSystem() async {
        let german = AppleSpeechEngine(system: FakeSpeechSystem(languages: ["de-DE", "en-US"]))
        #expect(await german.readiness(for: .automatic) == .ready)
        let english = AppleSpeechEngine(system: FakeSpeechSystem(languages: ["en-US", "de-DE"]))
        #expect(await english.readiness(for: .automatic) == .notInstalled)
        let other = AppleSpeechEngine(system: FakeSpeechSystem(languages: ["eo"]))
        #expect(await other.readiness(for: .automatic) == .languageUnsupported)
    }

    @Test func languageMatchesWithAndWithoutRegion() {
        let system = FakeSpeechSystem(languages: ["de"])
        #expect(locale(chosenFor: .automatic, system) == "de-DE")
        #expect(locale(chosenFor: .fixed(.german), system) == "de-DE")
        #expect(locale(chosenFor: .fixed(SpeechLanguage(rawValue: "de_DE")), system) == "de-DE")
        // A region Apple does not offer falls back to one it does offer.
        #expect(locale(chosenFor: .fixed(SpeechLanguage(rawValue: "de-LI")), system) == "de-DE")
    }

    @Test func theRegionFollowsTheUserThenTheUsualOne() {
        let british = FakeSpeechSystem(languages: ["de-DE", "en-GB"], installed: [])
        #expect(locale(chosenFor: .fixed(.english), british) == "en-GB")
        let german = FakeSpeechSystem(languages: ["de-DE"], installed: [])
        #expect(locale(chosenFor: .fixed(.english), german) == "en-US")
        let chinese = FakeSpeechSystem(languages: ["zh-Hant"], speech: ["zh_CN", "zh_TW"], installed: [])
        #expect(locale(chosenFor: .automatic, chinese) == "zh-TW")
    }

    @Test func anInstalledVariantBeatsOneThatNeedsADownload() async {
        let system = FakeSpeechSystem(languages: ["en-GB"], installed: ["en_US"])
        #expect(locale(chosenFor: .automatic, system) == "en-US")
        #expect(await AppleSpeechEngine(system: system).readiness(for: .automatic) == .ready)
    }

    @Test func theSecondRecognizerStepsInWhereTheFirstCannot() async throws {
        // The first one does not run on this Mac.
        let old = FakeSpeechSystem(speech: [], installed: [], dictation: ["de_DE"], dictationInstalled: ["de_DE"])
        _ = try await AppleSpeechEngine(system: old).transcribe(clip, options: .init(language: .fixed(.german)))
        #expect(old.read { $0.requests.map(\.choice.transcriber) } == [.dictation])
        // The first one knows the language: it is used even if the second is installed.
        let both = FakeSpeechSystem(installed: [], dictation: ["de_DE"], dictationInstalled: ["de_DE"])
        #expect(await AppleSpeechEngine(system: both).readiness(for: .fixed(.german)) == .notInstalled)
    }

    @Test func theAnswerOfTheSystemIsReusedOnlyForAShortTime() async {
        let system = FakeSpeechSystem()
        let remembering = AppleSpeechEngine(system: system, inventoryLifetime: .seconds(1_000))
        _ = await remembering.readiness(for: .automatic)
        _ = await remembering.readiness(for: .fixed(.english))
        #expect(system.read(\.inventoryQueries) == 1)
        let forgetful = AppleSpeechEngine(system: system, inventoryLifetime: .zero)
        _ = await forgetful.readiness(for: .automatic)
        _ = await forgetful.readiness(for: .automatic)
        #expect(system.read(\.inventoryQueries) == 3)
    }
}

@Suite struct AppleSpeechRecognitionTests {
    @Test func theResultCarriesTextAndLanguage() async throws {
        let system = FakeSpeechSystem()
        let transcript = try await AppleSpeechEngine(system: system).transcribe(
            clip, options: .init(language: .automatic, vocabulary: [" Kubernetes ", "", "Kubernetes", "Swift"]))
        #expect(transcript == Transcript(text: "made-up text", duration: 1, language: .german))
        #expect(system.read { $0.requests.map(\.hints) } == [["Kubernetes", "Swift"]])
        #expect(AppleSpeechDecision.hints(from: (0..<150).map(String.init)).count == 100)
    }

    @Test func missingLanguagePackIsReportedAndNeverDownloaded() async {
        let system = FakeSpeechSystem(installed: [])
        let engine = AppleSpeechEngine(system: system)
        await #expect(throws: EngineError.notInstalled) { try await engine.load() }
        await #expect(throws: EngineError.notInstalled) { try await engine.transcribe(clip, options: .init()) }
        await #expect(throws: EngineError.languageUnsupported) {
            try await engine.transcribe(clip, options: .init(language: .fixed(SpeechLanguage(rawValue: "eo"))))
        }
        #expect(system.read(\.inventory)[0].installed.isEmpty)
        #expect(system.read(\.requests.count) == 0)
    }

    @Test func emptyAudioGivesNoText() async throws {
        let system = FakeSpeechSystem()
        #expect(try await AppleSpeechEngine(system: system).transcribe(AudioClip(), options: .init()).isEmpty)
        #expect(system.read(\.requests.count) == 0)
    }

    @Test func loadPreparesTheLanguageAskedForLastAndOnlyOnce() async throws {
        let system = FakeSpeechSystem(installed: ["de_DE", "en_US"])
        let engine = AppleSpeechEngine(system: system)
        _ = await engine.readiness(for: .fixed(.english))
        try await engine.load()
        try await engine.load()
        #expect(system.read { $0.prepared.map(\.language) } == [.english])
        await engine.unload()
        #expect(system.read(\.releases) == 1)
        try await engine.load()
        #expect(system.read(\.prepared.count) == 2)
    }

    @Test func oneRecognitionAtATimeWhileReadinessStillAnswers() async throws {
        let system = FakeSpeechSystem()
        system.change { $0.held = true }
        let engine = AppleSpeechEngine(system: system, inventoryLifetime: .zero)
        let tasks = (0..<3).map { _ in Task { try await engine.transcribe(clip, options: .init()) } }
        try await system.waitUntil { $0.running == 1 && $0.inventoryQueries == 3 }
        #expect(await engine.readiness(for: .automatic) == .ready)
        system.change { $0.held = false }
        for task in tasks { _ = try await task.value }
        #expect(system.read(\.requests.count) == 3)
        #expect(system.read(\.mostRunning) == 1)
    }

    @Test func cancellingEndsARunningAndAWaitingRecognition() async throws {
        let system = FakeSpeechSystem()
        system.change { $0.held = true }
        let engine = AppleSpeechEngine(system: system)
        let running = Task { try await engine.transcribe(clip, options: .init()) }
        try await system.waitUntil { $0.running == 1 }
        let waiting = Task { try await engine.transcribe(clip, options: .init()) }
        waiting.cancel()
        await #expect(throws: EngineError.cancelled) { try await waiting.value }
        #expect(system.read(\.running) == 1)
        running.cancel()
        await #expect(throws: EngineError.cancelled) { try await running.value }
        // The next request is not blocked by the ones before.
        system.change { $0.held = false }
        #expect(try await !engine.transcribe(clip, options: .init()).isEmpty)
    }

    @Test func errorsCarryOnlyDomainAndNumber() async {
        let system = FakeSpeechSystem()
        let engine = AppleSpeechEngine(system: system)
        system.change {
            $0.failure = NSError(domain: "Example", code: 7, userInfo: [NSLocalizedDescriptionKey: "spoken words"])
        }
        await #expect(throws: EngineError.recognitionFailed(reason: "Example 7")) {
            try await engine.transcribe(clip, options: .init())
        }
        await #expect(throws: EngineError.loadFailed(reason: "Example 7")) { try await engine.load() }
        // Ended by the system, not by the user: a failure, so that another engine can take over.
        system.change { $0.failure = CancellationError() }
        await #expect(throws: EngineError.recognitionFailed(reason: "ended early")) {
            try await engine.transcribe(clip, options: .init())
        }
        system.change {
            $0.failure = NSError(domain: SFSpeechErrorDomain, code: SFSpeechError.Code.noModel.rawValue)
        }
        await #expect(throws: EngineError.notInstalled) { try await engine.transcribe(clip, options: .init()) }
    }

    @Test func installingALanguagePackMakesTheLanguageReady() async throws {
        let system = FakeSpeechSystem()
        let engine = AppleSpeechEngine(system: system, inventoryLifetime: .seconds(1_000))
        let progress = Mutex<[Double]>([])
        #expect(await engine.readiness(for: .fixed(.english)) == .notInstalled)
        try await engine.installLanguagePack(for: .fixed(.english)) { value in progress.withLock { $0.append(value) } }
        #expect(progress.withLock { $0 } == [0.5, 1])
        #expect(await engine.readiness(for: .fixed(.english)) == .ready)

        let offline = FakeSpeechSystem(installed: [])
        offline.change { $0.installAddsPack = false }
        await #expect(throws: EngineError.notInstalled) {
            try await AppleSpeechEngine(system: offline).installLanguagePack(for: .automatic)
        }
    }

    @Test func audioIsConvertedCompletely() throws {
        let tone = AudioClip(samples: (0..<16_000).map { 0.5 * sin(Float($0) * 0.1) })
        let source = try AppleAudio.buffer(from: tone)
        #expect(source.frameLength == 16_000)

        let integers = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let same = try AppleAudio.convert(source, to: integers)
        #expect(same.frameLength == 16_000)
        let sample = try #require(same.int16ChannelData?[0][16])
        #expect(abs(Float(sample) / 32_768 - tone.samples[16]) < 0.001)

        let faster = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        #expect(abs(Int(try AppleAudio.convert(source, to: faster).frameLength) - 48_000) <= 64)
    }
}

/// Uses the real speech recognition of this Mac. Off unless asked for:
/// `LOCDICT_APPLE_SPEECH=1 LOCDICT_TEST_WAV=<file> LOCDICT_TEST_WORD=<word>`, optionally
/// `LOCDICT_TEST_LANGUAGE=<code>`. Needs an installed language pack; downloads nothing.
@Suite struct AppleSpeechSystemTests {
    static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["LOCDICT_APPLE_SPEECH"] != nil))
    func recognizesAWordInARealRecording() async throws {
        let path = try #require(Self.environment["LOCDICT_TEST_WAV"])
        let word = try #require(Self.environment["LOCDICT_TEST_WORD"])
        let language = Self.environment["LOCDICT_TEST_LANGUAGE"].map { LanguageChoice.fixed(SpeechLanguage(rawValue: $0)) }

        let file = try AVAudioFile(forReading: URL(filePath: path))
        let recorded = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: recorded)
        let format = try AppleAudio.buffer(from: clip).format
        let audio = try AppleAudio.convert(recorded, to: format)
        let samples = try #require(audio.floatChannelData?[0])
        let speech = AudioClip(samples: Array(UnsafeBufferPointer(start: samples, count: Int(audio.frameLength))))

        let engine = AppleSpeechEngine()
        try #require(await engine.readiness(for: language ?? .automatic) == .ready)
        let transcript = try await engine.transcribe(
            speech.padded(trailing: 0.5), options: .init(language: language ?? .automatic))
        // Kept out of the expectation: a failing test must not print what was said.
        let found = transcript.text.localizedCaseInsensitiveContains(word)
        #expect(found, "The expected word was not recognized.")
        await engine.unload()
    }
}

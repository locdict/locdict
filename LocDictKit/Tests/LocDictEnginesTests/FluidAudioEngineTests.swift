import AVFAudio
import FluidAudio
import Foundation
import LocDictCore
import Synchronization
import Testing
@testable import LocDictEngines

/// The engines on made-up model files. Nothing here loads a real model.
@Suite struct FluidAudioEngineTests {
    private static let ids: [EngineID] = [.cohereNano, .cohereLarge, .parakeetUltra]

    /// A decision of the user that no error would report if it were changed: dictations come
    /// without filler words.
    @Test func cohereWritesWithoutFillerWords() {
        #expect(CohereEngine.transcriptMode == .clean)
    }

    private func engine(_ id: EngineID, _ f: StoreFixture) throws -> any SpeechEngine {
        switch id {
        case .cohereNano: try CohereEngine(.nano, store: f.store, manifest: f.manifest)
        case .cohereLarge: try CohereEngine(.large, store: f.store, manifest: f.manifest)
        default: try ParakeetEngine(store: f.store, manifest: f.manifest)
        }
    }

    @Test(arguments: ids) func readinessFollowsTheFilesOnDisk(id: EngineID) async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let engine = try engine(id, f)
        #expect(engine.id == id)
        #expect(await engine.readiness(for: .automatic) == .notInstalled)
        try f.write(to: f.store.folder(for: f.manifest))
        #expect(await engine.readiness(for: .automatic) == .installed)
        #expect(await engine.readiness(for: .fixed(.german)) == .installed)
        // A file is missing: damaged, which is not the same as not installed.
        try FileManager.default.removeItem(at: f.store.folder(for: f.manifest).appending(path: "vocab.json"))
        #expect(await engine.readiness(for: .automatic) == .unavailable(.modelDamaged))
    }

    @Test(arguments: [(EngineID.cohereNano, "sv"), (.cohereLarge, "sv"), (.parakeetUltra, "ja")])
    func aLanguageTheModelDoesNotKnowIsRefused(id: EngineID, code: String) async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let engine = try engine(id, f)
        let language = LanguageChoice.fixed(SpeechLanguage(rawValue: code))
        // Without files the model is not installed, whatever the language: no list may show it as installed.
        #expect(await engine.readiness(for: language) == .notInstalled)
        try f.write(to: f.store.folder(for: f.manifest))
        #expect(await engine.readiness(for: language) == .languageUnsupported)
        await #expect(throws: EngineError.languageUnsupported) {
            try await engine.transcribe(.silence(seconds: 1), options: TranscriptionOptions(language: language))
        }
    }

    /// Without the check before loading, the library would crash the test process here.
    @Test(arguments: ids, ["Encoder.mlmodelc/weights/weight.bin", "Encoder.mlmodelc/model.mil"])
    func aModelWithAMissingFileIsNotLoaded(id: EngineID, missing: String) async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.folder(for: f.manifest), omitting: [missing])
        let engine = try engine(id, f)
        await #expect(throws: EngineError.notInstalled) { try await engine.load() }
        await #expect(throws: EngineError.notInstalled) {
            try await engine.transcribe(.silence(seconds: 1), options: TranscriptionOptions())
        }
    }

    /// All files are there with the right size, but they are no model.
    @Test(arguments: ids) func aFailedLoadReportsAFixedReason(id: EngineID) async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        try f.write(to: f.store.folder(for: f.manifest))
        let engine = try engine(id, f)
        await #expect(throws: EngineError.loadFailed(reason: "the model files could not be loaded")) {
            try await engine.load()
        }
        #expect(await engine.readiness(for: .automatic) == .installed)
        await engine.unload()
    }

    @Test func theLibraryIsSilentAndOffline() throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        _ = try engine(.cohereNano, f)
        #expect(ModelHub.offlineMode)
        #expect(AppLogger.minimumLevel == .error)
        #expect(!AppLogger.mirrorsToConsole)
    }

    @Test func theLibraryKnowsEveryListedCohereLanguage() throws {
        for id in [EngineID.cohereNano, .cohereLarge] {
            guard case .listed(let languages) = ModelCatalog.languages(of: id) else {
                Issue.record("no language list"); continue
            }
            #expect(!languages.isEmpty)
            for language in languages {
                #expect(try CohereEngine.libraryLanguage(language).rawValue == language.rawValue)
            }
        }
    }
}

/// The rules for loading and taking turns, checked with a made-up model.
@Suite(.timeLimit(.minutes(1))) struct FluidAudioEngineHostTests {
    /// Lets a test hold a load or a recognition at a known point.
    private actor Gate {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var arrivals = 0

        func pass() async {
            arrivals += 1
            if isOpen { return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
        func waitForArrivals(_ count: Int) async throws {
            while arrivals < count { try await Task.sleep(for: .milliseconds(2)) }
        }
    }

    private struct Failure: Error {}

    private func host(
        _ f: StoreFixture,
        loader: @escaping ModelHost<Int>.Loader = { _ in 1 },
        recognizer: @escaping ModelHost<Int>.Recognizer = { _, _, _ in "text" }
    ) throws -> ModelHost<Int> {
        try f.write(to: f.store.folder(for: f.manifest))
        return ModelHost(
            store: f.store, manifest: f.manifest, languages: .listed([.german]), loader: loader, recognizer: recognizer)
    }

    @Test func simultaneousLoadsShareOneLoad() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let gate = Gate()
        let host = try host(f, loader: { _ in await gate.pass(); return 1 })
        async let first: Void = host.load()
        async let second: Void = host.load()
        try await gate.waitForArrivals(1)
        // Answered while the load is still held.
        #expect(await host.readiness(for: .automatic) == .installed)
        await gate.open()
        _ = try await (first, second)
        try await host.load()
        #expect(await host.loadCount == 1)
        #expect(await host.readiness(for: .automatic) == .ready)
    }

    @Test func aFailedLoadCanBeRepeated() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let failing = Mutex(true)
        let host = try host(f, loader: { _ in
            if failing.withLock({ $0 }) { throw Failure() }
            return 1
        })
        await #expect(throws: EngineError.loadFailed(reason: "the model files could not be loaded")) { try await host.load() }
        failing.withLock { $0 = false }
        try await host.load()
        #expect(await host.readiness(for: .automatic) == .ready)
    }

    @Test func unloadingDuringALoadLeavesNothingInMemory() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let gate = Gate()
        let host = try host(f, loader: { _ in await gate.pass(); return 1 })
        let load = Task { try await host.load() }
        try await gate.waitForArrivals(1)
        let unload = Task { await host.unload() }
        // Give the unload time to arrive while the load is held.
        try await Task.sleep(for: .milliseconds(50))
        await gate.open()
        try await load.value
        await unload.value
        #expect(await host.readiness(for: .automatic) == .installed)
        // The next request loads again.
        #expect(try await host.transcribe(.silence(seconds: 1), language: .automatic).text == "text")
        #expect(await host.loadCount == 2)
        await host.unload()
        #expect(await host.readiness(for: .automatic) == .installed)
    }

    @Test func recognitionsTakeTurnsAndReadinessDoesNotWait() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let gate = Gate()
        let running = Mutex((now: 0, most: 0))
        let host = try host(f, recognizer: { _, _, _ in
            running.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
            defer { running.withLock { $0.now -= 1 } }
            await gate.pass()
            return "text"
        })
        let requests = (0..<3).map { _ in Task { try await host.transcribe(.silence(seconds: 1), language: .automatic) } }
        try await gate.waitForArrivals(1)
        #expect(await host.readiness(for: .automatic) == .ready)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await gate.arrivals == 1)
        await gate.open()
        for request in requests { #expect(try await request.value.text == "text") }
        #expect(running.withLock { $0.most } == 1)
    }

    @Test func aCancelledRecognitionLetsTheNextOneIn() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let gate = Gate()
        // Notices the cancellation only after the gate, and reports it as an error of its own.
        let host = try host(f, recognizer: { _, _, _ in
            await gate.pass()
            if Task.isCancelled { throw Failure() }
            return "text"
        })
        let first = Task { try await host.transcribe(.silence(seconds: 1), language: .automatic) }
        try await gate.waitForArrivals(1)
        first.cancel()
        let second = Task { try await host.transcribe(.silence(seconds: 1), language: .automatic) }
        await gate.open()
        await #expect(throws: EngineError.cancelled) { try await first.value }
        #expect(try await second.value.text == "text")
    }

    @Test func aCancelledRequestDoesNotEndTheLoadForOthers() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let gate = Gate()
        let host = try host(f, loader: { _ in await gate.pass(); try Task.checkCancellation(); return 1 })
        let request = Task { try await host.transcribe(.silence(seconds: 1), language: .automatic) }
        try await gate.waitForArrivals(1)
        request.cancel()
        let load = Task { try await host.load() }
        await gate.open()
        await #expect(throws: EngineError.cancelled) { try await request.value }
        try await load.value
        #expect(await host.readiness(for: .automatic) == .ready)
        #expect(await host.loadCount == 1)
    }

    @Test func theRecognizerGetsTheLanguageAndEnoughAudio() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let host = try host(f, recognizer: { _, samples, language in "\(samples.count) \(language?.rawValue ?? "none")" })
        #expect(try await host.transcribe(.silence(seconds: 1), language: .automatic).text == "16000 none")
        #expect(try await host.transcribe(.silence(seconds: 1), language: .fixed(.german)).text == "16000 de")
        let short = try await host.transcribe(.silence(seconds: 0.1), language: .automatic)
        #expect(short.text == "4800 none")
        #expect(short.segments.first?.end == 0.1)
        #expect(try await host.transcribe(AudioClip(), language: .automatic).isEmpty)
    }

    @Test func aLibraryErrorIsReportedWithoutItsMessage() async throws {
        let f = try StoreFixture(); defer { f.cleanUp() }
        let host = try host(f, recognizer: { _, _, _ in throw Failure() })
        await #expect(throws: EngineError.recognitionFailed(reason: "the model reported an error")) {
            try await host.transcribe(.silence(seconds: 1), language: .automatic)
        }
    }
}

/// With real models. Runs only when the environment names a model folder and a recording:
/// `LOCDICT_MODEL_ROOT` (one folder per model, as the app keeps them), `LOCDICT_TEST_WAV`
/// (16 kHz, mono) and `LOCDICT_TEST_WORD` (a word of the recording).
@Suite(.serialized, .enabled(if: RealModels.root != nil, "needs LOCDICT_MODEL_ROOT"))
struct FluidAudioEngineRealModelTests {
    @Test func cohereNano() async throws {
        let engine = try CohereEngine(.nano, store: RealModels.store())
        try await check(engine, host: engine.host, repeats: 25)
    }

    @Test func parakeetUltra() async throws {
        let engine = try ParakeetEngine(store: RealModels.store())
        try await check(engine, host: engine.host, repeats: 60)
    }

    @Test func cohereLarge() async throws {
        let engine = try CohereEngine(.large, store: RealModels.store())
        try await check(engine, host: engine.host, repeats: 8)
    }

    /// - Parameter repeats: How often the recording is repeated to get one that takes a while.
    private func check<Model>(_ engine: some SpeechEngine, host: ModelHost<Model>, repeats: Int) async throws {
        let clip = try RealModels.clip()
        let word = try #require(RealModels.word)
        #expect(await engine.readiness(for: .automatic) == .installed)

        async let first: Void = engine.load()
        async let second: Void = engine.load()
        _ = try await (first, second)
        #expect(await host.loadCount == 1)
        #expect(await engine.readiness(for: .fixed(.german)) == .ready)

        for language in [LanguageChoice.fixed(.german), .automatic] {
            let transcript = try await engine.transcribe(clip, options: TranscriptionOptions(language: language))
            // Compared outside `#expect`, which would print the recognized text.
            let found = transcript.text.lowercased().contains(word.lowercased())
            #expect(found, "expected word not recognized")
        }

        // A tenth of a second is less than the models accept; it must not be an error.
        await #expect(throws: Never.self) {
            _ = try await engine.transcribe(clip.slice(from: 0, to: 0.1), options: TranscriptionOptions())
        }

        // While a long recognition runs: readiness answers at once, and cancelling ends it early.
        let long = AudioClip(samples: (0..<repeats).flatMap { _ in clip.samples })
        let ended = Mutex(false)
        let recognition = Task {
            defer { ended.withLock { $0 = true } }
            _ = try await engine.transcribe(long, options: TranscriptionOptions(language: .fixed(.german)))
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        let readiness = await engine.readiness(for: .automatic)
        let answered = ContinuousClock.now - start
        #expect(readiness == .ready)
        #expect(answered < .milliseconds(100))
        #expect(!ended.withLock { $0 }, "the recognition was over too soon to tell")
        recognition.cancel()
        await #expect(throws: EngineError.cancelled) { try await recognition.value }

        // The next request is served normally afterwards.
        let after = try await engine.transcribe(clip, options: TranscriptionOptions(language: .fixed(.german)))
        let foundAfter = after.text.lowercased().contains(word.lowercased())
        #expect(foundAfter, "expected word not recognized after a cancelled request")

        await engine.unload()
        #expect(await engine.readiness(for: .automatic) == .installed)
    }
}

private enum RealModels {
    static let root = ProcessInfo.processInfo.environment["LOCDICT_MODEL_ROOT"]
    static let word = ProcessInfo.processInfo.environment["LOCDICT_TEST_WORD"]

    static func store() throws -> ModelStore {
        ModelStore(root: URL(filePath: try #require(root), directoryHint: .isDirectory))
    }

    static func clip() throws -> AudioClip {
        let path = try #require(ProcessInfo.processInfo.environment["LOCDICT_TEST_WAV"])
        let file = try AVAudioFile(forReading: URL(filePath: path))
        try #require(file.processingFormat.sampleRate == AudioClip.sampleRate && file.processingFormat.channelCount == 1)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try #require(buffer.floatChannelData)[0]
        return AudioClip(samples: Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))))
    }
}

import Foundation
import LocDictCore
import Synchronization
import Testing
@testable import LocDictEngines

/// An engine whose state the test sets.
actor StateEngine: SpeechEngine {
    nonisolated let id: EngineID
    var state: EngineReadiness
    private(set) var unloads = 0

    init(_ id: EngineID, _ state: EngineReadiness) {
        self.id = id
        self.state = state
    }

    func set(_ state: EngineReadiness) { self.state = state }
    func readiness(for language: LanguageChoice) async -> EngineReadiness { state }
    func load() async throws {}
    func unload() async { unloads += 1 }
    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript { Transcript() }
}

/// Counts how often engines were created.
actor Made {
    var count = 0
    func note() { count += 1 }
}

@Suite struct EngineRegistryTests {
    let strong = Machine(memoryGB: 32, chipGeneration: 4)
    let german = LanguageChoice.fixed(.german)

    func registry(
        selected: EngineID, on machine: Machine? = nil, _ states: [EngineID: EngineReadiness]
    ) -> (EngineRegistry, [EngineID: StateEngine]) {
        let engines = Dictionary(uniqueKeysWithValues: states.map { ($0.key, StateEngine($0.key, $0.value)) })
        let registry = EngineRegistry(machine: machine ?? strong, selection: { selected }, make: { engines[$0] })
        return (registry, engines)
    }

    @Test func theSelectedModelIsUsedWhenItCanStart() async {
        let (registry, _) = registry(selected: .cohereNano, [.apple: .ready, .cohereNano: .installed])
        let choice = await registry.current(for: german)
        #expect(choice?.candidate.id == .cohereNano)
        #expect(choice?.replaces == nil)
        // The profile comes from the catalog.
        #expect(choice?.candidate.profile == ModelCatalog.standard.descriptor(for: .cohereNano)?.profile)
    }

    @Test func appleStepsInAndTheReasonIsNamed() async {
        let (registry, _) = registry(selected: .cohereNano, [.apple: .ready, .cohereNano: .notInstalled, .parakeetUltra: .installed])
        let choice = await registry.current(for: german)
        #expect(choice?.candidate.id == .apple)
        #expect(choice?.replaces == .init(engine: .cohereNano, reason: .engineNotInstalled))
    }

    @Test func aSecondInstalledModelStepsInWhenAppleCannot() async {
        let (registry, _) = registry(selected: .cohereNano, [.apple: .notInstalled, .cohereNano: .languageUnsupported, .parakeetUltra: .installed])
        let choice = await registry.current(for: german)
        #expect(choice?.candidate.id == .parakeetUltra)
        #expect(choice?.replaces == .init(engine: .cohereNano, reason: .languageUnsupported))
    }

    @Test func withNothingReadyThereIsNoEngine() async {
        let (registry, _) = registry(selected: .cohereNano, [.apple: .unavailable(.systemTooOld), .cohereNano: .notInstalled, .parakeetUltra: .notInstalled, .cohereLarge: .notInstalled])
        #expect(await registry.current(for: german) == nil)
        #expect(await registry.substitute(for: .cohereNano, language: german) == nil)
    }

    @Test func theSubstituteIsAnotherEngineThatCanStart() async {
        let (registry, engines) = registry(selected: .cohereNano, [.apple: .ready, .cohereNano: .ready, .parakeetUltra: .installed])
        #expect(await registry.substitute(for: .cohereNano, language: german)?.id == .apple)
        #expect(await registry.substitute(for: .apple, language: german)?.id == .cohereNano)
        await engines[.apple]?.set(.notInstalled)
        #expect(await registry.substitute(for: .cohereNano, language: german)?.id == .parakeetUltra)
    }

    @Test func aModelThatDoesNotFitThisMacIsNeverUsed() async {
        let weak = Machine(memoryGB: 8, chipGeneration: 2)
        let (registry, _) = registry(selected: .cohereLarge, on: weak, [.apple: .ready, .cohereLarge: .ready])
        let choice = await registry.current(for: german)
        #expect(choice?.candidate.id == .apple)
        #expect(choice?.replaces?.engine == .cohereLarge)
        #expect(await registry.engine(.cohereLarge) == nil)
        #expect(await registry.substitute(for: .apple, language: german) == nil)
    }

    @Test func anUnknownSelectionFallsBackLikeAMissingModel() async {
        let (registry, _) = registry(selected: EngineID(rawValue: "gone-in-this-version"), [.apple: .ready])
        let choice = await registry.current(for: german)
        #expect(choice?.candidate.id == .apple)
        #expect(choice?.replaces?.reason == .engineNotInstalled)
    }

    @Test func everyModelHasExactlyOneEngine() async {
        let made = Made()
        let registry = EngineRegistry(machine: strong, selection: { .cohereNano }, make: { id in
            Task { await made.note() }
            return StateEngine(id, .ready)
        })
        for _ in 0..<5 {
            _ = await registry.current(for: german)
            _ = await registry.substitute(for: .cohereNano, language: german)
        }
        try? await Task.sleep(for: .milliseconds(50))
        // Only the engines that were needed, each once: the selected one and Apple.
        #expect(await made.count == 2)
    }
}

/// A model engine as the app has it, with a made-up model on the real `ModelHost`.
private struct HostedEngine: SpeechEngine {
    let id = EngineID.cohereNano
    let host: ModelHost<Int>

    func readiness(for language: LanguageChoice) async -> EngineReadiness { await host.readiness(for: language) }
    func load() async throws { try await host.load() }
    func unload() async { await host.unload() }
    func retire() async { await host.retire() }
    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        try await host.transcribe(clip, language: options.language)
    }
}

@Suite(.timeLimit(.minutes(2))) struct ModelRemovalTests {
    /// The user removes a model while a dictation or a program is loading it. With a missing
    /// file the library would crash instead of throwing, so no load may run while files go.
    @Test func noLoadIsUnderWayWhileTheFilesAreDeleted() async throws {
        var loadsWithDeletedFiles = 0
        var secondLoads = 0
        let recognitions = Mutex(0)
        for _ in 0..<40 {
            let fixture = try StoreFixture()
            defer { fixture.cleanUp() }
            try fixture.write(to: fixture.store.folder(for: fixture.manifest))
            let started = Mutex(0)
            let broken = Mutex(false)
            let store = fixture.store, manifest = fixture.manifest
            let host = ModelHost<Int>(
                store: store, manifest: manifest, languages: .listed([.german]),
                loader: { _ in
                    started.withLock { $0 += 1 }
                    // Loading takes a while; the files are needed until its end.
                    try await Task.sleep(for: .milliseconds(15))
                    if store.state(of: manifest) != .installed { broken.withLock { $0 = true } }
                    return 1
                },
                recognizer: { _, _, _ in
                    recognitions.withLock { $0 += 1 }
                    return "text"
                })
            let engine = HostedEngine(host: host)
            let registry = EngineRegistry(
                machine: Machine(memoryGB: 64, chipGeneration: 5), selection: { .cohereNano }, make: { _ in engine })
            #expect(await registry.engine(.cohereNano) != nil)

            let request = Task {
                await Recognizer().recognize(
                    AudioClip(samples: [Float](repeating: 0.1, count: 48_000)),
                    options: TranscriptionOptions(language: .fixed(.german)),
                    with: EngineCandidate(engine: engine, profile: EngineProfile(id: engine.id, singleShotLimit: 35)),
                    other: { nil })
            }
            while started.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(1)) }

            try await registry.remove(.cohereNano) { try store.remove(manifest) }
            _ = await request.value

            if broken.withLock({ $0 }) { loadsWithDeletedFiles += 1 }
            if started.withLock({ $0 }) > 1 { secondLoads += 1 }
            #expect(store.state(of: manifest) == .notInstalled)
            #expect(await host.readiness(for: .fixed(.german)) == .notInstalled)
        }
        #expect(loadsWithDeletedFiles == 0)
        #expect(secondLoads == 0)
        // The request that was waiting for the load does not get the model that is being removed.
        #expect(recognitions.withLock { $0 } == 0)
    }

    /// The list of models keeps its "Remove" button while the removal waits for a load to end.
    /// The user clicks it a second time.
    @Test func aSecondRequestToRemoveDoesNotDeleteTheFilesDuringTheLoad() async throws {
        let fixture = try StoreFixture()
        defer { fixture.cleanUp() }
        try fixture.write(to: fixture.store.folder(for: fixture.manifest))
        let store = fixture.store, manifest = fixture.manifest
        let started = Mutex(false)
        let filesGoneDuringLoad = Mutex(false)
        let host = ModelHost<Int>(
            store: store, manifest: manifest, languages: .listed([.german]),
            loader: { _ in
                started.withLock { $0 = true }
                try await Task.sleep(for: .milliseconds(300))
                if store.state(of: manifest) != .installed { filesGoneDuringLoad.withLock { $0 = true } }
                return 1
            },
            recognizer: { _, _, _ in "text" })
        let engine = HostedEngine(host: host)
        let registry = EngineRegistry(
            machine: Machine(memoryGB: 64, chipGeneration: 5), selection: { .apple },
            make: { $0 == .cohereNano ? engine : nil })
        #expect(await registry.engine(.cohereNano) != nil)

        let load = Task { try await engine.load() }
        while !started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
        let first = Task { try await registry.remove(.cohereNano) { try store.remove(manifest) } }
        try await Task.sleep(for: .milliseconds(80))
        let second = try await registry.remove(.cohereNano) { try store.remove(manifest) }
        _ = try? await load.value

        #expect(!second, "the second request does nothing")
        #expect(try await first.value)
        #expect(!filesGoneDuringLoad.withLock { $0 })
        #expect(store.state(of: manifest) == .notInstalled)
    }

    @Test func aSecondRequestToRemoveDoesNotEndTheFirstOnesBlock() async throws {
        let released = Mutex(false)
        let made = Mutex(0)
        let slow = SlowToRetire(isReleased: { released.withLock { $0 } })
        let registry = EngineRegistry(
            machine: Machine(memoryGB: 64, chipGeneration: 5), selection: { .apple },
            make: { id in
                guard id == .cohereNano else { return nil }
                made.withLock { $0 += 1 }
                return slow
            })
        _ = await registry.engine(.cohereNano)

        let first = Task { await registry.remove(.cohereNano) {} }
        try await Task.sleep(for: .milliseconds(50))
        await registry.remove(.cohereNano) {}
        // The first request is still waiting. Until it is over, there is no new engine.
        let duringRemoval = await registry.engine(.cohereNano)
        released.withLock { $0 = true }
        _ = await first.value

        #expect(duringRemoval == nil)
        #expect(made.withLock { $0 } == 1)
    }

    @Test func aModelThatIsNoLongerChosenLetsGoOfItsMemory() async {
        let nano = StateEngine(.cohereNano, .ready)
        let large = StateEngine(.cohereLarge, .ready)
        let registry = EngineRegistry(
            machine: Machine(memoryGB: 64, chipGeneration: 5), selection: { .cohereNano },
            make: { id in
                switch id {
                case .cohereNano: nano
                case .cohereLarge: large
                default: nil
                }
            })
        _ = await registry.engine(.cohereNano)
        _ = await registry.engine(.cohereLarge)

        await registry.unloadAll(except: .cohereNano)

        #expect(await large.unloads == 1)
        #expect(await nano.unloads == 0)
    }

    @Test func afterARemovalTheNextUseMakesANewEngine() async {
        let made = Mutex(0)
        let registry = EngineRegistry(
            machine: Machine(memoryGB: 64, chipGeneration: 5), selection: { .cohereNano },
            make: { id in
                made.withLock { $0 += 1 }
                return StateEngine(id, .ready)
            })
        _ = await registry.engine(.cohereNano)
        await registry.remove(.cohereNano) {}
        // After the removal, the next use makes a new engine.
        #expect(await registry.engine(.cohereNano) != nil)
        #expect(made.withLock { $0 } == 2)
    }
}

private struct SlowToRetire: SpeechEngine {
    let id = EngineID.cohereNano
    let isReleased: @Sendable () -> Bool

    func readiness(for language: LanguageChoice) async -> EngineReadiness { .ready }
    func load() async throws {}
    func unload() async {}
    func retire() async {
        while !isReleased() { try? await Task.sleep(for: .milliseconds(2)) }
    }
    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript { Transcript() }
}

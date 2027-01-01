import Foundation
import LocDictCore
import Synchronization
import Testing
@testable import LocDictAgent

/// The whole chain over a real socket: the helper tool's side, the listener, a session, an engine.
@Suite struct AgentEndToEndTests {
    /// The app's side with an engine that answers "part 1", "part 2", …
    final class App: Sendable {
        let directory: TemporaryDirectory
        let activity = DictationActivity(poll: .milliseconds(5))
        let events = EventRecorder()
        let service: AgentService

        var storeFile: URL { directory.url.appending(path: "accesses.json") }
        var socketFolder: URL { directory.url.appending(path: "agent", directoryHint: .isDirectory) }
        var socketPath: String {
            socketFolder.appending(path: UnixSocketServer.defaultSocketName).path(percentEncoded: false)
        }

        init(directory: TemporaryDirectory? = nil, engine: any SpeechEngine = FakeEngine()) throws {
            let directory = try directory ?? TemporaryDirectory()
            self.directory = directory
            let profile = EngineProfile(id: engine.id, singleShotLimit: 35)
            let host = AgentHostAdapter(
                engine: { _ in (EngineCandidate(engine: engine, profile: profile), "Test model") },
                language: { .fixed(.german) },
                models: { [AgentModel(id: "test", name: "Test model", installed: true, selected: true)] },
                activity: activity)
            service = AgentService(
                directory: directory.url.appending(path: "agent", directoryHint: .isDirectory),
                store: FileAccessStore(file: directory.url.appending(path: "accesses.json")),
                host: host, observer: events)
        }

        func client(_ key: AccessKey) -> AgentClient {
            AgentClient(key: key, environment: [
                AccessKey.environmentVariable: key.text, AgentEndpoint.socketVariable: socketPath,
            ])
        }

        func recording(seconds: Double = 3, pauses: [Double] = []) throws -> OwnedDescriptor {
            let path = try directory.file("a.wav", containing: speechLikeWave(seconds: seconds, pauses: pauses))
            return try AgentClient.openFile(path: path)
        }
    }

    @Test func aProgramWithAnAccessGetsItsFileTranscribed() async throws {
        let app = try App()
        try await app.service.start()
        let access = try await app.service.createAccess(name: "Test program", mayTranscribe: true)
        let client = app.client(access.key)

        #expect(try await client.rights().contains(.transcribe))
        #expect(try await client.models().map(\.name) == ["Test model"])
        let texts = Mutex<[AgentText]>([])
        let summary = try await client.transcribe(file: app.recording(), language: "de") { text in
            texts.withLock { $0.append(text) }
        }
        let received = texts.withLock { $0.map(\.text) }
        #expect(received == ["part 1"])
        #expect(summary.sections == 1)
        #expect(summary.gaps == 0)
        await app.service.stop()
    }

    @Test func aRemovedAccessIsTurnedAwayAtOnce() async throws {
        let app = try App()
        try await app.service.start()
        let access = try await app.service.createAccess(name: "Test program", mayTranscribe: true)
        let client = app.client(access.key)
        #expect(try await !client.rights().isEmpty)

        try await app.service.removeAccess(access.grant.id)
        await #expect(throws: AgentClientError.refused(.accessDenied)) { try await client.rights() }
        #expect(await app.service.accesses().isEmpty)
        await app.service.stop()
    }

    @Test func anAccessWithoutTheRightGetsNoTranscription() async throws {
        let app = try App()
        try await app.service.start()
        let access = try await app.service.createAccess(name: "Status only", mayTranscribe: false)
        let client = app.client(access.key)
        #expect(try await !client.rights().contains(.transcribe))
        await #expect(throws: AgentClientError.refused(.rightMissing)) {
            try await client.transcribe(file: app.recording(), language: nil) { _ in }
        }
        await app.service.stop()
    }

    @Test func aWrongKeyGetsNothing() async throws {
        let app = try App()
        try await app.service.start()
        _ = try await app.service.createAccess(name: "Test program", mayTranscribe: true)
        let stranger = app.client(AccessKey.generate())
        await #expect(throws: AgentClientError.refused(.accessDenied)) { try await stranger.status() }
        await app.service.stop()
    }

    @Test func whileTheInterfaceIsOffNothingCanConnect() async throws {
        let app = try App()
        let access = try await app.service.createAccess(name: "Test program", mayTranscribe: true)
        let client = app.client(access.key)
        // Off: there is not even a socket.
        #expect(!FileManager.default.fileExists(atPath: app.socketPath))
        await #expect(throws: AgentClientError.appUnavailable) { try await client.rights() }

        try await app.service.start()
        #expect(await app.service.isRunning)
        #expect(try await !client.rights().isEmpty)

        await app.service.stop()
        #expect(await !app.service.isRunning)
        #expect(!FileManager.default.fileExists(atPath: app.socketPath))
        await #expect(throws: AgentClientError.appUnavailable) { try await client.rights() }

        // And on again.
        try await app.service.start()
        #expect(try await !client.rights().isEmpty)
        await app.service.stop()
    }

    @Test func accessesSurviveARestartOfTheApp() async throws {
        let directory = try TemporaryDirectory()
        let first = try App(directory: directory)
        let access = try await first.service.createAccess(name: "Test program", mayTranscribe: true)

        let second = try App(directory: directory)
        #expect(await second.service.accesses() == [access.grant])
        try await second.service.start()
        #expect(try await second.client(access.key).rights().contains(.transcribe))
        await second.service.stop()
    }

    @Test func aTranscriptionWaitsForADictation() async throws {
        let app = try App()
        try await app.service.start()
        let access = try await app.service.createAccess(name: "Test program", mayTranscribe: true)
        let client = app.client(access.key)
        await app.activity.phaseChanged(.recording)

        let texts = Mutex<[AgentText]>([])
        let file = try app.recording()
        let job = Task { try await client.transcribe(file: file, language: nil) { text in texts.withLock { $0.append(text) } } }
        try await Task.sleep(for: .milliseconds(300))
        // The dictation is still under way: nothing was recognized for the program.
        let early = texts.withLock(\.count)
        #expect(early == 0)

        await app.activity.phaseChanged(.idle)
        #expect(try await job.value.sections == 1)
        await app.service.stop()
    }

    /// The other side of it: the key is pressed while a section of the program's file is in the very
    /// model the dictation needs. The section ends either while the user is still speaking or after that.
    @Test(arguments: [true, false])
    func aDictationWaitsForOneSectionAtMostAndTheTranscriptionGoesOnAfterwards(sectionEndsFirst: Bool) async throws {
        let model = SharedModel()
        let app = try App(engine: model)
        try await app.service.start()
        let access = try await app.service.createAccess(name: "Test program", mayTranscribe: true)
        let client = app.client(access.key)
        let texts = Mutex<[AgentText]>([])
        // Three sections: cut at 30 and 60 seconds.
        let file = try app.recording(seconds: 80, pauses: [30, 60])
        let job = Task { try await client.transcribe(file: file, language: nil) { text in texts.withLock { $0.append(text) } } }
        #expect(await eventually { await model.started.count == 1 })

        // A whole dictation while the first section is held inside the model.
        let desk = Desk(model: model, activity: app.activity)
        let coordinator = DictationCoordinator(
            capture: desk, engines: desk, settings: desk, vocabulary: desk,
            processor: StandardTextProcessor(vocabulary: desk), delivery: desk, feedback: desk)
        await coordinator.refresh()
        await coordinator.triggerDown()
        #expect(await eventually { await coordinator.state == .recording(RunID(1)) })
        #expect(await eventually { await app.activity.isActive })
        if sectionEndsFirst {
            await model.finishFirst()
            #expect(await eventually { texts.withLock(\.count) == 1 })
            // The next section leaves the model free for the dictation.
            try await Task.sleep(for: .milliseconds(100))
            #expect(await model.requested == 1)
            await coordinator.triggerUp()
        } else {
            await coordinator.triggerUp()
            #expect(await eventually { await model.requested == 2 })
            #expect(await desk.delivered.isEmpty)
            await model.finishFirst()
        }
        #expect(await eventually { await desk.delivered == ["A spoken note."] })
        #expect(await eventually { await coordinator.state == .idle })
        #expect(await desk.notices.isEmpty)

        let summary = try await job.value
        #expect(summary.sections == 3)
        #expect(summary.gaps == 0)
        let received = texts.withLock { $0.map(\.text) }
        #expect(received == ["section", "section", "section"])
        // One section was under way; the dictation came right after it, before the other two.
        let isDictation = await model.started.map { $0 == Desk.spoken }
        #expect(isDictation == [false, true, false, false])
        await app.service.stop()
    }
}

/// One model for dictations and programs. Like the real ones it takes one request at a time, in the
/// order they arrive. The first one stays in it until `finishFirst()`.
private actor SharedModel: SpeechEngine {
    nonisolated let id = EngineID(rawValue: "shared")
    private(set) var requested = 0
    /// The length of the audio of every request whose turn has come.
    private(set) var started: [TimeInterval] = []
    private let first = Gate()
    private var lastTurn: Task<Transcript, Never>?

    func readiness(for language: LanguageChoice) -> EngineReadiness { .ready }
    func load() {}
    func unload() {}
    func finishFirst() { first.open() }

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        requested += 1
        let turn = Task { [lastTurn] in
            _ = await lastTurn?.value
            return await recognize(clip)
        }
        lastTurn = turn
        return await turn.value
    }

    private func recognize(_ clip: AudioClip) async -> Transcript {
        started.append(clip.duration)
        if started.count == 1 { await first.wait() }
        return Transcript(text: clip.duration == Desk.spoken ? "a spoken note" : "section", duration: clip.duration)
    }
}

/// Everything around a dictation: microphone, settings and desktop. Tells the interface for programs
/// about every phase, as the app does.
private actor Desk: AudioCapture, EngineDirectory, DictationSettingsSource, VocabularySource, TextDelivery, DictationFeedback {
    /// Length of the recording, in seconds.
    static let spoken: TimeInterval = 3

    private let model: SharedModel
    private let activity: DictationActivity
    private(set) var delivered: [String] = []
    private(set) var notices: [Notice] = []

    init(model: SharedModel, activity: DictationActivity) {
        self.model = model
        self.activity = activity
    }

    func start(onEnd: @escaping @Sendable (CaptureEndReason) -> Void) {}
    func stop(tail: TimeInterval) -> AudioClip {
        AudioClip(samples: Array(repeating: 0.3, count: AudioClip.sampleCount(for: Self.spoken)))
    }
    func abort() {}
    func snapshot(from sample: Int) -> AudioClip { AudioClip() }

    func current(for language: LanguageChoice) -> EngineChoice? {
        EngineChoice(EngineCandidate(engine: model, profile: EngineProfile(id: model.id)))
    }
    func substitute(for engine: EngineID, language: LanguageChoice) -> EngineCandidate? { nil }

    func dictationSettings() -> DictationSettings { DictationSettings() }
    func vocabulary() -> Vocabulary { Vocabulary(parsing: "") }

    func rememberTarget(for run: RunID) {}
    func rememberField(for run: RunID) {}
    func deliver(
        _ text: String, language: SpeechLanguage?, settings: DictationSettings, for run: RunID
    ) -> DeliveryOutcome {
        delivered.append(text)
        return .inserted
    }
    func forget(_ run: RunID) {}

    func phaseChanged(_ phase: DictationPhase) async { await activity.phaseChanged(phase) }
    func show(_ notice: Notice) { notices.append(notice) }
    func runFinished(_ summary: RunSummary, timing: RunTiming) {}
}

@Suite struct FileAccessStoreTests {
    @Test func theFileHoldsDigestsAndIsPrivate() async throws {
        let directory = try TemporaryDirectory()
        let file = directory.url.appending(path: "accesses.json")
        let store = FileAccessStore(file: file)
        #expect(await store.grants().isEmpty)

        let created = AccessGrant.create(name: "Test program", mayTranscribe: true)
        try await store.add(created.grant)
        let contents = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        #expect(!contents.contains(created.key.text))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        #expect(await FileAccessStore(file: file).grants() == [created.grant])
        #expect(try await store.remove(created.grant.id))
        #expect(try await !store.remove(created.grant.id))
        #expect(await FileAccessStore(file: file).grants().isEmpty)
    }

    /// The access does not exist, list and file are the same: nothing is waiting to be written,
    /// and no window may say so.
    @Test func aCreationThatFailedLeavesNothingToSave() async throws {
        let directory = try TemporaryDirectory()
        let folder = directory.url.appending(path: "store", directoryHint: .isDirectory)
        let file = folder.appending(path: "accesses.json")
        let store = FileAccessStore(file: file)
        let existing = AccessGrant.create(name: "First", mayTranscribe: true)
        try await store.add(existing.grant)
        let path = folder.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }

        let failed = AccessGrant.create(name: "Second", mayTranscribe: true)
        await #expect(throws: (any Error).self) { try await store.add(failed.grant) }

        #expect(await store.grants() == [existing.grant])
        #expect(await FileAccessStore(file: file).grants() == [existing.grant])
        #expect(await !store.hasUnsavedChanges)
    }

    @Test func aRemovalThatCouldNotBeWrittenIsWrittenAtTheNextAttempt() async throws {
        let directory = try TemporaryDirectory()
        let folder = directory.url.appending(path: "store", directoryHint: .isDirectory)
        let file = folder.appending(path: "accesses.json")
        let store = FileAccessStore(file: file)
        let created = AccessGrant.create(name: "Test program", mayTranscribe: true)
        try await store.add(created.grant)

        // The folder cannot be written to: the removal takes effect, but the file keeps the access.
        let path = folder.path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        await #expect(throws: (any Error).self) { try await store.remove(created.grant.id) }
        #expect(await store.grants().isEmpty)
        #expect(await store.hasUnsavedChanges)
        #expect(await FileAccessStore(file: file).grants() == [created.grant])

        // Still not writable: trying again changes nothing and does not throw away the state.
        await #expect(throws: (any Error).self) { try await store.saveIfNeeded() }
        #expect(await store.hasUnsavedChanges)

        // Writable again: the same call writes the file now.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        #expect(try await store.remove(created.grant.id))
        #expect(await !store.hasUnsavedChanges)
        #expect(await FileAccessStore(file: file).grants().isEmpty)
    }

    @Test func anUnreadableFileMeansNoAccess() async throws {
        let directory = try TemporaryDirectory()
        let file = URL(filePath: try directory.file("accesses.json", containing: Data("{ broken".utf8)))
        #expect(await FileAccessStore(file: file).grants().isEmpty)
    }

    @Test func aNameIsOneShortLine() {
        #expect(AgentService.cleaned("  My\n agent \t tool ") == "My agent tool")
        #expect(AgentService.cleaned(" \n ") == "Program")
        #expect(AgentService.cleaned(String(repeating: "a", count: 200)).count == 60)
    }
}

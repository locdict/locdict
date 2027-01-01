import Darwin
import Foundation
import LocDictCore
import Testing

@testable import LocDictAgent

/// The app with one access, and what a helper tool does with it.
private struct Setup {
    let directory: TemporaryDirectory
    let grant: AccessGrant
    let key: String
    let engine: FakeEngine
    let host: FakeHost
    let access: MemoryAccessStore
    let events = EventRecorder()
    let sessions: AgentSessions

    init(
        mayTranscribe: Bool = true,
        engine: FakeEngine = FakeEngine(),
        host: FakeHost? = nil,
        limits: AgentLimits = .standard,
        recognizer: Recognizer = Recognizer(),
        sleep: @escaping Sleeper = realSleep
    ) throws {
        directory = try TemporaryDirectory()
        let created = AccessGrant.create(name: "Test", mayTranscribe: mayTranscribe)
        grant = created.grant
        key = created.key.text
        self.engine = engine
        self.host = host ?? FakeHost(engine)
        access = MemoryAccessStore([created.grant])
        sessions = AgentSessions(
            host: self.host, access: access, observer: events, limits: limits,
            recognizer: recognizer, sleep: sleep)
    }

    /// A connection that is being served but has not signed in.
    func connect() -> (channel: MemoryChannel, served: ServedConnection) {
        let channel = MemoryChannel()
        // Not all of `self`: the directory must go away with the test.
        let sessions = sessions
        return (channel, ServedConnection { await sessions.serve(channel) })
    }

    func signIn() async throws -> (channel: MemoryChannel, served: ServedConnection) {
        let connection = connect()
        try await connection.channel.request(.hello(version: AgentProtocol.version, key: key))
        guard case .welcome? = try await connection.channel.reply() else { throw MemoryChannel.Closed() }
        return connection
    }

    func wave(seconds: Double, pauses: [Double] = [], name: String = "a.wav") throws -> OwnedDescriptor {
        let path = try directory.file(name, containing: speechLikeWave(seconds: seconds, pauses: pauses))
        return try .openForReading(path: path)
    }

    /// 80 seconds that are cut at 30 and 60 seconds.
    func longWave() throws -> OwnedDescriptor { try wave(seconds: 80, pauses: [30, 60]) }
}

private func texts(_ replies: [AgentReply]) -> [AgentText] {
    replies.compactMap { if case .text(let text) = $0 { text } else { nil } }
}

@Suite(.timeLimit(.minutes(1))) struct AgentSignInTests {
    @Test func tellsTheRightsInAFixedOrder() async throws {
        let setup = try Setup()
        let (channel, served) = setup.connect()
        try await channel.request(.hello(version: 1, key: setup.key))

        #expect(try await channel.reply() == .welcome(version: 1, rights: [.status, .models, .transcribe]))
        await channel.hangUp()
        await served.value
        #expect(await setup.events.events == [.connected(access: setup.grant.id), .disconnected(access: setup.grant.id)])
        #expect(await channel.isClosed)
    }

    @Test func dropsAConnectionThatSaysNothing() async throws {
        var limits = AgentLimits()
        limits.helloSeconds = 0.05
        let setup = try Setup(limits: limits)
        let (channel, served) = setup.connect()

        #expect(try await channel.remainingReplies().isEmpty)
        await served.value
        #expect(await setup.events.events == [.refused(.accessDenied)])
    }

    @Test(arguments: [0, 2])
    func refusesAnotherVersion(version: Int) async throws {
        let setup = try Setup()
        try await expectRefusal(.versionMismatch, setup) {
            try await $0.request(.hello(version: version, key: setup.key))
        }
    }

    @Test func refusesUnknownKeys() async throws {
        let setup = try Setup()
        for key in ["", "ldk1_", AccessKey.generate().text, setup.key + "x", String(setup.key.dropLast())] {
            try await expectRefusal(.accessDenied, setup) { try await $0.request(.hello(version: 1, key: key)) }
        }
    }

    @Test(arguments: [AgentRequest.status, .models, .cancel, .transcribe(language: nil)])
    func refusesRequestsBeforeSigningIn(request: AgentRequest) async throws {
        let setup = try Setup()
        let file = try setup.wave(seconds: 1)
        try await expectRefusal(.accessDenied, setup) { try await $0.request(request, file: file) }
        #expect(await setup.engine.calls == 0)
    }

    @Test func refusesAnUnreadableFirstMessage() async throws {
        try await expectRefusal(.accessDenied, try Setup()) { await $0.requestRaw("{") }
    }

    /// The access disappears between the first look at it and the answer.
    @Test func refusesAnAccessThatIsRemovedWhileSigningIn() async throws {
        let setup = try Setup()
        let (reached, release) = (Gate(), Gate())
        await setup.access.holdNextAnswer(reached: reached, release: release)
        let (channel, served) = setup.connect()
        try await channel.request(.hello(version: 1, key: setup.key))
        await reached.wait()
        await setup.access.remove(setup.grant.id)
        await setup.sessions.disconnect(access: setup.grant.id)
        release.open()

        #expect(try await channel.remainingReplies() == [.error(.accessDenied)])
        await served.value
    }

    @Test func limitsTheNumberOfConnections() async throws {
        var limits = AgentLimits()
        limits.maximumConnections = 1
        let setup = try Setup(limits: limits)
        let first = try await setup.signIn()
        try await expectRefusal(.tooManyConnections, setup) { _ in }

        await first.channel.hangUp()
        await first.served.value
        let second = try await setup.signIn()
        await second.channel.hangUp()
        await second.served.value
    }

    private func expectRefusal(
        _ code: AgentErrorCode, _ setup: Setup, sourceLocation: SourceLocation = #_sourceLocation,
        after action: (MemoryChannel) async throws -> Void
    ) async throws {
        let (channel, served) = setup.connect()
        try await action(channel)
        #expect(try await channel.remainingReplies() == [.error(code)], sourceLocation: sourceLocation)
        await served.value
        #expect(await setup.events.events.last == .refused(code), sourceLocation: sourceLocation)
    }
}

@Suite(.timeLimit(.minutes(1))) struct AgentRequestTests {
    @Test func answersStatusAndModelsButTranscribesOnlyWithTheRight() async throws {
        let setup = try Setup(mayTranscribe: false)
        let (channel, served) = try await setup.signIn()

        try await channel.request(.status)
        #expect(try await channel.reply() == .status(AgentStatus(engine: "test", engineName: "Test Model", busy: false)))
        try await channel.request(.models)
        #expect(try await channel.reply() == .models(await setup.host.models()))
        try await channel.request(.transcribe(language: nil), file: try setup.wave(seconds: 1))
        #expect(try await channel.reply() == .error(.rightMissing))
        // The connection is still usable.
        try await channel.request(.status)
        #expect(try await channel.reply() != nil)

        await channel.hangUp()
        await served.value
        #expect(await setup.engine.calls == 0)
        let id = setup.grant.id
        #expect(await setup.events.events == [
            .connected(access: id), .served(access: id, right: .status), .served(access: id, right: .models),
            .refused(.rightMissing), .served(access: id, right: .status), .disconnected(access: id),
        ])
    }

    @Test func reportsADictationAsBusyAndAMissingModel() async throws {
        let setup = try Setup(host: FakeHost(nil))
        await setup.host.startDictation(reached: Gate())
        let (channel, served) = try await setup.signIn()

        try await channel.request(.status)
        #expect(try await channel.reply() == .status(AgentStatus(engine: nil, engineName: nil, busy: true)))
        await channel.hangUp()
        await served.value
    }

    @Test(arguments: ["", "{", "[]", #"{"type":"record"}"#, #"{"type":"hello","version":1,"key":"x"}"#])
    func survivesAnUnreadableMessage(payload: String) async throws {
        let setup = try Setup()
        let (channel, served) = try await setup.signIn()

        await channel.requestRaw(payload)
        #expect(try await channel.reply() == .error(.badRequest))
        try await channel.request(.models)
        #expect(try await channel.reply() == .models(await setup.host.models()))
        await channel.hangUp()
        await served.value
    }

    @Test func checksTheAccessBeforeEveryRequest() async throws {
        let setup = try Setup()
        let removed = try await setup.signIn()
        try await removed.channel.request(.status)
        #expect(try await removed.channel.reply() != .error(.disconnected))
        await setup.access.remove(setup.grant.id)
        try await removed.channel.request(.status)
        #expect(try await removed.channel.remainingReplies() == [.error(.disconnected)])
        await removed.served.value
    }

    /// The access disappears after it was checked, while the answer is being put together.
    @Test func sendsNoAnswerWhenTheAccessIsRemovedMeanwhile() async throws {
        let setup = try Setup()
        let (channel, served) = try await setup.signIn()
        let (access, id) = (setup.access, setup.grant.id)
        await setup.host.onListingModels { await access.remove(id) }
        try await channel.request(.models)
        #expect(try await channel.remainingReplies() == [.error(.disconnected)])
        await served.value
    }

    /// The same access with a new key: whoever signed in with the old one is out.
    @Test func noticesAReplacedKey() async throws {
        let setup = try Setup()
        let (channel, served) = try await setup.signIn()
        var changed = setup.grant
        changed.keyDigest = AccessKey.generate().digest
        await setup.access.replace(changed)
        try await channel.request(.models)
        #expect(try await channel.remainingReplies() == [.error(.disconnected)])
        await served.value
    }

    @Test func closesAFileNobodyAskedFor() async throws {
        let setup = try Setup()
        let (channel, served) = try await setup.signIn()
        let path = try setup.directory.file("a.wav", containing: speechLikeWave(seconds: 1))

        try await channel.request(.status, file: .openForReading(path: path))
        _ = try await channel.reply()
        // The answer to a second request shows that the first one is completely done.
        try await channel.request(.status)
        _ = try await channel.reply()
        #expect(openDescriptorCount(forFileAt: path) == 0)
        await channel.hangUp()
        await served.value
    }

    @Test func disconnectsOnlyTheGivenAccess() async throws {
        let setup = try Setup()
        let other = AccessGrant.create(name: "Other", mayTranscribe: false)
        await setup.access.replace(other.grant)
        let first = try await setup.signIn()
        let second = setup.connect()
        try await second.channel.request(.hello(version: 1, key: other.key.text))
        _ = try await second.channel.reply()

        await setup.sessions.disconnect(access: setup.grant.id)
        #expect(await first.channel.isClosed)
        #expect(await !second.channel.isClosed)
        await setup.sessions.disconnectAll()
        #expect(await second.channel.isClosed)
        await first.served.value
        await second.served.value
    }
}

@Suite(.timeLimit(.minutes(1))) struct AgentTranscriptionTests {
    @Test func transcribesLongAudioInSections() async throws {
        let setup = try Setup()
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.longWave())
        let replies = try await channel.repliesUntilEnd()

        #expect(replies.first == .started)
        #expect(replies.last == .done(AgentSummary(sections: 3, gaps: 0, audioSeconds: 80, engine: "test")))
        let sections = texts(replies)
        #expect(sections.map(\.index) == [0, 1, 2])
        #expect(sections.map(\.text) == ["part 1", "part 2", "part 3"])
        // Without holes and overlaps, cut in the pauses.
        #expect(sections.first?.start == 0)
        #expect(sections.last?.end == 80)
        #expect(zip(sections, sections.dropFirst()).allSatisfy { $0.end == $1.start })
        #expect(abs((sections.first?.end ?? 0) - 30) < 0.25)
        #expect(await setup.engine.durations.allSatisfy { $0 <= 35 })
        #expect(await setup.host.dictationChecks == 3)

        await channel.hangUp()
        await served.value
        let id = setup.grant.id
        #expect(await setup.events.events == [
            .connected(access: id), .transcriptionStarted(access: id),
            .transcriptionEnded(access: id, sections: 3, gaps: 0, error: nil), .disconnected(access: id),
        ])
        #expect(await !channel.sendsOverlapped)
    }

    /// A pause so long that a section lies inside it from end to end, filled with room noise.
    /// What a pause is, is told by the loudest sample read so far: the section never reaches the model.
    @Test func aSectionOfRoomNoiseIsNotRecognized() async throws {
        let engine = FakeEngine()
        let setup = try Setup(engine: engine, host: FakeHost(engine, maximumPause: 2))
        let (channel, served) = try await setup.signIn()
        let path = try setup.directory.file(
            "a.wav", containing: speechLikeWave(seconds: 80, longPause: 10..<50, noise: 0.005))
        try await channel.request(.transcribe(language: nil), file: .openForReading(path: path))
        let replies = try await channel.repliesUntilEnd()

        guard case .done(let summary) = replies.last else {
            Issue.record("no summary")
            return
        }
        #expect(summary.audioSeconds == 80)
        #expect(summary.gaps == 0)
        // The two parts with speech, each with the two seconds that are left of the pause next to
        // it. The part in between is not among them.
        let received = await engine.durations
        try #require(received.count == 2)
        #expect(abs(received[0] - 12) < 0.1)
        #expect(abs(received[1] - 32) < 0.1)

        await channel.hangUp()
        await served.value
    }

    /// The model gets less audio than the file has. The times still are those of the file.
    @Test func shortenedPausesDoNotMoveTheTimes() async throws {
        let engine = FakeEngine()
        let setup = try Setup(engine: engine, host: FakeHost(engine, maximumPause: 2))
        let (channel, served) = try await setup.signIn()
        // Cut at 30 seconds, in the middle of what the first section can see of the long pause,
        // and at 60 seconds. So 5 seconds of the pause belong to the first section, 15 to the second.
        let path = try setup.directory.file(
            "a.wav", containing: speechLikeWave(seconds: 80, pauses: [60], longPause: 25..<45))
        try await channel.request(.transcribe(language: nil), file: .openForReading(path: path))
        let replies = try await channel.repliesUntilEnd()

        #expect(replies.last == .done(AgentSummary(sections: 3, gaps: 0, audioSeconds: 80, engine: "test")))
        let sections = texts(replies)
        try #require(sections.count == 3)
        #expect(sections[0].start == 0)
        #expect(abs(sections[0].end - 30) < 0.1)
        #expect(sections[1].start == sections[0].end)
        #expect(abs(sections[1].end - 60) < 0.1)
        #expect(sections[2].start == sections[1].end)
        #expect(sections[2].end == 80)
        let received = await engine.durations
        try #require(received.count == 3)
        #expect(abs(received[0] - 27) < 0.1)
        #expect(abs(received[1] - 17) < 0.1)
        #expect(abs(received[2] - 20) < 0.1)

        await channel.hangUp()
        await served.value
    }

    /// Later parts of the file are read only when they are needed: while the first section is
    /// being recognized, the end of the file is silenced, and the engine then gets silence.
    @Test func readsTheFilePieceByPiece() async throws {
        let (reached, release, peaks) = (Gate(), Gate(), Mailbox<Float>())
        let setup = try Setup(engine: FakeEngine { call, clip in
            await peaks.put(clip.samples.map(abs).max() ?? 0)
            if call == 1 {
                reached.open()
                await release.wait()
            }
            return "part"
        })
        let (channel, served) = try await setup.signIn()
        let file = try setup.longWave()
        try await channel.request(.transcribe(language: nil), file: file)
        await reached.wait()
        let writer = try FileHandle(forWritingTo: setup.directory.url.appending(path: "a.wav"))
        try writer.seek(toOffset: 44 + 40 * 32_000)
        try writer.write(contentsOf: Data(count: 40 * 32_000))
        try writer.close()
        release.open()

        #expect(texts(try await channel.repliesUntilEnd()).count == 3)
        #expect(try await peaks.take(timeout: 1) ?? 0 > 0.4)
        _ = try await peaks.take(timeout: 1)
        #expect(try await peaks.take(timeout: 1) == 0)
        #expect(await setup.engine.durations.allSatisfy { $0 <= 35 })
        await channel.hangUp()
        await served.value
    }

    @Test func keepsToAShorterLimitOfTheModel() async throws {
        let engine = FakeEngine()
        let setup = try Setup(engine: engine, host: FakeHost(engine, limit: 10))
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.longWave())

        let sections = texts(try await channel.repliesUntilEnd())
        #expect(sections.count >= 8)
        #expect(sections.last?.end == 80)
        #expect(await engine.durations.allSatisfy { $0 <= 10 })
        await channel.hangUp()
        await served.value
    }

    @Test func marksAFailedSectionAndSkipsSilence() async throws {
        let setup = try Setup(engine: FakeEngine { call, _ in
            switch call {
            case 1: return "."
            case 2: throw EngineError.recognitionFailed(reason: "secret words")
            default: return "end"
            }
        })
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.longWave())
        let replies = try await channel.repliesUntilEnd()

        #expect(texts(replies).map(\.text) == ["***", "end"])
        #expect(texts(replies).map(\.gap) == [true, false])
        #expect(texts(replies).map(\.index) == [0, 1])
        #expect(replies.last == .done(AgentSummary(sections: 2, gaps: 1, audioSeconds: 80, engine: "test")))
        await channel.hangUp()
        await served.value
    }

    /// `installed` makes the recognizer load the engine, which fails here.
    @Test func endsWhenTheModelCannotBeUsed() async throws {
        let setup = try Setup(engine: FakeEngine(readiness: .installed))
        #expect(try await transcribe(setup) == [.started, .error(.recognitionFailed)])
        #expect(await setup.engine.calls == 0)
    }

    @Test func refusesWithoutAReadyModel() async throws {
        #expect(try await transcribe(try Setup(host: FakeHost(nil))) == [.error(.noEngine)])
        #expect(try await transcribe(try Setup(engine: FakeEngine(readiness: .notInstalled))) == [.error(.noEngine)])
        #expect(try await transcribe(try Setup(engine: FakeEngine(readiness: .languageUnsupported))) == [.error(.languageUnsupported)])
    }

    @Test func usesTheRequestedLanguage() async throws {
        let cases: [(String?, LanguageChoice)] = [(nil, .fixed(.german)), ("EN", .fixed(.english)), ("auto", .automatic)]
        for (code, expected) in cases {
            let setup = try Setup()
            _ = try await transcribe(setup, language: code)
            #expect(await setup.host.askedLanguages == [expected])
            #expect(await setup.engine.languages == [expected])
        }
        for code in ["", "x", "../de", "german"] {
            #expect(try await transcribe(try Setup(), language: code) == [.error(.languageUnsupported)])
        }
    }

    @Test func refusesWithoutAFileAndIgnoresAPath() async throws {
        let setup = try Setup()
        let path = try setup.directory.file("a.wav", containing: speechLikeWave(seconds: 1))
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil))
        #expect(try await channel.reply() == .error(.fileMissing))
        await channel.requestRaw(#"{"type":"transcribe","path":"\#(path)","file":"\#(path)"}"#)
        #expect(try await channel.reply() == .error(.fileMissing))
        await channel.hangUp()
        await served.value
        #expect(await setup.engine.calls == 0)
    }

    @Test func refusesFilesThatCannotBeTranscribed() async throws {
        var limits = AgentLimits()
        limits.maximumFileBytes = 100_000
        limits.maximumAudioSeconds = 2
        let setup = try Setup(limits: limits)
        let text = try setup.directory.file("a.txt", containing: Data("not audio".utf8))
        let empty = try setup.directory.file("empty.wav", containing: Data())
        let folder = setup.directory.url.path(percentEncoded: false)
        let writeOnly = OwnedDescriptor(adopting: open(text, O_WRONLY))

        #expect(try await transcribe(setup, file: .openForReading(path: text)) == [.error(.audioUnsupported)])
        #expect(try await transcribe(setup, file: .openForReading(path: empty)) == [.error(.audioUnsupported)])
        #expect(try await transcribe(setup, file: .openForReading(path: folder)) == [.error(.fileNotReadable)])
        #expect(try await transcribe(setup, file: writeOnly) == [.error(.fileNotReadable)])
        #expect(try await transcribe(setup, file: setup.wave(seconds: 4)) == [.error(.fileTooLarge)])
        #expect(try await transcribe(setup, file: setup.wave(seconds: 3)) == [.error(.audioTooLong)])
        #expect(await setup.engine.calls == 0)
        // None of this blocks the place for the next one.
        #expect(try await transcribe(setup).last == .done(AgentSummary(sections: 1, gaps: 0, audioSeconds: 1, engine: "test")))
    }

    @Test func runsOneTranscriptionAtATime() async throws {
        let (reached, release) = (Gate(), Gate())
        let setup = try Setup(engine: FakeEngine { _, _ in
            reached.open()
            await release.wait()
            return "text"
        })
        let first = try await setup.signIn()
        let second = try await setup.signIn()
        try await first.channel.request(.transcribe(language: nil), file: try setup.wave(seconds: 1))
        #expect(try await first.channel.reply() == .started)
        await reached.wait()

        // From another connection and from the same one.
        for channel in [second.channel, first.channel] {
            try await channel.request(.transcribe(language: nil), file: try setup.wave(seconds: 1, name: "b.wav"))
            #expect(try await channel.reply() == .error(.busy))
        }
        try await second.channel.request(.status)
        #expect(try await second.channel.reply() == .status(AgentStatus(engine: "test", engineName: "Test Model", busy: true)))

        release.open()
        #expect(texts(try await first.channel.repliesUntilEnd()).count == 1)
        // The place is free as soon as the first one hears of the end.
        try await second.channel.request(.transcribe(language: nil), file: try setup.wave(seconds: 1))
        #expect(try await second.channel.reply() == .started)
        #expect(texts(try await second.channel.repliesUntilEnd()).count == 1)
        for connection in [first, second] {
            await connection.channel.hangUp()
            await connection.served.value
        }
    }

    @Test func stopsWhenTheProgramCancels() async throws {
        let held = try HeldTranscription()
        let setup = held.setup
        let (channel, served) = try await held.start()
        try await channel.request(.cancel)
        #expect(try await channel.reply() == .error(.cancelled))
        held.release.open()

        // The connection stays usable, and a late "cancel" is no error.
        try await channel.request(.cancel)
        try await channel.request(.models)
        #expect(try await channel.reply() == .models(await setup.host.models()))
        #expect(await setup.engine.calls == 2)
        await channel.hangUp()
        await served.value
        #expect(await setup.events.events.contains(
            .transcriptionEnded(access: setup.grant.id, sections: 1, gaps: 0, error: .cancelled)))
    }

    @Test func stopsWhenTheProgramGoesAway() async throws {
        let held = try HeldTranscription()
        let (channel, served) = try await held.start()
        await channel.hangUp()
        await served.value
        held.release.open()

        #expect(try await channel.remainingReplies().isEmpty)
        #expect(await held.setup.engine.calls == 2)
        #expect(await eventually { (try? await transcribe(held.setup))?.first == .started })
    }

    /// Models finish the section they are working on. Until then the place is taken; otherwise a
    /// dictation would have to wait for this section and for one of the next transcription.
    @Test func thePlaceStaysTakenWhileTheModelIsBusyWithACancelledSection() async throws {
        let (reached, release) = (Gate(), Gate())
        let setup = try Setup(engine: FakeEngine { call, _ in
            if call == 1 {
                reached.open()
                await waitIgnoringCancellation(release)
            }
            return "text"
        })
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.wave(seconds: 1))
        #expect(try await channel.reply() == .started)
        await reached.wait()
        try await channel.request(.cancel)
        // The program does not have to wait.
        #expect(try await channel.reply() == .error(.cancelled))

        #expect(try await transcribe(setup) == [.error(.busy)])
        #expect(await setup.engine.calls == 1)
        release.open()
        #expect(await eventually { (try? await transcribe(setup))?.first == .started })
        await channel.hangUp()
        await served.value
    }

    /// The system searches this file for minutes, a few bytes at a time.
    @Test func cancellingEndsTheSearchThroughADamagedFile() async throws {
        let setup = try Setup()
        let header = Data("RIFF".utf8) + Data([0xff, 0xff, 0xff, 0x7f]) + Data("WAVE".utf8)
        let path = try setup.directory.file("damaged.wav", containing: header)
        // A file with a hole: large, but takes no space on disk.
        #expect(truncate(path, 2 << 30) == 0)
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: .openForReading(path: path))
        try await Task.sleep(for: .milliseconds(200))
        #expect(openDescriptorCount(forFileAt: path) == 1)
        try await channel.request(.cancel)
        #expect(try await channel.reply() == .error(.cancelled))

        #expect(await eventually { openDescriptorCount(forFileAt: path) == 0 })
        #expect(await eventually { (try? await transcribe(setup))?.first == .started })
        await channel.hangUp()
        await served.value
    }

    /// The first section is recognized, after that the model never answers in time.
    @Test func endsWhenTheModelIsStuck() async throws {
        let release = Gate()
        let setup = try Setup(
            engine: FakeEngine { call, _ in
                if call > 1 { await waitIgnoringCancellation(release) }
                return "part \(call)"
            },
            recognizer: Recognizer(sleep: { _ in try await Task.sleep(for: .milliseconds(500)) }))
        let (channel, served) = try await setup.signIn()
        // Four sections; the last one is not asked for.
        try await channel.request(
            .transcribe(language: nil), file: try setup.wave(seconds: 110, pauses: [30, 60, 90]))
        let replies = try await channel.repliesUntilEnd()

        #expect(texts(replies).map(\.text) == ["part 1", "***"])
        #expect(replies.last == .error(.recognitionFailed))
        #expect(await setup.engine.calls == 3)
        release.open()
        await channel.hangUp()
        await served.value
        #expect(await setup.events.events.contains(
            .transcriptionEnded(access: setup.grant.id, sections: 2, gaps: 1, error: .recognitionFailed)))
    }

    @Test func dropsPunctuationLeftOverFromACut() async throws {
        let setup = try Setup(engine: FakeEngine { call, _ in ", part \(call)" })
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.longWave())
        #expect(texts(try await channel.repliesUntilEnd()).map(\.text) == [", part 1", "part 2", "part 3"])
        await channel.hangUp()
        await served.value
    }

    // MARK: Removing the access

    @Test func sendsNoTextAfterTheAccessWasRemoved() async throws {
        let held = try HeldTranscription()
        let (channel, served) = try await held.start()
        await held.setup.access.remove(held.setup.grant.id)
        held.release.open()

        #expect(try await channel.remainingReplies() == [.error(.disconnected)])
        await served.value
        #expect(await held.setup.engine.calls == 2)
        let id = held.setup.grant.id
        #expect(await held.setup.events.events.suffix(3) == [
            .transcriptionEnded(access: id, sections: 1, gaps: 0, error: .disconnected),
            .refused(.disconnected), .disconnected(access: id),
        ])
    }

    @Test func disconnectingEndsARunningTranscriptionAtOnce() async throws {
        let held = try HeldTranscription()
        let (channel, served) = try await held.start()
        await held.setup.sessions.disconnect(access: held.setup.grant.id)
        #expect(await channel.isClosed)
        // Ends although the engine is still busy.
        await served.value
        held.release.open()

        #expect(try await channel.remainingReplies().isEmpty)
        #expect(await held.setup.engine.calls == 2)
        #expect(await held.setup.events.events.contains(
            .transcriptionEnded(access: held.setup.grant.id, sections: 1, gaps: 0, error: .disconnected)))
    }

    /// The hardest moment: the check directly before sending has already seen the access.
    @Test func disconnectingWinsAgainstACheckUnderWay() async throws {
        let held = try HeldTranscription()
        let (channel, served) = try await held.start()
        let (asked, answer) = (Gate(), Gate())
        await held.setup.access.holdNextAnswer(reached: asked, release: answer)
        held.release.open()
        await asked.wait()
        await held.setup.sessions.disconnect(access: held.setup.grant.id)
        answer.open()

        #expect(try await channel.remainingReplies().isEmpty)
        await served.value
    }

    @Test func stopsWhenOnlyTheRightWasTakenAway() async throws {
        let held = try HeldTranscription()
        let (channel, served) = try await held.start()
        var changed = held.setup.grant
        changed.rights.remove(.transcribe)
        await held.setup.access.replace(changed)
        held.release.open()

        #expect(try await channel.reply() == .error(.rightMissing))
        try await channel.request(.models)
        #expect(try await channel.reply() == .models(await held.setup.host.models()))
        await channel.hangUp()
        await served.value
    }

    /// The helper tool may keep the text until `done`. Nothing but silence follows the first
    /// section, so there is no further check on the way.
    @Test(arguments: [true, false])
    func isNotDoneWhenTheRightIsGoneAtTheEnd(removesAccess: Bool) async throws {
        let (reached, release) = (Gate(), Gate())
        let setup = try Setup(engine: FakeEngine { call, _ in
            if call == 1 { return "part 1" }
            if call == 2 {
                reached.open()
                await release.wait()
            }
            return "."
        })
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.longWave())
        await reached.wait()
        if removesAccess {
            await setup.access.remove(setup.grant.id)
        } else {
            var changed = setup.grant
            changed.rights.remove(.transcribe)
            await setup.access.replace(changed)
        }
        release.open()

        let replies = try await channel.repliesUntilEnd()
        #expect(texts(replies).count == 1)
        #expect(replies.last == .error(removesAccess ? .disconnected : .rightMissing))
        await channel.hangUp()
        await served.value
    }

    // MARK: Dictation and time

    @Test func letsADictationGoFirst() async throws {
        let held = try HeldTranscription()
        let setup = held.setup
        let (channel, served) = try await held.start()
        let waiting = Gate()
        await setup.host.startDictation(reached: waiting)
        held.release.open()

        // The section that was under way is finished, the next one waits.
        #expect(texts([try #require(try await channel.reply())]).map(\.index) == [1])
        await waiting.wait()
        #expect(await setup.engine.calls == 2)
        await setup.host.endDictation()
        #expect(texts(try await channel.repliesUntilEnd()).map(\.text) == ["part 3"])
        await channel.hangUp()
        await served.value
    }

    @Test func canBeCancelledWhileWaitingForADictation() async throws {
        let setup = try Setup()
        let waiting = Gate()
        await setup.host.startDictation(reached: waiting)
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.wave(seconds: 1))
        #expect(try await channel.reply() == .started)
        await waiting.wait()
        try await channel.request(.cancel)
        #expect(try await channel.reply() == .error(.cancelled))
        await setup.host.endDictation()
        #expect(await setup.engine.calls == 0)
        await channel.hangUp()
        await served.value
    }

    @Test func endsAtTheTimeLimitAndKeepsWhatWasSent() async throws {
        let over = Gate()
        let held = try HeldTranscription(sleep: manualSleep(over))
        let (channel, served) = try await held.start()
        over.open()
        #expect(try await channel.reply() == .error(.timeLimit))
        held.release.open()
        try await channel.request(.models)
        #expect(try await channel.reply() == .models(await held.setup.host.models()))
        #expect(await held.setup.engine.calls == 2)
        await channel.hangUp()
        await served.value
    }

    /// Requests that are answered while text goes out must not get in its way.
    @Test func answersOtherRequestsMeanwhile() async throws {
        let engine = FakeEngine()
        let setup = try Setup(engine: engine, host: FakeHost(engine, limit: 2))
        let (channel, served) = try await setup.signIn()
        try await channel.request(.transcribe(language: nil), file: try setup.longWave())
        for _ in 0..<40 { try await channel.request(.status) }
        let replies = try await channel.repliesUntilEnd()

        let sections = texts(replies)
        #expect(sections.map(\.index) == Array(0..<sections.count))
        #expect(replies.last == .done(AgentSummary(sections: sections.count, gaps: 0, audioSeconds: 80, engine: "test")))
        #expect(await !channel.sendsOverlapped)
        await channel.hangUp()
        await served.value
    }

    private func transcribe(
        _ setup: Setup, language: String? = nil, file: OwnedDescriptor? = nil
    ) async throws -> [AgentReply] {
        let (channel, served) = try await setup.signIn()
        let file = try file ?? setup.wave(seconds: 1, name: "default.wav")
        try await channel.request(.transcribe(language: language), file: file)
        let replies = try await channel.repliesUntilEnd()
        await channel.hangUp()
        await served.value
        return replies
    }
}

/// Like a model that finishes its work although nobody wants the result any more.
private func waitIgnoringCancellation(_ gate: Gate) async {
    await Task { await gate.wait() }.value
}

/// A transcription of three sections that stops inside the engine during the second one, after
/// the text of the first one has arrived.
private struct HeldTranscription {
    let setup: Setup
    let release = Gate()
    private let reached = Gate()

    init(sleep: @escaping Sleeper = realSleep) throws {
        let (reached, release) = (reached, release)
        setup = try Setup(
            engine: FakeEngine { call, _ in
                if call == 2 {
                    reached.open()
                    await release.wait()
                }
                return "part \(call)"
            }, sleep: sleep)
    }

    func start() async throws -> (channel: MemoryChannel, served: ServedConnection) {
        let connection = try await setup.signIn()
        try await connection.channel.request(.transcribe(language: nil), file: try setup.longWave())
        #expect(try await connection.channel.reply() == .started)
        #expect(texts([try #require(try await connection.channel.reply())]).map(\.text) == ["part 1"])
        await reached.wait()
        return connection
    }
}

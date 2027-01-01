import Testing
@testable import LocDictCore

/// Whole dictations from trigger to text, with doubles in place of microphone, engines and desktop.
@Suite struct DictationCoordinatorTests {
    struct Setup {
        let capture: FakeCapture
        let directory: FakeDirectory
        let settings: FakeSettings
        let delivery: FakeDelivery
        let feedback: FakeFeedback
        let coordinator: DictationCoordinator
    }

    func setup(
        engine: (any SpeechEngine)? = ScriptedEngine(id: "main", state: .ready, script: [.text("hello world")]),
        spare: ScriptedEngine? = nil,
        clip: AudioClip = .tone(seconds: 3),
        start: FakeCapture.Start = .works,
        settings: DictationSettings = DictationSettings(),
        vocabulary: String = "",
        outcome: DeliveryOutcome = .inserted,
        replaces: EngineChoice.Replaced? = nil,
        trace: (any TextTrace)? = nil,
        preview: (any LivePreviewDisplay)? = nil,
        pace: Pace? = nil,
        sleep: @escaping Sleeper = noLimits
    ) async -> Setup {
        let capture = FakeCapture(clip: clip, start: start)
        let selected = engine.map { EngineCandidate(engine: $0, profile: EngineProfile(id: $0.id, tailRecording: 0.3)) }
        let directory = FakeDirectory(selected: selected, spare: spare.map { .scripted($0) }, replaces: replaces)
        let source = FakeSettings(settings)
        let delivery = FakeDelivery(outcome: outcome)
        let feedback = FakeFeedback()
        let coordinator = DictationCoordinator(
            capture: capture, engines: directory, settings: source,
            vocabulary: FakeVocabulary(contents: vocabulary),
            processor: StandardTextProcessor(vocabulary: FakeVocabulary(contents: vocabulary)),
            delivery: delivery, feedback: feedback, trace: trace, preview: preview,
            recognizer: Recognizer(sleep: sleep), sleep: pace?.sleeper ?? sleep)
        await coordinator.refresh()
        return Setup(capture: capture, directory: directory, settings: source, delivery: delivery, feedback: feedback, coordinator: coordinator)
    }

    /// Press, wait until the recording runs, release, wait for the end of the run.
    func dictate(_ s: Setup) async {
        let done = await s.feedback.summaries.count
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(done + 1)) })
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == done + 1 })
    }

    @Test func aWholeDictationFromKeyToText() async {
        let s = await setup()
        await dictate(s)

        #expect(await s.delivery.delivered == ["Hello world."])
        #expect(await s.capture.calls == ["start", "stop 0.3"])
        // Delivery and feedback have their own queues: wait for the last call on each.
        #expect(await eventually { await s.delivery.calls == ["target #1", "field #1", "deliver #1", "forget #1"] })
        #expect(await eventually { await s.feedback.phases == [.opening, .recording, .finishing, .recognizing, .processing, .inserting, .idle] })
        #expect(await s.feedback.notices.isEmpty)
        #expect(await s.feedback.summaries == [
            RunSummary(run: RunID(1), ending: .inserted, audioDuration: 3, engine: EngineID(rawValue: "main")),
        ])
        #expect(await s.coordinator.state == .idle)

        // Both acceptance figures are measured: start of the recording and wait for the text.
        let timing = await s.feedback.timings.first
        #expect((timing?.triggerToRecording ?? -1) >= 0)
        #expect((timing?.releaseToText ?? -1) >= 0)
        // And how loud the recording was: a tone has no quiet half second.
        let tone = AudioClip.tone(seconds: 3)
        #expect(timing?.peakLevel == tone.peak && tone.peak > 0)
        #expect(timing?.floorLevel == tone.quietestPeak())
    }

    @Test func aRunWithoutTextHasNoWaitForText() async {
        let s = await setup(start: .fails(.noMicrophone))
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.feedback.timings == [RunTiming()])
    }

    @Test func theAudioIsDroppedWhenTheRunEnds() async {
        let engine = HeldEngine()
        let s = await setup(engine: engine)
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })
        await s.coordinator.triggerUp()
        #expect(await eventually { await engine.started })
        #expect(await s.coordinator.heldRunCount == 1)
        await engine.finish()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.coordinator.heldRunCount == 0)
    }

    @Test func wordListAndCorrectionAreApplied() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("der zebra fink singt")])
        let s = await setup(engine: engine, vocabulary: "zebra fink => Zebrafink")
        await dictate(s)
        #expect(await s.delivery.delivered == ["Der Zebrafink singt."])
        // The written forms reach the engine as hints.
        #expect(await engine.requests.first?.options.vocabulary == ["Zebrafink"])
    }

    @Test func switchedOffProcessingLeavesTheTextAsRecognized() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("der zebra fink singt")])
        let s = await setup(
            engine: engine, settings: DictationSettings(useVocabulary: false, correction: .off),
            vocabulary: "zebra fink => Zebrafink")
        await dictate(s)
        #expect(await s.delivery.delivered == ["der zebra fink singt"])
        #expect(await engine.requests.first?.options.vocabulary == [])
    }

    // MARK: - Text after every step

    @Test func theTraceReceivesTheTextAfterEveryStepInOrder() async {
        let engine = ScriptedEngine(
            id: "main", state: .ready, script: [.text("der zebra fink singt"), .text("noch ein zebra fink")])
        let trace = FakeTrace()
        let s = await setup(engine: engine, vocabulary: "zebra fink => Zebrafink", trace: trace)
        await dictate(s)
        await dictate(s)
        #expect(await eventually { await trace.steps.count == 6 })
        #expect(await trace.steps == [
            .init(run: RunID(1), step: .recognized, text: "der zebra fink singt"),
            .init(run: RunID(1), step: .vocabulary, text: "der Zebrafink singt"),
            .init(run: RunID(1), step: .corrected, text: "Der Zebrafink singt."),
            .init(run: RunID(2), step: .recognized, text: "noch ein zebra fink"),
            .init(run: RunID(2), step: .vocabulary, text: "noch ein Zebrafink"),
            .init(run: RunID(2), step: .corrected, text: "Noch ein Zebrafink."),
        ])
        // The trace only watches: the delivered text is that of the last step.
        #expect(await s.delivery.delivered == ["Der Zebrafink singt.", "Noch ein Zebrafink."])
    }

    @Test func stepsThatAreSwitchedOffAreNotTraced() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("hello world"), .text("hello again")])
        let trace = FakeTrace()
        let s = await setup(
            engine: engine, settings: DictationSettings(useVocabulary: false, correction: .off), trace: trace)
        await dictate(s)
        // A second dictation: once its text has arrived, nothing of the first can still follow.
        await dictate(s)
        #expect(await eventually { await trace.steps.contains { $0.run == RunID(2) } })
        #expect(await trace.steps.filter { $0.run == RunID(1) } == [
            .init(run: RunID(1), step: .recognized, text: "hello world"),
        ])
    }

    @Test func aTraceThatHangsDoesNotHoldUpTheText() async {
        let trace = FakeTrace(hangs: true)
        let s = await setup(trace: trace)
        await dictate(s)
        #expect(await s.delivery.delivered == ["Hello world."])
        #expect(await trace.steps.isEmpty)
        await trace.answer()
        #expect(await eventually { await trace.steps.map(\.step) == [.recognized, .vocabulary, .corrected] })
    }

    @Test func withoutATraceTheProcessorIsNotAskedForSteps() async {
        for trace in [nil, FakeTrace()] {
            let processor = ProbingProcessor()
            let delivery = FakeDelivery()
            let coordinator = DictationCoordinator(
                capture: FakeCapture(),
                engines: FakeDirectory(selected: .scripted(ScriptedEngine(id: "main", state: .ready, script: [.text("hello")]))),
                settings: FakeSettings(), vocabulary: FakeVocabulary(), processor: processor,
                delivery: delivery, feedback: FakeFeedback(), trace: trace)
            await coordinator.refresh()
            await coordinator.triggerDown()
            #expect(await eventually { await coordinator.state == .recording(RunID(1)) })
            await coordinator.triggerUp()
            #expect(await eventually { await delivery.delivered == ["hello"] })
            #expect(await processor.askedForSteps == [trace != nil])
        }
    }

    @Test func withoutAnEngineTheMicrophoneStaysClosed() async {
        let s = await setup(engine: nil)
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.feedback.notices == [.noEngineInstalled] })
        #expect(await s.capture.calls.isEmpty)
        #expect(await s.coordinator.state == .idle)
    }

    @Test func aSubstituteEngineIsUsedAndNamed() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.fail(.recognitionFailed(reason: "x"))])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("saved text")])
        let s = await setup(engine: main, spare: spare)
        await dictate(s)
        #expect(await s.delivery.delivered == ["Saved text."])
        #expect(await s.feedback.notices == [
            .usedOtherEngine(used: spare.id, insteadOf: main.id, reason: .recognitionFailed),
        ])
        #expect(await s.feedback.summaries.first?.engine == spare.id)
        #expect(await s.feedback.summaries.first?.usedFallback == true)
    }

    @Test func failedRecognitionIsReportedAndNothingIsDelivered() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.fail(.recognitionFailed(reason: "x"))])
        let s = await setup(engine: main)
        await dictate(s)
        #expect(await s.delivery.delivered.isEmpty)
        #expect(await s.feedback.notices == [.dictationFailed(.recognitionFailed)])
        #expect(await s.feedback.summaries.first?.ending == .failed(.recognitionFailed))
    }

    @Test func textThatCannotBeInsertedIsReportedAsWaitingOnTheClipboard() async {
        let s = await setup(outcome: .onClipboard(.permissionMissing))
        await dictate(s)
        #expect(await s.delivery.delivered == ["Hello world."])
        #expect(await s.feedback.notices == [.textOnClipboard(.permissionMissing)])
        #expect(await s.feedback.summaries.first?.ending == .onClipboard(.permissionMissing))
    }

    @Test func aTextWithAGapOnTheClipboardIsCompleteAndAnnouncedLast() async {
        // Three sections; nobody recognizes the second one.
        let main = ScriptedEngine(id: "main", state: .ready, script: [
            .text("The first part."), .fail(.recognitionFailed(reason: "x")), .text("The last part."),
        ])
        let s = await setup(engine: main, clip: .tone(seconds: 80), outcome: .onClipboard(.targetGone))
        await dictate(s)
        #expect(await s.delivery.delivered == ["The first part. *** The last part."])
        #expect(await s.feedback.notices == [.incomplete, .textOnClipboard(.targetGone)])
        #expect(await s.feedback.summaries.first?.ending == .onClipboard(.targetGone))
        #expect(await s.feedback.summaries.first?.hasGaps == true)
    }

    @Test func aMissingMicrophoneIsReported() async {
        let s = await setup(start: .fails(.notPermitted))
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.feedback.notices == [.microphoneUnavailable(.notPermitted)])
        #expect(await s.delivery.delivered.isEmpty)
    }

    @Test func aSilentAudioSystemIsGivenUpAndAMicrophoneThatOpensLateIsClosed() async {
        let s = await setup(start: .silent, sleep: shortLimits)
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.feedback.notices == [.microphoneUnavailable(.noAnswer)])
        #expect(await s.coordinator.state == .idle)

        await s.capture.answer()
        #expect(await eventually { await s.capture.calls == ["start", "abort"] })
        #expect(await s.coordinator.state == .idle)
    }

    @Test func aMicrophoneThatOpensLateDoesNotCloseTheMicrophoneOfTheNextDictation() async {
        let s = await setup(start: .silent)
        // Run 1 is given up while its microphone is still opening.
        await s.coordinator.triggerDown()
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        // Run 2 starts and queues behind it.
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .opening(RunID(2)) })
        // Now the first microphone opens after all, then the second one.
        await s.capture.answer()
        #expect(await eventually { await s.capture.calls == ["start", "abort", "start"] })
        await s.capture.answer()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(2)) })
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == 2 })
        // The microphone of run 2 was stopped normally, never aborted.
        #expect(await s.capture.calls == ["start", "abort", "start", "stop 0.3"])
        #expect(await s.delivery.delivered == ["Hello world."])
    }

    @Test func releasingTheKeyAtOnceRecordsNothing() async {
        let s = await setup(start: .silent)
        await s.coordinator.triggerDown()
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.notices == [.stoppedBeforeRecording] })
        await s.capture.answer()
        #expect(await eventually { await s.capture.calls.contains("abort") })
        #expect(await s.delivery.delivered.isEmpty)
    }

    @Test func aTooShortRecordingGivesNoTextWithoutAskingTheEngine() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("never")])
        let s = await setup(engine: engine, clip: .tone(seconds: 0.1))
        await dictate(s)
        #expect(await s.feedback.notices == [.noTextRecognized])
        #expect(await engine.requests.isEmpty)
    }

    @Test func aLostMicrophoneStillDeliversWhatWasRecorded() async {
        let s = await setup()
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })
        await s.capture.loseDevice()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.delivery.delivered == ["Hello world."])
        #expect(await s.feedback.notices == [.recordingEndedEarly(.deviceLost)])
        #expect(await s.capture.calls == ["start", "stop 0.0"])
    }

    /// The emergency brake of the recording: what was spoken until then is not thrown away.
    @Test func aRecordingThatReachesItsLimitStillDeliversItsText() async {
        let s = await setup()
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })
        await s.capture.reachLimit()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.delivery.delivered == ["Hello world."])
        #expect(await s.feedback.notices == [.recordingEndedEarly(.limitReached)])
        // The key is still held or forgotten: letting go afterwards starts and ends nothing.
        await s.coordinator.triggerUp()
        #expect(await s.coordinator.state == .idle)
        #expect(await s.delivery.delivered == ["Hello world."])
    }

    @Test func aLateReportOfAnEarlierRecordingDoesNotEndTheCurrentOne() async {
        let script = [ScriptedEngine.Step.text("first note"), .text("second note")]
        let s = await setup(engine: ScriptedEngine(id: "main", state: .ready, script: script))
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })
        let reportOfRunOne = await s.capture.endReporter
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == 1 })

        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(2)) })
        reportOfRunOne?(.deviceLost)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await s.coordinator.state == .recording(RunID(2)))
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == 2 })
        #expect(await s.feedback.notices.isEmpty)
        #expect(await s.capture.calls == ["start", "stop 0.3", "start", "stop 0.3"])
    }

    @Test func aSecondDictationWhileBusyIsRefusedAndTheFirstOneFinishes() async {
        let engine = HeldEngine()
        let s = await setup(engine: engine)
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })
        await s.coordinator.triggerUp()
        #expect(await eventually { await engine.started })

        await s.coordinator.triggerDown()
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.notices == [.busy] })
        #expect(await s.capture.calls == ["start", "stop 0.3"])

        await engine.finish()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.delivery.delivered == ["Held text."])
    }

    @Test func toggleModeStartsAndStopsWithPresses() async {
        let s = await setup(settings: DictationSettings(mode: .toggle))
        await s.coordinator.triggerDown()
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })
        await s.coordinator.triggerDown()
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.delivery.delivered == ["Hello world."])
    }

    @Test func changedSettingsApplyOnlyAfterTheRunningDictation() async {
        let engine = HeldEngine()
        let s = await setup(engine: engine)
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })

        await s.settings.set(DictationSettings(mode: .toggle, correction: .off))
        await s.coordinator.refresh()
        #expect(await s.coordinator.configuration.mode == .hold)
        // Still hold mode for this run: releasing the key ends the recording.
        await s.coordinator.triggerUp()
        #expect(await eventually { await engine.started })
        await engine.finish()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.delivery.delivered == ["Held text."])
        #expect(await s.delivery.settings.first?.correction == .corrected)

        // The waiting change is applied by itself once the run is over.
        #expect(await eventually { await s.coordinator.configuration.mode == .toggle })
        await s.coordinator.triggerDown()
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(2)) })
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.feedback.summaries.count == 2 })
        #expect(await s.delivery.delivered.last == "held text")
    }

    @Test func anotherModelSelectedDuringADictationIsUsedOnlyForTheNextOne() async {
        let old = HeldEngine()
        let new = ScriptedEngine(id: "new", state: .ready, script: [.text("text of the new model")])
        let s = await setup(engine: old)
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })

        await s.directory.select(.scripted(new))
        await s.coordinator.refresh()
        #expect(await s.coordinator.configuration.engine?.id == old.id)
        await s.coordinator.triggerUp()
        #expect(await eventually { await old.started })
        // Selected once more while the old model is recognizing: still no change for this run.
        await s.coordinator.refresh()
        await old.finish()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await s.delivery.delivered == ["Held text."])
        #expect(await new.requests.isEmpty)

        // The waiting change is applied by itself once the run is over.
        #expect(await eventually { await s.coordinator.configuration.engine?.id == new.id })
        await dictate(s)
        #expect(await s.delivery.delivered == ["Held text.", "Text of the new model."])
        #expect(await s.feedback.summaries.map(\.engine) == [old.id, new.id])
        // Each recording ended the way its own model wants it.
        #expect(await s.capture.calls == ["start", "stop 0.3", "start", "stop 0.0"])
        #expect(await s.feedback.notices.isEmpty)
    }

    @Test func anInstalledEngineIsLoadedWhileTheUserSpeaks() async {
        let engine = ScriptedEngine(id: "main", state: .installed, script: [.text("hello")])
        let s = await setup(engine: engine)
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(1)) })
        // Loaded before the key is released.
        #expect(await eventually { await engine.loadCount == 1 })
        #expect(await engine.requests.isEmpty)
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await engine.loadCount == 1)
    }

    @Test func theLanguageTheEngineHeardGoesToTheDelivery() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("hello")], hears: .english)
        let s = await setup(engine: engine)
        await dictate(s)
        #expect(await s.delivery.languages == [.english])
    }

    @Test func withoutAHeardLanguageTheFixedOneCounts() async {
        let s = await setup(settings: DictationSettings(language: .fixed(.german)))
        await dictate(s)
        #expect(await s.delivery.languages == [.german])
    }

    @Test func anEngineThatStandsInFromTheStartIsAnnounced() async {
        let apple = ScriptedEngine(id: "apple", state: .ready, script: [.text("hello")])
        let s = await setup(engine: apple, replaces: .init(engine: EngineID(rawValue: "chosen"), reason: .engineNotInstalled))
        await dictate(s)
        #expect(await s.feedback.notices == [
            .usedOtherEngine(used: apple.id, insteadOf: EngineID(rawValue: "chosen"), reason: .engineNotInstalled),
        ])
        #expect(await s.feedback.summaries.first?.usedFallback == true)
        #expect(await s.delivery.delivered == ["Hello."])
    }

    @Test func theDisplayReturnsToRecognizingAfterLoading() async {
        // Loading fails while the user speaks, so recognition has to load again and reports it.
        let engine = ScriptedEngine(id: "main", state: .installed, loading: .fails)
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("hello")])
        let s = await setup(engine: engine, spare: spare)
        await dictate(s)
        let phases = await s.feedback.phases
        let loading = phases.firstIndex(of: .loadingEngine(engine.id))
        #expect(loading != nil)
        if let loading { #expect(phases[loading + 1] == .recognizing) }
    }

    /// The first question is answered late, with what the settings said back then.
    actor SlowFirstAnswer: DictationSettingsSource {
        private var gate: CheckedContinuation<Void, Never>?
        private(set) var asked = 0

        func dictationSettings() async -> DictationSettings {
            asked += 1
            guard asked == 1 else { return DictationSettings(mode: .hold) }
            await withCheckedContinuation { gate = $0 }
            return DictationSettings(mode: .toggle)
        }

        func open() {
            gate?.resume()
            gate = nil
        }
    }

    @Test func anOlderRefreshDoesNotOverwriteANewerOne() async {
        let settings = SlowFirstAnswer()
        let engine = ScriptedEngine(id: "main", state: .ready)
        let coordinator = DictationCoordinator(
            capture: FakeCapture(), engines: FakeDirectory(selected: .scripted(engine)), settings: settings,
            vocabulary: FakeVocabulary(contents: ""),
            processor: StandardTextProcessor(vocabulary: FakeVocabulary(contents: "")),
            delivery: FakeDelivery(), feedback: FakeFeedback())
        let older = Task { await coordinator.refresh() }
        #expect(await eventually { await settings.asked == 1 })
        await coordinator.refresh()
        #expect(await coordinator.configuration.mode == .hold)
        // Now the older answer arrives.
        await settings.open()
        await older.value
        #expect(await coordinator.configuration.mode == .hold)
        #expect(await coordinator.configuration.engine != nil)
    }

    @Test func theMessageNamesTheSelectedEngineWhoeverSteppedIn() async {
        // "chosen" is not installed, "standin" takes its place and fails, "third" delivers.
        let standin = ScriptedEngine(id: "standin", state: .ready, script: [.fail(.recognitionFailed(reason: "x"))])
        let third = ScriptedEngine(id: "third", state: .ready, script: [.text("hello")])
        let chosen = EngineID(rawValue: "chosen")
        let s = await setup(engine: standin, spare: third, replaces: .init(engine: chosen, reason: .engineNotInstalled))
        await dictate(s)
        #expect(await s.feedback.notices == [.usedOtherEngine(used: third.id, insteadOf: chosen, reason: .engineNotInstalled)])
        #expect(await s.delivery.delivered == ["Hello."])
    }

    @Test func manyDictationsInARowLeaveNothingBehind() async {
        let script = (1...50).map { ScriptedEngine.Step.text("note number \($0)") }
        let s = await setup(engine: ScriptedEngine(id: "main", state: .ready, script: script))
        for _ in 1...50 { await dictate(s) }
        #expect(await s.delivery.delivered.count == 50)
        #expect(await s.delivery.delivered.last == "Note number 50.")
        #expect(await s.feedback.summaries.allSatisfy { $0.ending == .inserted })
        #expect(await s.coordinator.heldRunCount == 0)
        #expect(await s.coordinator.state == .idle)
    }

    // MARK: - Preview

    static let withPreview = DictationSettings(preview: true)

    /// Lets one pass run on the first `seconds` of the clip and waits until it is over.
    func renew(_ s: Setup, _ pace: Pace, hearing seconds: Double) async {
        #expect(await eventually { await pace.waits > 0 })
        let waits = await pace.waits
        await s.capture.hear(seconds)
        await pace.tick()
        #expect(await eventually { await pace.waits == waits + 1 })
    }

    func startRecording(_ s: Setup, run: Int = 1) async {
        await s.coordinator.triggerDown()
        #expect(await eventually { await s.coordinator.state == .recording(RunID(run)) })
    }

    func finish(_ s: Setup, run: Int = 1) async {
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == run })
    }

    @Test(arguments: [false, true])
    func withoutPreviewNothingIsTakenFromTheRunningRecording(switchedOn: Bool) async {
        // Once switched off, once switched on in an app that has no display for it.
        let pace = Pace()
        let display = FakePreview()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("hello world")])
        let s = await setup(
            engine: engine, settings: DictationSettings(preview: switchedOn),
            preview: switchedOn ? nil : display, pace: pace)
        await pace.tick()
        await dictate(s)
        #expect(await s.delivery.delivered == ["Hello world."])
        #expect(await pace.waits == 0)
        #expect(await s.capture.snapshots == 0)
        #expect(await engine.requests.map(\.duration) == [3])
        #expect(await display.shown.isEmpty)
        #expect(await s.feedback.timings.map(\.previewPasses) == [nil])
    }

    @Test func theTextIsShownWhileSpeakingAndTheWholeRecordingIsInserted() async {
        let pace = Pace()
        let display = FakePreview()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [
            .text("der zebra"), .text("der zebra fink singt. er"), .text("der zebra fink singt. er ist laut"),
        ])
        let s = await setup(
            engine: engine, settings: Self.withPreview, vocabulary: "zebra fink => Zebrafink",
            preview: display, pace: pace)
        await startRecording(s)
        #expect(await s.capture.snapshots == 0)
        await renew(s, pace, hearing: 1)
        await renew(s, pace, hearing: 2)
        await finish(s)
        // Released between two passes: the next one is called off, it does not wait for its turn.
        #expect(await eventually { await !pace.isWaiting })

        // Word list and rules apply as they do to the finished text.
        let texts: [LivePreviewText?] = [
            LivePreviewText(finished: "", running: "Der zebra."),
            LivePreviewText(finished: "Der Zebrafink singt. ", running: "er."),
            nil,
        ]
        #expect(await eventually { await display.shown == texts })
        #expect(await engine.requests.map(\.duration) == [1, 2, 3])
        #expect(await engine.requests.allSatisfy { $0.options.vocabulary == ["Zebrafink"] })
        #expect(await s.delivery.delivered == ["Der Zebrafink singt. er ist laut."])
        #expect(await s.feedback.timings.map(\.previewPasses) == [2])
        #expect(await s.feedback.notices.isEmpty)
    }

    @Test func inAPauseTheWholeTextIsFinishedAndTheEngineRests() async {
        let pace = Pace()
        let display = FakePreview()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [
            .text("one. two"), .text("one. two three"), .text("one. two three"),
        ])
        let clip = AudioClip(samples: AudioClip.tone(seconds: 2).samples + AudioClip.silence(seconds: 8).samples)
        let s = await setup(engine: engine, clip: clip, settings: Self.withPreview, preview: display, pace: pace)
        await startRecording(s)
        for second in 2...8 { await renew(s, pace, hearing: Double(second)) }
        #expect(await engine.requests.count == 2)
        await finish(s)
        #expect(await eventually {
            await display.shown == [
                LivePreviewText(finished: "One. ", running: "two."), LivePreviewText(finished: "One. two three."), nil,
            ]
        })
        #expect(await s.feedback.timings.map(\.previewPasses) == [2])
    }

    @Test func aPassThatFailsLeavesTheTextStandingAndIsReportedToNobody() async {
        let pace = Pace()
        let display = FakePreview()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [
            .text("hello"), .fail(.recognitionFailed(reason: "x")), .text("hello world"),
        ])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("never")])
        let s = await setup(engine: engine, spare: spare, settings: Self.withPreview, preview: display, pace: pace)
        await startRecording(s)
        await renew(s, pace, hearing: 1)
        await renew(s, pace, hearing: 2)
        await finish(s)
        #expect(await eventually { await display.shown == [LivePreviewText(finished: "", running: "Hello."), nil] })
        #expect(await spare.requests.isEmpty)
        #expect(await s.feedback.notices.isEmpty)
        #expect(await s.feedback.timings.map(\.previewPasses) == [2])
        #expect(await s.delivery.delivered == ["Hello world."])
    }

    @Test func afterReleaseNoRecognitionBeginsForThePreviewAndNothingIsShown() async {
        let pace = Pace()
        let display = FakePreview()
        let engine = HeldEngine()
        let s = await setup(engine: engine, settings: Self.withPreview, preview: display, pace: pace)
        await startRecording(s)
        await s.capture.hear(2)
        await pace.tick()
        #expect(await eventually { await engine.durations == [2] })
        // Released in the middle of a pass. More passes would be due.
        for _ in 1...5 { await pace.tick() }
        await s.coordinator.triggerUp()
        #expect(await eventually { await engine.durations == [2, 3] })
        let snapshots = await s.capture.snapshots
        await engine.finish()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        #expect(await eventually { await display.shown == [nil] })
        // A second dictation in which no pass is due: whatever the first one left behind would
        // show as a further recognition, a further snapshot or a text on display.
        await pace.reset()
        await startRecording(s, run: 2)
        await finish(s, run: 2)
        #expect(await engine.durations == [2, 3, 3])
        #expect(snapshots == 2)
        #expect(await s.capture.snapshots == 2)
        #expect(await eventually { await display.shown == [nil, nil] })
        #expect(await s.delivery.delivered == ["Held text.", "Held text."])
        #expect(await s.feedback.timings.map(\.previewPasses) == [0, 0])
    }

    /// The first pass comes a second after the recording began. After that the engine rests at
    /// least as long as it worked, and passes come once a second when it is fast.
    @Test func thePreviewKeepsItsPace() async {
        let pace = Pace()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("one"), .text("one two"), .text("end")])
        let s = await setup(engine: engine, settings: Self.withPreview, preview: FakePreview(), pace: pace)
        await startRecording(s)
        await renew(s, pace, hearing: 1)
        await renew(s, pace, hearing: 2)
        let requested = await pace.requested
        #expect(requested.first == LivePreview.interval)
        #expect(requested.count == 3)
        #expect(requested.allSatisfy { $0 >= LivePreview.interval / 2 && $0 <= LivePreview.interval })
        await finish(s)
    }

    /// A pass that takes longer than the interval is followed by a rest of the same length.
    @Test func afterASlowPassTheEngineRestsAsLongAsItWorked() async {
        let pace = Pace()
        let engine = SlowEngine(seconds: 1.2)
        let s = await setup(engine: engine, settings: Self.withPreview, preview: FakePreview(), pace: pace)
        await startRecording(s)
        await renew(s, pace, hearing: 1)
        let requested = await pace.requested
        #expect(requested.count == 2)
        #expect((requested.last ?? 0) >= 1.2)
        await finish(s)
    }

    @Test func aSlowDisplayStillGetsEverythingInOrder() async {
        let pace = Pace()
        let display = FakePreview(hangs: true)
        let engine = ScriptedEngine(id: "main", state: .ready, script: [
            .text("first"), .text("first note"), .text("second"), .text("second note"),
        ])
        let s = await setup(engine: engine, settings: Self.withPreview, preview: display, pace: pace)
        // The display hangs with the first text until the second dictation is over.
        await startRecording(s)
        await renew(s, pace, hearing: 1)
        await finish(s)
        await startRecording(s, run: 2)
        // The wait of the first dictation has ended with it; this is the first of the second.
        #expect(await eventually { await pace.waits == 3 })
        await renew(s, pace, hearing: 1)
        await finish(s, run: 2)
        #expect(await s.delivery.delivered == ["First note.", "Second note."])
        #expect(await display.shown.isEmpty)

        await display.answer()
        #expect(await eventually {
            await display.shown == [
                LivePreviewText(finished: "", running: "First."), nil,
                LivePreviewText(finished: "", running: "Second."), nil,
            ]
        })
        #expect(await s.feedback.timings.map(\.previewPasses) == [1, 1])
    }

    @Test func releasedBeforeTheMicrophoneOpensThereIsNoPreview() async {
        let pace = Pace()
        let display = FakePreview()
        let s = await setup(start: .silent, settings: Self.withPreview, preview: display, pace: pace)
        await pace.tick()
        await s.coordinator.triggerDown()
        await s.coordinator.triggerUp()
        #expect(await eventually { await s.feedback.summaries.count == 1 })
        await s.capture.answer()
        #expect(await eventually { await s.capture.calls == ["start", "abort"] })
        #expect(await eventually { await display.shown == [nil] })
        #expect(await pace.waits == 0)
        #expect(await s.capture.snapshots == 0)
        #expect(await s.feedback.timings.map(\.previewPasses) == [0])
    }

    @Test func aModelThatIsNotReadyIsNotLoadedForThePreview() async {
        let pace = Pace()
        let display = FakePreview()
        // Stays out of memory: loading ahead fails, and loading for the finished text too.
        let engine = ScriptedEngine(id: "main", state: .installed, loading: .fails)
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("hello world")])
        let s = await setup(engine: engine, spare: spare, settings: Self.withPreview, preview: display, pace: pace)
        await startRecording(s)
        #expect(await eventually { await engine.loadCount == 1 })
        await renew(s, pace, hearing: 1)
        await renew(s, pace, hearing: 2)
        #expect(await engine.loadCount == 1)
        #expect(await s.capture.snapshots == 0)
        #expect(await s.feedback.notices.isEmpty)
        await finish(s)
        #expect(await eventually { await display.shown == [nil] })
        #expect(await s.feedback.timings.map(\.previewPasses) == [0])
        #expect(await s.delivery.delivered == ["Hello world."])
    }

    @Test func thePreviewKeepsTheSettingsItsDictationBeganWith() async {
        let pace = Pace()
        let display = FakePreview()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("hello"), .text("hello world")])
        let s = await setup(engine: engine, settings: Self.withPreview, preview: display, pace: pace)
        await startRecording(s)
        await s.settings.set(DictationSettings(correction: .off, preview: false))
        await s.coordinator.refresh()
        await renew(s, pace, hearing: 1)
        await finish(s)
        #expect(await eventually { await display.shown == [LivePreviewText(finished: "", running: "Hello."), nil] })
        #expect(await s.feedback.timings.map(\.previewPasses) == [1])
    }
}

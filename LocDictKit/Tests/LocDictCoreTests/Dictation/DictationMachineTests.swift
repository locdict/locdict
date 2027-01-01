import Testing
@testable import LocDictCore

/// One test for every transition of the workflow table in the product specification.
@Suite struct DictationMachineTests {
    typealias Effect = DictationMachine.Effect
    typealias Event = DictationMachine.Event

    static let profile = EngineProfile(id: EngineID(rawValue: "main"), tailRecording: 0.3, minimumDuration: 0.3)
    static let other = EngineID(rawValue: "other")
    let run = RunID(1)

    func machine(mode: TriggerMode = .hold, engine: EngineProfile? = profile) -> DictationMachine {
        DictationMachine(configuration: .init(mode: mode, engine: engine))
    }

    /// Feeds the events and returns the effects of the last one.
    @discardableResult
    func feed(_ machine: inout DictationMachine, _ events: Event...) -> [Effect] {
        var effects: [Effect] = []
        for event in events { effects = machine.handle(event) }
        return effects
    }

    func recognized(_ text: String = "Hello there.", fallback: RecognizedText.Fallback? = nil, gaps: Bool = false) -> RecognitionOutcome {
        .text(RecognizedText(text: text, engine: Self.profile.id, fallback: fallback, hasGaps: gaps))
    }

    // MARK: idle

    @Test func triggerOpensTheMicrophoneAndRemembersTheTarget() {
        var machine = machine()
        let effects = feed(&machine, .triggerDown)
        #expect(machine.state == .opening(run))
        #expect(effects == [
            .openMicrophone(run),
            .startTimer(.microphoneOpening(run), seconds: 5),
            .rememberTarget(run),
            .warmUpEngine(run),
            .phase(.opening),
        ])
    }

    @Test func withoutAnEngineNothingIsRecorded() {
        var machine = machine(engine: nil)
        let effects = feed(&machine, .triggerDown)
        #expect(machine.state == .idle)
        #expect(effects == [.notify(.noEngineInstalled)])
    }

    @Test func releasingTheKeyWhileIdleDoesNothing() {
        var machine = machine()
        #expect(feed(&machine, .triggerUp).isEmpty)
        #expect(machine.state == .idle)
    }

    // MARK: opening

    @Test func runningMicrophoneStartsTheRecording() {
        var machine = machine()
        let effects = feed(&machine, .triggerDown, .microphoneOpened(run))
        #expect(machine.state == .recording(run))
        #expect(effects == [.cancelTimer(.microphoneOpening(run)), .phase(.recording)])
    }

    @Test func missingMicrophoneEndsTheRunWithANotice() {
        var machine = machine()
        let effects = feed(&machine, .triggerDown, .microphoneFailed(run, .noMicrophone))
        #expect(machine.state == .idle)
        #expect(effects == [
            .cancelTimer(.microphoneOpening(run)),
            .notify(.microphoneUnavailable(.noMicrophone)),
            .finished(RunSummary(run: run, ending: .microphoneUnavailable(.noMicrophone))),
            .phase(.idle),
        ])
    }

    @Test func silentAudioSystemIsGivenUpAfterTheLimit() {
        var machine = machine()
        let effects = feed(&machine, .triggerDown, .timerFired(.microphoneOpening(run)))
        #expect(machine.state == .idle)
        #expect(effects == [
            .abortMicrophone(run),
            .notify(.microphoneUnavailable(.noAnswer)),
            .finished(RunSummary(run: run, ending: .microphoneUnavailable(.noAnswer))),
            .phase(.idle),
        ])
    }

    @Test func releasingBeforeTheMicrophoneRunsGivesUpTheRun() {
        var machine = machine(mode: .hold)
        let effects = feed(&machine, .triggerDown, .triggerUp)
        #expect(machine.state == .idle)
        #expect(effects == [
            .cancelTimer(.microphoneOpening(run)),
            .abortMicrophone(run),
            .notify(.stoppedBeforeRecording),
            .finished(RunSummary(run: run, ending: .stoppedBeforeRecording)),
            .phase(.idle),
        ])
    }

    @Test func secondPressBeforeTheMicrophoneRunsGivesUpTheRunInToggleMode() {
        var machine = machine(mode: .toggle)
        #expect(feed(&machine, .triggerDown, .triggerUp).isEmpty)
        #expect(machine.state == .opening(run))
        let effects = feed(&machine, .triggerDown)
        #expect(machine.state == .idle)
        #expect(effects.contains(.abortMicrophone(run)))
        #expect(effects.contains(.notify(.stoppedBeforeRecording)))
    }

    @Test func aMicrophoneThatOpensTooLateDoesNotDisturbTheNextRun() {
        var machine = machine()
        // Giving up the run has already asked to close its microphone …
        #expect(feed(&machine, .triggerDown, .triggerUp).contains(.abortMicrophone(run)))
        // … so the late confirmation asks for nothing more. A second request would be carried out
        // after the next run has opened its microphone, and close that one.
        #expect(feed(&machine, .microphoneOpened(run)).isEmpty)
        #expect(machine.state == .idle)

        feed(&machine, .triggerDown)
        #expect(feed(&machine, .microphoneOpened(run)).isEmpty)
        #expect(machine.state == .opening(RunID(2)))
        #expect(feed(&machine, .microphoneOpened(RunID(2))) == [.cancelTimer(.microphoneOpening(RunID(2))), .phase(.recording)])
    }

    @Test func aDeviceThatDisappearsWhileOpeningEndsTheRun() {
        var machine = machine()
        let effects = feed(&machine, .triggerDown, .captureEnded(run, .deviceLost))
        #expect(machine.state == .idle)
        #expect(effects == [
            .cancelTimer(.microphoneOpening(run)),
            .abortMicrophone(run),
            .notify(.microphoneUnavailable(.failed)),
            .finished(RunSummary(run: run, ending: .microphoneUnavailable(.failed))),
            .phase(.idle),
        ])
        #expect(feed(&machine, .microphoneOpened(run)).isEmpty)
    }

    @Test func keyRepeatWhileOpeningIsIgnoredInHoldMode() {
        var machine = machine(mode: .hold)
        #expect(feed(&machine, .triggerDown, .triggerDown).isEmpty)
        #expect(machine.state == .opening(run))
    }

    // MARK: recording

    @Test func releasingTheKeyEndsTheRecordingWithTheTailOfTheEngine() {
        var machine = machine(mode: .hold)
        let effects = feed(&machine, .triggerDown, .microphoneOpened(run), .triggerUp)
        #expect(machine.state == .finishing(run))
        #expect(effects == [.closeMicrophone(run, tail: 0.3), .rememberField(run), .phase(.finishing)])
    }

    @Test func secondPressEndsTheRecordingInToggleMode() {
        var machine = machine(mode: .toggle)
        #expect(feed(&machine, .triggerDown, .microphoneOpened(run), .triggerUp).isEmpty)
        #expect(machine.state == .recording(run))
        let effects = feed(&machine, .triggerDown)
        #expect(machine.state == .finishing(run))
        #expect(effects.first == .closeMicrophone(run, tail: 0.3))
    }

    @Test func keyRepeatWhileRecordingIsIgnoredInHoldMode() {
        var machine = machine(mode: .hold)
        #expect(feed(&machine, .triggerDown, .microphoneOpened(run), .triggerDown).isEmpty)
        #expect(machine.state == .recording(run))
    }

    @Test func lostDeviceKeepsTheAudioRecordedSoFar() {
        var machine = machine()
        let effects = feed(&machine, .triggerDown, .microphoneOpened(run), .captureEnded(run, .deviceLost))
        #expect(machine.state == .finishing(run))
        #expect(effects == [
            .notify(.recordingEndedEarly(.deviceLost)),
            .closeMicrophone(run, tail: 0),
            .rememberField(run),
            .phase(.finishing),
        ])
    }

    // MARK: finishing

    @Test(arguments: [0, 0.2]) func missingOrTooShortAudioGivesNoText(duration: Double) {
        var machine = machine()
        let effects = feed(&machine, .triggerDown, .microphoneOpened(run), .triggerUp, .audioCaptured(run, duration: duration))
        #expect(machine.state == .idle)
        #expect(effects == [
            .notify(.noTextRecognized),
            .finished(RunSummary(run: run, ending: .noText, audioDuration: duration)),
            .phase(.idle),
        ])
    }

    @Test func capturedAudioGoesToRecognition() {
        var machine = machine()
        let effects = feed(&machine, .triggerDown, .microphoneOpened(run), .triggerUp, .audioCaptured(run, duration: 4))
        #expect(machine.state == .recognizing(run))
        #expect(effects == [.phase(.recognizing), .recognize(run)])
    }

    // MARK: recognizing

    func recognizing() -> DictationMachine {
        var machine = machine()
        feed(&machine, .triggerDown, .microphoneOpened(run), .triggerUp, .audioCaptured(run, duration: 4))
        return machine
    }

    @Test func aLoadingEngineIsShown() {
        var machine = recognizing()
        #expect(feed(&machine, .engineLoading(run, Self.profile.id)) == [.phase(.loadingEngine(Self.profile.id))])
        #expect(machine.state == .recognizing(run))
    }

    @Test func recognizedTextGoesToProcessing() {
        var machine = recognizing()
        let effects = feed(&machine, .recognitionFinished(run, recognized("some words")))
        #expect(machine.state == .processing(run))
        #expect(effects == [.phase(.processing), .process(run, text: "some words")])
    }

    @Test func aSubstituteEngineIsNamedWithItsReason() {
        var machine = recognizing()
        let fallback = RecognizedText.Fallback(substitute: Self.other, insteadOf: Self.profile.id, reason: .recognitionTimedOut)
        let outcome = RecognitionOutcome.text(RecognizedText(text: "words", engine: Self.other, fallback: fallback))
        let effects = feed(&machine, .recognitionFinished(run, outcome))
        #expect(effects.first == .notify(.usedOtherEngine(used: Self.other, insteadOf: Self.profile.id, reason: .recognitionTimedOut)))
        #expect(machine.state == .processing(run))
    }

    /// Headphones went away and nothing usable was recorded: the user is told about the
    /// microphone, not just that there is no text.
    @Test(arguments: [CaptureEndReason.deviceLost, .limitReached])
    func aRecordingThatStoppedByItselfNamesThatWhenNoTextComesOfIt(reason: CaptureEndReason) {
        var tooShort = machine()
        var effects = feed(
            &tooShort, .triggerDown, .microphoneOpened(run), .captureEnded(run, reason), .audioCaptured(run, duration: 0.1))
        // `feed` gives the effects of the last event: the notice that stays on the screen.
        #expect(effects.filter(\.isNotice) == [.notify(.recordingEndedEarly(reason))])

        var silent = machine()
        effects = feed(
            &silent, .triggerDown, .microphoneOpened(run), .captureEnded(run, reason), .audioCaptured(run, duration: 4),
            .recognitionFinished(run, .noText))
        #expect(effects.last { $0.isNotice } == .notify(.recordingEndedEarly(reason)))
        #expect(silent.state == .idle)

        // The next dictation knows nothing of it.
        effects = feed(&silent, .triggerDown, .microphoneOpened(RunID(2)), .triggerUp, .audioCaptured(RunID(2), duration: 0.1))
        #expect(effects.last { $0.isNotice } == .notify(.noTextRecognized))
    }

    @Test func emptyOrImplausibleTextGivesNoText() {
        var machine = recognizing()
        let effects = feed(&machine, .recognitionFinished(run, .noText))
        #expect(machine.state == .idle)
        #expect(effects == [
            .notify(.noTextRecognized),
            .finished(RunSummary(run: run, ending: .noText, audioDuration: 4)),
            .phase(.idle),
        ])
    }

    @Test func failedRecognitionIsReportedWithItsReason() {
        var machine = recognizing()
        let effects = feed(&machine, .recognitionFinished(run, .failed(.loadTimedOut)))
        #expect(machine.state == .idle)
        #expect(effects == [
            .notify(.dictationFailed(.loadTimedOut)),
            .finished(RunSummary(run: run, ending: .failed(.loadTimedOut), audioDuration: 4)),
            .phase(.idle),
        ])
    }

    // MARK: processing and inserting

    @Test func processedTextIsDelivered() {
        var machine = recognizing()
        let effects = feed(&machine, .recognitionFinished(run, recognized()), .textProcessed(run, text: "Final text."))
        #expect(machine.state == .inserting(run))
        #expect(effects == [.phase(.inserting), .deliver(run, text: "Final text.")])
    }

    func inserting(gaps: Bool = false) -> DictationMachine {
        var machine = recognizing()
        feed(&machine, .recognitionFinished(run, recognized(gaps: gaps)), .textProcessed(run, text: "Final text."))
        return machine
    }

    @Test func insertedTextEndsTheRunQuietly() {
        var machine = inserting()
        let effects = feed(&machine, .delivered(run, .inserted))
        #expect(machine.state == .idle)
        #expect(effects == [
            .finished(RunSummary(run: run, ending: .inserted, audioDuration: 4, engine: Self.profile.id)),
            .phase(.idle),
        ])
    }

    @Test(arguments: [ClipboardReason.permissionMissing, .targetGone, .fieldChanged, .insertionRejected])
    func textOnTheClipboardIsNeverReportedAsInserted(reason: ClipboardReason) {
        var machine = inserting()
        let effects = feed(&machine, .delivered(run, .onClipboard(reason)))
        #expect(machine.state == .idle)
        #expect(effects == [
            .notify(.textOnClipboard(reason)),
            .finished(RunSummary(run: run, ending: .onClipboard(reason), audioDuration: 4, engine: Self.profile.id)),
            .phase(.idle),
        ])
    }

    @Test func aTextThatCouldNotEvenBeLeftOnTheClipboardIsReportedAsLost() {
        var machine = inserting()
        let effects = feed(&machine, .delivered(run, .notDelivered))
        #expect(machine.state == .idle)
        #expect(effects == [
            .notify(.textLost),
            .finished(RunSummary(run: run, ending: .textLost, audioDuration: 4, engine: Self.profile.id)),
            .phase(.idle),
        ])
    }

    @Test func missingSectionsAreAnnounced() {
        var machine = inserting(gaps: true)
        let effects = feed(&machine, .delivered(run, .inserted))
        #expect(effects.first == .notify(.incomplete))
        #expect(effects.contains(.finished(RunSummary(
            run: run, ending: .inserted, audioDuration: 4, engine: Self.profile.id, hasGaps: true))))
    }

    /// Only the last notice stays on the screen. The user has to press ⌘V, so that is the one.
    @Test(arguments: [ClipboardReason.permissionMissing, .targetGone, .fieldChanged, .insertionRejected])
    func withMissingSectionsTheTextOnTheClipboardIsStillTheLastNotice(reason: ClipboardReason) {
        var machine = inserting(gaps: true)
        let effects = feed(&machine, .delivered(run, .onClipboard(reason)))
        #expect(machine.state == .idle)
        #expect(effects == [
            .notify(.incomplete),
            .notify(.textOnClipboard(reason)),
            .finished(RunSummary(
                run: run, ending: .onClipboard(reason), audioDuration: 4, engine: Self.profile.id, hasGaps: true)),
            .phase(.idle),
        ])
    }

    // MARK: one dictation at a time

    @Test func aNewTriggerWhileBusyIsRefusedVisibly() {
        var finishing = machine()
        feed(&finishing, .triggerDown, .microphoneOpened(run), .triggerUp)
        var processing = recognizing()
        feed(&processing, .recognitionFinished(run, recognized()))

        for var busy in [finishing, recognizing(), processing, inserting()] {
            let before = busy.state
            #expect(feed(&busy, .triggerDown) == [.notify(.busy)])
            #expect(feed(&busy, .triggerUp).isEmpty)
            #expect(busy.state == before)
        }
    }

    @Test func lateResultsOfAnOldRunHaveNoEffect() {
        var machine = machine()
        feed(&machine, .triggerDown, .triggerUp, .triggerDown, .microphoneOpened(RunID(2)), .triggerUp)
        #expect(machine.state == .finishing(RunID(2)))
        let stale: [Event] = [
            .microphoneOpened(run),
            .microphoneFailed(run, .failed),
            .captureEnded(run, .deviceLost),
            .audioCaptured(run, duration: 3),
            .engineLoading(run, Self.other),
            .recognitionFinished(run, recognized()),
            .textProcessed(run, text: "old"),
            .delivered(run, .inserted),
            .timerFired(.microphoneOpening(run)),
        ]
        for event in stale {
            #expect(feed(&machine, event).isEmpty)
            #expect(machine.state == .finishing(RunID(2)))
        }
    }

    @Test func resultsThatDoNotFitTheStateHaveNoEffect() {
        var machine = recognizing()
        #expect(feed(&machine, .textProcessed(run, text: "early")).isEmpty)
        #expect(feed(&machine, .delivered(run, .inserted)).isEmpty)
        #expect(feed(&machine, .audioCaptured(run, duration: 9)).isEmpty)
        #expect(machine.state == .recognizing(run))
    }

    // MARK: configuration

    @Test func configurationChangesModeAndEngine() {
        var machine = machine(mode: .hold, engine: nil)
        #expect(feed(&machine, .triggerDown) == [.notify(.noEngineInstalled)])
        feed(&machine, .configure(.init(mode: .toggle, engine: Self.profile)))
        feed(&machine, .triggerDown, .microphoneOpened(run), .triggerUp)
        #expect(machine.state == .recording(run))
    }

    @Test func everyRunGetsANewNumber() {
        var machine = machine()
        feed(&machine, .triggerDown, .microphoneFailed(run, .failed), .triggerDown)
        #expect(machine.state == .opening(RunID(2)))
    }
}

private extension DictationMachine.Effect {
    var isNotice: Bool {
        if case .notify = self { true } else { false }
    }
}


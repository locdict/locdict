import Foundation

/// The one workflow of a dictation, for every engine, as a state machine without side effects.
///
/// `handle(_:)` takes an event, changes the state and returns the work to be done. Whoever drives
/// the machine carries out that work and reports the results back as events. The machine itself
/// touches no device, starts no task and never waits, so every transition can be tested directly.
///
///     idle → opening → recording → finishing → recognizing → processing → inserting → idle
public struct DictationMachine: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var mode: TriggerMode
        /// The engine a dictation would use right now. `nil` when no engine can start a dictation.
        public var engine: EngineProfile?

        public init(mode: TriggerMode = .hold, engine: EngineProfile? = nil) {
            self.mode = mode
            self.engine = engine
        }
    }

    public enum State: Sendable, Equatable {
        case idle
        case opening(RunID)
        case recording(RunID)
        case finishing(RunID)
        case recognizing(RunID)
        case processing(RunID)
        case inserting(RunID)

        public var run: RunID? {
            switch self {
            case .idle: nil
            case .opening(let run), .recording(let run), .finishing(let run),
                 .recognizing(let run), .processing(let run), .inserting(let run): run
            }
        }
    }

    public enum TimerID: Hashable, Sendable {
        /// The microphone must be running before this timer fires.
        case microphoneOpening(RunID)
    }

    public enum Event: Sendable, Equatable {
        case configure(Configuration)
        /// The trigger key went down.
        case triggerDown
        /// The trigger key went up, or the watchdog saw that it is no longer held.
        case triggerUp
        case microphoneOpened(RunID)
        case microphoneFailed(RunID, CaptureError)
        /// The recording stopped by itself.
        case captureEnded(RunID, CaptureEndReason)
        /// The microphone is closed; the audio of the run has this length.
        case audioCaptured(RunID, duration: TimeInterval)
        /// The engine of this run is still being loaded.
        case engineLoading(RunID, EngineID)
        /// Loading is over, successfully or not; recognition goes on.
        case engineLoaded(RunID)
        case recognitionFinished(RunID, RecognitionOutcome)
        case textProcessed(RunID, text: String)
        case delivered(RunID, DeliveryOutcome)
        case timerFired(TimerID)
    }

    public enum Effect: Sendable, Equatable {
        /// Open the microphone and start recording. Answer: `microphoneOpened` or `microphoneFailed`.
        case openMicrophone(RunID)
        /// Close the microphone of this run and throw the audio away. Carried out after an
        /// `openMicrophone` of the same run that is still in progress.
        case abortMicrophone(RunID)
        /// Record for `tail` more seconds, close the microphone. Answer: `audioCaptured`.
        case closeMicrophone(RunID, tail: TimeInterval)
        /// Remember which app is in front (when the dictation starts).
        case rememberTarget(RunID)
        /// Remember which field has the cursor (when the dictation ends).
        case rememberField(RunID)
        /// Start loading the engine now, while the user is still speaking.
        case warmUpEngine(RunID)
        /// Recognize the audio of the run. Answers: `engineLoading` (optional), `recognitionFinished`.
        case recognize(RunID)
        /// Apply word list and correction rules. Answer: `textProcessed`.
        case process(RunID, text: String)
        /// Insert the text, or put it on the clipboard. Answer: `delivered`.
        case deliver(RunID, text: String)
        case startTimer(TimerID, seconds: TimeInterval)
        case cancelTimer(TimerID)
        case phase(DictationPhase)
        case notify(Notice)
        /// The run is over. Drop its audio and everything else that was kept for it.
        case finished(RunSummary)
    }

    /// The audio system gets this long to deliver a running microphone.
    public static let microphoneOpeningLimit: TimeInterval = 5

    public private(set) var state: State = .idle
    public private(set) var configuration: Configuration
    private var nextRunNumber = 1
    private var facts = RunFacts()

    /// What the machine remembers about the current run for its summary.
    private struct RunFacts: Sendable, Equatable {
        var audioDuration: TimeInterval = 0
        var engine: EngineID?
        var usedFallback = false
        var hasGaps = false
        /// Why the recording stopped by itself, if it did.
        var endedEarly: CaptureEndReason?
    }

    /// What the user is told when no text came of the run. A recording that stopped by itself
    /// names that as the reason: "no text" alone would hide a microphone that went away.
    private var noTextNotice: Notice {
        facts.endedEarly.map(Notice.recordingEndedEarly) ?? .noTextRecognized
    }

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case .configure(let configuration):
            self.configuration = configuration
            return []
        case .triggerDown:
            return triggerDown()
        case .triggerUp:
            return triggerUp()
        case .microphoneOpened(let run):
            return microphoneOpened(run)
        case .microphoneFailed(let run, let error):
            return microphoneFailed(run, error)
        case .captureEnded(let run, let reason):
            return captureEnded(run, reason)
        case .audioCaptured(let run, let duration):
            return audioCaptured(run, duration)
        case .engineLoading(let run, let engine):
            guard state == .recognizing(run) else { return [] }
            return [.phase(.loadingEngine(engine))]
        case .engineLoaded(let run):
            guard state == .recognizing(run) else { return [] }
            return [.phase(.recognizing)]
        case .recognitionFinished(let run, let outcome):
            return recognitionFinished(run, outcome)
        case .textProcessed(let run, let text):
            guard state == .processing(run) else { return [] }
            state = .inserting(run)
            return [.phase(.inserting), .deliver(run, text: text)]
        case .delivered(let run, let outcome):
            return delivered(run, outcome)
        case .timerFired(let timer):
            return timerFired(timer)
        }
    }

    // MARK: - Trigger

    private mutating func triggerDown() -> [Effect] {
        switch state {
        case .idle:
            return start()
        case .opening(let run):
            // Second press in toggle mode before the microphone runs: give up this run.
            return configuration.mode == .toggle ? abandonOpening(run) : []
        case .recording(let run):
            return configuration.mode == .toggle ? finishRecording(run, early: nil) : []
        case .finishing, .recognizing, .processing, .inserting:
            // One dictation at a time. The new one is refused visibly, not silently.
            return [.notify(.busy)]
        }
    }

    private mutating func triggerUp() -> [Effect] {
        guard configuration.mode == .hold else { return [] }
        switch state {
        case .opening(let run):
            return abandonOpening(run)
        case .recording(let run):
            return finishRecording(run, early: nil)
        case .idle, .finishing, .recognizing, .processing, .inserting:
            return []
        }
    }

    private mutating func start() -> [Effect] {
        guard configuration.engine != nil else {
            // Nothing could recognize the audio, so the microphone stays closed.
            return [.notify(.noEngineInstalled)]
        }
        let run = RunID(nextRunNumber)
        nextRunNumber += 1
        facts = RunFacts()
        state = .opening(run)
        return [
            .openMicrophone(run),
            .startTimer(.microphoneOpening(run), seconds: Self.microphoneOpeningLimit),
            .rememberTarget(run),
            .warmUpEngine(run),
            .phase(.opening),
        ]
    }

    // MARK: - Microphone

    private mutating func microphoneOpened(_ run: RunID) -> [Effect] {
        // A run leaves `opening` early in four ways. Three of them (key released or toggled, time
        // limit, device lost) have already asked to close its microphone, and microphone calls
        // are carried out in order, so that request closes a microphone that opens late. The
        // fourth is a failed `start`, after which the microphone is closed by contract and no
        // success can follow. Asking again here would be carried out after the next run has
        // opened its own microphone, and close that one.
        guard state == .opening(run) else { return [] }
        state = .recording(run)
        return [.cancelTimer(.microphoneOpening(run)), .phase(.recording)]
    }

    private mutating func microphoneFailed(_ run: RunID, _ error: CaptureError) -> [Effect] {
        guard state == .opening(run) else { return [] }
        return [
            .cancelTimer(.microphoneOpening(run)),
            .notify(.microphoneUnavailable(error)),
        ] + end(run, .microphoneUnavailable(error))
    }

    private mutating func abandonOpening(_ run: RunID) -> [Effect] {
        [
            .cancelTimer(.microphoneOpening(run)),
            .abortMicrophone(run),
            .notify(.stoppedBeforeRecording),
        ] + end(run, .stoppedBeforeRecording)
    }

    private mutating func timerFired(_ timer: TimerID) -> [Effect] {
        switch timer {
        case .microphoneOpening(let run):
            guard state == .opening(run) else { return [] }
            return [
                .abortMicrophone(run),
                .notify(.microphoneUnavailable(.noAnswer)),
            ] + end(run, .microphoneUnavailable(.noAnswer))
        }
    }

    private mutating func captureEnded(_ run: RunID, _ reason: CaptureEndReason) -> [Effect] {
        if state == .opening(run) {
            // The device went away before the recording was confirmed: nothing was recorded.
            return [
                .cancelTimer(.microphoneOpening(run)),
                .abortMicrophone(run),
                .notify(.microphoneUnavailable(.failed)),
            ] + end(run, .microphoneUnavailable(.failed))
        }
        guard state == .recording(run) else { return [] }
        return finishRecording(run, early: reason)
    }

    private mutating func finishRecording(_ run: RunID, early reason: CaptureEndReason?) -> [Effect] {
        state = .finishing(run)
        var effects: [Effect] = []
        if let reason {
            // The recording is over already; keep what was recorded until then.
            facts.endedEarly = reason
            effects.append(.notify(.recordingEndedEarly(reason)))
            effects.append(.closeMicrophone(run, tail: 0))
        } else {
            effects.append(.closeMicrophone(run, tail: configuration.engine?.tailRecording ?? 0))
        }
        effects.append(.rememberField(run))
        effects.append(.phase(.finishing))
        return effects
    }

    private mutating func audioCaptured(_ run: RunID, _ duration: TimeInterval) -> [Effect] {
        guard state == .finishing(run) else { return [] }
        facts.audioDuration = duration
        let minimum = configuration.engine?.minimumDuration ?? 0
        guard duration > 0, duration >= minimum else {
            return [.notify(noTextNotice)] + end(run, .noText)
        }
        state = .recognizing(run)
        return [.phase(.recognizing), .recognize(run)]
    }

    // MARK: - Recognition and delivery

    private mutating func recognitionFinished(_ run: RunID, _ outcome: RecognitionOutcome) -> [Effect] {
        guard state == .recognizing(run) else { return [] }
        switch outcome {
        case .text(let recognized):
            facts.engine = recognized.engine
            facts.usedFallback = recognized.fallback != nil
            facts.hasGaps = recognized.hasGaps
            state = .processing(run)
            var effects: [Effect] = []
            if let fallback = recognized.fallback {
                effects.append(.notify(.usedOtherEngine(
                    used: fallback.substitute, insteadOf: fallback.insteadOf, reason: fallback.reason)))
            }
            effects.append(.phase(.processing))
            effects.append(.process(run, text: recognized.text))
            return effects
        case .noText:
            return [.notify(noTextNotice)] + end(run, .noText)
        case .failed(let failure):
            return [.notify(.dictationFailed(failure))] + end(run, .failed(failure))
        }
    }

    private mutating func delivered(_ run: RunID, _ outcome: DeliveryOutcome) -> [Effect] {
        guard state == .inserting(run) else { return [] }
        var effects: [Effect] = []
        if facts.hasGaps { effects.append(.notify(.incomplete)) }
        switch outcome {
        case .inserted:
            return effects + end(run, .inserted)
        case .onClipboard(let reason):
            // Never reported as inserted: the user has to press ⌘V.
            effects.append(.notify(.textOnClipboard(reason)))
            return effects + end(run, .onClipboard(reason))
        case .notDelivered:
            // Said plainly: a dictation that seems to have worked and left nothing is worse.
            effects.append(.notify(.textLost))
            return effects + end(run, .textLost)
        }
    }

    private mutating func end(_ run: RunID, _ ending: RunSummary.Ending) -> [Effect] {
        let summary = RunSummary(
            run: run, ending: ending, audioDuration: facts.audioDuration,
            engine: facts.engine, usedFallback: facts.usedFallback, hasGaps: facts.hasGaps)
        state = .idle
        return [.finished(summary), .phase(.idle)]
    }
}

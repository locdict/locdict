import Foundation

/// Drives the dictation workflow: feeds events into `DictationMachine` and carries out the work
/// the machine asks for through the ports.
///
/// All decisions are made by the machine. This type only connects it to the outside world, so it
/// holds no workflow logic of its own. It is the single owner of the state of a dictation.
///
/// The app creates one coordinator at launch and keeps it until it quits. Work that is under way
/// refers to it weakly, so a coordinator released in the middle of a dictation would leave that
/// dictation unfinished.
public actor DictationCoordinator {
    private let capture: any AudioCapture
    private let engines: any EngineDirectory
    private let settings: any DictationSettingsSource
    private let vocabulary: any VocabularySource
    private let processor: any TextProcessor
    private let delivery: any TextDelivery
    private let feedback: any DictationFeedback
    private let log: any EventLog
    private let trace: (any TextTrace)?
    private let preview: (any LivePreviewDisplay)?
    private let recognizer: Recognizer
    private let sleep: Sleeper
    private let clock = ContinuousClock()

    private var machine = DictationMachine()
    private var currentSettings = DictationSettings()
    private var currentEngine: EngineChoice?
    private var currentHints: [String] = []
    private var refreshPending = false
    private var refreshNumber = 0

    /// What is kept for a run while it lasts. Dropped when the run ends.
    private struct RunData {
        var settings: DictationSettings
        var engine: EngineCandidate
        var replaced: EngineChoice.Replaced?
        var hints: [String]
        var clip = AudioClip()
        var language: SpeechLanguage?
        var triggered: ContinuousClock.Instant
        var recordingSince: ContinuousClock.Instant?
        var released: ContinuousClock.Instant?
        /// `nil`: this dictation has no preview.
        var previewPasses: Int?
    }

    private var runs: [RunID: RunData] = [:]
    private var timers: [DictationMachine.TimerID: Task<Void, Never>] = [:]
    /// Renews the preview while the recording runs.
    private var previewTask: Task<Void, Never>?

    // Calls to one port must not overtake each other, so each port has its own queue.
    private var captureQueue: Task<Void, Never>?
    private var deliveryQueue: Task<Void, Never>?
    private var feedbackQueue: Task<Void, Never>?
    private var traceQueue: Task<Void, Never>?
    private var previewQueue: Task<Void, Never>?

    public init(
        capture: any AudioCapture,
        engines: any EngineDirectory,
        settings: any DictationSettingsSource,
        vocabulary: any VocabularySource,
        processor: any TextProcessor,
        delivery: any TextDelivery,
        feedback: any DictationFeedback,
        log: any EventLog = NoLog(),
        trace: (any TextTrace)? = nil,
        preview: (any LivePreviewDisplay)? = nil,
        recognizer: Recognizer = Recognizer(),
        sleep: @escaping Sleeper = realSleep
    ) {
        self.capture = capture
        self.engines = engines
        self.settings = settings
        self.vocabulary = vocabulary
        self.processor = processor
        self.delivery = delivery
        self.feedback = feedback
        self.log = log
        self.trace = trace
        self.preview = preview
        self.recognizer = recognizer
        self.sleep = sleep
    }

    // MARK: - Input

    /// The trigger key went down.
    public func triggerDown() {
        send(.triggerDown)
    }

    /// The trigger key went up, or the watchdog found it no longer held.
    public func triggerUp() {
        send(.triggerUp)
    }

    /// The recording of this run stopped by itself.
    private func captureEnded(_ run: RunID, _ reason: CaptureEndReason) {
        send(.captureEnded(run, reason))
    }

    /// Reads settings and engine state again. Call at launch and whenever settings, the selected
    /// engine or the installed models change. While a dictation runs, the change waits until it
    /// is over, so one dictation never mixes two configurations.
    public func refresh() async {
        guard machine.state == .idle else {
            refreshPending = true
            return
        }
        refreshPending = false
        refreshNumber += 1
        let number = refreshNumber
        let newSettings = await settings.dictationSettings()
        let newHints = newSettings.useVocabulary ? await vocabulary.vocabulary().hints : []
        let newEngine = await engines.current(for: newSettings.language)
        // A newer refresh started meanwhile: its answer is the one that counts.
        guard number == refreshNumber else { return }
        guard machine.state == .idle else {
            // A dictation started while we were asking. Try again when it is over.
            refreshPending = true
            return
        }
        currentSettings = newSettings
        currentHints = newHints
        currentEngine = newEngine
        send(.configure(.init(mode: newSettings.mode, engine: newEngine?.candidate.profile)))
    }

    public var state: DictationMachine.State { machine.state }

    /// Number of runs whose audio is still held. Zero whenever no dictation is in progress.
    var heldRunCount: Int { runs.count }

    var configuration: DictationMachine.Configuration { machine.configuration }

    // MARK: - Machine

    private func send(_ event: DictationMachine.Event) {
        for effect in machine.handle(event) {
            perform(effect)
        }
    }

    private func perform(_ effect: DictationMachine.Effect) {
        switch effect {
        case .openMicrophone(let run):
            if let engine = currentEngine {
                runs[run] = RunData(
                    settings: currentSettings, engine: engine.candidate, replaced: engine.replaces,
                    hints: currentHints, triggered: clock.now,
                    previewPasses: preview != nil && currentSettings.preview ? 0 : nil)
            }
            let onEnd: @Sendable (CaptureEndReason) -> Void = { [weak self] reason in
                Task { await self?.captureEnded(run, reason) }
            }
            onCaptureQueue { [capture, weak self] in
                do {
                    try await capture.start(onEnd: onEnd)
                    await self?.recordingStarted(run)
                    return .microphoneOpened(run)
                } catch let error as CaptureError {
                    return .microphoneFailed(run, error)
                } catch {
                    return .microphoneFailed(run, .failed)
                }
            }

        case .abortMicrophone:
            onCaptureQueue { [capture] in
                await capture.abort()
                return nil
            }

        case .closeMicrophone(let run, let tail):
            runs[run]?.released = clock.now
            previewTask?.cancel()
            previewTask = nil
            onCaptureQueue { [capture, weak self] in
                let clip = await capture.stop(tail: tail)
                await self?.keep(clip, for: run)
                return .audioCaptured(run, duration: clip.duration)
            }

        case .rememberTarget(let run):
            onDeliveryQueue { [delivery] in
                await delivery.rememberTarget(for: run)
                return nil
            }

        case .rememberField(let run):
            onDeliveryQueue { [delivery] in
                await delivery.rememberField(for: run)
                return nil
            }

        case .warmUpEngine(let run):
            guard let data = runs[run] else { return }
            Task {
                // Load while the user is still speaking. Failures surface at recognition.
                if await data.engine.engine.readiness(for: data.settings.language) == .installed {
                    try? await data.engine.engine.load()
                }
            }

        case .recognize(let run):
            guard let data = runs[run] else {
                send(.recognitionFinished(run, .failed(.recognitionFailed)))
                return
            }
            let options = TranscriptionOptions(language: data.settings.language, vocabulary: data.hints)
            let other: @Sendable () async -> EngineCandidate? = { [engines] in
                await engines.substitute(for: data.engine.id, language: data.settings.language)
            }
            let onStep: @Sendable (RecognitionStep) async -> Void = { [weak self] step in
                switch step {
                case .loading(let engine): await self?.send(.engineLoading(run, engine))
                case .recognizing: await self?.send(.engineLoaded(run))
                }
            }
            Task { [recognizer, weak self] in
                let outcome = await recognizer.recognize(
                    data.clip, options: options, with: data.engine, other: other, onStep: onStep)
                await self?.recognitionFinished(run, outcome)
            }

        case .process(let run, let text):
            let language = runs[run]?.language
            let settings = runs[run]?.settings ?? currentSettings
            var onStep: (@Sendable (TextStep, String) async -> Void)?
            if trace != nil {
                record(.recognized, text, of: run)
                onStep = { [weak self] step, text in await self?.record(step, text, of: run) }
            }
            Task { [processor, onStep, weak self] in
                let processed = await processor.process(text, language: language, settings: settings, onStep: onStep)
                await self?.send(.textProcessed(run, text: processed))
            }

        case .deliver(let run, let text):
            let language = runs[run]?.language
            let settings = runs[run]?.settings ?? currentSettings
            onDeliveryQueue { [delivery] in
                .delivered(run, await delivery.deliver(text, language: language, settings: settings, for: run))
            }

        case .startTimer(let timer, let seconds):
            timers[timer]?.cancel()
            timers[timer] = Task { [sleep, weak self] in
                do {
                    try await sleep(seconds)
                } catch {
                    return
                }
                await self?.timerFired(timer)
            }

        case .cancelTimer(let timer):
            timers.removeValue(forKey: timer)?.cancel()

        case .phase(let phase):
            onFeedbackQueue { [feedback] in await feedback.phaseChanged(phase) }
            if phase == .recording, let run = machine.state.run { startPreview(of: run) }

        case .notify(let notice):
            onFeedbackQueue { [feedback] in await feedback.show(notice) }

        case .finished(let summary):
            let timing = timing(of: summary)
            log.record(.runFinished(summary, timing: timing))
            if timing.previewPasses != nil { display(nil) }
            // The audio of a dictation lives in memory only, and only for as long as the run.
            runs[summary.run] = nil
            onDeliveryQueue { [delivery] in
                await delivery.forget(summary.run)
                return nil
            }
            onFeedbackQueue { [feedback] in await feedback.runFinished(summary, timing: timing) }
            if refreshPending {
                Task { [weak self] in await self?.refresh() }
            }
        }
    }

    private func keep(_ clip: AudioClip, for run: RunID) {
        runs[run]?.clip = clip
    }

    private func recordingStarted(_ run: RunID) {
        runs[run]?.recordingSince = clock.now
    }

    private func timing(of summary: RunSummary) -> RunTiming {
        guard let data = runs[summary.run] else { return RunTiming() }
        // The clock is read first: looking through the recording below is not part of the wait.
        let now = clock.now
        var timing = RunTiming(previewPasses: data.previewPasses)
        if let since = data.recordingSince {
            timing.triggerToRecording = Self.seconds(since - data.triggered)
        }
        switch summary.ending {
        case .inserted, .onClipboard:
            if let released = data.released { timing.releaseToText = Self.seconds(now - released) }
        default:
            break
        }
        if !data.clip.isEmpty {
            timing.peakLevel = data.clip.peak
            timing.floorLevel = data.clip.quietestPeak()
        }
        return timing
    }

    private static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func recognitionFinished(_ run: RunID, _ outcome: RecognitionOutcome) {
        var outcome = outcome
        if case .text(var recognized) = outcome {
            if let settings = runs[run]?.settings {
                runs[run]?.language = Self.language(heard: recognized.language, settings: settings)
            }
            // The selected engine could not even start: say so, like for a failure on the way.
            // The message names the engine the user selected, whoever stepped in after that.
            if let replaced = runs[run]?.replaced {
                recognized.fallback = .init(
                    substitute: recognized.fallback?.substitute ?? recognized.engine,
                    insteadOf: replaced.engine, reason: replaced.reason)
                outcome = .text(recognized)
            }
        }
        send(.recognitionFinished(run, outcome))
    }

    /// The language for the rules: the one the engine heard, otherwise the one the user fixed.
    private static func language(heard: SpeechLanguage?, settings: DictationSettings) -> SpeechLanguage? {
        if let heard { return heard }
        if case .fixed(let language) = settings.language { return language }
        return nil
    }

    private func timerFired(_ timer: DictationMachine.TimerID) {
        guard timers.removeValue(forKey: timer) != nil else { return }
        send(.timerFired(timer))
    }

    // MARK: - Preview

    private func startPreview(of run: RunID) {
        guard let data = runs[run], data.previewPasses != nil else { return }
        previewTask = Task { [capture, processor, recognizer, sleep, weak self] in
            await Self.renewPreview(
                of: data, capture: capture, processor: processor, recognizer: recognizer, sleep: sleep
            ) { [weak self] pass, text in
                await self?.previewPassed(run, pass, text) ?? false
            }
        }
    }

    /// Runs until it is cancelled or `report` says that the recording is over. Not on the actor:
    /// searching and cutting the audio must not hold up the dictation itself.
    @concurrent
    private static func renewPreview(
        of data: RunData, capture: any AudioCapture, processor: any TextProcessor,
        recognizer: Recognizer, sleep: Sleeper,
        report: @Sendable (LivePreview.Pass, LivePreviewText?) async -> Bool
    ) async {
        let options = TranscriptionOptions(language: data.settings.language, vocabulary: data.hints)
        let clock = ContinuousClock()
        var preview = LivePreview()
        var pause = LivePreview.pause(after: 0)
        while true {
            do { try await sleep(pause) } catch { return }
            guard !Task.isCancelled else { return }
            let began = clock.now
            let pass = await preview.pass(
                audio: { await capture.snapshot(from: $0) },
                engine: data.engine, options: options, recognizer: recognizer)
            var shown: LivePreviewText?
            if let text = pass.text {
                let processed = await processor.process(
                    text, language: language(heard: pass.language, settings: data.settings),
                    settings: data.settings, onStep: nil)
                shown = pass.isAtRest ? LivePreviewText(finished: processed) : LivePreviewText(splitting: processed)
            }
            guard await report(pass, shown) else { return }
            pause = LivePreview.pause(after: seconds(clock.now - began))
        }
    }

    /// Checks, counts and queues in one go: once the recording is over, nothing is shown any
    /// more, and the end of the run takes the text off the display after everything queued here.
    private func previewPassed(_ run: RunID, _ pass: LivePreview.Pass, _ text: LivePreviewText?) -> Bool {
        guard machine.state == .recording(run) else { return false }
        if pass.askedEngine { runs[run]?.previewPasses? += 1 }
        if let text { display(text) }
        return true
    }

    private func display(_ text: LivePreviewText?) {
        guard let preview else { return }
        previewQueue = chained(after: previewQueue) {
            await preview.show(text)
            return nil
        }
    }

    // MARK: - Queues

    private func onCaptureQueue(_ work: @escaping @Sendable () async -> DictationMachine.Event?) {
        captureQueue = chained(after: captureQueue, work)
    }

    private func onDeliveryQueue(_ work: @escaping @Sendable () async -> DictationMachine.Event?) {
        deliveryQueue = chained(after: deliveryQueue, work)
    }

    private func onFeedbackQueue(_ work: @escaping @Sendable () async -> Void) {
        feedbackQueue = chained(after: feedbackQueue) {
            await work()
            return nil
        }
    }

    /// Hands the text after a step to the trace. On a queue of its own: the dictation never waits
    /// for the trace.
    private func record(_ step: TextStep, _ text: String, of run: RunID) {
        guard let trace else { return }
        traceQueue = chained(after: traceQueue) {
            await trace.step(step, text: text, run: run)
            return nil
        }
    }

    private func chained(
        after previous: Task<Void, Never>?,
        _ work: @escaping @Sendable () async -> DictationMachine.Event?
    ) -> Task<Void, Never> {
        Task { [weak self] in
            await previous?.value
            if let event = await work() {
                await self?.send(event)
            }
        }
    }
}

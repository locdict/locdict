import Synchronization
import Testing
@testable import LocDictCore

/// Ready at once when first asked, and on hold when asked again: the moment between the check of
/// the preview and the recognition itself.
private actor SlowToConfirm: SpeechEngine {
    nonisolated let id = EngineID(rawValue: "slow")
    private var asked = 0
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var recognitions = 0
    var isHolding: Bool { waiting != nil }

    func readiness(for language: LanguageChoice) async -> EngineReadiness {
        asked += 1
        if asked == 2 { await withCheckedContinuation { waiting = $0 } }
        return .ready
    }

    func letGo() {
        waiting?.resume()
        waiting = nil
    }

    func load() async throws {}
    func unload() async {}

    func transcribe(_ clip: AudioClip, options: TranscriptionOptions) async throws -> Transcript {
        recognitions += 1
        return Transcript(text: "late", duration: clip.duration)
    }
}

/// The passes of the preview on a growing recording, without microphone and workflow.
@Suite struct LivePreviewTests {
    /// A recording under way, and what the preview makes of it.
    struct Session {
        var preview = LivePreview()
        let clip: AudioClip
        let engine: ScriptedEngine
        var profile: EngineProfile

        init(_ parts: AudioClip..., engine: ScriptedEngine) {
            clip = AudioClip(samples: parts.flatMap(\.samples))
            self.engine = engine
            profile = EngineProfile(id: engine.id)
        }

        /// One pass when `seconds` have been recorded.
        mutating func pass(at seconds: Double) async -> LivePreview.Pass {
            let recorded = clip.slice(from: 0, to: seconds).samples
            return await preview.pass(
                audio: { AudioClip(samples: Array(recorded.dropFirst($0))) },
                engine: EngineCandidate(engine: engine, profile: profile),
                options: TranscriptionOptions(), recognizer: Recognizer(sleep: noLimits))
        }

        var durations: [Double] {
            get async { await engine.requests.map(\.duration) }
        }
    }

    static func engine(_ script: ScriptedEngine.Step...) -> ScriptedEngine {
        ScriptedEngine(state: .ready, script: script)
    }

    static let failure = ScriptedEngine.Step.fail(.recognitionFailed(reason: "x"))
    /// Nothing changes, and the engine was not asked.
    static let nothing = LivePreview.Pass()

    static func text(_ text: String, atRest: Bool = false) -> LivePreview.Pass {
        LivePreview.Pass(text: text, isAtRest: atRest, askedEngine: true)
    }

    // MARK: - When a pass happens

    @Test func afterSpeechThereIsOneMorePassAndThenRest() async {
        var s = Session(.tone(seconds: 2), .silence(seconds: 10), .tone(seconds: 1), engine: Self.engine(
            .text("one"), .text("one two"), .text("one two three"), .text("one two three four")))
        #expect(await s.pass(at: 1) == Self.text("one"))
        #expect(await s.pass(at: 2) == Self.text("one two"))
        #expect(await s.pass(at: 3) == Self.text("one two three", atRest: true))
        for second in 4...12 { #expect(await s.pass(at: Double(second)) == Self.nothing) }
        #expect(await s.pass(at: 13) == Self.text("one two three four"))
        #expect(await s.durations == [1, 2, 3, 13])
    }

    @Test func silenceFromTheStartAsksNobody() async {
        var s = Session(.silence(seconds: 5), engine: Self.engine(.text("invented")))
        for second in 1...5 { #expect(await s.pass(at: Double(second)) == Self.nothing) }
        #expect(await s.durations.isEmpty)
    }

    @Test func withoutNewSpeechThereIsNoThirdAttempt() async {
        var s = Session(.tone(seconds: 1), .silence(seconds: 5), .tone(seconds: 1), engine: Self.engine(
            Self.failure, Self.failure, .text("here again")))
        #expect(await s.pass(at: 1) == LivePreview.Pass(askedEngine: true))
        #expect(await s.pass(at: 2) == LivePreview.Pass(askedEngine: true))
        for second in 3...6 { #expect(await s.pass(at: Double(second)) == Self.nothing) }
        #expect(await s.pass(at: 7) == Self.text("here again"))
    }

    @Test func theTextAppearsEvenIfOnlySilenceFollowsAFailedPass() async {
        var s = Session(.tone(seconds: 1), .silence(seconds: 2), engine: Self.engine(Self.failure, .text("one")))
        #expect(await s.pass(at: 1).text == nil)
        #expect(await s.pass(at: 2) == Self.text("one", atRest: true))
        #expect(await s.pass(at: 3) == Self.nothing)
    }

    @Test func ifTheLastPassBeforeAPauseFailsTheLastTextIsFinished() async {
        var s = Session(.tone(seconds: 2), .silence(seconds: 1), engine: Self.engine(
            .text("one two"), Self.failure, Self.failure))
        #expect(await s.pass(at: 1) == Self.text("one two"))
        #expect(await s.pass(at: 2) == LivePreview.Pass(askedEngine: true))
        #expect(await s.pass(at: 3) == Self.text("one two", atRest: true))
    }

    /// Room noise is all there is before the first word. Asked about it, a model invents words.
    @Test func roomNoiseBeforeTheFirstWordAsksNobody() async {
        var s = Session(.tone(seconds: 5, level: 0.012), .tone(seconds: 1), engine: Self.engine(.text("one")))
        for second in 1...5 { #expect(await s.pass(at: Double(second)) == Self.nothing) }
        #expect(await s.durations.isEmpty)
        #expect(await s.pass(at: 6) == Self.text("one"))
    }

    @Test(arguments: [(Float(0.3), Float(0.015)), (0.1, 0.007)])
    func noiseInAPauseIsNoSpeech(speech: Float, noise: Float) async {
        var s = Session(.tone(seconds: 1, level: speech), .tone(seconds: 3, level: noise), engine: Self.engine(
            .text("one"), .text("one")))
        #expect(await s.pass(at: 1) == Self.text("one"))
        #expect(await s.pass(at: 2) == Self.text("one", atRest: true))
        #expect(await s.pass(at: 3) == Self.nothing)
        #expect(await s.pass(at: 4) == Self.nothing)
    }

    @Test func inAPauseOnlyNewAudioIsFetched() async {
        let clip = AudioClip(samples: AudioClip.tone(seconds: 1).samples + AudioClip.silence(seconds: 5).samples)
        let engine = Self.engine(.text("one"), .text("one"))
        let fetched = Mutex<[Int]>([])
        var preview = LivePreview()
        for second in 1...6 {
            let recorded = clip.slice(from: 0, to: Double(second)).samples
            _ = await preview.pass(
                audio: { sample in
                    let part = Array(recorded.dropFirst(sample))
                    fetched.withLock { $0.append(part.count) }
                    return AudioClip(samples: part)
                },
                engine: .scripted(engine), options: TranscriptionOptions(), recognizer: Recognizer(sleep: noLimits))
        }
        // Speech, one more pass, and from then on one second of new audio per look.
        let second = AudioClip.sampleCount(for: 1)
        #expect(fetched.withLock { $0 } == [second, second, second, 2 * second, second, second, second, second])
        #expect(await engine.requests.count == 2)
    }

    /// The open end may hold only quiet speech. What a pause is, is still told by the loud part
    /// that is settled already.
    @Test func pausesAreMeasuredAgainstTheWholeRecording() async {
        var s = Session(
            .tone(seconds: 3, level: 0.3), .tone(seconds: 50, level: 0.005), .tone(seconds: 1, level: 0.03),
            engine: Self.engine(.text("one"), .text("two")))
        s.profile.maximumPause = 2
        #expect(await s.pass(at: 54) == Self.text("one two"))
        let durations = await s.durations
        // The settled part: its speech and two seconds of the pause. The open end likewise.
        #expect(durations.count == 2)
        #expect(durations.allSatisfy { $0 < 5.1 })
    }

    @Test func aModelThatIsNotReadyChangesNothing() async {
        let engine = ScriptedEngine(state: .installed, script: [.text("one")])
        var s = Session(.tone(seconds: 1), .silence(seconds: 3), engine: engine)
        #expect(await s.pass(at: 1) == Self.nothing)
        #expect(await s.pass(at: 2) == Self.nothing)
        #expect(await engine.loadCount == 0)
        // Ready at last, and nothing but silence since: what was said before still appears.
        try? await engine.load()
        #expect(await s.pass(at: 3) == Self.text("one"))
    }

    // MARK: - The text

    @Test func thePreviewBeginsWithTheFirstWord() async {
        var s = Session(.tone(seconds: 3), engine: Self.engine(.text("."), .text("one"), .text(".")))
        #expect(await s.pass(at: 1) == LivePreview.Pass(askedEngine: true))
        #expect(await s.pass(at: 2) == Self.text("one"))
        // What turns out to be no text after all does not stay.
        #expect(await s.pass(at: 3) == Self.text(""))
    }

    @Test func theLanguageTheEngineHeardIsReported() async {
        var s = Session(.tone(seconds: 1), engine: ScriptedEngine(state: .ready, script: [.text("one")], hears: .english))
        #expect(await s.pass(at: 1).language == .english)
    }

    @Test func audioTooShortForAWordIsNotRecognized() async {
        var s = Session(.tone(seconds: 1), engine: Self.engine(.text("one")))
        s.profile.minimumDuration = 0.5
        #expect(await s.pass(at: 0.4) == Self.nothing)
        #expect(await s.pass(at: 1) == Self.text("one"))
    }

    // MARK: - Long recordings

    @Test func aSectionIsRecognizedOnceAndKept() async {
        var s = Session(
            .tone(seconds: 30), .silence(seconds: 1), .tone(seconds: 19), engine: Self.engine(
                .text("the first part"), .text("the first part,"), .text(", goes on"), .text(", goes on here")))
        #expect(await s.pass(at: 30) == Self.text("the first part"))
        // Cut in the middle of the pause. Punctuation left over from the cut disappears.
        #expect(await s.pass(at: 40) == Self.text("the first part, goes on"))
        #expect(await s.pass(at: 50) == Self.text("the first part, goes on here"))
        let durations = await s.durations
        #expect(durations.count == 4)
        #expect(durations[0] == 30)
        #expect(abs(durations[1] - 30.5) < 0.05)
        #expect(abs(durations[2] - 9.5) < 0.05)
        #expect(abs(durations[3] - 19.5) < 0.05)
    }

    @Test func aSilentSectionIsSkippedWithoutTheEngine() async {
        var s = Session(.tone(seconds: 2), .silence(seconds: 78), .tone(seconds: 2), engine: Self.engine(
            .text("before"), .text("after")))
        #expect(await s.pass(at: 82) == Self.text("before after"))
        let durations = await s.durations
        #expect(durations.count == 2)
        #expect(durations.allSatisfy { $0 <= 35 })
        #expect(durations.reduce(0, +) < 65)
    }

    @Test func aSectionThatFailsLeavesAGapAndIsNotTriedAgain() async {
        var s = Session(.tone(seconds: 42), engine: Self.engine(Self.failure, .text("rest"), .text("rest of it")))
        #expect(await s.pass(at: 40) == Self.text("*** rest"))
        #expect(await s.pass(at: 42) == Self.text("*** rest of it"))
        #expect(await s.durations.count == 3)
    }

    @Test func aKeptSectionSurvivesAFailedRest() async {
        var s = Session(.tone(seconds: 42), engine: Self.engine(.text("first"), Self.failure, .text("rest")))
        #expect(await s.pass(at: 40) == LivePreview.Pass(askedEngine: true))
        #expect(await s.pass(at: 42) == Self.text("first rest"))
        #expect(await s.durations.count == 3)
    }

    /// Longer than one piece, but too short to cut a section off: the recognizer splits it.
    @Test func justBeyondOnePieceNothingIsKeptYet() async {
        var s = Session(.tone(seconds: 37), engine: Self.engine(
            .text("one"), .text("two"), .text("one"), .text("two more"), .text("one"), .text("two more words")))
        #expect(await s.pass(at: 35.5) == Self.text("one two"))
        #expect(await s.pass(at: 35.9) == Self.text("one two more"))
        #expect(await s.pass(at: 37) == Self.text("one two more words"))
        let durations = await s.durations
        #expect(durations.count == 6)
        #expect(abs(durations[0] + durations[1] - 35.5) < 0.001)
        #expect(abs(durations[2] + durations[3] - 35.9) < 0.001)
        #expect(abs(durations[4] + durations[5] - 37) < 0.001)
    }

    // MARK: - The end

    @Test func onceCancelledNoRecognitionBegins() async {
        let engine = Self.engine(.text("never"))
        let clip = AudioClip.tone(seconds: 2)
        let pass = await Task {
            var preview = LivePreview()
            return await preview.pass(
                audio: { sample in
                    // The recording ends while the pass fetches its audio.
                    withUnsafeCurrentTask { $0?.cancel() }
                    return AudioClip(samples: Array(clip.samples.dropFirst(sample)))
                },
                engine: .scripted(engine), options: TranscriptionOptions(), recognizer: Recognizer(sleep: noLimits))
        }.value
        #expect(pass == Self.nothing)
        #expect(await engine.requests.isEmpty)
    }

    @Test func cancelledWhileTheEngineConfirmsItIsReadyNoRecognitionBegins() async {
        let engine = SlowToConfirm()
        let clip = AudioClip.tone(seconds: 2)
        let task = Task {
            var preview = LivePreview()
            return await preview.pass(
                audio: { AudioClip(samples: Array(clip.samples.dropFirst($0))) },
                engine: EngineCandidate(engine: engine, profile: EngineProfile(id: engine.id)),
                options: TranscriptionOptions(), recognizer: Recognizer(sleep: noLimits))
        }
        #expect(await eventually { await engine.isHolding })
        task.cancel()
        await engine.letGo()
        _ = await task.value
        #expect(await engine.recognitions == 0)
    }

    @Test func cancelledDuringASectionTheNextOneIsNotRecognized() async {
        let engine = HeldEngine()
        let clip = AudioClip.tone(seconds: 80)
        let task = Task {
            var preview = LivePreview()
            return await preview.pass(
                audio: { AudioClip(samples: Array(clip.samples.dropFirst($0))) },
                engine: EngineCandidate(engine: engine, profile: EngineProfile(id: engine.id)),
                options: TranscriptionOptions(), recognizer: Recognizer(sleep: noLimits))
        }
        #expect(await eventually { await engine.started })
        task.cancel()
        // The pass ends without waiting for the engine.
        #expect(await task.value == LivePreview.Pass(askedEngine: true))
        await engine.finish()
        #expect(await engine.durations.count == 1)
    }

    @Test func aRecordingThatIsOverChangesNothing() async {
        var s = Session(.tone(seconds: 3), engine: Self.engine(.text("one"), .text("never")))
        #expect(await s.pass(at: 2) == Self.text("one"))
        #expect(await s.pass(at: 0) == Self.nothing)
        #expect(await s.durations == [2])
    }

    @Test func theEngineIsBusyForHalfOfTheTimeAtMost() {
        #expect(LivePreview.pause(after: 0) == 1)
        #expect(LivePreview.pause(after: 0.25) == 0.75)
        #expect(LivePreview.pause(after: 0.75) == 0.75)
        #expect(LivePreview.pause(after: 2) == 2)
    }
}

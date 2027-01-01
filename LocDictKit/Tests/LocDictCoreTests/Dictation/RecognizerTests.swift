import Testing
@testable import LocDictCore

@Suite struct RecognizerTests {
    let options = TranscriptionOptions(language: .fixed(.german))
    let short = AudioClip.tone(seconds: 4)

    /// 80 s with pauses at 30 s and 62 s: three sections.
    var long: AudioClip {
        var clip = AudioClip.tone(seconds: 80)
        for start in [30.0, 62.0] {
            for index in AudioClip.sampleCount(for: start)..<AudioClip.sampleCount(for: start + 0.5) { clip.samples[index] = 0 }
        }
        return clip
    }

    func recognizer(_ sleep: @escaping Sleeper = noLimits) -> Recognizer { Recognizer(sleep: sleep) }

    actor Steps {
        var seen: [RecognitionStep] = []
        func note(_ step: RecognitionStep) { seen.append(step) }
    }

    /// Counts how often the substitute was asked for.
    actor Asked {
        var count = 0
        func note() { count += 1 }
    }

    func run(
        _ clip: AudioClip, _ selected: EngineCandidate, substitute: EngineCandidate? = nil,
        sleep: @escaping Sleeper = noLimits, asked: Asked = Asked()
    ) async -> RecognitionOutcome {
        await recognizer(sleep).recognize(clip, options: options, with: selected, other: {
            await asked.note()
            return substitute
        })
    }

    func text(_ outcome: RecognitionOutcome) -> RecognizedText? {
        if case .text(let recognized) = outcome { recognized } else { nil }
    }

    // MARK: audio in one piece

    @Test func theSelectedEngineRecognizesShortAudio() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("Guten Morgen")])
        let asked = Asked()
        let outcome = await run(short, .scripted(engine), asked: asked)
        #expect(outcome == .text(RecognizedText(text: "Guten Morgen", engine: engine.id)))
        #expect(await asked.count == 0)
        #expect(await engine.requests.map(\.options) == [options])
    }

    @Test func anInstalledEngineIsLoadedFirstAndAnnounced() async {
        let engine = ScriptedEngine(id: "main", state: .installed, script: [.text("Text")])
        let steps = Steps()
        let outcome = await recognizer().recognize(short, options: options, with: .scripted(engine), other: { nil }, onStep: { await steps.note($0) })
        #expect(text(outcome)?.text == "Text")
        #expect(await engine.loadCount == 1)
        // The display goes to "loading" and back to "recognizing".
        #expect(await steps.seen == [.loading(engine.id), .recognizing])
    }

    @Test func theDisplayLeavesLoadingAlsoWhenLoadingFails() async {
        let main = ScriptedEngine(id: "main", state: .installed, loading: .fails)
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Ersatz")])
        let steps = Steps()
        let outcome = await recognizer().recognize(short, options: options, with: .scripted(main), other: { .scripted(spare) }, onStep: { await steps.note($0) })
        #expect(text(outcome)?.text == "Ersatz")
        #expect(await steps.seen == [.loading(main.id), .recognizing])
    }

    // MARK: time limits

    @Test func loadingGetsFiveMinutesAndRecognitionTwentySecondsAtLeast() async {
        let limits = LimitLog()
        let engine = ScriptedEngine(id: "main", state: .installed, script: [.text("Text")])
        _ = await run(short, .scripted(engine), sleep: limits.sleeper)
        #expect(await limits.seconds == [300, 20])
    }

    @Test func longAudioGetsTwiceItsLength() async {
        let limits = LimitLog()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("Text")])
        _ = await run(.tone(seconds: 80), .scripted(engine, longAudio: .native), sleep: limits.sleeper)
        #expect(await limits.seconds == [160])
    }

    @Test func aSlowEngineGetsTheTimeItsProfileAsksFor() async {
        let limits = LimitLog()
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("Text")])
        let candidate = EngineCandidate(engine: engine, profile: EngineProfile(id: engine.id, recognitionLimit: 60))
        _ = await run(short, candidate, sleep: limits.sleeper)
        #expect(await limits.seconds == [60])
    }

    @Test func oneTimeLimitCostsOnlyItsOwnSection() async {
        // No substitute: the section becomes a gap, the rest of the dictation is kept.
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Anfang."), .hang, .text("Ende.")])
        let outcome = await run(long, .scripted(main), sleep: shortLimits)
        #expect(text(outcome)?.text == "Anfang. *** Ende.")
        #expect(text(outcome)?.hasGaps == true)
        #expect(await main.requests.count == 3)
    }

    @Test func afterTwoTimeLimitsAnEngineIsNotAskedAgain() async {
        // A stuck engine costs two waits, not one per section.
        let main = ScriptedEngine(id: "main", state: .ready, script: [.hang, .hang, .text("nie")])
        #expect(await run(long, .scripted(main), sleep: shortLimits) == .failed(.recognitionTimedOut))
        #expect(await main.requests.count == 2)
    }

    @Test func afterATimeLimitTheSubstituteTakesTheSection() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Anfang."), .hang, .text("Ende.")])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Mitte.")])
        let outcome = await run(long, .scripted(main), substitute: .scripted(spare), sleep: shortLimits)
        #expect(text(outcome)?.text == "Anfang. Mitte. Ende.")
        #expect(text(outcome)?.engine == main.id)
        #expect(text(outcome)?.fallback == .init(substitute: spare.id, insteadOf: main.id, reason: .recognitionTimedOut))
        #expect(await main.requests.count == 3)
        #expect(await spare.requests.count == 1)
    }

    @Test func aStuckSubstituteIsNotAskedForEverySection() async {
        let failing = ScriptedEngine.Step.fail(.recognitionFailed(reason: "x"))
        let main = ScriptedEngine(id: "main", state: .ready, script: [failing, failing, failing])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.hang, .hang, .text("nie")])
        #expect(await run(long, .scripted(main), substitute: .scripted(spare), sleep: shortLimits) == .failed(.recognitionFailed))
        #expect(await spare.requests.count == 2)
    }

    @Test func aSubstituteThatCannotLoadIsTriedOnce() async {
        let failing = ScriptedEngine.Step.fail(.recognitionFailed(reason: "x"))
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Anfang."), failing, failing])
        let spare = ScriptedEngine(id: "spare", state: .installed, loading: .fails)
        let outcome = await run(long, .scripted(main), substitute: .scripted(spare))
        #expect(text(outcome)?.text == "Anfang. *** ***")
        #expect(text(outcome)?.fallback == nil)
        #expect(await spare.loadCount == 1)
    }

    @Test func anEngineThatReportsCancelledByItselfHasJustFailed() async {
        // Nobody cancelled the dictation, so the text that exists is kept and the substitute is asked.
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Anfang."), .fail(.cancelled), .text("Ende.")])
        #expect(text(await run(long, .scripted(main)))?.text == "Anfang. *** Ende.")

        let again = ScriptedEngine(id: "main", state: .ready, script: [.fail(.cancelled)])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Ersatz")])
        #expect(text(await run(short, .scripted(again), substitute: .scripted(spare)))?.text == "Ersatz")
    }

    // MARK: sections

    @Test func noSectionIsLongerThanTheEngineTakesInOnePiece() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("eins"), .text("zwei"), .text("drei")])
        let candidate = EngineCandidate(engine: engine, profile: EngineProfile(id: engine.id, singleShotLimit: 15))
        let outcome = await run(.tone(seconds: 30), candidate)
        #expect(text(outcome)?.text == "eins zwei drei")
        #expect(await engine.requests.allSatisfy { $0.duration <= 15 })
    }

    @Test func punctuationIsDroppedOnlyWhereTheAudioWasCut() async {
        // First section keeps what the engine wrote; later sections lose a leading mark.
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("... und dann"), .text(", weiter"), .text("? Ende")])
        #expect(text(await run(long, .scripted(main)))?.text == "... und dann weiter Ende")

        // Audio in one piece: the segments of the engine stay as they are.
        var transcript = Transcript()
        transcript.segments = [
            TranscriptSegment(text: "Guten Morgen", start: 0, end: 1),
            TranscriptSegment(text: ", Herr Beispiel", start: 1, end: 2),
            TranscriptSegment(text: "?", start: 2, end: 3),
        ]
        #expect(transcript.text == "Guten Morgen , Herr Beispiel ?")
        Recognizer.dropLeadingPunctuation(&transcript)
        #expect(transcript.segments.map(\.text) == ["Guten Morgen", ", Herr Beispiel", "?"])
    }

    @Test(arguments: ["", ".", "…", " ? "])
    func silenceInOneSectionAndFailureInTheOthersIsAFailure(silence: String) async {
        // Engines often answer silence with a lone punctuation mark.
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text(silence), .fail(.recognitionFailed(reason: "x")), .fail(.recognitionFailed(reason: "y"))])
        #expect(await run(long, .scripted(main)) == .failed(.recognitionFailed))
    }

    @Test func silenceInEverySectionIsNoText() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text(""), .text(""), .text("")])
        #expect(await run(long, .scripted(main)) == .noText)
    }

    @Test func aFailingEngineIsReplacedOnce() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.fail(.recognitionFailed(reason: "x"))])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Ersatztext")])
        let asked = Asked()
        let outcome = await run(short, .scripted(main), substitute: .scripted(spare), asked: asked)
        #expect(outcome == .text(RecognizedText(
            text: "Ersatztext", engine: spare.id,
            fallback: .init(substitute: spare.id, insteadOf: main.id, reason: .recognitionFailed))))
        #expect(await asked.count == 1)
    }

    @Test func theSelectedEngineIsNotItsOwnSubstitute() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.fail(.recognitionFailed(reason: "x")), .text("zweiter Versuch")])
        #expect(await run(short, .scripted(main), substitute: .scripted(main)) == .failed(.recognitionFailed))
        #expect(await main.requests.count == 1)
    }

    @Test func cancellationInALaterSectionGivesNoResult() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Anfang."), .hang])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("nie")])
        let recognizer = recognizer()
        let options = options
        let clip = long
        let task = Task {
            await recognizer.recognize(clip, options: options, with: .scripted(main), other: { .scripted(spare) })
        }
        #expect(await eventually { await main.requests.count == 2 })
        task.cancel()
        #expect(await task.value == .failed(.cancelled))
        #expect(await spare.requests.isEmpty)
    }

    @Test func withoutASubstituteTheDictationFails() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.fail(.recognitionFailed(reason: "x"))])
        #expect(await run(short, .scripted(main)) == .failed(.recognitionFailed))
    }

    @Test func whenTheSubstituteFailsTooTheFirstReasonIsReported() async {
        let main = ScriptedEngine(id: "main", state: .installed, loading: .fails)
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.fail(.recognitionFailed(reason: "y"))])
        #expect(await run(short, .scripted(main), substitute: .scripted(spare)) == .failed(.loadFailed))
    }

    @Test func aHangingEngineRunsIntoItsLimit() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.hang])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Gerettet")])
        let outcome = await run(short, .scripted(main), substitute: .scripted(spare), sleep: shortLimits)
        #expect(text(outcome)?.fallback == .init(substitute: spare.id, insteadOf: main.id, reason: .recognitionTimedOut))
        #expect(text(outcome)?.text == "Gerettet")
    }

    @Test func aHangingLoadRunsIntoItsLimit() async {
        let main = ScriptedEngine(id: "main", state: .installed, loading: .hangs)
        #expect(await run(short, .scripted(main), sleep: shortLimits) == .failed(.loadTimedOut))
    }

    @Test func whenLoadingRunsIntoItsLimitTheSubstituteDeliversAndTheReasonIsNamed() async {
        // Only the limit for loading expires; recognition has all the time it wants.
        let onlyLoadingExpires: Sleeper = { limit in
            try await (limit == Recognizer().loadLimit ? shortLimits : noLimits)(limit)
        }
        let main = ScriptedEngine(id: "main", state: .installed, loading: .hangs, script: [.text("nie")])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Der Zug kommt gleich")])
        let asked = Asked()
        let outcome = await run(
            short, .scripted(main), substitute: .scripted(spare), sleep: onlyLoadingExpires, asked: asked)
        #expect(outcome == .text(RecognizedText(
            text: "Der Zug kommt gleich", engine: spare.id,
            fallback: .init(substitute: spare.id, insteadOf: main.id, reason: .loadTimedOut))))
        #expect(await asked.count == 1)
        #expect(await main.loadCount == 1)
        #expect(await engineWasNotAsked(main))
    }

    @Test(arguments: [
        (EngineReadiness.notInstalled, RecognitionFailure.engineNotInstalled),
        (.languageUnsupported, .languageUnsupported),
        (.unavailable(.modelDamaged), .loadFailed),
    ])
    func anEngineThatCannotStartIsNotCalled(state: EngineReadiness, failure: RecognitionFailure) async {
        let main = ScriptedEngine(id: "main", state: state)
        #expect(await run(short, .scripted(main)) == .failed(failure))
        #expect(await engineWasNotAsked(main))
    }

    func engineWasNotAsked(_ engine: ScriptedEngine) async -> Bool {
        await engine.requests.isEmpty
    }

    @Test(arguments: ["", "   ", ". ,", "…"])
    func emptyTextOrLonePunctuationIsNoText(result: String) async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text(result)])
        let asked = Asked()
        #expect(await run(short, .scripted(main), asked: asked) == .noText)
        // No text is not a failure: no other engine is tried.
        #expect(await asked.count == 0)
    }

    @Test func aWholeSentenceFromAVeryShortRecordingIsDiscarded() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Vielen Dank fürs Zuschauen und bis bald")])
        #expect(await run(.tone(seconds: 0.4), .scripted(main)) == .noText)
    }

    @Test func shortAudioGetsThePaddingOfTheEngine() async {
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("eins"), .text("zwei")])
        let candidate = EngineCandidate(engine: engine, profile: EngineProfile(id: engine.id, padding: 0.5))
        _ = await run(.tone(seconds: 2), candidate)
        _ = await run(.tone(seconds: 12), candidate)
        #expect(await engine.requests.map(\.duration) == [3, 12])
    }

    /// A long pause in a long recording leaves a section that holds nothing but room noise.
    /// Measured against itself, it would be speech from end to end.
    @Test func aSectionOfRoomNoiseIsMeasuredAgainstTheWholeRecording() async {
        func stretch(_ level: Float, seconds: Double) -> [Float] {
            [Float](repeating: level, count: AudioClip.sampleCount(for: seconds))
        }
        let clip = AudioClip(samples: stretch(0.3, seconds: 10) + stretch(0.005, seconds: 40) + stretch(0.3, seconds: 30))
        let id = EngineID(rawValue: "main")
        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("eins"), .text("zwei")])
        let outcome = await run(clip, EngineCandidate(engine: engine, profile: EngineProfile(id: id, maximumPause: 2)))

        // The part in the middle of the pause never reaches the engine.
        #expect(text(outcome)?.text == "eins zwei")
        let received = await engine.requests.map(\.duration)
        #expect(received.count == 2)
        // All the speech, and two seconds of the pause in each of the two parts with speech.
        #expect(abs(received.reduce(0, +) - 44) < 0.01)

        // Without the rule, an engine gets everything as it was recorded.
        let other = ScriptedEngine(id: "main", state: .ready, script: [.text("eins"), .text(""), .text("zwei")])
        _ = await run(clip, EngineCandidate(engine: other, profile: EngineProfile(id: id)))
        #expect(abs(await other.requests.map(\.duration).reduce(0, +) - 80) < 0.01)

        // A part of a recording that is handed over alone, with the loudest sample of the whole:
        // no text, and the engine is not even loaded for it.
        let unasked = ScriptedEngine(id: "main", state: .installed, script: [.text("nie")])
        let part = await recognizer().recognize(
            AudioClip(samples: stretch(0.005, seconds: 5)), loudest: 0.3, options: options,
            with: EngineCandidate(engine: unasked, profile: EngineProfile(id: id, maximumPause: 2)), other: { nil })
        #expect(part == .noText)
        #expect(await unasked.loadCount == 0)
        #expect(await unasked.requests.isEmpty)

        // The rule belongs to the engine that is asked: a substitute with it skips the pause as
        // well, when the selected engine has no such rule and fails.
        let failing = ScriptedEngine.Step.fail(.recognitionFailed(reason: "x"))
        let selected = ScriptedEngine(id: "main", state: .ready, script: [failing, failing, failing])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("eins"), .text("zwei")])
        let rescued = await run(
            clip, EngineCandidate(engine: selected, profile: EngineProfile(id: id)),
            substitute: EngineCandidate(
                engine: spare, profile: EngineProfile(id: EngineID(rawValue: "spare"), maximumPause: 2)))
        #expect(text(rescued)?.text == "eins zwei")
        #expect(abs(await spare.requests.map(\.duration).reduce(0, +) - 44) < 0.01)

        // A pause that was skipped is nothing the selected engine delivered: when it fails on all
        // the speech, the text counts as the substitute's.
        let broken = ScriptedEngine(id: "main", state: .ready, script: [failing, failing, failing])
        let helper = ScriptedEngine(id: "spare", state: .ready, script: [.text("eins"), .text("zwei")])
        let taken = await run(
            clip, EngineCandidate(engine: broken, profile: EngineProfile(id: id, maximumPause: 2)),
            substitute: EngineCandidate(engine: helper, profile: EngineProfile(id: EngineID(rawValue: "spare"))))
        #expect(text(taken)?.text == "eins zwei")
        #expect(text(taken)?.engine == EngineID(rawValue: "spare"))
        #expect(await helper.requests.count == 2)

        // Neither is an empty answer: the selected engine says nothing about the pause and fails
        // on the speech, so every word is the substitute's.
        let hollow = ScriptedEngine(id: "main", state: .ready, script: [failing, .text(""), failing])
        let wordy = ScriptedEngine(id: "spare", state: .ready, script: [.text("eins"), .text("zwei")])
        let mixed = await run(
            clip, EngineCandidate(engine: hollow, profile: EngineProfile(id: id)),
            substitute: EngineCandidate(engine: wordy, profile: EngineProfile(id: EngineID(rawValue: "spare"))))
        #expect(text(mixed)?.text == "eins zwei")
        #expect(text(mixed)?.engine == EngineID(rawValue: "spare"))

        // And the other way round: a substitute that answers without a word has not stepped in.
        let partly = ScriptedEngine(id: "main", state: .ready, script: [.text("eins"), failing])
        let mute = ScriptedEngine(id: "spare", state: .ready, script: [.text("")])
        let alone = await run(
            clip, EngineCandidate(engine: partly, profile: EngineProfile(id: id, maximumPause: 2)),
            substitute: EngineCandidate(engine: mute, profile: EngineProfile(id: EngineID(rawValue: "spare"))))
        #expect(text(alone)?.text == "eins")
        #expect(text(alone)?.engine == id)
        #expect(text(alone)?.fallback == nil)
        #expect(await mute.requests.count == 1)
    }

    @Test func longPausesAreShortenedOnlyWhenTheProfileAsksForIt() async {
        let level: Float = 0.3
        let speech = AudioClip(samples: [Float](repeating: level, count: AudioClip.sampleCount(for: 1)))
        let clip = AudioClip(samples: speech.samples + AudioClip.silence(seconds: 8).samples + speech.samples)
        let shortened = AudioClip(samples: speech.samples + AudioClip.silence(seconds: 2).samples + speech.samples)
        let id = EngineID(rawValue: "main")

        #expect(EngineProfile(id: id).prepared(clip) == clip)
        // Also without padding, and before it: the padding is not part of a pause.
        #expect(EngineProfile(id: id, maximumPause: 2).prepared(clip) == shortened)
        #expect(
            EngineProfile(id: id, padding: 0.5, maximumPause: 2).prepared(clip)
                == shortened.padded(leading: 0.5, trailing: 0.5))

        let engine = ScriptedEngine(id: "main", state: .ready, script: [.text("eins")])
        _ = await run(clip, EngineCandidate(engine: engine, profile: EngineProfile(id: id, maximumPause: 2)))
        #expect(await engine.requests.map(\.duration) == [4])
    }

    @Test func cancellationEndsRecognition() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.hang])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("nie")])
        let recognizer = recognizer()
        let options = options
        let clip = short
        let task = Task {
            await recognizer.recognize(clip, options: options, with: .scripted(main), other: { .scripted(spare) })
        }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        #expect(await task.value == .failed(.cancelled))
        #expect(await spare.requests.isEmpty)
    }

    // MARK: long audio

    @Test func longAudioIsRecognizedSectionBySection() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Erster Teil."), .text(", zweiter Teil."), .text("Dritter Teil.")])
        let outcome = await run(long, .scripted(main))
        #expect(text(outcome) == RecognizedText(text: "Erster Teil. zweiter Teil. Dritter Teil.", engine: main.id))
        let durations = await main.requests.map(\.duration)
        #expect(durations.count == 3)
        #expect(durations.allSatisfy { $0 <= 35 })
        #expect(abs(durations.reduce(0, +) - 80) < 0.001)
    }

    @Test func aFailedSectionGoesToTheSubstituteOnce() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Anfang."), .fail(.recognitionFailed(reason: "x")), .text("Ende.")])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Mitte.")])
        let asked = Asked()
        let outcome = await run(long, .scripted(main), substitute: .scripted(spare), asked: asked)
        #expect(text(outcome) == RecognizedText(
            text: "Anfang. Mitte. Ende.", engine: main.id,
            fallback: .init(substitute: spare.id, insteadOf: main.id, reason: .recognitionFailed)))
        #expect(await asked.count == 1)
        #expect(await spare.requests.count == 1)
    }

    @Test func aSectionNobodyRecognizesBecomesAGapAndTheRestStays() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Anfang."), .fail(.recognitionFailed(reason: "x")), .text("Ende.")])
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.fail(.recognitionFailed(reason: "y"))])
        let outcome = await run(long, .scripted(main), substitute: .scripted(spare))
        #expect(text(outcome)?.text == "Anfang. *** Ende.")
        #expect(text(outcome)?.hasGaps == true)
        #expect(text(outcome)?.fallback == nil)

        let alone = ScriptedEngine(id: "alone", state: .ready, script: [.fail(.recognitionFailed(reason: "x")), .text("Mitte."), .text("Ende.")])
        let second = await run(long, .scripted(alone))
        #expect(text(second)?.text == "*** Mitte. Ende.")
    }

    @Test func whenNoSectionIsRecognizedTheDictationFails() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.fail(.recognitionFailed(reason: "a")), .fail(.recognitionFailed(reason: "b")), .fail(.recognitionFailed(reason: "c"))])
        #expect(await run(long, .scripted(main)) == .failed(.recognitionFailed))
    }

    @Test func anEngineThatCannotLoadIsNotAskedForEverySection() async {
        let main = ScriptedEngine(id: "main", state: .installed, loading: .fails)
        let spare = ScriptedEngine(id: "spare", state: .ready, script: [.text("Eins."), .text("Zwei."), .text("Drei.")])
        let outcome = await run(long, .scripted(main), substitute: .scripted(spare))
        #expect(text(outcome) == RecognizedText(
            text: "Eins. Zwei. Drei.", engine: spare.id,
            fallback: .init(substitute: spare.id, insteadOf: main.id, reason: .loadFailed)))
        #expect(await main.loadCount == 1)
    }

    @Test func anEngineForLongAudioGetsItInOnePiece() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.text("Alles in einem Stück.")])
        let outcome = await run(long, .scripted(main, longAudio: .native))
        #expect(text(outcome)?.text == "Alles in einem Stück.")
        #expect(await main.requests.map(\.duration) == [80])
    }

    @Test func longAudioThatFailsInOnePieceIsRescuedInSections() async {
        let main = ScriptedEngine(id: "main", state: .ready, script: [.fail(.recognitionFailed(reason: "x")), .text("Eins."), .text("Zwei."), .text("Drei.")])
        let outcome = await run(long, .scripted(main, longAudio: .native))
        #expect(text(outcome) == RecognizedText(text: "Eins. Zwei. Drei.", engine: main.id))
        #expect(await main.requests.count == 4)
    }
}

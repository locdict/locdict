import Foundation

/// Finds out, again and again while the user is speaking, what has been said so far.
///
/// Every pass recognizes only the open end of the recording. Whatever is longer than the engine
/// takes in one piece is cut off at a pause, as in long dictations, recognized once and kept, so
/// a pass takes no longer late in a recording than early in it.
///
/// Passes happen only for a reason: after new speech, and once more when it has ended, because
/// the last word often settles only then. In a pause nothing is recognized, however long it is.
///
/// The text is for reading along. What gets inserted is recognized from the whole recording.
public struct LivePreview: Sendable {
    /// What came of one pass.
    public struct Pass: Sendable, Equatable {
        /// Everything said so far, as recognized. `nil`: what is on display stays as it is.
        public var text: String?
        /// The language the engine heard, if it reports one.
        public var language: SpeechLanguage?
        /// The user is pausing: no sentence is growing at the moment.
        public var isAtRest = false
        /// Whether the engine was asked at all, successfully or not.
        public var askedEngine = false
    }

    /// Audio counts as speech above the level at which recordings are cut. Deliberately not lower
    /// for quiet recordings: before the first word, room noise is all there is, and a speech
    /// model asked about room noise alone invents words (measured: 16 for 5 seconds). A recording
    /// that never gets this loud has no preview; its finished text is not affected.
    static let audibleLevel = AudioSplitter().silenceLevel
    /// The text is renewed this often, as long as the engine is fast enough.
    static let interval: TimeInterval = 1

    /// The sections that are cut off and will not be recognized again.
    private var frozen = Transcript()
    private var frozenSamples = 0
    /// Everything before this sample has been looked at.
    private var mark = 0
    private var loudest: Float = 0
    /// Speech was heard in the last pass, so one more is due even if nothing follows.
    private var oneMoreIsDue = false
    /// What was reported last.
    private var reported: Pass?

    public init() {}

    /// How long to wait after a pass that took `duration`. The engine is never busy for more than
    /// half of the time.
    public static func pause(after duration: TimeInterval) -> TimeInterval {
        max(interval - duration, duration)
    }

    /// One pass. Only an engine that is ready is used: a preview loads nothing, reports nothing
    /// and has no substitute. Once the task is cancelled, no further recognition begins.
    ///
    /// - Parameter audio: What the running recording holds from this sample on.
    @concurrent
    public mutating func pass(
        audio: @Sendable (_ sample: Int) async -> AudioClip,
        engine: EngineCandidate,
        options: TranscriptionOptions,
        recognizer: Recognizer
    ) async -> Pass {
        var pass = Pass()
        guard await engine.engine.readiness(for: options.language) == .ready else { return pass }

        let unseen = await audio(mark).samples
        guard hears(unseen[...]) || oneMoreIsDue else {
            mark += unseen.count
            return pass
        }

        var open = await audio(frozenSamples).samples[...]
        let end = frozenSamples + open.count
        // Less than before: the recording is over.
        guard end >= mark else { return pass }
        // Judged again, because the recording has gone on in the meantime.
        let spoken = hears(open.dropFirst(mark - frozenSamples))
        pass.isAtRest = !spoken
        // Whatever comes of this pass: without new speech there is no third attempt.
        oneMoreIsDue = spoken
        mark = end

        var splitter = recognizer.splitter
        splitter.maximumLength = min(splitter.maximumLength, engine.profile.singleShotLimit)
        // With the shortest allowed rest beyond the limit, the splitter may cut anywhere up to it.
        let wanted = AudioClip.sampleCount(for: splitter.maximumLength + splitter.minimumRest)
        while open.count >= wanted {
            let sections = splitter.sections(of: AudioClip(samples: Array(open.prefix(wanted))))
            guard let length = sections.first?.count else { break }
            let section = AudioClip(samples: Array(open.prefix(length)))
            let outcome = await recognize(section, engine, options, recognizer, &pass)
            if outcome == .failed(.cancelled) { return Pass(askedEngine: pass.askedEngine) }
            append(outcome, of: section, to: &frozen)
            open = open.dropFirst(length)
            frozenSamples += length
        }

        let rest = AudioClip(samples: Array(open))
        let outcome = await recognize(rest, engine, options, recognizer, &pass)
        if case .failed(let failure) = outcome {
            guard failure != .cancelled, pass.isAtRest, let reported else {
                return Pass(askedEngine: pass.askedEngine)
            }
            // The text stays, but nothing in it is growing any more.
            pass.text = reported.text
            pass.language = reported.language
        } else {
            var whole = frozen
            append(outcome, of: rest, to: &whole)
            // The preview begins with the first word.
            guard !whole.isEmpty || reported != nil else { return Pass(askedEngine: pass.askedEngine) }
            pass.text = whole.text
            pass.language = whole.language
        }
        reported = pass
        return pass
    }

    // MARK: - Recognition

    private func recognize(
        _ clip: AudioClip, _ engine: EngineCandidate, _ options: TranscriptionOptions,
        _ recognizer: Recognizer, _ pass: inout Pass
    ) async -> RecognitionOutcome {
        // Speech models invent words for silence, and nothing can be said in no time.
        guard clip.peak > Self.audibleLevel, clip.duration >= engine.profile.minimumDuration else {
            return .noText
        }
        guard !Task.isCancelled else { return .failed(.cancelled) }
        pass.askedEngine = true
        // Pauses are told by the loudest sample of the whole recording, as in the finished text.
        return await recognizer.recognize(clip, loudest: loudest, options: options, with: engine, other: { nil })
    }

    /// Appends what was recognized in the audio that follows the frozen sections.
    private func append(_ outcome: RecognitionOutcome, of clip: AudioClip, to whole: inout Transcript) {
        let offset = Double(frozenSamples) / AudioClip.sampleRate
        switch outcome {
        case .text(let recognized):
            var transcript = Transcript(
                text: recognized.text, duration: clip.duration, language: recognized.language)
            // As in a long dictation: a cut in a running sentence may leave punctuation behind.
            if frozenSamples > 0 { Recognizer.dropLeadingPunctuation(&transcript) }
            whole.append(transcript, offset: offset)
        case .noText:
            break
        case .failed:
            whole.segments.append(.gap(start: offset, end: offset + clip.duration))
        }
    }

    // MARK: - Loudness

    /// Whether there is speech in `samples`, which are new.
    private mutating func hears(_ samples: ArraySlice<Float>) -> Bool {
        let peak = Self.peak(of: samples)
        loudest = max(loudest, peak)
        return peak > Self.audibleLevel
    }

    private static func peak(of samples: ArraySlice<Float>) -> Float {
        var peak: Float = 0
        for sample in samples { peak = max(peak, abs(sample)) }
        return peak
    }
}

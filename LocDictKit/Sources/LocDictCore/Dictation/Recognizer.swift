import Foundation

/// An engine together with how it wants its audio prepared.
public struct EngineCandidate: Sendable {
    public var engine: any SpeechEngine
    public var profile: EngineProfile

    public init(engine: any SpeechEngine, profile: EngineProfile) {
        self.engine = engine
        self.profile = profile
    }

    public var id: EngineID { engine.id }
}

/// Turns the audio of one dictation into text and deals with everything that can go wrong on
/// the way: an engine that is still loading, fails, or hangs; audio that is too long for one
/// piece; text that is only noise.
///
/// The rules:
/// - An engine that is installed but not in memory is loaded first, within `loadLimit`.
/// - Every recognition has a time limit that grows with the length of the audio.
/// - Audio up to the engine's single-shot limit: if the selected engine fails, one other engine
///   that is ready gets one try.
/// - Longer audio is recognized section by section. A section that fails goes to the other
///   engine once; if that fails too, the section becomes "***" and the rest is kept.
/// - Only if nothing at all could be recognized, the dictation has failed.
/// - An engine that ran into a time limit twice is not asked again for this dictation: it is
///   taken to be stuck, and every further section would only wait for the limit once more.
/// - Cancelling the task that runs `recognize` means the caller no longer wants the text: there
///   is no result at all then. An engine that reports "cancelled" by itself has simply failed.
public struct Recognizer: Sendable {
    /// Loading an engine into memory may take this long.
    public var loadLimit: TimeInterval
    /// Every recognition gets the time its engine profile asks for, and at least this many
    /// seconds per second of audio.
    public var recognitionLimitPerAudioSecond: Double
    public var splitter: AudioSplitter
    private let sleep: Sleeper

    public init(
        loadLimit: TimeInterval = 300,
        recognitionLimitPerAudioSecond: Double = 2,
        splitter: AudioSplitter = AudioSplitter(),
        sleep: @escaping Sleeper = realSleep
    ) {
        self.loadLimit = loadLimit
        self.recognitionLimitPerAudioSecond = recognitionLimitPerAudioSecond
        self.splitter = splitter
        self.sleep = sleep
    }

    /// - Parameters:
    ///   - loudest: The loudest sample of the recording, if `clip` is only a part of it.
    ///   - other: Asked at most once, and only when the selected engine failed: another engine
    ///     that can take over right now, or `nil`.
    ///   - onStep: Called when an engine has to be loaded into memory first, and again when
    ///     that is over and recognition goes on.
    public func recognize(
        _ clip: AudioClip,
        loudest: Float? = nil,
        options: TranscriptionOptions,
        with selected: EngineCandidate,
        other: @escaping @Sendable () async -> EngineCandidate?,
        onStep: @escaping @Sendable (RecognitionStep) async -> Void = { _ in }
    ) async -> RecognitionOutcome {
        let fitsInOnePiece = clip.duration <= selected.profile.singleShotLimit
        // What counts as a pause is measured against everything that was recorded, because a part
        // of a long recording may hold nothing but room noise. Such a part is not recognized at
        // all: shortened, it would still be only a pause, and speech models invent words for those.
        // Looked for once, whoever is selected: a substitute may be the one that needs it.
        let loudest = loudest ?? clip.peak
        if Self.isOnlyPause(clip, for: selected, loudest: loudest) { return .noText }
        var selectedStanding = Standing()
        var firstFailure: RecognitionFailure?

        // "Another engine" must really be another one.
        let substituteEngine: @Sendable () async -> EngineCandidate? = {
            guard let candidate = await other(), candidate.id != selected.id else { return nil }
            return candidate
        }

        if fitsInOnePiece || selected.profile.longAudio == .native {
            switch await attempt(selected, clip, loudest, options, onStep) {
            case .success(let transcript):
                return outcome(transcript, clip: clip, engine: selected.id, fallback: nil)
            case .failure(.cancelled):
                return .failed(.cancelled)
            case .failure(let failure):
                if fitsInOnePiece {
                    guard let substitute = await substituteEngine() else { return .failed(failure) }
                    switch await attempt(substitute, clip, loudest, options, onStep) {
                    case .success(let transcript):
                        return outcome(
                            transcript, clip: clip, engine: substitute.id,
                            fallback: .init(substitute: substitute.id, insteadOf: selected.id, reason: failure))
                    case .failure(.cancelled):
                        return .failed(.cancelled)
                    case .failure:
                        return .failed(failure)
                    }
                }
                // Long audio failed in one piece: rescue it section by section.
                firstFailure = failure
                selectedStanding.note(failure)
            }
        }

        // No section is longer than the selected engine takes in one piece.
        var splitter = splitter
        splitter.maximumLength = min(splitter.maximumLength, selected.profile.singleShotLimit)

        var whole = Transcript()
        var substitute: EngineCandidate?
        var substituteStanding = Standing()
        var askedForSubstitute = false
        var selectedDelivered = false
        var substituteDelivered = false

        for range in splitter.sections(of: clip) {
            let section = AudioClip(samples: Array(clip.samples[range]))
            if Self.isOnlyPause(section, for: selected, loudest: loudest) { continue }
            let offset = Double(range.lowerBound) / AudioClip.sampleRate
            var result: Transcript?

            if selectedStanding.usable {
                switch await attempt(selected, section, loudest, options, onStep) {
                case .success(let transcript):
                    result = transcript
                    // An empty answer is no delivery: the words may all be the substitute's.
                    if Self.hasWords(transcript) { selectedDelivered = true }
                case .failure(.cancelled):
                    return .failed(.cancelled)
                case .failure(let failure):
                    firstFailure = firstFailure ?? failure
                    selectedStanding.note(failure)
                }
            }
            if result == nil {
                if !askedForSubstitute {
                    substitute = await substituteEngine()
                    askedForSubstitute = true
                }
                // The rule belongs to the engine that is asked, whoever was selected.
                if let substitute, Self.isOnlyPause(section, for: substitute, loudest: loudest) { continue }
                if let substitute, substituteStanding.usable {
                    switch await attempt(substitute, section, loudest, options, onStep) {
                    case .success(let transcript):
                        result = transcript
                        if Self.hasWords(transcript) { substituteDelivered = true }
                    case .failure(.cancelled):
                        return .failed(.cancelled)
                    case .failure(let failure):
                        substituteStanding.note(failure)
                    }
                }
            }

            if var result {
                // A section cut out of a running sentence may start with punctuation left over
                // from the cut. The first section starts where the speaker started.
                if range.lowerBound > 0 { Self.dropLeadingPunctuation(&result) }
                whole.append(result, offset: offset)
            } else {
                whole.segments.append(.gap(start: offset, end: offset + section.duration))
            }
        }

        // Sections that nobody could recognize, and no word from the others: that is a failure
        // with a reason, not silence.
        if !Self.hasWords(whole), whole.hasGaps {
            return .failed(firstFailure ?? .recognitionFailed)
        }
        guard let substitute, substituteDelivered else {
            return outcome(whole, clip: clip, engine: selected.id, fallback: nil)
        }
        return outcome(
            whole, clip: clip,
            engine: selectedDelivered ? selected.id : substitute.id,
            fallback: .init(substitute: substitute.id, insteadOf: selected.id, reason: firstFailure ?? .recognitionFailed))
    }

    private static func hasWords(_ transcript: Transcript) -> Bool {
        transcript.segments.contains { segment in
            !segment.isGap && segment.text.contains { $0.isLetter || $0.isNumber }
        }
    }

    /// Whether an engine that shortens pauses would find nothing but a pause in `part`.
    private static func isOnlyPause(_ part: AudioClip, for candidate: EngineCandidate, loudest: Float) -> Bool {
        candidate.profile.maximumPause != nil && part.peak <= AudioClip.pauseLevel(loudest: loudest)
    }

    /// Whether an engine is still worth asking in this dictation.
    public struct Standing: Sendable {
        public private(set) var usable = true
        private var timeouts = 0

        public init() {}

        public mutating func note(_ failure: RecognitionFailure) {
            if failure == .recognitionTimedOut { timeouts += 1 }
            // One time limit can be bad luck with one section. After the second the engine is
            // taken to be stuck; asking again would only wait for the limit once more.
            if failure.makesEngineUnusable || timeouts >= 2 { usable = false }
        }
    }

    // MARK: - One attempt

    private func attempt(
        _ candidate: EngineCandidate,
        _ clip: AudioClip,
        _ loudest: Float,
        _ options: TranscriptionOptions,
        _ onStep: @escaping @Sendable (RecognitionStep) async -> Void
    ) async -> Result<Transcript, RecognitionFailure> {
        let engine = candidate.engine
        switch await engine.readiness(for: options.language) {
        case .ready:
            break
        case .installed:
            await onStep(.loading(engine.id))
            do {
                try await withDeadline(seconds: loadLimit, sleep: sleep) { try await engine.load() }
            } catch {
                await onStep(.recognizing)
                if Task.isCancelled { return .failure(.cancelled) }
                return .failure(Self.failure(for: error, timedOut: .loadTimedOut, otherwise: .loadFailed))
            }
            await onStep(.recognizing)
        case .notInstalled:
            return .failure(.engineNotInstalled)
        case .languageUnsupported:
            return .failure(.languageUnsupported)
        case .unavailable:
            return .failure(.loadFailed)
        }

        let prepared = candidate.profile.prepared(clip, loudest: loudest)
        let limit = max(candidate.profile.recognitionLimit, recognitionLimitPerAudioSecond * clip.duration)
        // Cancelled while the engine was asked whether it is ready: it is not asked for text any
        // more. Whoever comes next would have to wait for it.
        if Task.isCancelled { return .failure(.cancelled) }
        do {
            let transcript = try await withDeadline(seconds: limit, sleep: sleep) {
                try Task.checkCancellation()
                return try await engine.transcribe(prepared, options: options)
            }
            return .success(transcript)
        } catch {
            // A cancelled dictation ends as cancelled, whatever the engine reported while stopping.
            if Task.isCancelled { return .failure(.cancelled) }
            return .failure(Self.failure(for: error, timedOut: .recognitionTimedOut, otherwise: .recognitionFailed))
        }
    }

    private static func failure(
        for error: any Error, timedOut: RecognitionFailure, otherwise: RecognitionFailure
    ) -> RecognitionFailure {
        switch error {
        case is DeadlineExceeded: timedOut
        case EngineError.notInstalled: .engineNotInstalled
        case EngineError.languageUnsupported: .languageUnsupported
        case EngineError.loadFailed: .loadFailed
        default: otherwise
        }
    }

    // MARK: - Result

    private func outcome(
        _ transcript: Transcript, clip: AudioClip, engine: EngineID, fallback: RecognizedText.Fallback?
    ) -> RecognitionOutcome {
        let text = transcript.text
        // Discarded noise does not count as text. The length is that of the recording itself.
        guard PlausibilityFilter.isPlausible(text: text, audioDuration: clip.duration) else { return .noText }
        return .text(RecognizedText(
            text: text, language: transcript.language, engine: engine,
            fallback: fallback, hasGaps: transcript.hasGaps))
    }

    /// Removes punctuation at the very start of a section's text.
    public static func dropLeadingPunctuation(_ transcript: inout Transcript) {
        guard let index = transcript.segments.firstIndex(where: {
            !$0.isGap && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return }
        var text = transcript.segments[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, ",.;:!?".contains(first) {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        transcript.segments[index].text = text
    }
}

/// What the recognizer is doing, for the display.
public enum RecognitionStep: Sendable, Equatable {
    /// The engine is being loaded into memory first.
    case loading(EngineID)
    case recognizing
}

extension RecognitionFailure {
    /// After these failures there is no point in asking the same engine again for the next section.
    var makesEngineUnusable: Bool {
        switch self {
        case .engineNotInstalled, .languageUnsupported, .loadFailed, .loadTimedOut: true
        case .recognitionFailed, .recognitionTimedOut, .cancelled: false
        }
    }
}

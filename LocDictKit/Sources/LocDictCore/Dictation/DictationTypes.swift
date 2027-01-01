import Foundation

/// Number of one dictation. Every result carries it, so a late result of an abandoned
/// dictation can never affect a newer one.
public struct RunID: Hashable, Sendable, CustomStringConvertible {
    public var number: Int

    public init(_ number: Int) {
        self.number = number
    }

    public var description: String { "#\(number)" }
}

/// How the trigger key controls a dictation.
public enum TriggerMode: String, Sendable, Codable, CaseIterable {
    /// Record while the key is held.
    case hold
    /// First press starts, second press stops.
    case toggle
}

/// What the app is doing, for the status display.
public enum DictationPhase: Sendable, Equatable {
    case idle
    /// The microphone is being opened.
    case opening
    case recording
    /// The microphone is being closed and the audio collected.
    case finishing
    case recognizing
    /// The engine is still being loaded into memory; recognition follows.
    case loadingEngine(EngineID)
    case processing
    case inserting
}

/// How a speech engine wants its audio prepared. Part of the model catalog.
public struct EngineProfile: Sendable, Equatable {
    /// How long audio is handled.
    public enum LongAudio: Sendable, Equatable {
        /// The engine takes long audio in one piece. If that fails, the audio is split and retried.
        case native
        /// Audio longer than `singleShotLimit` is always split at pauses first.
        case split
    }

    public var id: EngineID
    /// Keep recording this long after the key was released (catches the last syllable).
    public var tailRecording: TimeInterval
    /// Silence added before and after short recordings.
    public var padding: TimeInterval
    /// Padding is added only to recordings whose length lies in this range.
    public var paddingRange: ClosedRange<TimeInterval>
    /// Recordings shorter than this give no text.
    public var minimumDuration: TimeInterval
    /// Longest audio that is recognized in one piece.
    public var singleShotLimit: TimeInterval
    public var longAudio: LongAudio
    /// A recognition gets at least this long before it counts as hanging.
    public var recognitionLimit: TimeInterval
    /// Pauses longer than this are cut down to this length before recognition. `nil`: the audio
    /// stays as it is.
    ///
    /// This is a rule about loudness that decides over the finished text, so it is set only for
    /// engines that were measured to invent words in long pauses with room noise: all three models
    /// that are downloaded did, once a part of the recording held nothing but a pause. The
    /// threshold is relative to the loudest sample, so that quiet recordings lose no speech (see
    /// `AudioClip.pauseLevel`). Its limit: room noise above 8 % of the loudest speech is no pause,
    /// and a recording without any speech has nothing to be measured against.
    public var maximumPause: TimeInterval?

    public init(
        id: EngineID,
        tailRecording: TimeInterval = 0,
        padding: TimeInterval = 0,
        paddingRange: ClosedRange<TimeInterval> = 0.1...10,
        minimumDuration: TimeInterval = 0.3,
        singleShotLimit: TimeInterval = 35,
        longAudio: LongAudio = .split,
        recognitionLimit: TimeInterval = 20,
        maximumPause: TimeInterval? = nil
    ) {
        self.id = id
        self.tailRecording = tailRecording
        self.padding = padding
        self.paddingRange = paddingRange
        self.minimumDuration = minimumDuration
        self.singleShotLimit = singleShotLimit
        self.longAudio = longAudio
        self.recognitionLimit = recognitionLimit
        self.maximumPause = maximumPause
    }

    /// The clip as the engine should receive it.
    ///
    /// - Parameter loudest: The loudest sample of the whole recording, if `clip` is a part of it.
    public func prepared(_ clip: AudioClip, loudest: Float? = nil) -> AudioClip {
        let clip = maximumPause.map { clip.shorteningPauses(longerThan: $0, loudest: loudest) } ?? clip
        guard padding > 0, paddingRange.contains(clip.duration) else { return clip }
        return clip.padded(leading: padding, trailing: padding)
    }
}

/// Why the microphone could not be used.
public enum CaptureError: Error, Sendable, Equatable {
    case noMicrophone
    case notPermitted
    /// The audio system did not answer in time.
    case noAnswer
    case failed
}

/// Why a recording ended without the user stopping it.
public enum CaptureEndReason: Sendable, Equatable {
    case deviceLost
    case limitReached
}

/// Why recognition used another engine or gave up.
public enum RecognitionFailure: Error, Sendable, Equatable {
    case engineNotInstalled
    case languageUnsupported
    case loadFailed
    /// Loading took longer than allowed.
    case loadTimedOut
    case recognitionFailed
    /// Recognition took longer than allowed.
    case recognitionTimedOut
    case cancelled
}

/// The result of recognizing one dictation.
public enum RecognitionOutcome: Sendable, Equatable {
    case text(RecognizedText)
    /// Nothing usable was recognized: silence, or noise that was discarded.
    case noText
    /// No engine could recognize the audio.
    case failed(RecognitionFailure)
}

public struct RecognizedText: Sendable, Equatable {
    public var text: String
    public var language: SpeechLanguage?
    /// The engine that produced the text. For a long dictation the selected engine, unless
    /// all the words came from the substitute.
    public var engine: EngineID
    /// Set when another engine than the selected one contributed words, at least for a part.
    public var fallback: Fallback?
    /// `true` when a stretch of a long dictation could not be recognized and was replaced by "***".
    public var hasGaps: Bool

    public struct Fallback: Sendable, Equatable {
        /// The engine that stepped in.
        public var substitute: EngineID
        /// The selected engine that failed.
        public var insteadOf: EngineID
        public var reason: RecognitionFailure

        public init(substitute: EngineID, insteadOf: EngineID, reason: RecognitionFailure) {
            self.substitute = substitute
            self.insteadOf = insteadOf
            self.reason = reason
        }
    }

    public init(text: String, language: SpeechLanguage? = nil, engine: EngineID, fallback: Fallback? = nil, hasGaps: Bool = false) {
        self.text = text
        self.language = language
        self.engine = engine
        self.fallback = fallback
        self.hasGaps = hasGaps
    }
}

/// Where the text of a dictation ended up.
public enum DeliveryOutcome: Sendable, Equatable {
    /// The text was inserted at the cursor.
    case inserted
    /// The text is on the clipboard, ready for ⌘V.
    case onClipboard(ClipboardReason)
    /// The text could neither be inserted nor put on the clipboard. It is lost.
    case notDelivered
}

public enum ClipboardReason: Sendable, Equatable {
    case permissionMissing
    /// The app the dictation was meant for is no longer running.
    case targetGone
    /// The app the dictation was meant for did not come to the front in time.
    case targetNotReachable
    /// The cursor is in a different field than when the dictation ended.
    case fieldChanged
    /// The target app refused the insertion.
    case insertionRejected
}

/// Something the user should be told. Carries no dictated text.
public enum Notice: Sendable, Equatable {
    /// A new dictation was started while the previous one was still being processed.
    case busy
    /// No engine is installed; the user needs to download a model first.
    case noEngineInstalled
    case microphoneUnavailable(CaptureError)
    /// The key was released before the microphone was running.
    case stoppedBeforeRecording
    case recordingEndedEarly(CaptureEndReason)
    case noTextRecognized
    case usedOtherEngine(used: EngineID, insteadOf: EngineID, reason: RecognitionFailure)
    /// A part of a long dictation is missing and marked with "***".
    case incomplete
    case dictationFailed(RecognitionFailure)
    case textOnClipboard(ClipboardReason)
    /// The text could neither be inserted nor put on the clipboard.
    case textLost
    /// The user asked for the text of the latest dictation again, and it is on the clipboard now.
    case lastTextCopied
    /// The user asked for it, and the clipboard could not be written.
    case clipboardUnavailable
}

/// How one dictation ended. Contains figures only, never text; safe to log and to count.
public struct RunSummary: Sendable, Equatable {
    public enum Ending: Sendable, Equatable {
        case inserted
        case onClipboard(ClipboardReason)
        /// Recognized, but neither inserted nor put on the clipboard.
        case textLost
        case noText
        case failed(RecognitionFailure)
        case microphoneUnavailable(CaptureError)
        case stoppedBeforeRecording
    }

    public var run: RunID
    public var ending: Ending
    /// Length of the recording in seconds, without padding.
    public var audioDuration: TimeInterval
    public var engine: EngineID?
    public var usedFallback: Bool
    public var hasGaps: Bool

    public init(run: RunID, ending: Ending, audioDuration: TimeInterval = 0, engine: EngineID? = nil, usedFallback: Bool = false, hasGaps: Bool = false) {
        self.run = run
        self.ending = ending
        self.audioDuration = audioDuration
        self.engine = engine
        self.usedFallback = usedFallback
        self.hasGaps = hasGaps
    }
}

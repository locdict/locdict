/// Decides when a dictation is accompanied by a sound and when the speakers are silent, as a
/// state machine without side effects.
///
/// `handle(_:)` takes an event and returns what is to be done, in this order. Whoever drives it
/// owns the clock, the sounds and the speakers, and reports back. So the order, which is the
/// delicate part, can be tested without a sound being heard.
///
/// A dictation from start to end: start sound, speakers silent, speakers back, stop sound.
public struct SoundCues: Sendable, Equatable {
    /// What is waited for. At most one of them at a time.
    public enum TimerID: Sendable, Equatable {
        /// From the start of the recording to the start sound.
        case startSound
        /// From the start sound to silent speakers.
        case mute
    }

    public enum Event: Sendable, Equatable {
        /// `sounds` and `muting` are the user's settings at this moment. What they are when the
        /// recording starts counts for its start sound and for muting.
        case phaseChanged(DictationPhase, sounds: Bool, muting: Bool)
        case timerFired(TimerID)
        /// Whether the start sound could be played.
        case startSoundPlayed(Bool)
        /// The answer to `restoreSpeakers`, with its values. `sounds` is the setting at this moment.
        case speakersRestored(dictation: Int, afterStartSound: Bool, sounds: Bool)
    }

    public enum Effect: Sendable, Equatable {
        case startTimer(TimerID)
        case cancelTimer
        /// Answer: `startSoundPlayed`, before the next effect is carried out.
        case playStartSound
        case muteSpeakers
        /// Does nothing when nothing was muted. Answer: `speakersRestored`. The values belong to
        /// the dictation that ends here: the next one may have begun when the answer comes.
        case restoreSpeakers(dictation: Int, afterStartSound: Bool)
        case playStopSound
    }

    private var isRecording = false
    /// Counts the dictations, from the moment the microphone is asked to open.
    private var dictation = 0
    private var isOpening = false
    private var timer: TimerID?
    private var sounds = false
    private var muting = false
    /// Whether this dictation began with its start sound. Only then does it end with the stop sound.
    private var soundedStart = false

    public init() {}

    public mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case .phaseChanged(let phase, let sounds, let muting):
            return phaseChanged(to: phase, sounds: sounds, muting: muting)
        case .timerFired(let fired):
            // Cancelled in the meantime.
            guard timer == fired else { return [] }
            return timerFired(fired)
        case .startSoundPlayed(let played):
            soundedStart = played
            return []
        case .speakersRestored(let ended, let afterStartSound, let sounds):
            // A stop sound belongs to its dictation. Once the next one has begun, even if its
            // microphone is only opening, the sound would fall into that one.
            return afterStartSound && sounds && ended == dictation ? [.playStopSound] : []
        }
    }

    private mutating func phaseChanged(to phase: DictationPhase, sounds: Bool, muting: Bool) -> [Effect] {
        var effects: [Effect] = []
        // A new dictation begins when the microphone is asked to open, or at the latest with
        // its recording.
        if phase == .opening || (phase == .recording && !isRecording && !isOpening) { dictation += 1 }
        isOpening = phase == .opening
        // After the key is released nothing new begins: no start sound and no muting. A dictation
        // that was only a tap stays silent. What is muted already stays so until the end.
        if phase != .recording, timer != nil {
            timer = nil
            effects.append(.cancelTimer)
        }
        // "Finishing" still records: the key is released, the microphone stays open for the tail.
        let records = phase == .recording || (phase == .finishing && isRecording)
        guard records != isRecording else { return effects }
        isRecording = records
        if records {
            self.sounds = sounds
            self.muting = muting
            soundedStart = false
            timer = .startSound
            effects.append(.startTimer(.startSound))
        } else {
            // Always, whatever the setting says now: it may have been switched off meanwhile.
            effects.append(.restoreSpeakers(dictation: dictation, afterStartSound: soundedStart))
        }
        return effects
    }

    private mutating func timerFired(_ fired: TimerID) -> [Effect] {
        switch fired {
        case .startSound:
            timer = muting ? .mute : nil
            return (sounds ? [.playStartSound] : []) + (muting ? [.startTimer(.mute)] : [])
        case .mute:
            timer = nil
            return [.muteSpeakers]
        }
    }
}

import AppKit
import LocDictAudio
import LocDictCore

/// What the Mac lets hear around a dictation: the two signal sounds, and silence from the
/// speakers while the microphone is open, if the user wants that.
///
/// Order matters. At the start: the start sound first, then the speakers go silent. At the end:
/// only when the microphone is closed do the speakers come back, and then the stop sound: some
/// models record a moment longer than the key is held, and neither music nor the stop sound
/// belongs into that. Muting and restoring run strictly one after the other, so a restore can
/// never overtake its mute and leave the Mac silent.
///
/// `SoundCues` decides all of this. Here is only what it needs: the clock, the sounds, the speakers.
@MainActor
final class SoundPlayer {
    /// The start sound is quieter and comes a moment late, so that it is not the first thing in
    /// the recording.
    private static let startDelay = Duration.milliseconds(150)
    private static let startShare = 0.4
    /// After the start sound. Leaves room for it.
    private static let muteDelay = Duration.milliseconds(300)

    private let settings: () -> AppSettings
    private let muter: OutputMuter
    private var cues = SoundCues()
    /// The timer of `cues`: for the start sound, then for muting.
    private var pendingStart: Task<Void, Never>?
    /// Kept until the next sound: a sound nobody holds may stop before it was heard.
    private var sound: NSSound?
    private var speakerWork: Task<Void, Never>?

    init(muter: OutputMuter, settings: @escaping () -> AppSettings) {
        self.muter = muter
        self.settings = settings
    }

    func phaseChanged(to phase: DictationPhase) {
        let now = settings()
        handle(.phaseChanged(phase, sounds: now.soundsEnabled, muting: now.muteOutputWhileDictating))
    }

    private func handle(_ event: SoundCues.Event) {
        for effect in cues.handle(event) { perform(effect) }
    }

    private func perform(_ effect: SoundCues.Effect) {
        switch effect {
        case .startTimer(let timer):
            pendingStart = Task {
                try? await Task.sleep(for: timer == .startSound ? Self.startDelay : Self.muteDelay)
                guard !Task.isCancelled else { return }
                handle(.timerFired(timer))
            }
        case .cancelTimer:
            pendingStart?.cancel()
        case .playStartSound:
            handle(.startSoundPlayed(play("Pop", share: Self.startShare)))
        case .muteSpeakers:
            queue { [muter] in await muter.mute() }
        case .restoreSpeakers(let dictation, let afterStartSound):
            queue { [muter, weak self] in
                await muter.restore()
                guard let self else { return }
                self.handle(.speakersRestored(
                    dictation: dictation, afterStartSound: afterStartSound, sounds: self.settings().soundsEnabled))
            }
        case .playStopSound:
            play("Tink", share: 1)
        }
    }

    /// Gives the speakers back and waits for it. For the moment the app quits.
    func restoreSpeakers() async {
        pendingStart?.cancel()
        queue { [muter] in await muter.restore() }
        await speakerWork?.value
    }

    /// For the settings: what the start sound sounds like at the volume that is set.
    func playSample() {
        play("Pop", share: 1)
    }

    private func queue(_ work: @escaping @MainActor () async -> Void) {
        let previous = speakerWork
        speakerWork = Task {
            await previous?.value
            await work()
        }
    }

    /// Whether the sound was started.
    @discardableResult
    private func play(_ name: NSSound.Name, share: Double) -> Bool {
        guard let next = NSSound(named: name)?.copy() as? NSSound else { return false }
        next.volume = Float(settings().soundVolume * share)
        sound?.stop()
        sound = next
        return next.play()
    }
}

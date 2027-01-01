import Testing
@testable import LocDictCore

@Suite struct SoundCuesTests {
    typealias Effect = SoundCues.Effect
    typealias Event = SoundCues.Event

    /// Feeds the events and returns the effects of all of them, in order.
    @discardableResult
    func feed(_ cues: inout SoundCues, _ events: Event...) -> [Effect] {
        events.flatMap { cues.handle($0) }
    }

    func phase(_ phase: DictationPhase, sounds: Bool = true, muting: Bool = true) -> Event {
        .phaseChanged(phase, sounds: sounds, muting: muting)
    }

    // MARK: a whole dictation

    @Test func aDictationSoundsFallsSilentComesBackAndSoundsAgain() {
        var cues = SoundCues()
        #expect(feed(&cues, phase(.opening)) == [])
        #expect(feed(&cues, phase(.recording)) == [.startTimer(.startSound)])
        #expect(feed(&cues, .timerFired(.startSound)) == [.playStartSound, .startTimer(.mute)])
        #expect(feed(&cues, .startSoundPlayed(true)) == [])
        #expect(feed(&cues, .timerFired(.mute)) == [.muteSpeakers])
        #expect(feed(&cues, phase(.finishing)) == [])
        #expect(feed(&cues, phase(.recognizing)) == [.restoreSpeakers(dictation: 1, afterStartSound: true)])
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: true, sounds: true)) == [.playStopSound])
        #expect(feed(&cues, phase(.processing), phase(.inserting), phase(.idle)) == [])
    }

    @Test func withoutSoundsTheSpeakersStillFallSilentAndComeBack() {
        var cues = SoundCues()
        let effects = feed(
            &cues, phase(.recording, sounds: false), .timerFired(.startSound), .timerFired(.mute),
            phase(.finishing, sounds: false), phase(.recognizing, sounds: false),
            .speakersRestored(dictation: 1, afterStartSound: false, sounds: false))
        #expect(effects == [
            .startTimer(.startSound), .startTimer(.mute), .muteSpeakers, .restoreSpeakers(dictation: 1, afterStartSound: false),
        ])
    }

    @Test func withoutMutingOnlyTheSoundsArePlayed() {
        var cues = SoundCues()
        let effects = feed(
            &cues, phase(.recording, muting: false), .timerFired(.startSound), .startSoundPlayed(true),
            phase(.finishing, muting: false), phase(.recognizing, muting: false),
            .speakersRestored(dictation: 1, afterStartSound: true, sounds: true))
        #expect(effects == [
            .startTimer(.startSound), .playStartSound, .restoreSpeakers(dictation: 1, afterStartSound: true), .playStopSound,
        ])
    }

    @Test func aRecordingThatEndsWithoutFinishingIsTreatedTheSame() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(true))
        #expect(feed(&cues, phase(.idle)) == [.cancelTimer, .restoreSpeakers(dictation: 1, afterStartSound: true)])
    }

    @Test func aDictationThatNeverRecordedChangesNothing() {
        var cues = SoundCues()
        #expect(feed(&cues, phase(.opening), phase(.idle)) == [])
        #expect(feed(&cues, phase(.opening), phase(.finishing), phase(.idle)) == [])
    }

    // MARK: releasing the key

    @Test func aTapStaysSilentButTheSpeakersAreRestoredAnyway() {
        var cues = SoundCues()
        feed(&cues, phase(.recording))
        #expect(feed(&cues, phase(.finishing)) == [.cancelTimer])
        // A timer that was on its way already comes too late.
        #expect(feed(&cues, .timerFired(.startSound)) == [])
        #expect(feed(&cues, phase(.recognizing)) == [.restoreSpeakers(dictation: 1, afterStartSound: false)])
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: false, sounds: true)) == [])
    }

    @Test func releasingAfterTheStartSoundPreventsMutingButKeepsTheStopSound() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(true))
        #expect(feed(&cues, phase(.finishing)) == [.cancelTimer])
        #expect(feed(&cues, .timerFired(.mute)) == [])
        #expect(feed(&cues, phase(.recognizing)) == [.restoreSpeakers(dictation: 1, afterStartSound: true)])
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: true, sounds: true)) == [.playStopSound])
    }

    @Test func whatIsMutedStaysMutedUntilTheMicrophoneIsClosed() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(true), .timerFired(.mute))
        #expect(feed(&cues, phase(.finishing)) == [])
        #expect(feed(&cues, phase(.recognizing)) == [.restoreSpeakers(dictation: 1, afterStartSound: true)])
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: true, sounds: true)) == [.playStopSound])
    }

    // MARK: the stop sound

    @Test func aStartSoundThatCouldNotBePlayedMeansNoStopSound() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(false), .timerFired(.mute))
        #expect(feed(&cues, phase(.finishing), phase(.recognizing)) == [.restoreSpeakers(dictation: 1, afterStartSound: false)])
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: false, sounds: true)) == [])
    }

    @Test func theStopSoundDoesNotReachIntoTheNextRecording() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(true), .timerFired(.mute))
        feed(&cues, phase(.finishing), phase(.recognizing), phase(.idle), phase(.opening))
        #expect(feed(&cues, phase(.recording)) == [.startTimer(.startSound)])
        // Only now are the speakers back from the first dictation.
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: true, sounds: true)) == [])
        // The second one is complete in itself.
        #expect(feed(&cues, .timerFired(.startSound)) == [.playStartSound, .startTimer(.mute)])
    }

    /// The speakers of the first dictation come back while the microphone of the second is
    /// only opening: its stop sound would be the first thing in the new recording.
    @Test func theStopSoundDoesNotReachIntoADictationThatIsOpening() {
        var cues = SoundCues()
        feed(&cues, phase(.opening), phase(.recording), .timerFired(.startSound), .startSoundPlayed(true))
        #expect(feed(&cues, phase(.finishing), phase(.recognizing)) == [
            .cancelTimer, .restoreSpeakers(dictation: 1, afterStartSound: true),
        ])
        feed(&cues, phase(.idle), phase(.opening))
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: true, sounds: true)) == [])
    }

    /// A tap follows a dictation and is over before the speakers of the dictation are back.
    /// The late answer no longer brings a stop sound: it would sound after the tap.
    @Test func aLateStopSoundIsNotPlayedAfterTheNextDictationEither() {
        var cues = SoundCues()
        feed(&cues, phase(.opening), phase(.recording), .timerFired(.startSound), .startSoundPlayed(true))
        feed(&cues, phase(.finishing), phase(.idle))
        let tap = feed(&cues, phase(.opening), phase(.recording), phase(.finishing), phase(.idle))
        #expect(tap == [.startTimer(.startSound), .cancelTimer, .restoreSpeakers(dictation: 2, afterStartSound: false)])
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: true, sounds: true)) == [])
        #expect(feed(&cues, .speakersRestored(dictation: 2, afterStartSound: false, sounds: true)) == [])
    }

    @Test func aTapAfterADictationDoesNotInheritItsStartSound() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(true), phase(.idle))
        let effects = feed(&cues, phase(.recording), phase(.finishing), phase(.idle))
        #expect(effects == [.startTimer(.startSound), .cancelTimer, .restoreSpeakers(dictation: 2, afterStartSound: false)])
    }

    // MARK: settings changed during the dictation

    @Test func soundsSwitchedOffDuringTheDictationMeanNoStopSound() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(true), .timerFired(.mute))
        feed(&cues, phase(.finishing, sounds: false), phase(.recognizing, sounds: false))
        #expect(feed(&cues, .speakersRestored(dictation: 1, afterStartSound: true, sounds: false)) == [])
    }

    @Test func mutingSwitchedOffDuringTheDictationStillRestoresTheSpeakers() {
        var cues = SoundCues()
        feed(&cues, phase(.recording), .timerFired(.startSound), .startSoundPlayed(true), .timerFired(.mute))
        let effects = feed(&cues, phase(.finishing, muting: false), phase(.recognizing, muting: false))
        #expect(effects == [.restoreSpeakers(dictation: 1, afterStartSound: true)])
    }
}

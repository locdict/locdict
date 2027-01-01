import Testing
@testable import LocDictCore

@Suite struct AudioClipTests {
    @Test func theQuietestHalfSecondTellsWhatTheRoomSoundsLike() {
        func stretch(_ level: Float, seconds: Double) -> [Float] {
            [Float](repeating: level, count: AudioClip.sampleCount(for: seconds))
        }
        let clip = AudioClip(samples: stretch(0.3, seconds: 1.2) + stretch(0.01, seconds: 1.1) + stretch(0.2, seconds: 0.9))
        #expect(clip.quietestPeak() == 0.01)
        // Without a pause, the quietest moment is speech.
        #expect(AudioClip(samples: stretch(0.3, seconds: 2)).quietestPeak() == 0.3)
        // Too short to tell.
        #expect(AudioClip(samples: stretch(0.3, seconds: 0.9)).quietestPeak() == nil)
        #expect(AudioClip().quietestPeak() == nil)
    }

    @Test func aPartWithNothingButRoomNoiseIsAPauseOnceTheLoudestSampleOfTheRecordingIsKnown() {
        let noise = AudioClip(samples: [Float](repeating: 0.005, count: AudioClip.sampleCount(for: 10)))
        #expect(noise.peak == 0.005)
        // By its own measure, the noise is as loud as it gets.
        #expect(noise.shorteningPauses(longerThan: 2) == noise)
        #expect(noise.shorteningPauses(longerThan: 2, loudest: 0.3).duration == 2)
        // In a quiet recording the same noise is not far enough below the speech.
        #expect(noise.shorteningPauses(longerThan: 2, loudest: 0.03) == noise)
        #expect(AudioClip().peak == 0)
    }

    @Test func durationFollowsSampleCount() {
        #expect(AudioClip(samples: [Float](repeating: 0, count: 16_000)).duration == 1)
        #expect(AudioClip().duration == 0)
        #expect(AudioClip().isEmpty)
    }

    @Test func silenceHasRequestedLength() {
        let clip = AudioClip.silence(seconds: 0.3)
        #expect(clip.samples.count == 4_800)
        #expect(clip.samples.allSatisfy { $0 == 0 })
    }

    @Test func sliceIsClampedToTheClip() {
        let clip = AudioClip(samples: (0..<32_000).map { Float($0) })
        let middle = clip.slice(from: 0.5, to: 1.5)
        #expect(middle.samples.count == 16_000)
        #expect(middle.samples.first == 8_000)
        #expect(clip.slice(from: 1.5, to: 9).samples.count == 8_000)
        #expect(clip.slice(from: 5, to: 9).isEmpty)
        #expect(clip.slice(from: 1, to: 0.5).isEmpty)
        #expect(clip.slice(from: -3, to: 0.25).samples.count == 4_000)
    }

    @Test func paddingAddsSilenceOnBothSides() {
        let clip = AudioClip(samples: [1, 1]).padded(leading: 0.001, trailing: 0.002)
        #expect(clip.samples.count == 16 + 2 + 32)
        #expect(clip.samples[16] == 1 && clip.samples[17] == 1)
        #expect(clip.samples.prefix(16).allSatisfy { $0 == 0 })
        #expect(clip.samples.suffix(32).allSatisfy { $0 == 0 })
    }
}

/// The pauses here are shortened to 0.01 s: 160 samples, 80 from each end of the pause.
@Suite struct PauseShorteningTests {
    private func shortened(_ samples: [Float]) -> [Float] {
        AudioClip(samples: samples).shorteningPauses(longerThan: 0.01).samples
    }

    private func speech(_ count: Int = 50, level: Float = 0.5) -> [Float] {
        (0..<count).map { $0.isMultiple(of: 2) ? level : -level }
    }

    /// Quiet samples that all differ, so that a test sees which of them were kept.
    private func pause(_ count: Int) -> [Float] {
        (1...count).map { Float($0) * 1e-6 }
    }

    private func edges(_ pause: [Float]) -> [Float] {
        Array(pause.prefix(80) + pause.suffix(80))
    }

    @Test func aClipWithoutALongPauseStaysAsItIs() {
        let exactlyAtTheLimit = speech() + pause(160) + speech()
        #expect(shortened(exactlyAtTheLimit) == exactlyAtTheLimit)
        #expect(shortened(speech(1_000)) == speech(1_000))
        // Shorter as a whole than the longest allowed pause.
        #expect(shortened(pause(100)) == pause(100))
    }

    @Test func aLongPauseKeepsItsBeginningAndItsEnd() {
        let quiet = pause(1_000)
        #expect(shortened(speech() + quiet + speech(70)) == speech() + edges(quiet) + speech(70))
        // One sample too long is too long.
        let slightlyLonger = pause(161)
        #expect(shortened(speech() + slightlyLonger + speech()) == speech() + edges(slightlyLonger) + speech())
    }

    @Test func pausesAtTheStartAndTheEndAreShortenedToo() {
        let (first, last) = (pause(500), pause(900))
        #expect(shortened(first + speech() + last) == edges(first) + speech() + edges(last))
    }

    @Test func everyLongPauseIsShortened() {
        let (long, short, longer) = (pause(400), pause(120), pause(2_000))
        #expect(
            shortened(speech() + long + speech() + short + speech() + longer + speech())
                == speech() + edges(long) + speech() + short + speech() + edges(longer) + speech())
    }

    @Test func aSingleLoudSampleDividesAPause() {
        let (before, after) = (pause(300), pause(400))
        #expect(
            shortened(speech() + before + [-0.5] + after + speech())
                == speech() + edges(before) + [-0.5] + edges(after) + speech())
        // Two halves that are short enough each.
        let divided = speech() + pause(150) + [0.5] + pause(150) + speech()
        #expect(shortened(divided) == divided)
    }

    @Test func aQuieterRecordingIsCutAtTheSamePlaces() {
        // Soft speech at 0.05 lies above the threshold at full volume and below 0.02 when scaled.
        let samples = speech() + pause(1_000) + speech(400, level: 0.05) + pause(700) + speech()
        let quieter = samples.map { $0 * 0.05 }
        #expect(shortened(samples).count == 50 + 160 + 400 + 160 + 50)
        #expect(shortened(quieter) == shortened(samples).map { $0 * 0.05 })
    }

    @Test func aQuietSpeakerIsNotTakenForAPause() {
        let speech = speech(1_000, level: 0.012)
        let noise = self.speech(1_000, level: 0.0005)
        #expect(shortened(speech + noise + speech) == speech + edges(noise) + speech)
    }

    @Test func aSampleExactlyAtTheThresholdIsQuiet() {
        // Loud recordings: the fixed upper limit. Quiet ones: the share of the loudest sample.
        for (loudest, threshold) in [(Float(0.5), Float(0.02)), (0.1, 0.08 * 0.1)] {
            let speech = speech(level: loudest)
            let atThreshold = self.speech(400, level: threshold)
            #expect(shortened(speech + atThreshold + speech).count == 50 + 160 + 50)
            let above = self.speech(400, level: threshold.nextUp)
            #expect(shortened(speech + above + speech) == speech + above + speech)
        }
    }

    @Test func emptyAndSilentClips() {
        #expect(shortened([]).isEmpty)
        #expect(AudioClip.silence(seconds: 5).shorteningPauses(longerThan: 2) == .silence(seconds: 2))
        #expect(AudioClip.silence(seconds: 1).shorteningPauses(longerThan: 2) == .silence(seconds: 1))
    }
}

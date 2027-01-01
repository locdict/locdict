import Testing
@testable import LocDictCore

@Suite struct AudioSplitterTests {
    /// A tone with stretches of silence at the given times.
    func clip(seconds: Double, pauses: [(at: Double, length: Double)] = [], quiet: [(at: Double, length: Double, level: Float)] = []) -> AudioClip {
        var clip = AudioClip.tone(seconds: seconds)
        for pause in pauses {
            let range = AudioClip.sampleCount(for: pause.at)..<AudioClip.sampleCount(for: pause.at + pause.length)
            for index in range { clip.samples[index] = 0 }
        }
        for stretch in quiet {
            let range = AudioClip.sampleCount(for: stretch.at)..<AudioClip.sampleCount(for: stretch.at + stretch.length)
            for index in range { clip.samples[index] *= stretch.level / 0.3 }
        }
        return clip
    }

    func seconds(_ sample: Int) -> Double { Double(sample) / AudioClip.sampleRate }

    func expectSeamless(_ sections: [Range<Int>], total: Int) {
        #expect(sections.first?.lowerBound == 0)
        #expect(sections.last?.upperBound == total)
        for (left, right) in zip(sections, sections.dropFirst()) {
            #expect(left.upperBound == right.lowerBound)
        }
    }

    @Test func shortAudioStaysInOnePiece() {
        let clip = AudioClip.tone(seconds: 35)
        #expect(AudioSplitter().sections(of: clip) == [0..<clip.samples.count])
        #expect(AudioSplitter().sections(of: AudioClip()).isEmpty)
    }

    @Test func longAudioIsCutInTheMiddleOfPauses() {
        let clip = clip(seconds: 80, pauses: [(30, 0.5), (62, 0.5)])
        let sections = AudioSplitter().sections(of: clip)
        #expect(sections.count == 3)
        expectSeamless(sections, total: clip.samples.count)
        #expect(abs(seconds(sections[0].upperBound) - 30.25) < 0.03)
        #expect(abs(seconds(sections[1].upperBound) - 62.25) < 0.03)
        #expect(sections.allSatisfy { seconds($0.count) <= 35 })
    }

    @Test func theLongestPauseInReachWins() {
        let clip = clip(seconds: 50, pauses: [(20, 0.3), (28, 0.8)])
        let sections = AudioSplitter().sections(of: clip)
        #expect(sections.count == 2)
        #expect(abs(seconds(sections[0].upperBound) - 28.4) < 0.03)
    }

    @Test func pausesTooEarlyInTheSectionAreNotUsed() {
        // A pause after 5 s would leave a tiny first section; the search starts at half the limit.
        let clip = clip(seconds: 50, pauses: [(5, 1), (30, 0.4)])
        let sections = AudioSplitter().sections(of: clip)
        #expect(abs(seconds(sections[0].upperBound) - 30.2) < 0.03)
    }

    @Test func withoutAPauseTheQuietestStretchIsCut() {
        let clip = clip(seconds: 50, quiet: [(26, 0.6, 0.05)])
        let sections = AudioSplitter().sections(of: clip)
        #expect(sections.count == 2)
        let cut = seconds(sections[0].upperBound)
        #expect(cut > 26 && cut < 26.6)
    }

    @Test func evenToneIsStillCutWithinTheLimit() {
        let clip = AudioClip.tone(seconds: 100)
        let sections = AudioSplitter().sections(of: clip)
        expectSeamless(sections, total: clip.samples.count)
        #expect(sections.allSatisfy { seconds($0.count) <= 35 })
        #expect(sections.count == 3)
    }

    @Test func theLastSectionIsNeverTinyAndNoSectionExceedsTheLimit() {
        // The pause at 34.7 s would leave a rest of well under a second; the cut moves forward instead.
        let clip = clip(seconds: 35.5, pauses: [(34.7, 0.4)])
        let sections = AudioSplitter().sections(of: clip)
        #expect(sections.count == 2)
        expectSeamless(sections, total: clip.samples.count)
        #expect(sections.allSatisfy { seconds($0.count) <= 35 })
        #expect(seconds(sections[1].count) >= 1)
    }

    @Test(arguments: [35.01, 36, 69.99, 70.5, 105.2, 600])
    func everyLengthIsCoveredWithinTheLimit(length: Double) {
        let clip = AudioClip.tone(seconds: length)
        let sections = AudioSplitter().sections(of: clip)
        expectSeamless(sections, total: clip.samples.count)
        #expect(sections.allSatisfy { seconds($0.count) <= 35 && !$0.isEmpty })
        #expect(seconds(sections.last?.count ?? 0) >= 1)
    }

    @Test func unusualSettingsStillMoveForward() {
        var clip = AudioClip.tone(seconds: 12)
        for index in 0..<AudioClip.sampleCount(for: 0.2) { clip.samples[index] = 0 }
        let splitter = AudioSplitter(maximumLength: 5, searchStart: 0, minimumPause: 0.02, minimumRest: 0)
        let sections = splitter.sections(of: clip)
        expectSeamless(sections, total: clip.samples.count)
        #expect(sections.allSatisfy { !$0.isEmpty && seconds($0.count) <= 5 })
    }
}

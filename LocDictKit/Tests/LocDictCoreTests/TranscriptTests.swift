import Testing
@testable import LocDictCore

@Suite struct TranscriptTests {
    @Test func textJoinsSegmentsWithSingleSpaces() {
        let transcript = Transcript(segments: [
            TranscriptSegment(text: " The first part. ", start: 0, end: 2),
            TranscriptSegment(text: "", start: 2, end: 3),
            TranscriptSegment(text: "The second part.", start: 3, end: 5),
        ])
        #expect(transcript.text == "The first part. The second part.")
        #expect(!transcript.hasGaps)
    }

    @Test func blankTextGivesAnEmptyTranscript() {
        let transcript = Transcript(text: "  \n ", duration: 4)
        #expect(transcript.isEmpty)
        #expect(transcript.segments.isEmpty)
    }

    @Test func untimedTextSpansTheWholeClip() {
        let transcript = Transcript(text: "A short note.", duration: 3.5, language: .german)
        #expect(transcript.segments == [TranscriptSegment(text: "A short note.", start: 0, end: 3.5)])
        #expect(transcript.language == .german)
    }

    @Test func appendShiftsTimesAndKeepsGaps() {
        var whole = Transcript(text: "Part one.", duration: 30)
        whole.append(Transcript(segments: [.gap(start: 0, end: 30)]), offset: 30)
        whole.append(Transcript(text: "Part three.", duration: 12, language: .english), offset: 60)
        #expect(whole.text == "Part one. *** Part three.")
        #expect(whole.hasGaps)
        #expect(whole.segments[1].start == 30 && whole.segments[1].end == 60)
        #expect(whole.segments[2].start == 60 && whole.segments[2].end == 72)
        #expect(whole.language == .english)
    }

    @Test func languageCodesAreNormalized() {
        #expect(SpeechLanguage(rawValue: "DE") == .german)
    }
}

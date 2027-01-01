import Testing
@testable import LocDictCore

@Suite struct EventLogTests {
    @Test func aFinishedRunBecomesOneLineOfFigures() {
        let summary = RunSummary(
            run: RunID(7), ending: .onClipboard(.permissionMissing), audioDuration: 3.2041,
            engine: EngineID(rawValue: "cohere-nano"), usedFallback: true)
        let event = LogEvent.runFinished(summary, timing: RunTiming(triggerToRecording: 0.0891, releaseToText: 0.31))
        #expect(event.line == "run.finished run=7 ending=clipboard-permission audio=3.204 engine=cohere-nano fallback=yes gaps=no start=0.089 text=0.310")
    }

    @Test func aRunWithPreviewSaysHowOftenItWasRenewed() {
        let event = LogEvent.runFinished(
            RunSummary(run: RunID(2), ending: .inserted, audioDuration: 9), timing: RunTiming(releaseToText: 1.2, previewPasses: 7))
        #expect(event.line.hasSuffix("text=1.200 preview=7"))
    }

    @Test func theLoudnessOfTheRecordingIsTwoFigures() {
        var timing = RunTiming(releaseToText: 1.2)
        timing.peakLevel = 0.236
        timing.floorLevel = 0.0102
        let event = LogEvent.runFinished(RunSummary(run: RunID(2), ending: .inserted, audioDuration: 9), timing: timing)
        #expect(event.line.hasSuffix("text=1.200 peak=0.2360 floor=0.0102"))
    }

    @Test func missingTimesAreLeftOut() {
        let event = LogEvent.runFinished(RunSummary(run: RunID(1), ending: .stoppedBeforeRecording), timing: RunTiming())
        #expect(event.line == "run.finished run=1 ending=stopped-early audio=0.000 engine=none fallback=no gaps=no")
    }

    @Test func anEngineNameCannotCarryASentence() {
        let event = LogEvent("probe", LogField("engine", .engine(EngineID(rawValue: "this is a whole dictated sentence, with words"))))
        #expect(event.line == "probe engine=thisisawholedictatedsentencewithwords")
        #expect(!event.line.dropFirst("probe engine=".count).contains(" "))
    }

    @Test func numbersUseAPointWhateverTheLanguageOfTheMac() {
        #expect(LogEvent("t", LogField("s", .seconds(1.5))).line == "t s=1.500")
    }
}

import Foundation
import LocDictCore
import Synchronization
import Testing

@testable import LocDictAudio

/// The whole course of a recording, with a microphone made of code.
@Suite(.timeLimit(.minutes(1))) struct MicrophoneCaptureTests {
    /// For tests in which no limit may strike, however busy the machine is.
    private let patient = MicrophoneCapture.Limits(start: 30, close: 30)

    private func capture(_ microphone: FakeMicrophone, _ limits: MicrophoneCapture.Limits? = nil, sleep: @escaping Sleeper = realSleep) -> MicrophoneCapture {
        MicrophoneCapture(hardware: microphone, limits: limits ?? patient, sleep: sleep)
    }

    // MARK: Starting

    @Test func startReturnsWithTheFirstAudioOnly() async throws {
        let microphone = FakeMicrophone(.silent)
        let capture = capture(microphone)
        let returned = Mutex(false)
        let start = Task {
            try await capture.start { _ in }
            returned.withLock { $0 = true }
        }
        #expect(await eventually { microphone.isOpen })
        microphone.hear([])  // Not audio yet.
        try await Task.sleep(for: .milliseconds(50))
        #expect(returned.withLock { $0 } == false)

        microphone.hear([0.1, 0.2])
        try await start.value
        #expect(await capture.stop(tail: 0).samples == [0.1, 0.2])
        #expect(!microphone.isOpen)
    }

    @Test func withoutPermissionNothingIsOpened() async {
        let microphone = FakeMicrophone(.speaks([1]), permitted: false)
        await #expect(throws: CaptureError.notPermitted) { try await capture(microphone).start { _ in } }
        #expect(microphone.opened.isEmpty)
    }

    @Test func withoutADeviceThereIsNoMicrophone() async {
        let microphone = FakeMicrophone(.speaks([1]), devices: InputDevices(all: []))
        await #expect(throws: CaptureError.noMicrophone) { try await capture(microphone).start { _ in } }
        #expect(microphone.opened.isEmpty)
    }

    @Test func theSelectedDeviceIsOpenedAndAskedForEveryTime() async throws {
        let devices = InputDevices(all: [
            InputDevice(id: "built-in", name: "Mac Microphone", isBuiltIn: true),
            InputDevice(id: "desk", name: "Desk Microphone"), InputDevice(id: "headset", name: "Headset"),
        ], systemDefault: "headset")
        let microphone = FakeMicrophone(.speaks([1]), devices: devices)
        let selected = Mutex(MicrophoneChoice.device(uid: "desk"))
        let capture = MicrophoneCapture(
            hardware: microphone, limits: patient, microphone: { selected.withLock { $0 } }, sleep: realSleep)
        try await capture.start { _ in }
        _ = await capture.stop(tail: 0)
        selected.withLock { $0 = .systemDefault }
        try await capture.start { _ in }
        _ = await capture.stop(tail: 0)
        selected.withLock { $0 = .preferBuiltIn }
        try await capture.start { _ in }
        _ = await capture.stop(tail: 0)
        #expect(microphone.opened == ["desk", "headset", "built-in"])
    }

    @Test func aSilentDeviceIsClosedAfterTheTimeLimit() async {
        let microphone = FakeMicrophone(.silent)
        let limits = MicrophoneCapture.Limits(start: 0.05, close: 30)
        await #expect(throws: CaptureError.noAnswer) { try await capture(microphone, limits).start { _ in } }
        #expect(microphone.opened.count == 1)
        #expect(!microphone.isOpen)
    }

    @Test func aMicrophoneThatOpensTooLateIsClosedAgain() async throws {
        let microphone = FakeMicrophone(.hangs, .speaks([0.5]))
        let capture = capture(microphone, .init(start: 0.5, close: 0.05))
        await #expect(throws: CaptureError.noAnswer) { try await capture.start { _ in } }

        // The hanging recording does not get in the way of the next one.
        try await capture.start { _ in }
        microphone.answer()
        microphone.hear([0.9], recording: 0)
        #expect(await capture.stop(tail: 0).samples == [0.5])
        #expect(await eventually { !microphone.isOpen })
    }

    @Test func waitingForTheUsersChoiceCountsTowardsTheTimeLimit() async {
        let microphone = FakeMicrophone(.speaks([1]))
        let selectionMayAnswer = Mutex(false)
        let selectionAnswered = Mutex(false)
        let capture = MicrophoneCapture(
            hardware: microphone, limits: .init(start: 0.05, close: 30),
            microphone: {
                _ = await eventually { selectionMayAnswer.withLock { $0 } }
                selectionAnswered.withLock { $0 = true }
                return .preferBuiltIn
            }, sleep: realSleep)
        await #expect(throws: CaptureError.noAnswer) { try await capture.start { _ in } }

        // An answer that comes too late opens nothing.
        selectionMayAnswer.withLock { $0 = true }
        #expect(await eventually { selectionAnswered.withLock { $0 } })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(microphone.opened.isEmpty)
    }

    /// Swift runs all tasks of the app on about as many threads as there are processor cores. If a
    /// hanging audio system kept one of them per attempt, the whole app would soon stand still.
    @Test(arguments: [MicrophoneChoice.preferBuiltIn, .systemDefault, .device(uid: "built-in")])
    func aHangingAudioSystemDoesNotFreezeTheApp(choice: MicrophoneChoice) async {
        let attempts = 2 * ProcessInfo.processInfo.activeProcessorCount
        let microphone = FakeMicrophone(.speaks([1]), devicesHang: true)
        let capture = MicrophoneCapture(
            hardware: microphone, limits: .init(start: 0.02, close: 0.02), microphone: { choice }, sleep: realSleep)
        let finished = Mutex(false)
        let frozen = Mutex(false)
        // Watches from a thread of its own, because in a frozen app nothing else runs any more,
        // and then lets go of everything so that the test comes to an end.
        Thread.detachNewThread {
            let deadline = Date(timeIntervalSinceNow: 15)
            while !finished.withLock({ $0 }), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            if !finished.withLock({ $0 }) { frozen.withLock { $0 = true } }
            microphone.recover()
        }
        for _ in 0..<attempts {
            await #expect(throws: CaptureError.noAnswer) { try await capture.start { _ in } }
        }
        finished.withLock { $0 = true }
        #expect(!frozen.withLock { $0 }, "Everything stood still until the audio system answered")

        // Answers that come too late open nothing.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(microphone.opened.isEmpty)
    }

    @Test func aFailedOpeningIsReportedAndTheNextOneWorks() async throws {
        let microphone = FakeMicrophone(.fails, .speaks([0.5]))
        let capture = capture(microphone)
        await #expect(throws: CaptureError.failed) { try await capture.start { _ in } }
        #expect(!microphone.isOpen)
        try await capture.start { _ in }
        #expect(await capture.stop(tail: 0).samples == [0.5])
    }

    @Test func losingTheDeviceWhileOpeningFailsTheStart() async {
        let microphone = FakeMicrophone(.silent)
        let capture = capture(microphone)
        let reports = EndReports()
        let start = Task { try await capture.start(onEnd: reports.report) }
        #expect(await eventually { microphone.isOpen })
        microphone.unplug()
        await #expect(throws: CaptureError.failed) { try await start.value }
        #expect(!microphone.isOpen)
        #expect(reports.all.isEmpty)
    }

    // MARK: Stopping

    @Test func theTailIsRecordedToo() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]))
        // Sound arrives while the capture waits for the tail to pass.
        let capture = capture(microphone) { seconds in
            guard seconds == 0.3 else { return try await realSleep(seconds) }
            microphone.hear([0.2, 0.3])
        }
        try await capture.start { _ in }
        #expect(await capture.stop(tail: 0.3).samples == [0.1, 0.2, 0.3])
        #expect(!microphone.isOpen)
    }

    // MARK: Looking at a running recording

    @Test func aSnapshotShowsWhatHasArrivedAndTakesNothingAway() async throws {
        let microphone = FakeMicrophone(.speaks([0.1, 0.2]))
        let capture = capture(microphone)
        #expect(await capture.snapshot(from: 0).isEmpty)  // Nothing is recording yet.
        try await capture.start { _ in }
        #expect(await capture.snapshot(from: 0).samples == [0.1, 0.2])
        microphone.hear([0.3])
        #expect(await capture.snapshot(from: 0).samples == [0.1, 0.2, 0.3])
        #expect(await capture.snapshot(from: 2).samples == [0.3])
        #expect(await capture.snapshot(from: 3).isEmpty)
        #expect(await capture.snapshot(from: 99).isEmpty)
        #expect(await capture.stop(tail: 0).samples == [0.1, 0.2, 0.3])
    }

    @Test func aSnapshotIsEmptyOnceStoppingHasBegunAndStartsAnewWithTheNextRecording() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]), .speaks([0.7]))
        let duringTail = Mutex<[Float]?>(nil)
        let box = Mutex<MicrophoneCapture?>(nil)
        // While the capture waits for the tail to pass, a snapshot is asked for.
        let capture = capture(microphone) { seconds in
            guard seconds == 0.3 else { return try await realSleep(seconds) }
            microphone.hear([0.2])
            let samples = await box.withLock { $0 }?.snapshot(from: 0).samples
            duringTail.withLock { $0 = samples }
        }
        box.withLock { $0 = capture }
        try await capture.start { _ in }
        #expect(await capture.stop(tail: 0.3).samples == [0.1, 0.2])
        #expect(duringTail.withLock { $0 } == [])
        #expect(await capture.snapshot(from: 0).isEmpty)

        try await capture.start { _ in }
        #expect(await capture.snapshot(from: 0).samples == [0.7])
        await capture.abort()
        #expect(await capture.snapshot(from: 0).isEmpty)
    }

    @Test func audioStillOnItsWayWhenClosingIsKept() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]), soundWhileClosing: [0.2])
        let capture = capture(microphone)
        try await capture.start { _ in }
        #expect(await capture.stop(tail: 0).samples == [0.1, 0.2])
    }

    @Test func aMicrophoneThatDoesNotCloseDoesNotHoldUpTheText() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]), closeHangs: true)
        let capture = capture(microphone, .init(start: 30, close: 0.05))
        try await capture.start { _ in }
        #expect(await capture.stop(tail: 0).samples == [0.1])
        microphone.hear([0.2])  // Too late, belongs to nothing.
        microphone.answer()
        #expect(await eventually { !microphone.isOpen })
    }

    @Test func abortThrowsTheRecordingAway() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]))
        let capture = capture(microphone)
        try await capture.start { _ in }
        await capture.abort()
        #expect(!microphone.isOpen)
        #expect(await capture.stop(tail: 0).isEmpty)
    }

    @Test func stopAndAbortWithoutARecordingDoNothing() async {
        let microphone = FakeMicrophone(.speaks([1]))
        let capture = capture(microphone)
        await capture.abort()
        #expect(await capture.stop(tail: 5).isEmpty)
        #expect(microphone.opened.isEmpty)
    }

    @Test func twoRecordingsShareNoAudio() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]), .speaks([0.2]))
        let capture = capture(microphone)
        try await capture.start { _ in }
        #expect(await capture.stop(tail: 0).samples == [0.1])
        try await capture.start { _ in }
        microphone.hear([0.9], recording: 0)  // A straggler of the first recording.
        microphone.hear([0.3], recording: 1)
        #expect(await capture.stop(tail: 0).samples == [0.2, 0.3])
    }

    @Test func aSecondStartClosesTheFirstMicrophone() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]), .speaks([0.2]))
        let capture = capture(microphone)
        try await capture.start { _ in }
        try await capture.start { _ in }
        #expect(await capture.stop(tail: 0).samples == [0.2])
        #expect(!microphone.isOpen)
    }

    // MARK: Ending by itself

    @Test func aLostDeviceIsReportedOnceAndTheAudioIsKept() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]))
        let capture = capture(microphone)
        let reports = EndReports()
        try await capture.start(onEnd: reports.report)
        microphone.hear([0.2])
        microphone.unplug()
        microphone.unplug()
        microphone.hear([0.3])
        #expect(reports.all == [.deviceLost])
        #expect(await eventually { !microphone.isOpen })  // Closed without waiting for `stop`.
        #expect(await capture.stop(tail: 0).samples == [0.1, 0.2])
    }

    @Test func aStreamSwitchedOffOrOnDoesNotEndTheRecording() async throws {
        let microphone = FakeMicrophone(.silent)
        let capture = capture(microphone)
        let reports = EndReports()
        let start = Task { try await capture.start(onEnd: reports.report) }
        #expect(await eventually { microphone.isOpen })
        let on = CapturedAudio.Stream(channels: 1, samples: [0.5])
        let off = CapturedAudio.Stream(channels: 1, samples: [])
        for streams in [[on, on], [on, off], [off, off], [off, on], [on, on]] { microphone.hear(streams: streams) }
        try await start.value
        #expect(reports.all.isEmpty)
        #expect(microphone.isOpen)
        // The voice keeps its loudness: only streams that deliver something are averaged.
        #expect(await capture.stop(tail: 0).samples == [0.5, 0.5, 0.5, 0.5])
    }

    @Test func aChangedSampleRateCountsAsALostDevice() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]))
        let capture = capture(microphone)
        let reports = EndReports()
        try await capture.start(onEnd: reports.report)
        microphone.hear([0.2], sampleRate: 24_000)
        microphone.unplug()
        #expect(reports.all == [.deviceLost])
        #expect(await capture.stop(tail: 0).samples == [0.1])
    }

    @Test func nothingIsReportedOnceTheUserHasStopped() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]))
        let capture = capture(microphone) { seconds in
            guard seconds == 0.3 else { return try await realSleep(seconds) }
            microphone.unplug()
        }
        let reports = EndReports()
        try await capture.start(onEnd: reports.report)
        #expect(await capture.stop(tail: 0.3).samples == [0.1])
        #expect(reports.all.isEmpty)
    }

    @Test func theLengthLimitEndsTheRecording() async throws {
        let microphone = FakeMicrophone(.speaks([Float](repeating: 0.1, count: 1000)))
        // The clock stands still, so only the amount of audio counts.
        let capture = capture(microphone, .init(start: 30, length: 0.1, close: 30)) { seconds in
            try await realSleep(seconds == 0.1 ? 60 : seconds)
        }
        let reports = EndReports()
        try await capture.start(onEnd: reports.report)
        #expect(reports.all.isEmpty)
        microphone.hear([Float](repeating: 0.2, count: 1000))
        microphone.hear([Float](repeating: 0.3, count: 1000))
        #expect(reports.all == [.limitReached])
        #expect(await eventually { !microphone.isOpen })
        let clip = await capture.stop(tail: 0)
        #expect(clip.samples == [Float](repeating: 0.1, count: 1000) + [Float](repeating: 0.2, count: 600))
    }

    /// A device may fall silent without saying that it is gone.
    @Test func theLengthLimitAlsoStrikesWhenNoAudioArrives() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]))
        let capture = capture(microphone, .init(start: 30, length: 0.05, close: 30))
        let reports = EndReports()
        try await capture.start(onEnd: reports.report)
        #expect(await eventually { reports.all == [.limitReached] })
        #expect(await eventually { !microphone.isOpen })
        #expect(await capture.stop(tail: 0).samples == [0.1])
        #expect(reports.all == [.limitReached])
    }

    enum Ending: CaseIterable { case stop, stopWithTail, abort, lost, sampleRateChange, secondStart }

    @Test(arguments: Ending.allCases) func theLengthLimitIsNoLongerWaitedForAfterTheRecording(ending: Ending) async throws {
        let microphone = FakeMicrophone(.speaks([0.1]))
        let clocks = Mutex((started: 0, running: 0))
        let capture = capture(microphone, .init(start: 30, length: 600, close: 30)) { seconds in
            guard seconds == 600 else { return try await realSleep(seconds) }
            clocks.withLock { $0 = ($0.started + 1, $0.running + 1) }
            defer { clocks.withLock { $0.running -= 1 } }
            try await realSleep(seconds)
        }
        try await capture.start { _ in }
        #expect(await eventually { clocks.withLock { $0 } == (1, 1) })
        switch ending {
        case .stop: _ = await capture.stop(tail: 0)
        case .stopWithTail: _ = await capture.stop(tail: 0.01)
        case .abort: await capture.abort()
        case .lost: microphone.unplug()
        case .sampleRateChange: microphone.hear([0.1], sampleRate: 24_000)
        case .secondStart:
            try await capture.start { _ in }
            #expect(await eventually { clocks.withLock { $0 } == (2, 1) })
            _ = await capture.stop(tail: 0)
        }
        #expect(await eventually { clocks.withLock { $0.running } == 0 })
        #expect(await eventually { !microphone.isOpen })
    }

    @Test func theLengthLimitOfAnEarlierRecordingDoesNotEndALaterOne() async throws {
        let microphone = FakeMicrophone(.speaks([0.1]), .speaks([0.2]))
        let clocks = Mutex(0)
        // The first clock ignores that it was cancelled and runs out during the second recording.
        let capture = capture(microphone, .init(start: 30, length: 600, close: 30)) { seconds in
            guard seconds == 600 else { return try await realSleep(seconds) }
            let number = clocks.withLock { $0 += 1; return $0 }
            if number == 1 {
                await Task.detached { try? await realSleep(0.3) }.value
            } else {
                try await realSleep(60)
            }
        }
        let reports = EndReports()
        try await capture.start(onEnd: reports.report)
        #expect(await eventually { clocks.withLock { $0 } == 1 })
        _ = await capture.stop(tail: 0)
        try await capture.start(onEnd: reports.report)
        try await realSleep(0.6)
        #expect(microphone.isOpen)
        #expect(reports.all.isEmpty)
        #expect(await capture.stop(tail: 0).samples == [0.2])
    }

    // MARK: Conversion inside a recording

    @Test func aRecordingAtTheUsualRateArrivesInFullLength() async throws {
        let microphone = FakeMicrophone(.silent)
        let capture = capture(microphone)
        let start = Task { try await capture.start { _ in } }
        #expect(await eventually { microphone.isOpen })
        for _ in 0..<100 { microphone.hear([Float](repeating: 0.25, count: 480), sampleRate: 48_000) }
        try await start.value
        let clip = await capture.stop(tail: 0)
        #expect(abs(clip.duration - 1) < 0.002)
    }

    // MARK: The real device

    /// Opens the microphone for a second. Runs only on request, on a Mac where the program that
    /// runs the tests has microphone access:
    /// `LOCDICT_REAL_MICROPHONE=1 swift test --filter theRealMicrophoneRecords`
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCDICT_REAL_MICROPHONE"] != nil))
    func theRealMicrophoneRecords() async throws {
        let capture = MicrophoneCapture()
        for _ in 0..<3 {
            let clock = ContinuousClock()
            let opening = try await clock.measure { try await capture.start { _ in } }
            var clip = AudioClip()
            let closing = await clock.measure { clip = await capture.stop(tail: 1) } - .seconds(1)
            print("opening \(opening), closing \(closing), audio \(clip.duration) s")
            #expect(abs(clip.duration - 1) < 0.2)
            #expect(clip.samples.contains { $0 != 0 })
        }
    }
}

import Testing
@testable import LocDictCore

@Suite struct DictationActivityTests {
    @Test func everyPhaseButIdleCountsAsADictation() async {
        let activity = DictationActivity(poll: .milliseconds(2))
        #expect(await !activity.isActive)
        for phase in [DictationPhase.opening, .recording, .finishing, .recognizing, .processing, .inserting] {
            await activity.phaseChanged(phase)
            #expect(await activity.isActive)
        }
        await activity.phaseChanged(.idle)
        #expect(await !activity.isActive)
    }

    @Test func waitingEndsWithTheDictation() async {
        let activity = DictationActivity(poll: .milliseconds(2))
        await activity.waitUntilIdle()   // Nothing under way: returns at once.

        await activity.phaseChanged(.recording)
        let waiting = Task { await activity.waitUntilIdle(); return true }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await activity.isActive)
        await activity.phaseChanged(.idle)
        #expect(await waiting.value)
    }

    @Test func aCancelledWaitReturns() async {
        let activity = DictationActivity(poll: .milliseconds(2))
        await activity.phaseChanged(.recording)
        let waiting = Task { await activity.waitUntilIdle(); return true }
        waiting.cancel()
        #expect(await waiting.value)
    }
}

@Suite struct MachineTests {
    @Test func thisMacIsDescribed() {
        let machine = Machine.current()
        #expect(machine.memoryGB >= 4)
        #if arch(arm64)
        // Every Mac with Apple silicon names its chip generation.
        #expect(machine.chipGeneration != nil)
        #endif
    }
}

import Testing
@testable import LocDictCore

@MainActor
@Suite struct CoalescingWorkerTests {
    /// What a run sees and leaves behind.
    @MainActor final class Ledger {
        var value = 0
        var stored: [Int] = []
        var active = 0
        var mostAtOnce = 0
    }

    @Test func theLastRunAlwaysUsesTheNewestState() async {
        let ledger = Ledger()
        let worker = CoalescingWorker {
            let seen = ledger.value
            try? await Task.sleep(for: .milliseconds(10))
            ledger.stored.append(seen)
        }
        for value in 1...20 {
            ledger.value = value
            worker.request()
            if value % 5 == 0 { try? await Task.sleep(for: .milliseconds(3)) }
        }
        await worker.settle()
        // Whatever happened in between: what was stored last is the newest state.
        #expect(ledger.stored.last == 20)
        // Twenty requests did not need twenty runs.
        #expect(ledger.stored.count < 20)
    }

    @Test func runsNeverOverlap() async {
        let ledger = Ledger()
        let worker = CoalescingWorker {
            ledger.active += 1
            ledger.mostAtOnce = max(ledger.mostAtOnce, ledger.active)
            try? await Task.sleep(for: .milliseconds(5))
            ledger.active -= 1
        }
        for _ in 0..<10 {
            worker.request()
            try? await Task.sleep(for: .milliseconds(2))
        }
        await worker.settle()
        #expect(ledger.mostAtOnce == 1)
        #expect(!worker.isBusy)
    }

    @Test func aRequestFromInsideARunLeadsToOneMoreRun() async {
        let ledger = Ledger()
        var worker: CoalescingWorker?
        worker = CoalescingWorker {
            ledger.value += 1
            // Like a failed start that switches a setting back.
            if ledger.value == 1 { worker?.request() }
        }
        worker?.request()
        await worker?.settle()
        #expect(ledger.value == 2)
    }
}

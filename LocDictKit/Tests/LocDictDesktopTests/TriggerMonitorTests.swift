import LocDictCore
import Testing
@testable import LocDictDesktop

@MainActor
private final class ScriptedSource: ModifierEventSource {
    var startSucceeds = true
    var resumeSucceeds = true
    private(set) var starts = 0
    private(set) var resumes = 0
    private(set) var stops = 0
    private var onEvent: (@MainActor (ModifierEvent) -> Void)?
    private var onInterruption: (@MainActor () -> Void)?

    func start(
        onEvent: @escaping @MainActor (ModifierEvent) -> Void,
        onInterruption: @escaping @MainActor () -> Void
    ) -> Bool {
        starts += 1
        // Like an event tap that was set up but cannot be switched on: it stays until `stop`.
        self.onEvent = onEvent
        self.onInterruption = onInterruption
        return startSucceeds
    }

    func resume() -> Bool {
        resumes += 1
        return resumeSucceeds
    }

    func stop() {
        stops += 1
        onEvent = nil
        onInterruption = nil
    }

    func press(_ key: ModifierKey) { onEvent?(ModifierEvent(key: key, held: [key])) }
    func release(_ key: ModifierKey) { onEvent?(ModifierEvent(key: key, held: [])) }
    func interrupt() { onInterruption?() }
}

@MainActor
private final class ScriptedKeyState: ModifierStateReader {
    var held: Set<ModifierKey> = []
    private(set) var reads = 0

    func heldKeys() -> Set<ModifierKey> {
        reads += 1
        return held
    }
}

/// The watchdog's waiting time passes only when the test says so.
private struct ManualTicks {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func tick() { continuation.yield() }

    var sleep: Sleeper {
        { [stream] _ in
            for await _ in stream { return }
            throw CancellationError()
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct TriggerMonitorTests {
    private let source = ScriptedSource()
    private let keys = ScriptedKeyState()
    private let ticks = ManualTicks()

    private func makeMonitor(_ triggers: Set<TriggerKey> = [.rightOption]) -> TriggerMonitor {
        TriggerMonitor(triggers: triggers, source: source, keyState: keys, sleep: ticks.sleep)
    }

    /// Everything a monitor reports from its creation until it goes away. The stream ends with the
    /// monitor, so nothing can be missing or left over.
    private func signals(
        _ triggers: Set<TriggerKey> = [.rightOption], during use: (TriggerMonitor) -> Void
    ) async -> [TriggerSignal] {
        func run() -> AsyncStream<TriggerSignal> {
            let monitor = makeMonitor(triggers)
            use(monitor)
            return monitor.signals
        }
        var result: [TriggerSignal] = []
        for await signal in run() { result.append(signal) }
        return result
    }

    @Test func forwardsPressAndReleaseInOrder() async {
        let reported = await signals { monitor in
            #expect(monitor.start())
            source.press(.rightOption)
            source.release(.rightOption)
            source.press(.leftOption)
            source.release(.leftOption)
            monitor.stop()
        }
        #expect(reported == [.pressed, .released])
    }

    @Test func startingTwiceListensOnce() {
        let monitor = makeMonitor()
        #expect(monitor.start())
        #expect(monitor.start())
        #expect(source.starts == 1)
    }

    @Test func aRefusedStartIsReportedAndCanBeRepeated() {
        let monitor = makeMonitor()
        source.startSucceeds = false
        #expect(!monitor.start())
        source.startSucceeds = true
        #expect(monitor.start())
    }

    @Test func aRefusedStartLeavesNothingListening() async {
        let reported = await signals { monitor in
            source.startSucceeds = false
            #expect(!monitor.start())
            source.press(.rightOption)
            source.release(.rightOption)
        }
        #expect(reported.isEmpty)
    }

    @Test func theWatchdogReportsALostReleaseExactlyOnce() async {
        let monitor = makeMonitor()
        monitor.start()
        var signals = monitor.signals.makeAsyncIterator()
        keys.held = [.rightOption]
        source.press(.rightOption)
        #expect(await signals.next(isolation: MainActor.shared) == .pressed)

        // Still held: nothing happens.
        ticks.tick()
        while keys.reads < 1, !Task.isCancelled { await Task.yield() }

        // Let go, but no event arrived.
        keys.held = []
        ticks.tick()
        #expect(await signals.next(isolation: MainActor.shared) == .released)

        // The event arrives late: no second release. The next signal is the next press.
        source.release(.rightOption)
        source.press(.rightOption)
        #expect(await signals.next(isolation: MainActor.shared) == .pressed)
    }

    @Test func anInterruptedListenerIsSwitchedOnAgain() async {
        let reported = await signals { monitor in
            monitor.start()
            source.interrupt()
            #expect(source.resumes == 1)
            #expect(source.starts == 1)
            source.press(.rightOption)
            monitor.stop()
        }
        #expect(reported == [.interrupted(restored: true), .pressed, .released])
    }

    @Test func aListenerThatDoesNotResumeIsSetUpAgain() async {
        let reported = await signals { monitor in
            monitor.start()
            source.resumeSucceeds = false
            source.interrupt()
            #expect(source.starts == 2)
            source.press(.rightOption)
            monitor.stop()
        }
        #expect(reported == [.interrupted(restored: true), .pressed, .released])
    }

    @Test func aReleaseMissedDuringTheInterruptionIsReported() async {
        let reported = await signals { monitor in
            monitor.start()
            source.press(.rightOption)
            keys.held = []
            source.interrupt()
            monitor.stop()
        }
        #expect(reported == [.pressed, .interrupted(restored: true), .released])
    }

    @Test func anInterruptionKeepsATriggerThatIsStillHeld() async {
        let reported = await signals { monitor in
            monitor.start()
            source.press(.rightOption)
            keys.held = [.rightOption]
            source.interrupt()
            source.release(.rightOption)
            monitor.stop()
        }
        #expect(reported == [.pressed, .interrupted(restored: true), .released])
    }

    @Test func aListenerThatIsGoneForGoodReleasesTheTriggerAndCanBeStartedAgain() async {
        let reported = await signals { monitor in
            monitor.start()
            keys.held = [.rightOption]
            source.press(.rightOption)
            source.resumeSucceeds = false
            source.startSucceeds = false
            source.interrupt()
            source.startSucceeds = true
            #expect(monitor.start())
            monitor.stop()
        }
        #expect(reported == [.pressed, .interrupted(restored: false), .released])
    }

    @Test func changingTheTriggersReleasesTheHeldOneAndUsesTheNewOnes() async {
        let reported = await signals([.rightOption]) { monitor in
            monitor.start()
            source.press(.rightOption)
            monitor.setTriggers([.rightCommand])
            source.release(.rightOption)
            source.press(.rightCommand)
            source.release(.rightCommand)
            monitor.stop()
        }
        #expect(reported == [.pressed, .released, .pressed, .released])
    }

    @Test func stoppingReleasesAHeldTrigger() async {
        let reported = await signals { monitor in
            monitor.start()
            source.press(.rightOption)
            monitor.stop()
            monitor.stop()
            #expect(source.stops == 1)
        }
        #expect(reported == [.pressed, .released])
    }
}

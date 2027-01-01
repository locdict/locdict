import AppKit
import Foundation
import LocDictCore

/// The way the system reports modifier keys to the app.
///
/// Both ways only observe, and both ask for modifier keys only: what the user types never reaches
/// the app.
public enum TriggerListening: Sendable {
    /// AppKit's event monitors.
    case eventMonitor
    /// A listen-only event tap. Needs the "Input Monitoring" permission while another app is in front.
    case eventTap
}

/// Watches the trigger keys in all apps.
///
/// Forward `signals` to the dictation workflow one after the other:
///
///     for await signal in monitor.signals {
///         switch signal {
///         case .pressed: await coordinator.triggerDown()
///         case .released: await coordinator.triggerUp()
///         case .interrupted(let restored): …
///         }
///     }
///
/// Whether a release ends the dictation (hold) or not (toggle) is decided there, not here.
@MainActor
public final class TriggerMonitor {
    /// In the order the keys were used. For one consumer.
    public nonisolated let signals: AsyncStream<TriggerSignal>

    /// How often the watchdog looks at the keys while a trigger is held. Quick enough that the user
    /// does not notice a lost release, and rare enough to cost nothing.
    static let watchdogInterval: TimeInterval = 0.25

    private let source: any ModifierEventSource
    private let keyState: any ModifierStateReader
    private let sleep: Sleeper
    private let log: any EventLog
    private let continuation: AsyncStream<TriggerSignal>.Continuation
    private var logic: TriggerLogic
    private var isRunning = false
    private var watchdog: Task<Void, Never>?

    public convenience init(
        triggers: Set<TriggerKey>,
        listening: TriggerListening = .eventMonitor,
        log: any EventLog = NoLog()
    ) {
        let source: any ModifierEventSource = switch listening {
        case .eventMonitor: EventMonitorSource()
        case .eventTap: EventTapSource()
        }
        self.init(triggers: triggers, source: source, keyState: SystemModifierState(), log: log)
    }

    init(
        triggers: Set<TriggerKey>,
        source: any ModifierEventSource,
        keyState: any ModifierStateReader,
        sleep: @escaping Sleeper = realSleep,
        log: any EventLog = NoLog()
    ) {
        self.source = source
        self.keyState = keyState
        self.sleep = sleep
        self.log = log
        logic = TriggerLogic(triggers: triggers)
        (signals, continuation) = AsyncStream.makeStream()
    }

    isolated deinit {
        stop()
        continuation.finish()
    }

    /// Starts watching. Returns false if the system refuses.
    ///
    /// True does not prove that events will arrive: without a permission the system may simply
    /// deliver none. This never asks for a permission itself.
    @discardableResult
    public func start() -> Bool {
        guard !isRunning else { return true }
        isRunning = startSource()
        log.record(LogEvent("trigger.start", LogField("ok", .flag(isRunning))))
        return isRunning
    }

    /// Stops watching. A trigger being held counts as released.
    public func stop() {
        guard isRunning else { return }
        isRunning = false
        source.stop()
        report(logic.reset())
    }

    /// Changes the trigger keys, also while watching.
    public func setTriggers(_ triggers: Set<TriggerKey>) {
        report(logic.setTriggers(triggers))
    }

    private func startSource() -> Bool {
        let started = source.start(
            onEvent: { [weak self] event in
                guard let self else { return }
                report(logic.handle(event))
            },
            onInterruption: { [weak self] in self?.recover() })
        // An event tap that was set up but cannot be switched on would stay attached.
        if !started { source.stop() }
        return started
    }

    /// The system switched the listener off: switch it on again, or set up a new one.
    private func recover() {
        guard isRunning else { return }
        var restored = source.resume()
        if !restored {
            source.stop()
            restored = startSource()
        }
        isRunning = restored
        log.record(LogEvent("trigger.interrupted", LogField("restored", .flag(restored))))
        continuation.yield(.interrupted(restored: restored))
        // Without events, nothing but this would ever end the current press. While the listener was
        // off, a release may have been missed as well.
        report(restored ? logic.check(held: keyState.heldKeys()) : logic.reset())
    }

    private func report(_ signal: TriggerSignal?) {
        guard let signal else { return }
        continuation.yield(signal)
        watchdog?.cancel()
        watchdog = signal == .pressed ? makeWatchdog() : nil
    }

    private func makeWatchdog() -> Task<Void, Never> {
        Task { [weak self, sleep] in
            while true {
                do {
                    try await sleep(Self.watchdogInterval)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                if let signal = logic.check(held: keyState.heldKeys()) {
                    log.record(LogEvent("trigger.release-missed"))
                    report(signal)
                    return
                }
            }
        }
    }
}

// MARK: - Access to the system

/// Delivers changes of modifier keys, from all apps.
@MainActor
protocol ModifierEventSource: AnyObject {
    /// `onInterruption` is called when the system has stopped delivering events.
    func start(
        onEvent: @escaping @MainActor (ModifierEvent) -> Void,
        onInterruption: @escaping @MainActor () -> Void
    ) -> Bool
    /// Continues after an interruption. Returns whether events arrive again.
    func resume() -> Bool
    func stop()
}

/// Reads which modifier keys are held right now, independent of events.
@MainActor
protocol ModifierStateReader {
    func heldKeys() -> Set<ModifierKey>
}

/// AppKit's monitors: one for events going to other apps, one for events going to this app.
/// The system does not interrupt them.
@MainActor
final class EventMonitorSource: ModifierEventSource {
    private var monitors: [Any] = []

    func start(
        onEvent: @escaping @MainActor (ModifierEvent) -> Void,
        onInterruption: @escaping @MainActor () -> Void
    ) -> Bool {
        stop()
        let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { event in
            onEvent(ModifierEvent(event))
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            onEvent(ModifierEvent(event))
            return event
        }
        monitors = [global, local].compactMap { $0 }
        guard monitors.count == 2 else {
            stop()
            return false
        }
        return true
    }

    func resume() -> Bool { !monitors.isEmpty }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}

extension ModifierEvent {
    fileprivate init(_ event: NSEvent) {
        self.init(keyCode: event.keyCode, flags: event.modifierFlags.rawValue)
    }
}

/// A listen-only event tap on the main run loop. The system switches it off when the app answers
/// too slowly.
@MainActor
final class EventTapSource: ModifierEventSource {
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onEvent: (@MainActor (ModifierEvent) -> Void)?
    private var onInterruption: (@MainActor () -> Void)?

    func start(
        onEvent: @escaping @MainActor (ModifierEvent) -> Void,
        onInterruption: @escaping @MainActor () -> Void
    ) -> Bool {
        stop()
        let callback: CGEventTapCallBack = { _, type, event, context in
            if let context {
                let keyCode = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
                let change = ModifierEvent(keyCode: keyCode, flags: UInt(event.flags.rawValue))
                // The tap is attached to the main run loop, so this runs on the main thread. `stop`
                // detaches it before the object goes away.
                let address = UInt(bitPattern: context)
                MainActor.assumeIsolated {
                    guard let context = UnsafeRawPointer(bitPattern: address) else { return }
                    Unmanaged<EventTapSource>.fromOpaque(context).takeUnretainedValue().received(type, change)
                }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(1) << CGEventType.flagsChanged.rawValue,
            callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        let runLoopSource = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        self.tap = tap
        self.runLoopSource = runLoopSource
        self.onEvent = onEvent
        self.onInterruption = onInterruption
        return resume()
    }

    func resume() -> Bool {
        guard let tap else { return false }
        CGEvent.tapEnable(tap: tap, enable: true)
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func stop() {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        runLoopSource = nil
        onEvent = nil
        onInterruption = nil
    }

    isolated deinit { stop() }

    private func received(_ type: CGEventType, _ change: ModifierEvent) {
        switch type {
        case .flagsChanged: onEvent?(change)
        case .tapDisabledByTimeout, .tapDisabledByUserInput: onInterruption?()
        default: break
        }
    }
}

struct SystemModifierState: ModifierStateReader {
    func heldKeys() -> Set<ModifierKey> {
        var held = Set<ModifierKey>(flags: NSEvent.modifierFlags.rawValue)
        // Two sources for Fn: it counts as let go only if both say so.
        if CGEventSource.keyState(.combinedSessionState, key: ModifierKey.function.keyCode) {
            held.insert(.function)
        }
        return held
    }
}

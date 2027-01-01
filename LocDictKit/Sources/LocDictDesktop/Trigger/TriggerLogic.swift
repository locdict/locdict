import LocDictCore

/// What the trigger key did.
public enum TriggerSignal: Sendable, Equatable {
    case pressed
    /// The key was let go, or the watchdog found it no longer held.
    case released
    /// The system had stopped delivering key events. `restored` tells whether they arrive again;
    /// if not, the trigger key does nothing until the monitor is started again.
    case interrupted(restored: Bool)
}

/// The modifier keys of a keyboard. The app looks at no other keys.
enum ModifierKey: Sendable, CaseIterable {
    case leftControl, rightControl
    case leftOption, rightOption
    case leftCommand, rightCommand
    case leftShift, rightShift
    case function

    /// The hardware key code, the same on every keyboard layout.
    var keyCode: UInt16 {
        switch self {
        case .leftControl: 59
        case .rightControl: 62
        case .leftOption: 58
        case .rightOption: 61
        case .leftCommand: 55
        case .rightCommand: 54
        case .leftShift: 56
        case .rightShift: 60
        case .function: 63
        }
    }

    init?(keyCode: UInt16) {
        guard let key = Self.allCases.first(where: { $0.keyCode == keyCode }) else { return nil }
        self = key
    }
}

extension Set<ModifierKey> {
    /// Reads the flags the system attaches to key events.
    ///
    /// The system keeps one flag per kind of key ("an Option key is held") and, next to it, one per
    /// side. If a keyboard does not tell the side, both keys count as held: then the key code of the
    /// event decides which one was pressed, and a dictation is never ended by mistake.
    init(flags: UInt) {
        self = []
        for (kind, left, right) in Self.sidedFlags where flags & kind != 0 {
            let sideIsKnown = flags & (left.flag | right.flag) != 0
            if !sideIsKnown || flags & left.flag != 0 { insert(left.key) }
            if !sideIsKnown || flags & right.flag != 0 { insert(right.key) }
        }
        if flags & Self.functionFlag != 0 { insert(.function) }
    }

    private typealias Side = (key: ModifierKey, flag: UInt)

    // Kind: `NSEvent.ModifierFlags`, with the same values in `CGEventFlags`.
    // Side: the `NX_DEVICE…KEYMASK` values of IOKit (IOLLEvent.h).
    private static var sidedFlags: [(kind: UInt, left: Side, right: Side)] {
        [
            (1 << 17, (.leftShift, 0x02), (.rightShift, 0x04)),
            (1 << 18, (.leftControl, 0x01), (.rightControl, 0x2000)),
            (1 << 19, (.leftOption, 0x20), (.rightOption, 0x40)),
            (1 << 20, (.leftCommand, 0x08), (.rightCommand, 0x10)),
        ]
    }

    private static var functionFlag: UInt { 1 << 23 }
}

/// A modifier key went down or up.
struct ModifierEvent: Sendable, Equatable {
    /// The key that changed; `nil` for a key the app does not know, such as Caps Lock.
    var key: ModifierKey?
    /// The modifier keys held after the change, as far as the flags tell.
    var held: Set<ModifierKey>

    init(key: ModifierKey?, held: Set<ModifierKey>) {
        self.key = key
        self.held = held
    }

    init(keyCode: UInt16, flags: UInt) {
        self.init(key: ModifierKey(keyCode: keyCode), held: Set(flags: flags))
    }
}

extension TriggerKey {
    /// One of the keys of every group must be held.
    var keyGroups: [Set<ModifierKey>] {
        let control: Set<ModifierKey> = [.leftControl, .rightControl]
        let option: Set<ModifierKey> = [.leftOption, .rightOption]
        let command: Set<ModifierKey> = [.leftCommand, .rightCommand]
        return switch self {
        case .rightOption: [[.rightOption]]
        case .rightCommand: [[.rightCommand]]
        case .rightShift: [[.rightShift]]
        case .function: [[.function]]
        case .controlOption: [control, option]
        case .functionControl: [[.function], control]
        case .functionOption: [[.function], option]
        case .functionCommand: [[.function], command]
        }
    }

    func isHeld(in held: Set<ModifierKey>) -> Bool {
        keyGroups.allSatisfy { !$0.isDisjoint(with: held) }
    }

    /// True if pressing `key` completed this trigger.
    func isCompleted(by key: ModifierKey, held: Set<ModifierKey>) -> Bool {
        held.contains(key) && keyGroups.contains { $0.contains(key) } && isHeld(in: held)
    }
}

/// Turns changes of modifier keys into "trigger pressed" and "trigger released".
///
/// Presses and releases always alternate. At most one trigger is active: a second one pressed
/// meanwhile is ignored until the first is released.
///
/// A trigger starts at once and ends when it is let go. Typing a letter meanwhile (Option + L for
/// "@" on some layouts) changes nothing: the logic never learns about it. Such a combination is held
/// so briefly that the workflow discards the recording as too short or without speech.
struct TriggerLogic {
    private(set) var triggers: Set<TriggerKey>
    /// The trigger being held.
    private(set) var active: TriggerKey?
    /// Whether the Fn key itself is held. Its flag alone does not tell: the system also sets it
    /// for arrow and function keys, so Control + arrow would look like Fn + Control.
    private var functionKeyHeld = false

    init(triggers: Set<TriggerKey>) {
        self.triggers = triggers
    }

    mutating func handle(_ event: ModifierEvent) -> TriggerSignal? {
        let functionFlag = event.held.contains(.function)
        functionKeyHeld = functionFlag && (functionKeyHeld || event.key == .function)
        var held = event.held
        if !functionKeyHeld { held.remove(.function) }

        if let active {
            return active.isHeld(in: held) ? nil : release()
        }
        guard let key = event.key,
              // In a fixed order, so that the same keys always give the same result.
              let trigger = TriggerKey.allCases.first(where: {
                  triggers.contains($0) && $0.isCompleted(by: key, held: held)
              })
        else { return nil }
        active = trigger
        return .pressed
    }

    /// The watchdog: compares with the keys that are really held right now. Catches a release whose
    /// event got lost, for example while another window came to the front. Never starts anything.
    mutating func check(held: Set<ModifierKey>) -> TriggerSignal? {
        if !held.contains(.function) { functionKeyHeld = false }
        guard let active, !active.isHeld(in: held) else { return nil }
        return release()
    }

    /// Changes the triggers. If the one being held is no longer among them, it counts as released.
    /// A new trigger that happens to be held already starts only when it is pressed again.
    mutating func setTriggers(_ triggers: Set<TriggerKey>) -> TriggerSignal? {
        self.triggers = triggers
        guard let active, !triggers.contains(active) else { return nil }
        return release()
    }

    /// Forgets all keys. A trigger being held counts as released.
    mutating func reset() -> TriggerSignal? {
        functionKeyHeld = false
        return active == nil ? nil : release()
    }

    private mutating func release() -> TriggerSignal {
        active = nil
        return .released
    }
}

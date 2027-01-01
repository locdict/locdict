import LocDictCore
import Testing
@testable import LocDictDesktop

/// Values as the system attaches them to key events: the kind of key plus the side.
private enum Flags {
    static let leftOption: UInt = 1 << 19 | 0x20
    static let rightOption: UInt = 1 << 19 | 0x40
    static let optionWithoutSide: UInt = 1 << 19
    static let leftControl: UInt = 1 << 18 | 0x01
    static let function: UInt = 1 << 23
    static let capsLock: UInt = 1 << 16
}

private enum Code {
    static let letterL: UInt16 = 37
    static let capsLock: UInt16 = 57
}

@Suite struct TriggerLogicTests {
    // MARK: Single keys

    @Test(arguments: [
        (TriggerKey.rightOption, ModifierKey.rightOption),
        (.rightCommand, .rightCommand),
        (.rightShift, .rightShift),
        (.function, .function),
    ])
    func pressAndReleaseGiveOneSignalEach(trigger: TriggerKey, key: ModifierKey) {
        var logic = TriggerLogic(triggers: [trigger])
        #expect(logic.handle(.init(key: key, held: [key])) == .pressed)
        #expect(logic.handle(.init(key: key, held: [])) == .released)
        #expect(logic.handle(.init(key: key, held: [key])) == .pressed)
    }

    @Test func repeatedEventsGiveOneSignal() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == .pressed)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [])) == .released)
        #expect(logic.handle(.init(key: .rightOption, held: [])) == nil)
    }

    @Test(arguments: [
        (TriggerKey.rightOption, ModifierKey.leftOption),
        (.rightCommand, .leftCommand),
        (.rightShift, .leftShift),
    ])
    func theLeftKeyDoesNotTrigger(trigger: TriggerKey, left: ModifierKey) {
        var logic = TriggerLogic(triggers: [trigger])
        #expect(logic.handle(.init(key: left, held: [left])) == nil)
        #expect(logic.handle(.init(key: left, held: [])) == nil)
    }

    @Test func releasingTheRightKeyCountsWhileTheLeftOneIsStillHeld() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.handle(.init(key: .leftOption, held: [.leftOption])) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [.leftOption, .rightOption])) == .pressed)
        #expect(logic.handle(.init(key: .rightOption, held: [.leftOption])) == .released)
    }

    // MARK: Pairs and several triggers

    @Test(arguments: [ModifierKey.leftControl, .rightControl], [ModifierKey.leftOption, .rightOption])
    func aPairTriggersOnEitherSideAndInEitherOrder(control: ModifierKey, option: ModifierKey) {
        var logic = TriggerLogic(triggers: [.controlOption])
        #expect(logic.handle(.init(key: control, held: [control])) == nil)
        #expect(logic.handle(.init(key: option, held: [control, option])) == .pressed)
        #expect(logic.handle(.init(key: control, held: [option])) == .released)
        #expect(logic.handle(.init(key: control, held: [control, option])) == .pressed)
    }

    @Test func aPairIsNotTriggeredByAnUnrelatedKey() {
        // Both keys are already held when the trigger is chosen; then Shift changes.
        var logic = TriggerLogic(triggers: [.controlOption])
        let pair: Set<ModifierKey> = [.leftControl, .leftOption]
        #expect(logic.handle(.init(key: .leftShift, held: pair.union([.leftShift]))) == nil)
        #expect(logic.handle(.init(key: nil, held: pair)) == nil)
    }

    @Test func eitherOfTwoTriggersWorksAndTheyDoNotOverlap() {
        var logic = TriggerLogic(triggers: [.rightOption, .rightCommand])
        #expect(logic.handle(.init(key: .rightCommand, held: [.rightCommand])) == .pressed)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightCommand, .rightOption])) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightCommand])) == nil)
        #expect(logic.handle(.init(key: .rightCommand, held: [])) == .released)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == .pressed)
        #expect(logic.handle(.init(key: .rightOption, held: [])) == .released)
    }

    // MARK: Part of a key combination

    @Test func typingALetterNeitherStartsNorEndsADictation() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.handle(.init(keyCode: Code.letterL, flags: 0)) == nil)
        #expect(logic.handle(.init(keyCode: Code.letterL, flags: Flags.rightOption)) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == .pressed)
        #expect(logic.handle(.init(keyCode: Code.letterL, flags: Flags.rightOption)) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [])) == .released)
    }

    @Test func controlAndArrowDoesNotLookLikeFunctionAndControl() {
        // While an arrow key is held, the system reports the Fn flag without the Fn key.
        var logic = TriggerLogic(triggers: [.function, .functionControl])
        #expect(logic.handle(.init(keyCode: 59, flags: Flags.leftControl | Flags.function)) == nil)
        #expect(logic.handle(.init(keyCode: 59, flags: Flags.function)) == nil)
    }

    @Test func functionAndControlTriggersWithTheRealFunctionKey() {
        var logic = TriggerLogic(triggers: [.functionControl])
        #expect(logic.handle(.init(keyCode: 63, flags: Flags.function)) == nil)
        #expect(logic.handle(.init(keyCode: 59, flags: Flags.function | Flags.leftControl)) == .pressed)
        #expect(logic.handle(.init(keyCode: 63, flags: Flags.leftControl)) == .released)
    }

    // MARK: Watchdog, changes, reset

    @Test func theCheckReportsALostReleaseOnce() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.check(held: []) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == .pressed)
        #expect(logic.check(held: [.rightOption]) == nil)
        #expect(logic.check(held: []) == .released)
        #expect(logic.check(held: []) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [])) == nil)
    }

    @Test func theCheckNeverStartsADictation() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.check(held: [.rightOption]) == nil)
        #expect(logic.active == nil)
    }

    @Test func removingTheHeldTriggerReleasesIt() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == .pressed)
        #expect(logic.setTriggers([.rightCommand]) == .released)
        #expect(logic.handle(.init(key: .rightOption, held: [])) == nil)
        #expect(logic.handle(.init(key: .rightCommand, held: [.rightCommand])) == .pressed)
    }

    @Test func addingATriggerKeepsTheHeldOne() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == .pressed)
        #expect(logic.setTriggers([.rightOption, .rightCommand]) == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [])) == .released)
    }

    @Test func resetReleasesOnlyAHeldTrigger() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.reset() == nil)
        #expect(logic.handle(.init(key: .rightOption, held: [.rightOption])) == .pressed)
        #expect(logic.reset() == .released)
        #expect(logic.reset() == nil)
    }

    // MARK: Reading the system's values

    @Test func flagsTellTheSide() {
        #expect(Set<ModifierKey>(flags: Flags.leftOption) == [.leftOption])
        #expect(Set<ModifierKey>(flags: Flags.rightOption) == [.rightOption])
        #expect(Set<ModifierKey>(flags: Flags.leftOption | Flags.rightOption) == [.leftOption, .rightOption])
        #expect(Set<ModifierKey>(flags: 0).isEmpty)
    }

    @Test func withoutASideTheKeyCodeDecides() {
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.handle(.init(keyCode: 58, flags: Flags.optionWithoutSide)) == nil)
        #expect(logic.handle(.init(keyCode: 58, flags: 0)) == nil)
        #expect(logic.handle(.init(keyCode: 61, flags: Flags.optionWithoutSide)) == .pressed)
        #expect(logic.handle(.init(keyCode: 61, flags: 0)) == .released)
    }

    @Test func withoutASideADictationEndsWhenBothKeysAreUp() {
        // The flags do not tell which of the two went up, so the dictation goes on until both are up.
        var logic = TriggerLogic(triggers: [.rightOption])
        #expect(logic.handle(.init(keyCode: 61, flags: Flags.optionWithoutSide)) == .pressed)
        #expect(logic.handle(.init(keyCode: 58, flags: Flags.optionWithoutSide)) == nil)
        #expect(logic.handle(.init(keyCode: 61, flags: Flags.optionWithoutSide)) == nil)
        #expect(logic.handle(.init(keyCode: 58, flags: 0)) == .released)
    }

    @Test func capsLockIsIgnored() {
        #expect(ModifierEvent(keyCode: Code.capsLock, flags: Flags.capsLock) == ModifierEvent(key: nil, held: []))
    }
}

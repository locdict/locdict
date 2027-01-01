import Foundation
import LocDictCore
import Synchronization
import Testing

@testable import LocDictAudio

/// Muting during a dictation, with loudspeakers made of code. The sound of the Mac on which the
/// tests run is never touched.
@Suite(.timeLimit(.minutes(1))) final class OutputMuterTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "OutputMuterTests-\(UUID().uuidString)")
    private var file: URL { AppPaths(root: folder).mutedOutput }
    private var isNoted: Bool { FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// A new one with the same file is what the app has after a restart.
    private func muter(_ speakers: FakeSpeakers, limit: TimeInterval = 30) -> OutputMuter {
        OutputMuter(hardware: speakers, file: file, limit: limit, sleep: realSleep)
    }

    // MARK: Muting and restoring

    @Test func theMuteSwitchIsUsedIfThereIsOne() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false, volumes: [0: 0.4])])
        let muter = muter(speakers)
        await muter.mute()
        #expect(speakers["desk"] == .init(muted: true, volumes: [0: 0.4]))
        #expect(isNoted)
        await muter.restore()
        #expect(speakers["desk"] == .init(muted: false, volumes: [0: 0.4]))
        #expect(!isNoted)
    }

    @Test func withoutASwitchEveryChannelGetsItsVolumeBack() async {
        let speakers = FakeSpeakers(["desk": .init(volumes: [1: 0.4, 2: 0.7])])
        let muter = muter(speakers)
        await muter.mute()
        #expect(speakers["desk"] == .init(volumes: [1: 0, 2: 0]))
        await muter.restore()
        #expect(speakers["desk"] == .init(volumes: [1: 0.4, 2: 0.7]))
        #expect(!isNoted)
    }

    @Test(arguments: [FakeSpeakers.Fault.refusesSwitch, .ignoresSwitch])
    func aSwitchThatDoesNotWorkIsReplacedByTheVolume(fault: FakeSpeakers.Fault) async {
        let speakers = FakeSpeakers(["desk": .init(muted: false, volumes: [0: 0.4])], fault: fault)
        let muter = muter(speakers)
        await muter.mute()
        #expect(speakers["desk"] == .init(muted: false, volumes: [0: 0]))
        await muter.restore()
        #expect(speakers["desk"] == .init(muted: false, volumes: [0: 0.4]))
        #expect(!isNoted)
    }

    @Test func aPartlySetVolumeIsUndoneAtOnce() async {
        let speakers = FakeSpeakers(["desk": .init(volumes: [1: 0.4, 2: 0.7])], fault: .refusesSilenceOnChannel2)
        await muter(speakers).mute()
        #expect(speakers["desk"] == .init(volumes: [1: 0.4, 2: 0.7]))
        #expect(!isNoted)
    }

    @Test func aDeviceWithoutControlsAndNoDeviceAtAllAreLeftAlone() async {
        for speakers in [FakeSpeakers(["desk": .init()]), FakeSpeakers([:])] {
            let muter = muter(speakers)
            await muter.mute()
            await muter.restore()
            #expect(speakers.changeCount == 0)
            #expect(!isNoted)
        }
    }

    @Test func callingTwiceOrWithoutMutingIsHarmless() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false)])
        let muter = muter(speakers)
        await muter.restore()
        await muter.restoreAfterCrash()
        #expect(speakers.contactCount == 0)

        await muter.mute()
        await muter.mute()
        await muter.restoreAfterCrash()  // Too late: must not turn on the sound in a dictation.
        #expect(speakers["desk"]?.muted == true)
        await muter.restore()
        #expect(speakers["desk"]?.muted == false)
        let changes = speakers.changeCount
        await muter.restore()
        #expect(speakers.changeCount == changes)
    }

    @Test func aChangeThatTakesEffectLateIsStillUndone() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false)], fault: .slow(readings: 5))
        let muter = muter(speakers)
        await muter.mute()
        await muter.restore()
        for _ in 0..<10 { _ = speakers.isMuted("desk") }  // Whatever is still on its way arrives.
        #expect(speakers["desk"]?.muted == false)
        #expect(!isNoted)
    }

    // MARK: The user has the last word

    @Test(arguments: [
        FakeSpeakers.Device(muted: true, volumes: [0: 0.4]), .init(volumes: [0: 0]), .init(volumes: [1: 0, 2: 0]),
    ])
    func whatWasSilentBeforeStaysSilent(device: FakeSpeakers.Device) async {
        let speakers = FakeSpeakers(["desk": device])
        let muter = muter(speakers)
        await muter.mute()
        await muter.restore()
        #expect(speakers["desk"] == device)
        #expect(speakers.changeCount == 0)
        #expect(!isNoted)
    }

    @Test func aVolumeChosenMeanwhileStays() async {
        let speakers = FakeSpeakers(["desk": .init(volumes: [1: 0.4, 2: 0.7])])
        let muter = muter(speakers)
        await muter.mute()
        speakers["desk"]?.volumes = [1: 0.1, 2: 0.1]
        await muter.restore()
        #expect(speakers["desk"]?.volumes == [1: 0.1, 2: 0.1])
        #expect(!isNoted)
    }

    @Test func aVolumeChosenWhileTheSwitchIsOnStays() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false, volumes: [0: 0.4])])
        let muter = muter(speakers)
        await muter.mute()
        speakers["desk"]?.volumes = [0: 0.2]
        await muter.restore()
        #expect(speakers["desk"] == .init(muted: false, volumes: [0: 0.2]))
    }

    @Test func soundTurnedOnMeanwhileStaysOn() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false)])
        let muter = muter(speakers)
        await muter.mute()
        speakers["desk"]?.muted = false
        let changes = speakers.changeCount
        await muter.mute()  // Must not silence it again either.
        await muter.restore()
        #expect(speakers["desk"]?.muted == false)
        #expect(speakers.changeCount == changes)

        // And what the user mutes afterwards is the user's own.
        speakers["desk"]?.muted = true
        await muter.restore()
        await self.muter(speakers).restoreAfterCrash()
        #expect(speakers["desk"]?.muted == true)
    }

    // MARK: Another device

    @Test func afterASwitchOfDevicesTheOldOneIsRestoredAndTheNewOneLeftAlone() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false), "headset": .init(muted: true)])
        let muter = muter(speakers)
        await muter.mute()
        speakers.defaultDevice = "headset"
        await muter.mute()
        await muter.restore()
        #expect(speakers["desk"]?.muted == false)
        #expect(speakers["headset"]?.muted == true)
        #expect(!isNoted)
    }

    @Test func aDeviceUnpluggedWhileSilentIsRestoredWhenItIsBack() async {
        let speakers = FakeSpeakers(["headset": .init(volumes: [0: 0.6]), "desk": .init(muted: false)], default: "headset")
        let muter = muter(speakers)
        await muter.mute()
        let unplugged = speakers["headset"]
        speakers["headset"] = nil
        speakers.defaultDevice = "desk"
        await muter.restore()
        #expect(speakers["desk"]?.muted == false)
        #expect(isNoted)

        // Other devices are silenced as usual in the meantime.
        await muter.mute()
        #expect(speakers["desk"]?.muted == true)
        speakers["headset"] = unplugged
        await muter.restore()
        #expect(speakers["desk"]?.muted == false)
        #expect(speakers["headset"]?.volumes == [0: 0.6])
        #expect(!isNoted)
    }

    // MARK: Crash

    @Test(arguments: [FakeSpeakers.Device(muted: false), .init(volumes: [1: 0.4, 2: 0.7])])
    func afterACrashTheNextStartRestoresTheSound(device: FakeSpeakers.Device) async {
        let speakers = FakeSpeakers(["desk": device])
        await muter(speakers).mute()
        #expect(speakers["desk"] != device)

        await muter(speakers).restoreAfterCrash()
        #expect(speakers["desk"] == device)
        #expect(!isNoted)
    }

    @Test func afterACrashTheUsersOwnChangeStays() async {
        let speakers = FakeSpeakers(["desk": .init(volumes: [0: 0.4])])
        await muter(speakers).mute()
        speakers["desk"]?.volumes = [0: 0.9]
        await muter(speakers).restoreAfterCrash()
        #expect(speakers["desk"]?.volumes == [0: 0.9])
        #expect(!isNoted)
    }

    /// The first dictation may come before the app has looked after the crash.
    @Test func aDictationRightAfterACrashStillKnowsTheOldVolume() async {
        let speakers = FakeSpeakers(["desk": .init(volumes: [0: 0.4])])
        await muter(speakers).mute()
        let next = muter(speakers)
        await next.mute()
        await next.restore()
        #expect(speakers["desk"]?.volumes == [0: 0.4])
        #expect(!isNoted)
    }

    @Test func theNoteIsWrittenBeforeTheChangeAndIsPrivate() async throws {
        let speakers = FakeSpeakers(["desk": .init(muted: false)])
        let notedBefore = Mutex(false)
        let path = file.path(percentEncoded: false)
        speakers.onChange { notedBefore.withLock { $0 = FileManager.default.fileExists(atPath: path) } }
        await muter(speakers).mute()
        #expect(notedBefore.withLock { $0 })
        let rights = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(rights == 0o600)
    }

    @Test func withoutANoteNothingIsSilenced() async throws {
        // A file where the folder should be: nothing can be written there.
        try Data().write(to: folder)
        let speakers = FakeSpeakers(["desk": .init(muted: false, volumes: [0: 0.4])])
        await muter(speakers).mute()
        #expect(speakers.changeCount == 0)
    }

    @Test func anUnreadableNoteDoesNoHarm() async throws {
        try PrivateFile(file).write(Data("?".utf8))
        let speakers = FakeSpeakers(["desk": .init(muted: false)])
        let muter = muter(speakers)
        await muter.restoreAfterCrash()
        #expect(speakers.contactCount == 0)
        await muter.mute()
        await muter.restore()
        #expect(speakers["desk"]?.muted == false)
        #expect(!isNoted)
    }

    // MARK: A hanging audio system

    @Test func aHangingAudioSystemHoldsNothingUpAndLateMutingIsSkipped() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false)])
        speakers.hang()
        let muter = muter(speakers, limit: 0.02)
        await muter.mute()
        #expect(await eventually { speakers.contactCount == 1 })
        await muter.restore()  // Both return although nothing was answered.
        await muter.mute()
        #expect(speakers.contactCount == 1)

        // Of the two only the second is still wanted. The first would add two changes.
        speakers.recover()
        #expect(await eventually { speakers["desk"]?.muted == true })
        #expect(speakers.changeCount == 1)
        await muter.restore()
        #expect(await eventually { speakers["desk"]?.muted == false })
    }

    @Test func aRestoreThatHangsIsMadeUpFor() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false)])
        let muter = muter(speakers, limit: 1)
        await muter.mute()
        #expect(await eventually { speakers["desk"]?.muted == true })
        speakers.hang()
        await muter.restore()
        #expect(speakers["desk"]?.muted == true)
        #expect(isNoted)  // Quitting now would leave it to the next start.

        speakers.recover()
        #expect(await eventually { speakers["desk"]?.muted == false })
    }

    /// Swift runs all tasks on about as many threads as there are processor cores. None of them
    /// may be lost to a hanging audio system.
    @Test func manyHangingCallsDoNotFreezeTheApp() async {
        let speakers = FakeSpeakers(["desk": .init(muted: false)])
        speakers.hang()
        let muters = (0..<2 * ProcessInfo.processInfo.activeProcessorCount).map { number in
            OutputMuter(hardware: speakers, file: folder.appending(path: "\(number)"), limit: 0.02, sleep: realSleep)
        }
        await withTaskGroup { group in
            for muter in muters { group.addTask { await muter.mute() } }
        }
        for muter in muters { await muter.restore() }
        speakers.recover()
        #expect(speakers["desk"]?.muted == false)
    }
}

// MARK: - Loudspeakers made of code

final class FakeSpeakers: OutputHardware {
    struct Device: Sendable, Equatable {
        /// `nil`: no mute switch.
        var muted: Bool?
        var volumes: [Int: Float]?
    }

    enum Fault: Sendable, Equatable {
        case none
        /// The mute switch reports an error.
        case refusesSwitch
        /// The mute switch reports success, but nothing happens.
        case ignoresSwitch
        case refusesSilenceOnChannel2
        /// The mute switch takes effect only after its position was read this many times.
        case slow(readings: Int)
    }

    private struct State {
        var devices: [String: Device]
        var defaultDevice: String?
        var contacts = 0
        var changes = 0
        var hanging = false
        var late: (muted: Bool, readings: Int)?
        var onChange: @Sendable () -> Void = {}
    }

    private let state: Mutex<State>
    private let fault: Fault
    private let answered = NSCondition()

    init(_ devices: [String: Device], default device: String = "desk", fault: Fault = .none) {
        state = Mutex(State(devices: devices, defaultDevice: devices.isEmpty ? nil : device))
        self.fault = fault
    }

    /// What the user sees and changes; not counted as a contact.
    subscript(device: String) -> Device? {
        get { state.withLock { $0.devices[device] } }
        set { state.withLock { $0.devices[device] = newValue } }
    }
    var defaultDevice: String? {
        get { state.withLock { $0.defaultDevice } }
        set { state.withLock { $0.defaultDevice = newValue } }
    }
    /// All calls, and those that wanted to change something.
    var contactCount: Int { state.withLock { $0.contacts } }
    var changeCount: Int { state.withLock { $0.changes } }

    func onChange(_ action: @escaping @Sendable () -> Void) { state.withLock { $0.onChange = action } }

    /// From now on no call comes back before `recover()`.
    func hang() { state.withLock { $0.hanging = true } }

    func recover() {
        answered.withLock {
            state.withLock { $0.hanging = false }
            answered.broadcast()
        }
    }

    private func contact() {
        state.withLock { $0.contacts += 1 }
        answered.withLock {
            while state.withLock({ $0.hanging }) { answered.wait() }
        }
    }

    private func change() {
        contact()
        let action = state.withLock { state in
            state.changes += 1
            return state.onChange
        }
        action()
    }

    func defaultOutput() -> String? {
        contact()
        return defaultDevice
    }

    func isMuted(_ device: String) -> Bool? {
        contact()
        return state.withLock { state in
            if let late = state.late {
                state.late = late.readings > 1 ? (late.muted, late.readings - 1) : nil
                if late.readings == 1 { state.devices[device]?.muted = late.muted }
            }
            return state.devices[device]?.muted
        }
    }

    func setMuted(_ muted: Bool, _ device: String) -> Bool {
        change()
        return state.withLock { state in
            guard state.devices[device]?.muted != nil, fault != .refusesSwitch else { return false }
            switch fault {
            case .ignoresSwitch: break
            case .slow(let readings): state.late = (muted, readings)
            default: state.devices[device]?.muted = muted
            }
            return true
        }
    }

    func volumes(_ device: String) -> [Int: Float]? {
        contact()
        return self[device]?.volumes
    }

    func setVolumes(_ volumes: [Int: Float], _ device: String) -> Bool {
        change()
        return state.withLock { state in
            guard state.devices[device]?.volumes != nil else { return false }
            var complete = true
            for (channel, volume) in volumes {
                if fault == .refusesSilenceOnChannel2, channel == 2, volume == 0 {
                    complete = false
                } else {
                    state.devices[device]?.volumes?[channel] = volume
                }
            }
            return complete
        }
    }
}

/// What can leave a device silent: it goes away at the wrong moment, or the audio system refuses once.
@Suite(.timeLimit(.minutes(1))) final class OutputMuterRecoveryTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "MuterRecovery-\(UUID().uuidString)")
    private var file: URL { AppPaths(root: folder).mutedOutput }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func muter(_ speakers: any OutputHardware) -> OutputMuter {
        OutputMuter(hardware: speakers, file: file, limit: 30, sleep: realSleep)
    }

    /// Bluetooth headphones: silenced, switched off during the dictation, back later. The next
    /// dictation runs with the setting switched off, or is shorter than 0.45 s: only `restore` is
    /// called, never `mute`. The same call comes when the app quits.
    @Test func headphonesThatComeBackGetTheirSoundBackWithTheNextRestore() async {
        let speakers = FakeSpeakers(["headset": .init(muted: false), "desk": .init(muted: false)], default: "headset")
        let muter = muter(speakers)
        await muter.mute()
        let unplugged = speakers["headset"]
        speakers["headset"] = nil
        speakers.defaultDevice = "desk"
        await muter.restore()

        speakers["headset"] = unplugged
        speakers.defaultDevice = "headset"
        await muter.restore()
        await muter.restore()
        #expect(speakers["headset"]?.muted == false, "headphones are back and stay silent")
    }

    /// The device goes away in the 0.3 s in which the app waits for the change to take effect
    /// (Bluetooth changes its profile about then). It took the change with it.
    @Test func aDeviceThatGoesAwayRightAfterMutingIsNotForgotten() async {
        let speakers = VanishingSpeaker()
        let muter = muter(speakers)
        await muter.mute()
        let noted = FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        speakers.comeBack()
        await muter.restore()
        #expect(noted, "the note is gone although the device is silent")
        #expect(speakers.muted == false, "the device is back, silent, and nobody knows")
    }

    /// One refusal of the audio system when the sound is to come back.
    @Test func aRestoreThatWasRefusedOnceIsTriedAgain() async {
        let speakers = VanishingSpeaker(vanishes: false, refusals: 1)
        let muter = muter(speakers)
        await muter.mute()
        #expect(speakers.muted)
        await muter.restore()
        await muter.restore()  // The next short dictation, or quitting the app.
        #expect(speakers.muted == false, "still silent")
    }
}

/// One loudspeaker with a mute switch.
private final class VanishingSpeaker: OutputHardware {
    private struct State {
        var muted = false
        var connected = true
        var refusals: Int
    }
    private let state: Mutex<State>
    private let vanishes: Bool

    init(vanishes: Bool = true, refusals: Int = 0) {
        self.vanishes = vanishes
        state = Mutex(State(refusals: refusals))
    }

    var muted: Bool { state.withLock { $0.muted } }
    func comeBack() { state.withLock { $0.connected = true } }

    func defaultOutput() -> String? { "headset" }
    func isMuted(_ device: String) -> Bool? { state.withLock { $0.connected ? $0.muted : nil } }
    func setMuted(_ muted: Bool, _ device: String) -> Bool {
        state.withLock { state in
            guard state.connected else { return false }
            if !muted, state.refusals > 0 {
                state.refusals -= 1
                return false
            }
            state.muted = muted
            if muted, vanishes { state.connected = false }
            return true
        }
    }
    func volumes(_ device: String) -> [Int: Float]? { nil }
    func setVolumes(_ volumes: [Int: Float], _ device: String) -> Bool { false }
}

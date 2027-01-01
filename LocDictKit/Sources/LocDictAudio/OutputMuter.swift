import CoreAudio
import Foundation
import LocDictCore
import Synchronization

/// Silences the loudspeaker during a dictation, so that music or a video does not get into the
/// microphone.
///
/// The user has the last word: only what was changed here is changed back, and only if it is still
/// the way it was left. What was changed is noted in a file before it happens, so it can be undone
/// even after a crash.
///
/// Every contact with the audio system happens on a queue of its own, in order, because any of
/// these calls may block forever when the system's audio service hangs. This actor only waits for
/// it, with a time limit. If muting comes through late, the waiting restore follows at once.
public actor OutputMuter {
    private let worker: OutputWorker
    private let limit: TimeInterval
    private let sleep: Sleeper
    private let queue = DispatchQueue(label: "output", qos: .userInitiated)
    /// Set from `mute` to `restore`.
    private var order: MuteOrder?

    /// - Parameters:
    ///   - file: Where to note what was changed. The file exists only while there is something to undo.
    ///   - limit: Longest time in seconds each call waits for the audio system.
    public init(file: URL, limit: TimeInterval = 0.5) {
        self.init(hardware: SystemOutputHardware(), file: file, limit: limit, sleep: realSleep)
    }

    init(hardware: any OutputHardware, file: URL, limit: TimeInterval, sleep: @escaping Sleeper) {
        worker = OutputWorker(hardware: hardware, file: PrivateFile(file))
        self.limit = limit
        self.sleep = sleep
    }

    /// Silences the current default output device until `restore`. Does nothing if it is silent
    /// already, cannot be silenced, or `mute` was called before.
    public func mute() async {
        guard order == nil else { return }
        let order = MuteOrder()
        self.order = order
        await run { $0.mute(order) }
    }

    /// Undoes `mute`, and whatever an earlier `restore` could not undo: a device that was away
    /// then, or an audio system that refused. While there is nothing to undo, the audio system is
    /// not asked.
    public func restore() async {
        order?.withdraw()
        order = nil
        await run { $0.restore() }
    }

    /// Undoes what an earlier run of the app left behind because it crashed or was killed. To be
    /// called once when the app starts. If nothing was left behind, the audio system is not asked.
    public func restoreAfterCrash() async {
        // A dictation is already running: its `restore` takes care of everything.
        guard order == nil else { return }
        await run { $0.restore() }
    }

    private func run(_ job: @escaping @Sendable (OutputWorker) -> Void) async {
        let done = FirstAnswer<Void>()
        queue.async { [worker] in
            job(worker)
            done.give(())
        }
        await done.value(within: limit, sleep: sleep, otherwise: ())
    }
}

/// One call of `mute`. Withdrawn as soon as the sound is wanted again, so that muting which was
/// held up until then does not happen at all.
private final class MuteOrder: Sendable {
    private let withdrawn = Atomic(false)

    var isWithdrawn: Bool { withdrawn.load(ordering: .acquiring) }
    func withdraw() { withdrawn.store(true, ordering: .releasing) }
}

// MARK: - Hardware boundary

/// The part of the audio system that muting needs. Devices are named by their permanent
/// identifier. Every call may block. `nil` also means: the device is gone or does not answer.
protocol OutputHardware: Sendable {
    func defaultOutput() -> String?
    /// Position of the mute switch, `nil` if there is none.
    func isMuted(_ device: String) -> Bool?
    /// Returns whether the device accepted this. The change itself may take effect later.
    func setMuted(_ muted: Bool, _ device: String) -> Bool
    /// The adjustable volumes by channel, from 0 to 1. `nil` if there are none.
    func volumes(_ device: String) -> [Int: Float]?
    func setVolumes(_ volumes: [Int: Float], _ device: String) -> Bool
}

// MARK: - Rules

/// One device that was silenced, and how to undo it.
struct OutputChange: Codable, Equatable, Sendable {
    var device: String
    /// The volumes before they were set to 0. `nil` if the mute switch was used.
    var volumes: [Int: Float]?
}

/// Decides what to change and what to change back. Runs on the queue of `OutputMuter` only.
///
/// The file is the only memory. It is a list because a device can be unplugged while it is silent:
/// its entry waits until the device is back, while others are silenced in the meantime.
private struct OutputWorker: Sendable {
    let hardware: any OutputHardware
    let file: PrivateFile

    func mute(_ order: MuteOrder) {
        guard !order.isWithdrawn, let device = hardware.defaultOutput() else { return }
        restore(except: device)
        if let leftOver = changes().first(where: { $0.device == device }) {
            // Still silent because of an earlier `mute`: the next `restore` undoes that one.
            guard isSilent(leftOver) == false else { return }
            forget(leftOver)
        }

        guard hardware.isMuted(device) != true else { return }
        if silence(OutputChange(device: device), order) { return }
        // A note that stayed means: the switch could not be taken back for certain. Nothing more
        // is tried on this device; the next `restore` looks after it.
        guard !changes().contains(where: { $0.device == device }) else { return }
        // No usable mute switch.
        if let volumes = hardware.volumes(device), volumes.values.contains(where: { $0 > 0 }) {
            _ = silence(OutputChange(device: device, volumes: volumes), order)
        }
    }

    /// Undoes all changes, except on the given device.
    func restore(except spared: String? = nil) {
        for change in changes() where change.device != spared {
            switch isSilent(change) {
            case nil: break  // Not connected at the moment. Try again next time.
            case false?: forget(change)  // The user turned the sound on: leave it alone.
            case true?:
                if undo(change), takesEffect({ isSilent(change) == false }) { forget(change) }
            }
        }
    }

    private func silence(_ change: OutputChange, _ order: MuteOrder) -> Bool {
        // The note comes first. If it cannot be written, a crash would leave the Mac silent.
        if change.volumes == nil, hardware.isMuted(change.device) == nil { return false }
        guard !order.isWithdrawn, note(change) else { return false }
        let accepted =
            if let volumes = change.volumes {
                hardware.setVolumes(volumes.mapValues { _ in 0 }, change.device)
            } else {
                hardware.setMuted(true, change.device)
            }
        if accepted, takesEffect({ isSilent(change) == true }) { return true }
        // Also undoes a part that succeeded, or a change that is still on its way. The note goes
        // only when the device is seen with its sound on: a device that went away in this moment
        // keeps its note, or it would come back silent with nothing left to remember why.
        _ = undo(change)
        if takesEffect({ isSilent(change) == false }) { forget(change) }
        return false
    }

    private func undo(_ change: OutputChange) -> Bool {
        if let volumes = change.volumes {
            hardware.setVolumes(volumes, change.device)
        } else {
            hardware.setMuted(false, change.device)
        }
    }

    /// Whether the device is the way `silence` left it. `nil` if it does not answer.
    private func isSilent(_ change: OutputChange) -> Bool? {
        if change.volumes == nil { return hardware.isMuted(change.device) }
        return hardware.volumes(change.device)?.values.allSatisfy { $0 == 0 }
    }

    /// The audio system may carry out a change some time after accepting it. Without waiting, a
    /// `restore` right after `mute` would find the sound still on, take that for the user's wish,
    /// and the Mac would then fall silent for good.
    private func takesEffect(_ condition: () -> Bool) -> Bool {
        for _ in 0..<30 {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return condition()
    }

    // MARK: The file

    private func changes() -> [OutputChange] {
        file.read().flatMap { try? JSONDecoder().decode([OutputChange].self, from: $0) } ?? []
    }

    private func note(_ change: OutputChange) -> Bool { save(changes() + [change]) }

    private func forget(_ change: OutputChange) { _ = save(changes().filter { $0 != change }) }

    private func save(_ changes: [OutputChange]) -> Bool {
        do {
            if changes.isEmpty {
                try FileManager.default.removeItem(at: file.url)
            } else {
                try file.write(JSONEncoder().encode(changes))
            }
            return true
        } catch {
            return false
        }
    }
}

// MARK: - The real loudspeaker

/// Uses the device's own controls (Core Audio): the mute switch, and `VolumeScalar` for the volume.
///
/// `VolumeScalar` was chosen over the "virtual main volume" of AudioToolbox, which is a
/// convenience on top of the same controls. For devices with one control per channel, that one
/// keeps the balance by the ratio of the channels, and at volume 0 there is no ratio left. Here
/// every channel gets exactly its own value back.
struct SystemOutputHardware: OutputHardware {
    func defaultOutput() -> String? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let device: AudioObjectID? = system.value(.global(kAudioHardwarePropertyDefaultOutputDevice), initial: 0)
        return device.flatMap { $0.string(.global(kAudioDevicePropertyDeviceUID)) }
    }

    func isMuted(_ device: String) -> Bool? {
        connected(device)?.value(.output(kAudioDevicePropertyMute), initial: UInt32(0)).map { $0 != 0 }
    }

    func setMuted(_ muted: Bool, _ device: String) -> Bool {
        connected(device)?.set(.output(kAudioDevicePropertyMute), to: UInt32(muted ? 1 : 0)) ?? false
    }

    func volumes(_ device: String) -> [Int: Float]? {
        guard let device = connected(device) else { return nil }
        // A device has one control for everything (element 0), or one per channel (from 1).
        if let volume = device.adjustableVolume(element: 0) { return [0: volume] }
        let count = device.channelCount(.output(kAudioDevicePropertyStreamConfiguration))
        guard count > 0 else { return nil }
        var volumes: [Int: Float] = [:]
        for channel in 1...count {
            volumes[channel] = device.adjustableVolume(element: channel)
        }
        return volumes.isEmpty ? nil : volumes
    }

    func setVolumes(_ volumes: [Int: Float], _ device: String) -> Bool {
        guard let device = connected(device) else { return false }
        var complete = true
        for (element, volume) in volumes where !device.set(.volume(element), to: volume) {
            complete = false
        }
        return complete
    }

    private func connected(_ device: String) -> AudioObjectID? {
        AudioObjectID.device(uid: device).flatMap { $0.isAlive ? $0 : nil }
    }
}

extension AudioObjectPropertyAddress {
    fileprivate static func output(_ selector: AudioObjectPropertySelector) -> Self {
        Self(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    }

    fileprivate static func volume(_ element: Int) -> Self {
        Self(
            mSelector: kAudioDevicePropertyVolumeScalar, mScope: kAudioObjectPropertyScopeOutput,
            mElement: AudioObjectPropertyElement(element))
    }
}

extension AudioObjectID {
    fileprivate func adjustableVolume(element: Int) -> Float? {
        isSettable(.volume(element)) ? value(.volume(element), initial: Float(0)) : nil
    }

    private func isSettable(_ address: AudioObjectPropertyAddress) -> Bool {
        var address = address
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(self, &address)
            && AudioObjectIsPropertySettable(self, &address, &settable) == noErr && settable.boolValue
    }

    /// Changes a property of fixed size. Returns whether the system accepted it.
    fileprivate func set<T: BitwiseCopyable>(_ address: AudioObjectPropertyAddress, to value: T) -> Bool {
        guard isSettable(address) else { return false }
        var address = address
        var value = value
        return AudioObjectSetPropertyData(self, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
    }
}

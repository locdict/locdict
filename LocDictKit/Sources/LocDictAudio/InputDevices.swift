import CoreAudio
import Foundation
import LocDictCore

/// A device that can record sound.
public struct InputDevice: Sendable, Equatable, Identifiable {
    /// Identifies the device permanently, also after it was unplugged or the Mac was restarted.
    public var id: String
    public var name: String
    /// The microphone inside the Mac itself. A headset in the headphone jack does not count.
    public var isBuiltIn: Bool
    public var isBluetooth: Bool

    public init(id: String, name: String, isBuiltIn: Bool = false, isBluetooth: Bool = false) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.isBluetooth = isBluetooth
    }
}

/// The input devices connected at one moment.
public struct InputDevices: Sendable, Equatable {
    public var all: [InputDevice]
    /// `id` of the input device selected in the system settings.
    public var systemDefault: InputDevice.ID?

    public init(all: [InputDevice], systemDefault: InputDevice.ID? = nil) {
        self.all = all
        self.systemDefault = systemDefault
    }

    /// The device a dictation should use: the chosen one if it is connected, otherwise the
    /// built-in microphone, otherwise the system default. `nil` when there is none.
    ///
    /// Unless the user chose otherwise, the built-in microphone comes before the system default,
    /// because macOS makes headphones and displays the default as soon as they are connected.
    /// Those start slowly, and opening the microphone of Bluetooth headphones switches their
    /// music to telephone quality.
    public func device(for choice: MicrophoneChoice) -> InputDevice? {
        let builtIn = all.first { $0.isBuiltIn }
        let standard = all.first { $0.id == systemDefault }
        let chosen =
            switch choice {
            case .preferBuiltIn: builtIn
            case .systemDefault: standard
            case .device(let uid): all.first { $0.id == uid }
            }
        // The default may name a device that is already gone. Any other one is better than none.
        return chosen ?? builtIn ?? standard ?? all.first
    }

    /// Asks the system. Opens nothing and needs no permission.
    ///
    /// Waits for the audio system, which may take long to answer or never do so. Never call this
    /// on the main thread, and not in a `Task` either: Swift has only a few threads for all tasks
    /// together, and each one that hangs here is lost. Use a dispatch queue of your own.
    public static func current() -> InputDevices {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let devices: [AudioObjectID] = system.array(.global(kAudioHardwarePropertyDevices))
        let standard: AudioObjectID? = system.value(.global(kAudioHardwarePropertyDefaultInputDevice), initial: 0)
        return InputDevices(
            all: devices.compactMap(InputDevice.init(device:)),
            systemDefault: standard.flatMap { $0.string(.global(kAudioDevicePropertyDeviceUID)) })
    }
}

extension InputDevice {
    /// Reads the description of a device. `nil` if it cannot record or is not usable.
    fileprivate init?(device: AudioObjectID) {
        guard device.isAlive, device.inputChannelCount > 0,
            device.value(.global(kAudioDevicePropertyIsHidden), initial: UInt32(0)) ?? 0 == 0,
            let id = device.string(.global(kAudioDevicePropertyDeviceUID))
        else { return nil }
        let transport = device.value(.global(kAudioDevicePropertyTransportType), initial: UInt32(0))
        let source = device.value(.input(kAudioDevicePropertyDataSource), initial: UInt32(0))
        let externalMicrophone: UInt32 = 0x656D_6963  // 'emic', a microphone in the headphone jack
        self.init(
            id: id,
            name: device.string(.global(kAudioObjectPropertyName)) ?? id,
            isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn && source != externalMicrophone,
            isBluetooth: transport == kAudioDeviceTransportTypeBluetooth
                || transport == kAudioDeviceTransportTypeBluetoothLE)
    }
}

// MARK: - Reading properties of the audio system

extension AudioObjectPropertyAddress {
    static func global(_ selector: AudioObjectPropertySelector) -> Self {
        Self(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    static func input(_ selector: AudioObjectPropertySelector) -> Self {
        Self(mSelector: selector, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
    }
}

extension AudioObjectID {
    /// The device with this permanent identifier, if it is connected.
    static func device(uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress.global(kAudioHardwarePropertyTranslateUIDToDevice)
        var qualifier = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    /// Shortly after a device was unplugged the system may still list it. Virtual devices do not
    /// all answer this question; they count as alive.
    var isAlive: Bool {
        var address = AudioObjectPropertyAddress.global(kAudioDevicePropertyDeviceIsAlive)
        guard AudioObjectHasProperty(self, &address) else { return true }
        return value(address, initial: UInt32(0)) ?? 0 != 0
    }

    var sampleRate: Double {
        value(.global(kAudioDevicePropertyNominalSampleRate), initial: 0) ?? 0
    }

    var inputChannelCount: Int { channelCount(.input(kAudioDevicePropertyStreamConfiguration)) }

    /// Number of channels according to a stream configuration.
    func channelCount(_ configuration: AudioObjectPropertyAddress) -> Int {
        var address = configuration
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr,
            size >= UInt32(MemoryLayout<AudioBufferList>.size)
        else { return 0 }
        // An AudioBufferList has a variable length, so the memory must have the reported size.
        let memory = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { memory.deallocate() }
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, memory) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(memory.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// A property of fixed size. `nil` if the object does not have it.
    func value<T: BitwiseCopyable>(_ address: AudioObjectPropertyAddress, initial: T) -> T? {
        var address = address
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(self, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    func string(_ address: AudioObjectPropertyAddress) -> String? {
        var address = address
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    func array(_ address: AudioObjectPropertyAddress) -> [AudioObjectID] {
        var address = address
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        let capacity = Int(size) / MemoryLayout<AudioObjectID>.stride
        return [AudioObjectID](unsafeUninitializedCapacity: capacity) { buffer, count in
            // The list may have become shorter meanwhile; `size` then says how much was written.
            let status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, buffer.baseAddress!)
            count = status == noErr ? Int(size) / MemoryLayout<AudioObjectID>.stride : 0
        }
    }
}

/// Reports changes of one property until it is stopped.
///
/// The system removes a listener only if it is given the identical block again. Swift wraps a
/// closure in a new block on every call, so calling the two system functions the usual way leaves
/// the listener registered for good, without an error. Therefore the block is created once and
/// handed over as an object.
final class PropertyListener {
    private typealias Address = UnsafePointer<AudioObjectPropertyAddress>
    private typealias Block = @convention(block) (UInt32, Address) -> Void
    private typealias SystemFunction = @convention(c) (AudioObjectID, Address, DispatchQueue?, @escaping Block) -> OSStatus
    private typealias SystemFunctionTakingObject = @convention(c) (AudioObjectID, Address, DispatchQueue?, AnyObject) -> OSStatus

    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AnyObject

    /// `nil` if the object does not support this.
    init?(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) {
        self.object = object
        self.address = address
        self.queue = queue
        let block: Block = { _, _ in onChange() }
        self.block = unsafeBitCast(block, to: AnyObject.self)
        let add: SystemFunction = AudioObjectAddPropertyListenerBlock
        let status = unsafeBitCast(add, to: SystemFunctionTakingObject.self)(object, &self.address, queue, self.block)
        guard status == noErr else { return nil }
    }

    func stop() {
        let remove: SystemFunction = AudioObjectRemovePropertyListenerBlock
        _ = unsafeBitCast(remove, to: SystemFunctionTakingObject.self)(object, &address, queue, block)
    }
}

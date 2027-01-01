import CoreAudio
import Foundation
import LocDictCore
import Testing

@testable import LocDictAudio

@Suite struct InputDevicesTests {
    private let builtIn = InputDevice(id: "built-in", name: "Mac Microphone", isBuiltIn: true)
    private let headphones = InputDevice(id: "headphones", name: "Headphones", isBluetooth: true)
    private let display = InputDevice(id: "display", name: "Display Microphone")
    private static let choices: [MicrophoneChoice] = [.preferBuiltIn, .systemDefault, .device(uid: "not connected")]

    @Test func theSelectedDeviceIsUsed() {
        let devices = InputDevices(all: [builtIn, headphones, display], systemDefault: "headphones")
        #expect(devices.device(for: .device(uid: "display")) == display)
        #expect(devices.device(for: .device(uid: "headphones")) == headphones)
    }

    @Test func theBuiltInMicrophoneReplacesAMissingSelection() {
        let devices = InputDevices(all: [headphones, builtIn], systemDefault: "headphones")
        #expect(devices.device(for: .device(uid: "display")) == builtIn)
    }

    @Test func withoutABuiltInMicrophoneTheSystemDefaultReplacesAMissingSelection() {
        let devices = InputDevices(all: [headphones, display], systemDefault: "display")
        #expect(devices.device(for: .device(uid: "gone")) == display)
    }

    @Test func theSystemDefaultIsUsedWhenItIsChosen() {
        let devices = InputDevices(all: [builtIn, display, headphones], systemDefault: "headphones")
        #expect(devices.device(for: .systemDefault) == headphones)
    }

    @Test(arguments: ["gone", nil]) func theBuiltInMicrophoneReplacesAMissingSystemDefault(systemDefault: String?) {
        let devices = InputDevices(all: [headphones, builtIn], systemDefault: systemDefault)
        #expect(devices.device(for: .systemDefault) == builtIn)
    }

    @Test func theBuiltInMicrophoneComesBeforeTheSystemDefault() {
        let devices = InputDevices(all: [headphones, display, builtIn], systemDefault: "headphones")
        #expect(devices.device(for: .preferBuiltIn) == builtIn)
    }

    @Test func withoutABuiltInMicrophoneTheSystemDefaultIsUsed() {
        let devices = InputDevices(all: [headphones, display], systemDefault: "display")
        #expect(devices.device(for: .preferBuiltIn) == display)
    }

    @Test(arguments: choices) func bluetoothIsUsedWhenThereIsNothingElse(choice: MicrophoneChoice) {
        #expect(InputDevices(all: [headphones], systemDefault: "headphones").device(for: choice) == headphones)
    }

    @Test(arguments: choices) func anOutdatedSystemDefaultDoesNotHideOtherDevices(choice: MicrophoneChoice) {
        #expect(InputDevices(all: [display], systemDefault: "gone").device(for: choice) == display)
    }

    @Test(arguments: choices) func noDevice(choice: MicrophoneChoice) {
        #expect(InputDevices(all: [], systemDefault: "gone").device(for: choice) == nil)
    }

    // The following two read from the real audio system. They open nothing and need no permission.

    @Test func theRealListIsConsistent() {
        let devices = InputDevices.current()
        #expect(Set(devices.all.map(\.id)).count == devices.all.count)
        #expect(devices.all.allSatisfy { !$0.id.isEmpty && AudioObjectID.device(uid: $0.id) != nil })
        #expect(AudioObjectID.device(uid: "no such device") == nil)
    }

    /// A listener that is not really removed would pile up with every dictation.
    @Test func aStoppedListenerIsReleasedByTheSystem() async throws {
        final class Token: Sendable {}
        var token: Token? = Token()
        weak let released = token
        var listener = PropertyListener(
            AudioObjectID(kAudioObjectSystemObject), .global(kAudioHardwarePropertyDevices),
            queue: DispatchQueue(label: "test")
        ) { [token] in _ = token }
        token = nil
        #expect(listener != nil && released != nil)
        listener?.stop()
        listener = nil
        for _ in 0..<200 where released != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(released == nil)
    }
}
